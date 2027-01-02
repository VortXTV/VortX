package com.vortx.android.engine

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.permitsDebrid
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.torrentRouteHash
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.hasPlaybackReceipt
import com.vortx.android.player.PlayerState
import com.vortx.android.player.isKnownAudioLanguage
import com.vortx.android.player.matchesDecodedAudio
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.warm.NextVideoBuffer
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.player.warm.EpisodeLinkQuery
import com.vortx.android.player.warm.absoluteAnimeFile
import com.vortx.android.player.warm.hasEpisodeTailConflict
import com.vortx.android.player.warm.episodeExtra as extra
import com.vortx.android.player.warm.episodeDeliveryLabels
import com.vortx.android.player.warm.episodeFileClaim
import com.vortx.android.player.warm.episodeMarker
import com.vortx.android.player.warm.episodeLinkAgrees
import com.vortx.android.player.warm.episodePathLabels
import com.vortx.android.player.warm.episodeRouteLabel
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.mediaExtensions
import com.vortx.android.player.warm.namedFileFields
import com.vortx.android.player.warm.namesEpisode
import com.vortx.android.player.warm.numberedLabel
import com.vortx.android.player.warm.ordinalSeason
import com.vortx.android.player.warm.seasonHeading
import com.vortx.android.player.warm.specialEvent
import com.vortx.android.player.warm.withoutMemberCredit
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.ui.episodes.EpisodeAdvance
import com.vortx.android.usenet.UsenetReleaseMemory
import java.util.Locale
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** A numbered episode puts title words before its technical block. Keep
 * track lists, declarations, flags, and a language on its own as evidence. */
internal object EpisodeAudioText {
    private val partNumber = Regex("""(?i)(?:part|chapter|volume|act)[ ._-]+[ivxlcdm]{1,8}""")
    private val clock = Regex("""(?i)(?:0?[1-9]|1[0-2])[ .:][0-5][0-9][ .]?[ap]m""")
    private val separator = Regex("""[ ._-]+""")
    val languageNames by lazy {
        // Some runtimes also list withdrawn aliases (iw, in, ji). Always compare modern codes.
        Locale.getISOLanguages().associate { code ->
            Locale.forLanguageTag(code).getDisplayLanguage(Locale.ENGLISH).lowercase() to
                (playbackAudioLanguage(code) ?: code)
        } + mapOf("bengali" to "bn", "flemish" to "nl", "vf2" to "fr")
    }

    // GERMAN.DL identifies a dual-language release. This applies only to a
    // numbered file's technical tags. WEB-DL and explicit audio fields are separate.
    private val germanDual = Regex("""(?i)(?<![a-z0-9])german\.dl(?![a-z0-9])""")
    fun technicalLabels(tags: String) = germanDual.replace(tags, " ")

    fun titleWords(prefix: String): Boolean {
        val name = prefix.trim(' ', '.', '_', '-')
        if (partNumber.matches(name) || clock.matches(name)) return true
        if (name.length !in 3..256 || name.any { it !in " ._-" && !it.isLetterOrDigit() }) return false
        val words = name.split(separator)
        return words.size >= 2 && words.any { it.length > 2 && it.lowercase() !in languageNames && !it.all(Char::isUpperCase) } &&
            words.none { word ->
                val token = word.lowercase()
                token == "audio" || token == "only" || token == "dubbed" || token == "dub" || token == "no" ||
                    (token in languageNames || isKnownAudioLanguage(token)) &&
                    (word.all(Char::isUpperCase) || word == words.last() && (token in languageNames || word.length == 3 || word == token))
            }
    }
}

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

// Once later seasons exist an absolute ordinal is safe only in the numbered
// first-season prefix. Repeated, missing or inferred rows cannot extend it.
private fun MetaDetail.mapsFirstSeasonOrdinal(row: Episode): Boolean {
    if (row.season != 1 || row.episode <= 0) return false
    if (videos.none { it.season > 1 }) return true
    val prefix = videos.filter { it.season == 1 && it.episode in 1..row.episode }
    return prefix.size == row.episode && prefix.all { it.hasExplicitSeason && it.hasExplicitEpisode } &&
        prefix.map { it.episode }.distinct().size == row.episode && row in prefix
}

private val videoCoordinates = Regex("""(.+):([0-9]+):([0-9]+)""")

// A viewer can open a uniquely listed special, a provider-specific video ID or a row
// whose date is incomplete. None of these grants an unattended successor or a server lookup.
private fun MetaDetail.episodeForPick(videoId: String): Episode? {
    if (type != com.vortx.android.model.MediaType.SERIES || hasEpisodeChoices || id.isBlank() ||
        videoId.isBlank() || videoId == id || videoId.trim() != videoId || videoId.any(Char::isISOControl)) return null
    val row = videos.singleOrNull { it.id == videoId } ?: return null
    if (row.shuffleBlocked || row.queueBlocked || !row.hasExplicitSeason || !row.hasExplicitEpisode ||
        row.season < 0 || row.episode <= 0 ||
        videos.count { it.season == row.season && it.episode == row.episode } != 1) return null
    if (automaticEpisode(videoId) == row) return row
    val coordinates = videoCoordinates.matchEntire(videoId)
    if (coordinates != null) return row.takeIf {
        coordinates.groupValues[2].toIntOrNull() == row.season && coordinates.groupValues[3].toIntOrNull() == row.episode
    }
    // Reject a malformed tuple or a conflicting absolute number under the show's own ID.
    val suffix = videoId.removePrefix("$id:")
    if (suffix != videoId && suffix.split(':').any { it.isEmpty() || it.all(Char::isDigit) }) return null
    return row
}

/** A live episode-browser pick or its retry can select a non-adjacent destination. */
internal class ManualEpisodeTarget(private val episode: Episode, private val current: () -> Boolean) {
    fun accepts(detail: MetaDetail, from: String, target: String): Boolean {
        if (episode.id != target || target == from || detail.episodeForPick(target) != episode ||
            detail.episodeForPick(from) == null) return false
        fun namespace(value: String) = videoCoordinates.matchEntire(value)?.groupValues?.get(1)
        return namespace(from) == namespace(target) && current()
    }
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
    return !isTorrent && !viaStreamingServer && url == source.url && headers == source.requestHeaders &&
        matchesEpisodeOwner(next, detail, owner)
}

private fun Playable.matchesEpisodeOwner(next: Episode, detail: MetaDetail, owner: ContinueWatchingOwner,
                                         held: Boolean = false): Boolean {
    val context = playbackContext ?: return false
    return !isTrailer && !isLive && !userForcedSource && privateSession == null && providerIsCurrent() &&
        transportUrl == null && (held || providerRenewal == null) && audioUrl == null &&
        context.videoId == next.id && context.contentId == detail.id &&
        context.type == detail.type.id && context.hasExplicitSeason && context.hasExplicitEpisode &&
        context.season == next.season && context.episode == next.episode &&
        context.owner.profileId == owner.profileId && context.owner.usesEngineHistory == owner.usesEngineHistory &&
        context.nativeSessionRevision == owner.revision
}

/** Only the live player can supply this. A cache hit never acquires a creation gesture. */
internal class EpisodePlaybackAccess(
    private val peerPlay: (() -> Boolean)? = null,
    val owns: (ProviderRenewal) -> Boolean = { false },
    val mainAudio: PlaybackAudioIntent? = null,
    val permitsCleartext: (String) -> Boolean = { false },
    val cloud: (StreamSource) -> Boolean = { false },
    val existing: (com.vortx.android.debrid.ExistingTorrent) -> Boolean = { false },
    val confirmedProvider: (StreamSource) -> Boolean = { false },
    val providerOwner: ContinueWatchingOwner? = null,
    val held: (StreamSource) -> Boolean = { false },
) {
    fun peerGrant(row: StreamSource) = peerPlay?.takeIf { row.isTorrent && !held(row) && it() }
    fun permitsOtherMain(wanted: String) = mainAudio?.role == PlaybackAudioIntent.Role.MAIN &&
        (mainAudio.language == null || playbackAudioLanguage(mainAudio.language) == wanted)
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

    // A failed opening can have no decoder receipt. Preserve the language of this
    // episode's live handoff until a selected or decoded track can supersede it.
    fun retryLanguage(current: AutomaticAccess, target: String, playable: Playable) =
        playable.inheritedAudioIntent?.takeIf {
            it.requireDecodedMain && it.role == PlaybackAudioIntent.Role.MAIN &&
                playable.watchPartyVideoId == target && accepts(current)
        }?.language

    // A one-off alternate track is not a new preference. A deliberate change
    // on the incoming episode advances the audio revision and supersedes this.
    fun carriedLanguage(current: AutomaticAccess, playable: Playable) =
        playable.inheritedAudioIntent?.takeIf { accepts(current) }?.let { intent ->
            intent.seriesLanguage ?: intent.language.takeIf { intent.mayUseOtherMain }
        }

    // Only an attached decoder receipt can supersede the series choice for a same-episode
    // replacement. Keep that choice available to the next episode and the history writer.
    fun playingAudio(current: AutomaticAccess, playable: Playable, target: String, heard: String?,
                     prefs: SourcePrefsSnapshot): PlaybackAudioIntent? {
        val language = playbackAudioLanguage(heard) ?: return null
        if (!accepts(current) || playable.watchPartyVideoId != target || playable.privateSession != null ||
            playable.playbackContext?.isSeriesEpisode != true || playable.audioUrl != null) return null
        if (prefs.preferredAudioOnly && prefs.audioLanguages.isNotEmpty() &&
            prefs.audioLanguages.none { playbackAudioLanguage(it) == language }) return null
        val previous = playable.inheritedAudioIntent
        if (previous != null && previous.role != PlaybackAudioIntent.Role.MAIN) return null
        return PlaybackAudioIntent(language, PlaybackAudioIntent.Role.MAIN,
            previous?.takeIf { it.language == language }?.variant, requireDecodedMain = true,
            seriesLanguage = carriedLanguage(current, playable))
    }

    // A stall does not turn a verified one-off main track into the viewer's new
    // preference. The same viewer and choice must still permit it when reopening.
    fun reopening(current: AutomaticAccess, previous: PlaybackAudioIntent?, desired: PlaybackAudioIntent?,
                  preferredAudioOnly: Boolean): PlaybackAudioIntent? {
        if (previous?.mayUseOtherMain != true || desired == null) return desired
        return desired.copy(allowOtherMain = !preferredAudioOnly && accepts(current) &&
            desired.role == PlaybackAudioIntent.Role.MAIN && desired.language == previous.language)
    }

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

/** A direct resolver can return a link before the decoder discovers it is dead.
 * Keep the same three verified deliveries only for this publication and move forward once. */
internal class EpisodeDeliveries(
    private val publication: String,
    verified: List<StreamSource>,
    private val request: SourceRequestFence.Token? = null,
    private val opening: Playable? = null,
) {
    private val files = verified.take(BingeCandidates.LIMIT)
    val hasAlternates get() = files.size > 1

    fun owns(token: SourceRequestFence.Token?, active: String?) =
        request != null && request === token && active == publication

    fun carry(current: StreamSource, next: StreamSource, from: String?, to: String?,
              token: SourceRequestFence.Token?, active: String?) = takeIf {
        from != null && from == to && token?.targetId == to && owns(token, active) && continues(current, next, active)
    }

    // Only this prepared mount can use its pre-transport file as release evidence.
    // The player retains the actual transport and lease. Neither is reused for another file.
    fun witness(row: StreamSource, mounted: Playable, token: SourceRequestFence.Token?, active: String?) =
        opening?.takeIf {
            hasAlternates && owns(token, active) && token?.targetId == mounted.watchPartyVideoId &&
                it.mountIdentity != null && it.mountIdentity === mounted.mountIdentity &&
                row in files && row.url == it.url && !row.isTorrent && !row.isUsenet &&
                it.headers.isEmpty() && it.transportUrl == null && it.playbackLease == null && it.providerRenewal == null &&
                mounted.transportUrl != null && it.copy(transportUrl = mounted.transportUrl,
                    transportResolvedAtMs = mounted.transportResolvedAtMs, playbackLease = mounted.playbackLease) == mounted
        }

    // Every member was verified against the same mounted episode. A different file
    // hash can be a different group, never a reason to search beyond these rows.
    fun continues(current: StreamSource, next: StreamSource, active: String?): Boolean {
        val index = files.indexOf(current)
        return active == publication && index >= 0 && files.indexOf(next) > index &&
            current.sourceInstallation != null && next.sourceInstallation === current.sourceInstallation &&
            next.addon == current.addon && !next.isTorrent && !next.isUsenet && !next.url.isNullOrBlank() &&
            next.nativePlaybackToken != current.nativePlaybackToken && next.url != current.url &&
            (next.bingeGroup == current.bingeGroup || WatchedRelease.sameFileFamily(current, next) ||
                WatchedRelease.sameLanguageEdition(current, next))
    }

    fun next(current: StreamSource, active: String?, visible: List<StreamGroup>,
             pin: ResolvedPin? = null, failed: (StreamSource) -> Boolean): List<StreamGroup> {
        val group = visible.singleOrNull { group ->
            group.addon == current.addon && group.streams.any { it.sourceInstallation === current.sourceInstallation }
        } ?: return emptyList()
        val remaining = files.asSequence().filter {
            continues(current, it, active) && it in group.streams && !failed(it)
        }
        val next = if (pin == null) remaining.firstOrNull() else remaining.maxByOrNull {
            if (WatchedRelease.sameFileFamily(current, it)) StreamRanking.pinBonus(it, group.pinOrigin, pin) else 0
        }
        if (next == null) return emptyList()
        return listOf(group.copy(streams = listOf(next)))
    }
}

/** An exact stable release may open a main track with no language metadata. Never invent a language. */
internal fun PlayerState.acceptsEpisodeMain(mounted: Playable, preferred: String?, otherMain: Boolean = false): Boolean {
    if (mounted.mountIdentity == null || mounted.privateSession != null || mounted.audioUrl != null ||
        hasError || engineFallbackReason != null || seekPending ||
        startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
        startupEvidence != PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK) return false
    val track = audioTracks.singleOrNull { it.selected } ?: return false
    if (!track.fileAudio || audioTracks.count { it.id == track.id } != 1 ||
        PlaybackAudioIntent.fromTrack(track).role != PlaybackAudioIntent.Role.MAIN) return false
    // Both engines can publish a selected, unlabelled main track before decoder metadata.
    // An absent label says nothing about the language. A contradictory decoder still vetoes it.
    if (playbackAudioLanguage(track.lang) == null) {
        if (metadata.audioTrackId != null && metadata.audioTrackId != track.id ||
            track.channels > 0 && metadata.audioChannels > 0 && metadata.audioChannels != track.channels) return false
    } else if (metadata.audioCodec.isNullOrBlank() || !matchesDecodedAudio()) return false
    val languages = listOfNotNull(playbackAudioLanguage(track.lang), playbackAudioLanguage(metadata.audioLanguage))
    if (preferred == null || languages.all { it == preferred }) return true
    // The decoder can identify an unlabelled selection while the engine is
    // switching to a listed preferred track. Do not reveal the former in that gap.
    return otherMain && languages.distinct().size == 1 && !metadata.audioCodec.isNullOrBlank() && matchesDecodedAudio() &&
        audioTracks.none { it.fileAudio && playbackAudioLanguage(it.lang) == preferred &&
            PlaybackAudioIntent.fromTrack(it).role == PlaybackAudioIntent.Role.MAIN }
}

private val englishTag = Regex("""(?i)eng?(?:[-_][a-z]{2}|[-_][0-9]{3})?""")

private fun String?.confirmedTrackLanguage() = playbackAudioLanguage(this)?.takeIf {
    it != "en" || englishTag.matches(orEmpty())
}

private fun PlayerState.confirmedEpisodeLanguage(mounted: Playable, outgoing: Playable): String? {
    if (mounted.mountIdentity !== outgoing.mountIdentity || mounted.url != outgoing.url ||
        mounted.watchPartyVideoId != outgoing.watchPartyVideoId || outgoing.privateSession != null ||
        outgoing.audioUrl != null) return null
    val heard = audioTracks.singleOrNull { it.selected }?.lang.confirmedTrackLanguage() ?: return null
    return heard.takeIf { metadata.audioLanguage.confirmedTrackLanguage() == it && acceptsEpisodeMain(mounted, it) }
}

/** Only a positive English decoder receipt can authorise a change of episode-specific release group. */
internal fun PlayerState.confirmedEpisodeEnglish(mounted: Playable, outgoing: Playable): Boolean =
    confirmedEpisodeLanguage(mounted, outgoing) == "en"

/** One outgoing engine load. At natural EOF a decoder may clear its metadata before
 * announcing the end. An empty terminal snapshot alone can never establish a language. */
internal class EpisodeAudioReceipt(private val video: Playable) {
    private data class Confirmation(val load: Long, val revision: Long, val track: Int, val language: String)
    @Volatile private var confirmed: Confirmation? = null
    @Volatile private var priorMain: String? = null
    @Volatile private var current: (() -> PlayerState?)? = null

    // A preparation can outlive the progress tick. It receives this live check, not a
    // snapshot of a track, and loses access as soon as its decoder leaves composition.
    fun attach(read: () -> PlayerState?) { current = read }
    fun detach() { current = null; confirmed = null }
    fun heardLanguage(mounted: Playable) = current?.invoke()?.let { language(mounted, it) }
    fun acceptsCurrent(mounted: Playable) = heardLanguage(mounted) == "en"

    // Only a repair of this very file may use the outgoing engine's main
    // track. The next episode still requires a live decoder confirmation.
    fun beforeEngineFallback() {
        val state = current?.invoke() ?: return
        if (state.engineFallbackReason == null || video.mountIdentity == null) return
        priorMain = language(video, state.copy(engineFallbackReason = null, hasError = true))
    }

    fun repairLanguage(mounted: Playable): String? {
        val state = current?.invoke() ?: return null
        language(mounted, state)?.let { return it }
        if (video.mountIdentity !== mounted.mountIdentity || mounted.url != video.url ||
            mounted.watchPartyVideoId != video.watchPartyVideoId || mounted.privateSession != null ||
            mounted.audioUrl != null || state.seekPending || state.engineFallbackReason != null ||
            state.hasEnded || state.audioTracks.any { it.selected } ||
            state.metadata.audioLanguage != null || state.metadata.audioTrackId != null) return null
        return priorMain
    }

    private fun PlayerState.retainsTrack(receipt: Confirmation): Boolean {
        if (audioTracks.isEmpty()) return true
        val track = audioTracks.singleOrNull { it.selected } ?: return false
        return track.id == receipt.track && audioTracks.count { it.id == track.id } == 1 && track.fileAudio &&
            track.lang.confirmedTrackLanguage() == receipt.language &&
            PlaybackAudioIntent.fromTrack(track).role == PlaybackAudioIntent.Role.MAIN
    }

    fun observe(state: PlayerState) {
        if (state.hasPlaybackReceipt()) priorMain = null
        val previous = confirmed
        if (previous != null && previous.load == state.seekLoad && previous.revision == state.seekRevision &&
            !state.seekPending && state.engineFallbackReason == null && state.retainsTrack(previous) &&
            (state.metadata == PlaybackMetadata() || state.hasError && language(video, state) != null)) return
        confirmed = if (!state.hasPlaybackReceipt()) null else state.confirmedEpisodeLanguage(video, video)?.let {
            Confirmation(state.seekLoad, state.seekRevision, state.audioTracks.single { it.selected }.id, it)
        }
    }

    fun clear() { confirmed = null; priorMain = null }

    fun accepts(mounted: Playable, state: PlayerState) = language(mounted, state) == "en"

    private fun language(mounted: Playable, state: PlayerState): String? {
        val receipt = confirmed ?: return null
        if (receipt.load != state.seekLoad || receipt.revision != state.seekRevision ||
            video.mountIdentity !== mounted.mountIdentity || video.url != mounted.url ||
            video.watchPartyVideoId != mounted.watchPartyVideoId || state.engineFallbackReason != null ||
            state.seekPending || mounted.privateSession != null || mounted.audioUrl != null || !state.retainsTrack(receipt)) return null
        if ((state.hasEnded || state.hasError) && state.metadata == PlaybackMetadata()) return receipt.language
        // A transport error may follow a confirmed frame. It cannot establish a new receipt.
        if (state.hasError) return receipt.language.takeIf {
            state.metadata.audioTrackId == receipt.track && state.metadata.audioLanguage.confirmedTrackLanguage() == it &&
                (state.audioTracks.isEmpty() || state.matchesDecodedAudio())
        }
        return receipt.language.takeIf { state.confirmedEpisodeLanguage(mounted, video) == it }
    }
}

/** Captured from the accepted player. No pin, label or handle alone establishes a release. */
internal class WatchedRelease private constructor(
    val source: StreamSource,
    val target: String,
    val measuredHeight: Int,
    val language: String?,
    private val tier: Tier,
    private val playedContext: PlaybackContext?,
    private val renewal: ProviderRenewal?,
    private val floor: Int,
    private val watchedFile: StreamRanking.EpisodeFile,
    val observedOnly: Boolean,
    val stableDirectGroup: Boolean,
    val stablePeerGroup: Boolean,
    private val playedUrl: String,
    private val wantedAudio: String,
    private val mountedAudio: String,
    val providerEpisode: Boolean = false,
) {
    private enum class Tier { DIRECT, CACHED, PEER, OWNED }

    val verifiedEpisodeGroup get() = stableDirectGroup || stablePeerGroup || providerEpisode
    val requiresHeldTorrent get() = stablePeerGroup && tier == Tier.OWNED

    // Only the episode identity. The caller still checks delivery, viewer, audio and picture.
    fun matchesAirDate(row: StreamSource, next: Episode, detail: MetaDetail): Boolean? =
        matchesAirDate(row, next, detail, source, target)?.let {
            it && tier == Tier.DIRECT && stableDirectGroup && mountedEpisode(detail) != null &&
                playedUrl == source.url && clientHeadersAgree(row, true) && !sameFile(row)
        }

    // Call only on the live, verified publication. An opaque delivery alone
    // cannot relax a language requirement at the decoder.
    fun namedEpisode(row: StreamSource, next: Episode): Boolean {
        if (!verifiedEpisodeGroup || !alternateMainMatches(row)) return false
        val before = seriesPrefix(source.member() ?: return false) ?: return false
        val after = row.member() ?: return false
        return seriesPrefix(after)?.sameSeries(before) == true &&
            episodeFileClaim(after, DebridResolver.Episode(next.season, next.episode)) == true
    }

    // A different-language track on an uncredited, rotating upload needs the same
    // technical ending. Keep this check when the player tries a remaining delivery.
    private fun alternateMainMatches(row: StreamSource): Boolean {
        if (source.bingeGroup == row.bingeGroup ||
            source.languageGroup()?.family?.let { it == row.languageGroup()?.family } == true) {
            val team = watchedFile.team ?: return true
            return StreamRanking.episodeFile(row).team?.let { it == team } != false
        }
        val before = source.numberedFile() ?: return true
        return before.file.team != null || before == row.numberedFile() &&
            source.filename?.sameTechnicalEnding(row.filename.orEmpty()) == true
    }

    fun retryIntent(row: StreamSource, intent: PlaybackAudioIntent?) =
        if (intent?.mayUseOtherMain == true && !alternateMainMatches(row)) intent.copy(allowOtherMain = false) else intent

    // The display filter intentionally tolerates uncertain language tags. A retry
    // must also reapply the spoken-language evidence used for this publication.
    fun permitsRetryAudio(row: StreamSource, caption: String?, prefs: SourcePrefsSnapshot, intent: PlaybackAudioIntent?) =
        stableDirectGroup && row.groupAllows(prefs) && (!prefs.preferredAudioOnly &&
            retryIntent(row, intent)?.mayUseOtherMain == true || row.audioCompatible(true, wantedAudio, caption))

    fun matchesResolvedEpisode(video: Playable, row: StreamSource, next: Episode, detail: MetaDetail,
                               owner: ContinueWatchingOwner, open: EpisodePlaybackAccess): Boolean {
        if (renewal?.usenet == true && renewal.soleArticleVideo && mountedEpisode(detail) == null) return false
        if (providerEpisode && !stablePeerGroup && !row.isTorrent && !row.isUsenet) return false
        if ((providerEpisode && !stablePeerGroup || stableDirectGroup && row.isTorrent ||
                requiresHeldTorrent && open.cloud(row)) && (row.isTorrent || row.isUsenet)) {
            if (!video.matchesEpisodeOwner(next, detail, owner, held = true) ||
                !row.providerShape() || !row.providerRoute(open, source) || providerEdition(row, next.title) == null ||
                !row.provesProviderName(detail, next) || row.sameProviderFile(source) ||
                !video.providerMember(row, next.season, next.episode, owner.profileId,
                    premiere = SourceTitleMatch.year(detail.releaseInfo), caption = next.title)) return false
            val receipt = video.providerRenewal
            // The live torrent reader can open an existing transfer only. Its receipt
            // names the account, hash, selected episode, index and actual provider file.
            val existing = video.existingTorrent
            if (existing != null && !open.existing(existing)) return false
            if (receipt == null && existing == null && (row.isTorrent || episodeDelivery(video.url) != null) ||
                receipt != null && !open.owns(receipt)) return false
            val from = renewal
            if (from != null && (!open.owns(from) || receipt != null &&
                    (from.owner != receipt.owner || from.revision != receipt.revision ||
                        from.hash.equals(receipt.hash, true) != (from.transfer == receipt.transfer) ||
                        from.transfer == receipt.transfer && from.file.id == receipt.file.id))) return false
            return permitsPickedMember(verifiedMemberLabels(row, video), detail, next, source, target)
        }
        if (stableDirectGroup && row.url?.toHttpUrlOrNull()?.seriesFile(row) == true) {
            val previous = playedUrl.toHttpUrlOrNull() ?: return false
            val delivery = row.url?.toHttpUrlOrNull() ?: return false
            return previous.seriesFile(source) && delivery.sameFolder(previous) && samePickedTeam(source, row) &&
                delivery.encodedPath != previous.encodedPath && video.matchesDirectEpisode(row, next, detail, owner) &&
                episodeFileClaim(row.filename ?: return false, DebridResolver.Episode(next.season, next.episode)) == true
        }
        if (!stablePeerGroup) {
            if (!video.matchesDirectEpisode(row, next, detail, owner)) return false
            matchesAirDate(row, next, detail)?.let { return it }
            if (permits(video)) return true
            // A named HTTPS leaf can repeat the witnessed count. Check the
            // original, unmodified delivery against that count and the player
            // context against the catalogue. No redirect or selector can use it.
            val origin = mountedEpisode(detail) ?: return false
            val before = source.filename?.fileCount(detail.name) ?: return false
            val file = row.filename?.fileCount(detail.name) ?: return false
            val link = episodeDelivery(video.url) ?: return false
            return stableDirectGroup && tier == Tier.DIRECT && open.providerOwner == owner &&
                playedContext?.owner == video.playbackContext?.owner && playedContext?.nativeSessionRevision == owner.revision &&
                automaticSuccessor(detail.videos, target) == next &&
                source.sourceInstallation === row.sourceInstallation && source.addon == row.addon &&
                !source.bingeGroup.isNullOrBlank() && source.bingeGroup == row.bingeGroup && source.countedGroup() &&
                row.requestHeaders.isEmpty() && !row.isTorrent && !row.isUsenet &&
                (file.follows(before, origin, next) || before.matches(origin) &&
                    file.title == SourceTitleMatch.normalized(detail.name) && detail.confirmsCount(next, file.season, file.number)) &&
                link.pathSegments.last() == row.filename && link.query == null &&
                playedUrl.toHttpUrlOrNull()?.let { sameCountedDelivery(row, it, link) && it.encodedPath != link.encodedPath } == true &&
                (link.episodeLinkAgrees(file.coordinate.season, file.coordinate.episode) ||
                    link.episodeAddressAgrees(next.season, next.episode, file.coordinate))
        }
        if (requiresHeldTorrent && (!row.isTorrent || video.isTorrent)) return false
        if (!row.isTorrent) return video.matchesDirectEpisode(row, next, detail, owner)
        val voice = row.episodeAudio(true, wantedAudio, next.title, open.permitsOtherMain(wantedAudio) && namedEpisode(row, next))
            ?: return false
        if (!row.indexedEpisode(voice, next.title)) return false
        if (video.isTorrent) return row.plainPeer() && open.peerGrant(row) != null &&
            video.matchesEpisodeOwner(next, detail, owner) &&
            video.peerServer(row) == playedUrl.substringBeforeLast('/').substringBeforeLast('/')
        // Existing transfers are confirmed a second time by the native resolver. A badge, a
        // changed file, or an unauthenticated direct result cannot substitute for its receipt.
        val receipt = video.providerRenewal ?: return false
        val expected = DebridResolver.Episode(next.season, next.episode)
        val link = video.url.toHttpUrlOrNull() ?: return false
        if (requiresHeldTorrent) {
            val from = renewal?.takeIf(open.owns) ?: return false
            val samePack = from.hash.equals(receipt.hash, ignoreCase = true)
            if (from.owner != receipt.owner || from.revision != receipt.revision ||
                samePack != (from.transfer == receipt.transfer) || samePack && from.file.id == receipt.file.id) return false
        }
        return open.held(row) && open.owns(receipt) && video.matchesEpisodeOwner(next, detail, owner, held = true) &&
            !video.viaStreamingServer && video.headers.isEmpty() && !video.communityJsTransport &&
            link.ordinaryDelivery() && link.username.isEmpty() && link.password.isEmpty() && link.fragment == null &&
            video.url.currentDelivery(video.playbackContext) && receipt.identifies(row, expected, owner.profileId)
    }

    fun permits(playable: Playable): Boolean = !playable.isLive && !playable.isTrailer &&
        playable.url.isNotBlank() && playable.providerIsCurrent() && playable.isTorrent == (tier == Tier.PEER) &&
        (tier != Tier.OWNED || playable.providerRenewal === renewal) &&
        (tier != Tier.DIRECT || playable.url.currentDelivery(playable.playbackContext,
            sameFile = playable.playbackContext?.videoId == target) &&
            playable.transportUrl?.currentDelivery(playable.playbackContext) != false)

    private fun HttpUrl.opaqueSelector(): String? =
        if (episodeQuery() != EpisodeLinkQuery.Absent) null else
            (0 until querySize).firstOrNull { queryParameterName(it).equals("s", true) }?.let(::queryParameterValue)

    // Only the mounted member can witness an alternate series name. A candidate
    // or its redirect cannot teach us an alias by naming itself.
    private val watchedSeries: String? by lazy {
        val origin = playedContext?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
            ?: return@lazy null
        val file = source.member()?.takeIf { it.isVideoMember() } ?: return@lazy null
        if (episodeFileClaim(file, DebridResolver.Episode(origin.season!!, origin.episode!!)) != true) return@lazy null
        file.withoutMemberCredit()?.let(::seriesPrefix)
    }

    fun watchedSeriesFor(context: PlaybackContext?): String? {
        val origin = playedContext ?: return null
        if (context == null || context.owner != origin.owner || context.contentId != origin.contentId ||
            context.nativeSessionRevision != origin.nativeSessionRevision) return null
        return watchedSeries
    }

    private fun String.currentDelivery(context: PlaybackContext?, sameFile: Boolean = false): Boolean {
        val link = toHttpUrlOrNull() ?: return false
        if (sameFile && link.opaqueSelector() != playedUrl.toHttpUrlOrNull()?.opaqueSelector()) return false
        return link.episodeLinkAgrees(context, watchedSeriesFor(context)) &&
            NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } != true
    }

    // A server can correct a language line while rotating a link. The decoder
    // already heard this main track. Never extend its proof to another file.
    fun repeatsHeardFile(row: StreamSource, heard: String, prefs: SourcePrefsSnapshot): Boolean {
        val filename = source.filename ?: return false
        if (!stableDirectGroup || tier != Tier.DIRECT || wantedAudio != heard || prefs.isKids ||
            prefs.preferredAudioOnly && prefs.audioLanguages.isNotEmpty() &&
                prefs.audioLanguages.none { playbackAudioLanguage(it) == heard } ||
            source.sourceInstallation == null || row.sourceInstallation !== source.sourceInstallation ||
            row.addon != source.addon || row.filename != filename || (row.bingeGroup != source.bingeGroup &&
                source.languageGroup()?.let { it.family == row.languageGroup()?.family } != true) ||
            row.quality != source.quality || row.fileIdx != source.fileIdx || row.fileMustInclude != source.fileMustInclude ||
            row.requestHeaders.isNotEmpty() || row.liveEvidence || row.isUsenet || row.isTorrent || row.infoHash != null ||
            row.videoHash != source.videoHash || (source.videoSize ?: 0) <= 0 || row.videoSize != source.videoSize ||
            row.bingeGroup == source.bingeGroup && row.title == source.title && row.description == source.description) return false
        val before = playedUrl.toHttpUrlOrNull() ?: return false
        val after = row.url?.toHttpUrlOrNull() ?: return false
        if (!before.isHttps || !after.isHttps || after.host != before.host || after.port != before.port ||
            before.pathSegments.last() != filename || after.pathSegments.last() != filename) return false
        fun facts(text: String?) = text.orEmpty().lineSequence().filterNot { line ->
            val label = line.substringBefore(':').trim()
            (label.equals("Language", true) || label.equals("Audio", true)) &&
                tagLanguage(line.substringAfter(':', "").trim()) != null
        }.toList()
        return facts(source.title) == facts(row.title) && facts(source.description) == facts(row.description)
    }

    // A dead delivery can leave a different service or release of this episode.
    // This path requires an already presented file and its current decoded dialogue.
    // It never supplies a provider grant or lets a fresh listing teach us an alias.
    fun playingCopies(
        raw: List<StreamGroup>, visible: List<StreamGroup>, detail: MetaDetail, episode: Episode,
        prefs: SourcePrefsSnapshot, heard: String?, failed: (StreamSource) -> Boolean,
    ): List<StreamSource> {
        if (!stableDirectGroup || tier != Tier.DIRECT || playedContext == null ||
            heard != null && wantedAudio != heard || mountedEpisode(detail) != episode || source.requestHeaders.isNotEmpty() ||
            playedUrl != source.url || source.isUsenet || source.infoHash != null) return emptyList()
        val previous = source.filename ?: return emptyList()
        val series = watchedSeries ?: return emptyList()
        val before = previous.releaseTags()
        val from = episodeDelivery(playedUrl) ?: return emptyList()
        val expected = DebridResolver.Episode(episode.season, episode.episode)
        if (presentedName(source, episode.season, episode.episode) == null ||
            !from.validFor(source, expected, before, source.deliveryService(true), series, previous, episode.title,
                mountedAudio, allowExpired = true, active = true, namedTorBox = false)) return emptyList()
        val group = raw.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() && it.addon == source.addon } ?: return emptyList()
        val shown = StreamRanking.applyUserFilters(visible.filter { it.base == group.base && it.addon == group.addon },
            if (prefs.preferredAudioOnly) prefs.copy(preferredAudioOnly = false) else prefs).flatMap { it.streams }.toSet()
        data class Copy(val row: StreamSource, val release: Int, val height: Int, val distance: Long, val voice: Int)
        val copies = mutableListOf<Copy>()
        val watched = episodeBytes(source)
        for (row in group.streams) {
            val file = row.filename ?: continue
            val url = row.url ?: continue
            val link = episodeDelivery(url) ?: continue
            val token = row.nativePlaybackToken ?: continue
            if (row !in shown || row.addon != source.addon || row.sourceInstallation !== source.sourceInstallation ||
                url == playedUrl && file != previous || token == source.nativePlaybackToken ||
                row.isTorrent || row.isUsenet || row.infoHash != null ||
                row.requestHeaders.isNotEmpty() || row.fileIdx != source.fileIdx || row.fileMustInclude != source.fileMustInclude ||
                !sameSeriesName(source, row) || presentedName(row, episode.season, episode.episode) == null ||
                !url.currentDelivery(playedContext, sameFile = true) || failed(row)) continue
            val repeated = heard != null && repeatsHeardFile(row, heard, prefs)
            val evidence = if (repeated) row.copy(title = source.title, description = source.description,
                bingeGroup = source.bingeGroup) else row
            // The label can validate a delivery without inventing a decoded track.
            val language = heard ?: reportedLanguage(evidence) ?: wantedAudio
            if (!repeated && prefs.preferredAudioOnly && !StreamRanking.passesUserFilters(row, prefs) ||
                !evidence.directEpisode(language, episode.title) || !evidence.audioCompatible(true, language, episode.title) ||
                !evidence.groupAllows(prefs)) continue
            val tags = file.releaseTags()
            val exact = file == previous
            val team = before.team != null && tags.team == before.team
            if (prefs.isKids && !exact && !team) continue
            val fixed = !source.bingeGroup.isNullOrBlank() && source.fixedGroup() && row.bingeGroup == source.bingeGroup
            val family = source.languageFamily(language)?.let { it == row.languageFamily(language) } == true
            val height = tags.height ?: listedCopyHeight(row) ?: continue
            if (height < floor || !exact && ((if (before.grade == null || tags.grade == null)
                    !family || tags.height != before.height else tags.grade != before.grade) ||
                    tags.team == null || before.team == null || !fixed && !family && !(team && sameLanguageEdition(source, row)) ||
                    file.pictureTreatment() != previous.pictureTreatment() || supplement(row, episode.title) ||
                    file.isEpisodeSupplement(copyClip, episode.title)) ||
                exact && !source.videoHash.isNullOrBlank() && !row.videoHash.isNullOrBlank() &&
                    !source.videoHash.equals(row.videoHash, true) ||
                !link.validFor(evidence, expected, tags, row.deliveryService(true), series, file, episode.title,
                    language, allowExpired = false, active = true, namedTorBox = false)) continue
            val bytes = episodeBytes(row)
            if (bytes != null && watched != null && (bytes <= watched / 5 ||
                    exact && kotlin.math.abs(bytes - watched) > watched / 50)) continue
            // A repeated display handle is fine. A reused token or address with
            // different file claims cannot establish which member would be opened.
            if (raw.any { g -> g.streams.any { peer -> peer !== row &&
                    (peer.nativePlaybackToken == token || peer.url == url) &&
                    (g !== group || !com.vortx.android.profile.LastStreamStore.sameEpisodeCopy(row, peer))
                } }) continue
            val rank = if (repeated) 0 else upNextAudioRank(row, heard, episode, prefs) ?: continue
            val distance = copyDistance(bytes, watched)
            // A rotated delivery of the file wins even if its previous address was also listed.
            val order = when {
                exact -> if (url == playedUrl) 1 else 0
                team -> 2
                else -> 3
            }
            if (rank < 2) copies += Copy(row, order, height, distance, rank)
        }
        // Within a release tier, match the presented picture and size before using an audio label.
        return copies.sortedWith(compareBy({ it.release }, { it.height }, { it.distance }, { it.voice }))
            .map { it.row }.distinctBy { it.url }.take(BingeCandidates.LIMIT)
    }

    /** One eligible row only. Check uniqueness before any handle deduplication or quality scoring. */
    fun eligible(
        groups: List<StreamGroup>,
        successor: Episode?,
        cacheRevision: Long,
        releases: UsenetReleaseMemory.Snapshot,
        reopening: PlaybackAudioIntent? = null,
        playingCopy: Boolean = false,
        failed: (StreamSource) -> Boolean,
    ): List<StreamGroup> {
        // A newly supported provider file grants continuity only. It cannot
        // authorize an old token, a prepared request or a same-episode retry.
        if (providerEpisode && (source.isUsenet || successor != null ||
                tier != Tier.OWNED && accessTier(source, cacheRevision) != Tier.CACHED))
            return emptyList()
        // A stable direct release needs both complete file claims, including the mounted origin.
        // An exact same-episode retry still uses the original identity.
        if (source.bingeGroup.isNullOrBlank() || stablePeerGroup && !requiresHeldTorrent ||
            successor != null && verifiedEpisodeGroup ||
            observedOnly && !stableDirectGroup) return emptyList()
        if (tier == Tier.DIRECT) {
            if (playedUrl.toHttpUrlOrNull()?.episodeLinkAgrees(playedContext, watchedSeries) != true ||
                playedUrl != source.url && source.url?.toHttpUrlOrNull()?.episodeLinkAgrees(playedContext, watchedSeries) != true)
                return emptyList()
        }
        val group = groups.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() } ?: return emptyList()
        val expected = successor?.let { DebridResolver.Episode(it.season, it.episode) }
        val copy = playedContext?.takeIf {
            playingCopy && expected == null && tier == Tier.DIRECT && it.isSeriesEpisode && watchedSeries != null
        }
        val rows = group.streams.asSequence().filter { row ->
            row.sourceInstallation === source.sourceInstallation && !row.nativePlaybackToken.isNullOrBlank() &&
                source.bingeGroup == row.bingeGroup && !failed(row) &&
                StreamRanking.releaseVerdict(row, releases) != UsenetReleaseMemory.Verdict.DEAD &&
                (StreamRanking.knownResolution(row)?.let { quality(it) >= floor }
                    ?: (expected == null && stableDirectGroup && row == source)) &&
                (if (copy != null) row.nativePlaybackToken != source.nativePlaybackToken &&
                    row.directEpisode(wantedAudio) && row.audioCompatible(true, wantedAudio) &&
                    row.filename?.withoutMemberCredit()?.let(::seriesPrefix) == watchedSeries &&
                    presentedName(row, copy.season!!, copy.episode!!) != null
                else if (expected == null && stableDirectGroup && mountedAudio != wantedAudio && row == source)
                    reopening?.mayUseOtherMain == true && reopening.language == language
                else language != null && language == StreamRanking.continuityLanguage(row) ||
                    expected == null && stableDirectGroup && StreamRanking.continuityLanguage(row) == null &&
                        row.directEpisode(wantedAudio) && row.audioCompatible(true, wantedAudio)) &&
                (if (expected == null) sameFile(row) else distinctEpisode(row, expected, successor.title)) &&
                (if (expected == null && row.nativePlaybackToken == source.nativePlaybackToken) row == source
                else tier != Tier.OWNED && accessTier(row, cacheRevision) == tier)
        }
        // When the add-on groups different editions, an unlabelled row cannot win
        // solely because another team or a lower source was filtered out.
        // Several fresh links to the same independently proven bytes are interchangeable.
        // Only a confirmed playing episode may choose one. A repeated token remains ambiguous.
        val candidate = if (copy != null) rows.filter { row ->
            group.streams.count { it.nativePlaybackToken == row.nativePlaybackToken } == 1 &&
                row.url?.currentDelivery(playedContext, sameFile = true) == true
        }.minByOrNull { if (reportedLanguage(it) == wantedAudio) 0 else 1 }
        else if (expected == null) rows.singleOrNull() else {
            val candidates = rows.toList()
            val sizes = candidates.associateWith(::episodeBytes)
            val largest = sizes.values.filterNotNull().maxOrNull() ?: 0L
            val watched = episodeBytes(source)
            candidates.singleOrNull {
                watchedFile.accepts(StreamRanking.episodeFile(it), floor, candidates.size > 1) &&
                    !shortEpisode(sizes[it], watched, largest, matching = true)
            }?.takeIf { directFileAgrees(it, expected, successor.title) }
        }
        candidate ?: return emptyList()
        // A conflicting or expired query may veto a unique file, never break a tie.
        if (tier == Tier.DIRECT && expected == null && candidate.url?.currentDelivery(playedContext, sameFile = true) != true)
            return emptyList()
        return listOf(group.copy(streams = listOf(candidate)))
    }

    // A noncanonical video ID needs an actual player-owned catalogue binding. The same
    // check is used when retrying another delivery for that already selected episode.
    fun mountedEpisode(detail: MetaDetail): Episode? {
        val context = playedContext ?: return detail.automaticEpisode(target)
        // A mounted receipt can precede its catalogue. Confirm any archive year before advancing.
        if (renewal?.usenet == true && renewal.soleArticleVideo &&
            !matchesArticleVideo(source.filename ?: return null, renewal.file, renewal.episode ?: return null, true,
                SourceTitleMatch.year(detail.releaseInfo), detail.episodeForPick(target)?.title, source.videoSize,
                tapped = renewal.tappedArticle)) return null
        return detail.episodeForPick(target)?.takeIf {
            context.videoId == target && context.contentId == detail.id && context.type == detail.type.id &&
                context.hasExplicitSeason && context.hasExplicitEpisode &&
                context.season == it.season && context.episode == it.episode
        }
    }

    // Native routing attaches a no-op lease even to an HTTPS TorBox link.
    // A local producer can never act as the original or the replacement.
    private fun Playable.cloudDelivery() = playbackLease?.let {
        source.isUsenet && com.vortx.android.usenet.NativeNzbRouting.isCloudPlaceholder(it, url)
    } ?: true

    private fun ProviderRenewal.forArticle(row: StreamSource) = usenet && row.usenetUrls.any {
        com.vortx.android.debrid.TorBoxUsenetWait.key(it, row.usenetKnownHash).equals(hash, true)
    }

    // A repair borrows no play gesture. The accepted mount and live credential
    // choose the one service that may be asked for an already completed file.
    fun playingProviderService(mounted: Playable, account: DebridOwnerToken, revision: Long): DebridService? {
        if (!providerEpisode || revision < 0 || !mounted.providerIsCurrent() || mounted.mountIdentity == null ||
            mounted.watchPartyVideoId != target || mounted.playbackContext != playedContext ||
            mounted.url != playedUrl || mounted.providerRenewal !== renewal || mounted.isTorrent ||
            !mounted.cloudDelivery() || mounted.privateSession != null) return null
        val context = playedContext ?: return null
        val expected = DebridResolver.Episode(context.season ?: return null, context.episode ?: return null)
        if (renewal != null && (renewal.owner != account || renewal.revision != revision ||
                renewal.episode != expected || renewal.profile != context.owner.profileId)) return null
        val service = if (source.isUsenet) {
            val policy = source.sourceInstallation?.serviceRoutes ?: return null
            val accepted = renewal?.addonSelection ?: return null
            // Ordinary NZB resolution can also try local providers. Only a
            // cloud-only installation can promise the same TorBox account.
            if (mounted.torrentFile != null || !renewal.forArticle(source) ||
                !policy.admitsCloud() || !accepted.admitsCloud() ||
                policy.routes.addon || policy.routes.saved || policy.routes != accepted.routes ||
                policy.slot != accepted.slot || policy.slot != source.sourceInstallation.usenetRouteSlot) return null
            DebridService.TOR_BOX
        } else {
            val prior = mounted.torrentFile?.ref ?: return null
            if (!source.isTorrent || prior.owner != account || prior.credentialRevision != revision ||
                prior.url != mounted.url || !prior.infoHash.equals(source.torrentRouteHash(), true) ||
                prior.fileIdx != source.fileIdx || prior.episode != expected || prior.isNativeFile ||
                prior.progressiveSession != null ||
                renewal != null && (renewal.usenet || prior.service != DebridService.TOR_BOX ||
                    renewal.transfer != prior.torrentId || renewal.file.id != prior.fileId) ||
                prior.service == DebridService.PREMIUMIZE || !source.permitsDebrid(prior.service)) return null
            prior.service
        }
        return service.takeIf { source.agreesWithProvider(it) }
    }

    private fun StreamSource.agreesWithProvider(service: DebridService): Boolean {
        val badge = aliasService(this) ?: return false
        return badge.isEmpty() || badge.replace("_", "").equals(service.id, true)
    }

    // Reuse the installed provider's member, size, audio and duplicate checks,
    // but bind both sides to the actual presented episode. Never advance here.
    fun playingProviderCopies(
        raw: List<StreamGroup>, visible: List<StreamGroup>, detail: MetaDetail, episode: Episode,
        prefs: SourcePrefsSnapshot, releases: UsenetReleaseMemory.Snapshot, open: EpisodePlaybackAccess,
        service: DebridService, failed: (StreamSource) -> Boolean,
    ): List<StreamSource> {
        val viewer = open.providerOwner ?: return emptyList()
        val context = playedContext ?: return emptyList()
        val audio = open.mainAudio ?: return emptyList()
        if (!providerEpisode || prefs.isKids || mountedEpisode(detail) != episode || !source.agreesWithProvider(service) ||
            context.owner.profileId != viewer.profileId || context.owner.usesEngineHistory != viewer.usesEngineHistory ||
            context.nativeSessionRevision != viewer.revision || audio.role != PlaybackAudioIntent.Role.MAIN ||
            !audio.requireDecodedMain || audio.allowOtherMain || audio.language != wantedAudio) return emptyList()
        val installed = raw.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() && it.addon == source.addon } ?: return emptyList()
        return providerMembers(installed, visible, detail, episode, episode, prefs, releases, open, failed = { row ->
            failed(row) || !row.agreesWithProvider(service) || !sameSeriesName(source, row) ||
                row.filename?.isEpisodeSupplement(copyClip, episode.title) == true ||
                !row.audioCompatible(true, wantedAudio, episode.title) ||
                upNextAudioRank(row, wantedAudio, episode, prefs) !in 0..1
        })
    }

    // The new receipt must identify the selected row. A TorBox renewal on its
    // own cannot substitute for the existing-torrent reader's file evidence.
    fun permitsPlayingProvider(row: StreamSource, video: Playable, detail: MetaDetail, episode: Episode,
                               open: EpisodePlaybackAccess, service: DebridService): Boolean {
        val viewer = open.providerOwner ?: return false
        if (!source.agreesWithProvider(service) || !row.providerRoute(open, source) ||
            !providerEpisode || mountedEpisode(detail) != episode || !video.selectionIsCurrent() ||
            video.url == playedUrl || !video.cloudDelivery() || !row.agreesWithProvider(service)) return false
        if (source.isUsenet) {
            val fresh = video.providerRenewal ?: return false
            if (video.torrentFile != null || service != DebridService.TOR_BOX || !fresh.forArticle(row) ||
                fresh.hash.equals(renewal?.hash, true) ||
                fresh.addonSelection?.admitsCloud() != true || fresh.addonSelection.slot != renewal?.addonSelection?.slot ||
                fresh.addonSelection.routes != renewal.addonSelection?.routes) return false
        } else {
            val file = video.existingTorrent ?: return false
            val ref = video.torrentFile?.ref ?: return false
            if (service == DebridService.PREMIUMIZE || file.service != service || ref.service != service ||
                ref.url != file.url || ref.episode != file.episode || ref.owner != file.owner ||
                ref.credentialRevision != file.revision || !ref.infoHash.equals(file.hash, true) ||
                ref.fileId != file.file.id || ref.fileIdx != file.index || ref.isNativeFile ||
                ref.progressiveSession != null || ref.torrentId != video.providerRenewal?.transfer ||
                !file.file.matchesEpisodeListing(row.filename ?: return false, file.episode ?: return false)) return false
        }
        return matchesResolvedEpisode(video, row, episode, detail, viewer, open)
    }

    // Provider files are selected only on the live complete publication. The
    // installation and both numbered filenames supply the evidence, not the group.
    private fun providerMembers(group: StreamGroup, visible: List<StreamGroup>, detail: MetaDetail,
                                origin: Episode, next: Episode, prefs: SourcePrefsSnapshot,
                                releases: UsenetReleaseMemory.Snapshot, open: EpisodePlaybackAccess,
                                failed: (StreamSource) -> Boolean, deliberate: Boolean = false): List<StreamSource> {
        if (prefs.isKids) {
            // Only the mounted provider and its current viewer can continue a child's
            // numbered release. A direct link cannot grant a cloud or peer upgrade.
            val viewer = open.providerOwner ?: return emptyList()
            val context = playedContext ?: return emptyList()
            if (!providerEpisode || source.bingeGroup.isNullOrBlank() || !source.fixedGroup() ||
                watchedFile.team == null || watchedFile.grade == null ||
                context.owner.profileId != viewer.profileId || context.owner.usesEngineHistory != viewer.usesEngineHistory ||
                context.nativeSessionRevision != viewer.revision) return emptyList()
        }
        if (renewal?.let(open.owns) == false ||
            !source.provesProviderName(detail, origin) ||
            source.isTorrent && !open.cloud(source)) return emptyList()
        val shown = StreamRanking.applyUserFilters(visible.filter {
            it.base == group.base && it.addon == group.addon
        }, prefs).flatMap { it.streams }.toSet()
        val expected = DebridResolver.Episode(next.season, next.episode)
        val other = !prefs.isKids && !prefs.preferredAudioOnly && open.permitsOtherMain(wantedAudio)
        val ranks = mutableMapOf<StreamSource, Int>()
        for (row in group.streams) {
            if (!row.providerShape()) continue
            val edition = providerEdition(row, next.title) ?: continue
            val alternate = edition == ProviderEdition.ALTERNATE
            if (prefs.isKids && (alternate || !row.groupAllows(prefs) || StreamRanking.junkClass(row.title.lowercase()) != null ||
                    source.bingeGroup != row.bingeGroup &&
                    source.languageFamily(mountedAudio)?.let { it == row.languageFamily(wantedAudio) } != true)) continue
            if (alternate && source.bingeGroup.isNullOrBlank() && !deliberate ||
                !row.provesProviderName(detail, next) || !distinctEpisode(row, expected, next.title) || row.sameProviderFile(source) ||
                !row.providerRoute(open, source) || row.episodeAudio(true, wantedAudio, next.title, other && !alternate) == null ||
                StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD) continue
            val rank = upNextAudioRank(row, wantedAudio, next, prefs) ?: continue
            // Keep an unlabelled copy of the watched team before a labelled sibling.
            // Only the watched team may supply a one-off different main track.
            if (rank == 2 && (!other || alternate)) continue
            ranks[row] = releasePreference(!alternate, rank)
        }
        val candidates = ranks.keys.filter { row ->
            // Display-only confirmation may arrive between the raw and ranked publications.
            // Verify the exact account route without granting peer or submission access.
            val displayed = row in shown || row.isTorrent && shown.any {
                it.accountConfirmedCacheRevision != null && it.copy(accountConfirmedCacheRevision = null) == row &&
                    open.confirmedProvider(it)
            }
            displayed && !failed(row) && group.streams.none { peer ->
                val same = row.sameProviderFile(peer)
                val hash = !row.videoHash.isNullOrBlank() && row.videoHash.equals(peer.videoHash, true)
                (same || hash || peer.nativePlaybackToken == row.nativePlaybackToken) &&
                    (!same || peer !in ranks || peer.filename != row.filename || row.fileIdx != peer.fileIdx ||
                        peer.videoSize != null && row.videoSize != null && peer.videoSize != row.videoSize ||
                        !peer.videoHash.isNullOrBlank() && !row.videoHash.isNullOrBlank() && !hash)
            }
        }.distinctBy { it.nativePlaybackToken }
        val watched = episodeBytes(source)
        val bytes = candidates.associateWith(::episodeBytes)
        val largest = bytes.values.filterNotNull().maxOrNull() ?: 0L
        // A provider may return a labelled recap or a short anonymous clip before the episode.
        // A full-sized file can have that same caption in a different catalogue language.
        fun extra(row: StreamSource) = shorterSupplement(row, next.title, bytes[row], watched)
        // Repair already requires the same height and a compatible main voice.
        // Keep both cache and release tiers ahead of distance, and break size ties by voice.
        val repair = origin == next
        val order = memberOrder(clip = ::extra, unavailable = { cacheRank(it) > 0 },
            preference = { if (repair) ranks.getValue(it) / 2 else ranks.getValue(it) })
        return candidates.filterNot { row ->
            val size = bytes[row]
            size != null && size < SHORT_VIDEO_BYTES && supplement(row, next.title) ||
                !namedEpisode(row, next.title) && (shortEpisode(size, watched, largest, matching = true) ||
                    size != null && watched != null && size < SHORT_VIDEO_BYTES && size <= (watched - 1) / 5)
        }.sortedWith(if (repair) order.thenBy { copyDistance(bytes[it], watched) }.thenBy(ranks::getValue) else order)
    }

    private enum class ProviderEdition { WATCHED, ALTERNATE }

    // A direct-to-cloud upgrade still requires the watched team. Two files on the
    // same provider can also prove a sibling by their fixed family or verified indices.
    private fun providerEdition(row: StreamSource, caption: String): ProviderEdition? {
        if (!providerEpisode) return ProviderEdition.WATCHED.takeIf { samePickedTeam(source, row) }
        if (source.sourceInstallation == null || row.sourceInstallation !== source.sourceInstallation ||
            row.addon != source.addon) return null
        val before = source.filename ?: return null
        val after = row.filename ?: return null
        val tags = before.releaseTags()
        val next = after.releaseTags()
        if (tags.height == null || tags.height != next.height || !sameService(source, row) || after.junkMember()) return null
        if (tags.team != next.team) {
            val family = source.languageFamily(mountedAudio)?.let { it == row.languageFamily(wantedAudio) } == true
            val fixed = !source.bingeGroup.isNullOrBlank() && source.fixedGroup() &&
                (source.bingeGroup == row.bingeGroup || family)
            // The fixed family supplies an omitted source word, never a conflicting one.
            if (tags.team == null || next.team == null || !sameSeriesName(source, row) ||
                (if (tags.grade == null || next.grade == null) !family else tags.grade != next.grade) ||
                !row.audioCompatible(true, wantedAudio, caption) || supplement(row, caption) ||
                after.pictureTreatment()?.let { it != before.pictureTreatment() } == true) return null
            val indexed = source.bingeGroup.isNullOrBlank() && row.bingeGroup.isNullOrBlank() &&
                source.numberedPeer() && row.numberedPeer()
            return ProviderEdition.ALTERNATE.takeIf { fixed || indexed }
        }
        if (tags.grade != next.grade) return null
        if (tags.grade == null && watchedFile.grade != null &&
            StreamRanking.episodeFile(row).grade?.let { it != watchedFile.grade } == true) return null
        if (tags.team != null) return ProviderEdition.WATCHED
        // An unreadable credit (for example -FW) must keep its technical ending.
        fun ending(name: String): String? {
            val tail = name.episodeEnding() ?: name.absoluteAnimeFile()?.let { name.drop(it.suffixStart) } ?: return null
            return packHeight.find(tail)?.let { tail.drop(it.range.first) }
        }
        return ProviderEdition.WATCHED.takeIf { ending(before)?.equals(ending(after), ignoreCase = true) == true }
    }

    private fun StreamSource.provesProviderName(detail: MetaDetail, episode: Episode): Boolean {
        // The decoder already presented the origin. Only that installation can
        // establish a second spelling, never the file currently being offered.
        if (!isFeatureCandidate || liveEvidence || detail.episodeForPick(episode.id) != episode) return false
        val series = if (providerEpisode) source.filename?.withoutMemberCredit()?.let(::seriesPrefix) else null
        val check = EpisodeLabelCheck(detail, episode, watched = series,
                watchedListing = source.takeIf { repeatsListing(it) })
        val file = (if (providerEpisode) check.numberedMember(this) else check.provenMember(this)) ?: return false
        val reported = StreamRanking.episodeFile(this)
        val tags = file.releaseTags().let { if (providerEpisode && it.grade == null) it.copy(grade = reported.grade) else it }
        val label = file.numberedLabel()
        val ordinal = label.absoluteAnimeFile() != null
        if (ordinal != (source.filename?.numberedLabel()?.absoluteAnimeFile() != null)) return false
        if (ordinal) {
            if (!providerEpisode || !detail.mapsFirstSeasonOrdinal(episode) || !catalogueMember(this, detail.name)) return false
        } else if (episodeMarker.findAll(label).singleOrNull() == null) return false
        return file == member() && (tags.height ?: 0) >= floor && tags == reported &&
            !file.isEpisodeSupplement(supplementLabel, episode.title) &&
            !isEpisodeSupplement(seriesPrefix(file) ?: return false, SourceTitleMatch.normalized(detail.name), episode.title) &&
            permitsMemberLabels(this, episode, check) && listOfNotNull(title, description, quality).all { text ->
                text.lineSequence().all { tags.accepts(it.headingTags(file), floor) }
            }
    }

    private fun StreamSource.sameProviderFile(other: StreamSource): Boolean {
        if (fileIdx != null && other.fileIdx != null && fileIdx != other.fileIdx) return false
        if (isTorrent) return !infoHash.isNullOrBlank() && infoHash.equals(other.infoHash, true)
        return isUsenet && (!usenetKnownHash.isNullOrBlank() && usenetKnownHash.equals(other.usenetKnownHash, true) ||
            usenetUrls.any { it in other.usenetUrls })
    }

    private fun StreamSource.providerRoute(open: EpisodePlaybackAccess, from: StreamSource) = when {
        isUsenet -> from.isUsenet
        isTorrent -> !from.isUsenet && (from.isTorrent || StreamRanking.hasCachedBadge(this)) && open.cloud(this)
        else -> false
    }

    // A resolver can change its token, pack or server on each request.
    // Keep the provider and account portion of known routes bound to this viewer.
    private fun sameEpisodeRoute(prior: HttpUrl, link: HttpUrl): Boolean {
        if (prior.sameFolder(link)) return true
        fun route(url: HttpUrl): List<String>? {
            val parts = url.pathSegments
            val hash = parts.indexOfFirst(torrentHash::matches)
            return when {
                parts.first() == "resolve" && hash == 3 -> parts.take(3)
                parts.take(4) == listOf("api", "v1", "debrid", "playback") && hash == 4 -> parts.take(4)
                parts.first() == "streaming_provider" && hash == 4 -> parts.take(4)
                parts.take(2) == listOf("stremio", "torz") && hash == 7 ->
                    parts.take(5) + parts[5].substringBefore(':') + parts[6]
                parts.getOrNull(1) == "playback" && hash == 2 -> parts.take(2)
                parts.first() == "play" && parts.size == 3 -> parts.take(1)
                else -> null
            }
        }
        val before = route(prior)
        val after = route(link)
        if (before != null || after != null) return before == after
        return prior.pathSegments.dropLast(1) == link.pathSegments.dropLast(1)
    }

    private fun sameCountedDelivery(row: StreamSource, prior: HttpUrl, link: HttpUrl): Boolean {
        if (row === source) return true
        val before = countRoute(source)
        val next = countRoute(row)
        if (before == null && next == null) return link.distinctResolverMember(row, prior) &&
            (prior.sameFolder(link) || source.fixedGroup() && row.fixedGroup() && prior.query == null && link.query == null &&
                prior.pathSegments.last() == source.filename && link.pathSegments.last() == row.filename &&
                sameEpisodeRoute(prior, link))
        return before != null && next != null && before.host == next.host && before.folder == next.folder &&
            before.member != next.member && source.bingeGroup == row.bingeGroup &&
            (!source.fixedGroup() || samePickedTeam(source, row))
    }

    private fun MetaDetail.confirmsCount(next: Episode, season: Int?, number: Int): Boolean {
        val prefix = videos.filter { it.season in 1 until next.season }.groupBy { it.season }
        if (prefix.size != next.season - 1) return season == null &&
            number > (videos.filter { it.season == next.season }.maxOfOrNull { it.episode } ?: return false)
        if (prefix.values.any { entries ->
                entries.any { !it.hasExplicitSeason || !it.hasExplicitEpisode || it.queueBlocked || it.shuffleBlocked } ||
                    entries.map { it.episode }.sorted() != (1..entries.size).toList()
            } || prefix.values.flatten().map { it.id }.distinct().size != prefix.values.sumOf { it.size }) return false
        return (season == null || season == 1) && number == prefix.values.sumOf { it.size } + next.episode
    }

    // Learn the provider's count from this viewer's mounted file, never from
    // a history row. Keep the catalogue identity for progress and the player.
    private fun countedSuccessor(before: FileCount, group: StreamGroup, visible: List<StreamGroup>, detail: MetaDetail,
                                 origin: Episode, next: Episode, prefs: SourcePrefsSnapshot,
                                 releases: UsenetReleaseMemory.Snapshot, pin: ResolvedPin?,
                                 failed: (StreamSource) -> Boolean): List<StreamSource> {
        val previous = source.filename ?: return emptyList()
        val ordinary = before.matches(origin)
        if (before.qualifier != null && (origin.season != 1 || next.season != 1 ||
                before.qualifier.toIntOrNull()?.let { year ->
                    SourceTitleMatch.year(detail.releaseInfo)?.let { it != year }
                } == true)) return emptyList()
        if (origin.season == 1 && !before.compactFor(origin.season, origin.episode)) {
            if (before.season != null || before.number != origin.episode || !detail.mapsFirstSeasonOrdinal(origin) ||
                next.season == 1 && (!detail.mapsFirstSeasonOrdinal(next) || previous.absoluteAnimeFile() != null))
                return emptyList()
        } else if (!ordinary && (before.season == null || before.season == origin.season) &&
            before.number < origin.episode + origin.season - 1) return emptyList()
        if (automaticSuccessor(detail.videos, target) != next || mountedEpisode(detail) != origin ||
            detail.automaticEpisode(target) != origin || detail.automaticEpisode(next.id) != next) return emptyList()
        val watched = playedUrl.toHttpUrlOrNull() ?: return emptyList()
        val service = source.deliveryService(true)
        val edition = previous.releaseTags().retaining(watchedFile)
        val height = source.memberHeight() ?: return emptyList()
        val show = SourceTitleMatch.normalized(detail.name)
        fun valid(row: StreamSource, file: FileCount, episode: Episode, link: HttpUrl, voice: String): Boolean {
            val name = row.filename ?: return false
            val tags = name.releaseTags().retaining(StreamRanking.episodeFile(row))
            if (row.isTorrent || row.isUsenet || row.bingeGroup.isNullOrBlank() || !row.countedGroup() || row.requestHeaders.isNotEmpty() ||
                row.member() != name || !link.ordinaryDelivery() || link.port != 443 ||
                !sameCountedDelivery(row, watched, link) || link.query != null ||
                link.pathSegments.last().let { it != name && !opaqueId.matches(it) } ||
                !row.consistentService(service) || row.deliveryService(true) != service ||
                name.junkMember() || supplement(row, episode.title) || row.isEpisodeSupplement(show, show, episode.title) ||
                listOfNotNull(row.title, row.quality, row.description).any { field ->
                    field.lineSequence().any { line ->
                        val label = line.displayLabel(name)
                        label != name && (!displayClaimsAgree(label, name, file.coordinate) ||
                            "$label.mkv".fileCount(detail.name)?.let { it.number != file.number } == true ||
                            seriesPrefix(label)?.let { !it.sameSeries(show) } == true)
                    }
                }) return false
            return link.validFor(row, file.coordinate, tags, service, seriesPrefix(name) ?: show, name, episode.title, voice,
                allowExpired = row === source, active = true, namedTorBox = false, counted = true, asked = episode)
        }
        val rows = group.streams.filter { it.sourceInstallation === source.sourceInstallation && it.addon == source.addon }
            .mapNotNull { row -> row.filename?.fileCount(detail.name)?.let { row to it } }
        // An explicit different coordinate requires independent catalogue proof.
        // Without a count on the mounted file, a sole bare ordinal may stand
        // only when it cannot name another episode in the requested season.
        var single: Int? = null
        if (ordinary) {
            if (rows.any { it.second.matches(next) }) return emptyList()
            val offered = rows.filter { it.first.bingeGroup == source.bingeGroup && it.second.title == show }
                .map { it.second.season to it.second.number }.distinct().singleOrNull() ?: return emptyList()
            if (!detail.confirmsCount(next, offered.first, offered.second)) return emptyList()
            single = offered.second
        }
        if (!valid(source, before, origin, watched, mountedAudio)) return emptyList()
        val shown = StreamRanking.applyUserFilters(visible.filter { it.base == group.base && it.addon == group.addon }, prefs)
            .flatMap { it.streams }.toSet()
        val bytes = episodeBytes(source) ?: 0L
        val candidates = rows.mapNotNull { (row, file) ->
            val same = row.bingeGroup == source.bingeGroup
            val catalogue = file.matches(next) && file.title == show && before.title.isNotEmpty()
            val follows = if (ordinary) file.number == single && file.title == show else file.follows(before, origin, next)
            if (!catalogue && !(same && follows)) return@mapNotNull null
            val link = row.url?.toHttpUrlOrNull() ?: return@mapNotNull null
            val name = row.filename ?: return@mapNotNull null
            val tags = name.releaseTags().retaining(StreamRanking.episodeFile(row))
            val size = episodeBytes(row)
            if (row !in shown || failed(row) || row.nativePlaybackToken.isNullOrBlank() ||
                !row.groupAllows(prefs) || !row.audioCompatible(true, wantedAudio, next.title, counted = true) ||
                !row.directEpisode(wantedAudio, next.title, counted = true) || !sameService(source, row) ||
                StreamRanking.reportsCacheMiss(row) || StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD ||
                !distinctEpisode(row, file.coordinate, next.title) || link.encodedPath == watched.encodedPath ||
                row.memberHeight() != height || quality(height) < floor || name.pictureTreatment() != previous.pictureTreatment() ||
                size != null && size < 100_000_000L && (bytes == 0L || size <= bytes / 4) ||
                !catalogue && !ordinary && (tags.team != edition.team || tags.grade != edition.grade) ||
                prefs.isKids && (tags.team != edition.team || tags.grade != edition.grade) ||
                !same && (prefs.isKids || !catalogue || tags.team == null || tags.grade == null) ||
                edition.grade != null && tags.grade != null && tags.grade < edition.grade ||
                !valid(row, file, next, link, wantedAudio) || group.streams.any { peer ->
                    peer !== row && (peer.nativePlaybackToken == row.nativePlaybackToken ||
                        peer.url?.toHttpUrlOrNull()?.let { it.host == link.host && it.encodedPath == link.encodedPath } == true ||
                        !row.videoHash.isNullOrBlank() && row.videoHash.equals(peer.videoHash, true))
                }) return@mapNotNull null
            row
        }
        val team = endingTeam(previous)
        return candidates.sortedWith(compareBy<StreamSource> { it.bingeGroup != source.bingeGroup }
            .thenBy { it.filename?.fileCount(detail.name)?.matches(next) == true }
            .thenByDescending { StreamRanking.pinBonus(it, group.pinOrigin, pin) }
            .thenByDescending { team != null && endingTeam(it.filename) == team }).take(BingeCandidates.LIMIT)
    }

    /** A complete refreshed publication is the only place an episode-specific group can change.
     * Inspect the unfiltered rows before intersecting with the viewer's admitted display rows. */
    fun freshEpisode(
        raw: List<StreamGroup>, visible: List<StreamGroup>, detail: MetaDetail, next: Episode,
        prefs: SourcePrefsSnapshot, observedEnglish: Boolean, releases: UsenetReleaseMemory.Snapshot,
        picked: ManualEpisodeTarget? = null, open: EpisodePlaybackAccess? = null,
        plan: EpisodeAdvance? = null, deliberate: Boolean = false, pin: ResolvedPin? = null,
        failed: (StreamSource) -> Boolean,
    ): List<StreamGroup> {
        val stable = verifiedEpisodeGroup
        val provider = providerEpisode && (!stablePeerGroup || open?.cloud?.invoke(source) == true)
        val wrapped = !source.isTorrent && !source.isUsenet && source.wrappedPerFile()
        if (wrapped && !stableDirectGroup) return emptyList()
        val origin = if (picked == null) detail.automaticEpisode(target) else mountedEpisode(detail)
        if (origin == null) return emptyList()
        val countedOrigin = if (stableDirectGroup && open != null && source.countedGroup() &&
            !source.bingeGroup.isNullOrBlank()) source.filename?.fileCount(detail.name) else null
        val dated = stableDirectGroup && open != null && source.filename?.let(airStamp::containsMatchIn) == true
        val mounted = if (mountedAudio != wantedAudio) source.fileAudioEvidence(wantedAudio, origin.title) else source
        if (provider) {
            if (open == null || mountedEpisode(detail) != origin) return emptyList()
        } else if (stablePeerGroup) {
            // A verified direct or already held file can upgrade a peer. None is resolved early.
            if (open == null || requiresHeldTorrent &&
                    (renewal?.let(open.owns) != true || !playedUrl.currentDelivery(playedContext))) return emptyList()
        } else if (tier != Tier.DIRECT || !stable && (language != "en" || !observedEnglish) ||
            playedUrl != source.url || !mounted.directEpisode(mountedAudio, origin.title,
                counted = countedOrigin != null || dated, minimum = floor)) return emptyList()
        if (!provider && !mounted.audioCompatible(stable, mountedAudio, origin.title, checkGroup = false, counted = countedOrigin != null || dated)) return emptyList()
        if (picked == null && detail.automaticEpisode(next.id) != next) return emptyList()
        // Kids can only continue the mounted, filtered release at actual playback.
        // No peers, upgrades from direct to cloud, or pre-reads.
        if (prefs.isKids && (!stableDirectGroup && !provider || open == null || StreamRanking.junkClass(source.title.lowercase()) != null ||
                !StreamRanking.passesUserFilters(source, prefs))) return emptyList()
        if (picked != null) {
            if (!stable || !picked.accepts(detail, target, next.id) || detail.episodeForPick(next.id) != next ||
                playedContext == null && detail.automaticEpisode(next.id) != next) return emptyList()
        } else if (plan != null) {
            if (!stable || !plan.accepts(detail.videos, target, next.id, deliberate)) return emptyList()
        } else if (automaticSuccessor(detail.videos, target) != next) return emptyList()
        val group = raw.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() && it.addon == source.addon } ?: return emptyList()
        if (provider) {
            val files = providerMembers(group, visible, detail, origin, next, prefs, releases,
                open ?: return emptyList(), failed, deliberate = picked != null || deliberate)
            return if (files.isEmpty()) emptyList() else listOf(group.copy(streams = files))
        }
        val previous = source.member() ?: return emptyList()
        val viewer = open?.providerOwner
        if (countedOrigin != null && viewer != null && playedContext != null &&
            playedContext.owner.profileId == viewer.profileId &&
            playedContext.owner.usesEngineHistory == viewer.usesEngineHistory && playedContext.nativeSessionRevision == viewer.revision) {
            val counted = countedSuccessor(countedOrigin, group, visible, detail, origin, next, prefs, releases, pin, failed)
            if (counted.isNotEmpty()) return listOf(group.copy(streams = counted))
        }
        val exact = namedSuccessors(group, visible, detail, origin, next, prefs, releases, open, pin, failed, previous)
        if (exact.isNotEmpty() || !stableDirectGroup || tier != Tier.DIRECT || prefs.isKids ||
            viewer == null || playedContext == null || playedContext.owner.profileId != viewer.profileId ||
            playedContext.owner.usesEngineHistory != viewer.usesEngineHistory ||
            playedContext.nativeSessionRevision != viewer.revision || mountedEpisode(detail) != origin ||
            open.mainAudio?.role != PlaybackAudioIntent.Role.MAIN && !prefs.preferredAudioOnly) return exact
        val other = otherEpisodeCopies(group, visible, detail, origin, next, prefs, releases, failed)
        return if (other.isEmpty()) emptyList() else listOf(group.copy(streams = other))
    }

    // Only after exhausting the watched release on this live installation.
    // A change of team or source (WEB, disc, broadcast) is not a change
    // of episode. Require an independently named file on the original route.
    private fun otherEpisodeCopies(group: StreamGroup, visible: List<StreamGroup>, detail: MetaDetail,
                                   origin: Episode, next: Episode, prefs: SourcePrefsSnapshot,
                                   releases: UsenetReleaseMemory.Snapshot, failed: (StreamSource) -> Boolean): List<StreamSource> {
        val previous = source.filename ?: return emptyList()
        val watched = episodeDelivery(playedUrl) ?: return emptyList()
        val show = SourceTitleMatch.normalized(detail.name)
        val before = previous.fileCount(detail.name)
        fun direct(row: StreamSource, name: String, link: HttpUrl) =
            !row.isTorrent && !row.isUsenet && !row.liveEvidence && !row.isMediaServer && row.vortxProvider == null &&
                row.isFeatureCandidate && !row.communityJsTransport && row.requestHeaders.isEmpty() &&
                row.fileIdx == null && row.infoHash == null && row.fileMustInclude == null &&
                !row.nativePlaybackToken.isNullOrBlank() && !row.bingeGroup.isNullOrBlank() &&
                !StreamRanking.reportsCacheMiss(row) && StreamRanking.isCachedSource(row) &&
                link.query == null && row.member() == name &&
                (link.pathSegments.last() == name || link.sameFolder(watched) && opaqueId.matches(link.pathSegments.last()))
        val pack = source.bracketPack(true)
        if (!source.fixedGroup() && pack == null || !direct(source, previous, watched) ||
            before?.title != show && source.datedMember(origin.season, origin.episode) == null) return emptyList()
        val shown = StreamRanking.applyUserFilters(visible.filter { it.base == group.base && it.addon == group.addon }, prefs)
            .flatMap { it.streams }.toSet()
        val priorSize = episodeBytes(source)
        val expected = DebridResolver.Episode(next.season, next.episode)
        val copies = group.streams.filter { row ->
            if (row.sourceInstallation !== source.sourceInstallation || row.addon != source.addon ||
                row !in shown || failed(row) || row.nativePlaybackToken == source.nativePlaybackToken ||
                (if (pack == null) !row.fixedGroup() else row.bracketPack(true) == null) ||
                !source.videoHash.isNullOrBlank() && source.videoHash.equals(row.videoHash, true) ||
                !row.groupAllows(prefs) || !sameService(source, row) ||
                StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD) return@filter false
            val name = row.filename ?: return@filter false
            val link = episodeDelivery(row.url ?: return@filter false) ?: return@filter false
            val size = episodeBytes(row) ?: return@filter false
            if (name == previous || !direct(row, name, link) || link.host != watched.host ||
                !sameEpisodeRoute(watched, link) || !link.distinctResolverMember(row, watched) ||
                link.encodedPath == watched.encodedPath || quality(row.memberHeight() ?: 0) < floor ||
                name.junkMember() || supplement(row, next.title) || row.isEpisodeSupplement(show, show, next.title) ||
                size < 100_000_000L && (priorSize == null || size <= priorSize / 4) ||
                !row.audioCompatible(true, wantedAudio, next.title, checkGroup = false, counted = true)) return@filter false
            matchesAirDate(row, next, detail)?.let { return@filter it }
            val file = name.fileCount(detail.name) ?: return@filter false
            if (file.title != show || !file.matches(next) || before == null ||
                !before.matches(origin) && !before.compactFor(origin.season, origin.episode) &&
                    !detail.confirmsCount(origin, before.season, before.number) ||
                !permitsPickedMember(row, detail, next, source, target) ||
                !row.directEpisode(wantedAudio, next.title, minimum = floor)) return@filter false
            link.validFor(row, expected, StreamRanking.episodeFile(row), row.deliveryService(true),
                show, name, next.title, wantedAudio, allowExpired = false, active = true, namedTorBox = false)
        }
        return copies.sortedWith(compareBy<StreamSource> { upNextAudioRank(it, wantedAudio, next, prefs) ?: 3 }
            .thenBy { it.bingeGroup != source.bingeGroup }
            .thenBy { endingTeam(it.filename) != endingTeam(previous) }
            .thenBy { it.memberHeight() != source.memberHeight() }).take(BingeCandidates.LIMIT)
    }

    private fun namedSuccessors(group: StreamGroup, visible: List<StreamGroup>, detail: MetaDetail,
                                origin: Episode, next: Episode, prefs: SourcePrefsSnapshot,
                                releases: UsenetReleaseMemory.Snapshot, open: EpisodePlaybackAccess?,
                                pin: ResolvedPin?, failed: (StreamSource) -> Boolean, previous: String): List<StreamGroup> {
        val stable = verifiedEpisodeGroup
        val wrapped = !source.isTorrent && !source.isUsenet && source.wrappedPerFile()
        val expected = DebridResolver.Episode(next.season, next.episode)
        val viewer = open?.providerOwner
        val uncredited = previous.withoutMemberCredit() ?: return emptyList()
        val absolute = previous.numberedLabel().absoluteAnimeFile() != null
        if (absolute && !detail.mapsFirstSeasonOrdinal(origin)) return emptyList()
        val ordinalAllowed = absolute && detail.mapsFirstSeasonOrdinal(next)
        val current = DebridResolver.Episode(origin.season, origin.episode)
        val anonymous = stableDirectGroup && source.opaqueMember(previous)
        val catalogue = SourceTitleMatch.normalized(detail.name)
        val series = seriesPrefix(previous) ?: if (anonymous) catalogue else return emptyList()
        val originName = if (uncredited == previous) series else seriesPrefix(uncredited) ?: return emptyList()
        val headings = EpisodeHeadings(detail.name, originName, source, detail.releaseInfo, seasonYear(detail, next.season),
            if (origin.season == next.season) next.season else 0)
        val plainOrdinal = absolute && !previous.startsWith('[')
        if (plainOrdinal && (!stableDirectGroup || !source.fixedGroup() && source.bracketPack(true) == null ||
                source.filename != previous ||
                series != catalogue || open == null)) return emptyList()
        val witnessed = stableDirectGroup && !anonymous && source.filename == previous &&
            source.requestHeaders.isEmpty() && previous.isVideoMember()
        val previousLabels = listOfNotNull(source.title, source.quality, source.description)
        if (!anonymous && episodeFileClaim(previous, current) != true || previousLabels.any {
                !it.consistentSeries(series, current.season, catalogue, previous, witnessed, origin.title) ||
                    !displayClaimsAgree(it, previous, current)
            }) return emptyList()
        val numbered = if (stableDirectGroup && open != null && !prefs.isKids) source.numberedFile()?.takeIf {
            it.series.sameSeries(catalogue) &&
                (watchedFile.team == null || it.file.team == watchedFile.team)
        } else null
        val edition = (numbered?.file ?: previous.releaseTags()).retaining(watchedFile)
        val service = source.deliveryService(stable)
        val otherServices = source.otherServiceBadges()
        val played = playedUrl.toHttpUrlOrNull() ?: return emptyList()
        // An installed add-on may already be playing a public HTTP file. Require
        // explicit platform permission at live playback, never for preparation.
        val plain = stableDirectGroup && !played.isHttps && !played.homeAddress()
        if (plain && (!played.plainFile(source) || open?.permitsCleartext?.invoke(played.host) != true ||
                source.filename != previous || edition.height == null || edition.grade == null || edition.team == null))
            return emptyList()
        // A cached Torrentio reply uses the same member twice. Require the original
        // installation, a live handoff and the mounted route before considering a pair.
        val torBoxFile = if (stableDirectGroup && !prefs.isKids && open != null &&
            (open.mainAudio?.role == PlaybackAudioIntent.Role.MAIN || prefs.preferredAudioOnly && open.mainAudio == null) &&
            playedContext != null && mountedEpisode(detail) == origin &&
            group.base.toHttpUrlOrNull()?.let {
                it.isHttps && it.host == played.host && it.port == played.port &&
                    it.username.isEmpty() && it.password.isEmpty() && it.fragment == null
            } == true) played.cachedTorBoxMember(source)?.takeIf {
                it.series.sameSeries(catalogue) && it.file.team != null && it.file.team == edition.team
            } else null
        val torBoxEdition = torBoxFile?.let { previous.torBoxEdition() }
        if (!source.consistentService(service) || !stablePeerGroup &&
            !played.validFor(source, current, edition, service, series, previous, origin.title, mountedAudio,
                allowExpired = true, active = open != null, namedTorBox = torBoxEdition != null)) return emptyList()
        val cloud = if (!stableDirectGroup || open == null || source.requestHeaders.isNotEmpty() ||
            group.streams.none { it.isTorrent && StreamRanking.hasCachedBadge(it) }) emptyList()
        else providerMembers(group, visible, detail, origin, next, prefs, releases, open, failed)
        fun cloudOnly() = if (cloud.isEmpty()) emptyList() else listOf(group.copy(streams = cloud))
        val rows = group.streams.filter { it.sourceInstallation === source.sourceInstallation }
        val family = if (stable) source.fileFamily() else null
        val bracketPack = if (stableDirectGroup && open != null && !prefs.isKids) source.bracketPack() else null
        val repeatedList = stableDirectGroup && rows.any { row ->
            row.nativePlaybackToken == source.nativePlaybackToken || row.url?.toHttpUrlOrNull()?.let {
                it.host == played.host && it.pathSegments == played.pathSegments && it.requestFile() == played.requestFile()
            } == true
        }
        val identified = hashSetOf<StreamSource>()
        val exact = hashSetOf<StreamSource>()
        val variants = hashSetOf<StreamSource>()
        val languageRanks = hashMapOf<StreamSource, Int>()
        val alternates = hashSetOf<StreamSource>()
        val extras = hashSetOf<StreamSource>()
        val competing = hashSetOf<StreamSource>()
        val shorts = hashSetOf<StreamSource>()
        val uncertainVersion = hashSetOf<StreamSource>()
        val learnedNames = hashSetOf<StreamSource>()
        val translatedHeading = hashSetOf<StreamSource>()
        val sameEnding = hashSetOf<StreamSource>()
        val knownCopies = hashSetOf<StreamSource>()
        val fixed = stableDirectGroup && source.fixedGroup()
        val watchedEnding = if (fixed) previous.episodeEnding() else null
        val watchedTreatment = previous.pictureTreatment()
        val reportedHeight = source.memberHeight()
        val languageFamily = if (fixed) source.languageFamily(mountedAudio) else null
        val missingOrigin = source.bingeGroup.isNullOrBlank()
        // Only the current player can exhaust a release. An add-on's other groups
        // never grant a background read, a new provider request or a peer route.
        val otherGroups = hashSetOf<StreamSource>()
        val canChangeGroup = witnessed && !absolute && viewer != null && playedContext != null &&
            playedContext.owner.profileId == viewer.profileId && playedContext.owner.usesEngineHistory == viewer.usesEngineHistory &&
            playedContext.nativeSessionRevision == viewer.revision && mountedEpisode(detail) == origin &&
            played.ordinaryDelivery() && played.port == 443 && edition.team != null && edition.grade != null &&
            edition.height != null && torBoxEdition == null && bracketPack == null
        val changedDelivery = hashSetOf<StreamSource>()
        val independent = if (stableDirectGroup && !prefs.isKids && series.sameSeries(catalogue) &&
            source.filename == previous && !anonymous) source.independentEdition() else null
        val mayUseOtherMain = stable && !anonymous && !prefs.preferredAudioOnly && open?.permitsOtherMain(wantedAudio) == true
        val otherAudio = hashSetOf<StreamSource>()
        val candidates = rows.filter { row ->
            val height = row.memberHeight()
            val torrent = stablePeerGroup && row.isTorrent
            val upgrade = stablePeerGroup && !torrent
            val held = torrent && open?.held?.invoke(row) == true
            if (requiresHeldTorrent && !held) return@filter false
            // A group can be absent on either side. Verify the two numbered files
            // independently. Neither a shared host nor an add-on label proves an edition.
            val missing = missingOrigin || row.bingeGroup.isNullOrBlank()
            val link = if (torrent) null else row.url?.toHttpUrlOrNull() ?: return@filter false
            val moved = row.bingeGroup == source.bingeGroup && link != null &&
                (played.host != link.host || played.playbackRoute() != link.playbackRoute())
            val numberedPair = if (missing || moved) independent?.let { before ->
                row.independentEdition()?.takeIf { before.accepts(it, maxOf(before.height ?: floor, floor), multiple = true) }
            } else null
            if (missing && (played.homeAddress() || link?.homeAddress() == true) &&
                (open == null || link == null || !link.sameFolder(played) ||
                    !played.isHttps && !open.permitsCleartext(played.host))) return@filter false
            // Without an add-on group the two numbered files must establish
            // their own release. Only a current viewer gesture may try another
            // named team, and only after checking the heard audio below.
            val indexed = missing && torrent && source.numberedPeer() && row.numberedPeer() &&
                source.sourceInstallation === row.sourceInstallation && sameService(source, row)
            val tappedPeer = indexed && !requiresHeldTorrent && open?.peerGrant(row) != null &&
                (open.mainAudio?.role == PlaybackAudioIntent.Role.MAIN ||
                    open.mainAudio == null && previous.sameTechnicalEnding(row.filename.orEmpty()) &&
                        edition.team == row.filename?.releaseTags()?.team) &&
                sameSeriesName(source, row)
            val peerPair = indexed && (samePickedTeam(source, row) || tappedPeer &&
                (edition.team != null && row.filename?.releaseTags()?.team != null ||
                    edition.team == null && previous.sameTechnicalEnding(row.filename.orEmpty())))
            if (missing && numberedPair == null && !peerPair || !missing && wrapped && open == null) return@filter false
            if (numberedPair != null && link != null && (played.unnamedMember(source) || link.unnamedMember(row)) &&
                (open == null || prefs.isKids || !played.sameFolder(link) || played.encodedPath == link.encodedPath ||
                    !samePickedTeam(source, row))) return@filter false
            val changedFile = stable && !missing && row.bingeGroup != source.bingeGroup
            val languageChange = changedFile && languageFamily != null &&
                (row.bingeGroup == languageFamily || row.bingeGroup.startsWith("$languageFamily|"))
            val rotating = changedFile && !languageChange
            val separate = rotating && (family == null || row.fileFamily() != family)
            val paired = separate && numbered != null && numbered == row.numberedFile()
            val indexedPair = bracketPack != null && !missing && !changedFile && row.bracketPack() == bracketPack &&
                played.encodedPathSegments[2] == link?.encodedPathSegments?.getOrNull(2)
            if (row.addon != source.addon || row.nativePlaybackToken.isNullOrBlank() || !stable && row.stableGroup() ||
                !missing && !torrent && !indexedPair && row.wrappedPerFile() && (!wrapped || !changedFile &&
                    (numbered == null || link == null || !played.sameIndexedPack(row, link, numbered))) ||
                !missing && !changedFile && stable && !source.stableGroup() && family == null && !indexedPair ||
                rotating && row.bingeGroup.equals(source.bingeGroup, ignoreCase = true) ||
                separate && !paired && !canChangeGroup || !row.groupAllows(prefs)) return@filter false
            val audio = if (mayUseOtherMain && fixed && !changedFile) row.fileAudioEvidence(wantedAudio, next.title) else row
            val voice = audio.episodeAudio(stable, wantedAudio, next.title, mayUseOtherMain) ?: return@filter false
            val badge = row.deliveryService(stable)
            val services = otherServices + row.otherServiceBadges()
            if (services.size > 1 || services.isNotEmpty() &&
                (service != StreamRanking.ServiceProvider.UNKNOWN || badge != StreamRanking.ServiceProvider.UNKNOWN))
                return@filter false
            val unknown = StreamRanking.ServiceProvider.UNKNOWN
            // Independent matching members can omit a service badge. All positive
            // claims, including ones in the delivery path, must still agree.
            val unlabelled = service != badge && (badge == unknown || service == unknown) &&
                (numberedPair != null || !prefs.isKids && fixed && !changedFile && open != null &&
                    edition.team != null && edition.grade != null && edition.height != null &&
                    source.filename == previous && row.filename != null && link != null &&
                    link.host == played.host && link.port == played.port && link.scheme == played.scheme &&
                    link.pathSegments.lastOrNull() == row.filename && played.pathSegments.lastOrNull() == previous &&
                    StreamRanking.mediaFileTags(row.filename) == edition)
            val deliveryService = if ((upgrade || unlabelled) && service == unknown) badge else service
            // A simple heading can omit the service or disagree with the actual file. Only the
            // same installed release delivered on the mounted origin can use this last choice.
            if (audio !== row) {
                val to = row.url?.toHttpUrlOrNull() ?: return@filter false
                val before = StreamRanking.mediaFileTags(previous)
                if (voice == wantedAudio || !played.ordinaryDelivery() || played.host != to.host || played.port != to.port ||
                    source.requestHeaders.isNotEmpty() || played.pathSegments.last() != previous || source.filename != previous ||
                    before.team == null || before.grade == null || before.height == null ||
                    before != StreamRanking.mediaFileTags(row.filename.orEmpty()) ||
                    badge != deliveryService && badge != StreamRanking.ServiceProvider.UNKNOWN) return@filter false
            } else if (badge != deliveryService && !unlabelled) return@filter false
            if (languageChange && row.languageFamily(voice) != languageFamily ||
                !(if (torrent) row.indexedEpisode(voice, next.title) else audio.directEpisode(voice, next.title)) ||
                stable && !row.stableGroup() && !row.sharedPackMember(voice, next.title) ||
                StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD ||
                !row.consistentService(deliveryService) ||
                height != null && quality(height) < floor ||
                !distinctEpisode(row, expected, next.title) || !stable && !directFileAgrees(row, expected, next.title)) return@filter false
            val declared = StreamRanking.continuityLanguage(row)
            if (stable) languageRanks[row] = when {
                row.hasSingleLanguageLabel(wantedAudio, series, next.title) &&
                    !mixedAudio.containsMatchIn(StreamRanking.signature(row)) -> 0
                row.hasLanguageOption(wantedAudio, series, next.title) -> 1
                (declared ?: row.memberLanguage() ?: row.groupLanguage()) == wantedAudio &&
                    !mixedAudio.containsMatchIn(StreamRanking.signature(row)) -> 0
                row.languageGroup()?.codes?.contains(wantedAudio) == true -> 1
                else -> 2
            }
            if (!stable && (declared == null && prefs.preferredAudioOnly && source.bingeGroup != row.bingeGroup &&
                    !row.hasLanguageOption("en", series, next.title) || !observedOnly && declared == language && source.bingeGroup == row.bingeGroup))
                return@filter false
            val member = row.member() ?: return@filter false
            val uncreditedMember = member.withoutMemberCredit() ?: return@filter false
            val projected = member.numberedLabel()
            val ordinal = projected.absoluteAnimeFile() != null
            if (ordinal && !ordinalAllowed || plainOrdinal && (!ordinal ||
                row.filename != member || changedFile || seriesPrefix(member) != series || member.startsWith('[')))
                return@filter false
            val file = when {
                paired -> numbered.file
                numberedPair != null -> numberedPair
                else -> member.releaseTags().retaining(StreamRanking.episodeFile(row))
            }
            if (paired && file.team == null) {
                if (previous.sameTechnicalEnding(member)) sameEnding.add(row)
                else if (voice != wantedAudio) return@filter false
            }
            val prefix = seriesPrefix(member)
            val name = if (uncreditedMember == member) prefix else seriesPrefix(uncreditedMember)
            val different = prefix != null && !prefix.sameSeries(series)
            // The watched file is the only alias witness. A leading team can also
            // change on opaque sibling links if both rows verify the same fixed family.
            val pairedNames = different && witnessed && fixed && (!changedFile || languageChange) && !missing && !prefs.isKids &&
                row.filename == member && row.requestHeaders.isEmpty() && link != null && link.ordinaryDelivery() &&
                link.host == played.host && link.port == played.port && played.isHttps &&
                edition.team != null && file.team != null && edition.height != null && edition.height == file.height
            val namedLinks = pairedNames && link.pathSegments.lastOrNull() == member && played.pathSegments.lastOrNull() == previous
            val catalogueCopy = namedLinks && !changedFile && name == catalogue && headings.hasLongerName &&
                file.team == edition.team && file.grade == edition.grade
            val credits = pairedNames && !ordinal && previous.startsWith('[') && member.startsWith('[') && name == originName &&
                (namedLinks || languageFamily != null && row.languageFamily(voice) == languageFamily &&
                    played.port == 443 && played.sameFolder(link) && played.encodedPath != link.encodedPath &&
                    played.query == null && link.query == null && opaqueId.matches(played.pathSegments.last()) &&
                    opaqueId.matches(link.pathSegments.last()))
            if (different && !catalogueCopy && !credits) return@filter false
            val memberSeries = if (different) prefix else series
            val named = name != null && (catalogueCopy || headings.admits(name, row, ordinal, projected != member)) &&
                episodeFileClaim(member, expected) == true
            if (headings.hasLongerName && !catalogueCopy) learnedNames.add(row)
            if ((numberedPair != null || peerPair) && (!named || row.filename != member)) return@filter false
            if (plain && (!named || changedFile || file != edition || member != row.filename || link == null ||
                    !link.plainFile(row) || !played.samePlainOrigin(link))) return@filter false
            if (wrapped && (!named || file.height != edition.height)) return@filter false
            if (voice != wantedAudio) {
                if (!named) return@filter false
                otherAudio.add(row)
            }
            if (!clientHeadersAgree(row, open != null) || source.clientHeaders() && (!named || anonymous)) return@filter false
            if (member.pictureTreatment()?.let { it != watchedTreatment } == true)
                return@filter false
            if (name != null && !catalogueCopy && !headings.sameSeriesSpelling(name)) uncertainVersion.add(row)
            val declaredExtra = row.isEpisodeSupplement(memberSeries, catalogue, next.title)
            if ((absolute || missing) && declaredExtra || member.namesEvent(next.title) ||
                member.isEpisodeSupplement(supplementLabel, next.title) || row.packSupplement(next.title)) return@filter false
            if (declaredExtra) extras.add(row)
            if (member.isEpisodeSupplement(shortLabel, next.title)) shorts.add(row)
            if (member.isEpisodeSupplement(competingLabel, next.title)) competing.add(row)
            if (torBoxEdition != null && (!named || member == previous || row in extras || row in competing || row in shorts || link == null ||
                    link.host != played.host || changedFile && (fixed || row.fixedGroup()) ||
                    member.torBoxEdition() != torBoxEdition || link.cachedTorBoxMember(row) != torBoxFile ||
                    link.encodedPathSegments[2] != played.encodedPathSegments[2])) return@filter false
            if (torBoxEdition == null && link != null && !link.distinctResolverMember(row, played)) return@filter false
            // Prefer an identical release suffix when neither team's tag is readable.
            // This only orders otherwise eligible deliveries and cannot establish a match.
            if (watchedEnding != null && !changedFile && edition.team == null && file.team == null &&
                watchedEnding.equals(member.episodeEnding(), true)) sameEnding.add(row)
            // Missing resolution can defer only to the measured player admission on
            // the same fixed, explicitly named edition. Never infer a new family or team.
            if ((height == null || reportedHeight == null) && (!fixed || changedFile || !named || anonymous ||
                    file.team == null || file.grade == null || file.team != edition.team || file.grade != edition.grade))
                return@filter false
            // A reply containing the mounted file may be the previous episode's whole list.
            // A new opaque handle in such a reply cannot identify a different episode.
            if (named || link?.namesEpisode(expected) == true ||
                listOfNotNull(row.title, row.description).any { episodeFileClaim(it, expected) == true }) identified.add(row)
            else if (repeatedList) return@filter false
            val otherGroup = separate && !paired || rotating && file.team != edition.team
            if (otherGroup) {
                if (!canChangeGroup || !named || row.filename != member || !member.isVideoMember() ||
                    row.isTorrent || row.isUsenet || row.requestHeaders.isNotEmpty() || link == null ||
                    !link.ordinaryDelivery() || link.port != 443 || prefs.isKids && link.host != played.host ||
                    file.team == null || file.grade != edition.grade || file.height == null || voice != wantedAudio ||
                    !sameSeriesName(source, row) || !sameService(source, row) || StreamRanking.reportsCacheMiss(row) ||
                    member.junkMember() || declaredExtra || supplement(row, next.title)) return@filter false
                otherGroups.add(row)
            }
            if (prefs.isKids && (!named || link == null ||
                changedFile && !otherGroup && (!languageChange || voice != wantedAudio ||
                    file.team == null || file.grade == null) ||
                link.host != played.host && (file.team == null || file.grade == null) ||
                StreamRanking.junkClass(row.title.lowercase()) != null ||
                link.port != played.port || link.scheme != played.scheme || file.grade != edition.grade ||
                file.team != edition.team && (link.host != played.host || file.grade == null ||
                    file.height != edition.height || !otherGroup && (changedFile || languageFamily == null ||
                        row.languageFamily(voice) != languageFamily) ||
                    !witnessed || !played.ordinaryDelivery() || !link.ordinaryDelivery() || row.requestHeaders.isNotEmpty() ||
                    row.filename != member || voice != wantedAudio || !sameSeriesName(source, row) ||
                    declaredExtra || supplement(row, next.title)))) return@filter false
            if (languageChange) {
                if (open == null || !named || link == null || !played.ordinaryDelivery() || !link.ordinaryDelivery() ||
                    played.port != link.port || played.host != link.host &&
                    (link.port != 443 || !previous.isVideoMember() || !member.isVideoMember() ||
                        source.requestHeaders.isNotEmpty() || row.requestHeaders.isNotEmpty())) return@filter false
                variants.add(row)
            }
            val otherTeam = file.team != null && edition.team != null && file.team != edition.team
            val relatedWeb = stable && edition.grade == webDownload && file.grade == webRip
            // A verified language suffix may appear or disappear without changing the
            // fixed family. A different team must still prove the same series and grade.
            val alternate = open != null && (fixed && !missing || tappedPeer || otherGroup) &&
                (!changedFile || otherGroup || languageChange && sameSeriesName(source, row) && !supplement(row, next.title) && !declaredExtra) &&
                otherTeam && named && !anonymous && row !in otherAudio && !member.junkMember() &&
                (edition.grade != null && file.grade != null && file.grade >= edition.grade ||
                    (edition.grade == null || file.grade == null) && file.height == edition.height &&
                        // If the team and language suffix both changed, two ungraded
                        // names need independent full-episode evidence on both sides.
                        (!changedFile || edition.grade != null || file.grade != null ||
                            source.featureName() != null && row.featureName() != null) &&
                        (credits && !changedFile || fixed && languageFamily != null &&
                            row.languageFamily(voice) == languageFamily && sameSeriesName(source, row)))
            if (changedFile && !alternate && (file.grade != edition.grade || file.team != edition.team)) return@filter false
            if (stable && !alternate && (otherTeam ||
                    numberedPair == null && !relatedWeb && file.grade != null && edition.grade != null && file.grade != edition.grade)) return@filter false
            if (file.grade == edition.grade && file.team == edition.team) exact.add(row)
            if (fixed && !changedFile && named && row in exact && (file.team != null || row in sameEnding) &&
                file.grade != null && file.height != null && file.height == edition.height && source.filename == previous &&
                played.pathSegments.lastOrNull() == previous && row.filename == member && link?.pathSegments?.lastOrNull() == member)
                knownCopies.add(row)
            if (alternate) alternates.add(row)
            val expectedFile = when {
                alternate -> edition.copy(team = file.team, grade = file.grade)
                relatedWeb -> edition.copy(grade = file.grade)
                else -> edition
            }
            if (stableDirectGroup && link != null && (played.host != link.host || played.port != link.port ||
                    played.scheme != link.scheme)) {
                // A fresh add-on response can rotate CDNs for a named file. No credential headers,
                // local origins, arbitrary ports or opaque single-component targets move with it.
                if (open == null && numberedPair == null || !named || !played.ordinaryDelivery() || !link.ordinaryDelivery() ||
                    played.host == link.host || link.port != 443 || !previous.isVideoMember() || !member.isVideoMember() ||
                    source.requestHeaders.isNotEmpty() ||
                    row.requestHeaders.isNotEmpty() || link.pathSegments.size == 1 &&
                    episodeFileClaim(link.pathSegments.last(), expected) != true) return@filter false
                if (open == null) changedDelivery.add(row)
            }
            if (upgrade && (!named || link == null || !link.ordinaryDelivery() || link.port != 443 ||
                    row.requestHeaders.isNotEmpty() || row !in exact)) return@filter false
            if (torrent && !held && (!row.plainPeer() || open?.peerGrant(row) == null)) return@filter false
            val sameRoute = stableDirectGroup && link != null && played.host == link.host &&
                played.pathSegments.dropLast(1) == link.pathSegments.dropLast(1)
            val labels = listOfNotNull(row.title, row.quality, row.description)
            val proven = witnessed && named && row.filename == member && row.requestHeaders.isEmpty()
            if (labels.any { !it.consistentSeries(memberSeries, expected.season, catalogue, member, proven, next.title) }) return@filter false
            when (headings.match(row)) {
                EpisodeHeadings.Match.CONFLICT -> return@filter false
                EpisodeHeadings.Match.UNFAMILIAR -> {
                    val witnessedName = series.sameSeries(catalogue) || EpisodeHeadings.labels(row).all {
                        val heading = EpisodeHeadings.edition(it)
                        heading.spacedTitle(series) || heading.spacedTitle(catalogue)
                    }
                    if (!proven || prefix != series || !witnessedName || changedFile && file.team == null)
                        return@filter false
                    if (row !in exact || file.team == null) uncertainVersion.add(row)
                    translatedHeading.add(row)
                }
                EpisodeHeadings.Match.PLAIN -> Unit
            }
            (named || sameRoute && row.opaqueMember(member) && (anonymous || link.pathSegments.size > 1)) &&
                row.quality?.let { episodeFileClaim(it, expected) } != false &&
                labels.all { field ->
                    field.lineSequence().all {
                        expectedFile.accepts(it.headingTags(member), floor)
                    }
                } &&
                expectedFile.accepts(file, floor, multiple = !stable) &&
                (stable || watchedFile.accepts(file, floor, multiple = true)) &&
                encoderTeam(previous) == encoderTeam(member) &&
                (link == null || link.validFor(row, expected, file, deliveryService, memberSeries, member, next.title, voice,
                    allowExpired = stable, active = open != null, namedTorBox = torBoxEdition != null))
        }
        if (candidates.isEmpty() || !stable && candidates.size != 1) return cloudOnly()
        // My audio (#117) hides positive mismatches only. A missing or mixed tag is not a mismatch.
        val shown = StreamRanking.applyUserFilters(visible.filter { it.base == group.base && it.addon == group.addon }, prefs)
            .flatMap { it.streams }.toSet()
        // A failed or repeated delivery of the same episode cannot invalidate its siblings.
        // Check contrary identity claims in the raw batch before deduplicating visible deliveries.
        val sizes = candidates.associateWith(::episodeBytes)
        val largest = sizes.values.filterNotNull().maxOrNull() ?: 0L
        val watched = episodeBytes(source) ?: 0L
        // "Previously On" or "The Interview" can be the episode's actual title.
        // A full episode in an eligible language can beat a supplement of the
        // watched team. A hidden, failed or tiny alternate cannot displace it.
        val full = candidates.filter { it in shown && it !in otherAudio && it !in extras && it !in shorts &&
            !failed(it) && !shortEpisode(sizes[it], watched, largest, it in exact) }
        val ordinary = full.any { it !in competing }
        val ordinaryEdition = full.any { it in exact && it !in competing }
        // A much larger pack or remux says little about whether a translated title
        // on the watched edition is an extra. Compare against a normal episode too.
        val comparable = full.any { row ->
            val bytes = sizes[row]
            row !in competing && (bytes == null || bytes - bytes / 2 <= watched)
        }
        for (row in candidates) {
            val size = sizes[row] ?: 0L
            val short = size in 1..(watched / 2)
            // The catalogue may use a translation. A full-size title on the watched
            // edition is still an episode. A technical tag or a second label is not a title.
            val label = when {
                row !in exact || row in competing && row in shorts -> null
                row in competing -> competingLabel
                row in shorts -> shortLabel
                else -> null
            }
            val suspect = if (label != null &&
                row.filename?.isEpisodeSupplement(label, next.title, allowTranslation = true) == false) {
                when {
                    size == 0L -> ordinaryEdition || ordinary &&
                        row.filename?.let(::episodeTitle)?.let(::captionCore) != captionCore(SourceTitleMatch.normalized(next.title))
                    watched > 0L -> size < watched - watched / 2 && (comparable || size <= watched / 4)
                    else -> size < SHORT_VIDEO_BYTES && ordinary
                }
            } else row in shorts && (short || full.isNotEmpty()) || row in competing && ordinary
            if (isExtra(size, largest, watched, suspect, row.filename?.let(::episodeTitle), next.title)) extras.add(row)
        }
        val verified = candidates.toSet()
        // Even a qualified alternate team with the wanted or unknown language
        // is preferable to a copy that advertises only a different main track.
        val rotating = stableDirectGroup && (missingOrigin || candidates.any {
            it.bingeGroup.isNullOrBlank() || !fixed && it.bingeGroup != source.bingeGroup
        })
        val keepOrder = rotating && prefs.useAddonOrder
        // The mounted episode disproved this group's sole language label. Rank
        // its otherwise unlabelled exact copies as unknown, after all admission checks.
        val uncertainAudio = if (mountedAudio != wantedAudio && source.groupLanguage() == mountedAudio &&
            source.audioCompatible(true, wantedAudio, origin.title, checkGroup = false))
            otherAudio.filterTo(hashSetOf()) { it in knownCopies && it.bingeGroup == source.bingeGroup &&
                it.audioCompatible(true, wantedAudio, next.title, checkGroup = false) } else emptySet()
        val order = memberOrder<StreamSource>(
            clip = { it in extras && (it in shorts || it in competing || supplement(it, next.title)) },
            short = { it in extras },
            unavailable = { it in otherGroups },
            preference = { row -> when {
                row in otherAudio && row !in uncertainAudio -> 4
                keepOrder || pin != null || rotating && edition.team == null -> 0
                row in learnedNames || row in uncertainVersion -> 3
                else -> releasePreference(row !in alternates, if ((languageRanks[row] ?: 2) < 2) 0 else 1)
            } },
        ).thenBy { it in learnedNames }
            .thenBy { it in uncertainVersion }.thenByDescending {
            if (rotating || it in otherGroups) StreamRanking.pinBonus(it, group.pinOrigin, pin) else 0
        }.thenBy { it in otherAudio }.thenBy {
            when (it) {
                in alternates -> 4
                !in identified -> 3
                in variants -> if (it in exact && (languageRanks[it] ?: 2) < 2) 0 else 1
                in exact -> 0
                else -> 2
            }
        }.thenBy { rotating && !keepOrder && it !in sameEnding }
            .thenBy { if (keepOrder) 0 else languageRanks[it] ?: 2 }.thenBy { it in translatedHeading }
            .thenBy { fixed && it !in sameEnding }.thenBy { it in changedDelivery }
        if (stablePeerGroup && candidates.none { !it.isTorrent && it !in otherAudio && it in shown && !failed(it) }) {
            // A preferred or unlabelled file already held by the viewer may outrank a
            // different-language direct upgrade. Never create a peer job for that choice.
            val direct = candidates.any { !it.isTorrent && it in shown && !failed(it) }
            val chosen = candidates.filter { it.isTorrent }.sortedWith(order).firstOrNull { row ->
                if (direct && (row in otherAudio || open?.held?.invoke(row) != true)) return@firstOrNull false
                val displayed = row in shown || open?.held?.invoke(row) == true && shown.any {
                    it.accountConfirmedCacheRevision != null && it.copy(accountConfirmedCacheRevision = null) == row
                }
                displayed && !failed(row) && group.streams.none { other ->
                    val sameFile = row.infoHash.equals(other.infoHash, true) && row.fileIdx == other.fileIdx
                    val sameVideo = !row.videoHash.isNullOrBlank() && row.videoHash.equals(other.videoHash, true)
                    val sameToken = row.nativePlaybackToken == other.nativePlaybackToken
                    (sameToken || sameVideo) && !sameFile || sameFile && (other !in verified ||
                        !row.videoHash.isNullOrBlank() && !other.videoHash.isNullOrBlank() && !sameVideo ||
                        row.videoSize != null && other.videoSize != null && row.videoSize != other.videoSize)
                }
            }
            if (chosen != null) return listOf(group.copy(streams = listOf(chosen)))
            if (!direct) return emptyList()
        }
        val tokens = hashSetOf<String>()
        val paths = hashSetOf<Pair<String, List<String>>>()
        val previousPath = played.pathSegments.dropLastWhile(String::isEmpty)
        val orderedFiles = candidates.sortedWith(order).filter { row ->
            // Preparation cannot compare a different team's playable episode. Leave
            // an apparent sample or a weak, unfamiliar listing for the live choice.
            if (open == null && (row in extras || row in translatedHeading && row !in exact ||
                    sizes[row]?.let { it in 1L until 100_000_000L && it <= watched / 4 } == true)) return@filter false
            if (row in otherGroups && (row in extras ||
                    sizes[row]?.let { it in 1L until 100_000_000L && it <= watched / 4 } == true)) return@filter false
            if ((row in alternates || row in otherGroups) && paths.size >= BingeCandidates.LIMIT ||
                row !in shown || failed(row)) return@filter false
            val link = row.url?.toHttpUrlOrNull() ?: return@filter false
            val token = row.nativePlaybackToken ?: return@filter false
            val path = link.pathSegments.dropLastWhile(String::isEmpty)
            if (NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } == true ||
                path == previousPath && (link.requestFile() == null || link.requestFile() == played.requestFile()) ||
                token in tokens || (link.host to path) in paths) return@filter false
            val collision = group.streams.any { peer ->
                if (peer === row) return@any false
                val sameDelivery = peer.nativePlaybackToken == token || peer.url?.toHttpUrlOrNull()?.let {
                    it.host == link.host && it.pathSegments.dropLastWhile(String::isEmpty) == path &&
                        it.requestFile() == link.requestFile()
                } == true
                val sameHash = !row.videoHash.isNullOrBlank() && row.videoHash.equals(peer.videoHash, true)
                val sameTorrent = !stable && (peer.bingeGroup.equals(row.bingeGroup, true) ||
                    peer.infoHash.equals(row.bingeGroup?.substringAfter('|'), true))
                if (!sameDelivery && !sameHash && !sameTorrent) return@any false
                val separateCopies = !sameDelivery && sameHash && row in knownCopies && peer in knownCopies &&
                    row.filename == peer.filename && row.infoHash.equals(peer.infoHash, true)
                peer !in verified || sameDelivery && !sameHash && !row.videoHash.isNullOrBlank() &&
                    !peer.videoHash.isNullOrBlank() || !separateCopies && (sameDelivery || sameHash) &&
                    row.videoSize != null && peer.videoSize != null && row.videoSize != peer.videoSize
            }
            if (collision) return@filter false
            tokens.add(token)
            paths.add(link.host to path)
            true
        }
        // Preparation retains the existing origin if it already supplies the best
        // copy. A different host can still win, but never initiates a background read.
        val deliveries = if (changedDelivery.isEmpty() || orderedFiles.firstOrNull() in changedDelivery)
            orderedFiles else orderedFiles.filterNot { it in changedDelivery }
        if (deliveries.isEmpty()) return cloudOnly()
        val admitted = preferPicture(deliveries, StreamRanking.episodePicture(previous), prefs, pin != null) { row ->
            if (row !in exact || row in extras || row in otherGroups || row in uncertainVersion || row in translatedHeading || row in variants) null
            else if (row in otherAudio) 3 else languageRanks[row]
        }
        if (cloud.isNotEmpty()) {
            // Both lists already passed their own transport and visibility checks. Rank the
            // full releases together, so a direct recap cannot outrank the actual episode.
            val combined = admitted + cloud
            val bytes = combined.associateWith(::episodeBytes)
            val largestCopy = bytes.values.filterNotNull().maxOrNull() ?: 0L
            val clips = combined.filterTo(hashSetOf()) { row ->
                val size = bytes[row]
                row in extras || shorterSupplement(row, next.title, size, watched) ||
                    !namedEpisode(row, next.title) && shortEpisode(size, watched, largestCopy, row !in alternates)
            }
            val audio = combined.associateWith { upNextAudioRank(it, wantedAudio, next, prefs) ?: 3 }
            val ranked = combined.sortedWith(memberOrder<StreamSource>(
                clip = { it in clips && supplement(it, next.title) }, short = { it in clips },
                preference = { releasePreference(it !in alternates && it !in cloud ||
                    it in cloud && samePickedTeam(source, it), audio.getValue(it)) },
                unavailable = { cacheRank(it) > 0 },
            ))
            return listOf(group.copy(streams = ranked))
        }
        val size = source.videoSize
        if (size == null || size <= 0 || knownCopies.size < 2) return listOf(group.copy(streams = admitted))
        // A provider can report a rounded size or even a whole pack. Only reorder independent
        // deliveries of one confirmed member, keeping every other slot and language priority.
        val ordered = admitted.toMutableList()
        val byName = admitted.indices.filter { admitted[it] in knownCopies }.groupBy { admitted[it].filename }
        for (positions in byName.values) {
            if (positions.size < 2) continue
            val copies = positions.map(admitted::get)
            if (copies.mapNotNull { it.videoHash?.lowercase() }.distinct().size > 1 ||
                copies.mapNotNull { it.infoHash?.lowercase() }.distinct().size > 1) continue
            val closest = copies.sortedWith(order.thenBy { row ->
                row.videoSize?.takeIf { it > 0 }?.let { kotlin.math.abs(it - size) } ?: Long.MAX_VALUE
            })
            positions.forEachIndexed { i, index -> ordered[index] = closest[i] }
        }
        return listOf(group.copy(streams = ordered))
    }

    // A provider can serve multiple indexed files through one already-witnessed endpoint.
    // An index never supplies an episode number. No request on this route is warmed.
    private fun HttpUrl.requestFile(): Pair<Long, Int>? {
        val key = when (encodedPath) {
            "/v1/api/torrents/requestdl" -> "torrent_id"
            "/v1/api/usenet/requestdl" -> "usenet_id"
            else -> return null
        }
        val fields = setOf("token", key, "file_id")
        if (!ordinaryDelivery() || port != 443 || querySize != queryParameterNames.size ||
            queryParameterNames != fields && (queryParameterNames != fields + "redirect" || queryParameter("redirect") != "true") ||
            !opaqueParameter.matches(queryParameter("token").orEmpty())) return null
        val transfer = queryParameter(key) ?: return null
        val id = transfer.toLongOrNull()?.takeIf { it > 0 && it.toString() == transfer } ?: return null
        val index = queryParameter("file_id") ?: return null
        val file = index.toIntOrNull()?.takeIf { it >= 0 && it.toString() == index } ?: return null
        return id to file
    }

    // A delivery field can repeat facts about a fully identified file. Require the exact
    // same field on the mounted delivery. Never use one to select a member of a pack.
    private fun HttpUrl.echoesMember(row: StreamSource, member: String, series: String, episode: Int,
                                     service: StreamRanking.ServiceProvider): Boolean {
        val prior = playedUrl.toHttpUrlOrNull() ?: return false
        if (querySize != 1 || prior.querySize != 1 || !ordinaryDelivery() || host != prior.host ||
            port != prior.port || scheme != prior.scheme || row.filename != member || pathSegments.last() != member ||
            source.filename == null || prior.pathSegments.last() != source.filename ||
            row.bingeGroup != source.bingeGroup || queryParameterName(0) != prior.queryParameterName(0)) return false
        val value = queryParameterValue(0) ?: return false
        return when (queryParameterName(0).lowercase()) {
            "source", "src" -> {
                if (prior.encodedQuery != encodedQuery || !providerWord.matches(value) ||
                    encodedQuery != queryParameterName(0) + "=" + value) return false
                val claim = StreamRanking.provider(if (value.length == 2) "[$value+]" else value)
                claim != StreamRanking.ServiceProvider.UNKNOWN &&
                    (service == StreamRanking.ServiceProvider.UNKNOWN || service == claim)
            }
            "name" -> value == prior.queryParameterValue(0) && value.none { it in "/\\?#%;&:=" || it.isISOControl() } &&
                SourceTitleMatch.normalized(value) == series
            "response-content-disposition" -> member.none { it in "/\\?#%;&:=\"" || it.isISOControl() } &&
                value == "attachment; filename=\"$member\""
            "fileidx" -> {
                val before = StreamRanking.mediaFileTags(source.filename)
                val after = StreamRanking.mediaFileTags(member)
                value == episode.toString() && (row.fileIdx == null || row.fileIdx == episode) &&
                    (this == prior || prior.queryParameterValue(0) != value) &&
                    before.team != null && before.team == after.team && before.grade != null && before.grade == after.grade &&
                    before.height != null && before.height == after.height
            }
            else -> false
        }
    }

    // Audio labels may vary across otherwise identical editions.
    private fun String.torBoxEdition() = technicalEnding()?.lowercase()?.split('.', ' ', '-', '_')
        ?.filterNot { it.isEmpty() || it in languageNames || mixedAudio.matches(it) }

    // On an indexed resolver route the trailing name is just a label. A
    // repeated torrent needs a different, corroborated index. The verified
    // two-name TorBox route above is selected by its actual inner member.
    private fun HttpUrl.distinctResolverMember(row: StreamSource, prior: HttpUrl): Boolean {
        // The coordinates in the URL can change while the resolver keeps
        // serving the old pack member. Compare its actual selector first.
        val last = resolverSlot(prior.pathSegments)
        if (last != null && last == resolverSlot(pathSegments)) return false
        fun HttpUrl.pack(): String? = pathSegments.getOrNull(3)?.takeIf {
            pathSegments.first().equals("resolve", true) && torrentHash.matches(it)
        }
        val hash = prior.pack() ?: return true
        if (!hash.equals(pack(), ignoreCase = true)) return true
        fun HttpUrl.index(claim: StreamSource): Int? {
            if (pathSegments.size !in 6..7 || pathSegments.last() != claim.filename) return null
            val value = pathSegments[pathSegments.lastIndex - 1]
            if (value.any { it !in '0'..'9' }) return null
            return value.toIntOrNull()?.takeIf { claim.fileIdx == null || claim.fileIdx == it }
        }
        val before = prior.index(source) ?: return false
        val after = index(row) ?: return false
        return before != after
    }

    // A wrapped cached pack can name the same torrent for two episodes. Only
    // the mounted public delivery and its exact, different indexed member agree.
    private fun HttpUrl.indexedTorBoxMember(row: StreamSource): Int? {
        val parts = encodedPathSegments
        val hash = row.fileGroupKey()?.takeIf { it.substringBeforeLast('|').equals("torrentio", true) }
            ?.substringAfterLast('|') ?: return null
        if (!ordinaryDelivery() || port != 443 || query != null || row.url != toString() ||
            row.title.lineSequence().first() != "[TB+] Torrentio" ||
            parts.size != 7 || parts[0] != "resolve" || parts[1] != "torbox" ||
            !opaqueParameter.matches(parts[2]) || ".." in parts[2] || parts[2].equals("null", true) ||
            parts[2].equals("undefined", true) || parts[3] != hash || parts[4] != "null" ||
            parts[5].any { it !in '0'..'9' } || pathSegments[6] != row.filename) return null
        return parts[5].toIntOrNull()?.takeIf { row.fileIdx == null || row.fileIdx == it }
    }

    private fun HttpUrl.sameIndexedPack(row: StreamSource, next: HttpUrl, numbered: NumberedFile): Boolean {
        if (numbered.service != StreamRanking.ServiceProvider.TORBOX || numbered.file.team == null ||
            host != next.host || row.filename == source.filename || numbered != row.numberedFile()) return false
        val current = indexedTorBoxMember(source) ?: return false
        val incoming = next.indexedTorBoxMember(row) ?: return false
        val edition = source.filename?.torBoxEdition() ?: return false
        return current != incoming && encodedPathSegments[2] == next.encodedPathSegments[2] &&
            row.filename?.torBoxEdition() == edition
    }

    // This named cache route has its own live owner, group hash and index proof below.
    private fun HttpUrl.torrentioTorBox(row: StreamSource) =
        pathSegments.firstOrNull() == "resolve" && pathSegments.getOrNull(1) == "torbox" &&
            (row.addon.equals("Torrentio", true) || row.addon == host && host.substringBefore('.') == "torrentio")

    // Compare the opaque configuration only in memory. A fixed team group
    // supplies no hash, so both named files must still prove the complete edition.
    private fun HttpUrl.cachedTorBoxMember(row: StreamSource): NumberedFile? {
        val parts = encodedPathSegments
        val group = row.bingeGroup ?: return null
        if (!torrentioTorBox(row) || row.title.lineSequence().first() != "[TB+] Torrentio" ||
            row.url != toString() || query != null ||
            parts.size != 7 || parts[0] != "resolve" || parts[1] != "torbox" ||
            !opaqueParameter.matches(parts[2]) || ".." in parts[2] || parts[2].equals("null", true) ||
            parts[2].equals("undefined", true) || !torrentHash.matches(parts[3]) ||
            pathSegments[4] != row.filename || parts[5].toIntOrNull() == null || parts[5].any { it !in '0'..'9' } ||
            pathSegments[6] != row.filename) return null
        val namespace = if (row.fixedGroup()) group else {
            if (!group.substringBeforeLast('|').equals("torrentio", true) || group.substringAfterLast('|') != parts[3]) return null
            group.substringBeforeLast('|')
        }
        return row.namedDirectFile(namespace, parts[3])?.takeIf { it.service == StreamRanking.ServiceProvider.TORBOX }
    }

    private fun HttpUrl.validFor(row: StreamSource, expected: DebridResolver.Episode, edition: StreamRanking.EpisodeFile,
                                 service: StreamRanking.ServiceProvider, series: String, member: String,
                                 caption: String, voice: String, allowExpired: Boolean, active: Boolean,
                                 namedTorBox: Boolean, counted: Boolean = false, asked: Episode? = null): Boolean {
        val name = host.trimEnd('.')
        // A local address is admissible only for the identical mounted origin. The origin
        // check above includes the scheme and port. This never authorizes a preload request.
        val home = stableDirectGroup && homeAddress()
        val prior = playedUrl.toHttpUrlOrNull() ?: return false
        val trailing = pathSegments.last().isEmpty() && pathSegments.lastOrNull(String::isNotEmpty)?.isVideoMember() == true
        val paths = if (trailing) pathSegments.dropLastWhile(String::isEmpty) else pathSegments
        val escaped = paths.any { '/' in it } || prior.pathSegments.any { '/' in it }
        if (prior.hasServiceSelector() && !hasServiceSelector()) return false
        if (trailing || escaped) {
            // These forms can corroborate only an existing, named HTTPS delivery.
            // Never interpret a new origin, embedded route, selector or filename.
            if (!active || !stableDirectGroup || !ordinaryDelivery() || host != prior.host || port != prior.port ||
                scheme != prior.scheme || row.bingeGroup != source.bingeGroup || query != null ||
                source.requestHeaders.isNotEmpty() || row.requestHeaders.isNotEmpty() ||
                row.filename != member || paths.lastOrNull() != member ||
                prior.pathSegments.lastOrNull(String::isNotEmpty) != source.filename ||
                pathSegments.size - paths.size > 1 || episodeFileClaim(member, expected) != true) return false
            if (escaped && (paths.dropLast(1) != prior.pathSegments.dropLastWhile(String::isEmpty).dropLast(1) ||
                    paths.filter { '/' in it }.any { part ->
                        !encodedFolder.matches(part) || part.split('/').any { selector.matches(it.lowercase()) }
                    })) return false
        }
        val seriesRoute = seriesFile(row)
        if (seriesRoute || prior.seriesFile(source)) {
            if (!active || !stableDirectGroup || !seriesRoute || !prior.seriesFile(source) || !sameFolder(prior) ||
                !samePickedTeam(source, row) || member != row.filename || host == "100.100.100.200") return false
        }
        val labels = if (seriesRoute) listOf(member) else episodePathLabels().take(paths.size)
        if (!isHttps && !home && !(active && stableDirectGroup && plainFile(row)) ||
            username.isNotEmpty() || password.isNotEmpty() || fragment != null ||
            name.isEmpty() || name == "localhost" || name.endsWith(".localhost") || !home && name.endsWith(".local") ||
            name.split('.').any { it.startsWith("0x") && it.drop(2).all { c -> c.digitToIntOrNull(16) != null } } ||
            !home && runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(name) }.isFailure ||
            !seriesRoute && !episodeLinkAgrees(expected.season, expected.episode) &&
                !(counted && asked != null && pathSegments.last() == row.filename && episodeAddressAgrees(asked.season, asked.episode, expected)) ||
            episodeFileClaim(labels.joinToString("/"), expected) == false ||
            NextVideoBuffer.expiresAt(this)?.let { it <= 0 || !allowExpired && it <= System.currentTimeMillis() } == true ||
            !name.agreesWith(service) || (name == "tb-cdn.st" || name.endsWith(".tb-cdn.st")) &&
                service != StreamRanking.ServiceProvider.TORBOX) return false
        // HttpUrl has decoded the components once. A named file supplies independent
        // evidence, so it cannot silently select a different movie, edition or track.
        val delivered = pathSegments.lastOrNull(String::isNotEmpty) ?: return false
        val leaf = if (seriesRoute || stableDirectGroup && delivered == member.substringBeforeLast('.')) member else delivered
        if (paths.any { part -> part.any { it == '\\' || it.isISOControl() } ||
                part.any { it in "?#%;" } && !(active && stableDirectGroup && part == delivered && part == row.filename &&
                    part == member && part.hasOnlyTitlePunctuation()) ||
                '&' in part && (part != delivered || part != member || '=' in part) ||
                !part.agreesWith(service) || part.namesClip(series, caption, row.featureName()) } ||
            labels.any { !it.consistentSeries(series, expected.season) || episodeFileClaim(it, expected) == false } ||
            labels.audioLabels().any { !it.compatibleAudio(stableDirectGroup, voice, caption) } ||
            paths.dropLast(1).withIndex().any { (index, part) ->
                !(namedTorBox && index == 4) && part.substringAfterLast('.', "").lowercase() in mediaExtensions &&
                    !(stableDirectGroup && row.filename == member && part == member &&
                        !torrentioTorBox(row) && (leaf == member || leaf.toIntOrNull()?.let { it >= 0 } == true))
            } ||
            labels.dropLast(1).any { !edition.accepts(StreamRanking.mediaFileTags(it), floor) }) return false
        val label = if (leaf == delivered) labels.last(String::isNotEmpty) else leaf
        val file = StreamRanking.mediaFileTags(label, direct = true)
        val named = label == leaf && (episodeFileClaim(leaf, expected) == true ||
            counted && leaf == member && row.filename == member)
        if (named) {
            val extension = leaf.substringAfterLast('.', "").lowercase()
            val exactRelease = active && stableDirectGroup && ordinaryDelivery() && port == 443 &&
                host == prior.host && scheme == prior.scheme && port == prior.port && row.requestHeaders.isEmpty() &&
                leaf == delivered && leaf == member && member == row.filename && member.isNumberedRelease()
            if (extension !in mediaExtensions && !exactRelease || extension == "m3u8" || extension == "mpd" ||
                !stableDirectGroup && !extension.equals(member.substringAfterLast('.'), true) ||
                !edition.accepts(file, floor) || file.team != null && file.team != edition.team ||
                file.grade != null && edition.grade != null && file.grade != edition.grade ||
                encoderTeam(leaf)?.let { it != encoderTeam(member) } == true ||
                episodeTitle(leaf)?.let { it != episodeTitle(member) } == true) return false
        } else if (stableDirectGroup && leaf.equals("master.m3u8", true)) {
            if (episodeFileClaim(member, expected) != true || pathSegments.size < 2) return false
        } else {
            val stem = if (stableDirectGroup && leaf.isVideoMember()) leaf.substringBeforeLast('.') else leaf
            val signed = stableDirectGroup && label != leaf && signedId.matches(stem) && episodeFileClaim(member, expected) == true
            if (!signed && (!opaqueId.matches(stem) || stem != leaf && stem.none(Char::isDigit)) ||
                file.height != null || file.grade != null ||
                SourceTitleMatch.year(label) != null && !leaf.all(Char::isDigit)) return false
        }
        if (pathSegments.take(3) == listOf("api", "v1", "proxy")) {
            val from = playedUrl.toHttpUrlOrNull() ?: return false
            val moved = from.host != host
            if (!active || !stableDirectGroup || !ordinaryDelivery() && !home && !plainFile(row) ||
                moved && (!ordinaryDelivery() || !from.ordinaryDelivery() || port != 443 ||
                    source.requestHeaders.isNotEmpty() || row.requestHeaders.isNotEmpty() ||
                    source.sourceInstallation == null || row.sourceInstallation !== source.sourceInstallation ||
                    !sameSeriesName(source, row)) ||
                from.scheme != scheme || from.port != port || from.pathSegments.take(3) != pathSegments.take(3) ||
                query != null || pathSegments.size != 5 || !opaqueParameter.matches(pathSegments[3]) ||
                !named || leaf != member) return false
        }
        val request = requestFile()
        if (active && stableDirectGroup && request != null) {
            val previousFile = prior.requestFile() ?: return false
            if (host != prior.host || encodedPath != prior.encodedPath ||
                queryParameter("token") != prior.queryParameter("token") ||
                queryParameter("redirect") != prior.queryParameter("redirect") ||
                episodeFileClaim(member, expected) != true) return false
            if (previousFile.first == request.first) return true
            // Separate transfers can each contain a single file at index zero.
            val before = StreamRanking.mediaFileTags(source.member() ?: return false)
            val after = StreamRanking.mediaFileTags(member)
            return previousFile.second == 0 && request.second == 0 && before.team != null && after.team == before.team &&
                before.grade != null && after.grade == before.grade
        }
        if (active && stableDirectGroup && named && querySize == 1 && echoesMember(row, member, series, expected.episode, service))
            return true
        val numbered = episodeQuery() is EpisodeLinkQuery.Numbered
        val seen = hashSetOf<String>()
        return (0 until querySize).all { index ->
            val key = queryParameterName(index).lowercase()
            val value = queryParameterValue(index).orEmpty()
            if (!seen.add(key)) return@all false
            if (stableDirectGroup && named && (key == "download" || key == "name") && value.isEmpty()) return@all true
            if (stableDirectGroup && named && key == "key") return@all opaqueParameter.matches(value) && ".." !in value
            if (stableDirectGroup && key == "name") {
                return@all value.isVideoMember() && value.none { it in "/\\?#%;&" || it.isISOControl() } &&
                    episodeFileClaim(value, expected) == true && seriesPrefix(value) == series &&
                    !value.namesClip(series, caption) && value.agreesWith(service) && value.compatibleAudio(true, voice, caption) &&
                    edition.accepts(StreamRanking.mediaFileTags(value), floor) &&
                    episodeTitle(value)?.let { it != episodeTitle(member) } != true
            }
            // A mounted, named delivery may rotate additional opaque parameters. A file selector,
            // redirection, audio request or changed key is never evidence of an authorized sibling.
            val witnessed = stableDirectGroup && named && deliveryKey.matches(key) && !selector.matches(key) &&
                !EpisodeLinkQuery.isCoordinate(key) && opaqueParameter.matches(value) && ".." !in value &&
                playedUrl.toHttpUrlOrNull()?.queryParameterNames?.any { it.equals(key, true) } == true
            (witnessed || deliveryField.matches(key) || numbered && EpisodeLinkQuery.isCoordinate(key)) &&
                opaqueValue.matches(value)
        }
    }

    private fun distinctEpisode(row: StreamSource, expected: DebridResolver.Episode, caption: String): Boolean {
        val filename = row.filename?.substringAfterLast('/')?.substringAfterLast('\\')
        if (filename != null && absoluteEpisode.containsMatchIn(filename) &&
            filename.equals(source.filename?.substringAfterLast('/')?.substringAfterLast('\\'), ignoreCase = true)) return false
        // When the add-on omits its name, EngineState uses the description for both fields.
        val description = row.description
        if ((filename ?: row.member(caption))?.clipMember(source.filename, caption) == true) return false
        if (filename != null && episodeFileClaim(filename, expected) == false) return false
        if (row.title != description && !displayClaimsAgree(row.title, filename, expected)) return false
        if (description != null && !displayClaimsAgree(description, filename, expected)) return false
        if (row.nativePlaybackToken == source.nativePlaybackToken || row.url != null && row.url == source.url) return false
        if (!source.videoHash.isNullOrBlank() && row.videoHash.equals(source.videoHash, ignoreCase = true)) return false
        if (!source.infoHash.isNullOrBlank() && row.infoHash.equals(source.infoHash, ignoreCase = true) &&
            (row.fileIdx == null || source.fileIdx == null || row.fileIdx == source.fileIdx)) return false
        return true
    }

    // A pack can describe a single named episode. The heading cannot identify the
    // member, and extra display lines still veto a conflicting episode or edition.
    private fun displayClaimsAgree(description: String, filename: String?, expected: DebridResolver.Episode): Boolean {
        val lines = description.lines().flatMap { raw ->
            val line = raw.checkedDisplayLabel(filename) ?: return false
            val folder = filename?.let { line.packFolder(it) }
            if (folder == null) listOf(line) else listOfNotNull(folder, filename)
        }
        // A basename check can miss a contradictory heading or the separate
        // ordinal in "S01E02 / 03". A path cannot serve as a pack heading.
        if (lines.any { line ->
                if (seasonHeading.containsMatchIn(line) && !packTitle.containsMatchIn(line) &&
                    separateEpisode.findAll(line).any { it.groupValues[1].toInt() != expected.episode }) return@any true
                val folder = line.substringBefore('/').substringBefore('\\')
                if (folder == line) return@any false
                if (packTitle.containsMatchIn(folder)) return@any true
                if (!episodeMarker.containsMatchIn(folder)) return@any false
                val ordinal = pathOrdinal.find(line.drop(folder.length))?.groupValues?.get(1)?.toInt()
                episodeFileClaim(folder, expected) == false || ordinal != null && ordinal != expected.episode
            }) return false
        val labels = lines.filter { !StreamRanking.isEpisodeTrackLine(it) &&
            (episodeFileClaim(it, expected) != null || packTitle.containsMatchIn(it)) }
        if (labels.none { episodeFileClaim(it, expected) == false || packTitle.containsMatchIn(it) }) return true
        if (filename == null || episodeFileClaim(filename, expected) != true) return false
        if (labels.size > 2 || labels.size == 2 && labels.last() != filename) return false
        return labels.first().coversMember(filename, expected)
    }

    // A decoded media filename can veto a match but cannot establish one or break a tie.
    // Ignore directory names, arbitrary query values and opaque add-on identifiers.
    private fun directFileAgrees(row: StreamSource, expected: DebridResolver.Episode, caption: String): Boolean {
        if (tier != Tier.DIRECT) return true
        val link = row.url?.toHttpUrlOrNull() ?: return false
        if (!link.episodeLinkAgrees(expected.season, expected.episode) ||
            NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } == true) return false
        val leaf = link.episodePathLabels().lastOrNull()
            ?.substringAfterLast('/')?.substringAfterLast('\\')
            ?.takeIf { it.substringAfterLast('.', "").lowercase() in mediaExtensions }
        if (leaf == null) return true
        return !leaf.clipMember(source.filename, caption) && episodeFileClaim(leaf, expected) != false &&
            watchedFile.accepts(StreamRanking.mediaFileTags(leaf, direct = true), floor)
    }

    // Only a live, same-origin selection can reuse the exact simple client headers
    // already sent by the player. Never carry them to a different host or port.
    private fun clientHeadersAgree(row: StreamSource, active: Boolean): Boolean {
        if (!source.clientHeaders() && !row.clientHeaders()) return true
        if (!active || !stableDirectGroup || source.requestHeaders != row.requestHeaders ||
            source.bingeGroup != row.bingeGroup) return false
        val from = playedUrl.toHttpUrlOrNull() ?: return false
        val to = row.url?.toHttpUrlOrNull() ?: return false
        return from.ordinaryDelivery() && to.ordinaryDelivery() && from.host == to.host && from.port == to.port
    }

    private fun sameFile(row: StreamSource): Boolean {
        if (!clientHeadersAgree(row, true)) return false
        val before = playedUrl.toHttpUrlOrNull()
        if (before != null && !before.isHttps && !before.homeAddress() && tier == Tier.DIRECT) {
            val link = row.url?.toHttpUrlOrNull() ?: return false
            if (!link.plainFile(row) || !before.samePlainOrigin(link) || before.encodedPath != link.encodedPath ||
                source.filename != row.filename) return false
        }
        if (source.fileIdx != row.fileIdx || source.fileMustInclude != row.fileMustInclude) return false
        if (source.nativePlaybackToken == row.nativePlaybackToken) return source == row
        // Different signed links require independent proof of the same file, never a guessed same-height cut.
        return source.videoHash?.matches(Regex("[a-fA-F0-9]{16}")) == true && source.videoHash.equals(row.videoHash, ignoreCase = true) &&
            (source.videoSize ?: 0L) > 0 && source.videoSize == row.videoSize && source.infoHash.equals(row.infoHash, ignoreCase = true)
    }

    companion object {
        private val signedId = Regex("""[A-Za-z0-9_-]{20,}""")
        private val opaqueId = Regex("""[A-Za-z0-9]+|(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{8,}""")
        private val releaseStart = Regex("""(?i)(?<![a-z0-9])(?:[0-9]{3,4}[pi]|4k|uhd|web|blu[ ._-]?ray|remux|[xh]26[45]|hevc|av1|hdr|eng(?:lish)?)(?![a-z0-9])""")
        private fun String.episodeEnding() = episodeMarker.find(this)?.let { substring(it.range.last + 1) }
            ?.takeIf { it.isNotBlank() }

        // The ranking class combines several picture treatments. A positive tag on the
        // next file must describe the same treatment as the one the viewer selected.
        private val alteredPicture = Regex(
            """(?i)(?<![a-z0-9])(?<!not[ ._-])(?<!non[ ._-])(?:re[ ._-]?graded?|(?:ai[ ._-]?)?up[ ._-]?scaled?|ai[ ._-]?enhanced?)(?![a-z0-9])""",
        )
        private fun String.pictureTreatment(): String? {
            val tail = episodeEnding() ?: return null
            val tags = tail.drop(releaseStart.find(tail)?.range?.first ?: return null)
            return alteredPicture.find(tags)?.value?.filter(Char::isLetter)?.lowercase()?.removeSuffix("d")
        }

        private fun episodeTitle(file: String): String? {
            val marker = episodeMarker.find(file) ?: return null
            val tail = file.substringBeforeLast('.').drop(marker.range.last + 1)
            val start = minOf(releaseStart.find(tail)?.range?.first ?: tail.length,
                audioPair.find(tail)?.range?.first ?: tail.length)
            return SourceTitleMatch.normalized(tail.take(start))
                .takeIf { it.isNotEmpty() }
        }

        private val deliveryField = Regex("""token|auth|sig|signature|policy|key-pair-id|expires|expire|expiry|exp|e|x-(?:amz|goog)-(?:algorithm|credential|date|expires|signedheaders|signature|security-token)""")
        private val webDownload = StreamRanking.mediaFileTags("WEB-DL").grade
        private val webRip = StreamRanking.mediaFileTags("WEBRip").grade
        private val bluRay = StreamRanking.mediaFileTags("BluRay").grade
        private val providerWord = Regex("""rd|ad|tb|pm|oc|dl|realdebrid|alldebrid|torbox|premiumize|offcloud|debridlink""")
        private fun HttpUrl.hasServiceSelector() = queryParameterNames.any { it.equals("source", true) || it.equals("src", true) }
        private val encodedFolder = Regex("""(?:[a-zA-Z]{1,24}/){1,5}[a-zA-Z]{1,24}""")
        private val deliveryKey = Regex("""[a-z][a-z0-9._-]{0,63}""")
        private val selector = Regex("""(?:.*[._-])?(?:file(?:name|id|idx)?|name|path|link|src|source|video|audio|track|lang(?:uage)?|url|uri|host|redirect|target|episode|season|id|action|command)(?:[._-].*)?""")
        private val opaqueParameter = Regex("""[A-Za-z0-9._~-]+={0,2}""")
        private val opaqueValue = Regex("""[a-zA-Z0-9._~@+/-]+={0,2}""")
        private const val SERVICES = "rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio"
        private val serviceMarker = Regex("""(?i)real[ ._-]?debrid|all[ ._-]?debrid|premiumize|torbox|debrid[ ._-]?link|offcloud|easynews|(?<![a-z0-9])(?:$SERVICES)\+|\[(?:$SERVICES)(?:\s*⚡\uFE0F?|\s+download)?]""")
        // Ranking deliberately returns the first service. Automatic continuation needs every
        // claim to agree, including secondary badges in the release or delivery path.
        private fun MatchResult.serviceClaim(): StreamRanking.ServiceProvider {
            val name = value.lowercase().filter(Char::isLetter).removeSuffix("download")
            return StreamRanking.provider(if (name.length == 2) "[$name+]" else name)
        }

        private fun String.agreesWith(service: StreamRanking.ServiceProvider) = serviceMarker.findAll(this).all {
            val claim = it.serviceClaim()
            claim == service
        }

        private fun StreamSource.deliveryService(stable: Boolean): StreamRanking.ServiceProvider {
            val signature = if (stable) addon.lowercase() + " " + StreamRanking.signature(this) else StreamRanking.signature(this)
            val known = StreamRanking.provider(signature)
            if (known != StreamRanking.ServiceProvider.UNKNOWN) return known
            serviceMarker.find(signature)?.let { return it.serviceClaim() }
            val link = url?.toHttpUrlOrNull() ?: return known
            // Only a full service component or an actual service hostname can supply missing evidence.
            // The remaining markers in every requested component are still checked by validFor.
            serviceMarker.find(link.host)?.let { return it.serviceClaim() }
            return link.pathSegments.firstNotNullOfOrNull { serviceMarker.matchEntire(it)?.serviceClaim() } ?: known
        }

        // Some installed services have an explicit badge but no ranking enum.
        // Keep conflicting claims distinct without assigning a score or a new transport.
        private fun StreamSource.otherServiceBadges() = listOfNotNull(addon, title, description, quality, filename)
            .flatMap { field -> serviceMarker.findAll(field).filter {
                it.serviceClaim() == StreamRanking.ServiceProvider.UNKNOWN
            }.map { it.value.filter(Char::isLetter).lowercase().removeSuffix("download").let { code -> if (code == "putio") "pp" else code } } }
            .toSet()

        private fun StreamSource.consistentService(service: StreamRanking.ServiceProvider) =
            listOfNotNull(addon, title, description, quality, filename).all { it.agreesWith(service) }

        private val peerBadge = Regex(
            """(?i)\[\s*(?:p2p|peer[ ._-]*to[ ._-]*peer)\s*]|(?<![a-z0-9])(?:(?:source|type)\s*[:=]\s*p2p(?![a-z0-9])|p2p[\s|:]+[0-9]+(?![0-9.,]|\s*[kmgt]i?b\b))""",
        )
        private fun StreamSource.advertisesPeers() =
            listOfNotNull(addon, title, description, quality, filename).any(peerBadge::containsMatchIn)

        // A provider may use one group per torrent file. A shared prefix alone is not a release.
        // Both names must independently supply the edition, then match the series and episode.
        private const val GROUP_TOKEN = "[a-zA-Z][a-zA-Z0-9._-]{0,63}"
        private val fileGroup = Regex(
            """$GROUP_TOKEN\|(?:$GROUP_TOKEN\|(?:(?:$GROUP_TOKEN|([0-9]{3,4})[pP])\|)?)?[a-fA-F0-9]{40}""",
        )
        private fun StreamSource.fileGroupKey(): String? {
            val group = bingeGroup ?: return null
            val claim = fileGroup.matchEntire(group) ?: return null
            val height = claim.groups[1]?.value?.toInt() ?: return group
            return group.takeIf { StreamRanking.mediaFileTags(filename.orEmpty()).height == height }
        }
        private fun StreamSource.fileFamily(): String? {
            val group = fileGroupKey() ?: return null
            if (requestHeaders.isNotEmpty() || isTorrent && !group.substringAfterLast('|').equals(infoHash, true)) return null
            val name = member() ?: return null
            val tags = StreamRanking.mediaFileTags(name)
            if (seriesPrefix(name) == null || tags.team == null || tags.grade == null || tags.height == null) return null
            return group.substringBeforeLast('|')
        }

        private data class NumberedFile(
            val namespace: String, val service: StreamRanking.ServiceProvider,
            val series: String, val file: StreamRanking.EpisodeFile,
        )

        // Parse a single language placed between the codec and the release credit.
        // Keep the original filename for every language, transport and filter check.
        private val audioBeforeTeam = Regex(
            """(?i)(?<![a-z0-9])(?:[xh]\.?26[45]|hevc|avc|av1)([._ ]([a-z]{4,24}))(?=-[a-z][a-z0-9]{2,23}\.(?:mkv|mp4|m4v|webm|mov)$)""",
        )
        private fun StreamSource.numberedFile(): NumberedFile? {
            val group = fileGroupKey() ?: return null
            return namedDirectFile(group.substringBeforeLast('|'), group.substringAfterLast('|'))
        }

        private fun StreamSource.namedDirectFile(namespace: String, hash: String): NumberedFile? {
            if (isTorrent || isUsenet || requestHeaders.isNotEmpty() || accessTier(this, -1L) != Tier.DIRECT ||
                infoHash != null && !infoHash.equals(hash, true)) return null
            val service = deliveryService(stable = true)
            if (service == StreamRanking.ServiceProvider.UNKNOWN || !consistentService(service)) return null
            val name = filename ?: return null
            val tags = numberedTags(name) ?: return null
            return NumberedFile(namespace, service, seriesPrefix(name) ?: return null, tags)
        }

        // The same-episode renewal path never uses this evidence. Only complete,
        // directly playable, header-free members may replace a missing release group.
        private fun StreamSource.independentEdition(): StreamRanking.EpisodeFile? {
            val name = filename ?: return null
            if (requestHeaders.isNotEmpty() || accessTier(this, -1L) != Tier.DIRECT || seriesPrefix(name) == null)
                return null
            return numberedTags(name, allowPlain = true)?.takeIf { it.team != null }
        }

        // Some installed add-ons give the full filename only on the row. Keep the
        // anonymous address tied to this installation and its numbered, credited file.
        private fun HttpUrl.unnamedMember(row: StreamSource): Boolean {
            val leaf = pathSegments.last()
            val seen = hashSetOf<String>()
            return row.bingeGroup.isNullOrBlank() && ordinaryDelivery() && port == 443 && row.url == toString() &&
                opaqueId.matches(leaf) && leaf.length <= 256 && pathSegments.first() != "series" &&
                pathSegments.dropLast(1).all { part ->
                    seriesField.matches(part) && !episodeMarker.containsMatchIn(part) &&
                        part.lowercase() !in setOf("api", "proxy", "resolve", "resolver", "redirect", "playback", "debrid")
                } && (0 until querySize).all {
                    val name = queryParameterName(it).lowercase()
                    val value = queryParameterValue(it).orEmpty()
                    seen.add(name) && deliveryField.matches(name) && opaqueParameter.matches(value) && ".." !in value
                }
        }

        private fun StreamSource.numberedTags(name: String, allowPlain: Boolean = false): StreamRanking.EpisodeFile? {
            val link = url?.toHttpUrlOrNull() ?: return null
            if ((!link.ordinaryDelivery() || link.port != 443) && !(allowPlain && (link.plainFile(this) ||
                    link.homeAddress() && link.query == null && link.host != "100.100.100.200")) ||
                link.username.isNotEmpty() || link.password.isNotEmpty() || link.fragment != null ||
                link.pathSegments.lastOrNull() != name && !(allowPlain && (link.seriesFile(this) || link.unnamedMember(this))) ||
                !name.isVideoMember() && !(allowPlain && link.ordinaryDelivery() && link.port == 443 && name.isNumberedRelease()) ||
                name != member() || episodeMarker.findAll(name).singleOrNull() == null) return null
            val credit = audioBeforeTeam.find(name)?.takeIf {
                val word = it.groupValues[2].lowercase()
                word in languageNames || mixedAudio.matches(word)
            }
            val tags = StreamRanking.mediaFileTags(if (credit == null) name else name.removeRange(credit.groups[1]!!.range))
            if (tags.grade == null || tags.height == null) return null
            return tags
        }

        private fun String.technicalEnding(): String? {
            val tail = episodeEnding() ?: return null
            val start = releaseStart.find(tail)?.range?.first ?: return null
            val label = tail.take(start)
            return if (foreignAudio(label, "en") || mixedAudio.containsMatchIn(label) || flags.containsMatchIn(label))
                tail else tail.drop(start)
        }

        private fun String.sameTechnicalEnding(other: String) =
            technicalEnding()?.equals(other.technicalEnding(), ignoreCase = true) == true

        fun sameFileFamily(a: StreamSource, b: StreamSource) =
            a.fileFamily()?.let { it == b.fileFamily() } == true ||
                a.numberedFile()?.let { it == b.numberedFile() } == true

        // The original publication may have admitted a second language-specific
        // group. A retry must still be the same episode, host and exact edition.
        fun sameLanguageEdition(a: StreamSource, b: StreamSource): Boolean {
            fun StreamSource.family(): String? {
                val group = languageGroup() ?: return null
                return group.family.takeIf { reportedLanguage(this)?.let(group::permits) != false }
            }
            val family = a.family() ?: return false
            val before = a.filename ?: return false
            val after = b.filename ?: return false
            val marker = episodeMarker.find(before)?.value ?: return false
            val from = a.url?.toHttpUrlOrNull() ?: return false
            val to = b.url?.toHttpUrlOrNull() ?: return false
            return from.ordinaryDelivery() && to.ordinaryDelivery() && from.host == to.host && from.port == to.port &&
                family == b.family() && StreamRanking.mediaFileTags(before) == StreamRanking.mediaFileTags(after) &&
                seriesPrefix(before) == seriesPrefix(after) && marker.equals(episodeMarker.find(after)?.value, true)
        }

        // Some add-ons omit the final language fields when the next episode is unlabelled.
        // A team, service or arbitrary suffix cannot be discarded as a language.
        private data class LanguageGroup(
            val family: String, val codes: Set<String>, val mixed: Boolean, val unknown: Boolean,
        ) {
            // MULTi and DUAL can list only some of their tracks. An unknown field
            // alone says nothing about extra tracks beside a single named language.
            fun permits(wanted: String) = mixed || codes.isEmpty() || wanted in codes
        }

        private fun StreamSource.languageGroup(): LanguageGroup? {
            val parts = bingeGroup?.split('|') ?: return null
            if (requestHeaders.isNotEmpty() || parts.size < 3 || parts.first().isBlank() || isTorrent && !providerShape()) return null
            val codes = linkedSetOf<String>()
            var mixed = false
            var unknown = false
            for (field in parts.drop(3)) for (name in field.split(',', '/', '+', '&')) {
                when (val label = name.trim().lowercase()) {
                    "multi", "dual", "multi audio", "dual audio" -> mixed = true
                    "unknown", "und" -> unknown = true
                    else -> codes.add(languageNames[label] ?:
                        label.takeIf { it.length in 2..3 && it.all(Char::isLetter) }?.let(::playbackAudioLanguage) ?: return null)
                }
            }
            val name = member() ?: return null
            val file = StreamRanking.mediaFileTags(name)
            // A credited file can omit WEB/BD. Keep a recognised grade in the fixed
            // group and reject any contrary source claim on the file or its heading.
            val grade = StreamRanking.mediaFileTags(parts[2]).grade ?: return null
            if (seriesPrefix(name) == null || file.team == null || file.height == null ||
                StreamRanking.mediaFileTags(parts[1]).height != file.height || file.grade == null && filename != name ||
                (file.grade ?: StreamRanking.episodeFile(this).grade)?.let { it != grade } == true) return null
            return LanguageGroup(parts.take(3).joinToString("|"), codes, mixed, unknown)
        }

        private fun StreamSource.languageFamily(wanted: String) = languageGroup()?.takeIf { it.permits(wanted) }?.family

        // A language heard on the previous episode may no longer be in the viewer's filter.
        // A folder can carry a language tag for the whole pack. Once
        // the numbered file itself lists tracks, its own language checks
        // decide. Captions and bare codec names do not identify dialogue.
        private fun StreamSource.listsDialogue() =
            listOfNotNull(title, description).any { field -> field.lineSequence().any { line ->
                line.trim() != filename && (line.listedTracks()?.isNotEmpty() == true ||
                    mixedAudio.containsMatchIn(line.dialogueField()) && !listingCaption.containsMatchIn(line))
            } }

        private fun StreamSource.groupAllows(prefs: SourcePrefsSnapshot): Boolean {
            if (!prefs.preferredAudioOnly || prefs.audioLanguages.isEmpty()) return true
            val offered = languageGroup() ?: return true
            val selected = prefs.audioLanguages.mapNotNull(::playbackAudioLanguage)
            return selected.isEmpty() || selected.any(offered::permits) || listsDialogue()
        }

        // Lists describe options. Only a single unambiguous language is evidence for a preference.
        private fun StreamSource.groupLanguage() = languageGroup()?.takeUnless { it.mixed || it.unknown }?.codes?.singleOrNull()

        // Run only after the viewer, installation and file have been admitted. A cache
        // badge must never promote a trailer over an episode, or a dub over a main track.
        internal fun <T> memberOrder(
            clip: (T) -> Boolean = { false }, short: (T) -> Boolean = { false },
            unavailable: (T) -> Boolean = { false }, preference: (T) -> Int = { 0 },
            picture: (T) -> Int = { 0 },
        ): Comparator<T> = compareBy<T> { clip(it) }.thenBy { short(it) }
            // An explicit "download required" cannot start immediately. No badge is neutral.
            .thenBy { unavailable(it) }.thenBy { preference(it) }.thenBy { picture(it) }

        // The watched team wins language ties, including a missing label. A known
        // different main language is the last fallback and has its own admission check.
        internal fun releasePreference(team: Boolean, voice: Int) = when {
            voice >= 2 -> 4
            team -> voice
            else -> 2 + voice
        }

        // Rankings compare already admitted files. Silence about cache state is common
        // on Usenet and never evidence against a release, regardless of its transport.
        internal fun cacheRank(row: StreamSource) = if (StreamRanking.reportsCacheMiss(row)) 1 else 0

        internal fun episodeBytes(row: StreamSource) = StreamRanking.episodeSizeBytes(row)

        // A remux can dwarf the entire episode from a smaller release. Compare with
        // both the watched copy and a competing file, without multiplying byte counts.
        internal fun shortEpisode(bytes: Long?, watched: Long?, largest: Long, matching: Boolean): Boolean {
            if (bytes == null || bytes <= 0L || largest <= 0L || bytes > (largest - 1) / 5) return false
            return if (watched != null && watched > 0L) bytes <= (watched - 1) / 4
            else !matching || bytes < SHORT_VIDEO_BYTES
        }

        private fun namedEpisode(row: StreamSource, caption: String): Boolean {
            val title = row.filename?.numberedLabel()?.let(::episodeTitle) ?: return false
            return title.isNotEmpty() && title == SourceTitleMatch.normalized(caption)
        }

        private fun shorterSupplement(row: StreamSource, caption: String, size: Long?, watched: Long?): Boolean =
            (size == null || size < SHORT_VIDEO_BYTES || watched != null && size < watched - watched / 2) &&
                supplement(row, caption)

        internal fun supplement(row: StreamSource, caption: String): Boolean {
            val file = row.filename?.numberedLabel() ?: return false
            return file.isEpisodeSupplement(supplementLabel, caption) ||
                file.isEpisodeSupplement(competingLabel, caption) || file.isEpisodeSupplement(shortLabel, caption)
        }

        // A leading release credit and an admitted year or region are not title words.
        // This comparison can order a proven file, never authorize a new spelling.
        internal fun catalogueMember(row: StreamSource, catalogue: String): Boolean {
            val name = row.filename?.withoutMemberCredit()?.let(::seriesPrefix) ?: return false
            val title = SourceTitleMatch.normalized(catalogue)
            if (title.isEmpty()) return false
            if (name == title) return true
            val edition = EpisodeHeadings.edition(name)
            return edition == title || EpisodeHeadings.base(edition) == title ||
                name.startsWith("$title ") && EpisodeHeadings.edition(name.removePrefix(title)).isEmpty()
        }

        internal fun sameSeriesName(watched: StreamSource, row: StreamSource): Boolean {
            val name = watched.filename?.withoutMemberCredit()?.let(::seriesPrefix) ?: return false
            return name == row.filename?.withoutMemberCredit()?.let(::seriesPrefix)
        }

        internal fun samePickedTeam(watched: StreamSource, row: StreamSource): Boolean {
            if (watched.sourceInstallation == null || row.sourceInstallation !== watched.sourceInstallation ||
                row.addon != watched.addon) return false
            val before = StreamRanking.episodeFile(watched)
            val after = StreamRanking.episodeFile(row)
            if (before.team == null || before.team != after.team || before.height != after.height || before.grade != after.grade)
                return false
            return sameService(watched, row)
        }

        private fun sameService(watched: StreamSource, row: StreamSource): Boolean {
            val before = aliasService(watched) ?: return false
            val after = aliasService(row) ?: return false
            return before.isEmpty() || after.isEmpty() || before == after
        }

        private val perFile = Regex("""torrentio\|[a-fA-F0-9]{40}""")
        private val creditTag = Regex("""(?i)(?<=[a-z0-9])(?: *\[[a-z0-9_.-]{2,24}])+(?=\.[a-z0-9]{2,5}$)""")
        // Normalize the credit for the ranking parser only. The original audio
        // before a team and the original spelling of the file remain evidence.
        private fun String.releaseTags(): StreamRanking.EpisodeFile {
            val member = StreamRanking.bracketCredit.replace(creditTag.replace(this, ""), "$1-$2")
            val before = member.substringBeforeLast('-', "")
            val token = before.takeLastWhile(Char::isLetter)
            val credited = if (token.length !in 2..24 || tagLanguage(token) == null && !mixedAudio.matches(token))
                member else before.dropLast(token.length).trimEnd(' ', '.', '_', '-') + member.drop(before.length)
            val tags = StreamRanking.mediaFileTags(credited)
            // A suffix such as [1080p][AB12CD34] can contain both release facts and a checksum.
            // Strip decorations to find the team only. The original member decides picture and grade.
            return if (member == this) tags else StreamRanking.mediaFileTags(this).copy(team = tags.team)
        }

        private val encoder = Regex("""(?i)\b(?:x26[45]|hevc|av1)[ ._-]+\d{1,2}bit[ ._-]+([a-z][a-z0-9_-]{1,23})(?=\)|\.[a-z0-9]{2,4}$)""")
        private fun encoderTeam(name: String) = encoder.find(name)?.groupValues?.get(1)?.lowercase()
        // Punctuation is safe only inside a named episode title. Encoded separators,
        // extra selectors, fragments and further escapes remain disallowed.
        private fun String.hasOnlyTitlePunctuation(): Boolean {
            val projected = numberedLabel()
            if (projected != this && '=' !in this && ':' !in this && '%' !in this && '#' !in this) {
                val marker = episodeMarker.find(projected)?.range?.first ?: return false
                return projected.indices.all { i ->
                    projected[i] !in ";?" || i in 1 until marker && projected[i - 1].isLetterOrDigit() &&
                        (projected[i] == '?' && projected[i + 1] == ' ' ||
                            projected[i] == ';' && projected[i + 1].isLetter() &&
                                !selector.matches(projected.substring(i + 1, marker).trim().lowercase()))
                }
            }
            val start = episodeMarker.find(this)?.range?.last?.plus(1) ?: return false
            val end = releaseStart.find(this, start)?.range?.first ?: return false
            return none { it == '=' || it == ':' } && indices.all { i ->
                this[i] !in "?#%;" || i in start until end && when (this[i]) {
                    '#' -> this[i + 1].isDigit()
                    '%' -> this[i - 1].isDigit() && this[i + 1] in " ._-"
                    ';' -> this[i + 1] in " ._-" || this[i - 1].isLetter() && this[i + 1].isLetter() &&
                        !selector.matches(substring(i + 1, end).lowercase().trim(' ', '.', '-', '_'))
                    else -> this[i + 1] in " ._-"
                }
            }
        }

        internal data class FileCount(val title: String, val credit: String?, val season: Int?, val number: Int,
                                     val coordinate: DebridResolver.Episode, val compact: Boolean,
                                     val qualifier: String?) {
            fun matches(episode: Episode) = season == episode.season && number == episode.episode
            fun compactFor(s: Int, e: Int) = season == null && s in 1..9 && e in 1..99 &&
                number == s * 100 + e && compact
            fun follows(before: FileCount, origin: Episode, next: Episode) =
                season == before.season && title == before.title && credit == before.credit && qualifier == before.qualifier &&
                    if (before.compactFor(origin.season, origin.episode)) compactFor(next.season, next.episode)
                    else number == before.number + 1
        }

        private val countQualifier = Regex("""(?i)[ ._-]+(part|(?:19|20)[0-9]{2})$""")
        private val countLabel = Regex("""(?i)(?:^|[ ._-])(?:(?:s([0-9]{1,3})[ ._-]*e|e(?:p(?:isode)?)?[ ._-]*))?([0-9]{1,4})(?=$|[ ._(-])""")
        // A terminal credit after a codec or bracketed height is an ordering hint only.
        // It cannot veto a different copy or validate an episode.
        private const val soundTag = """(?:aac|(?:e-?)?ac-?3|ddp?a?|dts(?:-?(?:hd|x))?|truehd|flac|opus|atmos|ma)(?:[ ._]?[1-9][ ._][0-2])?"""
        private val countedCredit = Regex(
            """(?i)(?:\[(?:2160|1440|1080|720|576|540|480|360|240)p]|""" +
                """(?<![a-z0-9])(?:[xh][ ._]?26[45]|hevc|avc|av1)(?:[ ._](?:(?:8|10|12)[ ._-]?bit|$soundTag|[1-9][ ._][0-2])){0,5})""" +
                """-([a-z][a-z0-9]{2,23})\.(?:mkv|mp4|m4v|webm|mov)$""")
        private val trackTag = Regex(
            """(?:$soundTag|mp3|l?pcm|dolby(?:digital(?:plus)?|atmos|vision)?|dovi|stereo|mono|commentary|""" +
                """ass|pgs|srt|forced|foreign|(?:hard|soft|dual|multi)?(?:audio|dub(?:s|bed)?|sub(?:s|bed|titles?)?))""")
        private val trackQualifier = Regex("""^(?:subs?|dubs?)|(?:audio|dub(?:s|bed)?|sub(?:s|bed|titles?)?)$""")
        internal fun endingTeam(name: String?) = name?.let { countedCredit.find(it)?.groupValues?.get(1)?.lowercase() }
            ?.takeUnless { StreamRanking.nonTeamTag(it) || ambiguous.matches(it) || revision.matches(it) ||
                packTechnical.matches(it) || trackTag.matches(it) || tagLanguage(trackQualifier.replace(it, "")) != null }

        private val countCredit = Regex("""^\[([\p{L}\p{N}_.-]{2,24})][ _]+""")
        private val countAfterTitle = Regex("""(?i)[ ._-]+[\[(]?(?:[0-9]{3,4}p|(?:web|bluray|av1|x26[45])\b)""")
        // A bare number needs a mounted series and a second file on exactly the
        // same release. Keep episode years, resolution labels and split files out.
        internal fun String.fileCount(catalogue: String): FileCount? {
            if (length !in 5..512 || any { it in "/\\?#%" || it.isISOControl() } ||
                substringAfterLast('.').lowercase() !in setOf("mkv", "mp4", "webm")) return null
            val credit = countCredit.find(this)
            val stem = substring(credit?.value?.length ?: 0).substringBeforeLast('.')
            val show = SourceTitleMatch.normalized(catalogue)
            if (show.isBlank()) return null
            for (match in countLabel.findAll(stem)) {
                val season = match.groups[1]?.value?.toInt()
                val n = match.groupValues[2].toInt()
                if (season == 0 || n == 0 || n in 1880..2100 || n in setOf(240, 360, 480, 540, 576, 720, 1080, 1440, 2160, 4320)) continue
                var title = stem.take(match.range.first)
                var tail = stem.drop(match.range.last + 1)
                if (title.isEmpty() && tail.startsWith(" - ")) {
                    val split = countAfterTitle.find(tail, 3)?.range?.first ?: tail.length
                    title = tail.substring(3, split)
                    tail = tail.drop(split)
                } else if (title.isEmpty() && (tail.isNotEmpty() || season != null || stem.any { !it.isDigit() })) continue
                // Some one-season releases use "Part 1" or a fixed series
                // year before the ordinal. Require that prefix on both files.
                val qualifier = countQualifier.find(title)?.takeIf {
                    season == null && SourceTitleMatch.normalized(title.take(it.range.first)) == show
                }
                val name = SourceTitleMatch.normalized(qualifier?.let { title.take(it.range.first) } ?: title)
                if (name.isEmpty() && show == stem || name.isNotEmpty() && name != show &&
                    !(show.length >= 10 && name.replace("uu", "u") == show)) continue
                if (tail.hasEpisodeTailConflict() || tail.startsWith("-") || tail.startsWith(".0") ||
                    specialEvent.containsMatchIn(SourceTitleMatch.normalized(tail)) ||
                    "film" in SourceTitleMatch.normalized(tail).split(' ')) return null
                // The link parser treats .143.1080p as S01E43. Match the original
                // spelling there, but only compare and advance the witnessed 143.
                val count = DebridResolver.Episode(season ?: 1, n)
                val coordinate = if (season == null && n in 101..999 && match.value == ".$n" &&
                    episodeFileClaim(this, count) == false) DebridResolver.Episode(n / 100, n % 100) else count
                return FileCount(name, credit?.groupValues?.get(1)?.lowercase(), season, n, coordinate,
                    season == null && n in 101..999 && match.value == ".$n", qualifier?.groupValues?.get(1)?.lowercase())
            }
            return null
        }

        // An installed direct file can teach its own count when it was actually
        // played. Only a matching receipt can apply that count to another row.
        internal fun installedCount(row: StreamSource, catalogue: String, season: Int, episode: Int): FileCount? {
            val name = row.filename ?: return null
            val count = name.fileCount(catalogue) ?: return null
            val link = episodeDelivery(row.url ?: return null) ?: return null
            if (!row.isFeatureCandidate || row.isTorrent || row.isUsenet || row.liveEvidence || row.isMediaServer ||
                row.vortxProvider != null || row.communityJsTransport || row.sourceInstallation == null ||
                row.nativePlaybackToken.isNullOrBlank() || row.requestHeaders.isNotEmpty() || row.infoHash != null ||
                row.fileIdx != null || row.fileMustInclude != null || row.externalUrl != null || row.ytId != null ||
                row.bingeGroup.isNullOrBlank() || !row.countedGroup() || row.member() != name || link.query != null ||
                link.pathSegments.last().let { it != name && !opaqueId.matches(it) } ||
                !(if (link.pathSegments.last() == name) link.episodeAddressAgrees(season, episode, count.coordinate)
                    else link.episodeLinkAgrees(count.coordinate.season, count.coordinate.episode)) ||
                name.junkMember() || supplement(row, "") || name.clipMember(null, "", count.title) ||
                listOfNotNull(row.title, row.description, row.quality).any { text ->
                    text.lineSequence().any { line ->
                        val label = line.displayLabel(name)
                        label != name && !label.listingFact(name) && (episodeFileClaim(label, count.coordinate) == false ||
                            "$label.mkv".fileCount(catalogue)?.let { it.number != count.number } == true ||
                            seriesPrefix(label)?.let { !it.sameSeries(count.title) } == true)
                    }
                }) return null
            return count
        }

        internal fun presentedTitle(member: String) = member.withoutMemberCredit()?.let(::seriesPrefix)

        private fun seriesPrefix(member: String): String? {
            val name = member.substringAfterLast('/').substringAfterLast('\\').numberedLabel()
            val marker = episodeMarker.find(name) ?: return name.absoluteAnimeFile()
                ?.let { SourceTitleMatch.normalized(it.title) }
            return SourceTitleMatch.normalized(name.take(marker.range.first)).takeIf { it.isNotEmpty() }
        }

        // Presentation fields often repeat the exact filename behind a glyph or a field name.
        // Apply this only to displayed text, never to a filename hint or a request component.
        private val fieldPrefix = Regex("""(?i)^[\x{1F4C1}\x{1F4C2}\x{1F4C4}\x{1F3AC}\x{1F39E}➡•›»\uFE0F\s]*(?:(?:file(?:[ \t]*name)?|name|folder|title)\s*[:=]\s*)?""")
        private val headingCredit = Regex("""^\[[\p{L}\p{N}_.-]{2,24}]\s+""")
        private fun StreamSource.memberHeight() = filename?.takeIf { it.isVideoMember() || it.isNumberedRelease() }?.let {
            StreamRanking.mediaFileTags(it).height
        } ?: StreamRanking.knownResolution(this)

        internal fun copyDistance(bytes: Long?, watched: Long?) =
            if (bytes != null && watched != null) kotlin.math.abs(bytes - watched) else Long.MAX_VALUE

        // Only fill a missing member height from a single, explicit listing claim.
        internal fun listedCopyHeight(row: StreamSource): Int? =
            listOfNotNull(row.title, row.description, row.quality).asSequence()
                .flatMap { packHeight.findAll(it) }.map { it.groups[1]?.value?.toInt() ?: 2160 }
                .distinct().singleOrNull()?.takeIf { it == quality(StreamRanking.knownResolution(row) ?: 0) }

        // A named member decides quality. The folder may only fill missing fields.
        // Its season, title, release team and explicit service must still agree.
        private fun String.headingTags(member: String): StreamRanking.EpisodeFile {
            val line = displayLabel(member)
            val claim = line.packFolder(member) ?: line
            if (claim.isVideoMember()) return StreamRanking.mediaFileTags(claim)
            val heading = StreamRanking.mediaFileTags(headingCredit.replaceFirst(claim, ""))
            val series = member.withoutMemberCredit()?.let(::seriesPrefix) ?: return heading
            // A WEB-DL badge does not change the actual source of a complete, credited file.
            // A second numbered release or a real folder still carries its own claims.
            if (heading.grade == webDownload && claim == line && !episodeMarker.containsMatchIn(claim) &&
                member.isVideoMember() && episodeMarker.findAll(member).singleOrNull() != null) {
                val tags = member.releaseTags()
                if (tags.height != null && tags.team != null && (tags.grade == webRip || tags.grade == bluRay))
                    return heading.copy(grade = tags.grade)
            }
            val season = claim.seasonClaim()
            val pack = season?.first ?: packTitle.find(claim)?.groupValues?.get(1)
                ?.let(SourceTitleMatch::normalized) ?: return heading
            if (pack.isNotEmpty() && !pack.sameSeries(series)) return heading
            // A season listing can credit the packer. Only a numbered release or
            // an actual folder path may contradict the individual file's team.
            val tags = if (season != null && claim == line && member.isVideoMember()) heading.copy(team = null) else heading
            val file = StreamRanking.mediaFileTags(member)
            if (file.team == null) {
                // A group credited inside a codec bracket also identifies the named file.
                // A collection's source may differ, but keep its resolution check.
                return if (file.height != null && file.grade != null && StreamRanking.bracketCredit.containsMatchIn(member) &&
                    member.releaseTags().team != null) tags.copy(grade = file.grade) else tags
            }
            return tags.copy(height = file.height ?: tags.height, grade = file.grade ?: tags.grade)
        }

        private val displayCrew = Regex("""^\[[\p{L}\p{N}_.-]{2,24}]\s+(?=.+\s+[Ss][0-9]+[Ee][0-9]+)""")
        private const val DISPLAY_SIZE = """[0-9]{1,4}(?:[.,][0-9]{1,3})? *[kmgt]i?b"""
        private val sizeField = Regex("""(?i)(s[0-9]+e[0-9]+) +- +$DISPLAY_SIZE\s*$""")
        private val fileSizeLabel = Regex("""(?i)file +(s[0-9]{1,4}e[0-9]{1,4}) +$DISPLAY_SIZE""")
        // A rendered field or ornament is not a second member. Only remove the
        // prefix of an exact independently supplied basename. Never drop a title,
        // track declaration, actual wrong coordinate, path or clip label.
        private val fieldKey = Regex("""(?i)(?:[a-z]{3,24}(?:\s+[0-9]{1,3})?\s*[:=]|file\s*name)""")
        private val ornament = Regex("""[\p{S}\p{Pd}\p{Pi}\p{Pf}\uFE0F\s•┈]+""")
        private fun String.displayLabel(member: String? = null) = checkedDisplayLabel(member) ?: this
        private fun String.checkedDisplayLabel(member: String? = null): String? {
            val value = fieldPrefix.replaceFirst(this, "").trim().trim('"', '“', '”', '‘', '’', '\'')
            if (value.isVideoMember()) {
                if (member == null || member.length >= value.length || !value.endsWith(member)) return value
                val prefix = value.dropLast(member.length)
                val key = prefix.trim()
                return if (ornament.matches(key) || packSite.matches(prefix) ||
                    folderSize.matches(key.trimEnd('-', ' ')) || fieldKey.matches(key) &&
                    tagLanguage(key.trimEnd(':', '=').trim()) == null && !extra.containsMatchIn(key) &&
                    !episodeMarker.containsMatchIn(key)) member else value
            }
            if (value.startsWith("[TGx] ", true)) return value.withoutPackSite()
            fileSizeLabel.matchEntire(value)?.let { return it.groupValues[1] }
            val label = displayCrew.replaceFirst(sizeField.replace(value, "$1"), "")
            return if (member == null) label else label.premiere().collectionHeading(member, display = true)
        }

        // One member can omit the show's disambiguator. Two different explicit years or
        // regions must never be folded onto each other.
        private val disambiguator = Regex(""" (?:19[0-9]{2}|20[0-9]{2}|us|uk|au|ca)$""")
        // A later season can be labelled by that season's premiere. Do not accept every
        // intervening year, or invent a date from a missing or malformed catalogue entry.
        internal fun seasonYear(detail: MetaDetail, season: Int) = detail.videos.asSequence()
            .filter { it.season == season && it.hasExplicitSeason && it.hasExplicitEpisode && it.episode > 0 }
            .mapNotNull { it.automaticReleaseAtMs?.takeUnless { date -> date == Long.MAX_VALUE } }
            .minOrNull()?.let { java.time.Instant.ofEpochMilli(it).atZone(java.time.ZoneOffset.UTC).year }

        private fun IntRange.includesYear(year: Int) = year in this ||
            first == last && kotlin.math.abs(year - first) == 1

        // In "Space: 1999 (1975)" the first number is part of the show's name.
        // Preserve that literal in the stem, and compare only the suffix after it.
        private val editionYear = Regex("""\s\((?:19|20)[0-9]{2}\)$""")
        private class CatalogueDate(label: String, val broadcast: Int?) {
            val title = SourceTitleMatch.normalized(label)
            val literal = EpisodeHeadings.years(title)?.let {
                if (broadcast != null) !it.includesYear(broadcast) else !editionYear.containsMatchIn(label.trim())
            } == true
            private fun suffix(name: String) = if (literal && (name == title || name.startsWith("$title ")))
                name.removePrefix(title) else name
            fun edition(name: String): String = if (suffix(name) == name) EpisodeHeadings.edition(name)
                else title + EpisodeHeadings.edition(suffix(name))
            fun years(name: String): IntRange? = EpisodeHeadings.years(suffix(name))

            // Repeating a fansub spelling cannot corroborate its own edition.
            // Use the catalogue title and actual air dates, never the incoming row.
            fun admitsOrdinal(label: String, seasonYear: Int?): Boolean {
                val name = edition(label)
                val catalogue = edition(title)
                if (EpisodeHeadings.base(name) != name && name != catalogue &&
                    EpisodeHeadings.base(name) == EpisodeHeadings.base(catalogue)) return false
                val claimed = years(label) ?: return true
                return listOfNotNull(broadcast, years(title)?.first, seasonYear).any { claimed.includesYear(it) }
            }
        }

        // An undated later season may repeat its premiere year on both listings.
        // This exception never dates the filename, a different season, or a new show.
        private fun StreamSource.seasonLabels(season: Int): Set<String> {
            if (season <= 1) return emptySet()
            return listOfNotNull(title, description, quality).flatMap { field ->
                field.lineSequence().mapNotNull { raw ->
                    val line = raw.displayLabel(filename)
                    val marker = seasonHeading.findAll(line).singleOrNull() ?: return@mapNotNull null
                    if (marker.groupValues[1].toInt() != season || marker.groups[2] != null ||
                        line.isVideoMember() || episodeMarker.containsMatchIn(line)) return@mapNotNull null
                    SourceTitleMatch.normalized(line.take(marker.range.first))
                }.toList()
            }.toSet()
        }

        // A heading can veto a proven member but cannot establish its show, episode or release team.
        private class EpisodeHeadings(
            label: String, private val series: String, current: StreamSource, releaseInfo: String?,
            private val seasonYear: Int?, private val season: Int,
        ) {
            enum class Match { PLAIN, UNFAMILIAR, CONFLICT }

            private val date = CatalogueDate(label, SourceTitleMatch.year(releaseInfo))
            private val catalogue = date.title
            private val watched = labels(current).toSet()
            private val sameSeason = if (seasonYear == null && date.broadcast != null)
                current.seasonLabels(season) else emptySet()
            private val year: Int? = date.years(series)?.first ?: date.years(catalogue)?.first ?: date.broadcast
                ?: watched.firstNotNullOfOrNull { label ->
                    date.years(label)?.first?.takeIf { base(date.edition(label)) in
                        setOf(base(date.edition(series)), base(date.edition(catalogue))) }
                }
            private val names = (listOf(catalogue, series) + watched).map(date::edition).toSet()

            private fun IntRange.agreesWithYear() = year == null || includesYear(year) ||
                seasonYear != null && includesYear(seasonYear)

            private fun conflicts(label: String, row: StreamSource): Boolean {
                val name = date.edition(label)
                val stem = base(name)
                if (date.literal && stem == edition(catalogue)) return true
                if (names.none { base(it) == stem }) return false
                if (name != stem && name !in names) return true
                val range = date.years(label) ?: return false
                if (range.agreesWithYear()) return false
                return range.first != range.last || range.first <= (date.broadcast ?: return true) ||
                    label !in sameSeason || name != date.edition(series) || label !in row.seasonLabels(season)
            }

            private val from = current
            private val repeated by lazy { current.listingEditions() }

            private fun addedConflict(label: String, row: StreamSource): Boolean {
                if (!conflicts(label, row)) return false
                if (label in repeated && row.repeatsListing(from)) return false
                // An ambiguous suffix can be an audio hint. Never override a region or year
                // in the watched edition, the file itself or the catalogue.
                val title = date.edition(series)
                return !label.ambiguousRegion(title) || title != edition(catalogue) ||
                    repeated.any { base(date.edition(it)) == title && date.edition(it) != title }
            }

            fun match(row: StreamSource): Match {
                if (listOfNotNull(row.title, row.description, row.quality).any { field ->
                    field.lineSequence().any { line -> line.editionConflict { addedConflict(it, row) } }
                }) return Match.CONFLICT
                var unfamiliar = false
                for (label in labels(row)) {
                    if (addedConflict(label, row)) return Match.CONFLICT
                    if (label in watched) continue
                    if (year == null && date.years(label) != null && names.any { base(it) == base(date.edition(label)) } &&
                        row.filename?.let { file ->
                            listOfNotNull(row.title, row.description).any { field -> field.lineSequence().any { line ->
                                line.displayLabel(file).packFolder(file)?.let { !episodeMarker.containsMatchIn(it) &&
                                    SourceTitleMatch.normalized(it) == label } == true
                            } }
                        } == true) return Match.CONFLICT
                    if (date.edition(label) !in names || year == null && date.years(label) != null) unfamiliar = true
                }
                return if (unfamiliar) Match.UNFAMILIAR else Match.PLAIN
            }

            fun admits(member: String, row: StreamSource, absolute: Boolean, projected: Boolean): Boolean {
                if ((absolute || projected) && !date.admitsOrdinal(member, seasonYear)) return false
                if (!member.sameSeries(series) || absolute && member != series ||
                    date.literal && series == catalogue && date.edition(member) == edition(catalogue)) return false
                val actual = date.edition(member)
                val original = date.edition(series)
                if (actual != original) {
                    // A region cannot disappear or appear in only one filename.
                    // Require the other side's heading or catalogue to corroborate it.
                    val region = if (base(actual) != actual) actual else original
                    if (base(region) != region && date.edition(catalogue) != region &&
                        (if (region == actual) watched else labels(row)).none { date.edition(it) == region }) return false
                }
                if (base(actual) != actual && names.any { base(it) == base(actual) && base(it) != it && it != actual })
                    return false
                return date.years(member)?.agreesWithYear() != false
            }

            val hasLongerName = catalogue.isNotEmpty() && series.startsWith("$catalogue ") &&
                date.edition(series) == series && base(series) == series

            fun sameSeriesSpelling(member: String) = member == series ||
                date.edition(member) in names && (date.years(member) == null || year != null)

            companion object {
                fun years(name: String): IntRange? {
                    val span = yearSuffix.find(name) ?: return null
                    val first = span.groupValues[1].toInt()
                    return first..(span.groups[2]?.value?.toInt() ?: first)
                }

                fun edition(name: String) = yearSuffix.replace(name, "").let {
                    if (it.endsWith(" usa")) it.dropLast(1) else it
                }

                fun base(name: String) =
                    if (name.substringAfterLast(' ') in regions) name.substringBeforeLast(' ') else name

                private val numberedSize = Regex("""(?i)ep(?:isode)?[ ._-]+([0-9]{1,4})\s*\|\s*($DISPLAY_SIZE)""")
                private val dayMonthYear = Regex("""([0-9]{2})\.([0-9]{2})\.((?:19|20)[0-9]{2})""")

                // Only skip the edition inference. The original field still has
                // to agree with the selected episode in displayClaimsAgree.
                private fun listingFact(raw: String): Boolean {
                    val text = raw.trim()
                    numberedSize.matchEntire(text)?.let { match ->
                        return match.groupValues[1].toInt() > 0 && match.groupValues[2].any { it in '1'..'9' }
                    }
                    val (day, month, year) = dayMonthYear.matchEntire(text)?.destructured ?: return false
                    return runCatching { java.time.LocalDate.of(year.toInt(), month.toInt(), day.toInt()) }.isSuccess
                }

                fun labels(row: StreamSource): List<String> =
                    listOfNotNull(row.title, row.quality, row.description).flatMap { field ->
                        field.lineSequence().mapNotNull { raw ->
                            if (listingFact(raw)) return@mapNotNull null
                            val display = raw.displayLabel(row.filename).withoutDisplaySite()
                            val line = headingCredit.replaceFirst(row.filename?.let { display.packFolder(it) } ?: display, "")
                            if (line == row.filename || line.isVideoMember() || episodeLabel.matches(line)) return@mapNotNull null
                            val marker = listOfNotNull(episodeMarker.find(line), seasonHeading.find(line),
                                ordinalSeason.find(line)).minOfOrNull { it.range.first }
                            val prefix = if (marker != null) line.take(marker)
                                else line.take(releaseStart.find(line)?.range?.first ?: line.length)
                            val name = collectionWords.replace(SourceTitleMatch.normalized(
                                packSite.replaceFirst(prefix, "")), "")
                            if (name.isEmpty() || marker == null && !titleField.containsMatchIn(raw) &&
                                (folderSize.containsMatchIn(prefix) && folderSize.replace(prefix, "").none(Char::isLetter) ||
                                !yearSuffix.containsMatchIn(name) && base(edition(name)) == edition(name))) null else name
                        }.toList()
                    }


                private val yearSuffix = Regex(""" ((?:19|20)[0-9]{2})(?: ((?:19|20)[0-9]{2}))?$""")
                private val regions = Locale.getISOCountries().map { it.lowercase() }.toSet() +
                    setOf("uk", "aus") - setOf("tv", "nf")
            }
        }

        private val regionOrLanguage = setOf("de", "es", "fr", "it")
        private fun String.ambiguousRegion(stem: String) = substringAfterLast(' ') in regionOrLanguage &&
            substringBeforeLast(' ') == stem && EpisodeHeadings.base(stem) == stem

        private fun StreamSource.repeatsListing(previous: StreamSource) =
            sourceInstallation != null && sourceInstallation === previous.sourceInstallation &&
                addon == previous.addon && sameService(this, previous)

        private fun StreamSource.listingEditions() = buildSet {
            for (field in listOfNotNull(title, description, quality))
                for (line in field.lineSequence()) line.editionConflict { add(it); false }
        }

        private val headingHeight = Regex("""(?i)\[\s*(?:[0-9]{3,4}p|4k)\s*]""")
        private val broadcastSpan = Regex("""\(((?:19|20)[0-9]{2})\s*[-–]\s*((?:19|20)[0-9]{2})\)""")
        private fun String.premiere() = if ('(' !in this) this else broadcastSpan.replace(this) {
            if (it.groupValues[1] <= it.groupValues[2]) "(" + it.groupValues[1] + ")" else it.value
        }

        // An add-on can put several fields on one line. Only compare an explicit region or
        // year attached to a known show. Bare language tags, sizes and counts prove nothing.
        private inline fun String.editionConflict(reject: (String) -> Boolean): Boolean {
            for (field in splitToSequence('|', '•', '·', ',', ';')) {
                if (field.isVideoMember() || episodeMarker.containsMatchIn(field)) continue
                val label = headingHeight.replace(fieldPrefix.replaceFirst(field, ""), " ").premiere()
                val plain = if (broadcastSpan.containsMatchIn(field))
                    label.take(releaseStart.find(label)?.range?.first ?: label.length) else label
                val name = SourceTitleMatch.normalized(folderSize.replace(plain, ""))
                if (EpisodeHeadings.base(EpisodeHeadings.edition(name)) != name && reject(name)) return true
            }
            return false
        }

        // Only an isolated supplement label can demote a verified member. A show
        // name, catalogue caption or season heading is not a declaration of an extra.
        private val supplementHeading = Regex("""(?:type )?(?:ova|ona|oad|movie|specials?|ncop|nced|creditless|bonus)(?: episode)?(?: [0-9]+)?""")
        private fun StreamSource.isEpisodeSupplement(series: String, catalogue: String, caption: String): Boolean {
            val episode = SourceTitleMatch.normalized(caption)
            return listOfNotNull(title, description, quality).any { field ->
                field.lineSequence().any { line ->
                    val label = SourceTitleMatch.normalized(line)
                    val tag = when {
                        label.startsWith("$series ") -> label.removePrefix("$series ")
                        label.startsWith("$catalogue ") -> label.removePrefix("$catalogue ")
                        else -> label
                    }
                    label != series && label != catalogue && label != episode && tag != episode &&
                        (supplementHeading.matches(tag) || shortLabel.matches(tag))
                }
            }
        }

        private fun String.sameSeries(other: String) = this == other ||
            disambiguator.replace(this, "") == other || disambiguator.replace(other, "") == this

        // The heading may space the same letters differently from both files. Dropping
        // an article also requires the displayed title to match the catalogue itself.
        private fun String.spacedTitle(series: String) = this == series || length >= 6 && series.length >= 6 &&
            all { it.isLetter() || it == ' ' } && series.all { it.isLetter() || it == ' ' } &&
            replace(" ", "") == series.replace(" ", "")

        private fun String.displayedTitle(series: String, catalogue: String?) =
            catalogue != null && (spacedTitle(series) && (this == catalogue || series == catalogue) ||
                ' ' in this && this == catalogue && series == "the $this")

        private val displayDuration = Regex("""(?i)(?:[0-9]{1,3}\s*(?:h(?:rs?)?|m(?:ins?)?|s(?:ecs?)?)\s*){1,3}""")
        private val displayFormat = Regex("""(?i)(?:$FORMAT[ ._-]*)+""")

        // Before a numbered marker, a separator can follow either listing facts
        // or a different show. The separator alone is never proof of identity.
        private fun String.listingFacts(series: String, member: String?): Boolean {
            val fields = dropLast(1).split('•', '·').map { it.trim() }
            // Some listings explicitly separate the series from its caption.
            if (fields.size == 2 && SourceTitleMatch.normalized(fields.first()) == series) {
                val name = SourceTitleMatch.normalized(fields.last())
                return name.none(Char::isDigit) && EpisodeHeadings.base("$series $name") == "$series $name" &&
                    !extra.containsMatchIn(name)
            }
            return fields.all { it.listingFact(member) }
        }

        private fun String.listingFact(member: String?): Boolean {
            val value = trimStart { !it.isLetterOrDigit() }
            if (value.isEmpty() || displayDuration.matches(value) || folderSize.matches(value) ||
                displayFormat.matches(value) || unknownAudio.matches(value)) return true
            val tokens = labels.findAll(value).map { it.value }.toList()
            if (tokens.isEmpty()) return true
            val word = tokens.singleOrNull() ?: return false
            if (extra.containsMatchIn(word.trimEnd('s', 'S'))) return false
            return word.lowercase() in languageNames || word.all(Char::isUpperCase) || word.equals("episode", true) ||
                word.equals(member?.let { StreamRanking.mediaFileTags(it).team }, true) ||
                firstOrNull()?.isLetterOrDigit() == false || value.substringAfter(word).trimStart().startsWith(':')
        }

        private val episodeLabel = Regex("""(?i)\s*episode\s*:\s*s[0-9]{1,4}e[0-9]{1,4}\s*""")
        private fun String.consistentSeries(series: String, season: Int, catalogue: String? = null,
                                            member: String? = null, alias: Boolean = false,
                                            caption: String? = null, alternate: String? = null) = lineSequence().all { line ->
            if (episodeLabel.matches(line)) return@all true
            val display = catalogue != null
            val folder = member?.let { line.displayLabel(it).packFolder(it) }
            val parts = if (folder != null) folder.split('/') + listOfNotNull(member) else line.split('/', '\\', '|')
            parts.all { part ->
                val displayMember = member?.takeIf { folder == null && '/' !in line && '\\' !in line }
                val label = (if (display) part.displayLabel(displayMember).withoutDisplaySite() else part).numberedLabel()
                val heading = catalogue?.takeUnless { label.isVideoMember() }
                val namedTitle = alias && heading != null && folder == null &&
                    SourceTitleMatch.normalized(label.take(episodeMarker.find(label)?.range?.first ?: label.length)).let { words ->
                        words.isNotEmpty() && (words == caption?.let(SourceTitleMatch::normalized) ||
                            words == member?.let { episodeTitle(it) })
                    }
                // A title alone may describe the episode. It cannot supply any
                // missing identity, or excuse a pack or another numbered series.
                val captionOnly = alias && folder == null && series == heading && member != null &&
                    titleField.containsMatchIn(part) && !episodeMarker.containsMatchIn(label) &&
                    !seasonHeading.containsMatchIn(label) && !ordinalSeason.containsMatchIn(label) &&
                    member.releaseTags().let { it.height != null && it.grade != null && it.team != null }
                val displayOnly = alias && heading != null && folder == null && !titleField.containsMatchIn(part)
                label.seasonAgrees(series, season, heading, displayOnly, member) &&
                    (!display || displayOnly || captionOnly || namedTitle || label.seriesHeading(series, part)?.let {
                        it == alternate || it.agreesWithSeries(series) || it.displayedTitle(series, heading) ||
                            folder != null && EpisodeHeadings.base(EpisodeHeadings.edition(it)) ==
                            EpisodeHeadings.base(EpisodeHeadings.edition(series))
                    } != false) &&
                    seriesPrefix(label)?.let { it.sameSeries(series) || it.displayedTitle(series, heading) || namedTitle ||
                        displayOnly && label.take(episodeMarker.find(label)?.range?.first ?: 0).trimEnd().let { prefix ->
                            if (prefix.endsWith('•') || prefix.endsWith('·')) prefix.listingFacts(series, member)
                            else it.endsWith(" $series") || it.sameSeries(catalogue.orEmpty()) || it.startsWith("$series ") ||
                                it.startsWith(catalogue.orEmpty() + " ") || releaseStart.containsMatchIn(prefix) ||
                                label.contains(" - ")
                        } } != false &&
                    (episodeMarker.findAll(part).drop(1).none() ||
                        display && packTitle.find(label)?.groups?.get(4) != null)
            }
        }

        private val storeTag = Regex("""(?<=[ ._-])[iI]T(?=[ ._-]+(?i:web[ ._-]?(?:dl|rip))(?![a-z0-9]))""")
        private val serviceTag = Regex("""(?:^|(?<=[ ._\[-]))CR(?=[ ._-]+(?i:web[ ._-]?(?:dl|rip))(?![a-z0-9]))""")
        private val hdAudio = Regex("""(?i)(?<![a-z0-9])hd[ ._-]+audio(?=[ ._-]+[0-9][.][0-9](?![0-9]))""")
        private val mixedAudio = Regex("""(?i)(?<![a-z0-9])(?:multi|dual)(?![a-z0-9])""")
        private val unknownAudio = Regex(
            """(?i)(?<![a-z0-9])(?:audio[ ._:=\t-]+)?(?:und|unknown|undefined|n/a|original[ ._-]+audio|multi[ ._-]*subs?|vostfr|multi|dual|aac|e?ac3|dts|truehd|flac)(?:[ ._-]+audio)?(?![a-z0-9])""",
        )
        private val ambiguous = Regex("""(?i)(?<![a-z0-9])(?:only|dub(?:bed)?|subs?|subtitles?|cc|sdh|captions?|und|unknown|no[ ._-]+english)(?![a-z0-9])|[\x{1F1E6}-\x{1F1FF}]""")
        private val labels = Regex("""(?<![\p{L}\p{N}])[a-zA-Z]{2,}(?![\p{L}\p{N}'’])""")
        private val legacyLanguageCodes = setOf("in", "iw", "ji")
        private val languageNames get() = EpisodeAudioText.languageNames
        private val foreignNames by lazy { languageNames.keys - "english" }

        // A single full language name among the release tags can carry a preference.
        // An episode title, subtitle note or mixed list never establishes one.
        private fun StreamSource.memberLanguage(): String? {
            val name = member() ?: return null
            if (!episodeMarker.containsMatchIn(name)) return null
            val tail = name.fileAudioTags(null)
            val start = releaseStart.find(tail)?.range?.first ?: return null
            val leading = tail.take(start).trim(' ', '.', '_', '-').lowercase()
            val technical = if (leading in languageNames) tail else tail.substring(start)
            if (mixedAudio.containsMatchIn(technical)) return null
            return labels.findAll(StreamRanking.dialogueTags(technical))
                .mapNotNull { languageNames[it.value.lowercase()] }.distinct().singleOrNull()
        }

        // Only a named, numbered member can contribute a device-local ordering hint.
        // Keep the original filename for episode, delivery and audio checks.
        internal data class UpNextEdition(
            val series: String, val country: String?, val years: List<IntRange>, val family: String?,
            val file: StreamRanking.EpisodeFile, val service: StreamRanking.ServiceProvider,
            val independent: Boolean, val conflict: Boolean, val originalSeries: String,
        ) {
            fun agreesWithYear(year: Int?, seasonYear: Int? = null, knownTitle: String? = null) = year == null || years.all {
                it.includesYear(year) || seasonYear != null && it.includesYear(seasonYear) ||
                    knownTitle != null && it.first == it.last && originalSeries.endsWith(" ${it.first}") &&
                        SourceTitleMatch.normalized(knownTitle) == originalSeries
            }
        }

        internal fun editionFields(row: StreamSource, season: Int, number: Int): UpNextEdition? {
            val name = row.filename ?: return null
            if (row.isTorrent || row.isUsenet || row.liveEvidence || row.isMediaServer || row.vortxProvider != null ||
                row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() ||
                !name.isVideoMember() || name != row.member() || season <= 0 || number <= 0 ||
                episodeFileClaim(name, DebridResolver.Episode(season, number)) != true) return null
            val original = seriesPrefix(name) ?: return null
            val link = row.url?.toHttpUrlOrNull() ?: return null
            val leaf = link.pathSegments.lastOrNull(String::isNotEmpty) ?: return null
            if (!link.episodeLinkAgrees(season, number) || leaf.isVideoMember() && leaf != name ||
                name.namesClip(original, null) || behindScenes.containsMatchIn(name.episodeTags(null))) return null
            // An address without a file can be paired while the player is mounted.
            // Never persist it as independent evidence for another session.
            val independent = !link.unnamedMember(row) && row.independentEdition() != null
            val family = row.languageGroup()?.family ?: row.fileFamily() ?: row.bingeGroup?.takeIf(String::isNotBlank)
            if (family == null && !independent) return null

            val file = name.releaseTags()
            val title = if (name.startsWith('[') && file.team != null)
                seriesPrefix(name.substringAfter(']').trimStart(' ', '.', '_', '-')) ?: return null else original
            val series = EpisodeHeadings.base(EpisodeHeadings.edition(title))
            val versions = (listOf(title) + EpisodeHeadings.labels(row)).filter {
                EpisodeHeadings.base(EpisodeHeadings.edition(it)) == series
            }
            val regions = versions.map { EpisodeHeadings.edition(it) }.filter { it != series }.distinct()
            val years = versions.mapNotNull { EpisodeHeadings.years(it) }
            val services = buildSet {
                add(row.deliveryService(true))
                for (field in listOfNotNull(row.addon, row.title, row.description, row.quality, name, link.host) + link.pathSegments)
                    serviceMarker.findAll(field).mapTo(this) { it.serviceClaim() }
                remove(StreamRanking.ServiceProvider.UNKNOWN)
            }
            return UpNextEdition(series, regions.firstOrNull(), years, family, file,
                services.firstOrNull() ?: StreamRanking.ServiceProvider.UNKNOWN, independent,
                services.size > 1 || regions.size > 1, original)
        }

        private data class PictureCopies(
            val installation: SourceInstallation, val addon: String, val family: String?,
            val episode: String, val file: StreamRanking.EpisodeFile, val service: StreamRanking.ServiceProvider,
            val cached: Boolean,
        )

        private data class PictureOption(val slot: Int, val extra: Boolean, val voice: Int, val change: Int)

        // Reorder only the slots of real, equivalent files. An unknown mode, a different team or a
        // different installation keeps its place. The other picture stays available on failure.
        internal fun preferPicture(
            rows: List<StreamSource>, watched: StreamRanking.EpisodePicture?, prefs: SourcePrefsSnapshot,
            pinned: Boolean, audio: (StreamSource) -> Int?,
        ): List<StreamSource> {
            if (watched == null || rows.size < 2 || pinned || prefs.useAddonOrder || prefs.preferTerms.isNotEmpty() ||
                prefs.avoidBehavior == "rank" && prefs.keywordFilterActive) return rows
            val slots = mutableMapOf<PictureCopies, MutableList<Int>>()
            for ((i, row) in rows.withIndex()) {
                val installation = row.sourceInstallation ?: continue
                if (row.isTorrent || row.isUsenet || row.liveEvidence || row.isMediaServer || row.vortxProvider != null ||
                    row.url.isNullOrBlank() || row.nativePlaybackToken.isNullOrBlank()) continue
                val name = row.filename ?: continue
                val marker = episodeMarker.find(name) ?: continue
                val file = name.releaseTags()
                if (file.team == null || file.height == null || file.grade == null || !name.isVideoMember()) continue
                val copies = PictureCopies(installation, row.addon, row.fileFamily() ?: row.bingeGroup?.takeIf { it.isNotBlank() },
                    name.take(marker.range.last + 1).lowercase(), file, row.deliveryService(true), StreamRanking.isCachedSource(row))
                slots.getOrPut(copies) { mutableListOf() }.add(i)
            }
            val result = rows.toMutableList()
            for (indices in slots.values) {
                if (indices.size < 2) continue
                val copies = indices.mapNotNull { i ->
                    val name = rows[i].filename ?: return@mapNotNull null
                    val mode = StreamRanking.episodePicture(name) ?: return@mapNotNull null
                    val voice = audio(rows[i]) ?: return@mapNotNull null
                    // Ambiguous captions ("Previously On") keep the result of the release check.
                    if (name.isEpisodeSupplement(shortLabel, "") || name.isEpisodeSupplement(competingLabel, ""))
                        return@mapNotNull null
                    val extra = name.namesClip(seriesPrefix(name), null) || name.isEpisodeSupplement(supplementLabel, "")
                    PictureOption(i, extra, voice, mode.changesFrom(watched))
                }
                if (copies.none { it.change != copies.first().change }) continue
                val ordered = copies.sortedWith(compareBy({ it.extra }, { it.voice }, { it.change }))
                copies.forEachIndexed { i, copy -> result[copy.slot] = rows[ordered[i].slot] }
            }
            return result
        }

        internal fun upNextAudioRank(row: StreamSource, heard: String?, caption: String, prefs: SourcePrefsSnapshot) =
            episodeAudioRank(row, heard, caption, prefs, null)

        internal fun upNextAudioRank(row: StreamSource, heard: String?, target: Episode, prefs: SourcePrefsSnapshot) =
            episodeAudioRank(row, heard, target.title, prefs, target)

        private fun episodeAudioRank(row: StreamSource, heard: String?, title: String, prefs: SourcePrefsSnapshot,
                                     target: Episode?): Int? {
            if (!row.groupAllows(prefs)) return null
            val allowed = prefs.audioLanguages.mapNotNull(::playbackAudioLanguage)
            val wanted = listOfNotNull(heard?.takeIf {
                !prefs.preferredAudioOnly || allowed.isEmpty() || it in allowed
            }).ifEmpty { allowed }
            val series = seriesPrefix(row.filename.orEmpty())
            if (series == null) {
                // Films may carry a spoken language on its own line, outside the filename.
                // Keep subtitle badges and words in the movie title out of the audio rank.
                val languages = mutableSetOf<String>()
                for (field in listOfNotNull(row.title, row.description, row.quality)) {
                    for (line in field.lineSequence()) {
                        val value = line.trim()
                        if (value.isEmpty() || value.equals(title, true) || row.filename?.let { it in value } == true) continue
                        // Flags on separate lines can describe one multilingual release.
                        val tag = flagLanguages[value] ?: languageNames[value.lowercase()]
                        if (tag != null) languages += tag
                        else if (wanted.isNotEmpty() && wanted.none { value.compatibleAudio(true, it, null) }) {
                            return if (prefs.preferredAudioOnly && allowed.isNotEmpty() &&
                                allowed.none { value.compatibleAudio(true, it, null) }) null else 2
                        }
                    }
                }
                val options = languages + listOfNotNull(reportedLanguage(row))
                if (options.isEmpty()) return 1
                if (prefs.preferredAudioOnly && allowed.isNotEmpty() && options.none { it in allowed }) return null
                return if (wanted.isEmpty()) 1 else if (options.any { it in wanted }) 0 else 2
            }
            // Only a numbered match can explain a missing part suffix. On a raw
            // listing "Going.Dutch" must not mask Dutch for "Going Dutch (1)".
            val file = row.filename.orEmpty()
            val caption = if (captionPart.containsMatchIn(title) &&
                episodeTitle(file) == SourceTitleMatch.normalized(captionPart.replace(title, "")) &&
                (target == null || episodeFileClaim(file, DebridResolver.Episode(target.season, target.episode)) != true))
                "" else title
            // A vertical list of standalone audio flags is the same offer as a single
            // line of flags. Other fields, including explicit audio claims, still veto.
            val lines = row.description?.lines().orEmpty()
            val badges = lines.filter { it.trim() in flagLanguages }
            val listed = if (badges.size < 2) row else row.copy(description =
                (lines.filterNot { it.trim() in flagLanguages } + badges.joinToString(" ")).joinToString("\n"))
            if (prefs.preferredAudioOnly && allowed.isNotEmpty() && allowed.none { listed.audioCompatible(true, it, caption) })
                return null
            if (wanted.isEmpty()) return 1
            if (wanted.none { listed.audioCompatible(true, it, caption) }) return 2
            return if (wanted.any { language ->
                reportedLanguage(row) == language || row.hasSingleLanguageLabel(language, series, caption) ||
                    row.hasLanguageOption(language, series, caption)
            }) 0 else 1
        }

        fun reportedLanguage(row: StreamSource) =
            StreamRanking.continuityLanguage(row) ?: row.memberLanguage() ?: row.groupLanguage()
        // A bare picture tag is not an audio declaration. Explicit Audio fields
        // keep their meaning even when their codes resemble technical metadata.
        private val pictureLabel = Regex("""(?i)(?<![a-z0-9])(?:dv|dovi)(?![a-z0-9])""")
        private val providerLabel = Regex("""(?i)(?:^|[|])\s*(?:cr|vo|(?-i:iT))\s*(?=[|]|$)""")
        private val captionField = Regex("""(?i)(?:^|[|•·])\s*\[?sub(?:s|titles?)?\]?(?:[ :=,]+(?:[\p{L}]+|[\x{1F1E6}-\x{1F1FF}]{2}))*\s*(?=[|]|$)""")
        private val captionEnd = Regex("""(?i)^(?:[a-z]{2,20}[ ._-]+)?sub(?:s|titles?)?$""")
        private val technicalAmbiguity = Regex("""(?i)(?<![a-z0-9])no[ ._-]+english(?![a-z0-9])""")
        private val spokenQuality = Regex("""^(?:2160|1080|720)p +""")
        private val spokenList = Regex("""^[A-Z]{2,3}(?: +[A-Z]{2,3}){1,7}$""")
        private val subtitleSign = Regex("""(?i)💬|📝|📜|🔤|🔠|🗨|(?<![a-z0-9])cc(?=[ :=])""")
        private val speechSign = Regex("""(?i)🔊|🎧|🗣|(?<![a-z0-9])audio(?![a-z0-9])""")
        private val badgeSign = Regex("""(?i)\[\s*(?:(?:$SERVICES)\s*[+⚡]?|[a-z0-9]{2,18}\s*[+⚡])\uFE0F?\s*]""")
        private val trackSeparator = Regex("""[ \t,|•·/&+]+""")

        private val subtitleCount = Regex("""(?i)\[multi(?:ple)?[ _-]*sub(?:title)?s?]((?:[ ._-]*\[[a-z]{2,3}(?:-[a-z]{2})?]){0,40})""")
        private val subtitleTag = Regex("""\[([a-zA-Z]{2,3})(?:-[a-zA-Z]{2})?]""")
        private fun String.dialogueField(): String {
            val sign = subtitleSign.find(this)
            val spoken = if (sign == null) this else {
                val following = speechSign.find(this, sign.range.last + 1)
                take(sign.range.first) + " " + following?.let { substring(it.range.first) }.orEmpty()
            }
            // Only the bracketed languages immediately after a subtitle marker are captions.
            val unbadged = if ('[' in spoken) subtitleCount.replace(badgeSign.replace(spoken, " ")) { match ->
                val codes = match.groupValues[1]
                if (subtitleTag.findAll(codes).all { isKnownAudioLanguage(it.groupValues[1]) }) " " else codes
            } else spoken
            val field = if (unbadged.contains("sub", true)) captionField.replace(unbadged) { match ->
                val values = match.value.trim().trim('[', ']', '|', '·', '•').trim().split(Regex("[ :=,]+")).drop(1)
                if (values.all { tagLanguage(it) != null || flags.matches(it) }) " " else match.value
            } else unbadged
            if (field.contains("audio", true)) return field
            if (captionEnd.matches(field.trim())) return ""
            return providerLabel.replace(pictureLabel.replace(field, " "), " ")
        }

        private const val FORMAT = """(?:[0-9]{3,4}p|uhd|4k|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|remux|atmos|hdr(?:10(?:\+|plus)?)?|[xh]\.?26[45]|hevc|av1|(?:ddp?|e?ac3|aac)?[257]\.1)"""
        private val pictureTag = Regex(
            """(?i)(?<![a-z0-9])($FORMAT)[ ._-]+(?:dv|cr|ae|cc)(?=[ ._-]+$FORMAT(?![a-z0-9])|\.(?:mkv|mp4|webm)$|$)""",
        )
        private val dtsProfile = Regex("""(?i)(?<![a-z0-9])dts[ ._-]+hd[ ._-]+hr(?![a-z0-9])""")
        private val channelLayout = Regex("""(?i)(?<![a-z0-9])audio[ ._:=\t-]+(?:(?:ddp?|dd[+]|(?:e[. -]?)?ac[. -]?3|aac|dts|dolby[ ._-]+digital(?:[ ._-]+plus)?)[ •·._-]*)?[1257]\.[01](?:\.[246])?(?![a-z0-9])""")

        private fun foreignAudio(value: String, wanted: String) = labels.findAll(value).any { token ->
            val word = token.value
            val code = word.lowercase()
            if (wanted != "en") {
                if (languageNames[code] == wanted ||
                    playbackAudioLanguage(code) == wanted) return@any false
                if (code == "en" || code == "eng" || code == "english") return@any true
            }
            // Java also recognizes legacy two-letter aliases such as “in”. A lowercase
            // alias inside a title is ordinary prose, unlike a standalone or bracketed tag.
            code in foreignNames || code != "eng" && code != "en" && word.length <= 3 &&
                (word.all(Char::isUpperCase) || word == code && code !in legacyLanguageCodes ||
                    value.getOrNull(token.range.first - 1) != ' ' || value.getOrNull(token.range.last + 1) != ' ') &&
                isKnownAudioLanguage(code)
        }

        fun observeEpisodeAudio(row: StreamSource?, caption: String? = null): Boolean {
            if (row?.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank()) return false
            // Conflicting catalogue metadata cannot establish what is audible.
            // Keep observing only a matching title when it would mask a language.
            if (!caption.isNullOrBlank()) {
                val title = row.filename?.let(::episodeTitle)
                if (title != null && SourceTitleMatch.normalized(caption) != title &&
                    title.split(' ').any { it in foreignNames } && EpisodeAudioText.titleWords(title)) return false
            }
            // A manual pick can use the main track heard on a named Usenet file
            // or a groupless hash. Observation grants no episode or transport access.
            if (row.url == null && (row.isUsenet && !row.isTorrent || row.isTorrent &&
                    !row.isUsenet && row.bingeGroup.isNullOrBlank() && row.infoHash?.matches(torrentHash) == true))
                return row.isFeatureCandidate && !row.liveEvidence && !row.isMediaServer &&
                    row.vortxProvider == null && !row.communityJsTransport && row.filename?.let(::seriesPrefix) != null
            val voice = reportedLanguage(row) ?: "en"
            if (row.isTorrent) return row.url == null && (row.indexedEpisode(voice, caption) ||
                row.providerShape() && row.filename?.let(::seriesPrefix) != null)
            if (row.directEpisode(voice, caption)) return true
            // A displayed flag or language can differ from the selected decoder
            // track. Permit observation only, never a source switch on that basis.
            if (row.filename?.let(::seriesPrefix) == null) return false
            return listOfNotNull(row.title, row.quality, row.description).any { value ->
                value.lineSequence().any { line ->
                    val option = languageNames[line.trim().lowercase()] ?:
                        flags.findAll(line.dialogueField()).mapNotNull { flagLanguages[it.value] }.firstOrNull()
                    option != null && option != voice && row.directEpisode(option, caption)
                }
            }
        }

        private fun StreamSource.stableGroup() = !perFile.matches(bingeGroup.orEmpty())
        private fun StreamSource.wrappedPerFile() = !stableGroup() && !addon.substringBefore('.').equals("torrentio", true)
        internal fun fileSpecificGroup(row: StreamSource) = !row.fixedGroup()

        private fun StreamSource.fixedGroup() = !fileGroup.matches(bingeGroup.orEmpty()) &&
            !torrentHash.matches(bingeGroup.orEmpty())

        // A bracketed release may omit WEB/BD. Restrict this fallback to the
        // exact indexed pack route and require both raw member names and resolutions.
        private data class BracketPack(
            val host: String, val service: String, val file: StreamRanking.EpisodeFile, val height: Int,
        )

        private fun StreamSource.bracketPack(counted: Boolean = false): BracketPack? {
            val name = filename?.takeIf { it.isVideoMember() } ?: return null
            val group = bingeGroup?.takeIf(perFile::matches) ?: return null
            val hash = group.substringAfterLast('|')
            val link = url?.toHttpUrlOrNull() ?: return null
            val parts = link.encodedPathSegments
            if (isTorrent || isUsenet || requestHeaders.isNotEmpty() || !link.ordinaryDelivery() ||
                link.port != 443 || link.username.isNotEmpty() || link.password.isNotEmpty() ||
                link.query != null || link.fragment != null || parts.size != 7 || parts[0] != "resolve" ||
                !opaqueParameter.matches(parts[2]) || ".." in parts[2] || parts[2].equals("null", true) ||
                parts[2].equals("undefined", true) ||
                parts[3] != hash || parts[4] != "null" || infoHash != null && !infoHash.equals(hash, true) ||
                parts[5].any { it !in '0'..'9' } || link.pathSegments[6] != name || name != member() ||
                name.withoutMemberCredit() == null || !counted &&
                episodeMarker.findAll(name.numberedLabel()).singleOrNull() == null && seriesPrefix(name) == null &&
                name.absoluteAnimeFile() == null)
                return null
            val index = parts[5].toIntOrNull() ?: return null
            if (fileIdx != null && fileIdx != index || !StreamRanking.hasCachedBadge(this)) return null
            val service = deliveryService(true)
            if (service == StreamRanking.ServiceProvider.UNKNOWN || !consistentService(service) ||
                StreamRanking.provider(parts[1]) != service || !serviceMarker.matches(parts[1])) return null
            val file = StreamRanking.episodeFile(this)
            val height = memberHeight() ?: return null
            return BracketPack(link.host, parts[1], file, height)
        }

        // A resolver's index and the service's download ID identify a file.
        // The torrent hash names a pack and a CDN hostname can rotate per file.
        internal fun resolverSlot(path: List<String>): List<String>? {
            val fields = when {
                path.size == 8 && path[1] == "playback" -> path.subList(2, 5)
                path.size == 10 && path[4] == "strem" -> path.subList(7, 9)
                else -> return null
            }
            if (!torrentHash.matches(fields.first()) ||
                fields.drop(1).any { part -> part.isEmpty() || part.any { it !in '0'..'9' } }) return null
            return listOf(fields.first().lowercase()) + fields.drop(1).map { it.trimStart('0') }
        }

        internal class CountRoute(val host: String, val folder: String, val member: String)
        private val rdServer = Regex("""[a-z0-9-]+\.download\.real-debrid\.com""")
        private val rdMember = Regex("""[A-Za-z0-9_-]{8,128}""")
        internal fun countRoute(row: StreamSource): CountRoute? {
            val link = episodeDelivery(row.url ?: return null) ?: return null
            val name = row.filename ?: return null
            if (link.query != null || row.isTorrent || row.isUsenet || row.requestHeaders.isNotEmpty() ||
                row.infoHash != null || row.fileIdx != null || link.pathSegments.last() != name ||
                !StreamRanking.hasCachedBadge(row) || StreamRanking.reportsCacheMiss(row)) return null
            val path = link.encodedPathSegments
            if (!row.fixedGroup()) {
                if (link.host != "torrentio.strem.fun" || row.bracketPack(counted = true) == null) return null
                return CountRoute(link.host, path.take(5).joinToString("/"), path[5].toInt().toString())
            }
            if (!rdServer.matches(link.host) || path.size != 3 || path[0] != "d" || !rdMember.matches(path[1]) ||
                aliasService(row) != StreamRanking.ServiceProvider.REAL_DEBRID.name ||
                StreamRanking.episodeFile(row).team == null) return null
            return CountRoute("download.real-debrid.com", "d", path[1])
        }

        private fun StreamSource.countedGroup() = fixedGroup() || countRoute(this) != null

        private fun StreamSource.sharedPackMember(wanted: String, caption: String?) =
            requestHeaders.isEmpty() && provesEdition(wanted, caption, requirePack = true)

        private fun HttpUrl.playbackRoute() = pathSegments.take(4) == listOf("api", "v1", "debrid", "playback")

        private fun HttpUrl.ordinaryDelivery() = isHttps && publicDeliveryName()

        internal fun episodeDelivery(address: String) = address.toHttpUrlOrNull()?.takeIf {
            it.ordinaryDelivery() && it.port == 443 && it.username.isEmpty() && it.password.isEmpty() && it.fragment == null
        }

        private val seriesId = Regex("""[1-9][0-9]{3,14}\.(?:mkv|mp4|m4v|webm)""")
        private val seriesField = Regex("""[a-zA-Z0-9_-]{1,96}""")

        // These are two opaque fields of the mounted /series route. Neither a
        // language nor episode metadata can be inferred from them. Never move them.
        private fun HttpUrl.seriesFile(row: StreamSource): Boolean {
            val name = row.filename ?: return false
            if (pathSegments.size != 4 || pathSegments.first() != "series" || query != null || fragment != null ||
                username.isNotEmpty() || password.isNotEmpty() || row.requestHeaders.isNotEmpty() ||
                row.url != toString() || !name.isVideoMember() || seriesPrefix(name) == null ||
                episodeMarker.findAll(name).singleOrNull() == null ||
                name.releaseTags().let { it.height == null || it.grade == null || it.team == null }) return false
            val leaf = pathSegments.last()
            if (leaf != name && (!seriesId.matches(leaf) || leaf.substringAfterLast('.') != name.substringAfterLast('.')))
                return false
            return encodedPathSegments.subList(1, 3).all {
                seriesField.matches(it) && !episodeMarker.containsMatchIn(it) && !seasonHeading.containsMatchIn(it) &&
                    !pickedEpisodeNumber.containsMatchIn(it) && !selector.matches(it.lowercase())
            }
        }

        // Some routes identify the catalogue episode in the folder but use
        // the release's own count for the actual file. Validate both.
        private fun HttpUrl.episodeAddressAgrees(season: Int, episode: Int, file: DebridResolver.Episode) = query == null &&
            newBuilder().setPathSegment(pathSegments.lastIndex, "file.mkv").build().episodeLinkAgrees(season, episode) &&
            newBuilder().encodedPath("/").addPathSegment(pathSegments.last()).build().episodeLinkAgrees(file.season, file.episode)

        private fun HttpUrl.sameFolder(other: HttpUrl) = scheme == other.scheme && host == other.host &&
            port == other.port && encodedPathSegments.dropLast(1) == other.encodedPathSegments.dropLast(1)

        private fun HttpUrl.plainFile(row: StreamSource): Boolean {
            val name = row.filename ?: return false
            if (scheme != "http" || host.endsWith('.') || host == "localhost" || host.endsWith(".localhost") ||
                !publicDeliveryName() && !host.all { it.isDigit() || it == '.' } ||
                runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(host) }.isFailure ||
                username.isNotEmpty() || password.isNotEmpty() || fragment != null || row.url != toString() ||
                !row.fixedGroup() || row.requestHeaders.isNotEmpty() || pathSegments.last() != name && !seriesFile(row) ||
                !name.isVideoMember() || seriesPrefix(name) == null || episodeMarker.findAll(name).singleOrNull() == null)
                return false
            val tags = StreamRanking.mediaFileTags(name)
            if (tags.height == null || tags.grade == null || tags.team == null) return false
            // A delivery signature comes from this row. Never copy a parameter from
            // the mounted request or allow a second target in the query or folder.
            if (querySize != queryParameterNames.size || (0 until querySize).any {
                    queryParameterName(it) !in setOf("token", "sig", "signature", "exp", "expires") ||
                        !opaqueParameter.matches(queryParameterValue(it).orEmpty()) ||
                        ".." in queryParameterValue(it).orEmpty()
                }) return false
            val folder = pathSegments.dropLast(1)
            if (folder.take(3) == listOf("api", "v1", "proxy"))
                return query == null && folder.size == 4 && ".." !in folder.last() &&
                    opaqueParameter.matches(folder.last().removePrefix("e.")) && !folder.last().isVideoMember()
            if (playbackRoute())
                return query == null && folder.size in 7..8 && folder[5] == "-" &&
                    folder.drop(4).all { opaqueParameter.matches(it) && ".." !in it }
            return folder.none { part ->
                part.isBlank() || part.any { it in "/\\?#%;:&@" || it.isISOControl() } ||
                    part.lowercase() in setOf("api", "proxy", "resolve", "resolver", "redirect", "playback", "debrid") ||
                    part.isVideoMember()
            }
        }

        private fun HttpUrl.samePlainOrigin(other: HttpUrl) =
            scheme == other.scheme && host == other.host && port == other.port &&
                playbackRoute() == other.playbackRoute() &&
                (pathSegments.take(3) == listOf("api", "v1", "proxy")) ==
                    (other.pathSegments.take(3) == listOf("api", "v1", "proxy")) &&
                queryParameterNames == other.queryParameterNames

        private fun HttpUrl.publicDeliveryName(): Boolean {
            val name = host.trimEnd('.')
            val suffix = name.substringAfterLast('.')
            return '.' in name && suffix.length >= 2 && suffix.all { it in 'a'..'z' } &&
                suffix !in setOf("localhost", "local", "lan", "internal", "home", "arpa") && !homeAddress()
        }

        private fun HttpUrl.homeAddress(): Boolean {
            if (host.endsWith(".local") && host != "localhost.local" && host.substringBeforeLast('.').any(Char::isLetter))
                return true
            val parts = host.split('.')
            if (parts.size != 4 || parts.any { it.toIntOrNull() !in 0..255 || it.toInt().toString() != it }) return false
            return parts[0] == "10" || parts[0] == "192" && parts[1] == "168" ||
                parts[0] == "172" && parts[1].toInt() in 16..31 ||
                parts[0] == "100" && parts[1].toInt() in 64..127
        }

        private val simpleAgent = Regex("""[a-zA-Z][a-zA-Z0-9 ._/-]{0,95}""")
        private fun StreamSource.clientHeaders() = requestHeaders.size == 2 &&
            requestHeaders.any { (name, value) -> name.equals("Accept", true) && value == "*/*" } &&
            requestHeaders.any { (name, value) -> name.equals("User-Agent", true) && simpleAgent.matches(value) }

        private fun StreamSource.plainHeaders(): Boolean {
            if (requestHeaders.isEmpty()) return true
            if (clientHeaders()) return fixedGroup() && url?.toHttpUrlOrNull()?.ordinaryDelivery() == true
            val header = requestHeaders.entries.singleOrNull() ?: return false
            if (!header.key.equals("Referer", true) || url?.toHttpUrlOrNull()?.homeAddress() != false) return false
            val origin = header.value.toHttpUrlOrNull() ?: return false
            return origin.isHttps && origin.username.isEmpty() && origin.password.isEmpty() && origin.encodedPath == "/" &&
                origin.query == null && origin.fragment == null && header.value.trimEnd('/') == origin.toString().trimEnd('/') &&
                runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(origin.host) }.isSuccess
        }

        private val pickedEpisodeNumber = Regex("""(?i)(?<![a-z0-9])e([0-9]{1,4})(?:v[0-9]+)?(?![a-z0-9])""")

        private val clipCredit = Regex("""(?i)(?<![\p{L}\p{N}])(?:teasers?|webisodes?|bonus|nced|ncop)\d*(?![\p{L}\p{N}])""")

        internal data class PresentedName(val series: String, val country: String?, val year: Int?, val service: String)

        // Missing service is neutral. Conflicting badges are not evidence for an alias.
        internal fun aliasService(row: StreamSource): String? {
            val service = row.deliveryService(true)
            val badges = row.otherServiceBadges()
            if (!row.consistentService(service) || badges.size > 1 ||
                badges.isNotEmpty() && service != StreamRanking.ServiceProvider.UNKNOWN) return null
            val link = row.url?.toHttpUrlOrNull()
            if (link != null && (!link.host.agreesWith(service) || link.pathSegments.any { !it.agreesWith(service) }))
                return null
            return service.takeUnless { it == StreamRanking.ServiceProvider.UNKNOWN }?.name ?: badges.singleOrNull().orEmpty()
        }

        // An ungrouped file or a Usenet item can prove the spelling of a title without
        // proving a release team. Only a presented, explicitly numbered member can do so.
        internal fun presentedName(row: StreamSource, season: Int, number: Int): PresentedName? {
            if (row.isTorrent) return null
            return numberedName(row, season, number)
        }

        // Only for ordering after an installed debrid file was presented. Never an alias or a play grant.
        internal fun debridTeamName(row: StreamSource, season: Int, number: Int): PresentedName? {
            val file = row.filename ?: return null
            if (!row.isTorrent || !row.providerShape() || row.archive != null || row.indexedTorrentEvidence != row.fileIdx ||
                row.infoHash?.all { it == '0' } != false || (row.videoSize ?: 1L) <= 0 ||
                file != file.trim() || file.any { it in "/\\?#%" || it.isISOControl() }) return null
            val tags = StreamRanking.mediaFileTags(file)
            if (tags.team == null || listOfNotNull(row.title, row.description, row.quality).any { text ->
                text.lineSequence().any { !tags.accepts(it.headingTags(file), tags.height ?: 0) }
            }) return null
            return numberedName(row, season, number)
        }

        // A complete scene release may lack its container in the next listing.
        // This spelling is only evidence for a resume, never an Up Next alias.
        internal fun resumeName(row: StreamSource, season: Int, number: Int): PresentedName? =
            if (row.isTorrent) null else numberedName(row, season, number, resume = true)

        private fun numberedName(row: StreamSource, season: Int, number: Int, resume: Boolean = false): PresentedName? {
            if (!row.isFeatureCandidate || row.liveEvidence || row.isMediaServer ||
                row.vortxProvider != null || row.communityJsTransport || row.sourceInstallation == null ||
                row.nativePlaybackToken.isNullOrBlank() || season <= 0 || number <= 0) return null
            val file = row.filename ?: return null
            val release = resume && !file.isVideoMember() && file.isNumberedRelease()
            if (!file.isVideoMember() && !release) return null
            val selected = row.member() ?: return null
            if (file != selected && !(release && selected.isVideoMember() && selected.substringBeforeLast('.') == file))
                return null
            val member = file.withoutMemberCredit() ?: return null
            if (episodeFileClaim(member, DebridResolver.Episode(season, number)) != true) return null
            val title = seriesPrefix(member) ?: return null
            if (member.namesClip(title, null) || clipCredit.containsMatchIn(member) ||
                behindScenes.containsMatchIn(member)) return null
            val service = aliasService(row) ?: return null
            if (!row.isTorrent && !row.isUsenet && row.url == null) return null
            val expected = DebridResolver.Episode(season, number)
            if (listOfNotNull(row.title, row.description, row.quality).any { field ->
                field.lineSequence().any { episodeFileClaim(it, expected) == false && !it.coversMember(file, expected) }
            }) return null
            for (url in listOfNotNull(row.url) + row.usenetUrls) {
                val link = url.toHttpUrlOrNull() ?: return null
                val leaf = link.pathSegments.lastOrNull() ?: return null
                if (!link.episodeLinkAgrees(season, number) || leaf.isVideoMember() && leaf != file &&
                    !(release && leaf.substringBeforeLast('.') == file)) return null
                val named = (0 until link.querySize).mapNotNull { index ->
                    link.queryParameterValue(index)?.takeIf { link.queryParameterName(index).lowercase() in namedFileFields }
                }
                if ((link.episodePathLabels() + named).any { label ->
                    val claim = label.withoutMemberCredit() ?: return null
                    seriesPrefix(claim)?.let { it != title } == true || claim.namesClip(title, null) ||
                        clipCredit.containsMatchIn(claim)
                }) return null
            }
            val edition = EpisodeHeadings.edition(title)
            val series = EpisodeHeadings.base(edition)
            return PresentedName(series, edition.takeIf { it != series }, EpisodeHeadings.years(title)?.first, service)
        }

        // Numbered files can use a localized name, but the incoming row must never supply
        // its own alias. Only the catalogue and this viewer's presented source can do that.
        internal class EpisodeLabelCheck(
            private val detail: MetaDetail, private val episode: Episode, watched: String? = null,
            private val remembered: ((String, String?, IntRange?) -> Boolean?)? = null,
            private val witnessRows: Set<StreamSource>? = null,
            private val seasonWitness: Set<String> = emptySet(),
            private val priorSeason: Int? = null,
            private val presentedFile: String? = null,
            private val wholeList: Boolean = false,
            private val alternateTitle: String? = null,
            private val watchedListing: StreamSource? = null,
            private val countedRows: Set<StreamSource> = emptySet(),
            val countedRow: StreamSource? = null,
        ) {
            // Other providers cannot establish an alias. Retain explicit conflicts with
            // the saved edition even when a row can only use the catalogue spelling.
            private val catalogueOnly: EpisodeLabelCheck? = if (witnessRows == null) null else
                EpisodeLabelCheck(detail, episode, remembered = { stem, country, years ->
                    remembered?.invoke(stem, country, years)?.takeIf { !it }
                }, priorSeason = priorSeason)
            // A complete Up Next listing can try an uncertain name last. Limit that exception to
            // this exact numbered member. Episode, clip, link and delivery checks still apply.
            val alternate get() = alternateTitle != null
            fun forSource(row: StreamSource): EpisodeLabelCheck {
                val check = if (witnessRows == null || row in witnessRows) this else requireNotNull(catalogueOnly)
                if (row in countedRows) return EpisodeLabelCheck(detail, episode, priorSeason = priorSeason,
                    presentedFile = row.filename, countedRow = row)
                if (!wholeList) return check
                val title = numberedMember(row)?.withoutMemberCredit()?.let(::seriesPrefix) ?: return check
                // A pack naming the catalogue series cannot lend its identity to a
                // different numbered file or excuse the file's conflicting edition.
                if (check.acceptsTitle(title)) return check
                val name = check.edition(title)
                val stem = EpisodeHeadings.base(name)
                if (EpisodeHeadings.labels(row).any {
                    check.acceptsTitle(it) && (check.edition(it) != stem || check.date.years(title) != null ||
                        name == stem || check.remembered?.invoke(stem, name, null) == false)
                }) return check
                if (presentedName(row, episode.season, episode.episode) == null &&
                    debridTeamName(row, episode.season, episode.episode) == null) return check
                return EpisodeLabelCheck(detail, episode, remembered = check.remembered,
                    priorSeason = priorSeason, alternateTitle = title)
            }
            val seasonYear = seasonYear(detail, episode.season)
            private val series = SourceTitleMatch.normalized(detail.name)
            internal val presentedDirectRow get() = if (presentedFile == null) null else
                witnessRows?.singleOrNull()?.takeIf { it.filename == presentedFile && it.url != null &&
                    !it.isTorrent && !it.isUsenet && !it.isMediaServer && !it.communityJsTransport && it.vortxProvider == null }
            internal fun repeats(label: String) = presentedFile != null && watchedListing != null &&
                (label == watchedListing.title || label == watchedListing.description || label == watchedListing.quality)
            internal fun presentedFileFor(label: String) = presentedFile?.takeUnless {
                SourceTitleMatch.normalized(label) == series
            }
            private val ordinalAllowed by lazy {
                (priorSeason == null || priorSeason == 1) && detail.mapsFirstSeasonOrdinal(episode)
            }
            private val expected = DebridResolver.Episode(episode.season, episode.episode)
            private val names = listOfNotNull(series, watched)
            private val date = CatalogueDate(detail.name, SourceTitleMatch.year(detail.releaseInfo))
            private fun edition(name: String) = date.edition(name)
            private val years = names.mapNotNull { date.years(it)?.first } + listOfNotNull(date.broadcast)
            private val countries = names.map(::edition).filter { EpisodeHeadings.base(it) != it }

            private fun acceptsTitle(label: String, headingFor: String? = null, seasonLabel: Boolean = false): Boolean {
                if (label == alternateTitle) return true
                val name = edition(label)
                val stem = EpisodeHeadings.base(name)
                // A heading without a country makes no new country claim. Only the
                // independently numbered member may supply that missing part.
                val country = name.takeIf { it != stem } ?: headingFor?.takeIf { it != stem && EpisodeHeadings.base(it) == stem }
                val span = date.years(label)
                if (date.literal && stem == EpisodeHeadings.edition(series)) return false
                val known = names.any { EpisodeHeadings.base(edition(it)) == stem }
                val hint = remembered?.invoke(stem, country, span?.takeUnless { seasonYear != null && it.includesYear(seasonYear) })
                if (!known && hint == null) return headingFor != null
                if (span != null && years.any { !span.includesYear(it) } &&
                    (seasonYear == null || !span.includesYear(seasonYear)) && !(seasonLabel && seasonYear == null &&
                        label in seasonWitness && span.first == span.last && span.first > (date.broadcast ?: return false)))
                    return false
                if (countries.any { EpisodeHeadings.base(it) == stem && it != country }) return false
                return hint ?: (headingFor != null && name == stem || names.any { edition(it) == name })
            }

            // A new file can introduce a year only if the catalogue, season or watched file confirms it.
            fun confirmedEdition(row: StreamSource, watchedYear: Int?): Boolean {
                val name = row.filename?.withoutMemberCredit()?.let(::seriesPrefix) ?: return false
                val span = date.years(name) ?: return true
                return years.any { it in span } || seasonYear?.let { it in span } == true ||
                    watchedYear?.let { it in span } == true
            }

            fun permitsCaption(row: StreamSource) = !row.ambiguousClip(episode.title) && !row.packSupplement(episode.title) &&
                row.filename?.clipMember(null, episode.title, series) != true &&
                (countedRow == row || row.filename?.fileCount(detail.name)?.let {
                    episode.season > 1 && it.season == null && it.number >= episode.episode + 10 &&
                        it.coordinate != expected
                } != true)

            // A display heading may describe the collection or an episode translation.
            // It cannot supply the proof needed to relax its own title check.
            fun numberedMember(row: StreamSource): String? = row.filename?.takeIf { file ->
                (file.isVideoMember() || file.isNumberedRelease()) && episodeFileClaim(file, expected) == true &&
                    file.withoutMemberCredit()?.let(::seriesPrefix) != null
            }

            fun provenMember(row: StreamSource): String? = numberedMember(row)?.takeIf { file ->
                file == presentedFile || file.releaseTags().let { it.height != null && it.grade != null && it.team != null }
            }

            // Inspect credits after the field marker but before displayLabel can remove them.
            private fun String.checkedLabel(file: String? = null) =
                fieldPrefix.replaceFirst(trim(), "").withoutMemberCredit()?.checkedDisplayLabel(file)

            private val repeated by lazy { watchedListing?.listingEditions().orEmpty() }
            private fun conflictsWithShow(raw: String) = raw.editionConflict { heading ->
                val stem = EpisodeHeadings.base(edition(heading))
                names.any { EpisodeHeadings.base(edition(it)) == stem } && heading !in repeated && !acceptsTitle(heading) &&
                    !(heading.ambiguousRegion(edition(series)) && countries.isEmpty() &&
                        repeated.none { EpisodeHeadings.base(edition(it)) == stem && edition(it) != stem })
            }

            fun agreesDisplay(label: String, file: String): Boolean = label.lineSequence().all { raw ->
                if (conflictsWithShow(raw)) return@all false
                val line = raw.checkedLabel(file) ?: return@all false
                val heading = line.packFolder(file) ?: line
                val member = file.withoutMemberCredit()?.let(::seriesPrefix)?.let(::edition) ?: return@all false
                val pack = packTitle.find(heading)
                if (pack != null) return@all heading.coversMember(file, expected) &&
                    acceptsTitle(SourceTitleMatch.normalized(pack.groupValues[1]), member)
                if (heading.isVideoMember()) return@all agrees(heading)
                if (heading.namesEvent(episode.title)) return@all false
                if (pickedEpisodeNumber.findAll(heading).any { it.groupValues[1].toInt() != episode.episode } ||
                    episodeFileClaim(heading, expected) == false ||
                    !episodeMarker.replace(heading, " ").seasonAgrees(series, episode.season, series, true, file))
                    return@all false
                val normalized = SourceTitleMatch.normalized(heading)
                val tag = normalized.removePrefix("$series ")
                if (normalized != series && tag != SourceTitleMatch.normalized(episode.title) &&
                    (extra.containsMatchIn(tag) || clipCredit.containsMatchIn(tag) || behindScenes.containsMatchIn(tag)))
                    return@all false
                val boundary = listOfNotNull(episodeMarker.find(heading), seasonHeading.find(heading),
                    ordinalSeason.find(heading)).minOfOrNull { it.range.first }
                val prefix = heading.take(boundary ?: heading.length)
                val name = SourceTitleMatch.normalized(prefix.take(releaseStart.find(prefix)?.range?.first ?: prefix.length))
                acceptsTitle(name, member) &&
                    acceptsTitle(SourceTitleMatch.normalized(releaseStart.replace(prefix, " ")), member)
            }

            fun agrees(label: String, file: String? = null): Boolean = label.lineSequence().all { raw ->
                if (file != null && conflictsWithShow(raw)) return@all false
                val headingText = raw.trim()
                if (countedRow != null && headingText.substringAfterLast('/') == countedRow.filename) {
                    return@all '/' !in headingText || agrees(headingText.substringBeforeLast('/'))
                }
                // A first-season batch is a range, not a claim that every
                // member is its first episode. Check the selected file itself.
                val seasonBatch = " - " in headingText && episodeBatch.containsMatchIn(headingText)
                if (!seasonBatch && file != null) headingText.ordinalRange()?.let { range ->
                    val member = file.absoluteAnimeFile() ?: return@all false
                    val (title, start, end, size) = range.destructured
                    return@all ordinalAllowed && title == member.title && member.number == episode.episode &&
                        start.toInt() > 0 && member.number in start.toInt()..end.toInt() &&
                        size == file.drop(member.suffixStart).trimStart().substringBefore(' ')
                }
                // Interpret a spaced episode number before checking season ranges.
                // The synthetic container is only used to validate the heading.
                val display = if (!seasonBatch && (headingText.endsWith(']') || headingText.endsWith(')')) && " - " in headingText &&
                    absoluteEpisode.containsMatchIn(headingText) && packHeight.containsMatchIn(headingText)) "$headingText.mkv" else raw
                if (display != raw && file != null) {
                    val height = file.releaseTags().height
                    if (height != null && packHeight.findAll(display).any { (it.groups[1]?.value?.toInt() ?: 2160) != quality(height) })
                        return@all false
                }
                val original = display.checkedLabel(file?.takeUnless { display.isVideoMember() }) ?: return@all false
                // A later season can carry a separate running count in its display
                // title. Never use that count to establish an episode or a file.
                if (display != raw && file != null && episode.season > 1 && file.isVideoMember()) {
                    original.absoluteAnimeFile()?.let { ordinal ->
                        val title = SourceTitleMatch.normalized(ordinal.title)
                        val size = original.substring(ordinal.suffixStart).removeSuffix(".mkv").trim()
                        if (ordinal.number > episode.episode && packHeight.matches(size.removeSurrounding("(", ")").removeSurrounding("[", "]")) &&
                            title == file.withoutMemberCredit()?.let(::seriesPrefix) && acceptsTitle(title) &&
                            file.releaseTags().let { it.team != null && it.height != null } &&
                            episodeFileClaim(file, expected) == true) return@all true
                    }
                }
                val name = original.numberedLabel()
                val running = name.substringAfterLast('/').substringAfterLast('\\').absoluteAnimeFile() != null
                if (running && !ordinalAllowed) return@all false
                if (pickedEpisodeNumber.findAll(name).any { it.groupValues[1].toInt() != episode.episode } ||
                    episodeFileClaim(name, expected) == false) return@all false
                val prefix = seriesPrefix(name)
                if (prefix != null && (!acceptsTitle(prefix) ||
                    (running || name != original) && !date.admitsOrdinal(prefix, seasonYear))) return@all false
                val heading = if (name.isVideoMember()) null else name.seasonClaim()?.let { (label, season) ->
                    (if (file != null) collectionWords.replace(label, "") else label) to season
                }
                val member = if (heading == null) null else file?.withoutMemberCredit()?.let(::seriesPrefix)?.let(::edition)
                    ?.takeIf { it == edition(heading.first) || EpisodeHeadings.base(it) == edition(heading.first) }
                if (heading != null && heading.first.isNotEmpty() &&
                    !acceptsTitle(heading.first, member,
                        seasonLabel = heading.second == episode.season &&
                        seasonHeading.findAll(name).singleOrNull()?.groups?.get(2) == null)) return@all false
                val title = prefix ?: member ?: series
                val caption = episode.title
                val claim = SourceTitleMatch.normalized(name)
                if (claim != series && claim != SourceTitleMatch.normalized(caption) &&
                    (name.namesClip(title, caption) || behindScenes.containsMatchIn(name.episodeTags(caption)) ||
                        clipCredit.containsMatchIn(name.episodeTags(caption)))) return@all false
                // A route may repeat the exact edition of this file, never a third spelling.
                val span = if (file == null) null else name.seriesHeading(series, raw)?.takeIf {
                    date.years(it)?.let { range -> range.first < range.last } == true
                }
                if (span != null && !acceptsTitle(span)) return@all false
                name.consistentSeries(title, episode.season, series, alternate = span ?: alternateTitle) ||
                    names.any { name.consistentSeries(it, episode.season, series, alternate = alternateTitle) }
            }
        }

        private fun String.junkMember(): Boolean {
            val suffix = numberedLabel().episodeEnding() ?: this
            val tags = if (isVideoMember()) suffix.substringBeforeLast('.') else suffix
            return StreamRanking.junkClass(tags.lowercase()) != null
        }

        // A manual provider pick still has to respect the playing file's resolution
        // and fixed source family, even if the display badge advertises something else.
        private fun StreamSource.contradictsPick(watched: StreamSource): Boolean {
            val name = filename ?: return false
            if (name.junkMember()) return true
            val previous = watched.memberHeight()
            if (previous != null && memberHeight()?.let { quality(it) < quality(previous) } == true) return true
            val before = watched.bingeGroup?.split('|') ?: return false
            val after = bingeGroup?.split('|') ?: return false
            if (before.size < 3 || after.size < 3 || before[0] != after[0]) return false
            val played = watched.filename?.releaseTags()
            val offered = name.releaseTags()
            val grade = played?.grade ?: StreamRanking.mediaFileTags(before[2]).grade ?: return false
            val next = offered.grade ?: StreamRanking.mediaFileTags(after[2]).grade ?: return false
            // Keep the same team's WEBRip on a WEB-DL listing, as for direct episodes.
            return next != grade && !(grade == webDownload && next == webRip && played?.team != null &&
                played.team == offered.team && sameSeriesName(watched, this))
        }

        internal fun requiresPickedNumber(watched: StreamSource?) = watched != null &&
            (watched.isUsenet || watched.isTorrent) && watched.filename?.let {
                episodeMarker.containsMatchIn(it.numberedLabel()) || it.numberedLabel().absoluteAnimeFile() != null
            } == true

        private val airStamp = Regex(
            """(?i)(?<![a-z0-9])(?:((?:19|20)[0-9]{2})[ ._-]([0-9]{2})[ ._-]([0-9]{2})|""" +
                """(January|February|March|April|May|June|July|August|September|October|November|December)""" +
                """[ ._-]([0-9]{1,2})[ ,._-]+((?:19|20)[0-9]{2}))(?![a-z0-9])""",
        )

        private data class DatedMember(val show: String, val day: java.time.LocalDate) {
            fun names(catalogue: String) = show == catalogue ||
                ' ' in show && (catalogue == "$show live" || catalogue.endsWith(" with $show"))
        }

        private fun StreamSource.datedMember(season: Int, episode: Int): DatedMember? {
            val file = filename?.takeIf { it.isVideoMember() && airStamp.containsMatchIn(it) } ?: return null
            val stamp = airStamp.findAll(file).singleOrNull() ?: return null
            val (year, month, day, monthName, number, fullYear) = stamp.destructured
            val airDate = runCatching {
                if (year.isNotEmpty()) java.time.LocalDate.of(year.toInt(), month.toInt(), day.toInt())
                else java.time.LocalDate.of(fullYear.toInt(), java.time.Month.valueOf(monthName.uppercase()), number.toInt())
            }.getOrNull() ?: return null
            val prefix = file.take(stamp.range.first)
            val heading = episodeMarker.find(prefix)?.let {
                if (prefix.drop(it.range.last + 1).trim(' ', '.', '_', '-').isNotEmpty()) return null
                prefix.take(it.range.first)
            } ?: prefix
            val name = SourceTitleMatch.normalized(heading).takeIf { it.isNotBlank() } ?: return null
            val link = episodeDelivery(url ?: return null) ?: return null
            // In a filename ending 2024.04.28.1080p the generic ordinal reader
            // mistakes the day for episode 28. Mask only this checked date in an
            // identical leaf for label validation. Never use that URL for playback.
            val label = file.replaceRange(stamp.range, "airdate")
            val labels = if (link.pathSegments.last() == file)
                link.newBuilder().setPathSegment(link.pathSegments.lastIndex, label).build() else link
            if (isMediaServer || vortxProvider != null || !SourceWarmer.canStageLocally(this) || member() != file || !labels.episodeLinkAgrees(season, episode) ||
                episodeFileClaim(label, DebridResolver.Episode(season, episode)) == false ||
                separateEpisode.findAll(label).any { it.groupValues[1].toInt() != episode } ||
                seasonHeading.findAll(label).any { it.groupValues[1].toInt() != season || it.groups[2] != null } ||
                ordinalSeason.findAll(label).any { it.groupValues[1].toInt() != season } ||
                link.episodePathLabels().any { it != file && (it.isVideoMember() || airStamp.containsMatchIn(it)) } ||
                (0 until link.querySize).any { link.queryParameterName(it).lowercase() in namedFileFields &&
                    link.queryParameterValue(it)?.episodeRouteLabel() != file }) return null
            return DatedMember(name, airDate)
        }

        private fun Episode.utcDay() = automaticReleaseAtMs?.takeUnless { it == Long.MAX_VALUE }
            ?.let { java.time.Instant.ofEpochMilli(it).atZone(java.time.ZoneOffset.UTC).toLocalDate() }

        // Null leaves an undated member to the numbered and counted paths. A dated
        // member must name exactly one day in this catalogue, never a guessed interval.
        private fun matchesAirDate(row: StreamSource, next: Episode, detail: MetaDetail,
                                   watched: StreamSource, from: String?): Boolean? {
            if (row.filename?.let(airStamp::containsMatchIn) != true) return null
            if (from == null || from == next.id || detail.episodeForPick(next.id) != next ||
                watched.sourceInstallation == null || row.sourceInstallation !== watched.sourceInstallation ||
                row.addon != watched.addon || !sameService(watched, row) || !row.isFeatureCandidate || row.liveEvidence ||
                watched.nativePlaybackToken.isNullOrBlank() || row.nativePlaybackToken.isNullOrBlank() ||
                row.nativePlaybackToken == watched.nativePlaybackToken ||
                !watched.videoHash.isNullOrBlank() && row.videoHash.equals(watched.videoHash, true)) return false
            val origin = detail.episodeForPick(from) ?: return false
            val previous = episodeDelivery(watched.url ?: return false) ?: return false
            val url = episodeDelivery(row.url ?: return false) ?: return false
            if (previous.host == url.host && previous.pathSegments == url.pathSegments ||
                NextVideoBuffer.expiresAt(url)?.let { it <= System.currentTimeMillis() } == true) return false
            val candidate = row.datedMember(next.season, next.episode) ?: return false
            val series = SourceTitleMatch.normalized(detail.name)
            if (!candidate.names(series) || candidate.day != next.utcDay() ||
                detail.videos.singleOrNull { it.utcDay() == candidate.day } != next) return false
            val prior = watched.datedMember(origin.season, origin.episode)
            if (watched.filename?.let(airStamp::containsMatchIn) == true &&
                (prior == null || !prior.names(series) || prior.day == candidate.day ||
                    origin.released != null && prior.day != origin.utcDay())) return false
            if (candidate.show != series && (prior?.show != candidate.show || prior.day != origin.utcDay())) return false
            val check = EpisodeLabelCheck(detail, next, candidate.show)
            val file = row.filename
            return check.permitsCaption(row) && listOfNotNull(row.title, row.description, row.quality).all { field ->
                field.lineSequence().all { line ->
                    line.displayLabel(file) == file || !airStamp.containsMatchIn(line) && check.agrees(line, file)
                }
            } && url.episodePathLabels().all { it == file || check.agrees(it) }
        }

        // An explicit pick can use an ungrouped or Usenet publication. No label,
        // filename, URL or named query member may contradict the requested title.
        fun permitsPickedMember(row: StreamSource, detail: MetaDetail, episode: Episode,
                                watched: StreamSource? = null, from: String? = null): Boolean {
            if (!row.isFeatureCandidate || row.liveEvidence || detail.episodeForPick(episode.id) != episode) return false
            if (watched != null && requiresPickedNumber(watched) && (row.contradictsPick(watched) ||
                episodeFileClaim(row.filename ?: row.title, DebridResolver.Episode(episode.season, episode.episode)) != true))
                return false
            if (watched != null) matchesAirDate(row, episode, detail, watched, from)?.let { return it }
            val origin = from?.takeUnless { it == episode.id }?.let { detail.episodeForPick(it) }
            val witness = watched?.takeIf { it.sourceInstallation != null && it.sourceInstallation === row.sourceInstallation &&
                it.addon == row.addon && sameService(it, row) }
            val alias = witness?.filename?.takeIf { origin != null && it.isVideoMember() &&
                episodeFileClaim(it, DebridResolver.Episode(origin.season, origin.episode)) == true
            }?.withoutMemberCredit()?.let(::seriesPrefix)
            val seasonWitness = if (alias != null && origin?.season == episode.season)
                witness.seasonLabels(episode.season).intersect(row.seasonLabels(episode.season)) else emptySet()
            val check = EpisodeLabelCheck(detail, episode, alias, seasonWitness = seasonWitness,
                priorSeason = origin?.season, watchedListing = witness)
            return permitsMemberLabels(row, episode, check)
        }

        private fun permitsMemberLabels(row: StreamSource, episode: Episode, check: EpisodeLabelCheck): Boolean {
            val member = check.provenMember(row)
            val numbered = member ?: check.numberedMember(row)
            if (!check.permitsCaption(row) || row.filename?.let(check::agrees) == false ||
                !listOfNotNull(row.title, row.description, row.quality).all { field ->
                    field.lineSequence().all { line ->
                        if (member != null && (packTitle.containsMatchIn(line) ||
                                line.packFolder(member)?.let(packTitle::containsMatchIn) == true))
                            check.agreesDisplay(line, member)
                        else check.agrees(line, numbered)
                    }
                }) return false
            return (listOfNotNull(row.url) + row.usenetUrls).all { url ->
                val link = url.toHttpUrlOrNull() ?: return@all true
                link.episodeLinkAgrees(episode.season, episode.episode) &&
                    link.episodePathLabels().all(check::agrees) && (0 until link.querySize).all { index ->
                        link.queryParameterName(index).lowercase() !in namedFileFields ||
                            check.agrees(link.queryParameterValue(index).orEmpty().episodeRouteLabel())
                    }
            }
        }

        // A mounted pair can prove anonymous deliveries for Next. A deliberate
        // pick still needs the panel's own member checks and ordering in this case.
        fun supportsEpisodePick(row: StreamSource?, servedPeer: Boolean = false, held: Boolean = false) =
            row?.sourceInstallation != null &&
            (!row.bingeGroup.isNullOrBlank() ||
                row.independentEdition() != null && row.url?.toHttpUrlOrNull()?.unnamedMember(row) != true ||
                (servedPeer || held) && row.numberedPeer()) && !row.nativePlaybackToken.isNullOrBlank() &&
            !row.liveEvidence && !row.isMediaServer && row.vortxProvider == null &&
            (row.url != null && SourceWarmer.canStageLocally(row) || (servedPeer || held) && row.isTorrent)

        private fun StreamSource.providerShape(): Boolean {
            if (!isFeatureCandidate || liveEvidence || communityJsTransport || isMediaServer || vortxProvider != null ||
                !url.isNullOrEmpty() || ytId != null || externalUrl != null || requestHeaders.isNotEmpty() ||
                sourceInstallation == null || addon.isBlank() || nativePlaybackToken.isNullOrBlank() ||
                fileIdx?.let { it < 0 } == true || StreamRanking.reportsCacheMiss(this)) return false
            if (isUsenet) return !isTorrent && infoHash == null &&
                usenetUrls.all { it.toHttpUrlOrNull() != null }
            val hash = torrentRouteHash() ?: return false
            val group = bingeGroup.orEmpty()
            return fileMustInclude == null && usenetKnownHash == null && usenetServers.isEmpty() &&
                (!fileGroup.matches(group) || fileGroupKey() != null && group.substringAfterLast('|').equals(hash, true))
        }

        // Recheck a sole Usenet receipt before treating a displayed filename as the selected video.
        internal fun articlePick(row: StreamSource, video: Playable): StreamSource? {
            val receipt = video.providerRenewal ?: return null
            val episode = receipt.episode ?: return null
            if (!row.isUsenet || row.url != null || !receipt.usenet || !receipt.soleArticleVideo ||
                !video.providerMember(row, episode.season, episode.episode, video.playbackContext?.owner?.profileId ?: receipt.profile))
                return null
            return verifiedMemberLabels(row, video)
        }

        private fun verifiedMemberLabels(row: StreamSource, video: Playable): StreamSource {
            val delivery = episodeDelivery(video.url)?.episodeDeliveryLabels()
            val selected = video.providerRenewal?.takeIf { it.usenet && it.soleArticleVideo }?.file?.shortName
            // Project only the verified leaf. Preserve the real URL, directories, queries and unrelated titles.
            val labels = if (delivery != null && selected != null && delivery.pathSegments.last().equals(selected, true))
                delivery.newBuilder().setPathSegment(delivery.pathSegments.lastIndex, "delivery").build()
                else delivery
            return row.copy(title = if (video.title.equals(selected, true)) row.title else video.title, url = labels?.toString())
        }

        private fun Playable.providerMember(row: StreamSource, season: Int, number: Int, profile: String,
                                            priorEpisode: Boolean = false, premiere: Int? = mediaRef?.year,
                                            caption: String? = episodeTitle, deferYear: Boolean = false,
                                            tapped: Boolean = false): Boolean {
            if (isTorrent || viaStreamingServer || communityJsTransport || privateSession != null ||
                audioUrl != null || transportUrl != null || headers.isNotEmpty() || userForcedSource && !priorEpisode) return false
            val expected = DebridResolver.Episode(season, number)
            val file = row.filename ?: return false
            if (episodeFileClaim(file, expected) != true) return false
            val existing = existingTorrent
            if (existing != null && (!row.isTorrent || !existing.identifies(row, expected, profile, url))) return false
            val receipt = providerRenewal
            if (receipt != null && (if (!row.isUsenet) !receipt.identifies(row, expected, profile)
                else !receipt.usenet || receipt.profile != profile || receipt.episode != expected ||
                    receipt.index != row.fileIdx || receipt.pattern != row.fileMustInclude ||
                    row.usenetKnownHash?.equals(receipt.hash, true) == false ||
                    receipt.transfer <= 0 || !matchesArticleVideo(file, receipt.file, expected, receipt.soleArticleVideo,
                        premiere, caption, row.videoSize, deferYear, tapped))) return false
            val delivery = episodeDelivery(url)
            if (delivery != null) {
                val leaf = delivery.pathSegments.last()
                val selected = receipt?.file ?: existing?.file
                if (selected != null && !file.isVideoMember() && leaf.isVideoMember() &&
                    !leaf.equals(selected.name.substringAfterLast('/').substringAfterLast('\\'), true)) return false
                return NextVideoBuffer.expiresAt(delivery)?.let { it <= System.currentTimeMillis() } != true &&
                    articleDeliveryLabels(delivery, expected,
                        receipt?.takeIf { it.usenet && it.soleArticleVideo }?.file?.shortName).episodeLinkAgrees(season, number) &&
                    (!leaf.isVideoMember() || leaf.equals(file, true) ||
                        row.isUsenet && leaf.equals(receipt?.file?.shortName, true) || episodeMarker.containsMatchIn(leaf) &&
                        episodeFileClaim(leaf, expected) == true && seriesPrefix(leaf) == seriesPrefix(file) &&
                        StreamRanking.mediaFileTags(leaf) == StreamRanking.mediaFileTags(file))
            }
            // Only the two native NZB readers issue these loopback routes and leases.
            if (!row.isUsenet || receipt != null) return false
            val link = url.toHttpUrlOrNull() ?: return false
            if (link.scheme != "http" || link.host != "127.0.0.1" || link.username.isNotEmpty() ||
                link.password.isNotEmpty() || link.fragment != null || link.port !in 1..65535) return false
            return when (playbackLease) {
                is com.vortx.android.usenet.NzbMediaLease -> link.encodedPath == "/nzb/stream" &&
                    link.querySize == 1 && !link.queryParameter("key").isNullOrBlank()
                is com.vortx.android.usenet.UsenetProgressiveSession ->
                    link.query == null && Regex("/nzb/[0-9a-f-]{36}").matches(link.encodedPath)
                else -> false
            }
        }

        private val torrentHash = Regex("[a-fA-F0-9]{40}")
        private fun StreamSource.plainPeer() = StreamRanking.isPeerToPeer(this) && accountConfirmedCacheRevision == null

        private fun StreamSource.numberedPeer() = isTorrent && fileIdx != null && indexedTorrentEvidence == fileIdx &&
            filename?.let { name ->
                name.isVideoMember() && episodeMarker.findAll(name.numberedLabel()).singleOrNull() != null &&
                    seriesPrefix(name) != null && name.releaseTags().let {
                        it.height != null && it.grade != null && (it.team != null || name.technicalEnding() != null)
                    }
            } == true

        private fun StreamSource.indexedEpisode(wanted: String, caption: String? = null) = addon.isNotBlank() &&
            (!bingeGroup.isNullOrBlank() || numberedPeer()) && isTorrent && url == null &&
            (!fileGroup.matches(bingeGroup.orEmpty()) || bingeGroup?.substringAfterLast('|').equals(infoHash, ignoreCase = true)) &&
            !isMediaServer && vortxProvider == null && !communityJsTransport && !liveEvidence &&
            !isUsenet && archive == null && ytId == null && externalUrl == null && requestHeaders.isEmpty() &&
            fileMustInclude == null && fileIdx != null && indexedTorrentEvidence == fileIdx &&
            infoHash?.matches(torrentHash) == true && !StreamRanking.reportsCacheMiss(this) && provesEdition(wanted, caption)

        private fun ProviderRenewal.identifies(row: StreamSource, expected: DebridResolver.Episode,
                                               profileId: String): Boolean {
            val member = row.member() ?: return false
            return !usenet && profile == profileId && transfer > 0 && hash.equals(row.infoHash, true) &&
                index == row.fileIdx && pattern == null && episode == expected && file.isVideo && file.id >= 0 &&
                file.size > 0 && episodeFileClaim(file.name, expected) != false &&
                file.matchesEpisodeListing(member, expected)
        }

        private fun Playable.heldTorrent(row: StreamSource, target: String): Boolean {
            val context = playbackContext ?: return false
            val receipt = providerRenewal ?: return false
            val expected = DebridResolver.Episode(context.season ?: return false, context.episode ?: return false)
            val link = url.toHttpUrlOrNull() ?: return false
            return !isTorrent && !viaStreamingServer && !userForcedSource && !communityJsTransport &&
                privateSession == null && transportUrl == null && audioUrl == null && headers.isEmpty() &&
                context.videoId == target && context.isSeriesEpisode && context.hasExplicitSeason && context.hasExplicitEpisode &&
                link.ordinaryDelivery() && link.username.isEmpty() && link.password.isEmpty() && link.fragment == null &&
                receipt.identifies(row, expected, context.owner.profileId)
        }

        private fun Playable.peerServer(row: StreamSource): String? {
            if (!isTorrent || !viaStreamingServer || providerRenewal != null || privateSession != null ||
                communityJsTransport || headers.isNotEmpty() || audioUrl != null || transportUrl != null) return null
            val link = url.toHttpUrlOrNull() ?: return null
            val suffix = "/${row.infoHash?.lowercase()}/${row.fileIdx}"
            if (link.username.isNotEmpty() || link.password.isNotEmpty() || link.query != null || link.fragment != null ||
                !link.encodedPath.endsWith(suffix) || !url.endsWith(suffix)) return null
            return url.removeSuffix(suffix)
        }

        private fun StreamSource.directEpisode(wanted: String = "en", caption: String? = null,
                                               counted: Boolean = false, minimum: Int? = null): Boolean {
            if (addon.isBlank() || bingeGroup.isNullOrBlank() && independentEdition() == null || isMediaServer ||
                vortxProvider != null ||
                liveEvidence || url == null || !url.startsWith("https://") &&
                    !(stableGroup() && url.toHttpUrlOrNull()?.let { it.homeAddress() || it.plainFile(this) } == true) ||
                !SourceWarmer.canStageLocally(this) ||
                advertisesPeers() || !StreamRanking.isCachedSource(this)) return false
            if (stableGroup() || counted && countRoute(this) != null) return plainHeaders() && provesEdition(wanted, caption, counted = counted, minimum = minimum)
            if (!wrappedPerFile()) return true
            // An aggregator can preserve the provider's per-file group. Bind its
            // named release to the exact HTTPS delivery, without carrying headers.
            val link = url.toHttpUrlOrNull() ?: return false
            return !isTorrent && link.ordinaryDelivery() && link.port == 443 && filename != null &&
                link.pathSegments.lastOrNull() == filename && filename == member() &&
                (fileFamily() != null || numberedFile() != null || bracketPack() != null) && sharedPackMember(wanted, caption)
        }

        // A two-letter directory (e.g. /fr/ or /id/) is not a voice selection. Keep
        // checking the entire path for coordinates, technical claims and transport.
        private fun List<String>.audioLabels() = filterIndexed { index, part ->
            index == lastIndex || part.length != 2 || !part.all(Char::isLetter)
        }

        /** A shared group is not a file identifier. Require explicit technical evidence on both members. */
        private fun StreamSource.provesEdition(wanted: String, caption: String?, requirePack: Boolean = false,
                                               counted: Boolean = false, minimum: Int? = null): Boolean {
            val member = member(caption) ?: return false
            val file = StreamRanking.mediaFileTags(member).retaining(StreamRanking.episodeFile(this))
            val series = seriesPrefix(member)
            if (requirePack && (file.team == null && numberedFile() == null || file.height == null || file.grade == null) &&
                bracketPack() == null ||
                series == null && !counted && !opaqueMember(member)) return false
            val height = file.height ?: StreamRanking.knownResolution(this)?.let(::quality)
            if (height == null && (isTorrent || !fixedGroup() || series == null || file.team == null || file.grade == null))
                return false
            val path = if (isTorrent && url == null) emptyList() else url?.toHttpUrlOrNull()?.let {
                if (it.seriesFile(this)) listOf(member) else it.episodePathLabels()
            } ?: return false
            val listing = hasListingMember()
            return (listOfNotNull(title, description, quality, filename) + path.audioLabels()).all { field ->
                field.lineSequence().all { line ->
                    val suffix = episodeMarker.find(line)?.let { line.substring(it.range.last + 1) } ?: line
                    val display = field === title || field === description || field === quality
                    val claim = if (display) line.headingTags(member) else StreamRanking.mediaFileTags(suffix)
                    // The resolver badge may describe the pack. Both heights
                    // must still clear the watched floor on a named handoff.
                    (claim.height == null || claim.height == height ||
                        display && minimum != null && height != null && height >= minimum &&
                            claim.height >= minimum && minimum >= 720 && filename == member) &&
                        (claim.grade == null || claim.grade == file.grade ||
                            display && (requirePack || counted) && !fixedGroup() &&
                                line.contains(" Complete ", true) && !line.isVideoMember() && bracketPack(true) != null) &&
                        (claim.team == null || claim.team == file.team) &&
                        (if (field === title || field === description) line.audioDisplay(series, caption, filename) else line)
                            .compatibleAudio(stable = true, wanted, caption, listing && display)
                }
            }
        }

        private val audioPair = Regex("""(?i)(?<![a-z0-9])([a-z]{2,})\s*[,/+&|]\s*(?=([a-z]{2,})(?![a-z0-9]))""")
        private val audioBadges = Regex("""^(?:[A-Z]{2,3} +){2,8}(?=✅)""")
        private val hyphenatedAudio = Regex("""(?<![a-zA-Z0-9])([A-Z]{3})-([A-Z]{3})(?![a-zA-Z0-9])""")
        private val trackPair = Regex("""(?i)(?<![a-z0-9])([a-z]{2,})\s*[,/+&|.]\s*(?=([a-z]{2,})(?![a-z0-9]))""")
        private val flags = Regex("""[\x{1F1E6}-\x{1F1FF}]{2}""")
        // A recognized release flag is a language declaration. Multi-language
        // regions and unrecognized symbols do not by themselves contradict audio.
        private val flagLanguages = buildMap {
            fun add(language: String, symbols: String) {
                flags.findAll(symbols).forEach { put(it.value, language) }
            }
            add("en", "🇬🇧🇺🇸🇨🇦🇦🇺🇮🇪🇳🇿")
            add("es", "🇪🇸🇲🇽🇦🇷🇨🇱🇨🇴🇵🇪🇺🇾🇻🇪🇨🇷🇵🇦🇪🇨🇨🇺🇩🇴🇬🇹🇭🇳🇳🇮🇸🇻🇵🇷")
            add("pt", "🇵🇹🇧🇷🇦🇴🇲🇿")
            add("zh", "🇨🇳🇹🇼🇭🇰🇲🇴")
            add("ar", "🇸🇦🇪🇬🇦🇪🇩🇿🇮🇶🇸🇾🇯🇴🇲🇦🇹🇳🇶🇦🇰🇼🇴🇲🇱🇾🇾🇪")
            add("de", "🇩🇪🇦🇹"); add("it", "🇮🇹"); add("fr", "🇫🇷"); add("ja", "🇯🇵")
            add("hi", "🇮🇳"); add("ko", "🇰🇷"); add("ru", "🇷🇺"); add("tr", "🇹🇷")
            add("cs", "🇨🇿"); add("pl", "🇵🇱"); add("nl", "🇳🇱"); add("sv", "🇸🇪")
            add("no", "🇳🇴"); add("da", "🇩🇰"); add("fi", "🇫🇮"); add("uk", "🇺🇦")
            add("hu", "🇭🇺"); add("el", "🇬🇷🇨🇾"); add("ro", "🇷🇴🇲🇩"); add("he", "🇮🇱")
            add("sr", "🇷🇸"); add("hr", "🇭🇷"); add("bg", "🇧🇬"); add("sk", "🇸🇰")
            add("th", "🇹🇭"); add("vi", "🇻🇳"); add("id", "🇮🇩"); add("ms", "🇲🇾")
            add("is", "🇮🇸"); add("lt", "🇱🇹"); add("lv", "🇱🇻"); add("et", "🇪🇪")
            add("sl", "🇸🇮"); add("sq", "🇦🇱"); add("mk", "🇲🇰"); add("fa", "🇮🇷")
            add("bn", "🇧🇩"); add("ur", "🇵🇰"); add("ka", "🇬🇪"); add("az", "🇦🇿")
        }
        private fun tagLanguage(raw: String) = languageNames[raw.lowercase()] ?: playbackAudioLanguage(raw)

        // A whole language label can order already admitted choices. It never certifies
        // a decoded track, or promotes a word inside a subtitle field or episode title.
        private fun StreamSource.hasSingleLanguageLabel(wanted: String, series: String, caption: String) =
            listOfNotNull(title, description, quality).any {
                val label = it.trim()
                flagLanguages[label] == wanted || languageNames[label.lowercase()] == wanted &&
                    !label.equals(series, true) && !label.equals(caption, true)
            }

        // A fixed group or a declared provider index ties the listing to its credited file.
        // Never use display text to establish the member or its identity.
        private fun StreamSource.hasListingMember(): Boolean {
            val file = filename ?: return false
            if (bingeGroup.isNullOrBlank() && !(numberedPeer() && providerShape())) return false
            if (!fixedGroup() || !file.isVideoMember() && !file.isNumberedRelease() ||
                episodeMarker.findAll(file).singleOrNull() == null || seriesPrefix(file) == null) return false
            return file.releaseTags().let { it.height != null && it.grade != null && it.team != null }
        }

        private val listingCaption = Regex("""(?i)(?<![\p{L}\p{N}])(?:sub(?:title)?s?|captions?|cc)(?![\p{L}\p{N}])""")
        // Short ISO codes are meaningful after a language heading, even in lower case.
        // Anchor translated headings to the line so prose or a caption field cannot supply one.
        private const val localizedVoice = """^\s*(?:langs?|sprachen?|langues?|idiomas?|lingu[ae]|taal)(?=\s*[:=])"""
        private val listingVoice = Regex("""(?i)🔈|🔊|🎧|🗣|(?<![\p{L}\p{N}])(?:audio|languages?)(?![\p{L}\p{N}])|$localizedVoice""")
        private val listingWord = Regex("""[\p{L}\p{N}]+|[\x{1F1E6}-\x{1F1FF}]{2}""")

        // Read language words and flags, independent of typography. A short ISO code in
        // prose such as "in library" or "Proxied: no" is not a spoken-language claim.
        private fun String.listedTracks(): Set<String>? {
            if (isVideoMember() || technicalAmbiguity.containsMatchIn(this) ||
                contains("only", true) || contains("commentary", true) || contains("dub", true) || spokenLabelLanguage() != null) return null
            // A torrent heading can list several languages after its release tags.
            // This isn't a track declaration for the independently numbered member.
            if (episodeMarker.containsMatchIn(this)) {
                if (listingVoice.containsMatchIn(this) || listingCaption.containsMatchIn(this) || flags.containsMatchIn(this)) return null
                val tags = fileAudioTags(null)
                val start = releaseStart.find(tags)?.range?.first ?: return null
                val languages = labels.findAll(tags, start).mapNotNull { word ->
                    word.value.takeIf { it.length > 2 }?.let(::tagLanguage)
                }.distinct()
                return if (languages.drop(1).any()) emptySet() else null
            }
            if (captionEnd.matches(trim())) return emptySet()
            val caption = listingCaption.find(this)
            val text = if (caption == null) this else {
                val next = listingVoice.find(this, caption.range.last + 1)
                if (next == null) {
                    val before = take(caption.range.first).trimEnd()
                    val postfix = listingWord.findAll(before).lastOrNull()?.takeIf { word ->
                        word.range.last == before.lastIndex && (word.value in flagLanguages || tagLanguage(word.value) != null) &&
                            !explicitVoice.containsMatchIn(before.take(word.range.first))
                    }
                    before.take(postfix?.range?.first ?: before.length)
                } else {
                    if (listingVoice.containsMatchIn(take(caption.range.first))) return null
                    substring(next.range.first)
                }
            }
            val speech = dtsProfile.replace(text.dialogueField(), "DTS")
            val field = listingVoice.find(speech)
            if (field != null && listingVoice.find(speech, field.range.last + 1) != null) return null
            val tracks = if (field == null) speech else speech.substring(field.range.last + 1)
            val words = listingWord.findAll(tracks).toList()
            val named = words.count { it.value.lowercase() in languageNames || it.value in flagLanguages }
            // A lone picture or provider tag is not a track list, even under
            // an audio heading. Leave it to the normal ambiguity checks.
            if (field != null && words.singleOrNull()?.value?.let {
                    pictureLabel.matches(it) || providerLabel.matches(it)
                } == true) return null
            val namedTracks = field != null || named >= 2
            val languages = words.mapIndexedNotNull { index, token ->
                val label = token.value
                flagLanguages[label] ?: languageNames[label.lowercase()] ?: when {
                    namedTracks && tracks.getOrNull(token.range.last + 1) == ':' -> null
                    namedTracks && index > 0 && ':' in tracks.substring(words[index - 1].range.last + 1, token.range.first) -> null
                    else -> tagLanguage(label)
                }
            }
            if (field != null && languages.isEmpty()) {
                // The ranking vocabulary also knows local names such as "Deutsch".
                // Let the usual audio checks handle those instead of ignoring the field.
                if (StreamRanking.languageCodesAdvertised(tracks).isNotEmpty()) return null
                return if (speech.take(field.range.first).none(Char::isLetterOrDigit)) emptySet() else null
            }
            if (languages.size == words.size || languages.isNotEmpty() && namedTracks) return languages.toSet()
            if (named > 0 || releaseStart.containsMatchIn(speech) || '[' in speech ||
                words.any { token ->
                    token.value.all(Char::isUpperCase) && isKnownAudioLanguage(token.value) &&
                        tracks.getOrNull(token.range.last + 1) != ':'
                }) return null
            return if (caption != null || languages.isNotEmpty()) emptySet() else null
        }

        private fun String.hasLanguageOption(wanted: String): Boolean {
            val badges = audioBadges.find(this)?.value?.trim()?.split(' ')
            if (badges != null && badges.all { isKnownAudioLanguage(it) } && badges.any { tagLanguage(it) == wanted })
                return true
            if (flags.findAll(this).any { flagLanguages[it.value] == wanted }) {
                val words = flags.replace(this, "")
                if (words.none(Char::isLetter) || !contains("audio", true) &&
                    (flags.findAll(this).drop(1).any() || !foreignAudio(words, wanted))) return true
            }
            speechSign.find(this)?.let { sign ->
                val words = substring(sign.range.last + 1).trim(' ', ':', '=', '|').split(trackSeparator)
                if (words.size > 1 && words.all { tagLanguage(it) != null } && words.any { tagLanguage(it) == wanted })
                    return true
            }
            val choices = spokenQuality.replaceFirst(trim(), "")
            if (spokenList.matches(choices)) {
                val options = choices.split(' ').filter(String::isNotEmpty).map(::tagLanguage)
                if (wanted in options && null !in options) return true
            }
            return (trackPair.findAll(this) + hyphenatedAudio.findAll(this)).any { match ->
                val pair = match.groupValues.drop(1).map(::tagLanguage)
                wanted in pair && null !in pair && ('.' !in match.value || "dv" !in pair)
            }
        }

        private fun StreamSource.hasLanguageOption(wanted: String, series: String?, caption: String?): Boolean {
            val listing = hasListingMember()
            return listOfNotNull(title, description, quality, filename).any { field ->
                field.lineSequence().any { line ->
                    val audio = if (field === title || field === description) line.audioDisplay(series, caption, filename) else line
                    val tracks = if (listing && field !== filename) audio.listedTracks() else null
                    tracks?.contains(wanted) ?: audio.fileAudioTags(caption).dialogueField().hasLanguageOption(wanted)
                }
            }
        }

        // A heading can name a show such as DAN DA DAN before its season. Remove just
        // the verified name from audio evidence, keeping any flags or following tracks.
        private val titleYear = Regex("""\s+\(?(?:19|20)[0-9]{2}\)?$""")
        private val translatedTitle = Regex("""\p{Lu}\p{Ll}{1,24}(?: \p{L}\p{Ll}{1,24}){2,8}""")
        private fun String.audioDisplay(series: String?, caption: String?, file: String? = null): String {
            if (series == null) return this
            val raw = displayLabel(file)
            val show = file?.let { headingCredit.replaceFirst(it, "") }?.let(::seriesPrefix) ?: series
            val watched = EpisodeHeadings.edition(show)
            if (file != null && raw.endsWith(" [Batch]")) bracketBatch.matchEntire(raw)?.let { range ->
                if (range.groupValues[1] == file.absoluteAnimeFile()?.title) return range.groupValues[4]
            }
            if (file != null && raw.isVideoMember()) {
                if (raw == file) return file
                raw.packFolder(file)?.let { return it.audioDisplay(series, caption) }
            }
            if (episodeMarker.containsMatchIn(this)) {
                val mark = episodeMarker.find(this)
                if (mark != null && SourceTitleMatch.normalized(take(mark.range.first)).spacedTitle(watched) &&
                    SourceTitleMatch.normalized(drop(mark.range.last + 1)).spacedTitle(watched)) return ""
                val range = packTitle.find(this) ?: return this
                val tail = substring(range.range.last + 1)
                return if (tail.packSummary()) packLanguages.replace(tail) { match ->
                    val (first, second) = match.destructured
                    if (isKnownAudioLanguage(first) && isKnownAudioLanguage(second)) "$first+" else match.value
                } else tail
            }
            val line = packSite.replaceFirst(raw, "")
            val season = seasonHeading.find(line)
            val end = minOf(season?.range?.first ?: line.length,
                ordinalSeason.find(line)?.range?.first ?: line.length, line.audioBoundary())
            val before = line.take(end).trim()
            val translated = titleYear.replace(before, "")
            if ((season?.range?.first == end || before != translated) && translatedTitle.matches(translated) &&
                translated.split(' ').none { it.length > 2 && (it.lowercase() in languageNames || it.equals("audio", true)) })
                return line.drop(end)
            val name = EpisodeHeadings.edition(collectionWords.replace(SourceTitleMatch.normalized(before), ""))
            val tags = line.drop(end)
            if (season != null && name.substringBefore(" aka ").spacedTitle(watched) && " aka " in name) {
                val alias = name.substringAfter(" aka ")
                if (alias.split(' ').none { it in languageNames || it == "audio" || it == "only" })
                    return seasonHeading.replace(tags, " ")
            }
            // A two-letter edition beside the matching show isn't a track declaration.
            // Leave any separate audio fields intact.
            if (file != null && name != watched && EpisodeHeadings.base(name) == watched) return tags
            val joinedTitle = '&' in before && name.replace(" and ", " ") == watched &&
                watched.split(' ').any { it.length > 2 && it !in languageNames }
            if (name.spacedTitle(watched) || joinedTitle ||
                ' ' in watched && name == "the $watched" ||
                ' ' in name && (watched == "the $name" ||
                    !caption.isNullOrBlank() && name == SourceTitleMatch.normalized(caption))) {
                // "S01 to S04" and "Season 1 to 4" are ranges, not ISO audio codes.
                return seasonHeading.replace(tags, " ")
            }
            return this
        }

        private fun String.audioBoundary() = minOf(releaseStart.find(this)?.range?.first ?: length,
            flags.find(this)?.range?.first ?: length, indexOf('|').takeIf { it >= 0 } ?: length)

        // A catalogued title between the coordinate and the technical tags is not a
        // track declaration or a sample. Never strip an unconfirmed one-word language.
        private val multipleWord = Regex("""(?i)(?<![a-z0-9])multiple(?=[ ._-]+[a-z]{2,})""")
        private val captionPart = Regex("""(?i)(?:[, ]+part +\d{1,2}| +\(\d{1,2}\))$""")
        private fun String.episodeTags(caption: String?): String {
            val name = numberedLabel()
            // The words before a first-season ordinal are the series, even when
            // a short word in that name happens to be an ISO language code.
            val start = episodeMarker.find(name)?.range?.let { it.last + 1 }
                ?: name.absoluteAnimeFile()?.suffixStart ?: return name
            val tail = name.substring(start)
            val technical = tail.audioBoundary()
            if (technical < 2) return tail
            val prefix = tail.take(technical)
            // A title word such as "Multiple" is not the MULTi audio marker.
            if (technical < tail.length && multipleWord.containsMatchIn(prefix) && !prefix.contains("audio", true))
                return multipleWord.replace(prefix, "") + tail.drop(technical)
            if (caption.isNullOrBlank()) return tail
            val title = SourceTitleMatch.normalized(prefix)
            if (title.isEmpty() || title.endsWith(" only") || title.startsWith("no ") || "audio" in title) return tail
            val nameWords = SourceTitleMatch.normalized(caption)
            val confirmed = title == nameWords || title == "$nameWords proper" || title == "$nameWords repack" ||
                ' ' in title && captionPart.containsMatchIn(caption) &&
                title == SourceTitleMatch.normalized(captionPart.replace(caption, ""))
            return if (confirmed) tail.drop(technical) else tail
        }

        internal const val SHORT_VIDEO_BYTES = 128L * 1024 * 1024
        private fun StreamSource.featureName() = filename?.takeIf { (videoSize ?: 0L) > SHORT_VIDEO_BYTES }

        // A file named only "Preview" or "Trailer" after its number still needs
        // independent evidence of a full episode, even if the catalogue agrees.
        private fun StreamSource.ambiguousClip(caption: String?): Boolean {
            if (caption == null || featureName() != null || !extra.matches(caption.trim())) return false
            return filename?.let(::episodeTitle) == SourceTitleMatch.normalized(caption)
        }

        // A title like "Previously On" may be the episode, even when the catalogue
        // uses a translation. Only a small file or an ordinary same-team copy makes
        // a competing title suspicious. A whole pack can dwarf its named members.
        private fun isExtra(size: Long, largest: Long, watched: Long, competing: Boolean,
                            title: String?, caption: String): Boolean {
            if (size > 0 && size <= watched / 4 && size < largest / 4 &&
                (size < 100_000_000L || !isNamedLike(title, caption))) return true
            return competing
        }

        private val revision = Regex("""(?:repack|proper|rerip|internal|real|hdr10?|atmos|dual|multi)(?:[0-9]+)?""")
        // A leading article can change with the translation. It cannot by
        // itself make "The Interview" a match for "The Return".
        private fun captionCore(title: String) = title.split(' ').dropLastWhile(revision::matches)
            .dropWhile { it in listOf("the", "das", "der", "die", "el", "la", "le", "il") }
            .joinToString(" ").ifBlank { title }

        private fun isNamedLike(title: String?, caption: String): Boolean {
            if (title == null) return true
            val words = title.split(' ').dropLastWhile { revision.matches(it) ||
                it.length > 2 && tagLanguage(it) != null }
            return words.isEmpty() || words.joinToString(" ") == SourceTitleMatch.normalized(caption)
        }

        // An episode title can itself be "Recap". Strip only a confirmed caption
        // before checking the first words after the episode number.
        private val clipTitle = Regex("""(?i)^[^\p{L}\p{N}]*(?:clips?|recaps?|extras?|bloopers?)(?![\p{L}\p{N}])""")
        private fun String.clipMember(watched: String?, caption: String, catalogue: String? = null): Boolean {
            if (extra.containsMatchIn(this) && namesClip(catalogue ?: watched?.let(::seriesPrefix), caption)) return true
            return episodeMarker.containsMatchIn(this) && clipTitle.containsMatchIn(episodeTags(caption))
        }

        private val copyClip = Regex("""(?:^| )clips?[0-9]*(?: |$)""")
        private val supplementLabel = Regex("""(?:behind the scenes|deleted scenes?|featurettes?)(?: |$)""")
        private val competingLabel = Regex("""(?:interviews?|inside the episode|previously on|extras?|bonus|commentary|podcasts?|gag reels?)(?: |$)""")
        private val shortLabel = Regex(
            """(?:recap|teaser|promo|preview|trailers?|sneak peek|making of|bloopers?|omakes?|mini anime|picture dramas?|""" +
                """outtakes?|ova|digest|special features?|(?:clean|textless) (?:opening|ending)|nc ?(?:op|ed)|pv)(?: |$)""",
        )
        private val ambiguousCaption = Regex("""(?:the )?(?:interviews?|inside the episode|previously on|promo)""")
        private fun String.isEpisodeSupplement(label: Regex, caption: String, allowTranslation: Boolean = false): Boolean {
            val title = episodeTitle(this)
            if (title != null && !isNamedLike(title, caption)) {
                val words = title.split(' ').dropWhile { revision.matches(it) }
                val possibleTitle = allowTranslation && words.dropLastWhile { revision.matches(it) }
                    .joinToString(" ").let { name ->
                        ambiguousCaption.matches(name) || label === competingLabel &&
                            name.startsWith("the ") && label.matches(name.removePrefix("the "))
                    }
                val taggedTitle = label === competingLabel && words.lastOrNull()?.let {
                    pictureLabel.matches(it) || titleYear.containsMatchIn(title) || packTechnical.matches(it)
                } == true && words.dropLast(1).joinToString(" ") == SourceTitleMatch.normalized(caption)
                if (!possibleTitle && !taggedTitle && label.find(words.joinToString(" ").removePrefix("bonus ")
                        .removePrefix("the "))?.range?.first == 0) return true
            }
            val tags = episodeTags(caption)
            val start = releaseStart.find(tags)?.range?.first ?: return false
            val technical = tags.drop(start).dialogueField()
            // A hyphenated credit such as HEVC-Preview is a team, not a teaser.
            return label.findAll(SourceTitleMatch.normalized(technical.substringBeforeLast("-", technical))).any()
        }
        private val separateEpisode = Regex("""(?i)(?<![a-z0-9])ep?[ ._-]*([0-9]{1,4})(?:v[0-9]+)?(?![a-z0-9])""")
        private val behindScenes = Regex("""(?i)(?<![a-z0-9])behind[ ._-]+the[ ._-]+scenes(?![a-z0-9])""")
        private fun String.withoutPackSite() =
            if (startsWith("[TGx] ", true) && !isVideoMember() && seasonHeading.containsMatchIn(this)) drop(6) else this

        private val packSite = Regex("""(?i)^www\.[a-z0-9-]{1,63}\.[a-z]{2,12}\s*-\s+""")
        private val collectionWords = Regex(""" (?:(?:the )?complete(?: series)?|the complete first season|serie completa|tv series)(?=(?: (?:19|20)[0-9]{2}){0,2}$)""")
        private val packClip = Regex("""(?i)\b(?:extras?|bloopers?|deleted[ ._-]+scenes?)\b""")

        private val packNumbers = Regex("""[0-9]{1,4}""")
        private val seasonList = Regex(
            """(?i)\bs(?:easons?\s+)?\d{1,4}(?:(?:\s*(?:,|&|and|\+)\s*s?|\s+s)\d{1,4}){1,64}(?![a-z0-9])""",
        )
        private val bracketBatch = Regex("""(.+) \((\d{1,4})-(\d{1,4})\) (\(\d{3,4}p\)) \[Batch]""")
        private val ordinalBatch = Regex("""(.+) - (\d{1,4}) *~ *(\d{1,4}) (\(\d{3,4}p\))""")
        private fun String.ordinalRange() = when {
            '~' in this -> ordinalBatch.matchEntire(this)
            endsWith(" [Batch]") && !seasonHeading.containsMatchIn(this) && !ordinalSeason.containsMatchIn(this) ->
                bracketBatch.matchEntire(this)
            else -> null
        }
        private val episodeBatch = Regex(
            """(?i)\b(?:s(?:eason\s+)?(\d{1,4})|(\d{1,4})(?:st|nd|rd|th)\s+season)(?:\s+-\s+|\s+\((?=\d{1,3}\s*[-~]\s*\d{1,3}\)))(\d{1,4})\s*[-~]\s*(\d{1,4})(?![a-z0-9])""",
        )
        private fun MatchResult.spacedEpisode() = groups[2] != null && !value.startsWith("season", true) &&
            absoluteEpisode.containsMatchIn(value)
        // A collection can include extras. Only the numbered file's own
        // standalone clip caption can veto it, never the collection's wording.
        private fun StreamSource.packSupplement(caption: String): Boolean {
            val tag = filename?.let(::episodeTitle) ?: return false
            if (!shortLabel.matches(tag) || isNamedLike(tag, caption)) return false
            return listOfNotNull(title, description, quality).any { field ->
                field.lineSequence().any { line -> seasonHeading.find(line)?.groups?.get(2) != null }
            }
        }

        private val releaseWord = Regex("""(?i)\b(?:audio|only|dub(?:bed)?|multi|sub(?:bed)?|extended|uncut|season)\b""")
        private fun String.packTranslation(): Boolean {
            if (!endsWith(')')) return false
            val name = dropLast(1)
            return translatedTitle.matches(name) && !name.hasEpisodeTailConflict() && !releaseWord.containsMatchIn(name) &&
                !packEdition.containsMatchIn(name) && !releaseStart.containsMatchIn(name) &&
                name.split(' ').none { specialEvent.matches(it) || it.lowercase() in languageNames ||
                    it.length == 3 && isKnownAudioLanguage(it) }
        }

        private val batchNote = Regex("""(?i)\(batch\)|\(with featurettes?\)|(?:\+\s*movie\s*)?\+\s*extras\b""")

        // A display-only season label cannot move a complete member to another season.
        // Real folders, episode claims and incomplete members still require the bounds.
        private fun String.collectionHeading(file: String, display: Boolean = false): String? {
            if (this == file || '/' in this || '\\' in this || episodeMarker.containsMatchIn(this)) return this
            // Repeated anime basenames (including S4 - 06) are members, not season ranges.
            if (file.isVideoMember() && (this == file.substringBeforeLast('.') ||
                    this == file.withoutMemberCredit()?.substringBeforeLast('.'))) return file
            val batch = if ('-' in this || '~' in this) episodeBatch.find(this) else null
            val list = seasonList.find(this)
            val heading = batch ?: list ?: seasonHeading.find(this) ?: return this
            val name = file.withoutMemberCredit()?.numberedLabel() ?: return this
            val marker = episodeMarker.findAll(name).singleOrNull() ?: return this
            val numbers = packNumbers.findAll(marker.value).map { it.value.toInt() }.toList()
            if (numbers.size != 2) return this
            val (season, episode) = numbers
            val member = file.releaseTags()
            val height = member.height
            val complete = display && file.isVideoMember() && height != null && member.team != null
            if (batch == null && list == null && heading.groups[2] == null &&
                (!complete || heading.groupValues[1].toInt() == season) &&
                !batchNote.containsMatchIn(drop(heading.range.last + 1))) return this
            // A size-only prefix cannot name the series or excuse incorrect coordinates.
            val prefix = take(heading.range.first)
            val sizes = folderSize.containsMatchIn(prefix) && SourceTitleMatch.normalized(folderSize.replace(prefix, "")).isEmpty()
            val title = if (sizes) "" else collectionWords.replace(SourceTitleMatch.normalized(
                prefix.withoutMemberCredit() ?: return this), "")
            val show = seriesPrefix(name)?.let(EpisodeHeadings::edition) ?: return this
            if (EpisodeHeadings.years(title)?.isEmpty() == true) return null
            val translated = if (title.isNotEmpty() && !EpisodeHeadings.edition(title).sameSeries(show)) {
                // A translated title may follow the same show in parentheses.
                val primary = prefix.substringBefore('(').takeIf { it != prefix } ?: return this
                val original = SourceTitleMatch.normalized(primary)
                if (!original.sameSeries(show)) return this
                original == show && batch == null && list == null && heading.groups[2] != null &&
                    heading.groupValues[1].toInt() > 0 && prefix.trimEnd().substringAfter('(').packTranslation()
            } else false
            if (season == 0 || episode == 0 || episodeFileClaim(file, DebridResolver.Episode(season, episode)) != true)
                return null
            if (batch != null) {
                val (s, ordinal, first, last) = batch.destructured
                if (s.ifEmpty { ordinal }.toInt() != season || first.toInt() == 0 || episode !in first.toInt()..last.toInt())
                    return null
            } else if (list != null) {
                if (!complete && packNumbers.findAll(list.value).none { it.value.toInt() == season }) return null
            } else {
                val start = heading.groupValues[1].toInt()
                val end = heading.groups[2]?.value?.toInt() ?: start
                // In "S4 - 07 (Batch)" the bare 07 still names a member, not season seven.
                if (heading.spacedEpisode()) {
                    if (start != season || end != episode) return null
                } else if (start > end || !complete && season !in start..end) return null
            }
            val tail = batchNote.replace(drop(heading.range.last + 1), " ").trim().let {
                if (sizes && prefix.trimEnd().endsWith('(')) it.removeSuffix(")").trimEnd() else it
            }
            // A bare clip label names the selection. Explicit inclusions such as
            // "+ Extras" have already been removed as collection notes.
            if (packClip.matches(tail)) return null
            if (height != null && packHeight.findAll(this).any { (it.groups[1]?.value?.toInt() ?: 2160) != quality(height) })
                return null
            // A pack can contain other cuts and extras. Its credit and source
            // describe the collection. A separately named member supplies its own.
            if (translated && member.team != null && member.grade != null && height != null &&
                file.isVideoMember() && packHeight.matches(tail)) return "$show S$season"
            if (member.team != null && height != null && file.isVideoMember() &&
                !packEdition.containsMatchIn(tail) && !seasonHeading.containsMatchIn(tail) &&
                !separateEpisode.containsMatchIn(tail)) return "$title S$season".trim()
            if (packClip.containsMatchIn(tail) || extra.containsMatchIn(tail)) return this
            return "$title S$season $tail".trim()
        }

        // A season heading can contradict an otherwise valid file, including a series
        // whose file omits the country or year that distinguished the watched version.
        private fun String.seasonClaim(): Pair<String, Int>? {
            if (episodeMarker.containsMatchIn(this)) return null
            val folder = seasonHeading.find(this) ?: ordinalSeason.find(this) ?: return null
            return SourceTitleMatch.normalized(packSite.replaceFirst(take(folder.range.first), "")) to folder.groupValues[1].toInt()
        }

        private fun String.seasonAgrees(series: String, season: Int, catalogue: String?, alias: Boolean, member: String?): Boolean {
            val (heading, number) = seasonClaim() ?: return true
            var previous = -1
            var included = false
            for (claim in seasonHeading.findAll(this)) {
                val first = claim.groupValues[1].toInt()
                val last = claim.groups[2]?.value?.toInt() ?: first
                if (first > last) return false
                if (season in first..last) included = true
                previous = claim.range.last + 1
            }
            if (previous < 0 && number != season || previous >= 0 && !included) return false
            if (catalogue != null && heading.endsWith(" usa") && heading.dropLast(1) == series) return true
            if (heading.isEmpty() || heading == series || heading.displayedTitle(series, catalogue)) return true
            if (catalogue != null && EpisodeHeadings.years(heading)?.let { it.first < it.last } == true &&
                EpisodeHeadings.edition(heading) == series) return true
            if (collectionWords.replace(heading, "").agreesWithSeries(series)) return true
            if (!alias || catalogue == null) return false
            if (seasonHeading.find(this)?.groups?.get(2) != null) {
                val pack = collectionWords.replace(heading, "")
                val named = member?.withoutMemberCredit()?.let(::seriesPrefix) ?: series
                return EpisodeHeadings.edition(pack) == EpisodeHeadings.edition(named) &&
                    (EpisodeHeadings.years(pack) == null || EpisodeHeadings.years(pack) == EpisodeHeadings.years(named))
            }
            return !heading.endsWith(" usa") || heading.removeSuffix(" usa") == disambiguator.replace(series, "") &&
                (!disambiguator.containsMatchIn(series) || series.endsWith(" us"))
        }

        private fun String.agreesWithSeries(series: String) = this == series ||
            this == disambiguator.replace(series, "") || last().isDigit() && sameSeries(series)

        // A quality line alone can be a provider badge. Require an explicit title field
        // or the watched name followed by a region or year before treating it as a claim.
        private val titleField = Regex("""(?i)^\s*title\s*[:=]""")
        private fun String.seriesHeading(series: String, raw: String): String? {
            if (isVideoMember() || episodeMarker.containsMatchIn(this) || seasonHeading.containsMatchIn(this)) return null
            val name = SourceTitleMatch.normalized(take(releaseStart.find(this)?.range?.first ?: length))
            if (name.isEmpty()) return null
            if (titleField.containsMatchIn(raw)) return name
            val stem = disambiguator.replace(series, "")
            val base = disambiguator.replace(name, "")
            return name.takeIf { base != name && (base == stem || disambiguator.replace(base, "") == stem) }
        }

        private val bracketedEvent = Regex("""[\[(]([^\])]{2,32})[\])]""")
        private fun String.namesEvent(caption: String): Boolean {
            if (!specialEvent.containsMatchIn(this)) return false
            val label = numberedLabel()
            val start = episodeMarker.find(label)?.range?.let { it.last + 1 }
                ?: label.absoluteAnimeFile()?.suffixStart ?: return false
            val tail = label.drop(start).let { if (isVideoMember()) it.substringBeforeLast('.') else it }
            val title = SourceTitleMatch.normalized(tail.take(tail.audioBoundary()))
            // "Special" can be a regular episode title. Only its plain caption
            // position in a numbered file can fill in a missing catalogue title.
            if (title == "special" && caption.startsWith("Episode ", true) && caption.substringAfter(' ').toIntOrNull() != null &&
                episodeMarker.containsMatchIn(label) && tail.startsWith(".Special.", true)) return false
            if (specialEvent.matches(title) && title != SourceTitleMatch.normalized(caption)) return true
            return bracketedEvent.findAll(tail).any {
                val tag = SourceTitleMatch.normalized(it.groupValues[1])
                specialEvent.matches(tag) && (title != tag || tag != SourceTitleMatch.normalized(caption))
            }
        }

        private fun String.namesClip(series: String?, caption: String?, feature: String? = null): Boolean {
            if (caption != null && namesEvent(caption)) return true
            if (!extra.containsMatchIn(this)) return false
            if (series == null) return true
            if (startsWith('[')) {
                val file = withoutMemberCredit() ?: return true
                if (file != this && !extra.containsMatchIn(file)) return false
            }
            val label = displayLabel()
            val season = seasonHeading.find(label)
            if (season != null && !episodeMarker.containsMatchIn(label) &&
                SourceTitleMatch.normalized(label.take(season.range.first)) == series)
                return extra.containsMatchIn(label.drop(season.range.last + 1))
            if (seriesPrefix(label)?.sameSeries(series) != true && episodeMarker.find(label)?.range?.first != 0) return true
            val tags = episodeTags(caption)
            if (!extra.containsMatchIn(tags)) return false
            // Without a catalogue caption, only an independently named, full-size
            // episode file can distinguish this title from an isolated trailer tag.
            return !(this == feature && isVideoMember() && episodeTitle(this) == "the trailer" &&
                StreamRanking.mediaFileTags(this).height != null && extra.findAll(tags).count() == 1)
        }

        private val spokenLabel = Regex("""(?i)(?:audio[ ._:=-]+)?([a-z]{2,24})[ ._-]+(?:only|audio|dub(?:bed)?)""")
        private fun String.spokenLabelLanguage() = spokenLabel.matchEntire(trim())?.groupValues?.get(1)?.let(::tagLanguage)

        // A country-domain suffix in a bracketed site name describes the site.
        private val siteCountry = Regex("""(?i)(\[[a-z][a-z0-9-]{1,47})\.(?:to|cz)(?=]\.(?:mkv|mp4)$)""")
        private val voiceAlias = Regex("""(?i)(?<![a-z0-9])(?:vff|vf2|cz)(?![a-z0-9])""")
        private val captionName = Regex("""(?i)(?<![a-z0-9])([a-z]{2,24})[ ._-]+(?:subbed|subtitles?|commentary)(?![a-z0-9])""")
        private val explicitVoice = Regex("""(?i)(?:(?<![a-z0-9])(?:audio|languages?)|$localizedVoice)[ .:_=-]+$""")
        private val audioHeading = Regex("""(?i)((?:\[(?:$SERVICES)\+]\s+)?(?:[0-9]{3,4}p|4k|uhd))\s+(\p{L}{2,24})""")

        // Translate single-file audio markers only in the technical part of a numbered member.
        // Keep subtitle fields, mixed tracks and the catalogue title separate from audio.
        private fun String.fileAudioTags(caption: String?): String {
            val episode = episodeTags(caption)
            if (episode == this) return episode
            val tagsOnly = if (episode.endsWith(".ts", true)) episode.dropLast(3) else episode
            val afterEpisode = EpisodeAudioText.technicalLabels(tagsOnly)
            // A codec's actual release credit does not name a spoken track.
            val credit = afterEpisode.substringAfterLast('-', "").substringBeforeLast('.', "").lowercase()
            val rawTags = if (credit in languageNames && credit in StreamRanking.mediaFileTags(this).team.orEmpty().split('|'))
                afterEpisode.substringBeforeLast('-') else afterEpisode
            val boundary = rawTags.audioBoundary()
            val suffixTags = if (boundary in 2 until rawTags.length &&
                EpisodeAudioText.titleWords(rawTags.take(boundary))) rawTags.drop(boundary) else rawTags
            val tags = if ('[' in suffixTags) siteCountry.replace(suffixTags, "$1") else suffixTags
            if (!voiceAlias.containsMatchIn(tags) && !captionName.containsMatchIn(tags) && !flags.containsMatchIn(tags))
                return tags
            val technical = releaseStart.find(tags)?.range?.first ?: return tags
            val leading = tags.take(technical).trim(' ', '.', '-', '_')
            val start = if (voiceAlias.matches(leading) || captionName.matches(leading)) 0 else technical
            val named = voiceAlias.replace(tags.substring(start)) { if (it.value.equals("cz", true)) "Czech" else "French" }
            val suffix = captionName.replace(named) {
                if (it.groupValues[1].lowercase() in languageNames &&
                    !explicitVoice.containsMatchIn(named.take(it.range.first))) " " else it.value
            }
            val flag = flags.findAll(suffix).singleOrNull()
            val code = flag?.let { flagLanguages[it.value] }
            return tags.take(start) + if (flag == null || code == null) suffix else
                suffix.replaceRange(flag.range, " " + Locale.forLanguageTag(code).getDisplayLanguage(Locale.ENGLISH) + " ")
        }

        // Project just the generic quality heading for audio checks. Retain the original
        // candidate for filtering, transport, provider checks and publication.
        private fun StreamSource.fileAudioEvidence(wanted: String, caption: String?): StreamSource {
            val heading = audioHeading.matchEntire(title.trim()) ?: return this
            val member = filename ?: return this
            if (tagLanguage(heading.groupValues[2]) != wanted || !fixedGroup() || isTorrent ||
                requestHeaders.isNotEmpty() || member.compatibleAudio(true, wanted, caption)) return this
            val link = url?.toHttpUrlOrNull() ?: return this
            if (!link.ordinaryDelivery() || link.port != 443 || link.pathSegments.last() != member) return this
            return copy(title = heading.groupValues[1])
        }

        private fun String.compatibleAudio(stable: Boolean, wanted: String, caption: String?, listing: Boolean = false): Boolean {
            if (listing) listedTracks()?.let { return it.isEmpty() || wanted in it }
            if (stable) spokenLabelLanguage()?.let { return it == wanted }
            val suffix = if (stable) fileAudioTags(caption).dialogueField() else episodeTags(caption).let {
                if (it.contains("audio", true)) it else pictureLabel.replace(it, " ")
            }
            val clean = if (stable) {
                val channels = dtsProfile.replace(channelLayout.replace(suffix, ""), "DTS")
                val tags = StreamRanking.dialogueTags(unknownAudio.replace(pictureTag.replace(channels, "$1"), ""))
                val service = if (tags.contains("audio", true)) tags else serviceTag.replace(tags, "")
                if (suffix == this) service else storeTag.replace(service, "")
            } else suffix
            // When the catalogue is missing the title, short words in ordinary prose
            // still overlap ISO codes. Never erase uppercase tags, lists or an audio field.
            val start = if (stable && suffix != this) releaseStart.find(clean)?.range?.first else null
            val words = if (start == null || start <= 1) emptyList() else labels.findAll(clean.take(start)).toList()
            val prose = words.size >= 3 && !clean.take(start ?: 0).contains("audio", ignoreCase = true)
            // A title-cased ISO code after the exact catalogue title is still a track label.
            val afterTitle = words.lastOrNull()?.takeIf { word ->
                word.value.length == 3 && isKnownAudioLanguage(word.value) && !caption.isNullOrBlank() &&
                    SourceTitleMatch.normalized(clean.take(word.range.first)) == SourceTitleMatch.normalized(caption)
            }
            val line = if (words.isEmpty()) clean else labels.replace(clean) {
                val interior = prose && it.range.first > words.first().range.first && it.range.last < words.last().range.last
                if (it.range != afterTitle?.range && it.range.last <= words.last().range.last && it.value.length <= 3 &&
                    (it.value.first().isUpperCase() || interior) && it.value.drop(1).all(Char::isLowerCase)) "" else it.value
            }
            val option = line.hasLanguageOption(wanted)
            if (technicalAmbiguity.containsMatchIn(clean) ||
                !option && flags.findAll(clean).any { it.value in flagLanguages } ||
                !stable && ambiguous.containsMatchIn(if (option) flags.replace(clean, "") else clean)) return false
            if (option || stable && mixedAudio.containsMatchIn(suffix)) return true
            return !foreignAudio(line, wanted) && !StreamRanking.isMultiLanguage(line.lowercase()) &&
                StreamRanking.languageCodesAdvertised(line).all { it == wanted }
        }

        // Only a live main-audio preference can allow a different language. All the
        // fields, including the filename and the delivery, must agree on that option.
        private fun StreamSource.episodeAudio(stable: Boolean, wanted: String, caption: String?, other: Boolean): String? {
            if (audioCompatible(stable, wanted, caption)) return wanted
            if (!stable || !other) return null
            val options = linkedSetOf<String>()
            reportedLanguage(this)?.let(options::add)
            languageGroup()?.codes?.let(options::addAll)
            for (field in listOfNotNull(title, description, quality, filename)) for (line in field.lineSequence()) {
                val text = if (field === title || field === description)
                    line.audioDisplay(filename?.let(::seriesPrefix), caption, filename) else line
                val spoken = StreamRanking.dialogueTags(text.fileAudioTags(caption).dialogueField())
                flags.findAll(spoken).mapNotNullTo(options) { flagLanguages[it.value] }
                labels.findAll(spoken).mapNotNullTo(options) { tagLanguage(it.value) }
                options.addAll(StreamRanking.languageCodesAdvertised(spoken))
            }
            // A group can label the whole folder with one language even
            // when this numbered file advertises another. Keep those files
            // behind an actual language match. An explicit filter still wins.
            return options.firstOrNull { audioCompatible(true, it, caption, checkGroup = false) }
        }

        private fun StreamSource.audioCompatible(stable: Boolean, wanted: String, caption: String? = null,
                                                 checkGroup: Boolean = true, counted: Boolean = false): Boolean {
            if (ambiguousClip(caption) || stable && checkGroup && languageGroup()?.permits(wanted) == false &&
                !listsDialogue()) return false
            val signature = StreamRanking.signature(this)
            val text = if (stable) hdAudio.replace(unknownAudio.replace(channelLayout.replace(signature, ""), ""), "") else signature
            val member = member() ?: return false
            val series = seriesPrefix(member)
            if (series == null && !(stable && (counted || opaqueMember(member)))) return false
            val listing = stable && hasListingMember()
            fun accepts(value: String?, mayNameSeries: Boolean) = value == null || value.lineSequence().all { line ->
                val audio = if (mayNameSeries) line.audioDisplay(series, caption, filename) else line
                // A separate offer of a preview does not label the repeated full-size file itself.
                if (value === description && line.trim().equals("Preview available", true) && stable &&
                    featureName() == member && member.isVideoMember() && episodeMarker.containsMatchIn(member) &&
                    !extra.containsMatchIn(member) && value.lineSequence().any { it == member }) return@all true
                val label = if (mayNameSeries && extra.containsMatchIn(line)) line.displayLabel(filename) else line
                !label.namesClip(series, caption, featureName()) && audio.compatibleAudio(stable, wanted, caption, listing && value !== filename)
            }
            val voice = "audio" !in text || StreamRanking.continuityLanguage(this) == wanted ||
                listing && listOfNotNull(title, description, quality, filename).all { field ->
                    field.lineSequence().all { line ->
                        !line.contains("audio", true) || field !== filename && line.listedTracks()?.isEmpty() == true
                    }
                } ||
                hasLanguageOption(wanted, series, caption) || stable && listOfNotNull(title, description).any { field -> field.lineSequence().any { line ->
                    line.spokenLabelLanguage() == wanted ||
                        StreamRanking.isEpisodeTrackLine(StreamRanking.dialogueTags(line.dialogueField()).trimEnd(' ', '|'))
                } }
            return voice && accepts(title, true) && accepts(description, true) &&
                accepts(quality, false) && accepts(filename, false)
        }

        // Some Usenet and direct rows carry a release name without a container.
        // Use it only as metadata. The original URL, filename and indices never change.
        private val sceneEnding = Regex("""(?i)(?:^|[ ._-])(?:[xh][. ]?26[45]|hevc|avc|av1)-[a-z][a-z0-9]{2,23}$""")
        // NZB display names can turn DDP5.1.H.264 into DDP5 1 H 264.
        // Normalize only marked technical fields. A bare second number still conflicts.
        private val spacedTechnical = Regex("""(?i)(?<![a-z0-9])(?:[xh] 26[45]|(?:ddp?|e?ac3|aac|dts)[257] [01])\b""")
        private fun String.isNumberedRelease(): Boolean {
            if (length !in 12..512 || !sceneEnding.containsMatchIn(this) ||
                any { it in "/\\?#%;&=" || it.isISOControl() } || withoutMemberCredit() == null || seriesPrefix(this) == null)
                return false
            val marker = episodeMarker.findAll(this).singleOrNull() ?: return false
            val tail = spacedTechnical.replace(substring(marker.range.last + 1)) { it.value.replace(' ', '.') }
            if (tail.hasEpisodeTailConflict()) return false
            val file = StreamRanking.mediaFileTags(tail)
            return file.height != null && file.grade != null && file.team != null
        }

        internal fun completeEpisodeRelease(name: String, episode: DebridResolver.Episode?) =
            episode != null && episode.season >= 0 && episode.episode > 0 && name.isNumberedRelease() &&
                episodeFileClaim(name, episode) == true

        // An NZB names a posting, which may include recovery data and a renamed
        // video. Check the actual member independently of the posting's byte count.
        private val videoNumbers = setOf(264, 265, 480, 576, 720)
        private val bareMember = Regex("""(?i)(?:ep?(?:isode)?[ ._-]*)?0*([0-9]{1,4})""")
        private val compactMember = Regex("""(?<![a-zA-Z0-9])([1-9][0-9]{2,3})(?![a-zA-Z0-9])""")

        // A confirmed 207.mkv identifies S02E07. Only project the exact leaf for label checks.
        internal fun articleDeliveryLabels(link: HttpUrl, expected: DebridResolver.Episode, selected: String?): HttpUrl {
            val labels = link.episodeDeliveryLabels()
            val last = labels.pathSegments.lastIndex
            if (selected == null || !labels.pathSegments[last].equals(selected, true) ||
                selected.substringBeforeLast('.').toIntOrNull() != expected.season * 100 + expected.episode) return labels
            return labels.newBuilder().setPathSegment(last, "S${expected.season}E${expected.episode}.mkv").build()
        }

        internal fun matchesArticleVideo(listed: String, file: DebridResolver.DebridFile,
                                         expected: DebridResolver.Episode, soleVideo: Boolean,
                                         premiere: Int? = null, caption: String? = null, postedSize: Long? = null,
                                         deferYear: Boolean = false, tapped: Boolean = false): Boolean {
            val selected = file.shortName
            val memberClaim = episodeFileClaim(selected, expected)
            if (!file.isVideo || file.size <= 0 || !selected.isVideoMember() ||
                !selected.equals(file.name.substringAfterLast('/').substringAfterLast('\\'), true) ||
                episodeFileClaim(file.name, expected) == false || memberClaim == false ||
                episodeFileClaim(listed, expected) != true ||
                !com.vortx.android.debrid.IndexedTorBoxResume.coversSeason(file.name.numberedLabel(), expected.season) ||
                soleVideo && postedSize != null && file.size < 128L * 1024 * 1024 && file.size <= (postedSize - 1) / 5)
                return false
            if (file.matchesEpisodeListing(listed, expected)) return true
            if (!soleVideo || extra.containsMatchIn(file.name)) return false
            val member = selected.withoutMemberCredit() ?: return false
            val stem = member.substringBeforeLast('.')
            val name = listed.withoutMemberCredit()?.let(::seriesPrefix) ?: return false
            // Only a tap on the source itself can choose an anonymous file from a short posting.
            val postedTags = listed.releaseTags()
            if (!tapped && (postedTags.height == null || postedTags.team == null)) {
                if (memberClaim != true || seriesPrefix(member) != name || postedTags.height == null ||
                    member.releaseTags().height != postedTags.height) return false
            }
            val words = SourceTitleMatch.normalized(stem)
            if (clipCredit.containsMatchIn(words) || copyClip.containsMatchIn(words) ||
                listOf(supplementLabel, competingLabel, shortLabel).any {
                    if (memberClaim == null) it.containsMatchIn(words) else member.isEpisodeSupplement(it, caption.orEmpty())
                }) return false
            // The posting identifies the show. An archive can abbreviate or translate its name.
            fun agrees(series: String): Boolean {
                if (series == name) return true
                val year = EpisodeHeadings.years(series)?.first
                val posted = EpisodeHeadings.years(name)?.first
                if (year != null && (posted != null && year != posted ||
                        !tapped && year != premiere && !(premiere == null && (deferYear || year == posted)))) return false
                fun region(value: String): String {
                    val edition = EpisodeHeadings.edition(value)
                    return edition.removePrefix(EpisodeHeadings.base(edition))
                }
                val actual = region(series)
                val listedRegion = region(name)
                if (actual.isEmpty() || actual == listedRegion || tapped && listedRegion.isEmpty()) return true
                // A group can shorten a title to initials that happen to be a country code.
                // Require both the posted group and the exact initials, never a different edition.
                val team = postedTags.team ?: return false
                if (listedRegion.isNotEmpty() || !member.startsWith("$team-", ignoreCase = true)) return false
                val initials = name.split(' ').joinToString("") { it.take(1) }
                return initials.length >= 2 && series == SourceTitleMatch.normalized("$team-$initials")
            }
            if (memberClaim == null) {
                fun wanted(number: Int) = number == expected.episode || number == expected.season * 100 + expected.episode
                bareMember.matchEntire(stem)?.let { return wanted(it.groupValues[1].toInt()) }
                val compact = compactMember.findAll(stem).filter { it.value.toInt() !in videoNumbers }.toList()
                if (compact.isNotEmpty()) {
                    val prefix = SourceTitleMatch.normalized(stem.take(compact.first().range.first))
                    return compact.all { wanted(it.value.toInt()) } && (prefix.isEmpty() || agrees(prefix))
                }
                // A complete release with no episode is not an anonymous video.
                return member.releaseTags().let { it.height == null || it.team == null }
            }
            return seriesPrefix(member)?.let(::agrees) ?: true
        }

        private fun DebridResolver.DebridFile.matchesEpisodeListing(listed: String, expected: DebridResolver.Episode): Boolean {
            val leaf = name.substringAfterLast('/').substringAfterLast('\\')
            val selected = shortName.ifEmpty { leaf }
            if (listed.isVideoMember()) return selected.equals(listed, true)
            return completeEpisodeRelease(listed, expected) && selected.isVideoMember() && selected.equals(leaf, true) &&
                selected.substringBeforeLast('.').equals(listed, true) && episodeFileClaim(selected, expected) == true
        }

        private fun String.isVideoMember(): Boolean {
            val extension = substringAfterLast('.', "").lowercase()
            return extension in mediaExtensions && extension != "m3u8" && extension != "mpd"
        }

        // Some installations send only technical metadata and a numbered opaque path on both
        // episodes. Only the same installation's complete, episode-bound reply can pair those.
        private fun StreamSource.opaqueMember(member: String): Boolean {
            if (!stableGroup() || filename != null || member != url?.toHttpUrlOrNull()?.pathSegments?.last() ||
                listOfNotNull(title, description, quality).any { field ->
                    field.lineSequence().any { it.trim().isVideoMember() }
                }) return false
            val stem = if (member.isVideoMember()) member.substringBeforeLast('.') else member
            return opaqueId.matches(stem) && (stem.any(Char::isDigit) || member == stem &&
                stem.length >= 4 && stem.any(Char::isUpperCase) && stem.any(Char::isLowerCase))
        }

        // An add-on may repeat the supplied member as "Show.S01.2160p.WEB-DL / exact-file".
        // Require that same season and technical prefix on the file itself, without any path.
        private val seasonMember = Regex("""(?i)^([^/\\]+[ ._-]s[0-9]{1,4})e[0-9]{1,4}(\.[^/\\]+)$""")
        private fun String.repeatsMember(member: String): Boolean {
            if ('/' !in this || !endsWith(" / $member")) return false
            val folder = substringBefore(" / ")
            val (season, tags) = seasonMember.matchEntire(member)?.destructured ?: return false
            if (!folder.startsWith("$season.", true) || !"$season$tags".startsWith("$folder.", true) ||
                this != "$folder / $member") return false
            return StreamRanking.mediaFileTags(folder).let { it.height != null && it.grade != null }
        }

        private val packTeam = Regex("""-([a-zA-Z][a-zA-Z0-9]{2,23})$""")
        private val folderBreak = Regex("""(?:\s*(?:📁?\s*[/\\|>•]|[┈─]*[\p{So}\p{Sm}»›])\uFE0F?\s*|\s+(?:\p{Pd}|::)\s+)$""")
        private val folderSize = Regex("""(?i)(?<![a-z0-9])$DISPLAY_SIZE(?![a-z0-9])""")
        private val episodeDirectory = Regex("""(?i)^([^/]+)/s([0-9]{1,4})/e([0-9]{1,4})$""")
        private val packTechnical = Regex("""(?i)(?:amzn|atvp|dsnp|hmax|hulu|nf|web(?:rip)?|hdtv|avc|hevc|ddp|dd|aac|truehd|flac|atmos|[xh]26[45]|(?:8|10|12)bit)""")
        private val listingSuffix = Regex("""(?i)\s*\[(?:tgx|rartv|rarbg|eztv|ettv|publichd|no-rar)]$""")
        private val packWithExtras = Regex("""(?i)\s*(?:\+\s*movie\s*)?\+\s*extras\s*$""")
        private fun String.packFolder(member: String): String? {
            if (length <= member.length || !endsWith(member)) return null
            val prefix = dropLast(member.length)
            val folder = listingSuffix.replace(prefix.take(folderBreak.find(prefix)?.range?.first ?: return null).trim(), "")
                .removePrefix("[TGx] ").trim()
            if (folder == member || folder.equals(member.substringBeforeLast('.'), true)) return folder
            if (folder.isVideoMember() || folder.isEmpty()) return null
            val series = seriesPrefix(member) ?: return null
            if ('/' in folder && !seasonHeading.matches(folder.substringAfter('/').trim())) {
                val directory = episodeDirectory.matchEntire(folder) ?: return null
                val (name, season, episode) = directory.destructured
                if (SourceTitleMatch.normalized(name) != series ||
                    episodeFileClaim(member, DebridResolver.Episode(season.toInt(), episode.toInt())) != true) return null
                return "$name S${season}E$episode"
            }
            if (seasonHeading.matches(folder) || folder.equals("Downloads", true)) return folder
            if (seasonList.containsMatchIn(folder) || episodeBatch.containsMatchIn(folder)) {
                val heading = folder.substringBefore('/')
                if (heading != folder) {
                    val nested = seasonHeading.matchEntire(folder.substringAfter('/').trim()) ?: return null
                    val marker = episodeMarker.findAll(member).singleOrNull() ?: return null
                    val season = packNumbers.find(marker.value)?.value?.toInt() ?: return null
                    if (nested.groups[2] != null || nested.groupValues[1].toInt() != season) return null
                }
                return heading.collectionHeading(member)?.takeUnless { it == heading }
            }
            // The range end in S02E01-E10 is not a release team. Its title,
            // endpoints and remaining claims are checked again in coversMember.
            val range = packTitle.find(folder)
            if (range != null) return folder.takeIf {
                SourceTitleMatch.normalized(range.groupValues[1]).sameSeries(series)
            }
            val claim = StreamRanking.mediaFileTags(folder)
            val file = StreamRanking.mediaFileTags(member)
            if (claim.team != null && claim.team != file.team ||
                packTeam.find(seasonHeading.replace(folder, " "))?.groupValues?.get(1)?.let { !it.equals(file.team, true) } == true) return null
            // Some formatters print a numbered heading immediately before
            // the file. Both coordinates are checked by displayClaimsAgree.
            val marker = episodeMarker.find(folder)
            if (marker != null) {
                val name = SourceTitleMatch.normalized(folder.take(marker.range.first))
                if (name.isNotEmpty() && !name.sameSeries(series)) return null
                return folder
            }
            // A folder has to be this series, optionally followed by a season,
            // a size and the release's own technical words. It is never an alias.
            val root = folder.substringBefore('/')
            val split = releaseStart.find(root)?.range?.first ?: root.length
            val seriesPart = root.take(split)
            val season = seasonHeading.find(seriesPart)
            val name = if (season == null) seriesPart else {
                val rest = seasonHeading.replace(packWithExtras.replace(seriesPart.drop(season.range.last + 1), ""), " ")
                seriesPart.take(season.range.first) + " " + labels.replace(rest.replace('&', ' ')) {
                    if (it.value.lowercase() in languageNames || unknownAudio.matches(it.value)) " " else it.value
                }
            }
            val label = collectionWords.replace(SourceTitleMatch.normalized(folderSize.replace(name, "")), "")
            val afterSeason = season?.let { seriesPart.drop(it.range.last + 1) }
            if (afterSeason != null && label != series && disambiguator.containsMatchIn(
                    " " + SourceTitleMatch.normalized(afterSeason))) return null
            if (EpisodeHeadings.base(EpisodeHeadings.edition(label)) !=
                EpisodeHeadings.base(EpisodeHeadings.edition(series))) return null
            val facts = if (season != null) packWithExtras.replace(root.drop(split), "") else root.drop(split)
            if (facts.isEmpty()) return folder
            // A resolution cannot conceal a second title or an extras directory.
            // Keep words from the selected file plus recognised technical tags.
            val words = SourceTitleMatch.normalized(member).split(' ').toSet()
            return folder.takeUnless { extra.containsMatchIn(facts) || labels.findAll(facts).any { tag ->
                val word = tag.value
                word.lowercase() !in words && word.lowercase() !in languageNames && !releaseStart.matches(word) &&
                    !packTechnical.matches(word) && !unknownAudio.matches(word) &&
                    !pictureLabel.matches(word) && !seasonHeading.matches(word)
            } }
        }

        private val displaySite = Regex("""(?i)(?:^\[(?:www\.)?[a-z][a-z0-9-]{1,47}\.[a-z]{2,12}]\s+|\[[a-z][a-z0-9-]{1,47}\.[a-z]{2,12}](?=\.(?:mkv|mp4)$))""")
        private fun String.withoutDisplaySite(): String {
            if ('[' !in this || !isVideoMember()) return this
            val site = displaySite.find(this) ?: return this
            return if (episodeMarker.containsMatchIn(site.value)) this else removeRange(site.range)
        }

        // Accept a formatter's copy only beside two identical, independently supplied names.
        // Retain every release tag, including the team, and never replace a real episode title.
        private val displayTitle = Regex("""\p{L}{2,32}(?:[.'_-]\p{L}{1,32}){0,7}""")
        private fun String.echoesMember(member: String, caption: String?): Boolean {
            if (substringAfterLast('.') !in setOf("mkv", "mp4") || member.substringAfterLast('.') !in setOf("mkv", "mp4"))
                return false
            val tags = StreamRanking.mediaFileTags(member)
            if (tags.team == null || tags.grade == null || tags.height == null) return false
            val marker = episodeMarker.findAll(member).singleOrNull() ?: return false
            val base = member.substringBeforeLast('.').replace(' ', '.')
            val echo = withoutDisplaySite().substringBeforeLast('.').replace(' ', '.')
            if (echo == base) return true
            val start = marker.range.last + 1
            val tail = base.drop(start)
            if (releaseStart.find(tail)?.range?.first != 1 || echo.length <= base.length + 1 ||
                !echo.startsWith(base.take(start) + ".") || !echo.endsWith(tail)) return false
            val title = echo.substring(start + 1, echo.length - tail.length)
            if (!displayTitle.matches(title) || releaseStart.containsMatchIn(title) || extra.containsMatchIn(title) ||
                mixedAudio.containsMatchIn(title) || tagLanguage(title) != null) return false
            val ordinal = marker.value.takeLastWhile(Char::isDigit).toIntOrNull() ?: return false
            return caption.isNullOrBlank() || caption == "Episode $ordinal" ||
                SourceTitleMatch.normalized(title) == SourceTitleMatch.normalized(caption)
        }

        private val nonVideoSuffixes = setOf("m3u8", "mpd", "srt", "vtt", "ass", "sub", "nfo",
            "rar", "zip", "7z", "exe", "html", "iso", "torrent", "nzb")

        // A named link can corroborate an extensionless hint or supply the missing basename.
        // Contradictory hints and multiple distinct named members remain ambiguous.
        private fun StreamSource.member(caption: String? = null): String? {
            val link = url?.toHttpUrlOrNull()
            val linked = link?.pathSegments?.lastOrNull()?.takeIf { stableGroup() && it.isVideoMember() }
            val supplied = if (filename == null || filename.isVideoMember()) filename else {
                when {
                    linked != null && linked.substringBeforeLast('.') == filename &&
                        filename.substringAfterLast('.', "").lowercase() !in nonVideoSuffixes -> linked
                    linked == null && filename.isNumberedRelease() -> filename
                    else -> return null
                }
            }
            val displayed = listOfNotNull(title, description).distinct().flatMap { it.lines() }.map { it.displayLabel(supplied?.takeIf { name -> linked == name }) }
                .filterNot { supplied != null && (it.repeatsMember(supplied) ||
                    (linked == supplied || linked == null && url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull() == supplied) && it.packFolder(supplied) != null) }
            val files = displayed.filter { it.isVideoMember() }
            val names = (listOfNotNull(supplied) + files).distinct()
            if (names.size == 2 && files.size == 1 && linked != null && linked == filename &&
                !isTorrent && fixedGroup() && requestHeaders.isEmpty() && link.ordinaryDelivery() &&
                files.single().echoesMember(linked, caption)) return linked
            if (names.isNotEmpty()) return names.singleOrNull()
            return linked ?: link?.pathSegments?.lastOrNull()?.takeIf { opaqueMember(it) }
        }

        private val pathOrdinal = Regex("""^[/\\]\s*([0-9]{1,4})\s*(?:$|[/\\])""")
        // A bare end ordinal must touch the dash (E01-10). A separate "- 3" is ambiguous.
        private val packTitle = Regex(
            """(?i)^([^/%\\]*?)(?<![a-z0-9])s([0-9]{1,4})[ ._-]*\(?ep?[ ._-]*([0-9]{1,4})""" +
                """(?:[ ._]*(?:\p{Pd}|to|~)[ ._]*(?:s([0-9]{1,4})[ ._-]*)?ep?[ ._-]*|[\p{Pd}~])([0-9]{1,4})\)?(?=$|[ ._])""",
        )
        // A technical synopsis can use a shorter codec, a different transcode,
        // or a list of languages. Never discard arbitrary words or a second number.
        private val packLanguages = Regex("""(?i)(?<![a-z0-9])([a-z]{3}) +(?=([a-z]{3})(?![a-z0-9]))""")
        private val packFormat = Regex(
            """(?i)(?:complete|full|hd|uhd|multi|webdl|dl|rip|bluray|bdrip|e?ac3|[xh]\.?26[45]|(?:[257]\.[01])(?:\.[24])?(?:ch)?|""" +
                """(?:2160|1080|720|576|480)p|4k|subs?|subtitles?)""",
        )
        private val packHeight = Regex("""(?i)(?<![a-z0-9])(?:(2160|1080|720|576|480)p|4k)(?![a-z0-9])""")
        private val packEdition = Regex("""(?i)(?<![a-z0-9])(?:uk|usa?|au|aus|ca|(?:19|20)[0-9]{2})(?![a-z0-9])""")
        private val packExtras = Regex("""(?i)\+\s*extras\s*$""")
        private val packSeparators = Regex("""[ \t()\[\]_-]+|(?<![0-9HhXx])\.|\.(?![0-9])""")
        private fun String.packSummary(): Boolean {
            val summary = packExtras.replace(this, "").trim()
            if (summary.isEmpty()) return packExtras.containsMatchIn(this)
            val words = summary.split(packSeparators).filter(String::isNotEmpty)
            return words.isNotEmpty() && words.all { word ->
                packTechnical.matches(word) || packFormat.matches(word) ||
                    word.length == 3 && isKnownAudioLanguage(word)
            }
        }

        // Only a numbered member can corroborate a pack heading. A second media
        // filename or an unrecognized tail is still an independent claim.
        internal fun coversEpisodeRange(line: String, file: String, expected: DebridResolver.Episode) =
            line.coversMember(file, expected)

        private fun String.coversMember(filename: String, expected: DebridResolver.Episode): Boolean {
            val range = packTitle.find(this) ?: return false
            val (show, season, first, repeated, last) = range.destructured
            if (first.toInt() == 0 || season.toInt() != expected.season ||
                repeated.isNotEmpty() && repeated.toInt() != expected.season ||
                expected.episode !in first.toInt()..last.toInt() || isVideoMember() || '/' in this || '\\' in this ||
                episodeFileClaim(filename, expected) != true) return false
            val series = SourceTitleMatch.normalized(show)
            if (series.isNotEmpty() && seriesPrefix(filename)?.sameSeries(series) != true) return false
            val suffix = drop(range.range.last + 1)
            if (suffix.isEmpty()) return true
            val tail = filename.substringBeforeLast('.').drop((episodeMarker.find(filename) ?: return false).range.last + 1)
            val tags = tail.drop(releaseStart.find(tail)?.range?.first ?: return false)
            val file = filename.releaseTags()
            val height = file.height
            if (height != null && packHeight.findAll(suffix).any {
                    (it.groups[1]?.value?.toInt() ?: 2160) != quality(height)
                }) return false
            val description = packExtras.replace(suffix, "")
            if (packEdition.containsMatchIn(description) || description.hasEpisodeTailConflict()) return false
            if (file.grade != null && file.height != null && file.team != null && suffix.packSummary()) return true
            if (releaseStart.find(suffix)?.range?.first != 1) return false
            if (tail.endsWith(suffix, true) || (SourceTitleMatch.normalized(tags) + " ")
                    .startsWith(SourceTitleMatch.normalized(suffix) + " ")) return true
            val audio = suffix.trim().substringAfter(' ', "")
            return tags.startsWith(suffix.trim().substringBefore(' ') + ".", true) &&
                spokenList.matches(audio) && audio.split(' ').filter(String::isNotEmpty).all(::isKnownAudioLanguage)
        }

        private val absoluteEpisode = Regex("""(?i)(?:^|(?<!\s)\s+\p{Pd}\s+)[0-9]{1,4}(?:v[0-9]+)?(?=[ ._\[]|$)""")
        private fun quality(value: Int) = if (value == 4000) 2160 else value
        private fun accessTier(row: StreamSource, cacheRevision: Long): Tier? = when {
            row.isUsenet || row.isYouTubeTrailer || row.communityJsTransport -> null
            !row.url.isNullOrBlank() && row.directPlaybackUrl("") == row.url && !row.isTorrent &&
                !row.advertisesPeers() && StreamRanking.isCachedSource(row) -> Tier.DIRECT
            row.isTorrent && row.infoHash?.matches(torrentHash) == true &&
                row.accountConfirmedCacheRevision == cacheRevision &&
                cacheRevision >= 0 -> Tier.CACHED
            else -> null
        }

        fun capture(source: StreamSource, playable: Playable, height: Int, audio: String?, cacheRevision: Long,
                    decodedClass: Int = height,
                    file: StreamRanking.EpisodeFile = StreamRanking.episodeFile(source),
                    observedEnglish: Boolean = false, advancingTo: String? = null): WatchedRelease? {
            if (height <= 0 || source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
                playable.isLive || playable.isTrailer || !playable.providerIsCurrent()) return null
            if (source.clientHeaders() && source.requestHeaders != playable.headers) return null
            if (!source.isTorrent && (playable.headers.isNotEmpty() || playable.transportUrl != null) &&
                (source.wrappedPerFile() || source.fileFamily() == null && source.numberedFile() != null)) return null
            val target = playable.watchPartyVideoId?.takeIf(String::isNotBlank) ?: return null
            // A fully named episode can witness the release even when its group ends in a file hash.
            val continued = playable.inheritedAudioIntent?.mayUseOtherMain == true
            val requested = audio ?: reportedLanguage(source) ?: "en"
            val origin = playable.playbackContext
            if (!playable.isTorrent && (source.isTorrent || source.isUsenet) && playable.mountIdentity != null &&
                origin != null && origin.isSeriesEpisode && origin.hasExplicitSeason && origin.hasExplicitEpisode &&
                origin.videoId == target && origin.nativeSessionRevision != null && source.providerShape() &&
                source.filename?.let(::seriesPrefix) != null && file.height != null &&
                playable.providerMember(source, origin.season!!, origin.episode!!, origin.owner.profileId,
                    priorEpisode = !advancingTo.isNullOrBlank() && advancingTo != target,
                    deferYear = playable.mediaRef?.year == null, tapped = playable.providerRenewal?.tappedArticle == true)) {
                val heard = source.episodeAudio(true, requested, playable.episodeTitle, true) ?: return null
                val held = source.isTorrent && file.team != null && file.grade != null &&
                    playable.heldTorrent(source, target) && source.indexedEpisode(heard, playable.episodeTitle)
                val access = if (playable.providerRenewal != null) Tier.OWNED else Tier.CACHED
                return WatchedRelease(source, target, height, requested, access, origin, playable.providerRenewal,
                    maxOf(height, quality(decodedClass), quality(requireNotNull(file.height))), file,
                    StreamRanking.continuityLanguage(source) != requested, false, held, playable.url, requested, heard,
                    providerEpisode = true)
            }
            val evidence = if (continued) source.fileAudioEvidence(requested, playable.episodeTitle) else source
            // A list on the file already playing cannot tell us which language was heard.
            // Validate that file against a listed option without inheriting it as a preference.
            val group = source.languageGroup()
            val listed = group?.codes.orEmpty().size > 1 && reportedLanguage(source) == null
            val named = !source.isTorrent && source.filename?.let(::seriesPrefix) != null
            val observed = if (continued || listed || named)
                evidence.episodeAudio(true, requested, playable.episodeTitle, true) ?: return null else requested
            // A closed language list cannot attest to a different sole track.
            // A deliberate alternate main still keeps its original intent.
            if (!continued && group != null && group.codes.size > 1 && !group.permits(observed)) return null
            val countedPack = !advancingTo.isNullOrBlank() && target != advancingTo && origin?.isSeriesEpisode == true &&
                !source.fixedGroup() && countRoute(source) != null && source.filename?.fileCount(origin.title)?.let {
                    // Ordinary pack members already use the catalogue number.
                    it.number != origin.episode || it.season != origin.season
                } == true
            val shared = source.stableGroup() || source.sharedPackMember(observed, playable.episodeTitle) ||
                countedPack && source.provesEdition(observed, playable.episodeTitle, counted = true)
            // A MULTi release may list only one of the available tracks. It cannot prove
            // what was heard or contradict the viewer's explicit choice on the next file.
            val declared = StreamRanking.continuityLanguage(source)?.takeUnless {
                val tags = StreamRanking.signature(source)
                shared && (mixedAudio.containsMatchIn(tags) || StreamRanking.dialogueTags(tags) != tags)
            }
            val wanted = if (shared) audio ?: declared ?: source.memberLanguage() ?: source.groupLanguage() ?: "en" else "en"
            val mounted = if ((continued || listed || named) && shared) observed else wanted
            val counted = countedPack || !advancingTo.isNullOrBlank() && target != advancingTo && origin?.isSeriesEpisode == true &&
                !named && source.fixedGroup() && !source.bingeGroup.isNullOrBlank() &&
                source.filename?.fileCount(origin.title) != null
            // A calendar day on the mounted member can identify a show while advancing.
            // Confirm the day against the catalogue before it can select another file.
            val dated = !named && !advancingTo.isNullOrBlank() && advancingTo != target && shared &&
                origin?.isSeriesEpisode == true && origin.videoId == target && origin.hasExplicitSeason &&
                origin.hasExplicitEpisode && source.datedMember(origin.season!!, origin.episode!!)?.let {
                    it.names(SourceTitleMatch.normalized(origin.title))
                } == true
            val direct = source.url == playable.url && playable.privateSession == null && playable.mountIdentity != null &&
                evidence.directEpisode(mounted, playable.episodeTitle, counted = counted || dated,
                    minimum = maxOf(height, quality(decodedClass)).takeIf {
                        !advancingTo.isNullOrBlank() && advancingTo != target && origin?.isSeriesEpisode == true
                    }) &&
                evidence.audioCompatible(shared, mounted, playable.episodeTitle, checkGroup = false, counted = counted || dated)
            val stable = direct && shared
            if (source.url?.startsWith("http://") == true && source.url.toHttpUrlOrNull()?.homeAddress() != true &&
                (!stable || playable.headers.isNotEmpty() || playable.transportUrl != null)) return null
            val peer = shared && playable.mountIdentity != null && source.indexedEpisode(mounted, playable.episodeTitle) &&
                (source.plainPeer() && playable.peerServer(source) != null || playable.heldTorrent(source, target)) &&
                source.audioCompatible(true, mounted, playable.episodeTitle, checkGroup = false)
            if (source.bingeGroup.isNullOrBlank() && !peer && (!stable || playable.headers.isNotEmpty() ||
                    playable.transportUrl != null || playable.providerRenewal != null || playable.isTorrent)) return null
            val overrideLabel = named && stable && audio != null && (observed != requested || declared != null && audio != declared)
            val language = if (continued && (stable || peer) || overrideLabel) audio
                else declared ?: "en".takeIf { observedEnglish && direct }
            if (language == null && !stable && !peer || audio != null && language != null && audio != language) return null
            val tier = when {
                playable.providerRenewal != null -> Tier.OWNED
                playable.isTorrent && source.isTorrent -> Tier.PEER
                else -> accessTier(source, cacheRevision) ?: return null
            }
            val label = source.memberHeight() ?: if (stable) 0 else return null
            val floor = maxOf(height, quality(decodedClass), quality(label))
            val context = playable.playbackContext
            if (context != null && context.videoId != target) return null
            return WatchedRelease(source, target, height, language, tier, context, playable.providerRenewal, floor, file,
                declared == null || overrideLabel, stable, peer, playable.url, wanted, mounted)
        }
    }
}
