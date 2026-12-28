package com.vortx.android.iptv

import com.vortx.android.home.GroupPreview
import com.vortx.android.home.ReleaseEvent
import com.vortx.android.home.agreesWithReleaseEpisode
import com.vortx.android.home.agreesWithReleaseMovie
import com.vortx.android.home.releaseAllowed
import com.vortx.android.home.releaseIdentity
import com.vortx.android.model.MediaType
import java.time.Instant
import java.time.ZoneId
import org.json.JSONObject

/** An event ID identifies the airing, not the film or episode. Require separate title evidence. */
internal fun JSONObject.releaseProgrammeKey(): String? {
    if (!releaseAllowed(onDemand = false)) return null
    fun field(key: String) = (opt(key) as? String)?.takeIf { it.isNotBlank() && it == it.trim() }
    fun agrees(expected: String?, vararg keys: String) = keys.all { key ->
        !has(key) || (expected != null && field(key) == expected)
    }
    val episode = field("episodeId") ?: field("episode_id")
    val series = field("seriesId") ?: field("series_id")
    val movie = field("movieId") ?: field("movie_id") ?: field("imdbId")?.takeIf { opt("type") == "movie" }
    val parent = if (episode != null) series ?: episode.substringBeforeLast(':', "").substringBeforeLast(':', "")
        else movie ?: return null
    if (!agrees(parent, "metaId", "meta_id", "imdbId", "imdb_id", "titleId", "title_id") ||
        !agrees(episode, "episodeId", "episode_id") ||
        !agrees(parent.takeIf { episode != null }, "seriesId", "series_id") ||
        !agrees(parent.takeIf { episode == null }, "movieId", "movie_id")) return null
    fun matches(value: String?, vararg keys: String) = keys.all { key ->
        !has(key) || (value != null && (opt(key) as? Number)?.toString() == value)
    }
    val seasonNumber = episode?.substringBeforeLast(':')?.substringAfterLast(':')
    val episodeNumber = episode?.substringAfterLast(':')
    if (!matches(seasonNumber, "season", "seasonNumber", "season_number") ||
        !matches(episodeNumber, "episode", "episodeNumber", "episode_number")) return null
    val type = if (episode == null) MediaType.MOVIE else MediaType.SERIES
    if (opt("type") == "movie" && type != MediaType.MOVIE ||
        opt("type") in setOf("series", "episode") && type != MediaType.SERIES) return null
    if (episode == null && !agreesWithReleaseMovie(parent)) return null
    if (episode != null && !agreesWithReleaseEpisode(parent, episode, seasonNumber?.toIntOrNull() ?: return null,
            episodeNumber?.toIntOrNull() ?: return null)) return null
    return releaseIdentity(type, parent, episode)
}

/** A short-lived projection of schedules the viewer already opened in the guide. No loader or URL. */
internal class ReleaseProgrammes {
    private class Entry(val received: Long, val rows: List<LiveGuideProgramme>)
    private val stations = linkedMapOf<String, Entry>()
    private var publication: Any? = null

    @Synchronized
    fun update(board: Any, station: LiveGuideChannel, rows: List<LiveGuideProgramme>?, now: Long) {
        if (publication !== board) {
            publication = board
            stations.clear()
        }
        val key = station.stationKey
        stations.remove(key)
        if (rows == null || station.guideIdentityDisputed || station.scheduleDisabled || !GroupPreview.publicLabel(station.name)) return
        val unique = rows.groupingBy { it.occurrence }.eachCount()
        val starts = rows.groupingBy { it.startMs }.eachCount()
        val admitted = rows.filter { show ->
            show.releaseKey != null && show.occurrence?.station == key && unique[show.occurrence] == 1 &&
                show.stationKey == key && !show.displayOnly && !show.ambiguousSlot && show.knownEnd &&
                show.startMs > 0 && show.endMs > now && show.startMs < show.endMs &&
                starts[show.startMs] == 1 && starts[show.endMs] == 1 &&
                show.startMs % 1000 == 0L && show.endMs % 1000 == 0L
        }.take(256)
        if (admitted.isEmpty()) return
        if (stations.size == 128) stations.remove(stations.keys.first())
        stations[key] = Entry(now, admitted)
    }

    @Synchronized
    fun matches(
        board: Any, channel: LiveGuideChannel, event: ReleaseEvent, zone: ZoneId, now: Long, edits: GuideEdits = GuideEdits(),
    ): List<LiveGuideProgramme> {
        val adjustment = edits.stations[channel.stationKey]
        if (adjustment?.listing != null || (adjustment?.minutes ?: 0) != 0 ||
            (edits.sources.isNotEmpty() && channel.guideSource in edits.sources)) return emptyList()
        if (publication !== board || channel.guideIdentityDisputed || channel.scheduleDisabled || event.programmeKey == null)
            return emptyList()
        val entry = stations[channel.stationKey] ?: return emptyList()
        if (now - entry.received !in 0L until 15 * 60_000L) return emptyList()
        return entry.rows.filter { show ->
            show.releaseKey == event.programmeKey && show.endMs > now &&
                Instant.ofEpochMilli(show.startMs).atZone(zone).toLocalDate() == event.date.day(zone)
        }
    }
}
