package com.vortx.android.engine

import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.downloads.playableDownloadResumeMs
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.FinishTime
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.continueWatchingEpisodeFromVideoIdentity
import org.json.JSONObject

/** Index one authenticated local read. The series card can use only its active episode, whereas
 * a downloaded file can also have an older exact resume or a completed watch (full replay). */
internal class NativeFinishTime(playback: JSONObject, library: JSONObject) {
    private data class Video(val type: String, val title: String, val id: String)
    private data class Point(val video: Video, val at: Long, val time: FinishTime?, val active: Boolean, val duration: Long? = null)
    private val units = mutableMapOf<Video, Point>()
    private val titles = mutableMapOf<Pair<String, String>, Point>()
    private val retained = playback.optJSONObject("resumeById")
    private val contexts = library.optJSONObject("watchContexts")
    private val fences = NativeResumeIndex(library)

    // The playback parser tolerates arbitrary numeric prefixes. A filter needs the whole duration
    // to be unambiguous, including the ranges of subordinate minutes and seconds.
    private companion object {
        const val MINUTES = "m(?:in(?:ute)?s?)?"
        val runtimeFormat = Regex(
            """[0-9]{1,4}\s*(?:$MINUTES)?|[0-9]{1,2}\s*h(?:rs?|ours?)?(?:\s*[0-5]?[0-9]\s*$MINUTES)?|""" +
                """(?:[0-9]{1,2}:[0-5][0-9]|[0-9]{1,4}):[0-5][0-9]""", RegexOption.IGNORE_CASE,
        )
    }

    private fun JSONObject.number(key: String): Long? = when (val n = opt(key)) {
        is Long -> n
        is Int -> n.toLong()
        else -> null
    }

    private fun context(video: Video) = contexts?.optJSONObject(video.id)?.takeIf {
        it.opt("metaId") == video.title && (it.opt("videoId") as? String ?: video.title) == video.id &&
            (it.isNull("type") || it.opt("type") == video.type)
    }

    private fun point(video: Video, row: JSONObject, completed: Boolean, at: Long = row.number("updatedAt") ?: 0L): Point {
        fun unavailable() = Point(video, at, null, false)
        if (at <= 0L || fences.lastChange(video.title, video.id) > at ||
            !completed && fences.retainedAt(row, video.title, video.id) == null) return unavailable()
        val duration = (row.number("durationMs")?.takeUnless { it == 0L } ?: context(video)?.number("durationMs"))
            ?.takeIf { it in 1..31_536_000_000L } ?: return unavailable()
        val offset = row.number("offsetMs")?.takeIf { it in 0L..duration } ?: return unavailable()
        val cleared = retained?.has(video.id) == true && retained.isNull(video.id)
        val resume = if (completed || cleared) 0L else playableDownloadResumeMs(offset, duration)
        return Point(video, at, FinishTime(duration - resume, runtimeMs = duration), !completed && !cleared && (offset == 0L || resume > 0), duration)
    }

    private fun <K> keep(map: MutableMap<K, Point>, key: K, next: Point) {
        val old = map[key]
        if (old == null || next.at > old.at) map[key] = next
        else if (old.at == next.at && old != next) map[key] = next.copy(time = null, active = false)
    }

    init {
        for (lane in listOf("history", "continueWatching")) {
            val rows = playback.optJSONArray(lane) ?: continue
            for (i in 0 until rows.length()) {
                val row = rows.optJSONObject(i) ?: continue
                val type = row.opt("type") as? String ?: continue
                val id = (row.opt("metaId") as? String)?.takeIf { it.isNotBlank() } ?: continue
                val unit = row.opt("videoId") as? String ?: if (type == "movie" && row.isNull("videoId")) id else continue
                if (unit.isBlank() || type != "movie" && type != "series") continue
                val video = Video(type, id, unit)
                val value = point(video, row, lane == "history" || row.opt("watched") == true)
                keep(units, video, value)
                if (type == "movie" || lane == "continueWatching") keep(titles, type to id, value)
            }
        }
        // Saved movies can own a direct point even without watch metadata. Never guess the
        // type of a shared key, or infer an episode from the show ID.
        val savedMovies = mutableSetOf<String>()
        val seen = mutableSetOf<String>()
        val saved = library.optJSONArray("items")
        if (saved != null && retained != null) for (i in 0 until saved.length()) {
            val item = saved.optJSONObject(i) ?: continue
            if (item.opt("kind") != "standard") continue
            val id = item.opt("id") as? String ?: continue
            if (!seen.add(id)) savedMovies.remove(id)
            else if (item.opt("type") == "movie") savedMovies.add(id)
        }
        if (retained != null) for (unit in retained.keys()) {
            val row = retained.optJSONObject(unit) ?: continue
            val metadata = contexts?.optJSONObject(unit)
            val id = metadata?.opt("metaId") as? String ?: unit.takeIf { it in savedMovies } ?: continue
            val type = metadata?.opt("type") as? String ?: if (id == unit && id in savedMovies) "movie" else continue
            val video = Video(type, id, unit)
            if (id.isBlank() || unit.isBlank() || contexts?.has(unit) == true && context(video) == null ||
                !row.isNull("metaId") && row.opt("metaId") != id || !row.isNull("videoId") && row.opt("videoId") != unit ||
                !row.isNull("type") && row.opt("type") != type || !row.isNull("updatedAt") && row.number("updatedAt") == null) continue
            val at = fences.retainedAt(row, id, unit) ?: continue
            if (at <= (units[video]?.at ?: 0L)) continue
            val value = point(video, row, false, at)
            keep(units, video, value)
            if (type == "movie") keep(titles, type to id, value)
        }
    }

    private fun movieRuntime(id: String, video: String?, cached: MetaDetail?, minutes: Int? = null): FinishTime? {
        val movie = cached?.takeIf { it.type == MediaType.MOVIE && it.id == id }
        val target = movie?.movieVideoId ?: id
        if (video != null && video != target || retained?.optJSONObject(target) != null) return null
        // Reject the parser's 24-hour clamping sentinel as well as unrecognised units.
        val ms = movie?.takeIf { detail ->
            detail.runtime?.trim()?.let { it.length <= 48 && runtimeFormat.matches(it) } == true
        }?.runtimeSeconds?.takeIf { it < 86_400 }?.let { (it * 1000).toLong() }
            ?: minutes?.takeIf { it in 1..525_600 }?.times(60_000L)
        return ms?.takeIf { it > 0 }?.let { FinishTime(it) }
    }

    fun library(items: List<MetaItem>, cached: (String) -> MetaDetail?): Map<Pair<MediaType, String>, FinishTime> = buildMap {
        for (item in items) {
            val current = titles[item.type.id to item.id]
            val time = when (item.type) {
                MediaType.MOVIE -> {
                    val movie = cached(item.id)?.takeIf { it.id == item.id && it.type == item.type }
                    if (current == null) movieRuntime(item.id, null, movie, item.previewRuntimeMinutes)
                    else current.time.takeIf { current.video.id == (movie?.movieVideoId ?: item.id) }
                }
                MediaType.SERIES -> {
                    // A different completed episode cannot replace the rail's explicit target.
                    if (current?.active != true || units[current.video] != current) continue
                    val episode = continueWatchingEpisodeFromVideoIdentity(item.type, current.video.id) ?: continue
                    if (current.video.id != "${item.id}:${episode.season}:${episode.episode}") continue
                    current.time?.copy(episode = episode)
                }
                else -> null
            }
            if (time != null) put(item.type to item.id, time)
        }
    }

    fun downloads(records: List<DownloadRecord>, cached: (String) -> MetaDetail?): Map<DownloadRecord, FinishTime> = buildMap {
        for (record in records) {
            if (record.state != DownloadState.COMPLETED) continue
            val video = Video(record.type, record.contentId, record.videoId)
            val current = units[video]
            if (ServerDownloads.scoped(record)) {
                // The verified player copy has a measured runtime. Other editions still
                // cannot borrow an unrelated title clock or a cached runtime.
                val duration = OfflineSource.duration(record) ?: continue
                if (current == null) put(record, FinishTime(duration))
                else if (current.duration == duration && current.time != null) put(record, current.time)
                continue
            }
            val time = when (record.type) {
                "series" -> {
                    if ((record.season ?: -1) < 0 || (record.episode ?: 0) <= 0 ||
                        video.id != "${video.title}:${record.season}:${record.episode}") continue
                    current?.time
                }
                "movie" -> {
                    if (record.season != null || record.episode != null) continue
                    if (current == null) movieRuntime(video.title, video.id, cached(video.title)) else current.time
                }
                else -> null
            }
            if (time != null) put(record, time)
        }
    }
}
