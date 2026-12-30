package com.vortx.android.engine

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.hasPlaybackReceipt
import com.vortx.android.player.PlayerState
import com.vortx.android.player.isKnownAudioLanguage
import com.vortx.android.player.matchesDecodedAudio
import com.vortx.android.player.warm.NextVideoBuffer
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.player.warm.EpisodeLinkQuery
import com.vortx.android.player.warm.episodeLinkAgrees
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.mediaExtensions
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.usenet.UsenetReleaseMemory
import java.util.Locale
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Keep opaque providers usable. Reject a contradictory or malformed structured ID
 * before an unattended lookup, including a resume that never shows the Detail page. */
internal fun MetaDetail.automaticEpisode(videoId: String?): Episode? {
    val row = serverEpisode(videoId)
    if (row != null) return row.takeUnless { it.shuffleBlocked ||
        ':' in it.id && it.id != "$id:${it.season}:${it.episode}" }
    // A single absolute episode number is also used for one-season catalogues.
    if (type != com.vortx.android.model.MediaType.SERIES || hasEpisodeChoices ||
        id.isBlank() || videoId == null || !videoId.startsWith("$id:")) return null
    val absolute = videos.singleOrNull { it.id == videoId } ?: return null
    return absolute.takeIf { !it.shuffleBlocked && it.hasExplicitSeason && it.hasExplicitEpisode &&
        it.season == 1 && videos.none { peer -> peer.season > 1 } && it.episode > 0 && it.id == "$id:${it.episode}" &&
        videos.count { peer -> peer.season == 1 && peer.episode == it.episode } == 1 }
}

/** A title's successor comes from episode coordinates, never the order of history writes. */
internal fun automaticSuccessor(videos: List<Episode>, from: String, nowMs: Long = System.currentTimeMillis()): Episode? {
    if (from.isBlank()) return null
    val current = videos.singleOrNull { it.id == from } ?: return null
    val ordered = videos.filter { it.season > 0 }.sortedWith(compareBy({ it.season }, { it.episode }))
    val index = ordered.indexOf(current)
    if (index < 0 || current.episode <= 0 || ordered.count {
        it.season == current.season && it.episode == current.episode
    } != 1) return null
    val next = ordered.getOrNull(index + 1) ?: return null
    if (!next.mayAutoAdvance(nowMs) || next.id.isBlank() || videos.count { it.id == next.id } != 1 ||
        ordered.count { it.season == next.season && it.episode == next.episode } != 1) return null
    return next.takeIf {
        (it.season == current.season && it.episode == current.episode + 1) ||
            (it.season == current.season + 1 && it.episode == 1)
    }
}

/** An inferred release has no authority to substitute a different file, episode or viewer at resolution. */
internal fun Playable.matchesDirectEpisode(source: StreamSource, next: Episode, detail: MetaDetail,
                                          owner: ContinueWatchingOwner): Boolean {
    val context = playbackContext ?: return false
    return !isTrailer && !isLive && !isTorrent && !userForcedSource && privateSession == null && providerIsCurrent() &&
        url == source.url && headers == source.requestHeaders && transportUrl == null && !viaStreamingServer &&
        providerRenewal == null && audioUrl == null && context.videoId == next.id && context.contentId == detail.id &&
        context.type == detail.type.id && context.season == next.season && context.episode == next.episode &&
        context.owner.profileId == owner.profileId && context.owner.usesEngineHistory == owner.usesEngineHistory &&
        context.nativeSessionRevision == owner.revision
}

internal data class AutomaticAccess(
    val profile: Any,
    val audioRevision: Long,
    val language: String?,
    val credentialRevision: Long,
) {
    // The viewer can choose another track while watching. Snapshot that choice at the
    // start of each operation, then require it to stay current through publication.
    fun sameOwner(current: AutomaticAccess?) = current != null && profile === current.profile &&
        credentialRevision == current.credentialRevision
    fun accepts(current: AutomaticAccess?) = sameOwner(current) && this == current

    // Connectivity belongs to this request, never to the mounted file.
    fun acceptsOnline(current: AutomaticAccess?, online: Boolean) = online && accepts(current)
}

/** Process-only failure memory. Never penalise every configuration that shares this add-on's label. */
internal class FailedReleaseRows {
    private val failures = linkedMapOf<Pair<String, String>, Long>()
    @Synchronized fun record(target: String, source: StreamSource, nowMs: Long) {
        val token = source.nativePlaybackToken ?: return
        failures[target to token] = nowMs
        while (failures.size > 32) failures.remove(failures.keys.first())
    }
    @Synchronized fun contains(target: String, source: StreamSource, nowMs: Long): Boolean {
        val token = source.nativePlaybackToken ?: return true
        val time = failures[target to token] ?: return false
        return nowMs - time in 0L until 120_000L
    }
}

/** The outgoing decoder and selected in-file track must agree on this exact load. */
internal fun PlayerState.confirmedEpisodeEnglish(mounted: Playable, outgoing: Playable): Boolean {
    if (mounted.mountIdentity == null || mounted.mountIdentity !== outgoing.mountIdentity ||
        mounted.url != outgoing.url || mounted.watchPartyVideoId != outgoing.watchPartyVideoId ||
        mounted.privateSession != null || outgoing.privateSession != null || outgoing.audioUrl != null ||
        hasError || engineFallbackReason != null || seekPending || metadata.audioCodec.isNullOrBlank() ||
        startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
        startupEvidence != PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK || !matchesDecodedAudio()) return false
    val track = audioTracks.singleOrNull { it.selected } ?: return false
    return track.fileAudio && audioTracks.count { it.id == track.id } == 1 &&
        englishTag.matches(track.lang.orEmpty()) && englishTag.matches(metadata.audioLanguage.orEmpty()) &&
        PlaybackAudioIntent.fromTrack(track).role == PlaybackAudioIntent.Role.MAIN
}

private val englishTag = Regex("""(?i)eng?(?:[-_][a-z]{2}|[-_][0-9]{3})?""")

/** One outgoing engine load. At natural EOF a decoder may clear its metadata before
 * announcing the end. An empty terminal snapshot alone can never establish a language. */
internal class EpisodeAudioReceipt(private val video: Playable) {
    @Volatile private var confirmed: Pair<Long, Int>? = null
    @Volatile private var current: (() -> PlayerState?)? = null

    // A preparation can outlive the progress tick. It receives this live check, not a
    // snapshot of a track, and loses access as soon as its decoder leaves composition.
    fun attach(read: () -> PlayerState?) { current = read }
    fun detach() { current = null; clear() }
    fun acceptsCurrent(mounted: Playable) = current?.invoke()?.let { accepts(mounted, it) } == true

    private fun PlayerState.retainsTrack(id: Int): Boolean {
        if (audioTracks.isEmpty()) return true
        val track = audioTracks.singleOrNull { it.selected } ?: return false
        return track.id == id && audioTracks.count { it.id == id } == 1 && track.fileAudio &&
            englishTag.matches(track.lang.orEmpty()) && PlaybackAudioIntent.fromTrack(track).role == PlaybackAudioIntent.Role.MAIN
    }

    fun observe(state: PlayerState) {
        val previous = confirmed
        if (previous != null && previous.first == state.seekLoad && state.metadata == PlaybackMetadata() &&
            !state.hasError && !state.seekPending && state.engineFallbackReason == null && state.retainsTrack(previous.second)) return
        confirmed = if (state.hasPlaybackReceipt() && state.confirmedEpisodeEnglish(video, video))
            state.seekLoad to state.audioTracks.single { it.selected }.id else null
    }

    fun clear() { confirmed = null }

    fun accepts(mounted: Playable, state: PlayerState): Boolean {
        val (load, id) = confirmed ?: return false
        if (load != state.seekLoad || video.mountIdentity !== mounted.mountIdentity || video.url != mounted.url ||
            video.watchPartyVideoId != mounted.watchPartyVideoId || state.hasError || state.engineFallbackReason != null ||
            state.seekPending || mounted.privateSession != null) return false
        if (state.hasEnded && state.metadata == PlaybackMetadata()) return state.retainsTrack(id)
        return state.audioTracks.singleOrNull { it.selected }?.id == id && state.confirmedEpisodeEnglish(mounted, video)
    }
}

/** Captured from the accepted player. No pin, label or handle alone establishes a release. */
internal class WatchedRelease private constructor(
    val source: StreamSource,
    val target: String,
    val measuredHeight: Int,
    val language: String,
    private val tier: Tier,
    private val playedContext: PlaybackContext?,
    private val renewal: ProviderRenewal?,
    private val floor: Int,
    private val watchedFile: StreamRanking.EpisodeFile,
    val observedOnly: Boolean,
    private val playedUrl: String,
) {
    private enum class Tier { DIRECT, CACHED, PEER, OWNED }

    // Only a complete direct-file handoff uses this. Same-group labelled choices keep their normal path.
    val stableDirectGroup: Boolean get() = source.stableGroup()

    fun permits(playable: Playable): Boolean = !playable.isLive && !playable.isTrailer &&
        playable.url.isNotBlank() && playable.providerIsCurrent() && playable.isTorrent == (tier == Tier.PEER) &&
        (tier != Tier.OWNED || playable.providerRenewal === renewal) &&
        (tier != Tier.DIRECT || playable.url.currentDelivery(playable.playbackContext,
            sameFile = playable.playbackContext?.videoId == target) &&
            playable.transportUrl?.currentDelivery(playable.playbackContext) != false)

    private fun HttpUrl.opaqueSelector(): String? =
        if (episodeQuery() != EpisodeLinkQuery.Absent) null else
            (0 until querySize).firstOrNull { queryParameterName(it).equals("s", true) }?.let(::queryParameterValue)

    private fun String.currentDelivery(context: PlaybackContext?, sameFile: Boolean = false): Boolean {
        val link = toHttpUrlOrNull() ?: return false
        if (sameFile && link.opaqueSelector() != playedUrl.toHttpUrlOrNull()?.opaqueSelector()) return false
        return link.episodeLinkAgrees(context) &&
            NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } != true
    }

    /** One eligible row only. Check uniqueness before any handle deduplication or quality scoring. */
    fun eligible(
        groups: List<StreamGroup>,
        successor: Episode?,
        cacheRevision: Long,
        releases: UsenetReleaseMemory.Snapshot,
        failed: (StreamSource) -> Boolean,
    ): List<StreamGroup> {
        if (observedOnly) return emptyList()
        if (tier == Tier.DIRECT && (playedUrl.toHttpUrlOrNull()?.episodeLinkAgrees(playedContext) != true ||
                playedUrl != source.url && source.url?.toHttpUrlOrNull()?.episodeLinkAgrees(playedContext) != true))
            return emptyList()
        val group = groups.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() } ?: return emptyList()
        val expected = successor?.let { DebridResolver.Episode(it.season, it.episode) }
        val rows = group.streams.asSequence().filter { row ->
            row.sourceInstallation === source.sourceInstallation && !row.nativePlaybackToken.isNullOrBlank() &&
                source.bingeGroup == row.bingeGroup && !failed(row) &&
                StreamRanking.releaseVerdict(row, releases) != UsenetReleaseMemory.Verdict.DEAD &&
                StreamRanking.knownResolution(row)?.let { quality(it) >= floor } == true &&
                language == StreamRanking.continuityLanguage(row) &&
                (if (expected == null) sameFile(row) else distinctEpisode(row, expected)) &&
                (if (expected == null && row.nativePlaybackToken == source.nativePlaybackToken) row == source
                else tier != Tier.OWNED && accessTier(row, cacheRevision) == tier)
        }
        // When the add-on groups different editions, an unlabelled row cannot win
        // solely because another team or a lower source was filtered out.
        val candidate = if (expected == null) rows.singleOrNull() else {
            val candidates = rows.iterator()
            if (!candidates.hasNext()) return emptyList()
            val first = candidates.next()
            val multiple = candidates.hasNext()
            (sequenceOf(first) + candidates.asSequence()).singleOrNull {
                watchedFile.accepts(StreamRanking.episodeFile(it), floor, multiple)
            }?.takeIf { directFileAgrees(it, expected) }
        } ?: return emptyList()
        // A conflicting or expired query may veto a unique file, never break a tie.
        if (tier == Tier.DIRECT && expected == null && candidate.url?.currentDelivery(playedContext, sameFile = true) != true)
            return emptyList()
        return listOf(group.copy(streams = listOf(candidate)))
    }

    /** A complete refreshed publication is the only place an episode-specific group can change.
     * Inspect the unfiltered rows before intersecting with the viewer's admitted display rows. */
    fun freshEpisode(
        raw: List<StreamGroup>, visible: List<StreamGroup>, detail: MetaDetail, next: Episode,
        prefs: SourcePrefsSnapshot, observedEnglish: Boolean, releases: UsenetReleaseMemory.Snapshot,
        failed: (StreamSource) -> Boolean,
    ): List<StreamGroup> {
        if (tier != Tier.DIRECT || language != "en" || !observedEnglish || prefs.isKids ||
            playedUrl != source.url || !source.directEpisode() || !source.englishCompatible() ||
            detail.automaticEpisode(next.id) != next ||
            automaticSuccessor(detail.videos, target) != next) return emptyList()
        val group = raw.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() && it.addon == source.addon } ?: return emptyList()
        val expected = DebridResolver.Episode(next.season, next.episode)
        val previous = source.member() ?: return emptyList()
        val origin = detail.automaticEpisode(target) ?: return emptyList()
        val current = DebridResolver.Episode(origin.season, origin.episode)
        val series = seriesPrefix(previous) ?: return emptyList()
        val stable = stableDirectGroup
        if (stable && (series != SourceTitleMatch.normalized(detail.name) ||
                prefs.preferredAudioOnly && observedOnly)) return emptyList()
        if (DebridFileSelection.episodeClaim(previous, current) != true ||
            listOfNotNull(source.title, source.quality, source.description).any {
                DebridFileSelection.episodeClaim(it, current) == false || !it.consistentSeries(series)
            }) return emptyList()
        val edition = StreamRanking.mediaFileTags(previous).retaining(watchedFile)
        fun serviceOf(row: StreamSource) = StreamRanking.provider(
            if (stable) row.addon.lowercase() + " " + StreamRanking.signature(row) else StreamRanking.signature(row))
        val service = serviceOf(source)
        val played = playedUrl.toHttpUrlOrNull() ?: return emptyList()
        if (!source.consistentService(service) || !played.validFor(current, edition, service, series, previous, outgoing = true)) return emptyList()
        val rows = group.streams.filter { it.sourceInstallation === source.sourceInstallation }
        val candidates = rows.filter { row ->
            if (row.addon != source.addon || row.nativePlaybackToken.isNullOrBlank() ||
                stable != row.stableGroup() || stable && row.bingeGroup != source.bingeGroup ||
                !row.directEpisode() || !row.englishCompatible() || failed(row) ||
                StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD ||
                serviceOf(row) != service || !row.consistentService(service) ||
                StreamRanking.knownResolution(row)?.let { quality(it) >= floor } != true ||
                !distinctEpisode(row, expected) || !directFileAgrees(row, expected)) return@filter false
            val declared = StreamRanking.continuityLanguage(row)
            if (declared == null && prefs.preferredAudioOnly && (stable || !row.hasEnglishOption()) ||
                !observedOnly && declared == language && source.bingeGroup == row.bingeGroup) return@filter false
            val member = row.member() ?: return@filter false
            val file = StreamRanking.mediaFileTags(member).retaining(StreamRanking.episodeFile(row))
            val link = row.url?.toHttpUrlOrNull() ?: return@filter false
            if (stable && (played.host != link.host || played.port != link.port ||
                    file.grade != edition.grade || file.team != edition.team)) return@filter false
            seriesPrefix(member) == series && DebridFileSelection.episodeClaim(member, expected) == true &&
                row.quality?.let { DebridFileSelection.episodeClaim(it, expected) } != false &&
                listOfNotNull(row.title, row.quality, row.description).all {
                    it.consistentSeries(series) && edition.accepts(StreamRanking.mediaFileTags(it), floor)
                } &&
                edition.accepts(file, floor, multiple = true) && watchedFile.accepts(file, floor, multiple = true) &&
                encoderTeam(previous) == encoderTeam(member) && link.validFor(expected, file, service, series, member)
        }
        val first = candidates.firstOrNull() ?: return emptyList()
        // Several deliveries may describe one file. A shared release label alone cannot prove it.
        // Require the exact same named member in every URL as well as the same positive byte count.
        if (candidates.size > 1) {
            val member = first.member() ?: return emptyList()
            if (!stable || (first.videoSize ?: 0L) <= 0L ||
                first.videoHash?.matches(Regex("[a-fA-F0-9]{16}")) == false || candidates.any { row ->
                    row.member() != member || row.videoSize != first.videoSize || !row.videoHash.equals(first.videoHash, true) ||
                        row.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull() != member
                }) return emptyList()
        }

        // Check the entire publication, including hidden or rejected rows, for identity collisions.
        val tokens = hashSetOf<String>()
        val paths = hashSetOf<Pair<String, List<String>>>()
        for (row in candidates) {
            val link = row.url?.toHttpUrlOrNull() ?: return emptyList()
            if (!tokens.add(row.nativePlaybackToken ?: return emptyList()) ||
                !paths.add(link.host to link.pathSegments)) return emptyList()
        }
        if ((played.host to played.pathSegments) in paths || group.streams.count { peer ->
                peer.nativePlaybackToken in tokens ||
                    peer.url?.toHttpUrlOrNull()?.let { (it.host to it.pathSegments) in paths } == true ||
                    !first.videoHash.isNullOrBlank() && peer.videoHash.equals(first.videoHash, true) ||
                    !stable && (peer.bingeGroup.equals(first.bingeGroup, true) ||
                        peer.infoHash.equals(first.bingeGroup?.substringAfter('|'), true))
            } != candidates.size) return emptyList()
        val shown = visible.filter { it.base == group.base && it.addon == group.addon }.flatMap { it.streams }.toSet()
        val candidate = candidates.filter { it in shown }.minByOrNull { it.url.orEmpty() } ?: return emptyList()
        return listOf(group.copy(streams = listOf(candidate)))
    }

    private fun HttpUrl.validFor(expected: DebridResolver.Episode, edition: StreamRanking.EpisodeFile,
                                 service: StreamRanking.ServiceProvider, series: String, member: String,
                                 outgoing: Boolean = false): Boolean {
        val name = host.trimEnd('.')
        if (!isHttps || username.isNotEmpty() || password.isNotEmpty() || fragment != null ||
            name.isEmpty() || name == "localhost" || name.endsWith(".localhost") || name.endsWith(".local") ||
            name.split('.').any { it.startsWith("0x") && it.drop(2).all { c -> c.digitToIntOrNull(16) != null } } ||
            runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(name) }.isFailure ||
            !episodeQuery().agreesWith(expected.season, expected.episode) ||
            NextVideoBuffer.expiresAt(this)?.let { it <= 0 || !outgoing && it <= System.currentTimeMillis() } == true ||
            !name.agreesWith(service)) return false
        // HttpUrl has decoded the components once. A named file supplies independent
        // evidence, so it cannot silently select a different movie, edition or track.
        val leaf = pathSegments.last()
        if (pathSegments.any { part -> part.any { it in "/\\?#%;&" || it.isISOControl() } ||
                !part.agreesWith(service) || !part.consistentSeries(series) || !part.compatibleAudio() ||
                extra.containsMatchIn(part) || DebridFileSelection.episodeClaim(part, expected) == false } ||
            pathSegments.dropLast(1).any { it.substringAfterLast('.', "").lowercase() in mediaExtensions ||
                !edition.accepts(StreamRanking.mediaFileTags(it), floor) }) return false
        val file = StreamRanking.mediaFileTags(leaf, direct = true)
        if (DebridFileSelection.episodeClaim(leaf, expected) == true) {
            if (!leaf.substringAfterLast('.', "").equals(member.substringAfterLast('.'), true) ||
                !edition.accepts(file, floor) || file.team != null && file.team != edition.team ||
                file.grade != null && edition.grade != null && file.grade != edition.grade ||
                encoderTeam(leaf)?.let { it != encoderTeam(member) } == true ||
                episodeTitle(leaf)?.let { it != episodeTitle(member) } == true) return false
        } else if (!opaqueId.matches(leaf) || file.height != null || file.grade != null ||
            SourceTitleMatch.year(leaf) != null && !leaf.all(Char::isDigit)) return false
        // Beyond the exact pair checked above, only opaque delivery credentials and expiry fields are valid.
        val numbered = episodeQuery() is EpisodeLinkQuery.Numbered
        val seen = hashSetOf<String>()
        return (0 until querySize).all { index ->
            val key = queryParameterName(index).lowercase()
            seen.add(key) && (deliveryField.matches(key) || numbered && EpisodeLinkQuery.isCoordinate(key)) &&
                opaqueValue.matches(queryParameterValue(index).orEmpty())
        }
    }

    private fun distinctEpisode(row: StreamSource, expected: DebridResolver.Episode): Boolean {
        val filename = row.filename?.substringAfterLast('/')?.substringAfterLast('\\')
        if (filename != null && absoluteEpisode.containsMatchIn(filename) &&
            filename.equals(source.filename?.substringAfterLast('/')?.substringAfterLast('\\'), ignoreCase = true)) return false
        // When the add-on omits its name, EngineState uses the description for both fields.
        val description = row.description
        if (filename != null && DebridFileSelection.episodeClaim(filename, expected) == false) return false
        if (row.title != description && DebridFileSelection.episodeClaim(row.title, expected) == false) return false
        if (description != null && DebridFileSelection.episodeClaim(description, expected) == false &&
            !confirmsPackMember(description, filename, expected)) return false
        if (row.nativePlaybackToken == source.nativePlaybackToken || row.url != null && row.url == source.url) return false
        if (!source.videoHash.isNullOrBlank() && row.videoHash.equals(source.videoHash, ignoreCase = true)) return false
        if (!source.infoHash.isNullOrBlank() && row.infoHash.equals(source.infoHash, ignoreCase = true) &&
            (row.fileIdx == null || source.fileIdx == null || row.fileIdx == source.fileIdx)) return false
        return true
    }

    // A season range is only a directory when the add-on also names the exact
    // member. Keep the same range, season and continuation checks as file selection.
    private fun confirmsPackMember(description: String, filename: String?, expected: DebridResolver.Episode): Boolean {
        if (filename == null || DebridFileSelection.episodeClaim(filename, expected) != true) return false
        val labels = description.lineSequence().filter { it.isNotBlank() }.take(4).toMutableList()
        if (labels.size == 3) {
            val track = labels.indexOfFirst(StreamRanking::isEpisodeTrackLine)
            if (track < 0) return false
            labels.removeAt(track)
        }
        if (labels.size != 2 || labels.last() != filename || !packTitle.matches(labels.first())) return false
        return DebridFileSelection.episodeClaim(labels.joinToString("/"), expected) == true
    }

    // A decoded media filename can veto a match but cannot establish one or break a tie.
    // Ignore directory names, arbitrary query values and opaque add-on identifiers.
    private fun directFileAgrees(row: StreamSource, expected: DebridResolver.Episode): Boolean {
        if (tier != Tier.DIRECT) return true
        val link = row.url?.toHttpUrlOrNull() ?: return false
        if (!link.episodeLinkAgrees(expected.season, expected.episode) ||
            NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } == true) return false
        val leaf = link.pathSegments.lastOrNull()
            ?.substringAfterLast('/')?.substringAfterLast('\\')
            ?.takeIf { it.substringAfterLast('.', "").lowercase() in mediaExtensions }
        if (leaf == null) return true
        return DebridFileSelection.episodeClaim(leaf, expected) != false &&
            watchedFile.accepts(StreamRanking.mediaFileTags(leaf, direct = true), floor)
    }

    private fun sameFile(row: StreamSource): Boolean {
        if (source.fileIdx != row.fileIdx || source.fileMustInclude != row.fileMustInclude) return false
        if (source.nativePlaybackToken == row.nativePlaybackToken) return source == row
        // Different signed links require independent proof of the same file, never a guessed same-height cut.
        return source.videoHash?.matches(Regex("[a-fA-F0-9]{16}")) == true && source.videoHash.equals(row.videoHash, ignoreCase = true) &&
            (source.videoSize ?: 0L) > 0 && source.videoSize == row.videoSize && source.infoHash.equals(row.infoHash, ignoreCase = true)
    }

    companion object {
        private val opaqueId = Regex("""[A-Za-z0-9]+|(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{8,}""")
        private val releaseStart = Regex("""(?i)(?<![a-z0-9])(?:[0-9]{3,4}[pi]|4k|uhd|web|blu[ ._-]?ray|remux|[xh]26[45]|hevc|av1|hdr|eng(?:lish)?)(?![a-z0-9])""")
        private fun episodeTitle(file: String): String? {
            val marker = episodeMarker.find(file) ?: return null
            val tail = file.substringBeforeLast('.').drop(marker.range.last + 1)
            val start = minOf(releaseStart.find(tail)?.range?.first ?: tail.length,
                audioPair.find(tail)?.range?.first ?: tail.length)
            return SourceTitleMatch.normalized(tail.take(start))
                .takeIf { it.isNotEmpty() }
        }

        private val deliveryField = Regex("""token|auth|sig|signature|policy|key-pair-id|expires|expire|expiry|exp|e|x-(?:amz|goog)-(?:algorithm|credential|date|expires|signedheaders|signature|security-token)""")
        private val opaqueValue = Regex("""[a-zA-Z0-9._~@+/-]+={0,2}""")
        private const val SERVICES = "rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio"
        private val serviceMarker = Regex("""(?i)real[ ._-]?debrid|all[ ._-]?debrid|premiumize|torbox|debrid[ ._-]?link|offcloud|easynews|(?<![a-z0-9])(?:$SERVICES)\+|\[(?:$SERVICES)]""")
        // Ranking deliberately returns the first service. Automatic continuation needs every
        // claim to agree, including secondary badges in the release or delivery path.
        private fun String.agreesWith(service: StreamRanking.ServiceProvider) = serviceMarker.findAll(this).all {
            val name = it.value.lowercase().filter(Char::isLetter)
            val claim = StreamRanking.provider(if (name.length == 2) "[$name+]" else name)
            claim != StreamRanking.ServiceProvider.UNKNOWN && claim == service
        }

        private fun StreamSource.consistentService(service: StreamRanking.ServiceProvider) =
            listOfNotNull(addon, title, description, quality, filename).all { it.agreesWith(service) }

        private val perFile = Regex("""torrentio\|[a-fA-F0-9]{40}""")
        private val extra = Regex("""(?i)(?<![\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?)\d*(?![\p{L}\p{N}])""")
        private val encoder = Regex("""(?i)\b(?:x26[45]|hevc|av1)[ ._-]+\d{1,2}bit[ ._-]+([a-z][a-z0-9_-]{1,23})(?=\)|\.[a-z0-9]{2,4}$)""")
        private fun encoderTeam(name: String) = encoder.find(name)?.groupValues?.get(1)?.lowercase()
        private val episodeMarker = Regex("""(?i)(?<![a-z0-9])(?:s[0-9]+e[0-9]+|[0-9]{1,2}x[0-9]{1,3}|season[ ._-]+[0-9]+[ ._-]+episode[ ._-]+[0-9]+)""")
        private fun seriesPrefix(member: String): String? {
            val name = member.substringAfterLast('/').substringAfterLast('\\')
            val marker = episodeMarker.find(name) ?: return null
            return SourceTitleMatch.normalized(name.take(marker.range.first)).takeIf { it.isNotEmpty() }
        }

        private fun String.consistentSeries(series: String) = lineSequence().all { line ->
            line.split('/', '\\', '|').all { part ->
                seriesPrefix(part)?.let { it == series } != false && episodeMarker.findAll(part).drop(1).none()
            }
        }

        private val ambiguous = Regex("""(?i)(?<![a-z0-9])(?:only|dub(?:bed)?|subs?|subtitles?|cc|sdh|captions?|und|unknown|no[ ._-]+english)(?![a-z0-9])|[\x{1F1E6}-\x{1F1FF}]""")
        private val labels = Regex("""(?<![a-zA-Z0-9])[a-zA-Z]{2,}(?![a-zA-Z0-9'’])""")
        private val legacyLanguageCodes = setOf("in", "iw", "ji")
        private val foreignNames by lazy {
            (Locale.getISOLanguages().toSet() - "en").mapTo(hashSetOf()) { Locale.forLanguageTag(it).getDisplayLanguage(Locale.ENGLISH).lowercase() }
        }
        // DV is also the language code for Divehi. Exempt only the video tag between a
        // technical marker and a codec in a media filename, never an audio field or list.
        private val dolbyVisionFileTag = Regex(
            """(?i)(?<![a-z0-9])(?:2160p|1080p|uhd|4k|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|remux|atmos|hdr10\+?)[ ._-]+(dv)[ ._-]+(?:hdr(?:10\+?)?[ ._-]+)?(?:[xh]\.?26[45]|hevc|av1)(?![a-z0-9])""",
        )
        private fun foreignAudio(value: String) = labels.findAll(value).any { token ->
            val word = token.value
            val code = word.lowercase()
            if (code == "dv" && value.substringAfterLast('.', "").lowercase() in mediaExtensions &&
                !value.contains("audio", ignoreCase = true) &&
                dolbyVisionFileTag.find(value)?.groups?.get(1)?.range == token.range) return@any false
            // Java also recognizes legacy two-letter aliases such as “in”. A lowercase
            // alias inside a title is ordinary prose, unlike a standalone or bracketed tag.
            code in foreignNames || code != "eng" && code != "en" && word.length <= 3 &&
                (word.all(Char::isUpperCase) || word == code && code !in legacyLanguageCodes ||
                    value.getOrNull(token.range.first - 1) != ' ' || value.getOrNull(token.range.last + 1) != ' ') &&
                isKnownAudioLanguage(code)
        }

        fun observeEpisodeAudio(row: StreamSource?) = row?.sourceInstallation != null &&
            !row.nativePlaybackToken.isNullOrBlank() && row.directEpisode()

        private fun StreamSource.stableGroup() = !perFile.matches(bingeGroup.orEmpty())

        private fun StreamSource.directEpisode(): Boolean {
            if (addon.isBlank() || bingeGroup.isNullOrBlank() || isMediaServer || vortxProvider != null ||
                liveEvidence || url?.startsWith("https://") != true || !SourceWarmer.canStageLocally(this) ||
                !StreamRanking.isCachedSource(this)) return false
            return if (stableGroup()) requestHeaders.isEmpty() && provesEdition()
                else addon.substringBefore('.').equals("torrentio", true)
        }

        /** A shared group is not a file identifier. Require explicit technical evidence on both members. */
        private fun StreamSource.provesEdition(): Boolean {
            val member = member() ?: return false
            val file = StreamRanking.mediaFileTags(member)
            if (file.team == null || file.grade == null || file.height == null || seriesPrefix(member) == null) return false
            val path = url?.toHttpUrlOrNull()?.pathSegments ?: return false
            return (listOfNotNull(title, description, quality, filename) + path).all { field ->
                field.lineSequence().all { line ->
                    val suffix = episodeMarker.find(line)?.let { line.substring(it.range.last + 1) } ?: line
                    val claim = StreamRanking.mediaFileTags(suffix)
                    (claim.height == null || claim.height == file.height) &&
                        (claim.grade == null || claim.grade == file.grade) && (claim.team == null || claim.team == file.team) &&
                        !foreignAudio(suffix) && !StreamRanking.isMultiLanguage(suffix.lowercase()) &&
                        !ambiguous.containsMatchIn(suffix) && StreamRanking.languageCodesAdvertised(suffix).all { it == "en" }
                }
            }
        }

        private val audioPair = Regex("""(?i)(?<![a-z0-9])([a-z]{2,})\s*[,/+&|]\s*(?=([a-z]{2,})(?![a-z0-9]))""")
        private fun String.hasEnglishOption() = audioPair.findAll(this).any {
            val pair = it.groupValues.drop(1).map(String::lowercase)
            pair.any { token -> token == "english" || englishTag.matches(token) } &&
                pair.all { token -> token == "english" || token in foreignNames || isKnownAudioLanguage(token) }
        }

        private fun StreamSource.hasEnglishOption() =
            listOfNotNull(title, description, quality, filename).any { it.hasEnglishOption() }

        private fun String.compatibleAudio(): Boolean {
            // A corroborated series prefix such as Russian Doll is a title, never an audio tag.
            val line = episodeMarker.find(this)?.let { substring(it.range.last + 1) } ?: this
            if (ambiguous.containsMatchIn(line)) return false
            if (line.hasEnglishOption()) return true
            return !foreignAudio(line) && !StreamRanking.isMultiLanguage(line.lowercase()) &&
                StreamRanking.languageCodesAdvertised(line).all { it == "en" }
        }

        private fun StreamSource.englishCompatible(): Boolean {
            val text = StreamRanking.signature(this)
            val series = member()?.let(::seriesPrefix) ?: return false
            fun accepts(value: String?, mayNameSeries: Boolean) = value == null || value.lineSequence().all { line ->
                line.compatibleAudio() || mayNameSeries && SourceTitleMatch.normalized(line) == series
            }
            return ("audio" !in text || StreamRanking.continuityLanguage(this) == "en" || hasEnglishOption()) &&
                !extra.containsMatchIn(text) && accepts(title, true) && accepts(description, true) &&
                accepts(quality, false) && accepts(filename, false)
        }

        // Some listings put the media basename on the first description line, ahead of size and seeders.
        private fun StreamSource.member(): String? {
            fun video(name: String) = name.substringAfterLast('.', "").lowercase() in mediaExtensions &&
                name.substringAfterLast('.', "").lowercase() !in setOf("m3u8", "mpd")
            if (filename != null && !video(filename)) return null
            return listOfNotNull(filename, title, description).distinct().flatMap { it.lines() }
                .map { it.trim() }.filter(::video).distinct().singleOrNull()
        }

        private val packTitle = Regex("""(?i)[^/%\\]*\bs[0-9]{1,4}e[0-9]{1,4}[ ._]*\p{Pd}[ ._]*e[0-9]{1,4}\s*""")
        private val absoluteEpisode = Regex("""(?i)(?:^|\s+\p{Pd}\s+)[0-9]{1,4}(?:v[0-9]+)?(?=[ ._\[]|$)""")
        private fun quality(value: Int) = if (value == 4000) 2160 else value
        private fun accessTier(row: StreamSource, cacheRevision: Long): Tier? = when {
            row.isUsenet || row.isYouTubeTrailer || row.communityJsTransport -> null
            !row.url.isNullOrBlank() && row.directPlaybackUrl("") == row.url && !row.isTorrent &&
                StreamRanking.isCachedSource(row) -> Tier.DIRECT
            row.isTorrent && row.infoHash?.matches(Regex("[a-fA-F0-9]{40}")) == true &&
                row.accountConfirmedCacheRevision == cacheRevision &&
                cacheRevision >= 0 -> Tier.CACHED
            else -> null
        }

        fun capture(source: StreamSource, playable: Playable, height: Int, audio: String?, cacheRevision: Long,
                    decodedClass: Int = height,
                    file: StreamRanking.EpisodeFile = StreamRanking.episodeFile(source),
                    observedEnglish: Boolean = false): WatchedRelease? {
            if (height <= 0 || source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
                source.bingeGroup.isNullOrBlank() || playable.isLive || playable.isTrailer || !playable.providerIsCurrent()) return null
            val target = playable.watchPartyVideoId?.takeIf(String::isNotBlank) ?: return null
            val declared = StreamRanking.continuityLanguage(source)
            val language = declared ?: if (observedEnglish && source.directEpisode() && source.englishCompatible() &&
                source.url == playable.url && playable.privateSession == null && playable.mountIdentity != null) "en" else return null
            if (audio != null && audio != language) return null
            val tier = when {
                playable.providerRenewal != null -> Tier.OWNED
                playable.isTorrent && source.isTorrent -> Tier.PEER
                else -> accessTier(source, cacheRevision) ?: return null
            }
            val floor = maxOf(height, quality(decodedClass), quality(StreamRanking.knownResolution(source) ?: return null))
            val context = playable.playbackContext?.takeIf { it.videoId == target }
            return WatchedRelease(source, target, height, language, tier, context, playable.providerRenewal, floor, file,
                declared == null, playable.url)
        }
    }
}
