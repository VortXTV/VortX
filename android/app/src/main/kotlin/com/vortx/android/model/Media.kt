package com.vortx.android.model

import com.vortx.android.person.CastMember
import java.time.Instant
import java.time.OffsetDateTime

/// Domain models for the Android + Android TV client. These mirror the shapes the shared
/// stremio-core engine returns (and the iOS/tvOS apps already render via `CoreMetaItem`,
/// `CoreVideo`, `CoreStream`, `CoreStreamSourceGroup`), so the Compose UI is built against them now
/// and the real engine plugs in behind [com.vortx.android.data.CatalogRepository] without any UI
/// changes.

/// A whole-seconds count to a compact timecode: "M:SS" under an hour, "H:MM:SS" past it. The shared
/// "resume 1:03" / "45:12" / "1:12:30" affordance on Continue Watching cards and the detail primary
/// button (mirrors Apple `resumeTimecode` in `CoreModels.swift`, itself mirroring the webapp's
/// `formatTime`). Returns null for non-positive input so callers can cleanly omit the badge / suffix
/// when there is nothing to resume.
fun resumeTimecode(seconds: Double): String? {
    if (!seconds.isFinite() || seconds < 1.0) return null
    val total = seconds.toInt()
    val h = total / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return if (h > 0) "%d:%02d:%02d".format(h, m, s) else "%d:%02d".format(m, s)
}

/// The content types Stremio treats as Live TV (mirrors Apple `LiveTypes` in `CoreModels.swift`): the
/// same set the live surface, the live detail branch, and the player all agree on. Matched
/// CASE-INSENSITIVELY across the common variants (a "sport" / "Sports" / "live" / "linear" feed must
/// open in live mode). Exact tokens only, never substrings, so "tv" can't swallow "tvshow".
object LiveTypes {
    val all: Set<String> = setOf(
        "tv", "channel", "channels", "events", "event",
        "sport", "sports", "live", "linear", "iptv",
    )

    fun contains(type: String): Boolean = all.contains(type.lowercase())
}

/// Add-on ordering used by the #144 detail-meta pick (mirrors Apple `AddonTombstones.normalize` +
/// `CoreMetaDetails.meta`). The catalog list and Home board are display-sorted by the user's applied
/// add-on order, but the engine's `meta_items` are NOT (a reorder never rewrites the engine's
/// `profile.addons` Vec). Without honoring the same order, a user whose #1 add-on is a localized meta
/// provider (e.g. a French Cinemeta) sees French on the catalog but the DETAIL synopsis resolves from
/// whichever add-on the engine lists first (the protected English Cinemeta, seeded at index 0), i.e.
/// English text under a French title (#144). [pickByAddonOrder] chooses the ready meta whose add-on is
/// earliest in the applied order so the detail honors the same priority the catalog does. With NO
/// applied order (Android today, until the sync/profile layer lands) this is exactly the old `.first`
/// engine-order behavior, so English users and un-reordered accounts are unchanged.
object AddonOrder {
    /** URL scheme/host are case-insensitive; configured paths and queries may contain case-sensitive secrets. */
    fun normalize(url: String): String {
        val trimmed = url.trim()
        val uri = runCatching { java.net.URI(trimmed) }.getOrNull() ?: return trimmed
        val host = uri.host ?: return trimmed
        val scheme = uri.scheme ?: return trimmed
        return buildString {
            append(scheme.lowercase()).append("://")
            uri.rawUserInfo?.let { append(it).append('@') }
            append(host.lowercase())
            if (uri.port >= 0) append(':').append(uri.port)
            append(uri.rawPath.orEmpty())
            uri.rawQuery?.let { append('?').append(it) }
            uri.rawFragment?.let { append('#').append(it) }
        }
    }

    /// Pick the entry whose [Ready.base] add-on is earliest in [appliedAddonOrder]. [ready] is every
    /// add-on that returned a ready value, in engine order. With an empty order this returns the first
    /// ready (engine order), identical to the pre-#144 `.first` behavior. Add-ons not in the order sort
    /// AFTER the ordered ones and keep engine order among themselves (a stable min: equal ranks fall
    /// back to the first ready seen). Mirrors Apple `CoreMetaDetails.meta` exactly.
    fun <T> pickByAddonOrder(ready: List<Ready<T>>, appliedAddonOrder: List<String>): T? {
        val first = ready.firstOrNull() ?: return null
        if (appliedAddonOrder.isEmpty()) return first.value
        // Matches Apple `for (i, url) in order.enumerated() { rank[url] = i }`: a duplicate URL keeps its
        // LAST index. A valid applied order has no duplicates, so this is only a faithfulness guard.
        val rank = HashMap<String, Int>(appliedAddonOrder.size)
        appliedAddonOrder.forEachIndexed { i, url -> rank[normalize(url)] = i }
        // Stable min over engine order: a lower rank wins; a ranked add-on beats an unranked one; ties
        // and two-unranked keep the earliest-seen (engine order), matching Apple's `min(by:)` result.
        var best = first
        var bestRank = rank[normalize(first.base)]
        for (candidate in ready.drop(1)) {
            val candidateRank = rank[normalize(candidate.base)]
            if (isBetterRank(candidateRank, bestRank)) {
                best = candidate
                bestRank = candidateRank
            }
        }
        return best.value
    }

    private fun isBetterRank(candidate: Int?, current: Int?): Boolean = when {
        candidate != null && current != null -> candidate < current
        candidate != null && current == null -> true
        else -> false
    }

    /// One add-on's ready value tagged with its transport [base], the pair `pickByAddonOrder` ranks over.
    data class Ready<T>(val base: String, val value: T)
}

/// Whether a Continue-Watching entry is effectively FINISHED and should drop out of the rail
/// (mirrors Apple `CoreCWItem.isFinished`). The engine's `is_in_continue_watching()` is just
/// `time_offset > 0` with no completion check, so a title watched to the end (or marked watched, or
/// finished on another device and synced down) keeps a non-zero offset and lingers forever. This is
/// the data-layer backstop applied before publishing the rail.
///
/// - Series: the only safe finished signal is the CURRENT episode being at/past 0.9 (the finale, or
///   the last episode watched to the credits). A finished episode with a next one rolls `time_offset`
///   back to a low value, so its progress is low and it correctly stays. `timesWatched` counts WATCHED
///   EPISODES, so a mid-series item has it high while still resumable and must NOT gate the rail.
/// - Movie: finished when at/past the 0.9 credits threshold, OR flagged watched
///   ([flaggedWatched] > 0 / [timesWatched] > 0) AND not currently being re-watched. A live, resumable
///   position (progress above 0 but below 0.9) means an active watch/rewatch: keep it even when the
///   watched counters are set.
fun cwItemIsFinished(type: String, progress: Float, flaggedWatched: Int, timesWatched: Int): Boolean {
    val watchedToEnd = progress >= 0.9f
    if (type == "series") return watchedToEnd
    val inProgress = progress > 0f && progress < 0.9f
    if (inProgress) return false
    return watchedToEnd || flaggedWatched > 0 || timesWatched > 0
}

enum class MediaType(val label: String, val id: String) {
    MOVIE("Movie", "movie"),
    SERIES("Series", "series"),
    CHANNEL("Channel", "channel"),
    TV("TV", "tv");

    companion object {
        fun fromId(id: String): MediaType = when (id.lowercase()) {
            "movie" -> MOVIE
            "series" -> SERIES
            "channel" -> CHANNEL
            "tv" -> TV
            else -> MOVIE
        }
    }
}

/// A single catalog entry (movie, series, etc.), mirroring the engine's `CoreMeta` preview. [poster]
/// is a URL once the engine is wired; until then it is null and the UI renders a deterministic
/// brand-tinted placeholder card. [progress] (0f..1f, null = not in progress) comes from the library's
/// timeOffset/duration on Continue Watching items and drives PosterCard's accent progress track.
///
/// Parity additions (mirroring Apple `CoreMeta`, which reads these from the engine's catalog-preview
/// serialization): [posterShape] (poster/landscape/square, for the card aspect ratio); [logo] (the
/// channel mark on live tv/channel/events previews -- the live surface prefers it over [poster]);
/// [background] (the focused-hero backdrop the browse pages lead with); and [imdbRating]/[genres],
/// which the engine emits inside `links` (category "imdb" carries the rating in its name, category
/// "Genres" carries each genre) rather than as top-level fields -- read the same way Apple's
/// `CoreMeta.imdbRating`/`.genres` do, so the featured hero shows a rating. [resumeSeconds] is the
/// saved resume position in whole seconds on a Continue Watching item (from `state.timeOffset`),
/// surfaced through [resumeLabel] as "Resume 1:03".
data class PreferredEpisode(
    val season: Int,
    val episode: Int,
    /** Optional engine video identity; when supplied it must agree with the episode coordinates. */
    val videoIdentity: String? = null,
    /** The Continue Watching row is up next: this episode is finished, so Detail targets the next unwatched one. */
    val upNext: Boolean = false,
)

/** Only an actual engine video identity supplies episode coordinates; sparse titles get no default. */
internal fun continueWatchingEpisodeFromVideoIdentity(type: MediaType, videoIdentity: String?): PreferredEpisode? {
    if (type != MediaType.SERIES || videoIdentity.isNullOrBlank()) return null
    val parts = videoIdentity.split(':')
    if (parts.size < 3 || parts.dropLast(2).joinToString(":").isBlank()) return null
    val season = parts[parts.lastIndex - 1].toIntOrNull()?.takeIf { it >= 0 } ?: return null
    val episode = parts.last().toIntOrNull()?.takeIf { it > 0 } ?: return null
    return PreferredEpisode(season, episode, videoIdentity)
}

data class MetaItem(
    val id: String,
    val type: MediaType,
    val name: String,
    val poster: String? = null,
    val year: String? = null,
    val description: String? = null,
    val progress: Float? = null,
    val posterShape: String? = null,
    val logo: String? = null,
    val background: String? = null,
    val imdbRating: String? = null,
    val genres: List<String> = emptyList(),
    /** Best-effort catalog-preview fields used only when an add-on supplies them in `links`. */
    val certificationLabel: String? = null,
    val previewRuntimeMinutes: Int? = null,
    val previewSeasonCount: Int? = null,
    val resumeSeconds: Double? = null,
    /** A remote-provider episode target; this never represents a local resume position. */
    val preferredEpisode: PreferredEpisode? = null,
    val caption: String? = null,
    val watched: Boolean = false,
    /// The first playable YouTube trailer id for this preview, threaded onto the catalog-preview model so
    /// the TV living-backdrop hero can play a muted ambient trailer through the EXISTING trailer route
    /// ([com.vortx.android.trailer.TrailerCoordinator]) without a new fetch/extractor. A catalog preview
    /// almost never carries `trailerStreams`, so this is null on the raw engine preview and is FILLED
    /// post-focus by the TV hero's metadata enrichment ([com.vortx.android.ui.tv.rememberEnrichedHeroItem]),
    /// which reuses [com.vortx.android.data.CatalogRepository.peekMeta] to read the meta's
    /// [MetaDetail.trailerYouTubeId]. Mirrors Apple's Home hero, whose `HomeHeroTrailerModel` fetches the
    /// focused item's meta to find its trailer. Null keeps the hero on its Ken Burns still backdrop.
    val trailerYouTubeId: String? = null,
    /** Actual provider/native activity time; missing timestamps must stay unknown. */
    val continueWatchingActivityAtMillis: Long? = null,
    /** Opaque Home lease checked again on tap, never a credential or a persisted watch mutation. */
    val continueWatchingPermit: String? = null,
    val continueWatchingAdmission: com.vortx.android.home.ContinueWatchingAdmission? = null,
    val continueWatchingUnavailableMessage: String? = null,
    /** Preserve the editorial card's display fallback without treating it as proof of a matching title. */
    @Transient internal val inferredEditorialType: Boolean = false,
    /** Home server titles must not trigger automatic artwork, rating or hero lookups. */
    @Transient internal val serverTitleOnly: Boolean = false,
    @Transient internal val providerNumbers: Set<Int> = emptySet(),
    @Transient internal val liveScheduleDisabled: Boolean = false,
    /** Full release value from this catalogue preview only. Never infer a date from the display year. */
    @Transient internal val previewRelease: String? = null,
    @Transient internal val groupPreview: com.vortx.android.home.GroupPreview? = null,
    @Transient internal val discoverFacts: DiscoverFacts? = null,
    @Transient internal val searchFacts: SearchTitleFacts? = null,
    /** A provider can allow a Home card while withholding it from typeahead search. */
    @Transient internal val searchDenied: Boolean = false,
    @Transient internal val continueTiming: ContinueTiming? = null,
    @Transient internal val liveEvidence: Boolean = LiveTypes.contains(type.id),
    @Transient internal val liveAliases: Set<String> = emptySet(),
    @Transient internal val liveSource: String? = null,
) {
    /// The formatted "resume 1:03" affordance for a Continue Watching card, or null when there is
    /// nothing to resume (mirrors Apple `CoreCWItem.resumeSeconds` -> `resumeTimecode`).
    val resumeLabel: String? get() = resumeSeconds?.let { resumeTimecode(it) }
}

/** An explicit action when reaching the last visible card cannot safely trigger another fetch. */
enum class CatalogPagePrompt(val label: String) { RETRY("Retry"), CONTINUE("Continue catalog") }

/// A named row of items, e.g. "Continue Watching" or an add-on catalog like "Cinemeta - Popular".
/// [type] is the catalog's declared content type (`request.path.type`, e.g. "movie" / "series" / "tv" /
/// "channel"), mirroring Apple `CoreBoardRow.type`. It is the classifier the Live surface filters on
/// (`LiveTypes.contains(type)`), so a live-TV / channel / events catalog can be separated from the VOD
/// rails without inspecting each item. Null for a row with no engine request behind it (Continue
/// Watching, the client-side personalized rails), which the Live filter treats as non-live.
data class Catalog(
    val id: String,
    val title: String,
    val items: List<MetaItem>,
    /** Remote-owned rails such as Trakt Continue Watching must not expose local delete actions. */
    val readOnly: Boolean = false,
    val engineIndex: Int? = null,
    val hasNextPage: Boolean = false,
    val pageLoading: Boolean = false,
    val type: String? = null,
    val statusMessage: String? = null,
    /** Opaque continuation identity. Copies of an older row cannot advance its replacement. */
    val pageGeneration: java.util.UUID? = null,
    val pagePrompt: CatalogPagePrompt? = null,
)

/// One episode of a series, mirroring the engine's `CoreVideo`. [season]/[episode] drive the season
/// selector and episode list on the detail page once series detail lands.
data class Episode(
    val id: String,
    val title: String,
    val season: Int,
    val episode: Int,
    val overview: String? = null,
    val thumbnail: String? = null,
    val released: String? = null,
    /** Keep missing catalogue coordinates distinct from the display defaults of zero. */
    val hasExplicitSeason: Boolean = true,
    val hasExplicitEpisode: Boolean = true,
    /** A client-only provider veto for shuffle and automatic episode transitions. Manual browsing retains the original row. */
    @Transient internal val shuffleBlocked: Boolean = false,
    @Transient internal val queueBlocked: Boolean = false,
) {
    /** UTC lower bound for automatic selection. A supplied but invalid date cannot become an
     * undated legacy episode when the local download index is saved. */
    internal val automaticReleaseAtMs: Long?
        get() {
            val raw = released?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            if (raw.length > 48) return Long.MAX_VALUE
            return runCatching {
                val instant = if (raw.length == 10) {
                    java.time.LocalDate.parse(raw).atStartOfDay(java.time.ZoneOffset.UTC).toInstant()
                } else {
                    require(episodeTimestamp.matches(raw))
                    OffsetDateTime.parse(raw).toInstant()
                }
                instant.toEpochMilli()
            }.getOrDefault(Long.MAX_VALUE)
        }

    internal fun mayAutoAdvance(nowMs: Long = System.currentTimeMillis()): Boolean =
        automaticReleaseAtMs?.let { it <= nowMs } ?: true

    private companion object {
        val episodeTimestamp = Regex("""\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)""")
    }

    /// The [released] string parsed as an instant (non-breaking -- display still uses the raw string).
    /// Live/EPG schedules carry an ISO-8601 timestamp here; `OffsetDateTime.parse` handles both the
    /// plain (`2020-01-01T00:00:00Z`) and fractional-seconds (`...000Z`) forms Apple's two
    /// ISO8601DateFormatters cover. Returns null when absent or unparseable. Mirrors Apple
    /// `CoreVideo.releasedDate`; this is the EPG-date foundation the now/next picker (a later round)
    /// builds on.
    val releasedDate: Instant?
        get() {
            val raw = released?.trim().takeUnless { it.isNullOrEmpty() } ?: return null
            return runCatching { OffsetDateTime.parse(raw).toInstant() }
                .recoverCatching { Instant.parse(raw) }
                .getOrNull()
        }
}

/// Episodes ordered by (season, episode, id) across ALL seasons -- the cross-season player list, so
/// in-player Next / auto-advance rolls from a season's last episode into the next season's first
/// (was per-season, so it dead-ended at the last episode of a season). Specials (season 0) sort first
/// and don't interrupt end-of-season advance. Mirrors Apple `[CoreVideo].orderedBySeasonEpisode`.
val List<Episode>.orderedBySeasonEpisode: List<Episode>
    get() = sortedWith(
        compareBy<Episode> { it.season }
            .thenBy { it.episode }
            .thenBy { it.id },
    )

/// Full meta detail, mirroring the engine's `meta_details.meta` (`CoreMetaItem`): the cinematic
/// [background], the metadata row ([imdbRating]/[releaseInfo]/[runtime]/[genres]) the tvOS detail
/// page leads with, and (for series) the [videos] episode list.
///
/// Additions (mirroring `CoreMetaDetails`/`CoreMetaItem`): [logo] for the hero logo-or-title
/// slot, [cast]/[directors]/[writers] credits (read from the same `links` array as [genres], the
/// engine's own categorized-link convention -- no extra network call), [libraryItem] (the engine's
/// saved library entry for THIS title, driving Add-to-Library state + resume position), and
/// [watchedVideoIds] (episode ids the engine's WatchedBitField marks watched, injected by
/// `TvosModel::meta_details_json` in `core/src/model.rs` since the bitfield itself is
/// `#[serde(skip_serializing)]` -- see that function's doc comment).
data class MetaDetail(
    val id: String,
    val type: MediaType,
    val name: String,
    val poster: String? = null,
    val background: String? = null,
    val logo: String? = null,
    val description: String? = null,
    val releaseInfo: String? = null,
    val runtime: String? = null,
    val imdbRating: String? = null,
    val genres: List<String> = emptyList(),
    val cast: List<String> = emptyList(),
    val directors: List<String> = emptyList(),
    val writers: List<String> = emptyList(),
    val videos: List<Episode> = emptyList(),
    val libraryItem: LibraryItemInfo? = null,
    val watchedVideoIds: Set<String> = emptySet(),
    /// The first playable YouTube trailer id, derived at parse time from the meta's `trailerStreams`
    /// (each is a full Stream that flattens to a top-level `ytId`) with a fallback to a `links` entry
    /// categorized "Trailer" pointing at a youtube.com URL. Null when the meta carries no trailer.
    /// Mirrors Apple `CoreMetaItem.trailerYouTubeID`.
    val trailerYouTubeId: String? = null,
    val relations: List<MediaRelation> = emptyList(),
    @Transient internal val directTrailer: com.vortx.android.trailer.DirectTrailer? = null,
    val castCredits: List<CastMember> = emptyList(),
    @Transient internal val movieVideoId: String? = null,
    @Transient internal val contentAdvisories: com.vortx.android.advisories.ContentAdvisories? = null,
    @Transient internal val filmGuide: com.vortx.android.catalog.FilmWatchOrders.Match? = null,
    /** Positive evidence from this exact catalogue response. Absence of a successor proves nothing. */
    @Transient internal val seriesFinaleId: String? = null,
    @Transient internal val continueSchedule: ContinueSchedule? = null,
    @Transient internal val trackFacts: TrackTitleFacts? = null,
    @Transient internal val liveEvidence: Boolean = LiveTypes.contains(type.id),
    @Transient internal val liveAliases: Set<String> = emptySet(),
    @Transient internal val liveSource: String? = null,
    @Transient internal val information: DetailInformation? = null,
    @Transient internal val numbering: EpisodeNumbering? = null,
    @Transient internal val queueBlocked: Boolean = false,
) {
    // Keep a role-bearing cast intact when a separate TMDB lookup finishes later.
    internal fun displayCast(enriched: List<CastMember>): List<CastMember> = when {
        enriched.isNotEmpty() && castCredits.none { it.character != null } -> enriched
        castCredits.isNotEmpty() -> castCredits
        else -> cast.mapIndexed { index, name -> CastMember(-(index + 1), name, null, null) }
    }

    internal val hasManualTrailer: Boolean get() = trailerYouTubeId != null || directTrailer?.accepts(this) == true

    internal fun manualDirectTrailer(languages: List<String>): Playable? = directTrailer?.playable(this, languages)

    // A peer's episode list belongs only to this detail request. Copying or serialising the
    // model must not turn its manual choices into history, completion or autoplay evidence.
    @Transient private var episodeChoices: (() -> List<Episode>)? = null
    internal val supplementalEpisodes: List<Episode> get() = episodeChoices?.invoke().orEmpty()
    internal val hasEpisodeChoices: Boolean get() = episodeChoices != null
    internal fun withEpisodeChoices(current: () -> List<Episode>): MetaDetail =
        copy().also { it.episodeChoices = current }

    /** A pending automatic handoff may see a progress-only refresh while waiting on the preload. */
    internal fun sameEpisodeProgress(live: MetaDetail?, outgoing: String?): Boolean {
        if (live == null || outgoing == null || live.libraryItem?.videoId != outgoing ||
            hasEpisodeChoices || live.hasEpisodeChoices || videos !== live.videos) return false
        return copy(libraryItem = live.libraryItem) == live
    }

    // A library tick can see a newer stream page. Keep the displayed description and its
    // manual-only status until this screen makes a new metadata request.
    internal fun refreshingLibrary(fresh: MetaDetail): MetaDetail {
        val choices = episodeChoices ?: run {
            // A library projection can decode a new list of the same rows on each progress tick.
            // Preserve the displayed inventory's identity only for an exact, ordinary refresh.
            if (fresh.id == id && fresh.type == type && !fresh.hasEpisodeChoices &&
                videos !== fresh.videos && videos == fresh.videos) return fresh.copy(videos = videos)
            return fresh
        }
        if (fresh.id != id || fresh.type != type) return this
        return copy(libraryItem = fresh.libraryItem, watchedVideoIds = fresh.watchedVideoIds)
            .also { it.episodeChoices = choices }
    }

    /// All episodes ordered (season, then episode, then id) across EVERY season -- the list handed to
    /// the player so auto-advance rolls past the season boundary. Mirrors Apple
    /// `CoreMetaItem.orderedEpisodes`.
    val orderedEpisodes: List<Episode> get() = videos.orderedBySeasonEpisode

    /// A PROVISIONAL playback duration in seconds parsed from the human [runtime] string ("60 min",
    /// "1h 32m", "92 min", "2:05:00"). Used by community trickplay to key + start capture before the
    /// player emits its real duration. Mirrors Apple `CoreMetaItem.runtimeSeconds` (same clamps: a
    /// garbage value yields null, each field caps at 24h, the total is finite/positive and clamped to a
    /// 24h ceiling). Returns null when no number can be read.
    val runtimeSeconds: Double? get() = parseRuntimeSeconds(runtime)

    companion object {
        private const val MAX_SECONDS = 86_400.0

        /// A minimal placeholder meta for a title whose Cinemeta meta is nil (a brand-new/unreleased
        /// title: the `tt` exists at TMDB but is not yet in Cinemeta). The detail page is driven
        /// entirely by this meta, so a nil meta used to leave an empty hero AND block the sources list.
        /// This synthesizes just enough (id, type, name, and Stremio's standard metahub-by-tt
        /// backdrop/logo) so the hero paints and the stream request can still fire on the `tt`. Mirrors
        /// Apple `CoreMetaItem.placeholder`.
        fun placeholder(id: String, type: MediaType, name: String): MetaDetail {
            val isTt = id.startsWith("tt")
            return MetaDetail(
                id = id,
                type = type,
                name = name,
                background = if (isTt) "https://images.metahub.space/background/big/$id/img" else null,
                logo = if (isTt) "https://images.metahub.space/logo/medium/$id/img" else null,
            )
        }

        /// Extract a YouTube video id from a watch / share / embed URL (or a bare 11-char id). Mirrors
        /// Apple `CoreMetaItem.youTubeID(from:)`.
        fun youTubeId(from: String): String? {
            val trimmed = from.trim()
            runCatching { java.net.URI(trimmed) }.getOrNull()?.let { uri ->
                val host = uri.host?.lowercase()
                if (host != null) {
                    if (host.contains("youtu.be")) {
                        val id = uri.path.trimStart('/').substringAfterLast('/')
                        return id.ifBlank { null }
                    }
                    if (host.contains("youtube.com")) {
                        val query = uri.query.orEmpty()
                        val v = query.split('&')
                            .firstOrNull { it.startsWith("v=") }
                            ?.removePrefix("v=")
                        if (!v.isNullOrEmpty()) return v
                        // /embed/<id>, /shorts/<id>, /v/<id>
                        val last = uri.path.trimStart('/').substringAfterLast('/')
                        return last.ifBlank { null }
                    }
                }
            }
            // Bare 11-character YouTube id.
            val idChars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
            if (trimmed.length == 11 && trimmed.all { it in idChars }) return trimmed
            return null
        }

        /// Port of Apple `CoreMetaItem.runtimeSeconds`: parse "h:mm:ss"/"mm:ss" colon form first, then
        /// the "1h 32m" / "92 min" word form. All arithmetic is in Double and every field is capped so a
        /// garbage value ("3000000000000000:00:00") yields null instead of overflowing or poisoning the
        /// duration bucket.
        internal fun parseRuntimeSeconds(runtime: String?): Double? {
            val r = runtime?.lowercase() ?: return null
            fun field(raw: String): Double? {
                val n = raw.trim().toDoubleOrNull() ?: return null
                return if (n.isFinite() && n in 0.0..MAX_SECONDS) n else null
            }
            fun finalize(seconds: Double): Double? {
                if (!seconds.isFinite() || seconds <= 0.0) return null
                return minOf(seconds, MAX_SECONDS)
            }
            if (r.contains(':')) {
                val parts = r.split(':').mapNotNull { field(it) }
                if (parts.size == 3) return finalize(parts[0] * 3600 + parts[1] * 60 + parts[2])
                if (parts.size == 2) return finalize(parts[0] * 60 + parts[1])
            }
            // "1h 32m" / "1 h 32 min" form: sum hours + minutes when an explicit hour marker is present.
            var totalMinutes = 0.0
            var matched = false
            val tokens = Regex("(\\d+)\\s*([a-z]*)").findAll(r)
            for (token in tokens) {
                val n = token.groupValues[1].toDoubleOrNull() ?: break
                if (n < 0 || n > MAX_SECONDS) return null
                val unit = token.groupValues[2]
                if (unit.startsWith("h")) {
                    totalMinutes += n * 60
                } else {
                    totalMinutes += n // bare number or "min" -> minutes
                }
                matched = true
            }
            if (!matched) return null
            return finalize(totalMinutes * 60)
        }
    }
}

/// The engine's saved library entry for the open title (`meta_details.libraryItem`, a `LibraryItem`
/// mirroring the Apple `CoreCWItem` shape). Drives three things on Detail: whether the Add-to-Library
/// chip reads "saved" ([removed]/[temp] both false), the movie-level watched dot ([timesWatched] > 0,
/// matching Apple's `isWatched`), and the series resume target ([videoId]/[timeOffsetMs] against
/// [MetaDetail.watchedVideoIds], see `DetailViewModel.primaryEpisode`).
data class LibraryItemInfo(
    val id: String?,
    val removed: Boolean,
    val temp: Boolean,
    val videoId: String?,
    val timeOffsetMs: Long,
    val durationMs: Long,
    val timesWatched: Int,
    /// Engine watched-bookkeeping: `flaggedWatched` (movies) flips to 1 when a movie is marked/played
    /// to the end. Defaults to 0 for older/sparser entries that omit it. Mirrors Apple
    /// `CoreLibState.flaggedWatched`; feeds the Continue-Watching finished-prune ([cwItemIsFinished]).
    val flaggedWatched: Int = 0,
) {
    /// Present in the library proper (not a bare watched-marker temp entry, not soft-removed).
    val savedToLibrary: Boolean get() = !removed && !temp

    /// Movie-level watched flag (a movie has no per-video ticks), matching Apple's
    /// `CoreCWItem.isWatched` (`state.timesWatched > 0`).
    val isWatched: Boolean get() = timesWatched > 0

    /// 0f..1f watch progress for a title with no episodes (a movie), or null when unknown/zero -- the
    /// same math as [com.vortx.android.engine.EngineState]'s Continue Watching progress.
    val progress: Float?
        get() {
            if (durationMs <= 0L || timeOffsetMs <= 0L) return null
            return (timeOffsetMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f)
        }

    /// The saved resume position in whole seconds (`timeOffset` is ms), so the detail primary button
    /// can read "Resume 1:03". 0 when nothing has been played. Mirrors Apple `CoreCWItem.resumeSeconds`.
    val resumeSeconds: Double get() = maxOf(0.0, timeOffsetMs / 1000.0)

    /// The formatted resume affordance for the detail primary button, or null when nothing to resume
    /// (mirrors Apple `CoreCWItem.resumeSeconds` -> `resumeTimecode`).
    val resumeLabel: String? get() = resumeTimecode(resumeSeconds)
}

/** Opaque process-local object. The repository creates a new one for each owner and installed configuration. */
class SourceInstallation internal constructor(
    internal val usenetRouteSlot: String? = null,
    internal val serviceRoutes: com.vortx.android.usenet.AddonUsenetSelection? = null,
)

/** Menu-only metadata. Never a media input, a delivery header or a durable playback grant. */
data class StreamSubtitle(
    val id: String,
    val url: String,
    val lang: String,
    val label: String?,
    val forced: Boolean,
    internal val installation: String,
) {
    override fun toString(): String = "StreamSubtitle(lang=$lang)"

    internal companion object {
        fun installation(base: String): String = java.security.MessageDigest.getInstance("SHA-256")
            .digest(base.toByteArray(Charsets.UTF_8)).toHexString()
    }
}

/// A single playable source for a title, mirroring the engine's `CoreStream`. The UI shows
/// [addon] (which add-on returned it), the human [title]/[description] the add-on wrote, and the
/// [quality] tier the ranking derived. [isTorrent] flips the row icon and adds a TORRENT badge,
/// matching the tvOS source list.
data class StreamSource(
    val id: String,
    val addon: String,
    val title: String,
    val description: String? = null,
    val quality: String? = null,
    val isTorrent: Boolean = false,
    /// True for a DIRECT-PLAY copy resolved from the user's own media server (Plex / Jellyfin / Emby). The
    /// ranker gives these their own top tier (direct-play from your own box is instant + the original file),
    /// the Android analogue of the Apple `CoreStream.vortxProvider` provenance marker. The opaque [id]
    /// carries no transport credentials and cannot authorise playback.
    val isMediaServer: Boolean = false,
    /// The engine's `StreamSource` (`#[serde(untagged)]` + flattened) fields, decoded optionally so a
    /// stream missing any of them (every torrent/direct/YouTube source) still parses. Mirror of Apple
    /// `CoreStream`: [url] direct/debrid link, [ytId] YouTube source, [infoHash]/[fileIdx] torrent,
    /// [externalUrl] hand-off link, [nzbUrl]/[fileMustInclude] the native USENET source fields (an `.nzb`
    /// link resolved through a usenet-capable debrid account (TorBox), plus an optional regex picking the
    /// video inside a multi-file download).
    val url: String? = null,
    val ytId: String? = null,
    val infoHash: String? = null,
    val fileIdx: Int? = null,
    val externalUrl: String? = null,
    val nzbUrl: String? = null,
    /// The authoritative NZB md5 supplied by the Usenet source emitter. This is separate from [infoHash],
    /// which remains torrent-only provenance. Null falls back to deriving an identifier from [nzbUrl].
    val usenetKnownHash: String? = null,
    val fileMustInclude: String? = null,
    /// VortX provenance marker: the server UUID on a synthetic MEDIA-SERVER stream, null on every
    /// engine-decoded stream. The STRUCTURAL, text-independent classification hook mirroring Apple
    /// `CoreStream.vortxProvider`. [isMediaServer] remains the ranker's tiering flag; this carries the
    /// provenance id alongside it for the media-server play path.
    val vortxProvider: String? = null,
    /** Explicit trust provenance for executable Community-JS network output. */
    val communityJsTransport: Boolean = false,
    /// Per-stream `behaviorHints` (`CoreStreamBehaviorHints`): [bingeGroup] is the auto-advance key (two
    /// streams sharing it are the same source across episodes, so Next keeps the same quality/add-on);
    /// [filename] is the real file name; [notWebReady] flags a stream a plain HTML5 player can't handle.
    val bingeGroup: String? = null,
    val filename: String? = null,
    val videoHash: String? = null,
    val videoSize: Long? = null,
    val notWebReady: Boolean? = null,
    /// Per-stream HTTP request headers (`behaviorHints.proxyHeaders.request`): some add-ons front CDNs
    /// that 403 without a specific Referer / User-Agent. Decoded by the engine stream mapping
    /// (EngineState.parseStream) and carried onto [Playable.headers] at resolve time so both player
    /// engines and the download worker send them. Mirrors Apple `CoreStream.requestHeaders`.
    val requestHeaders: Map<String, String> = emptyMap(),
    /** External sidecar subtitle URLs returned by a source provider. */
    val externalSubtitles: List<String> = emptyList(),
    /** Structured sidecars preserve provider-specific request metadata without changing URL-only callers. */
    val externalSubtitleTracks: List<ExternalSubtitle> = emptyList(),
    /** Opaque repository-issued attribution. Never a credential or media URL. */
    val nativePlaybackToken: String? = null,
    /** Ordered addon NZB mirrors and NNTP URLs. Transient only; may contain configured credentials. */
    val nzbUrls: List<String> = emptyList(),
    val usenetServers: List<String> = emptyList(),
    /**
     * Transient list-only cache evidence, stamped with the process-monotonic provider event revision after
     * real current-owner torrent hits. Consumers require the SAME current event revision (not the secure
     * vault revision). Never provider-decoded, persisted, inferred from text, or used as play authority.
     */
    @Transient val accountConfirmedCacheRevision: Long? = null,
    @Transient val sourceInstallation: SourceInstallation? = null,
    @Transient val measurement: SourceMeasurement? = null,
    @Transient internal val serverDecoderRow: String? = null,
    // Issued only after a community script was admitted for this viewer and exact request.
    @Transient internal val communityJsAdmission: ((StreamSource) -> Boolean)? = null,
    @Transient internal val streamSubtitles: List<StreamSubtitle> = emptyList(),
    @Transient val archive: Archive? = null,
    @Transient internal val liveEvidence: Boolean = false,
    @Transient internal val liveAliases: Set<String> = emptySet(),
) {
    /** Refusal only. No volume handles, playback metadata or add-on filters. */
    data class Archive(val ordinal: Int, val member: Int?, val lengths: List<Long?>)
    val isFeatureCandidate: Boolean get() = archive == null && !isYouTubeTrailer
    val archiveNotice: String? get() = archive?.let { "$addon · ${it.ordinal + 1} · $title\n$description" }

    internal val hasServerDecoders: Boolean get() = isMediaServer && !nativePlaybackToken.isNullOrBlank() &&
        !vortxProvider.isNullOrBlank() && serverDecoderRow == id

    // Some wire readers coerce strings and fractions to an index. Only an explicit integer can
    // identify a file for list comparisons. Outside the constructor so this never changes row identity.
    @Transient internal var indexedTorrentEvidence: Int? = null
        private set

    internal fun withDeclaredIndex(value: Any?): StreamSource = apply {
        if (isTorrent && fileIdx != null && fileIdx >= 0 &&
            ((value is Int && value == fileIdx) || (value is Long && value == fileIdx.toLong()))) {
            indexedTorrentEvidence = fileIdx
        }
    }

    internal fun withIndexedTorrentEvidence(from: StreamSource): StreamSource = apply {
        if (isTorrent && infoHash == from.infoHash && fileIdx == from.fileIdx)
            indexedTorrentEvidence = from.indexedTorrentEvidence
    }

    override fun toString(): String =
        "StreamSource(id=${if (isUsenet) "<usenet>" else id}, addon=$addon, title=$title, url=${redactedTransportUrl(url)}, " +
            "requestHeaderCount=${requestHeaders.size}, externalSubtitleCount=${externalSubtitleTracks.size})"

    /// A USENET stream: no direct [url] yet, but an `.nzb` link to resolve through a usenet-capable
    /// debrid account. Like a raw torrent, it needs resolution before it is playable. Kept mutually
    /// exclusive from [isTorrent] (which also requires `nzbUrl == null`) so a stream is classified as
    /// exactly one of torrent / usenet / direct. Mirrors Apple `CoreStream.isUsenet`.
    val isUsenet: Boolean get() = url == null && (!nzbUrl.isNullOrEmpty() || nzbUrls.isNotEmpty())

    val usenetUrls: List<String> get() = (listOfNotNull(nzbUrl) + nzbUrls).distinct()

    /// A bare YouTube source ([ytId], no [url]/[infoHash]): a trailer/clip from a trailer add-on, not a
    /// full feature stream. Playable via the `/yt` route but excluded from quality ranking + auto-pick.
    /// Mirrors Apple `CoreStream.isYouTubeTrailer`.
    val isYouTubeTrailer: Boolean get() = url == null && infoHash == null && !ytId.isNullOrEmpty()

    /// The bare YouTube id of an [isYouTubeTrailer] source-list stream, or null for any other stream, so
    /// the trailer-tap paths can resolve it the same way as the built-in Trailer chip. Mirrors Apple
    /// `CoreStream.youTubeTrailerID`.
    val youTubeTrailerId: String? get() = if (isYouTubeTrailer) ytId else null

    /// The unified playable URL for the non-torrent source kinds, mirroring Apple `CoreStream.playableURL`:
    /// a direct/debrid [url] plays as-is; a [isUsenet] stream is tappable only when a TorBox key can
    /// resolve it ([torBoxConfigured]); a [ytId] source plays through the trailer resolver's `/yt/{id}`
    /// route. Returns null for a raw torrent (Android resolves torrents through the debrid path in
    /// [com.vortx.android.data.CatalogRepository.resolve] rather than a local streaming-server loopback,
    /// which is not wired on Android) and when [torrentsDisabled] gates it out. This is the pure
    /// URL-construction half; the live resolve path applies its own debrid/torrent resolution.
    fun playableUrl(torBoxConfigured: Boolean, torrentsDisabled: Boolean = false): String? {
        if (archive != null) return null
        url?.let { return it }
        if (isUsenet && torBoxConfigured) usenetUrls.firstOrNull()?.let { return it }
        if (!ytId.isNullOrEmpty()) return "$TRAILER_RESOLVER_BASE/yt/$ytId"
        if (torrentsDisabled) return null
        // Raw torrent: no local streaming-server loopback on Android (see the resolve path).
        return null
    }

    companion object {
        /// The remote trailer resolver (mirrors Apple `StremioServer.trailerResolverBase`): a gated
        /// VortX edge host that returns a googlevideo URL for a YouTube id, working on every scheme.
        const val TRAILER_RESOLVER_BASE: String = "https://trailer.vortx.tv"
    }
}

class ExternalSubtitle(
    val url: String,
    headers: Map<String, String> = emptyMap(),
    val language: String? = null,
    val name: String? = null,
) {
    val headers: Map<String, String> = headers.toMap()

    // Credential rotation must invalidate enclosing StreamSource/StreamGroup equality so StateFlow
    // publishes the fresh transport metadata. Keep only a one-way fingerprint in the equality key.
    private val transportFingerprint = externalSubtitleTransportFingerprint(this.headers)

    override fun equals(other: Any?): Boolean = other is ExternalSubtitle &&
        url == other.url && language == other.language && name == other.name &&
        transportFingerprint == other.transportFingerprint

    override fun hashCode(): Int =
        31 * (31 * (31 * url.hashCode() + language.hashCode()) + name.hashCode()) + transportFingerprint.hashCode()

    override fun toString(): String =
        "ExternalSubtitle(url=${redactedTransportUrl(url)}, language=$language, name=$name, headerCount=${headers.size})"
}

/** Evidence from the exact result that created this row. Never populated by the add-on decoder. */
sealed class SourceMeasurement {
    /** Exact enclosure size from a direct indexer, never a measured video or evidence of availability. */
    internal data class Nzb(val bytes: Long?) : SourceMeasurement()

    internal data class File(
        val sourceId: String, val provider: String, val type: String, val height: Int, val bytes: Long,
        val durationMs: Long?, val durationTicks: Long?,
    ) : SourceMeasurement()

    internal data class Swarm(
        val hash: String, val observedMs: Long, val seeders: Long?, val ageSeconds: Long?,
        // Display only. Neither an unbound decoder result nor a stale row is a viewer's current observation.
        val currentViewer: (() -> Boolean)? = null,
        val currentPublication: (() -> Boolean)? = null,
    ) : SourceMeasurement()

    final override fun toString() = "SourceMeasurement"
}

private fun redactedTransportUrl(raw: String?): String? {
    if (raw == null) return null
    val parsed = runCatching { java.net.URI(raw) }.getOrNull() ?: return "<redacted-url>"
    val scheme = parsed.scheme ?: return "<local-path>"
    if (scheme.equals("file", ignoreCase = true)) return "file://<local>"
    val host = parsed.host ?: return "$scheme://<redacted>"
    val port = parsed.port.takeIf { it >= 0 }?.let { ":$it" }.orEmpty()
    return "$scheme://$host$port/<redacted>"
}

private fun externalSubtitleTransportFingerprint(headers: Map<String, String>): String {
    val digest = java.security.MessageDigest.getInstance("SHA-256")
    headers.entries.sortedWith(compareBy({ it.key }, { it.value })).forEach { (name, value) ->
        listOf(name, value).forEach { field ->
            val bytes = field.toByteArray(Charsets.UTF_8)
            digest.update(java.nio.ByteBuffer.allocate(Int.SIZE_BYTES).putInt(bytes.size).array())
            digest.update(bytes)
        }
    }
    return digest.digest().joinToString(separator = "") { byte -> "%02x".format(byte) }
}

/// Sources grouped by the add-on that returned them, mirroring `CoreStreamSourceGroup`. The detail
/// page renders one labeled block per group, best source first.
data class StreamGroup(
    val addon: String,
    val streams: List<StreamSource>,
    /// The add-on's transport base URL (`request.base`), the STABLE identity the per-profile
    /// disabled-add-on filter keys on (Apple `assembleStreamGroups`' `request.base` guard,
    /// CoreBridge.swift:984) -- [addon] is a display label (host string) and is not unique enough
    /// to filter by. Empty for a group whose request carried no base (kept, never filtered).
    val base: String = "",
    @Transient internal val pinOrigin: com.vortx.android.sources.SourcePinOrigin? = null,
    /// Presentation coordinates only. Never retain provider records removed by a filter.
    @Transient internal val addonSlot: Int = Int.MAX_VALUE,
    @Transient internal val addonPositions: List<Int> = emptyList(),
) {
    /// Exact configured transport identity, including configuration path/query. Never render or log it.
    /// Older local/synthetic groups without a base retain label-scoped identity; equal such labels cannot
    /// be distinguished until their producer supplies a stable base.
    val sourceInstanceId: String get() = base.ifEmpty { "label:$addon" }
}

/// A resolved, directly-playable handle for the player. The engine turns a [StreamSource] (which may
/// be a torrent infohash, a debrid lock, or an HTTP link) into one of these: a concrete [url] the
/// player can open plus the chrome metadata. For torrents the engine first hands the magnet to the
/// in-process streaming server and returns the server's local HLS/progressive URL here, so the player
/// only ever sees a real URL and never has to know how it was produced.
data class Playable(
    val url: String,
    /// What to show in the player title bar (the human source title, falling back to the meta name).
    val title: String,
    /// True when the engine resolved this through the streaming server (torrent/debrid), so the player
    /// can show a "buffering from source" affordance distinct from a plain network stall.
    val viaStreamingServer: Boolean = false,
    /// Resume position in milliseconds from per-profile watch history, or 0 to start from the top.
    val startPositionMs: Long = 0L,
    /// True for a raw torrent served by the on-device or explicitly chosen streaming server.
    /// The [PlayerEngineRouter] keeps torrents on libmpv (ExoPlayer cannot replay the torrent warm-up),
    /// and the mpv engine sizes its read-ahead down for a local stream, mirroring the Apple engine.
    val isTorrent: Boolean = false,
    /// Dolby Vision, flagged by stream ranking at selection time (a heuristic text parse, the only DV
    /// signal available pre-play). Routes to the ExoPlayer engine so its [DefaultRenderersFactory] can
    /// do the DV -> HEVC/AVC/AV1 codec fallback the panel actually supports (libmpv/gpu-next only
    /// tone-maps DV to SDR on Android). See [PlayerEngineRouter].
    val isDolbyVision: Boolean = false,
    /// Dolby Atmos / bitstream-passthrough audio, flagged at selection time. Routes to the ExoPlayer
    /// engine, whose [DefaultAudioSink] negotiates E-AC3-JOC/TrueHD passthrough against the device's
    /// [AudioCapabilities]; mpv's Android AO decodes to PCM instead. See [PlayerEngineRouter].
    val isAtmos: Boolean = false,
    /// Per-stream HTTP request headers (Stremio `behaviorHints.proxyHeaders`): some add-ons front CDNs
    /// that require a specific Referer or browser User-Agent. Applied by whichever engine plays the
    /// stream (mpv via `http-header-fields`, ExoPlayer via the data-source factory).
    val headers: Map<String, String> = emptyMap(),
    /// External sidecar subtitle URLs to mount alongside the video (add-on resolved subtitles). mpv
    /// mounts them via `sub-add`; the ExoPlayer path can attach them as side-loaded text tracks.
    val externalSubtitles: List<String> = emptyList(),
    val externalSubtitleTracks: List<ExternalSubtitle> = emptyList(),
    /** Selects the public-only, origin-scoped transport for executable Community-JS output. */
    val communityJsTransport: Boolean = false,
    /// The provider-agnostic content identity for external progress sync (Trakt / SIMKL scrobble). Null
    /// for a source with no resolvable id (a pasted magnet, a kitsu-only catalog) or for the offline
    /// preview, in which case the player simply does not scrobble. Attached by
    /// [com.vortx.android.ui.viewmodel.DetailViewModel] at play time (the one place that knows the
    /// meta id + chosen episode); [com.vortx.android.integrations.ScrobbleService] consumes it on the
    /// play/pause/stop transitions. Mirrors the Apple `ExternalMediaRef`.
    val mediaRef: MediaRef? = null,
    /** Exact selected catalog video ID for encrypted party matching; never sent to the relay in clear. */
    val watchPartyVideoId: String? = null,
    /// A SECOND, audio-only URL to merge with [url] at load, non-null ONLY for a client-resolved YouTube
    /// trailer whose modern InnerTube answer is ADAPTIVE (a video-only leg + a separate audio leg, the
    /// norm at every height on the app clients). The mpv engine mounts it via `audio-add`; the ExoPlayer
    /// engine merges it via `MergingMediaSource`. Null for every other source (a muxed trailer, the worker
    /// fallback, and every non-trailer stream carry a single [url]). Mirrors Apple `Resolved.audioURL` /
    /// the `MPVMetalViewController` `--audio-files` sidecar.
    val audioUrl: String? = null,
    /// The exact User-Agent googlevideo bound the trailer URLs to (the InnerTube client that MINTED them:
    /// ANDROID_VR / ANDROID / IOS / TVHTML5). googlevideo answers 403 if [url]/[audioUrl] is replayed with
    /// a different UA, so BOTH engines and the loopback range-proxy MUST send this exact UA for both legs.
    /// Non-null only for a client-resolved (googlevideo) trailer; null lets each engine keep its own default
    /// UA. This is the UA/URL lockstep the trailer path depends on. Mirrors Apple
    /// `YouTubeDirectResolver.googlevideoUserAgent`, but per-resolve (the winning client varies on Android).
    val userAgent: String? = null,
    /// True for a trailer (client-resolved OR worker fallback). A trailer must NOT scrobble, auto-add to
    /// the library, or write a resume position (it is not the feature), so the shell gates those side
    /// effects on `!isTrailer`. It also gives the mpv engine the short read-ahead a trailer wants. Mirrors
    /// the Apple trailer player, which plays trailers through dedicated (non-library) player instances.
    val isTrailer: Boolean = false,
    /// The EXPECTED runtime of the title being played, in milliseconds, read from catalog metadata
    /// ([MetaDetail.runtimeSeconds], the parsed Cinemeta/TMDB "45 min" / "2h 08m" string) at resolve
    /// time by [com.vortx.android.ui.viewmodel.DetailViewModel]. 0 = unknown (ad-hoc plays, local
    /// downloads, live streams, trailers). The player's bad-source verdict compares the FILE's real
    /// demuxed duration against this: a file implausibly shorter than the expected runtime (a removed
    /// episode's ~10s debrid junk/sample file) is a WRONG FILE, never a finished episode, so reaching
    /// its EOF must not mark the episode watched or fire the next-episode auto-advance.
    val expectedDurationMs: Long = 0L,
    /// True when the viewer EXPLICITLY picked this exact source from the bad-source MANUAL fallback
    /// (the splash shown after the auto-retry ladder exhausted). A deliberate, warned choice must
    /// PLAY, so the player suppresses the runtime-mismatch auto-verdict (the pause + error surface +
    /// another ladder round) for it -- otherwise a title whose catalog runtime overshoots the real
    /// file (a short special under a "45 min" show) could never be played at all. The never-poison
    /// gates are NOT suppressed: a junk-length file still cannot mark watched, scrobble a watch, or
    /// feed the community pool, forced or not.
    val userForcedSource: Boolean = false,
    /// Now-Playing artwork URL for the system media session / lockscreen card (the episode still, else
    /// the title poster). Decoded off-thread by [com.vortx.android.player.PlayerMediaSession]; null when
    /// none is known (an ad-hoc link, a download without art), in which case the card shows no artwork.
    /// Mirrors the Apple `NowPlayingCenter` artwork, which the player fills from the same catalog art.
    val posterUrl: String? = null,
    /// True when this is a LIVE / durationless stream (a TV channel, an events feed). The system session
    /// gates its transport on this (a live stream never reports a real duration, so seek commands are
    /// withheld and the session must not sit in a permanent BUFFERING state). Mirrors the Apple
    /// `NowPlayingPolicy.effectivelyLive`. Default false keeps every VOD stream unchanged.
    val isLive: Boolean = false,
    /// The human episode title for a series play ("Ozymandias"), used as the Now-Playing TITLE line so the
    /// lockscreen shows the episode, not the show. Null for a movie / live / trailer. The show name rides
    /// [MediaRef.title]; the SxxEyy tag is derived from [MediaRef]. Mirrors Apple's Now-Playing metadata.
    val episodeTitle: String? = null,
    /// Immutable identity for a LOCAL playback session (an offline download), bound by
    /// [DownloadRecord.localPlayable] before the shell ever sees the playable: owner/profile, content +
    /// video ids, type, season/episode, title/poster, resume identity, and source provenance. Null for
    /// every streamed / ad-hoc / trailer source, which carry their identity in [mediaRef] instead.
    /// Audit AND-DL-01: without it a local play had NO identity of its own, so progress, watched marks,
    /// scrobbles, and auto-next fell back to whatever title the resident engine surface held -- stream A,
    /// then play downloaded B, and A's row moved. Consumers of local sessions must read THIS, never
    /// ambient engine state; see [PlaybackContext].
    val playbackContext: PlaybackContext? = null,
    val downloadedPlaybackAdmission: com.vortx.android.downloads.DownloadedPlaybackAdmission? = null,
    /** Ephemeral producer ownership for a progressive local source. Never serialized or logged. */
    val playbackLease: AutoCloseable? = null,
    /** Subtitle lookup must use this file's hints even after a source or player switch. */
    val subtitleMetadata: SubtitleRequestMetadata = SubtitleRequestMetadata(),
    /** Exact device-selected torrent route, carried by its resolver only; never restored from an add-on URL. */
    val streamingServerRoute: com.vortx.android.engine.StreamingServerRoute? = null,
    /// The remembered resolution floor an AUTOMATIC binge pick was chosen against. Non-null only for an
    /// automatically picked next episode of a series with a recorded floor; the player checks the decoded
    /// size against it once at the first frame ([com.vortx.android.player.BingeQualityAdmission]). Manual
    /// picks, in-player source switches, movies and trailers carry null, so they are never judged.
    val bingeQualityFloor: Int? = null,
    /** Real decoded lines from the preceding accepted mount. Width classes cannot lower this bound. */
    val bingeMeasuredHeight: Int? = null,
    /** Cross-load preference for automatic continuations only. Never persist engine track ids. */
    @Transient val inheritedAudioIntent: com.vortx.android.player.PlaybackAudioIntent? = null,
    /** Preserved by a host copy, unique to one resolved player. Never persisted or logged. */
    @Transient val mountIdentity: Any? = null,
    /// The final media URL a prepared next episode's probe captured for exactly [url] (Apple
    /// `PreparedTransport`). Only libmpv opens it, only for a headerless link, and falls back once to [url] if
    /// it fails before the first frame. [url] stays the identity for progress, scrobble, sticky source, history
    /// and subtitles. In memory only: never persisted, synced or logged, and left out of [toString].
    val transportUrl: String? = null,
    /// When [transportUrl] was captured (the [com.vortx.android.player.warm.PreparedTransportPolicy] clock), so a
    /// prefetch arm that froze it can age it out like any capture. In memory only, like [transportUrl].
    val transportResolvedAtMs: Long? = null,
    /// Opaque, in-memory proof for the provider file accepted by this player. Not logged or synced.
    val providerRenewal: com.vortx.android.debrid.ProviderRenewal? = null,
    private val providerAdmission: (() -> Boolean)? = null,
    /** Timing reads only. Never persisted or used for progress, tracking or contributions. */
    @Transient val skipIdentity: com.vortx.android.skip.MountedSkipIdentity? = null,
    @Transient internal val contentAdvisories: com.vortx.android.advisories.ContentAdvisories? = null,
    @Transient internal val trackFacts: TrackTitleFacts? = null,
    @Transient val torrentObservation: com.vortx.android.engine.LocalTorrentObservation? = null,
    @Transient val liveProgramme: com.vortx.android.iptv.LiveProgrammeAccess? = null,
    /** Bound once before launch and retained across decoder changes. Never serialized or restored. */
    @Transient val privateSession: com.vortx.android.player.PrivatePlaybackSession? = null,
    /** Recheck only when publishing a new selection. A playing file outlives a ranking change. */
    @Transient private val selectionAdmission: (() -> Boolean)? = null,
    @Transient internal val torrentFile: com.vortx.android.debrid.TorrentPlayback? = null,
) {
    internal val existingTorrent get() = torrentFile?.existing
    internal fun selectionIsCurrent(): Boolean =
        runCatching { selectionAdmission?.invoke() != false }.getOrDefault(false)

    internal fun providerIsCurrent(): Boolean =
        privateSession?.alive != false && runCatching { providerAdmission?.invoke() != false }.getOrDefault(false)

    override fun toString(): String =
        "Playable(url=${redactedTransportUrl(url)}, title=$title, viaStreamingServer=$viaStreamingServer, " +
            "isTorrent=$isTorrent, headerCount=${headers.size}, externalSubtitleCount=${externalSubtitleTracks.size}, " +
            "communityJsTransport=$communityJsTransport)"
}

/// Provider-agnostic description of the title being scrobbled, resolved ONCE at play time and handed to
/// every connected external-sync provider (Trakt, SIMKL), each of which maps it to its own id bag.
/// Mirrors the Apple `ExternalMediaRef` (app/SourcesShared/ExternalScrobbleProvider.swift): the
/// preferred identity is the IMDb `tt…` id (of the movie, or of the SHOW for a series episode), with a
/// numeric TMDB id as the fallback for a tmdb-only catalog play.
data class MediaRef(
    /// True for a series episode (movie-vs-episode payload shape), false for a movie.
    val isSeries: Boolean,
    /// The resolved IMDb `tt…` id (movie, or show for a series episode). Preferred identity.
    val imdb: String? = null,
    /// Numeric TMDB id fallback, used when no `tt` id could be resolved.
    val tmdb: Int? = null,
    /// 1-based season number for a series episode (null for movies).
    val season: Int? = null,
    /// 1-based episode number for a series episode (null for movies).
    val episode: Int? = null,
    /// Human title, sent as a soft hint only (providers match on ids).
    val title: String? = null,
    /// Release year hint (optional).
    val year: Int? = null,
) {
    /// True when this ref carries at least one usable id; a ref with neither is dropped by the service.
    val hasUsableId: Boolean get() = !imdb.isNullOrEmpty() || tmdb != null
}
