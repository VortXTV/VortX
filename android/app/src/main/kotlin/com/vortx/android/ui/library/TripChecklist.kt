package com.vortx.android.ui.library

import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.collection
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.browseRelease
import com.vortx.android.model.orderedBySeasonEpisode
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset

internal enum class TripState { WATCHED, READY, PENDING, CHECK_DOWNLOADS, UNRELEASED, REVIEW }

internal data class TripTarget(
    val state: TripState, val remainingBytes: Long?, val episode: Episode? = null, val movie: MetaItem? = null,
    val size: Long? = null,
)

internal fun tripMaySuggest(
    detail: MetaDetail, route: String, selected: TripTarget?, collection: Boolean, rows: List<DownloadRecord>,
): Boolean {
    if (detail.type == MediaType.SERIES) return selected?.episode != null && selected.state == TripState.REVIEW
    if (detail.type != MediaType.MOVIE || detail.libraryItem?.isWatched == true) return false
    if (collection && (selected?.movie == null || selected.state != TripState.REVIEW)) return false
    val keys = setOf(tripMovieKey(detail.id), tripMovieKey(route))
    return rows.none { it.type == "movie" && tripMovieKey(it.contentId) in keys }
}

private fun TripEntry?.state(existing: Boolean) = when {
    this != null -> if (pending) TripState.PENDING else TripState.READY
    existing -> TripState.CHECK_DOWNLOADS
    else -> TripState.REVIEW
}

/** Plan the first N unwatched episodes, including copies already held. Never step over a
 * blocked or oversized item to propose a later one outside this window. */
internal fun tripEpisodes(
    detail: MetaDetail, excluded: Set<String>, rows: List<DownloadRecord>, inventory: TripInventory,
    rule: TripRule, nowMs: Long,
): List<TripTarget> {
    if (detail.type != MediaType.SERIES || detail.hasEpisodeChoices || detail.id.isBlank()) return emptyList()
    val videos = detail.videos
    val ids = videos.groupingBy { it.id }.eachCount()
    val coordinates = videos.groupingBy { it.season to it.episode }.eachCount()
    val now = Instant.ofEpochMilli(nowMs)
    val existing = rows.filter { it.type == "series" && it.contentId == detail.id }
        .groupBy { it.season to it.episode }
    val desired = videos.orderedBySeasonEpisode.asSequence().filter { episode ->
        val released = episode.browseRelease()
        val dated = if (released != null) released <= now else rule.keep == 0 && episode.released.isNullOrBlank()
        val standard = episode.id == "${detail.id}:${episode.season}:${episode.episode}"
        val absolute = detail.id.startsWith("kitsu:") && episode.season == 1 && episode.id == "${detail.id}:${episode.episode}"
        dated && (standard || absolute) && episode.hasExplicitSeason && episode.hasExplicitEpisode &&
            episode.season > 0 && episode.episode > 0 && ids[episode.id] == 1 &&
            coordinates[episode.season to episode.episode] == 1 && episode.id !in detail.watchedVideoIds &&
            episode.id !in excluded && !episode.shuffleBlocked
    }.take(if (rule.keep > 0) rule.keep else Int.MAX_VALUE).map { episode ->
        val copies = existing[episode.season to episode.episode].orEmpty()
        val entry = copies.firstNotNullOfOrNull { row ->
            inventory.byId[row.id]?.takeIf { row.videoId == episode.id }
        }
        TripTarget(entry.state(copies.isNotEmpty()), null, episode = episode, size = entry?.bytes)
    }.toList()
    var budget = rule.gigabytes * TRIP_GB
    for (target in desired) {
        if (target.state == TripState.REVIEW) continue
        if (target.size == null || target.size > budget) return desired
        budget -= target.size
    }
    return desired.map { it.copy(remainingBytes = budget) }
}

/** Typed IDs only. An unresolved catalogue film stays reviewable without claiming its
 * watch state or treating a same-named file as a match. */
internal fun tripMovies(
    detail: MetaDetail, guide: FilmWatchOrders.Match?, remote: CollectionClient.MovieCollection?,
    rows: List<DownloadRecord>, inventory: TripInventory, nowMs: Long,
): List<TripTarget> {
    if (detail.type != MediaType.MOVIE || detail.id.isBlank()) return emptyList()
    val collection = if (guide != null) {
        if (detail.id !in guide.current.aliases || guide != detail.filmGuide) return emptyList()
        guide.collection(release = true)
    } else remote?.takeIf { it.postPlayOrigin == detail.id } ?: return emptyList()
    val today = Instant.ofEpochMilli(nowMs).atZone(ZoneOffset.UTC).toLocalDate()
    val parts = collection.parts
    if (parts.size < 2 || parts.count { it.id == collection.currentPartId } != 1 ||
        parts.distinctBy { it.id }.size != parts.size || parts.any { it.type != MediaType.MOVIE }) return emptyList()
    val links = guide?.films(true)?.associateBy { it.imdb }.orEmpty()
    val existing = rows.filter { it.type == "movie" }.groupBy { tripMovieKey(it.contentId) }
    return parts.map { part ->
        val link = links[part.id]
        val current = part.id == collection.currentPartId
        val aliases = buildSet {
            add(part.id)
            if (link != null) addAll(link.aliases)
            if (current) add(detail.id)
        }
        val copies = aliases.map(::tripMovieKey).distinct().flatMap { existing[it].orEmpty() }
        val entry = copies.firstNotNullOfOrNull { inventory.byId[it.id] }
        val released = if (link == null) part.previewRelease?.let {
            runCatching { !LocalDate.parse(it).isAfter(today) }.getOrDefault(false)
        } == true else link.year <= today.year
        val state = when {
            part.watched || current && detail.libraryItem?.isWatched == true -> TripState.WATCHED
            !released -> TripState.UNRELEASED
            else -> entry.state(copies.isNotEmpty())
        }
        TripTarget(state, null, movie = part, size = entry?.bytes)
    }
}
