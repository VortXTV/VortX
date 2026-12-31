package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.torrentRouteHash
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.WatchedRelease.Companion.UpNextEdition
import com.vortx.android.model.MediaRef
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.warm.EpisodeLinkQuery
import com.vortx.android.player.warm.episodeExtra
import com.vortx.android.player.warm.episodeLabelAgrees
import com.vortx.android.player.warm.episodeLinkAgrees
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.mediaExtensions
import com.vortx.android.player.warm.namedFileFields
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.party.partyMatch
import java.security.MessageDigest
import java.util.Base64
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject

/**
 * Device-only release references keyed by account, profile and title. No stored request
 * can be played. Playback always acquires a current row with current credentials.
 * Until the session owner is known, no record is read, rewritten or deleted.
 */
internal class LastStreamStore(
    context: Context,
    private val activeProfileId: () -> String = { ProfileStore.sharedOrNull()?.activeProfileId ?: UserProfile.OWNER_ID },
) {
    private val prefs = context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private var lastWriteAtMs = 0L

    // Hints only compare already-admitted rows from this installation. Persist
    // digests of labels and the technical facts, never a member name or link.
    data class UpNextFormat(
        val series: String, val family: String?, val country: String?, val service: String?,
        val height: Int?, val grade: Int?, val year: Int?, val independent: Boolean,
        val picture: StreamRanking.EpisodePicture? = null,
        val rankingTeam: String? = null, val rankingLanguage: String? = null,
    )

    enum class UpNextMatch { TEAM, FORMAT, OTHER, CONFLICT }

    data class Record(
        val mediaId: String,
        val mediaType: MediaType,
        val title: String,
        val url: String,
        val positionMs: Long,
        val timestampMs: Long,
        val linkSavedAtMs: Long?,
        val mediaRef: MediaRef?,
        val source: StreamSource,
        val debridService: DebridService?,
        val infoHash: String?,
        val torrentId: Int?,
        val fileId: Int?,
        val fileIdx: Int?,
        val releaseKey: String?,
        val installation: String? = null,
        val videoKey: String? = null,
        val fileKey: String? = null,
        val editionKey: String? = null,
        val dialogue: String? = null,
        val format: UpNextFormat? = null,
        val episodeMember: String? = null,
        val movieMember: String? = null,
        val torrentMember: String? = null,
    ) {
        // A record from before the format was saved can borrow it only from
        // a current row that independently reproduces its full-edition digest.
        fun withUpNextFormat(
            rows: List<StreamSource>, groups: List<StreamGroup>, profile: String, season: Int, episode: Int,
        ): Record {
            if (format != null || editionKey == null || installation == null) return this
            for (row in rows) {
                if (installation != installationFor(groups, row, profile)) continue
                val next = WatchedRelease.editionFields(row, season, episode) ?: continue
                val file = next.file
                if (next.conflict || file.team == null || file.grade == null || file.height == null || next.family == null)
                    continue
                if (editionKey == digest(row.addon, next.family, next.originalSeries, file.height.toString(),
                        file.grade.toString(), file.team, next.service.name))
                    return copy(editionKey = next.teamKey(row.addon), format = next.formatFor(row.addon))
            }
            return this
        }

        fun allowsAlias(row: StreamSource): Boolean {
            if (editionKey != null) return true // The ordinary edition check handles its service.
            val service = WatchedRelease.aliasService(row) ?: return false
            return service.isEmpty() || format?.service == null || format.service == digest(source.addon, service)
        }

        // An alias can be corroborated without persisting a show name, file or playback URL.
        fun rememberedSeries(series: String, country: String?, years: IntRange?): Boolean? {
            val hint = format ?: return null
            if (hint.series != digest(source.addon, series)) return null
            return hint.country == country?.let { digest(series, it) } && (years == null || hint.year == null ||
                hint.year in years || years.first == years.last && kotlin.math.abs(hint.year - years.first) == 1)
        }

        // A file without a proven edition can affect order only. It cannot identify a resume,
        // relax a title check, grant an audio intent or contradict an otherwise admissible row.
        fun ranksWithTeam(row: StreamSource, groups: List<StreamGroup>, profile: String, season: Int, episode: Int) =
            teamMatch(row, groups, profile, season, episode) == true

        // Null leaves the slot untouched for cloud rows. Another verified team may trade places with ours.
        internal fun teamMatch(row: StreamSource, groups: List<StreamGroup>, profile: String, season: Int, episode: Int): Boolean? {
            val team = format?.rankingTeam ?: return null
            if (installation == null || source.addon != row.addon || installation != installationFor(groups, row, profile))
                return null
            val name = if (source.isTorrent) {
                val hash = row.torrentRouteHash() ?: return null
                if (torrentMember == null || debridService == null || infoHash == null || !infoHash.equals(source.infoHash, true) ||
                    source.fileIdx != fileIdx || releaseKey == null || format.service != digest(source.addon, debridService.badgeName()) ||
                    !StreamRanking.hasCachedBadge(row) || groups.none { row in it.streams } ||
                    hash.equals(infoHash, true) && (fileIdx == null || row.fileIdx == null || fileIdx == row.fileIdx)) return null
                WatchedRelease.debridTeamName(row, season, episode)
            } else WatchedRelease.presentedName(row, season, episode)
            if (name == null || !allowsAlias(row) || rememberedSeries(name.series, name.country, name.year?.let { it..it }) != true)
                return null
            val file = StreamRanking.mediaFileTags(row.filename ?: return null)
            return file.team != null && digest(row.addon, name.series, name.country, file.team) == team &&
                (format.height == null || format.height == file.height) && (format.grade == null || format.grade == file.grade)
        }

        fun upNextMatch(
            row: StreamSource, groups: List<StreamGroup>, profile: String, season: Int, episode: Int,
            seasonYear: Int? = null,
        ): UpNextMatch {
            if (editionKey == null || format == null || installation == null ||
                installation != installationFor(groups, row, profile)) return UpNextMatch.OTHER
            val next = WatchedRelease.editionFields(row, season, episode) ?: return UpNextMatch.OTHER
            if (next.conflict) return UpNextMatch.CONFLICT
            val candidate = next.formatFor(row.addon)
            if (candidate.series != format.series) return UpNextMatch.OTHER
            if (candidate.service != null && format.service != null && candidate.service != format.service ||
                candidate.country != format.country || !next.agreesWithYear(mediaRef?.year, seasonYear,
                    title.takeIf { format.year != null && format.year == candidate.year }) ||
                !next.agreesWithYear(format.year, seasonYear) || !next.agreesWithYear(candidate.year, seasonYear))
                return UpNextMatch.CONFLICT
            if (format.height != null && candidate.height != null && format.height != candidate.height ||
                format.grade != null && candidate.grade != null && format.grade != candidate.grade) return UpNextMatch.OTHER
            val missingGroup = format.family == null || candidate.family == null
            if (missingGroup && (!format.independent || !candidate.independent)) return UpNextMatch.OTHER
            if ((missingGroup || format.family == candidate.family) && editionKey == next.teamKey(row.addon))
                return UpNextMatch.TEAM
            return if (format.height != null && format.grade != null && format.height == candidate.height &&
                format.grade == candidate.grade) UpNextMatch.FORMAT else UpNextMatch.OTHER
        }

        fun matches(source: StreamSource): Boolean =
            releaseKey != null && releaseKey == releaseKeyFor(source)

        // A renewed URL is never evidence by itself. Bind the exact episode and configuration
        // before consulting file evidence supplied independently of the delivery request.
        fun sameVideo(video: String): Boolean = videoKey == null || videoKey == digest(video)
        internal val directEpisodeFile get() = mediaType == MediaType.SERIES && installation != null &&
            fileKey != null && videoKey != null && !source.isTorrent && source.infoHash == null && debridService == null

        // A fresh, complete listing may change its age, headings, badge or CDN.
        // This evidence is for a new Continue Watching press, never a link repair.
        internal fun samePresentedMember(row: StreamSource): Boolean {
            val ref = mediaRef?.takeIf { mediaType == MediaType.SERIES && it.isSeries } ?: return false
            val video = videoKey ?: return false
            if (installation == null || debridService != null || source.isTorrent || source.infoHash != null ||
                source.addon != row.addon || WatchedRelease.cacheRank(row) > WatchedRelease.cacheRank(source)) return false
            // A disappearing [RD+] can also remove the only service label. Replay that
            // badge only for the exact saved transport, size, remaining labels and service.
            // The episode digest below still has to reproduce every independent file claim.
            val member = if (episodeMember != null && format?.service != null && source.title != row.title &&
                source.description == row.description && source.quality == row.quality && source.videoSize == row.videoSize &&
                source.title.replaceFirst(cacheBadgePrefix, "") == row.title && StreamRanking.hasCachedBadge(source) &&
                matches(row) && WatchedRelease.aliasService(row) == "" && WatchedRelease.aliasService(source)?.let {
                    it.isNotEmpty() && digest(source.addon, it) == format.service
                } == true) row.copy(title = source.title) else row
            val key = episodeKeyFor(member, video, ref.season ?: return false, ref.episode ?: return false, fileKey)
                ?: return false
            if (episodeMember != null) return key == episodeMember
            // Older installs saved the full row digest. Replay it with the stored
            // labels only when the service and all other file evidence still agree.
            return fileKey != null && WatchedRelease.aliasService(source) == WatchedRelease.aliasService(row) &&
                fileKey == fileKeyFor(row.copy(title = source.title, description = source.description,
                    quality = source.quality), video)
        }

        internal val hasMovieEvidence get() = mediaType == MediaType.MOVIE && installation != null &&
            videoKey != null && (movieMember != null || fileKey != null) && debridService == null &&
            !source.isTorrent && source.infoHash == null

        internal fun sameMovieMember(row: StreamSource): Boolean {
            if (!hasMovieEvidence || row.addon != source.addon || StreamRanking.reportsCacheMiss(row)) return false
            val key = movieKeyFor(row) ?: return false
            if (movieMember != null) return movieMember == key
            // Older direct rows can prove the same file only by reproducing their complete digest.
            return fileKey != null && WatchedRelease.aliasService(source) == WatchedRelease.aliasService(row) &&
                fileKey == fileKeyFor(row.copy(title = source.title, description = source.description,
                    quality = source.quality), videoKey ?: return false)
        }

        fun sameFile(row: StreamSource): Boolean {
            if (source.isTorrent || row.isTorrent || infoHash != null || torrentMember != null) {
                val member = torrentKeyFor(row) ?: return false
                if (torrentMember != null) return member == torrentMember
                // An older indexed digest already binds the original integer AND filename.
                // If the new listing omits the index, torrentKeyFor requires its exact name.
                // Rebuild the historical digest locally. Never attach the old index to the live row.
                if (fileKey == null || fileIdx == null) return false
                val previous = row.copy(title = source.title, description = source.description,
                    quality = source.quality, fileIdx = fileIdx).withDeclaredIndex(fileIdx)
                return fileKey == fileKeyFor(previous, videoKey ?: return false)
            }
            // A missing badge can fall back only after checking the complete publication
            // for conflicting copies, including Usenet rows with no direct file key.
            if (fileKey == null) return matches(row) && (episodeMember == null ||
                (!StreamRanking.hasCachedBadge(source) || StreamRanking.hasCachedBadge(row)) && samePresentedMember(row)) &&
                (movieMember == null || sameMovieMember(row))
            val video = videoKey ?: return false
            // Retain the original digest, including its episode and release claims. Only
            // the count in a labelled seeder field may change on the fresh publication.
            val candidate = if (directEpisodeFile && !row.filename.isNullOrBlank() && row.url != null &&
                !row.liveEvidence && row.requestHeaders.isEmpty() && !row.isTorrent && row.infoHash == null &&
                (row.title != source.title || row.description != source.description)) row.copy(
                    title = row.title.withSavedCount(source.title),
                    description = row.description?.withSavedCount(source.description),
                ) else row
            if (fileKey == fileKeyFor(candidate, video)) return true
            // Older records omitted e as a delivery credential. Reuse that digest only
            // when the saved episode independently confirms both numbered fields.
            val target = mediaRef?.takeIf { mediaType == MediaType.SERIES && it.isSeries } ?: return false
            val query = row.url?.toHttpUrlOrNull()?.episodeQuery() as? EpisodeLinkQuery.Numbered ?: return false
            return query.agreesWith(target.season, target.episode) && fileKey == fileKeyFor(candidate, video, legacySelectors = true)
        }
    }

    fun load(mediaId: String? = null, mediaType: MediaType? = null): Record? = synchronized(lock) {
        val account = owner() ?: return null
        val profile = activeProfileId()
        val prefix = prefix(profile, account)
        migrate(account, profile, prefix)
        val slot = if (mediaId == null) prefs.getString(prefix + LATEST, null) ?: return null
            else digest(mediaType?.id ?: return null, mediaId)
        if (!RELEASE_KEY.matches(slot)) return null
        val raw = prefs.getString(prefix + slot, null) ?: return null
        val json = runCatching { JSONObject(raw) }.getOrNull() ?: return null
        if (json.optStringOrNull(OWNER_FIELD) != account) return null
        val record = decode(json)?.let(::reference) ?: return null
        record.takeIf {
            digest(it.mediaType.id, it.mediaId) == slot && account == owner() && profile == activeProfileId() &&
                prefs.getString(prefix + slot, null) == raw
        }
    }

    /** Move only this viewer's old slot, including when another title is their first action after upgrade. */
    private fun migrate(account: String, profile: String, prefix: String) {
        val key = KEY_PREFIX + profile
        val raw = prefs.getString(key, null) ?: return
        val json = runCatching { JSONObject(raw) }.getOrNull()
        val previous = json?.optStringOrNull(OWNER_FIELD)
        if (previous != null && previous != account) return
        val record = json?.takeIf { previous == account }?.let(::decode)?.let(::reference)
        if (account != owner() || profile != activeProfileId() || prefs.getString(key, null) != raw) return
        val edit = prefs.edit().remove(key)
        if (record != null) {
            val slot = digest(record.mediaType.id, record.mediaId)
            if (!prefs.contains(prefix + slot))
                edit.putString(prefix + slot, encode(record).put(OWNER_FIELD, account).toString())
            if (!prefs.contains(prefix + LATEST)) edit.putString(prefix + LATEST, slot)
            edit.putStringSet(prefix + MEMBERS, prefs.getStringSet(prefix + MEMBERS, emptySet()).orEmpty() + slot)
        }
        edit.apply()
    }

    // A selected track belongs to this installed episode, even when its provider
    // cannot prove an edition. Hearing another track is not a new selection.
    private fun Record.chosenDialogue(value: String?): String? =
        if (mediaType == MediaType.SERIES && videoKey != null && installation != null)
            playbackAudioLanguage(value) ?: dialogue else null

    fun saveReady(
        mediaId: String,
        mediaType: MediaType,
        playable: Playable,
        source: StreamSource?,
        ref: DebridCoordinator.DebridPlaybackRef?,
        linkSavedAtMs: Long?,
        progressOwner: String,
        groups: List<StreamGroup>? = null,
        dialogue: String? = null,
        heardLanguage: String? = null,
    ): Unit = synchronized(lock) {
        source ?: return
        if (playable.privateSession != null || progressOwner.isBlank() || playable.isTrailer || playable.isLive) return
        val receipt = PositionReceipt(owner() ?: return, activeProfileId(), progressOwner, mediaType, mediaId)
        latestPosition = null
        val prefix = prefix(receipt.profile, receipt.account)
        migrate(receipt.account, receipt.profile, prefix)
        if (receipt.account != owner() || receipt.profile != activeProfileId()) return
        // A server lease is deliberately process-local. Continuing this title needs a fresh
        // authorised lookup. Never let subsequent progress rewrite a prior source for this title.
        if (source.isMediaServer || source.vortxProvider != null ||
            playable.playbackLease is com.vortx.android.mediaserver.MediaServerPlayback) {
            remove(prefix, digest(mediaType.id, mediaId))
            return
        }
        val video = playable.watchPartyVideoId?.takeIf { it.isNotBlank() }?.let { digest(it) }
        val episodeKey = video?.takeIf { mediaType == MediaType.SERIES && ref == null && !playable.isTorrent &&
            playable.url == source.url && playable.headers.isEmpty() && !playable.communityJsTransport }
        val installation = groups?.let { installationFor(it, source, receipt.profile, episodeKey) }
        // Never downgrade an unbound modern mount to a label-only legacy record.
        if (groups != null && (video == null || installation == null)) {
            remove(prefix, digest(mediaType.id, mediaId))
            return
        }
        val saved = releaseHint(mediaId, mediaType, playable, source, ref, linkSavedAtMs, video, installation)
        if (receipt.account != owner() || receipt.profile != activeProfileId()) return
        if (saved == null) {
            remove(prefix, digest(mediaType.id, mediaId))
            return
        }
        val context = playable.playbackContext?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode &&
            it.videoId == playable.watchPartyVideoId && it.contentId == mediaId }
        val refEpisode = playable.mediaRef?.takeIf { it.isSeries && playable.playbackContext == null }
        val season = context?.season ?: refEpisode?.season
        val episode = context?.episode ?: refEpisode?.episode
        val torrent = if (ref != null && source.isTorrent && !playable.isTorrent && !playable.communityJsTransport &&
            !ref.isNativeFile && ref.url == playable.url && ref.episode?.let {
                it.season != season || it.episode != episode
            } != true) saved.torrentKeyFor(source) else null
        val edition = if (mediaType == MediaType.SERIES && installation != null && video != null &&
            season != null && episode != null)
            WatchedRelease.editionFields(source, season, episode)?.takeIf {
                !it.conflict && it.file.team != null && it.agreesWithYear(it.years.firstOrNull()?.first)
            } else null
        val format = edition?.formatFor(source.addon)?.copy(picture = StreamRanking.episodePicture(source.filename))
            ?: if (mediaType == MediaType.SERIES && installation != null && video != null && season != null && episode != null)
                when {
                    !source.isTorrent -> WatchedRelease.presentedName(source, season, episode)
                    torrent != null && ref != null && ref.episode != null && playable.providerIsCurrent() &&
                        !playable.viaStreamingServer && playable.headers.isEmpty() && playable.transportUrl == null &&
                        playable.audioUrl == null && playable.playbackContext?.owner?.profileId?.let { it != receipt.profile } != true &&
                        ref.owner.scope == (if (receipt.account == SIGNED_OUT_OWNER) DebridOwnerScope.SignedOutLocal
                            else DebridOwnerScope.Account(receipt.account)) ->
                        WatchedRelease.debridTeamName(source, season, episode)?.copy(service = ref.service.badgeName())
                    else -> null
                }?.let { name ->
                    val file = StreamRanking.mediaFileTags(source.filename.orEmpty())
                    UpNextFormat(digest(source.addon, name.series), null, name.country?.let { digest(name.series, it) },
                        name.service.takeIf { it.isNotEmpty() }?.let { digest(source.addon, it) },
                        file.height, file.grade, name.year, false, StreamRanking.episodePicture(source.filename),
                        rankingTeam = file.team?.let { digest(source.addon, name.series, name.country, it) })
                } else null
        val chosen = saved.chosenDialogue(dialogue)
        val rankingLanguage = chosen ?: playbackAudioLanguage(heardLanguage)
        val member = if (installation != null && mediaType == MediaType.SERIES && video != null &&
            season != null && episode != null && ref == null && !playable.isTorrent && !playable.communityJsTransport &&
            playable.headers.isEmpty() && (playable.url == source.url || source.isUsenet))
            episodeKeyFor(source, video, season, episode, saved.fileKey) else null
        val movie = if (mediaType == MediaType.MOVIE && installation != null && video != null &&
            ref == null && !playable.isTorrent && !playable.communityJsTransport && playable.headers.isEmpty() &&
            (playable.url == source.url || source.isUsenet)) saved.movieKeyFor(source) else null
        write(saved.copy(episodeMember = member, movieMember = movie, torrentMember = torrent,
            fileKey = saved.fileKey.takeUnless { ref != null && source.isTorrent && torrent == null },
            editionKey = edition?.teamKey(source.addon),
            format = format?.copy(rankingLanguage = rankingLanguage),
            dialogue = chosen), receipt)
        latestPosition = receipt
    }

    /** A load can fail before there is a history receipt. Match this mount in memory only. */
    fun directRetryHint(
        mediaId: String, mediaType: MediaType, playable: Playable, source: StreamSource,
        groups: List<StreamGroup>, profile: String,
    ): Record? {
        if (playable.privateSession != null || playable.isTrailer || playable.isLive || playable.isTorrent ||
            playable.providerRenewal != null || playable.playbackLease != null || playable.url != source.url ||
            playable.communityJsTransport || playable.headers.isNotEmpty() ||
            !source.isFeatureCandidate || source.isTorrent || source.infoHash != null || source.liveEvidence ||
            source.requestHeaders.isNotEmpty()) return null
        val video = playable.watchPartyVideoId?.takeIf { it.isNotBlank() } ?: return null
        val key = digest(video)
        val installation = installationFor(groups, source, profile, key.takeIf { mediaType == MediaType.SERIES }) ?: return null
        return releaseHint(mediaId, mediaType, playable, source, null, null, key, installation)
            ?.takeIf { it.fileKey != null && it.releaseKey != null }
    }

    private fun releaseHint(
        mediaId: String, mediaType: MediaType, playable: Playable, source: StreamSource,
        ref: DebridCoordinator.DebridPlaybackRef?, linkSavedAtMs: Long?, video: String?, installation: String?,
    ): Record? {
        val selector = source.url?.toHttpUrlOrNull()?.episodeQuery()
        if (selector != null && selector != EpisodeLinkQuery.Absent) {
            if (mediaType != MediaType.SERIES || selector == EpisodeLinkQuery.Invalid) return null
            val context = playable.playbackContext
            val episode = playable.mediaRef?.takeIf { it.isSeries }
            if (context != null) {
                if (context.videoId != playable.watchPartyVideoId || !selector.agreesWith(context)) return null
            } else if (!selector.agreesWith(episode?.season, episode?.episode)) return null
        }
        return reference(Record(
            mediaId = mediaId,
            mediaType = mediaType,
            title = playable.mediaRef?.title ?: playable.title,
            url = playable.url,
            positionMs = playable.startPositionMs,
            timestampMs = System.currentTimeMillis(),
            linkSavedAtMs = linkSavedAtMs,
            mediaRef = playable.mediaRef,
            source = source,
            debridService = ref?.service,
            infoHash = ref?.infoHash,
            torrentId = ref?.torrentId,
            fileId = ref?.fileId,
            fileIdx = ref?.fileIdx,
            releaseKey = releaseKeyFor(source),
            installation = installation,
            videoKey = video,
            fileKey = if (installation != null && video != null) fileKeyFor(source, video) else null,
        ))
    }

    fun saveProgress(mediaId: String, progressOwner: String, positionMs: Long, force: Boolean = false,
                     dialogue: String? = null, heardLanguage: String? = null): Unit = synchronized(lock) {
        val receipt = latestPosition ?: return
        if (progressOwner != receipt.mount || receipt.account != owner() || receipt.profile != activeProfileId()) return
        val now = System.currentTimeMillis()
        if (!force && now - lastWriteAtMs < WRITE_THROTTLE_MS) return
        if (receipt.mediaId != mediaId) return
        val current = load(mediaId, receipt.mediaType) ?: return
        if (receipt !== latestPosition) return
        val chosen = current.chosenDialogue(dialogue)
        val rank = chosen ?: playbackAudioLanguage(heardLanguage) ?: current.format?.rankingLanguage
        write(current.copy(positionMs = positionMs.coerceAtLeast(0L), timestampMs = now,
            format = current.format?.copy(rankingLanguage = rank),
            dialogue = chosen), receipt)
    }

    private fun write(record: Record, receipt: PositionReceipt) {
        val prefix = prefix(receipt.profile, receipt.account)
        val slot = digest(record.mediaType.id, record.mediaId)
        val value = encode(record).put(OWNER_FIELD, receipt.account).toString()
        if (receipt.account != owner() || receipt.profile != activeProfileId()) return
        val edit = prefs.edit().putString(prefix + slot, value).putString(prefix + LATEST, slot)
        val known = prefs.getStringSet(prefix + MEMBERS, emptySet()).orEmpty()
        if (slot !in known) edit.putStringSet(prefix + MEMBERS, known + slot)
        edit.apply()
        lastWriteAtMs = System.currentTimeMillis()
    }

    private fun remove(prefix: String, slot: String) {
        val edit = prefs.edit().remove(prefix + slot)
        edit.putStringSet(prefix + MEMBERS, prefs.getStringSet(prefix + MEMBERS, emptySet()).orEmpty() - slot)
        if (prefs.getString(prefix + LATEST, null) == slot) edit.remove(prefix + LATEST)
        edit.apply()
    }

    /** Only a complete native projection may retire a title. A just-presented file can precede
     * its first progress report. Never prune it from a filtered rail or an older snapshot. */
    fun observeMembership(viewer: ContinueWatchingOwner): ((List<MetaItem>) -> Unit)? {
        val account = owner() ?: return null
        val profile = activeProfileId()
        if (!viewer.usesEngineHistory || viewer.profileId != profile ||
            !viewer.principal.equals("account.$account", ignoreCase = true)) return null
        val receipt = latestPosition
        val prefix = prefix(profile, account)
        return { rows ->
            synchronized(lock) {
                if (account != owner() || profile != activeProfileId() || receipt !== latestPosition)
                    return@synchronized
                migrate(account, profile, prefix)
                val previous = prefs.getStringSet(prefix + MEMBERS, emptySet()).orEmpty()
                if (previous.isEmpty()) return@synchronized
                val current = rows.mapNotNullTo(mutableSetOf()) {
                    val slot = digest(it.type.id, it.id)
                    slot.takeIf { it in previous }
                }
                if (receipt != null && receipt.account == account && receipt.profile == profile) {
                    val active = digest(receipt.mediaType.id, receipt.mediaId)
                    if (active in current) receipt.published = true
                    if (!receipt.published && active in previous) current.add(active)
                }
                if (current != previous) {
                    val edit = prefs.edit().putStringSet(prefix + MEMBERS, current)
                    val latest = prefs.getString(prefix + LATEST, null)
                    for (slot in previous - current) {
                        if (!RELEASE_KEY.matches(slot)) continue
                        edit.remove(prefix + slot)
                        if (slot == latest) edit.remove(prefix + LATEST)
                    }
                    edit.apply()
                }
            }
        }
    }

    private fun reference(record: Record): Record? {
        if (hint(record.mediaId) == null) return null
        val row = record.source
        // A source id can itself be a signed URL. The digest is only for matching a single current
        // row, never playback. Do not retain any transient tokens, subtitle requests or server data.
        return record.copy(
            title = hint(record.title).orEmpty(),
            url = "",
            linkSavedAtMs = null,
            mediaRef = record.mediaRef?.let { it.copy(imdb = hint(it.imdb), title = hint(it.title)) },
            infoHash = hashHint(record.infoHash),
            source = StreamSource(
                id = record.releaseKey.orEmpty(),
                addon = hint(row.addon).orEmpty(),
                title = hint(row.title).orEmpty(),
                description = hint(row.description),
                quality = hint(row.quality),
                isTorrent = row.isTorrent,
                infoHash = hashHint(row.infoHash),
                fileIdx = row.fileIdx,
                usenetKnownHash = hashHint(row.usenetKnownHash),
                videoSize = row.videoSize?.takeIf { it > 0 && record.mediaType == MediaType.SERIES },
                bingeGroup = hint(row.bingeGroup),
            ),
        )
    }

    private fun encode(record: Record) = JSONObject().apply {
        put("mediaId", record.mediaId)
        put("mediaType", record.mediaType.id)
        put("title", record.title)
        record.installation?.let { put("installation", it) }
        record.videoKey?.let { put("videoKey", it) }
        record.fileKey?.let { put("fileKey", it) }
        record.episodeMember?.let { put("episodeMember", it) }
        record.movieMember?.let { put("movieMember", it) }
        record.torrentMember?.let { put("torrentMember", it) }
        record.editionKey?.let { put("editionKey", it) }
        record.format?.let { format ->
            put("format", JSONObject().apply {
                put("series", format.series)
                put("family", format.family)
                put("country", format.country)
                put("service", format.service)
                put("height", format.height)
                put("grade", format.grade)
                put("year", format.year)
                put("independent", format.independent)
                format.picture?.let { put("picture", it.name) }
                format.rankingTeam?.let { put("rankingTeam", it) }
                format.rankingLanguage?.let { put("rankingLanguage", it) }
            })
        }
        record.dialogue?.let { put("dialogue", it) }
        record.releaseKey?.let { put("releaseKey", it) }
        put("positionMs", record.positionMs)
        put("timestampMs", record.timestampMs)
        put("source", JSONObject().apply {
            put("id", record.source.id)
            put("addon", record.source.addon)
            put("title", record.source.title)
            record.source.description?.let { put("description", it) }
            record.source.quality?.let { put("quality", it) }
            put("isTorrent", record.source.isTorrent)
            record.source.infoHash?.let { put("infoHash", it) }
            record.source.fileIdx?.let { put("fileIdx", it) }
            record.source.usenetKnownHash?.let { put("usenetKnownHash", it) }
            record.source.bingeGroup?.let { put("bingeGroup", it) }
            record.source.videoSize?.let { put("videoSize", it) }
        })
        record.mediaRef?.let { media ->
            put("mediaRef", JSONObject().apply {
                put("isSeries", media.isSeries)
                media.imdb?.let { put("imdb", it) }
                media.tmdb?.let { put("tmdb", it) }
                media.season?.let { put("season", it) }
                media.episode?.let { put("episode", it) }
                media.title?.let { put("title", it) }
                media.year?.let { put("year", it) }
            })
        }
        record.debridService?.let { put("debridService", it.id) }
        record.infoHash?.let { put("debridInfoHash", it) }
        record.torrentId?.let { put("torrentId", it) }
        record.fileId?.let { put("fileId", it) }
        record.fileIdx?.let { put("debridFileIdx", it) }
    }

    private fun decode(json: JSONObject): Record? = runCatching {
        val sourceJson = json.getJSONObject("source")
        val mediaJson = json.optJSONObject("mediaRef")
        Record(
            mediaId = json.getString("mediaId"),
            mediaType = MediaType.entries.first { it.id == json.getString("mediaType") },
            title = json.getString("title"),
            url = json.optStringOrNull("url").orEmpty(),
            positionMs = json.optLong("positionMs"),
            timestampMs = json.optLong("timestampMs"),
            linkSavedAtMs = json.optLongOrNull("linkSavedAtMs"),
            mediaRef = mediaJson?.let {
                MediaRef(
                    isSeries = it.optBoolean("isSeries"),
                    imdb = it.optStringOrNull("imdb"),
                    tmdb = it.optIntOrNull("tmdb"),
                    season = it.optIntOrNull("season"),
                    episode = it.optIntOrNull("episode"),
                    title = it.optStringOrNull("title"),
                    year = it.optIntOrNull("year"),
                )
            },
            source = StreamSource(
                id = sourceJson.getString("id"),
                addon = sourceJson.getString("addon"),
                title = sourceJson.getString("title"),
                description = sourceJson.optStringOrNull("description"),
                quality = sourceJson.optStringOrNull("quality"),
                isTorrent = sourceJson.optBoolean("isTorrent"),
                url = sourceJson.optStringOrNull("url"),
                infoHash = sourceJson.optStringOrNull("infoHash"),
                fileIdx = sourceJson.optIntOrNull("fileIdx"),
                nzbUrl = sourceJson.optStringOrNull("nzbUrl"),
                usenetKnownHash = sourceJson.optStringOrNull("usenetKnownHash"),
                fileMustInclude = sourceJson.optStringOrNull("fileMustInclude"),
                bingeGroup = sourceJson.optStringOrNull("bingeGroup"),
                videoSize = sourceJson.optLongOrNull("videoSize"),
            ),
            debridService = json.optStringOrNull("debridService")?.let { id ->
                DebridService.entries.firstOrNull { it.id == id }
            },
            infoHash = json.optStringOrNull("debridInfoHash"),
            torrentId = json.optIntOrNull("torrentId"),
            fileId = json.optIntOrNull("fileId"),
            fileIdx = json.optIntOrNull("debridFileIdx"),
            releaseKey = json.optStringOrNull("releaseKey")?.takeIf { RELEASE_KEY.matches(it) },
            installation = json.digestOrNull("installation"),
            videoKey = json.digestOrNull("videoKey"),
            fileKey = json.digestOrNull("fileKey"),
            episodeMember = json.digestOrNull("episodeMember"),
            movieMember = json.digestOrNull("movieMember"),
            torrentMember = json.digestOrNull("torrentMember"),
            editionKey = json.digestOrNull("editionKey"),
            format = json.optJSONObject("format")?.let {
                UpNextFormat(requireNotNull(it.digestOrNull("series")), it.digestOrNull("family"),
                    it.digestOrNull("country"), it.digestOrNull("service"), it.optIntOrNull("height"),
                    it.optIntOrNull("grade"), it.optIntOrNull("year"), it.optBoolean("independent"),
                    StreamRanking.EpisodePicture.entries.firstOrNull { mode -> mode.name == it.optStringOrNull("picture") },
                    it.digestOrNull("rankingTeam"), playbackAudioLanguage(it.optStringOrNull("rankingLanguage")))
            },
            dialogue = playbackAudioLanguage(json.optStringOrNull("dialogue")),
        ).let { saved ->
            if (saved.releaseKey == null && !json.has("releaseKey")) saved.copy(releaseKey = releaseKeyFor(saved.source))
            else saved
        }
    }.getOrNull()

    private fun JSONObject.digestOrNull(name: String): String? =
        if (has(name)) getString(name).also { require(RELEASE_KEY.matches(it)) } else null

    private fun JSONObject.optStringOrNull(name: String): String? =
        if (has(name) && !isNull(name)) optString(name).takeIf { it.isNotEmpty() } else null

    private fun JSONObject.optIntOrNull(name: String): Int? = if (has(name) && !isNull(name)) optInt(name) else null
    private fun JSONObject.optLongOrNull(name: String): Long? = if (has(name) && !isNull(name)) optLong(name) else null

    // An episode and its replacement can share a title, URL and profile, even across detail screens.
    // Only the last player that showed it may update its position. The receipt never goes to disk.
    private class PositionReceipt(val account: String, val profile: String, val mount: String,
        val mediaType: MediaType, val mediaId: String) {
        var published = false
    }

    companion object {
        private val lock = Any()
        private const val LATEST = "latest"
        private const val MEMBERS = "members"
        private fun profilePrefix(profile: String) = KEY_PREFIX + "v2." + digest(profile) + "."
        private fun prefix(profile: String, account: String) = profilePrefix(profile) + digest(account) + "."
        private val REQUEST = Regex("""(?i)://|%3a%2f|(?:bearer|basic)\s+|(?:token|auth(?:orization)?|key|cookie|signature|password|credential)\s*[:=]""")
        private val HASH = Regex("""(?i)[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}""")
        private val RELEASE_KEY = Regex("[a-f0-9]{64}")

        private fun hint(raw: String?) = raw?.takeIf { it.length <= 2048 && !REQUEST.containsMatchIn(it) }
        private fun hashHint(raw: String?) = raw?.takeIf { HASH.matches(it) }

        // Detail's cache badge changes the ranking cache key, never the underlying file identity.
        internal const val CACHED_ID_SUFFIX = "\u0000cached"

        /** Match the same physical evidence as the prepared-episode path, under the current installation. */
        private fun releaseKeyFor(row: StreamSource): String? {
            if (row.isMediaServer || row.vortxProvider != null || !row.isFeatureCandidate ||
                row.url?.startsWith("file:", ignoreCase = true) == true ||
                row.url.isNullOrBlank() && row.infoHash.isNullOrBlank() && row.nzbUrl.isNullOrBlank()) return null
            val id = if (row.infoHash != null) row.id.removeSuffix(CACHED_ID_SUFFIX) else row.id
            val evidence = listOf(id, row.addon, row.url, row.infoHash, row.fileIdx?.toString(), row.nzbUrl,
                row.usenetKnownHash, row.fileMustInclude, row.isTorrent.toString())
            return digest(*evidence.toTypedArray())
        }

        private fun digest(vararg fields: String?): String {
            val framed = fields.joinToString("") { value -> value?.let { "${it.length}:$it" } ?: "-:" }
            return MessageDigest.getInstance("SHA-256").digest(framed.toByteArray(Charsets.UTF_8)).toHexString()
        }

        fun installationKey(origin: com.vortx.android.sources.SourcePinOrigin?, profile: String): String? =
            origin?.token(profile)?.let { digest(it) }

        fun installationKey(group: StreamGroup, profile: String): String? =
            installationKey(group.pinOrigin, profile)?.takeIf { group.base.isNotBlank() }

        private fun UpNextEdition.teamKey(addon: String): String? =
            file.team?.let { digest(addon, series, country, it) }

        private fun UpNextEdition.formatFor(addon: String) = UpNextFormat(
            digest(addon, series), family?.let { digest(addon, it) }, country?.let { digest(series, it) },
            service.takeUnless { it == StreamRanking.ServiceProvider.UNKNOWN }
                ?.let { digest(addon, it.name) }, file.height, file.grade, years.firstOrNull()?.first, independent,
        )

        private fun installationFor(groups: List<StreamGroup>, source: StreamSource, profile: String,
                                    presentedEpisode: String? = null): String? {
            val instance = source.sourceInstallation ?: return null
            val token = source.nativePlaybackToken?.takeIf { it.isNotBlank() } ?: return null
            val group = groups.singleOrNull { g ->
                g.streams.any { it.sourceInstallation === instance && it.nativePlaybackToken == token }
            } ?: return null
            if (group.streams.count { it.nativePlaybackToken == token } != 1) {
                // The repository can give equal rows the same token. Keep a presented
                // episode's receipt only if that token still has one direct file.
                val link = source.url ?: return null
                if (presentedEpisode == null || source.isTorrent || source.infoHash != null || source !in group.streams ||
                    fileKeyFor(source, presentedEpisode) == null ||
                    groups.any { it !== group && it.streams.any { row -> row.url == link } } ||
                    group.streams.any { (it.nativePlaybackToken == token || it.url == link) && !sameEpisodeCopy(source, it) })
                    return null
            }
            val key = installationKey(group, profile) ?: return null
            return key.takeIf { groups.count { installationKey(it, profile) == key } == 1 }
        }

        internal fun sameEpisodeCopy(source: StreamSource, row: StreamSource): Boolean =
            source.isFeatureCandidate && !source.liveEvidence && source.requestHeaders.isEmpty() &&
                !row.nativePlaybackToken.isNullOrBlank() && row.copy(
                    id = source.id, nativePlaybackToken = source.nativePlaybackToken, notWebReady = source.notWebReady,
                    title = row.title.withSavedCount(source.title),
                    description = row.description?.withSavedCount(source.description),
                ) == source

        // A lone S is also used for season. Never fold a single digit, a padded season,
        // a following episode field or a measured size into a changing count.
        private val seeders = Regex(
            """(?i)(?<!\S)(?:[👤👥🌱]\uFE0F?|seed(?:er)?s?(?:[ \t]*[:=]|[ \t]+)|s:[ \t]*(?=[1-9][0-9]))[ \t]*""" +
                """([0-9]{1,3}(?:[,.][0-9]{3}){1,2}|[0-9]{1,8}(?:[.,][0-9]{1,2})?k|[0-9]{1,8})""" +
                """(?=\s|$|[|•·])(?![ \t]*(?:[kmgt]i?b\b|e(?:p(?:isode)?)?[ ._:=0-9-]))""",
        )
        private fun String.withSavedCount(saved: String?): String {
            if (saved == null || this == saved || length > 2048) return this
            val count = seeders.find(this)?.groups?.get(1) ?: return this
            val before = seeders.find(saved)?.groups?.get(1) ?: return this
            return if (replaceRange(count.range, before.value) == saved) saved else this
        }

        private val cacheBadgePrefix = Regex("""(?i)^\s*\[(?:[a-z]{2}|putio)\s*[+⚡]\uFE0F?]\s*""")
        private val DELIVERY_ID = Regex("""[A-Za-z0-9_-]+""")
        private val delivery = Regex("""token|auth|sig|signature|policy|key-pair-id|expires|expire|expiry|exp|e|x-(?:amz|goog)-(?:algorithm|credential|date|expires|signedheaders|signature|security-token)""")

        private fun fileSelectors(link: HttpUrl, legacySelectors: Boolean = false): String? {
            // Short and long episode fields name the same file. Only a timestamp e may rotate.
            val episode = when (val query = link.episodeQuery()) {
                EpisodeLinkQuery.Invalid -> return null
                EpisodeLinkQuery.Absent -> ""
                is EpisodeLinkQuery.Numbered -> if (legacySelectors) "" else
                    digest("season", query.season.toString()) + digest("episode", query.episode.toString())
            }
            return episode + (0 until link.querySize).filterNot { i ->
                val key = link.queryParameterName(i).lowercase()
                delivery.matches(key) || episode.isNotEmpty() && EpisodeLinkQuery.isCoordinate(key)
            }.joinToString("") { i -> digest(link.queryParameterName(i), link.queryParameterValue(i)) }
        }

        private val movieExtra = Regex(
            """(?i)(?<![\p{L}\p{N}])(?:clips?|extras?|bonus|teasers?|deleted[ ._-]+scenes?|behind[ ._-]+the[ ._-]+scenes)\d*(?![\p{L}\p{N}])""")
        private val movieYear = Regex("""(?<![\p{L}\p{N}])(?:19|20)\d{2}(?![\p{L}\p{N}])""")

        private fun DebridService.badgeName() = if (this == DebridService.TOR_BOX) "TORBOX" else name

        // The exact configured add-on, video and saved service own this comparison. The current
        // row still needs a live provider lookup. A torrent identifier alone never chooses a file.
        private fun Record.torrentKeyFor(row: StreamSource): String? {
            val service = debridService ?: return null
            val hash = source.torrentRouteHash() ?: return null
            if (hash.all { it == '0' } || !hash.equals(infoHash, true) || hash != row.torrentRouteHash() ||
                installation == null || videoKey == null || releaseKey == null || source.addon.isBlank() ||
                row.addon != source.addon || row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() ||
                !row.isFeatureCandidate || row.liveEvidence || row.communityJsTransport || row.vortxProvider != null ||
                row.requestHeaders.isNotEmpty() || row.ytId != null || row.nzbUrl != null || row.nzbUrls.isNotEmpty() ||
                row.usenetServers.isNotEmpty() || row.usenetKnownHash != null || row.fileMustInclude != null ||
                row.indexedTorrentEvidence != row.fileIdx || source.fileIdx != fileIdx ||
                fileIdx != null && row.fileIdx != null && fileIdx != row.fileIdx ||
                (row.videoSize ?: 1) <= 0 || source.videoSize != null && source.videoSize != row.videoSize ||
                StreamRanking.reportsCacheMiss(row)) return null
            val file = row.filename
            if ((fileIdx == null || row.fileIdx == null) && file == null) return null
            if (file != null && (file.isBlank() || file != file.trim() || file.any { it in "/\\?#%" || it.isISOControl() } ||
                file.substringAfterLast('.', "").lowercase().let { it !in mediaExtensions || it == "m3u8" || it == "mpd" }))
                return null
            val season = mediaRef?.season
            val episode = mediaRef?.episode
            when (mediaType) {
                MediaType.MOVIE -> if (mediaRef?.isSeries == true || season != null || episode != null ||
                    !sameVideo(mediaId)) return null
                MediaType.SERIES -> if (mediaRef?.isSeries != true || season == null || episode == null ||
                    season < 0 || episode <= 0) return null
                else -> return null
            }
            val provider = service.badgeName()
            for (claim in listOf(source, row)) {
                val badge = WatchedRelease.aliasService(claim) ?: return null
                if (badge.isNotEmpty() && badge != provider) return null
            }
            val before = StreamRanking.knownResolution(source)
            val after = StreamRanking.knownResolution(row)
            if (before != null && after != null && before != after) return null
            // Some indexed rows repeat their name only in the description. An unchanged
            // line can coexist with the verified index, never replace a missing one.
            fun names(item: StreamSource) = listOfNotNull(item.title, item.description, item.quality)
                .flatMap { it.lines() }.map { it.trim() }.filter {
                    it.substringAfterLast('.', "").lowercase() in mediaExtensions
                }.distinct()
            if (file == null) {
                val displayed = names(row)
                if (displayed.size > 1 || displayed != names(source)) return null
            }
            for (label in listOfNotNull(file, row.title, row.description, row.quality)) {
                for (line in label.lineSequence()) {
                    if (!episodeLabelAgrees(line, season, episode) || episodeExtra.containsMatchIn(line) ||
                        movieExtra.containsMatchIn(line)) return null
                    if (file != null) {
                        val rest = line.replace(file, "").trim()
                        if (rest.substringAfterLast('.', "").lowercase() in mediaExtensions) return null
                    }
                }
            }
            // The two explicit indices above cannot disagree. If either side lacks one, the
            // same nonempty filename must be reproduced byte for byte by the digest instead.
            return digest("debrid-member-v1", mediaType.id, mediaId, videoKey, season?.toString(), episode?.toString(),
                installation, service.id, hash, row.addon, row.bingeGroup, file, row.videoHash, row.videoSize?.toString())
        }

        // Exact, previously presented feature only. Keep the new evidence as a single digest.
        private fun Record.movieKeyFor(row: StreamSource): String? {
            if (mediaType != MediaType.MOVIE || mediaRef?.isSeries == true || mediaRef?.season != null ||
                mediaRef?.episode != null || videoKey == null || !sameVideo(mediaId) || !row.isFeatureCandidate ||
                row.liveEvidence || row.isMediaServer || row.vortxProvider != null || row.communityJsTransport ||
                row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() || row.isTorrent ||
                row.infoHash != null || row.fileIdx != null || row.fileMustInclude != null || row.ytId != null ||
                row.externalUrl != null || row.requestHeaders.isNotEmpty() || row.usenetServers.isNotEmpty() ||
                !row.isUsenet && (row.url == null || row.usenetUrls.isNotEmpty()) || (row.videoSize ?: 1L) <= 0) return null
            val file = row.filename ?: return null
            val extension = file.substringAfterLast('.', "").lowercase()
            if (extension !in mediaExtensions || extension == "m3u8" || extension == "mpd" ||
                file.any { it in "/\\?#%" || it.isISOControl() }) return null
            val name = SourceTitleMatch.normalized(title).takeIf { it.isNotEmpty() } ?: return null
            val stem = SourceTitleMatch.normalized(file.substringBeforeLast('.'))
            if (!stem.startsWith("$name ")) return null
            val year = stem.removePrefix("$name ").substringBefore(' ').takeIf { movieYear.matches(it) } ?: return null
            if (mediaRef?.year?.let { it != year.toInt() } == true) return null
            val height = StreamRanking.mediaFileTags(file).height
            fun contradicts(label: String): Boolean {
                if (!episodeLabelAgrees(label, null, null) || episodeExtra.containsMatchIn(label) ||
                    movieExtra.containsMatchIn(label)) return true
                val rest = seeders.replace(label.replace(file, ""), "")
                return rest.substringAfterLast('.', "").lowercase() in mediaExtensions ||
                    movieYear.findAll(rest).any { claim ->
                        val prefix = SourceTitleMatch.normalized(rest.take(claim.range.first))
                        claim.value != year || prefix.isNotEmpty() && prefix != "year" &&
                            prefix != name && !prefix.endsWith(" $name")
                    } ||
                    height != null && StreamRanking.mediaFileTags(rest).height?.let { it < height } == true
            }
            if (listOfNotNull(file, row.title, row.description, row.quality).any { field ->
                    field.lineSequence().any { contradicts(it.trim()) }
                }) return null
            val service = WatchedRelease.aliasService(row) ?: return null
            val previous = WatchedRelease.aliasService(source) ?: return null
            if (service.isNotEmpty() && previous.isNotEmpty() && service != previous) return null
            val routes = (listOfNotNull(row.url) + row.usenetUrls).map { url ->
                val link = WatchedRelease.episodeDelivery(url) ?: return null
                if (!link.episodeLinkAgrees(season = null, episode = null) || link.pathSegments.any { part ->
                        part.any { it in "/\\?#%" || it.isISOControl() } || contradicts(part)
                    } || (0 until link.querySize).any { i ->
                        val value = link.queryParameterValue(i).orEmpty()
                        "://" in value || link.queryParameterName(i).lowercase() in namedFileFields && value != file
                    }) return null
                val named = !row.isUsenet && link.pathSegments.lastOrNull() == file
                val segments = link.pathSegments.filterNot { DELIVERY_ID.matches(it) }
                digest(link.host.takeUnless { named }, fileSelectors(link) ?: return null, *segments.toTypedArray())
            }
            fun key(provider: String) = digest("movie-member-v1", videoKey, name, year, file, row.addon, row.bingeGroup,
                row.videoHash, row.videoSize?.toString(), row.usenetKnownHash, row.isUsenet.toString(),
                StreamRanking.knownResolution(row)?.toString(), provider, *routes.sorted().toTypedArray())
            val presented = key(service.ifEmpty { previous })
            // A newly printed badge cannot replace a different service inferred from the original URL.
            return if (movieMember != null && previous.isEmpty() && presented != movieMember) key("") else presented
        }

        // Bind only a file the viewer actually played. A fresh URL is usable
        // through the current listing, never persisted or replayed from here.
        private fun episodeKeyFor(row: StreamSource, video: String, season: Int, number: Int, fileKey: String?): String? {
            if (row.requestHeaders.isNotEmpty() || row.externalUrl != null || row.ytId != null || row.infoHash != null ||
                row.fileIdx != null || row.fileMustInclude != null || row.usenetServers.isNotEmpty() ||
                !row.isUsenet && row.usenetUrls.isNotEmpty() || (row.videoSize ?: 1) <= 0) return null
            val member = WatchedRelease.presentedName(row, season, number) ?: return null
            val routes = (listOfNotNull(row.url) + row.usenetUrls).map { url ->
                val link = WatchedRelease.episodeDelivery(url) ?: return null
                // Only an independently named direct media path may move CDN.
                // An opaque or NZB endpoint stays on its installed host.
                val named = !row.isUsenet && link.pathSegments.lastOrNull() == row.filename
                val segments = link.pathSegments.filterNot { DELIVERY_ID.matches(it) }
                digest(link.host.takeUnless { named }, fileSelectors(link) ?: return null, *segments.toTypedArray())
            }
            return digest("episode-member-v1", video, season.toString(), number.toString(), fileKey, row.addon,
                row.filename, row.bingeGroup, row.videoHash, row.usenetKnownHash, row.isUsenet.toString(),
                member.service, *routes.sorted().toTypedArray())
        }

        /** Reuse the strict video hash + size, declared torrent member, or release filename + size
         * proof. Non-delivery query selectors, provider, edition and member must also remain equal. */
        private fun fileKeyFor(row: StreamSource, video: String, legacySelectors: Boolean = false): String? {
            val target = Base64.getUrlEncoder().withoutPadding().encodeToString(
                MessageDigest.getInstance("SHA-256").digest(video.toByteArray()))
            val file = row.partyMatch(target) ?: return null
            val link = row.url?.toHttpUrlOrNull()
            if (link?.fragment != null) return null
            // A named media path is a file claim too. Only opaque delivery IDs may rotate.
            val namedPath = link?.pathSegments?.filterNot { DELIVERY_ID.matches(it) }?.joinToString("/") { digest(it) }
            val selectors = link?.let { fileSelectors(it, legacySelectors) ?: return null }
            return digest(file, row.addon, row.title, row.description, row.quality, row.bingeGroup, row.filename,
                row.infoHash?.lowercase(), row.fileIdx?.toString(), row.fileMustInclude, row.isTorrent.toString(),
                link?.host, link?.port?.toString(), namedPath, selectors)
        }

        @Volatile private var latestPosition: PositionReceipt? = null

        private const val KEY_PREFIX = "stremiox.profiles.lastStream."
        private const val WRITE_THROTTLE_MS = 15_000L

        private const val OWNER_FIELD = "owner"
        private const val SIGNED_OUT_OWNER = "signed-out"

        /** The confirmed owner, or null before the session manager confirms one and while it cannot tell. */
        @Volatile private var activeOwner: String? = null

        /**
         * VortXSyncManager is the sole source of account ownership, as for the other account stores. A null
         * account is the signed-out device only when [confirmed]: the saved session was read and holds none.
         */
        fun activateAccount(accountId: String?, confirmed: Boolean = true) = synchronized(lock) {
            val owner = if (confirmed) accountId?.takeIf { it.isNotBlank() } ?: SIGNED_OUT_OWNER else null
            if (owner != activeOwner) latestPosition = null
            activeOwner = owner
        }

        /** The saved session cannot be read: nobody's record is read or written until an owner is confirmed. */
        fun ownerUnknown() = synchronized(lock) {
            latestPosition = null
            activeOwner = null
        }

        private fun owner(): String? = activeOwner

        /**
         * The confirmed owner, for the other per-profile device memories kept behind this same fence (the
         * per-series subtitle choices, [com.vortx.android.sources.SeriesSubtitleMemory]): null before the session
         * manager confirms one and while it cannot tell.
         */
        internal fun confirmedOwner(): String? = activeOwner

        /** A new process, as far as ownership goes. */
        internal fun resetOwnerForTest() {
            ownerUnknown()
        }

        /** A removed profile's saved source goes with the profile. */
        fun forget(prefs: SharedPreferences, profileId: String) = synchronized(lock) {
            if (latestPosition?.profile == profileId) latestPosition = null
            val edit = prefs.edit().remove("$KEY_PREFIX$profileId")
            val prefix = profilePrefix(profileId)
            prefs.all.keys.filter { it.startsWith(prefix) }.forEach { edit.remove(it) }
            edit.apply()
        }
    }
}
