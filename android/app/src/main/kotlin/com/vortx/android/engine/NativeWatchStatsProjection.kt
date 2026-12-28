package com.vortx.android.engine

import com.vortx.android.stats.WatchRecord
import com.vortx.android.stats.WatchStats
import java.time.Instant
import org.json.JSONObject

internal data class NativeWatchStatsSnapshot(
    val owner: VortxNativeOwner,
    val records: List<WatchRecord>,
    val genres: Map<Pair<String, String>, List<String>>,
)

/** Keep a date per watched unit. The year picker needs those dates before grouping by title. */
internal object NativeWatchStatsProjection {
    private enum class Source { RETAINED, RAIL, HISTORY }
    private data class Candidate(val record: WatchRecord, val source: Source, val direct: Boolean)
    private val latest = compareBy<Candidate>({ it.source }, { it.record.lastWatched }, { it.record.plays },
        { it.record.watchSeconds }, { it.direct }, { it.record.id }, { it.record.name }, { it.record.poster })

    private fun JSONObject.text(key: String) = (opt(key) as? String)?.takeIf { it.isNotBlank() }

    fun records(playback: JSONObject, library: JSONObject, index: NativeResumeIndex = NativeResumeIndex(library)): List<WatchRecord> {
        val contexts = library.optJSONObject("watchContexts")
        val saved = mutableMapOf<String, MutableMap<String, JSONObject>>()
        library.optJSONArray("items")?.let { items ->
            repeat(items.length()) { position ->
                val item = items.getJSONObject(position)
                if (item.getString("kind") == "standard") {
                    val id = index.key(item.getString("id"))
                    saved.getOrPut(id) { mutableMapOf() }[item.getString("type")] = item
                }
            }
        }
        // Sparse title marks can precede the episode that identifies an unsaved series.
        val sources = listOf("history", "continueWatching")
        val series = mutableSetOf<String>()
        fun inferSeries(row: JSONObject, unit: String? = null) {
            val id = row.text("metaId") ?: return
            val video = row.text("videoId") ?: id
            if (unit != null && unit != video) return
            if (row.text("type") == "series" || (video != id && row.text("type") == null)) series += index.key(id)
        }
        if (contexts != null) for (unit in contexts.keys()) contexts.optJSONObject(unit)?.let { inferSeries(it, unit) }
        for (source in sources) {
            val rows = playback.getJSONArray(source)
            repeat(rows.length()) { inferSeries(rows.getJSONObject(it)) }
        }
        val records = linkedMapOf<Pair<String, String>, Candidate>()

        fun include(row: JSONObject, id: String, unit: String, source: Source, timestamp: Long) {
            if (id.isBlank() || WatchStats.isInternalID(id)) return
            val title = index.key(id)
            if (WatchStats.isInternalID(title)) return
            val context = contexts?.optJSONObject(unit)?.takeIf {
                it.text("metaId") == id && (it.text("videoId") ?: id) == unit
            }
            val matches = saved[title]
            val kind = row.text("type") ?: context?.text("type") ?: matches?.keys?.singleOrNull()
                ?: when {
                    unit != id -> "series"
                    matches != null && matches.size > 1 -> return
                    title in series -> "series"
                    else -> "movie"
                }
            if (!WatchStats.isVODType(kind)) return
            val savedItem = matches?.get(kind)
            val metadata = context?.takeIf { it.text("type") == null || it.text("type") == kind }
            // An exact episode link need not imply that the parent titles are also linked.
            val video = if (kind == "series") index.key(unit) else title
            val key = kind to video
            val previous = records[key]
            if (previous != null && previous.source > source) return
            val at = timestamp.takeIf { it in 1..253_402_300_799L }?.let(Instant::ofEpochSecond)
            val plays = when {
                source != Source.HISTORY -> 0
                kind == "movie" -> row.optLong("timesWatched").coerceIn(1, WatchStats.MAXIMUM_PLAY_COUNT.toLong()).toInt()
                video != title -> 1
                else -> 0
            }
            val offset = row.optLong("offsetMs").coerceAtLeast(0)
            val duration = row.optLong("durationMs").takeIf { it > 0 } ?: metadata?.optLong("durationMs") ?: 0L
            val seconds = maxOf(offset.toDouble(), duration.toDouble() * plays) / 1000.0
            val name = row.text("name")?.takeUnless { it == id } ?: metadata?.text("name") ?: savedItem?.text("name") ?: id
            val poster = row.text("poster") ?: metadata?.text("poster") ?: savedItem?.text("poster")
            val next = Candidate(WatchRecord(title, kind, name, poster, WatchStats.clampSeconds(seconds), plays, at),
                source, video == unit)
            if (previous == null || latest.compare(next, previous) > 0) records[key] = next
        }

        for (source in sources) {
            val rows = playback.getJSONArray(source)
            repeat(rows.length()) { position ->
                val row = rows.getJSONObject(position)
                val id = row.getString("metaId")
                val unit = row.text("videoId") ?: id
                val completed = source == "history"
                if (!completed && (row.optBoolean("watched") || row.optLong("offsetMs") <= 0)) return@repeat
                include(row, id, unit, if (completed) Source.HISTORY else Source.RAIL, row.getLong("updatedAt"))
            }
        }

        // Continue Watching keeps just the current episode of a title. Preserve earlier partial
        // episodes where the retained point is still active and its owning title is unambiguous.
        val points = playback.optJSONObject("resumeById")
        if (points != null) for (unit in points.keys()) {
            val point = points.optJSONObject(unit) ?: continue
            if (point.optLong("offsetMs") <= 0) continue
            val context = contexts?.optJSONObject(unit)
            val id = context?.text("metaId") ?: unit.takeIf { saved.containsKey(index.key(it)) } ?: continue
            if ((context?.text("videoId") ?: id) != unit) continue
            val at = index.retainedAt(point, id, unit) ?: continue
            include(point, id, unit, Source.RETAINED, at)
        }
        return records.values.map { it.record }
    }
}
