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
import com.vortx.android.engine.EpisodeAudioText
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.directPlaybackUrl
import com.vortx.android.engine.WatchedRelease.Companion.UpNextEdition
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.warm.EpisodeLinkQuery
import com.vortx.android.player.warm.episodeExtra
import com.vortx.android.player.warm.episodeLabelAgrees
import com.vortx.android.player.warm.episodeLinkAgrees
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.episodeRouteLabel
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

    /** Hints for ordering new offers after the last file leaves a complete listing.
     * As with the member proof, never save a link, release name or request parameters. */
    data class CardFormat(val team: String?, val height: Int, val grade: Int?, val cut: String, val selectors: String)
    data class CardRank(val release: Int, val format: Int = 0)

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
        val movieAddress: String? = null,
        val movieContainer: String? = null,
        val episodeContainer: String? = null,
        val copyFamily: String? = null,
        val copyName: String? = null,
        val cardFormat: CardFormat? = null,
        val nextCount: String? = null,
        val countTeam: String? = null,
        val countMember: String? = null,
        val countVideo: String? = null,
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

        // Ranking the next episode may use another already cached delivery of
        // this release. This never changes a saved service or authorizes a transfer.
        internal fun cachedAlternative(row: StreamSource): Boolean {
            val prior = format?.service ?: return false
            if (source.isTorrent || row.isTorrent || !StreamRanking.hasCachedBadge(row)) return false
            val named = WatchedRelease.aliasService(row)?.takeIf { it.isNotBlank() } ?: return false
            return digest(source.addon, named) != prior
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
        internal fun teamMatch(row: StreamSource, groups: List<StreamGroup>, profile: String, season: Int, episode: Int,
                               ranking: Boolean = false): Boolean? {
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
            if (name == null || (!allowsAlias(row) && !(ranking && cachedAlternative(row))) ||
                rememberedSeries(name.series, name.country, name.year?.let { it..it }) != true)
                return null
            val file = StreamRanking.mediaFileTags(row.filename ?: return null)
            return file.team != null && digest(row.addon, name.series, name.country, file.team) == team &&
                (format.height == null || format.height == file.height) && (format.grade == null || format.grade == file.grade)
        }

        // Ordering across providers has no authority to reopen a file or carry a service.
        // Compare the witnessed team's digest in its original namespace, independently of height.
        internal fun fallbackTeam(name: WatchedRelease.Companion.PresentedName, row: StreamSource): Boolean {
            val team = editionKey ?: format?.rankingTeam ?: return false
            val file = StreamRanking.mediaFileTags(row.filename ?: return false)
            return file.team != null && format?.grade == file.grade &&
                digest(source.addon, name.series, name.country, file.team) == team
        }

        fun upNextMatch(
            row: StreamSource, groups: List<StreamGroup>, profile: String, season: Int, episode: Int,
            seasonYear: Int? = null, ranking: Boolean = false,
        ): UpNextMatch {
            if (editionKey == null || format == null || installation == null ||
                installation != installationFor(groups, row, profile)) return UpNextMatch.OTHER
            val next = WatchedRelease.editionFields(row, season, episode) ?: return UpNextMatch.OTHER
            if (next.conflict) return UpNextMatch.CONFLICT
            val candidate = next.formatFor(row.addon)
            if (candidate.series != format.series) return UpNextMatch.OTHER
            if (candidate.service != null && format.service != null && candidate.service != format.service &&
                !(ranking && cachedAlternative(row)) ||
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

        // Store neither the filename nor the URL. Advance the number at save
        // time and bind it to the actual installation, folder, team and format.
        internal fun countKey(row: StreamSource, next: Episode? = null, resume: Boolean = false): String? {
            val ref = mediaRef?.takeIf { it.isSeries && mediaType == MediaType.SERIES } ?: return null
            val season = ref.season ?: return null
            val episode = ref.episode ?: return null
            if (season < 1 || episode <= 0 || installation == null || videoKey == null || source.addon != row.addon ||
                source.bingeGroup != row.bingeGroup || debridService != null || source.isTorrent) return null
            val count = WatchedRelease.installedCount(row, ref.title ?: return null,
                next?.season ?: season, next?.episode ?: episode) ?: return null
            val compact = count.compactFor(next?.season ?: season, next?.episode ?: episode)
            val presented = resume && count.number == episode && (count.season ?: 1) == season &&
                count.title.isNotEmpty() && !WatchedRelease.aliasService(row).isNullOrEmpty()
            if (next == null && !compact && !presented && (season == 1 || (count.season == null || count.season == 1 ||
                count.season == season) && count.number < episode + 10)) return null
            val url = row.url?.toHttpUrlOrNull() ?: return null
            val tags = StreamRanking.episodeFile(row)
            val number = if (compact) "compact" else (count.number + if (next == null) 1 else 0).toString()
            val service = WatchedRelease.aliasService(row) ?: return null
            val route = WatchedRelease.countRoute(row)
            val legacy = next == null && nextCount != null && countMember == null && (route != null || service.isEmpty())
            // A named delivery can move between servers for the same service. Keep
            // opaque paths and older pack receipts bound to their original folder.
            val named = route == null && url.pathSegments.last() == row.filename
            val host = when {
                legacy -> url.host
                named && service.isNotEmpty() -> "named"
                else -> route?.host ?: url.host
            }
            val folder = when {
                legacy -> url.encodedPath.substringBeforeLast('/')
                named -> ""
                route?.host == "torrentio.strem.fun" -> row.bingeGroup
                else -> route?.folder ?: url.encodedPath.substringBeforeLast('/')
            }
            return digest("episode-count-v1", installation, videoKey, row.addon, row.bingeGroup, count.title,
                count.credit, count.season?.toString(), number, host, folder,
                tags.height?.toString(), tags.grade?.toString(), tags.team, service)
        }

        internal fun matchesCountTeam(row: StreamSource) = countTeam != null &&
            WatchedRelease.endingTeam(row.filename)?.let { digest(it) } == countTeam

        internal fun followsCount(row: StreamSource, next: Episode) = nextCount != null && episodeMember != null &&
            countKey(row, next) == nextCount && (countMember == null || countMember != countMemberFor(row)) &&
            (countVideo == null || countVideo != countVideoFor(row))

        // A fresh, complete listing may change its age, headings, badge or CDN.
        // This evidence is for a new Continue Watching press, never a link repair.
        internal fun samePresentedMember(row: StreamSource) = samePresentedMember(row, duplicateBadge = false)

        internal fun samePresentedMember(row: StreamSource, duplicateBadge: Boolean): Boolean {
            val ref = mediaRef?.takeIf { mediaType == MediaType.SERIES && it.isSeries } ?: return false
            val video = videoKey ?: return false
            if (installation == null || debridService != null || source.isTorrent || source.infoHash != null ||
                source.addon != row.addon || !duplicateBadge && WatchedRelease.cacheRank(row) > WatchedRelease.cacheRank(source)) return false
            val before = StreamRanking.episodeSizeBytes(source)
            val after = StreamRanking.episodeSizeBytes(row)
            if (before != null && after != null && kotlin.math.abs(before - after) > before / 50) return false
            if (nextCount != null) {
                val count = countKey(row) ?: return false
                // Older named receipts included an expiring folder. The independent
                // episode digest below must still reproduce the exact file.
                if (count != nextCount && (episodeMember == null || WatchedRelease.aliasService(row).isNullOrEmpty() ||
                        countMember != null && WatchedRelease.countRoute(row)?.host != "torrentio.strem.fun" ||
                        row.url?.toHttpUrlOrNull()?.pathSegments?.last() != row.filename))
                    return false
                if (countMember != null && countMember != countMemberFor(row) &&
                    WatchedRelease.countRoute(row)?.host != "download.real-debrid.com") return false
            }
            val key = episodeKeyFor(row, video, ref.season ?: return false, ref.episode ?: return false, duplicateBadge) ?: return false
            if (episodeMember != null) return key == episodeMember
            // Older installs saved the full row digest. Replay it with the stored
            // labels only when the service and all other file evidence still agree.
            return fileKey != null && WatchedRelease.aliasService(source) == WatchedRelease.aliasService(row) &&
                fileKey == fileKeyFor(row.copy(title = source.title, description = source.description,
                    quality = source.quality), video)
        }

        // Compare a freshly listed direct file, never a playback credential. Member
        // digests retain the original add-on as their namespace. The new installation
        // must prove its own authority at selection and again at player handoff.
        internal fun sameDirectMember(row: StreamSource): Boolean {
            if (installation == null || source.addon.isBlank() || debridService != null || source.isTorrent ||
                source.infoHash != null || row.url?.startsWith("https://") != true || !row.isFeatureCandidate ||
                row.liveEvidence || row.communityJsTransport || row.vortxProvider != null || row.isMediaServer ||
                row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() || row.isTorrent ||
                StreamRanking.reportsCacheMiss(row) || !allowsAlias(row)) return false
            if (row.directPlaybackUrl("") != row.url) return false
            val size = StreamRanking.episodeSizeBytes(source)?.takeIf { it >= 1024 } ?: return false
            if (StreamRanking.episodeSizeBytes(row) != size) return false
            if (hasMovieEvidence && movieMember != null)
                return movieMember == movieKeyFor(row, legacy = movieAddress == null)
            val ref = mediaRef?.takeIf { mediaType == MediaType.SERIES && it.isSeries } ?: return false
            if (nextCount != null || episodeMember == null || WatchedRelease.cacheRank(row) > WatchedRelease.cacheRank(source)) return false
            return episodeMember == episodeKeyFor(row, videoKey ?: return false, ref.season ?: return false,
                ref.episode ?: return false)
        }

        // Enrich only the redacted, in-memory hint for the file the player presented.
        // A family can order current rows, never supply an address or a transfer.
        internal fun presentedMovieHint(row: StreamSource): Record? {
            if (!hasMovieEvidence || !matches(row) || !sameFile(row)) return null
            val member = movieKeyFor(row) ?: return null
            val family = copyFamilyFor(row, playing = true)
            val format = cardFormatFor(row)
            if (family == null && format == null) return null
            return copy(movieMember = member, copyFamily = family, copyName = digest(row.filename),
                cardFormat = format, source = source.copy(videoSize = row.videoSize))
        }

        internal fun playingMovieRank(failed: StreamSource, row: StreamSource, title: String, kids: Boolean): Int? {
            directCopyRank(row, playing = true)?.takeIf { it > 0 }?.let { return it }
            // Other encodes can use a different codec or audio layout. Require both
            // offers to identify the same title, release year and cut explicitly.
            val name = SourceTitleMatch.normalized(title)
            if (name.isBlank() || failed.bingeGroup.isNullOrBlank()) return null
            fun year(file: String?): Int? {
                val stem = SourceTitleMatch.normalized(file ?: return null)
                if (!stem.startsWith("$name ")) return null
                return stem.removePrefix("$name ").substringBefore(' ').takeIf { movieYear.matches(it) }?.toInt()
            }
            val date = year(failed.filename) ?: return null
            if (year(row.filename) != date || mediaRef?.year?.let { it != date } == true) return null
            return relistedCopyRank(row, true, kids, title, date)?.release?.takeIf { it in 1..2 }
        }

        internal fun relistedCopyRank(row: StreamSource, sameInstallation: Boolean, kids: Boolean,
                                      catalogue: String, year: Int?): CardRank? {
            if (!sameInstallation) {
                if (kids) return null
                // Each aggregator names its own groups, even when the actual file is identical.
                if (sameDirectMember(if (hasMovieEvidence) row.copy(bingeGroup = source.bingeGroup) else row))
                    return CardRank(0)
            } else if (source.addon != row.addon || source.bingeGroup?.copyGroup() != row.bingeGroup?.copyGroup()) {
                return null
            }
            val before = cardFormat
            if (before == null || copyName == null) {
                return if (sameInstallation && !kids) directCopyRank(row)?.let { CardRank(it) } else null
            }
            val file = row.filename ?: return null
            if (copyName == digest(file))
                return if (sameInstallation && directCopyRank(row) == 0) CardRank(0) else null
            if (!row.isFeatureCandidate || row.liveEvidence || row.communityJsTransport || row.vortxProvider != null ||
                row.isMediaServer || row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() ||
                StreamRanking.reportsCacheMiss(row) || StreamRanking.junkClass(file.lowercase()) != null ||
                commentaryTrack.containsMatchIn(file) ||
                episodeExtra.containsMatchIn(file) || movieExtra.containsMatchIn(file)) return null
            val size = source.videoSize
            val bytes = row.videoSize
            if (size != null && size < 1024 || bytes != null && bytes < 1024 ||
                size != null && bytes != null && (bytes < size / 2 || bytes - size > size)) return null
            val next = cardFormatFor(row) ?: return null
            val team = before.team != null && before.team == next.team
            if (kids && !team || next.height < before.height || before.selectors != next.selectors) return null
            val service = WatchedRelease.aliasService(row) ?: return null
            val previous = WatchedRelease.aliasService(source) ?: return null
            if (service.isNotEmpty() && previous.isNotEmpty() && previous != service && !StreamRanking.hasCachedBadge(row))
                return null
            // A different container is a different file. Validate it independently, keeping
            // the same video, title, selectors and viewer. It cannot be used for in-play repair.
            val offer = copy(source = row, movieContainer = null, episodeContainer = null)
            if (mediaType == MediaType.MOVIE) {
                if (!hasMovieEvidence || !namesFilm(file, catalogue, year ?: mediaRef?.year) ||
                    offer.movieKeyFor(row) == null) return null
            } else {
                val ref = mediaRef ?: return null
                if (!WatchedRelease.catalogueMember(row, catalogue) || offer.episodeKeyFor(row, videoKey ?: return null,
                        ref.season ?: return null, ref.episode ?: return null) == null) return null
            }
            val cut = if (mediaType == MediaType.MOVIE && next.cut != before.cut) 2 else 0
            val kind = if (before.grade == next.grade) 0 else 2
            val container = if (file.movieExtension() == (movieContainer ?: episodeContainer)) 0 else 1
            return CardRank(cut + if (team) 1 else 2, kind + container + if (bytes == null) 4 else 0)
        }

        // Ranking only, after a complete response from the same installation.
        internal fun directCopyRank(row: StreamSource) = directCopyRank(row, playing = false)

        internal fun directCopyRank(row: StreamSource, playing: Boolean): Int? {
            if (copyFamily == null || copyName == null || source.addon != row.addon ||
                !row.isFeatureCandidate || row.liveEvidence || row.communityJsTransport || row.vortxProvider != null ||
                row.isMediaServer || row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() ||
                StreamRanking.reportsCacheMiss(row) || copyFamily != copyFamilyFor(row, playing)) return null
            val size = source.videoSize?.takeIf { it >= 1024 } ?: return null
            val next = row.videoSize ?: return null
            val name = row.filename ?: return null
            val previous = WatchedRelease.aliasService(source) ?: return null
            val current = WatchedRelease.aliasService(row) ?: return null
            val changed = previous.isNotEmpty() && current.isNotEmpty() && previous != current
            val same = copyName == digest(name)
            // A service swap is only for the same already-cached file. An
            // unchanged name on the original service needs the normal proof.
            if (same || changed) {
                if (!same || !changed || !StreamRanking.hasCachedBadge(row) || next != size) return null
            } else if (next < size / 2 || next - size > size) return null
            // Validate the new offer independently of the old provider's badge.
            val offer = if (changed) copy(source = row) else this
            if (mediaType == MediaType.MOVIE) {
                if (!hasMovieEvidence || offer.movieKeyFor(row) == null) return null
            } else {
                val ref = mediaRef ?: return null
                if (offer.episodeKeyFor(row, videoKey ?: return null, ref.season ?: return null,
                        ref.episode ?: return null) == null) return null
            }
            return if (same) 0 else if (repack.containsMatchIn(name)) 1 else 2
        }

        internal val hasMovieEvidence get() = mediaType == MediaType.MOVIE && installation != null &&
            videoKey != null && (movieMember != null || fileKey != null) && debridService == null &&
            !source.isTorrent && source.infoHash == null

        // A provider may regenerate its row ID. Keep the exact address opaque and
        // use it only to compare an otherwise eligible, freshly listed member.
        internal fun sameMovieAddress(row: StreamSource): Boolean = hasMovieEvidence && row.addon == source.addon &&
            (movieAddress?.let { it == movieAddressFor(row) } ?: (row.usenetUrls.size <= 1 && matches(row)))

        internal fun sameMovieMember(row: StreamSource, onPress: Boolean = false): Boolean {
            if (!hasMovieEvidence || row.addon != source.addon || StreamRanking.reportsCacheMiss(row) &&
                (!onPress || !StreamRanking.reportsCacheMiss(source) || !sameMovieAddress(row))) return false
            if (!movieSizeAgrees(row)) return false
            // The grouping is presentation on a fresh press. The installation,
            // member, selectors and service still have to prove the same file.
            val listed = if (onPress && movieAddress != null && (sameMovieAddress(row) || row.bingeGroup == null ||
                row.bingeGroup.copyGroup() == source.bingeGroup?.copyGroup())) row.copy(bingeGroup = source.bingeGroup) else row
            val key = movieKeyFor(listed, legacy = movieMember != null && movieAddress == null) ?: return false
            if (movieMember != null) return movieMember == key
            // Older direct rows can prove the same file only by reproducing their complete digest.
            return fileKey != null && WatchedRelease.aliasService(source) == WatchedRelease.aliasService(row) &&
                fileKey == fileKeyFor(row.copy(title = source.title, description = source.description,
                    quality = source.quality), videoKey ?: return false)
        }

        private fun movieSizeAgrees(row: StreamSource): Boolean {
            val before = StreamRanking.episodeSizeBytes(source)
            val after = StreamRanking.episodeSizeBytes(row) ?: return true
            return if (before == null) after >= 1024 else kotlin.math.abs(before - after) <= before / 50
        }

        // A second badge at the same address is not a second grant. Verify its
        // file evidence only after selecting a playable row in its own right.
        internal fun duplicateMovieDisplay(row: StreamSource): Boolean =
            movieMember != null && movieAddress != null && row.addon == source.addon && movieSizeAgrees(row) &&
                movieMember == movieKeyFor(row.copy(bingeGroup = source.bingeGroup), duplicateBadge = true)

        internal fun repeatsEpisodeText(row: StreamSource) =
            row.title == source.title && row.quality == source.quality && row.bingeGroup == source.bingeGroup &&
                row.description?.withSavedCount(source.description) == source.description

        // Short pack members can lack a file key. EngineState appends the description
        // to the row ID. Rebuild only that suffix and verify the original release digest.
        private fun matchesSeederChange(row: StreamSource): Boolean {
            val text = row.description ?: return false
            val before = source.description ?: return false
            if (mediaType != MediaType.SERIES || installation == null || videoKey == null || debridService != null ||
                row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() || row.filename.isNullOrBlank() ||
                row.liveEvidence || row.isUsenet || row.fileIdx != null || row.fileMustInclude != null ||
                row.communityJsTransport || row.requestHeaders.isNotEmpty() || row.videoSize != source.videoSize ||
                text == before || !row.id.endsWith(text) || !repeatsEpisodeText(row)) return false
            val leaf = row.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull() ?: return false
            if (leaf != row.filename && (copyName == null || leaf.movieExtension() != null)) return false
            return matches(row.copy(id = row.id.removeSuffix(text) + before))
        }

        fun sameFile(row: StreamSource): Boolean {
            // An uncached feature needs the current, explicit card admission even
            // when fileKey can independently reproduce every technical field.
            if (hasMovieEvidence && StreamRanking.reportsCacheMiss(row)) return false
            if (source.isTorrent || row.isTorrent || infoHash != null || torrentMember != null) {
                val member = torrentKeyFor(row)
                if (torrentMember != null) return torrentMember == (member ?: torrentKeyFor(row, indexedEpisode = true))
                // An older indexed digest already binds the original integer AND filename.
                // If the new listing omits the index, torrentKeyFor requires its exact name.
                // Rebuild the historical digest locally. Never attach the old index to the live row.
                if (member == null || fileKey == null || fileIdx == null) return false
                val previous = row.copy(title = source.title, description = source.description,
                    quality = source.quality, fileIdx = fileIdx).withDeclaredIndex(fileIdx)
                return fileKey == fileKeyFor(previous, videoKey ?: return false)
            }
            // A missing badge can fall back only after checking the complete publication
            // for conflicting copies, including Usenet rows with no direct file key.
            if (fileKey == null && mediaType == MediaType.SERIES && episodeMember == null && copyName != null &&
                (copyName != digest(row.filename) || source.videoSize != row.videoSize || source.bingeGroup != row.bingeGroup))
                return false
            if (fileKey == null) return (matches(row) || matchesSeederChange(row)) && (episodeMember == null ||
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
    private fun Record.chosenDialogue(value: String?, heard: String?): String? {
        if (videoKey == null || installation == null) return null
        return when (mediaType) {
            MediaType.MOVIE -> playbackAudioLanguage(heard) ?: playbackAudioLanguage(value) ?: dialogue
            MediaType.SERIES -> playbackAudioLanguage(value) ?: dialogue
            else -> null
        }
    }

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
        val presented = video?.takeIf { ref == null && !playable.isTorrent &&
            playable.url == source.url && playable.headers.isEmpty() && !playable.communityJsTransport }
        val installation = groups?.let {
            installationFor(it, source, receipt.profile, presented?.takeIf { mediaType == MediaType.SERIES },
                presentedMovie = mediaType == MediaType.MOVIE && presented != null && playable.watchPartyVideoId == mediaId)
        }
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
        val mounted = ref?.takeIf { source.isTorrent && !playable.isTorrent && !playable.communityJsTransport &&
            !it.isNativeFile && it.url == playable.url && it.episode?.let { target ->
                target.season != season || target.episode != episode
            } != true }
        val torrent = if (mounted != null) saved.torrentKeyFor(source) else null
        val ownedEpisode = mounted?.takeIf { it.episode != null && playable.providerIsCurrent() &&
            !playable.viaStreamingServer && playable.headers.isEmpty() && playable.transportUrl == null &&
            playable.audioUrl == null && playable.playbackContext?.owner?.profileId?.let { id -> id != receipt.profile } != true &&
            it.owner.scope == (if (receipt.account == SIGNED_OUT_OWNER) DebridOwnerScope.SignedOutLocal
                else DebridOwnerScope.Account(receipt.account)) }
        // Only the exact indexed episode may tolerate an ambiguous display name. This
        // narrower receipt cannot supply a legacy name match or a team for the next episode.
        val indexed = if (torrent == null && ownedEpisode != null && saved.mediaRef?.season == season &&
            saved.mediaRef?.episode == episode) saved.torrentKeyFor(source, indexedEpisode = true) else null
        val edition = if (mediaType == MediaType.SERIES && installation != null && video != null &&
            season != null && episode != null)
            WatchedRelease.editionFields(source, season, episode)?.takeIf {
                !it.conflict && it.file.team != null && it.agreesWithYear(it.years.firstOrNull()?.first)
            } else null
        val format = edition?.formatFor(source.addon)?.copy(picture = StreamRanking.episodePicture(source.filename))
            ?: if (mediaType == MediaType.SERIES && installation != null && video != null && season != null && episode != null)
                when {
                    !source.isTorrent -> WatchedRelease.presentedName(source, season, episode)
                    torrent != null && ownedEpisode != null ->
                        WatchedRelease.debridTeamName(source, season, episode)?.copy(service = ownedEpisode.service.badgeName())
                    else -> null
                }?.let { name ->
                    val file = StreamRanking.mediaFileTags(source.filename.orEmpty())
                    UpNextFormat(digest(source.addon, name.series), null, name.country?.let { digest(name.series, it) },
                        name.service.takeIf { it.isNotEmpty() }?.let { digest(source.addon, it) },
                        file.height, file.grade, name.year, false, StreamRanking.episodePicture(source.filename),
                        rankingTeam = file.team?.let { digest(source.addon, name.series, name.country, it) })
                } else null
        val chosen = saved.chosenDialogue(dialogue, heardLanguage)
        val rankingLanguage = chosen ?: playbackAudioLanguage(heardLanguage)
        val member = if (installation != null && mediaType == MediaType.SERIES && video != null &&
            season != null && episode != null && ref == null && !playable.isTorrent && !playable.communityJsTransport &&
            playable.headers.isEmpty() && (playable.url == source.url || source.isUsenet))
            saved.episodeKeyFor(source, video, season, episode) else null
        val movie = if (mediaType == MediaType.MOVIE && installation != null && video != null &&
            ref == null && !playable.isTorrent && !playable.communityJsTransport && playable.headers.isEmpty() &&
            (playable.url == source.url || source.isUsenet)) saved.movieKeyFor(source) else null
        val nextCount = member?.let { saved.countKey(source) }
        // An opaque delivery cannot attest to a separate filename. Retain only
        // the same name digest used by presented members, never the address.
        val directName = mediaType == MediaType.SERIES && installation != null && presented != null &&
            saved.fileKey == null && !source.isTorrent && !source.liveEvidence && !source.filename.isNullOrBlank()
        write(saved.copy(episodeMember = member, movieMember = movie, torrentMember = torrent ?: indexed,
            nextCount = nextCount,
            countMember = nextCount?.let { countMemberFor(source) },
            countVideo = nextCount?.let { countVideoFor(source) },
            countTeam = member?.let { WatchedRelease.endingTeam(source.filename) }?.let { digest(it) },
            copyFamily = if (movie != null || member != null) copyFamilyFor(source) else null,
            cardFormat = if (movie != null || member != null) cardFormatFor(source) else null,
            copyName = if ((movie != null || member != null || directName) && !source.isUsenet) digest(source.filename) else null,
            episodeContainer = member?.let { episodeContainerFor(source) },
            movieAddress = movie?.let { movieAddressFor(source) },
            movieContainer = movie?.let { source.filename?.movieExtension()
                ?: source.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull()?.movieExtension() },
            source = if (movie == null) saved.source else saved.source.copy(videoSize = source.videoSize),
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
        val hint = releaseHint(mediaId, mediaType, playable, source, null, null, key, installation)
            ?.takeIf { it.releaseKey != null } ?: return null
        if (hint.fileKey != null) return hint
        // A mounted film can have a full filename and no byte count. Keep the
        // same member and address proof used by saveReady, only for this retry.
        if (mediaType != MediaType.MOVIE || source.videoSize != null || source.bingeGroup.isNullOrBlank() ||
            cardFormatFor(source) == null) return null
        return hint.copy(movieMember = hint.movieKeyFor(source) ?: return null,
            movieAddress = movieAddressFor(source))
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
        val chosen = current.chosenDialogue(dialogue, heardLanguage)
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
                videoSize = row.videoSize?.takeIf { it > 0 && (record.mediaType == MediaType.SERIES || record.movieMember != null) },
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
        record.episodeContainer?.let { put("episodeContainer", it) }
        record.copyFamily?.let { put("copyFamily", it) }
        record.copyName?.let { put("copyName", it) }
        record.cardFormat?.let { format ->
            put("cardFormat", JSONObject().apply {
                format.team?.let { put("team", it) }
                put("height", format.height)
                put("grade", format.grade)
                put("cut", format.cut)
                put("selectors", format.selectors)
            })
        }
        record.movieMember?.let { put("movieMember", it) }
        record.movieAddress?.let { put("movieAddress", it) }
        record.movieContainer?.let { put("movieContainer", it) }
        record.torrentMember?.let { put("torrentMember", it) }
        record.editionKey?.let { put("editionKey", it) }
        record.nextCount?.let { put("nextCount", it) }
        record.countTeam?.let { put("countTeam", it) }
        record.countMember?.let { put("countMember", it) }
        record.countVideo?.let { put("countVideo", it) }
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
            episodeContainer = json.optStringOrNull("episodeContainer")?.takeIf { it in mediaExtensions },
            copyFamily = json.digestOrNull("copyFamily"),
            copyName = json.digestOrNull("copyName"),
            cardFormat = json.optJSONObject("cardFormat")?.let {
                CardFormat(it.digestOrNull("team"), it.getInt("height"), it.optIntOrNull("grade"),
                    requireNotNull(it.digestOrNull("cut")), requireNotNull(it.digestOrNull("selectors")))
            },
            movieMember = json.digestOrNull("movieMember"),
            movieAddress = json.digestOrNull("movieAddress"),
            movieContainer = json.optStringOrNull("movieContainer")?.takeIf { it in mediaExtensions },
            torrentMember = json.digestOrNull("torrentMember"),
            editionKey = json.digestOrNull("editionKey"),
            nextCount = json.digestOrNull("nextCount"),
            countTeam = json.digestOrNull("countTeam"),
            countMember = json.digestOrNull("countMember"),
            countVideo = json.digestOrNull("countVideo"),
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

        private fun countMemberFor(row: StreamSource): String? {
            WatchedRelease.countRoute(row)?.let { return digest(it.member) }
            val path = row.url?.toHttpUrlOrNull()?.pathSegments ?: return null
            if (path.last() != row.filename) return null
            // A resolver index within a torrent is a file selector, not a ticket.
            if (path.size == 7 && path[0] == "resolve" && path[4] == "null")
                return digest(path[3], path[5].trimStart('0'))
            val slot = WatchedRelease.resolverSlot(path) ?: return digest(row.filename)
            return digest(*slot.toTypedArray())
        }
        private fun countVideoFor(row: StreamSource) = row.videoHash?.takeIf { it.isNotBlank() }?.let { digest(it.lowercase()) }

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
                                    presentedEpisode: String? = null, presentedMovie: Boolean = false): String? {
            val instance = source.sourceInstallation ?: return null
            val token = source.nativePlaybackToken?.takeIf { it.isNotBlank() } ?: return null
            val group = groups.singleOrNull { g ->
                g.streams.any { it.sourceInstallation === instance && it.nativePlaybackToken == token }
            } ?: return null
            if (group.streams.count { it.nativePlaybackToken == token } != 1) {
                // A token shared by equivalent rows can still prove one presented file.
                val link = source.url ?: return null
                if (source.isTorrent || source.infoHash != null || source !in group.streams ||
                    !presentedMovie && (presentedEpisode == null || fileKeyFor(source, presentedEpisode) == null ||
                        groups.any { it !== group && it.streams.any { row ->
                            row.nativePlaybackToken == token || row.url == link &&
                                (row.sourceInstallation == null || row.sourceInstallation === instance)
                        } }) ||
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

        private val DELIVERY_ID = Regex("""[A-Za-z0-9_-]+""")
        private val episodeToken = Regex("""[A-Fa-f0-9]{16,128}""")
        // Short tickets are delivery data only on the direct /play endpoint.
        private val playbackTicket = Regex("""/play/t[A-Fa-f0-9]{8,128}""")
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
        private fun Record.torrentKeyFor(row: StreamSource, indexedEpisode: Boolean = false): String? {
            if (indexedEpisode && (mediaType != MediaType.SERIES || fileIdx == null || row.fileIdx != fileIdx)) return null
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
            if (file != null && (file.isBlank() || file != file.trim() || file.any { it.isISOControl() } ||
                (if (indexedEpisode) hint(file) == null else file.any { it in "/\\?#%" }) ||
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
            if (file == null && !indexedEpisode) {
                val displayed = names(row)
                if (displayed.size > 1 || displayed != names(source)) return null
            }
            for (label in listOfNotNull(file, row.title, row.description, row.quality)) {
                for (line in label.lineSequence()) {
                    if (!episodeLabelAgrees(line, season, episode) || episodeExtra.containsMatchIn(line)) return null
                    if (indexedEpisode) continue
                    if (movieExtra.containsMatchIn(line)) return null
                    if (file != null) {
                        val rest = line.replace(file, "").trim()
                        if (rest.substringAfterLast('.', "").lowercase() in mediaExtensions) return null
                    }
                }
            }
            // The two explicit indices above cannot disagree. If either side lacks one, the
            // same nonempty filename must be reproduced byte for byte by the digest instead.
            val member = digest("debrid-member-v1", mediaType.id, mediaId, videoKey, season?.toString(), episode?.toString(),
                installation, service.id, hash, row.addon, row.bingeGroup, file, row.videoHash, row.videoSize?.toString())
            return if (indexedEpisode) digest("debrid-indexed-episode-v1", member, fileIdx?.toString(),
                row.title, row.description, row.quality) else member
        }

        private val repack = Regex("""(?i)[. _-]repack(?=[. _-](?:2160|1080|720|480)p[. _-])""")

        // Some add-ons append the reported audio after provider, quality
        // and source. Keep every other grouping field as part of the release.
        private fun String.copyGroup(): String {
            val fields = split('|')
            if (fields.size < 4 || fields.take(3).any { it.isBlank() }) return this
            return if (fields.drop(3).all { field ->
                val tag = field.trim().lowercase()
                tag in EpisodeAudioText.languageNames || tag in setOf("multi", "dual", "multi audio", "dual audio", "unknown", "und")
            }) fields.take(3).joinToString("|") else this
        }

        // Bind title, episode, cut, container, picture, encoding and file selectors.
        // Only a terminal release credit and a repack marker may vary.
        private val movieHeight = Regex("""[. _-](?:2160p|1080p|720p|576p|480p|4k)(?=[. _-])""")
        private val commentaryTrack = Regex("""(?i)(?<![\p{L}\p{N}])commentary(?![\p{L}\p{N}])""")
        private val cutName = Regex("""\b(?:extended|unrated|theatrical|director(?:s| s)? cut)\b""")

        private fun cardFormatFor(row: StreamSource): CardFormat? {
            val file = row.filename ?: return null
            val link = row.url?.takeIf { it.startsWith("https://") && it == row.directPlaybackUrl("") }
                ?.toHttpUrlOrNull() ?: return null
            if (row.isUsenet || row.isTorrent || row.infoHash != null || row.fileIdx != null ||
                row.fileMustInclude != null || row.requestHeaders.isNotEmpty() || file.movieExtension() == null) return null
            val leaf = link.pathSegments.lastOrNull() ?: return null
            if (leaf != file && !episodeToken.matches(leaf) && !playbackTicket.matches(link.encodedPath)) return null
            val tags = StreamRanking.mediaFileTags(file)
            val cut = cutName.findAll(SourceTitleMatch.normalized(file)).map { it.value }.sorted().joinToString()
            return CardFormat(tags.team?.let { digest(it) }, tags.height ?: return null, tags.grade, digest(cut),
                digest(fileSelectors(link) ?: return null))
        }

        private fun namesFilm(file: String, title: String, year: Int?): Boolean {
            val name = SourceTitleMatch.normalized(title)
            val full = SourceTitleMatch.normalized(file.substringBeforeLast('.'))
            if (name.isBlank() || !full.startsWith("$name ")) return false
            val tail = full.removePrefix("$name ")
            val date = tail.substringBefore(' ').takeIf { movieYear.matches(it) }?.toInt()
            if (date != null) return date == year
            // No year on the file: the full title must reach the release marker, not a sequel's name.
            return SourceTitleMatch.score(listOf(file), SourceTitleMatch.Target(title, year)) == 100
        }

        private fun copyFamilyFor(row: StreamSource, playing: Boolean = false): String? {
            val group = row.bingeGroup?.takeIf { it.isNotBlank() } ?: return null
            val file = row.filename?.lowercase() ?: return null
            val link = row.url?.takeIf { it.startsWith("https://") && it == row.directPlaybackUrl("") }
                ?.toHttpUrlOrNull() ?: return null
            if (row.isUsenet || row.isTorrent || row.infoHash != null || row.requestHeaders.isNotEmpty() ||
                row.fileIdx != null || row.fileMustInclude != null || row.videoSize == null) return null
            val tags = StreamRanking.mediaFileTags(file)
            val team = tags.team ?: return null
            val ext = file.movieExtension() ?: return null
            if (tags.grade == null || !file.endsWith("-$team.$ext")) return null
            val stem = repack.replace(file.removeSuffix("-$team.$ext"), "")
            val selectors = fileSelectors(link) ?: return null
            if (playing) {
                val height = tags.height ?: WatchedRelease.listedCopyHeight(row) ?: return null
                // The transient repair hint can compare a height supplied by the add-on.
                // Keep the title, year, cut, grade and every other release field intact.
                return digest("playing-movie-copy-v1", row.addon, group.copyGroup(),
                    movieHeight.replaceFirst(stem, ""), height.toString(), ext, selectors)
            }
            if (tags.height == null) return null
            return digest("resume-copy-v1", row.addon, group.copyGroup(), stem, ext, selectors)
        }

        private fun movieAddressFor(row: StreamSource) =
            digest("movie-address-v1", row.url, *row.usenetUrls.sorted().toTypedArray())

        private fun String.movieExtension() = substringAfterLast('.', "").lowercase().takeIf { it in mediaExtensions }
        private val movieSeparators = Regex("""[ ._-]+""")
        private val nonMovieEnding = Regex(
            """(?i)[.](?:srt|vtt|ass|ssa|sub|nzb|torrent|zip|rar|7z|r\d\d|tar|gz|bz2|xz|tgz|iso|exe|html?|nfo|jpg|png|mp3|flac)(?:[.]\d+)?$""")

        // Keep the full edition, including the team, language and picture labels.
        // A provider may omit the media extension or vary the filename separators.
        private fun String.movieName(): String {
            val stem = if (movieExtension() == null) this else substringBeforeLast('.')
            return movieSeparators.replace(stem.lowercase(), " ").trim()
        }

        private fun Record.movieKeyFor(row: StreamSource, legacy: Boolean = false, duplicateBadge: Boolean = false): String? {
            if (mediaType != MediaType.MOVIE || mediaRef?.isSeries == true || mediaRef?.season != null ||
                mediaRef?.episode != null || videoKey == null || !sameVideo(mediaId) || !row.isFeatureCandidate ||
                row.liveEvidence || row.isMediaServer || row.vortxProvider != null || row.communityJsTransport ||
                row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() || row.isTorrent ||
                row.infoHash != null || row.fileIdx != null || row.fileMustInclude != null || row.ytId != null ||
                row.externalUrl != null || row.requestHeaders.isNotEmpty() || row.usenetServers.isNotEmpty() ||
                !row.isUsenet && (row.url == null || row.usenetUrls.isNotEmpty()) || (row.videoSize ?: 1L) <= 0) return null
            val file = row.filename ?: return null
            val extension = file.movieExtension()
            if (legacy && extension == null || extension == "m3u8" || extension == "mpd" ||
                extension != null && movieContainer != null && extension != movieContainer ||
                nonMovieEnding.containsMatchIn(file) || file != file.trim() || file.endsWith('.') ||
                extension != null && file.substringBeforeLast('.').movieExtension() != null || file.any { it in "/\\?#%" || it.isISOControl() }) return null
            val whole = file.movieName().takeIf { it.any(Char::isLetterOrDigit) } ?: return null
            val name = SourceTitleMatch.normalized(title)
            val stem = SourceTitleMatch.normalized(if (extension == null) file else file.substringBeforeLast('.'))
            val year = stem.removePrefix("$name ").substringBefore(' ').takeIf { movieYear.matches(it) }
            if (legacy && (name.isEmpty() || !stem.startsWith("$name ") || year == null ||
                    mediaRef?.year?.let { it != year.toInt() } == true)) return null
            val height = StreamRanking.mediaFileTags(file).height
            fun namesFile(value: String): Boolean {
                if (value == file) return true
                if (legacy || value.movieName() != whole) return false
                val kind = value.movieExtension() ?: return true
                return kind != "m3u8" && kind != "mpd" && (extension == null || extension == kind) &&
                    (movieContainer == null || movieContainer == kind)
            }
            fun contradicts(label: String, display: Boolean = false): Boolean {
                if (!episodeLabelAgrees(label, null, null) || episodeExtra.containsMatchIn(label) ||
                    movieExtra.containsMatchIn(label)) return true
                if (!legacy && (namesFile(label) || display && namesFile(label.trimStart { !it.isLetterOrDigit() })))
                    return false
                val rest = seeders.replace(label.replace(file, ""), "")
                return rest.substringAfterLast('.', "").lowercase() in mediaExtensions ||
                    movieYear.findAll(rest).any { claim ->
                        val prefix = SourceTitleMatch.normalized(rest.take(claim.range.first))
                        fun names(expected: String) = prefix.isEmpty() || prefix == "year" ||
                            expected.isNotEmpty() && (prefix == expected || prefix.endsWith(" $expected"))
                        if (legacy) claim.value != year || !names(name)
                        else !(claim.value == mediaRef?.year?.toString() && names(name)) &&
                            movieYear.findAll(stem).none {
                                it.value == claim.value && names(stem.take(it.range.first).trim())
                            }
                    } ||
                    height != null && StreamRanking.mediaFileTags(rest).height?.let { it < height } == true
            }
            if (listOfNotNull(file, row.title, row.description, row.quality).any { field ->
                    field.lineSequence().any { contradicts(it.trim(), display = true) }
                }) return null
            val service = WatchedRelease.aliasService(row) ?: return null
            val previous = WatchedRelease.aliasService(source) ?: return null
            if (!duplicateBadge && service.isNotEmpty() && previous.isNotEmpty() && service != previous) return null
            val originalRoutes = mutableListOf<String>()
            val currentRoutes = (listOfNotNull(row.url) + row.usenetUrls).map { url ->
                val link = WatchedRelease.episodeDelivery(url) ?: return null
                if (!link.episodeLinkAgrees(season = null, episode = null) || link.pathSegments.any { part ->
                        part.any { it in "/\\?#%" || it.isISOControl() } || contradicts(part)
                    } || (0 until link.querySize).any { i ->
                        val value = link.queryParameterValue(i).orEmpty()
                        "://" in value || link.queryParameterName(i).lowercase() in namedFileFields && value != file
                    }) return null
                val named = !row.isUsenet && link.pathSegments.lastOrNull()?.let(::namesFile) == true
                val leaf = link.pathSegments.lastOrNull().orEmpty()
                val opaque = !legacy && (episodeToken.matches(if (row.isUsenet) leaf.removeSuffix(".nzb") else leaf) ||
                    !row.isUsenet && (playbackTicket.matches(link.encodedPath) ||
                        leaf.length >= 20 && leaf.episodeRouteLabel() == "q"))
                val path = if (!legacy && (named || opaque)) link.pathSegments.dropLast(1) else link.pathSegments
                val segments = path.filterNot { DELIVERY_ID.matches(it) }
                val host = when {
                    named -> null
                    opaque -> "opaque/" + path.joinToString("/")
                    else -> link.host
                }
                val selectors = fileSelectors(link) ?: return null
                val route = digest(host, selectors, *segments.toTypedArray())
                // The first v2 writer included the delivery host and any NZB leaf.
                // Reproduce its full proof with the current address, never a guessed host.
                if (movieMember != null) originalRoutes += if (opaque && !named) digest(link.host, selectors,
                    *link.pathSegments.filterNot { DELIVERY_ID.matches(it) }.toTypedArray()) else route
                route
            }
            fun key(provider: String, routes: List<String> = currentRoutes) = if (!legacy)
                digest("movie-member-v2", videoKey, mediaRef?.year?.toString(),
                    whole, source.addon, row.bingeGroup, row.videoHash, row.usenetKnownHash, row.isUsenet.toString(),
                    provider, *routes.sorted().toTypedArray())
            else digest("movie-member-v1", videoKey, name, year, file, source.addon, row.bingeGroup,
                row.videoHash, row.videoSize?.toString(), row.usenetKnownHash, row.isUsenet.toString(),
                StreamRanking.knownResolution(row)?.toString(), provider, *routes.sorted().toTypedArray())
            val provider = if (duplicateBadge) previous else service.ifEmpty { previous }
            val presented = key(provider)
            if (movieMember == null || movieMember == presented) return presented
            // A newly printed badge cannot replace a different service inferred from the original URL.
            if (previous.isEmpty() && key("") == movieMember) return movieMember
            if (originalRoutes != currentRoutes && (key(provider, originalRoutes) == movieMember ||
                    previous.isEmpty() && key("", originalRoutes) == movieMember)) return movieMember
            return presented
        }

        internal fun episodeContainerFor(row: StreamSource): String? =
            row.filename?.movieExtension() ?: row.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull()?.movieExtension()

        // Bind only a file the viewer actually played. A fresh URL is usable
        // through the current listing, never persisted or replayed from here.
        private fun Record.episodeKeyFor(row: StreamSource, video: String, season: Int, number: Int,
                                         duplicateBadge: Boolean = false): String? {
            if (row.requestHeaders.isNotEmpty() || row.externalUrl != null || row.ytId != null || row.infoHash != null ||
                row.fileIdx != null || row.fileMustInclude != null || row.usenetServers.isNotEmpty() ||
                !row.isUsenet && row.usenetUrls.isNotEmpty() || (row.videoSize ?: 1) <= 0) return null
            val memberService = WatchedRelease.resumeName(row, season, number)?.service
                ?: if (countKey(row, resume = true) != null) WatchedRelease.aliasService(row) ?: return null else return null
            val file = row.filename ?: return null
            val stem = if (file.movieExtension() == null) file else file.substringBeforeLast('.')
            val kind = episodeContainerFor(row)
            if (stem.movieExtension() != null || kind == "m3u8" || kind == "mpd" ||
                episodeContainer != null && kind != null && episodeContainer != kind) return null
            val previous = WatchedRelease.aliasService(source) ?: return null
            val service = if (duplicateBadge) previous else memberService
            if (service.isNotEmpty() && previous.isNotEmpty() && service != previous) return null
            val links = (listOfNotNull(row.url) + row.usenetUrls).map { url ->
                WatchedRelease.episodeDelivery(url) ?: return null
            }
            val savedContainer = if (episodeMember == null) kind else episodeContainer
            val ticket = !row.isUsenet && links.singleOrNull()?.let { playbackTicket.matches(it.encodedPath) } == true
            fun key(provider: String, legacy: Boolean, hostBoundTicket: Boolean = false): String? {
                val routes = links.map { link ->
                    val leaf = link.pathSegments.lastOrNull().orEmpty()
                    val named = !row.isUsenet && (leaf == file ||
                        !legacy && leaf.movieExtension() != null && leaf.substringBeforeLast('.') == stem)
                    // A complete numbered filename already identifies the member. An
                    // opaque CDN token or an indexer's random NZB id is delivery data.
                    val nzb = !legacy && row.isUsenet && leaf.endsWith(".nzb", ignoreCase = true)
                    val token = if (nzb) leaf.dropLast(4) else leaf
                    val opaque = !legacy && (ticket && !hostBoundTicket || episodeToken.matches(token) ||
                        token.length >= 20 && token.episodeRouteLabel() == "q")
                    val indexId = nzb && DELIVERY_ID.matches(token)
                    val path = if (opaque || indexId || !legacy && named) link.pathSegments.dropLast(1) else link.pathSegments
                    val segments = path.filterNot { DELIVERY_ID.matches(it) }
                    val endpoint = when {
                        named -> null
                        legacy -> link.host
                        opaque -> "opaque/" + path.joinToString("/")
                        else -> link.host + "/" + path.size
                    }
                    // The single opaque playback credential can rotate. Keep every
                    // other query, including file indices and episode selectors.
                    val code = if (!legacy && !row.isUsenet && link.encodedPath == "/playback" &&
                        link.querySize == 1) link.queryParameter("d") else null
                    val selectors = if (code?.length == 64 && episodeToken.matches(code)) "playback/d"
                        else fileSelectors(link) ?: return null
                    digest(endpoint, selectors, *segments.toTypedArray())
                }
                return digest(if (legacy) "episode-member-v1" else "episode-member-v2", video, season.toString(),
                    number.toString(), fileKey, source.addon, if (legacy) file else stem,
                    if (legacy) source.bingeGroup else savedContainer,
                    row.videoHash, row.usenetKnownHash, row.isUsenet.toString(), provider, *routes.sorted().toTypedArray())
            }
            // A missing badge is neutral. A different service inferred from the old
            // delivery address still has to reproduce the original provider digest.
            val provider = service.ifEmpty { previous }
            val presented = key(provider, false) ?: return null
            if (episodeMember == null || episodeMember == presented) return presented
            if (previous.isEmpty() && key("", false) == episodeMember) return episodeMember
            if (ticket && (key(provider, false, hostBoundTicket = true) == episodeMember ||
                    previous.isEmpty() && key("", false, hostBoundTicket = true) == episodeMember)) return episodeMember
            return if (previous.isEmpty() && key("", true) == episodeMember) episodeMember else key(provider, true)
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
