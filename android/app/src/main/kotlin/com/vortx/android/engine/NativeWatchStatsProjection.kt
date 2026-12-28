package com.vortx.android.engine

import com.vortx.android.home.HomeLayout
import com.vortx.android.stats.WatchRecord
import com.vortx.android.stats.WatchStats
import java.time.Instant
import org.json.JSONObject

internal class NativeWatchStatsSnapshot(
    val session: VortxNativeSession,
    val update: Long,
    val owner: VortxNativeOwner,
    val records: List<WatchRecord>,
    val genres: Map<Pair<String, String>, List<String>>,
)

/** The latest retained mark or playhead per unit. Neither is an elapsed clock or a session. */
internal object NativeWatchStatsProjection {
    private enum class Source { RETAINED, RAIL, HISTORY }
    private data class Candidate(val record: WatchRecord, val source: Source, val direct: Boolean)
    private val latest = compareBy<Candidate>({ it.record.lastWatched }, { it.source }, { it.direct },
        { it.record.id }, { it.record.name })

    private fun JSONObject.text(key: String) = (opt(key) as? String)?.takeIf { it.isNotBlank() }
    private fun JSONObject.integer(key: String): Long? = when (val value = opt(key)) {
        is Long -> value
        is Int -> value.toLong()
        else -> null
    }

    private fun validId(value: String) = value != "null" && !WatchStats.isInternalID(value) &&
        value == value.trim() && HomeLayout.validLabel(value)

    private fun JSONObject.safeName(id: String) = text("name")?.takeIf {
        it != id && it != "null" && HomeLayout.validLabel(it) && WatchHistoryFile.validTitle(it)
    }

    fun records(
        playback: JSONObject, library: JSONObject, index: NativeResumeIndex = NativeResumeIndex(library),
        checkActive: () -> Unit = {},
    ): List<WatchRecord> {
        val now = Instant.now().epochSecond
        val contexts = library.optJSONObject("watchContexts")
        val saved = mutableMapOf<String, MutableMap<String, JSONObject>>()
        library.optJSONArray("items")?.let { items ->
            repeat(items.length()) { position ->
                if (position % 512 == 0) checkActive()
                val item = items.optJSONObject(position) ?: return@repeat
                if (item.text("kind") == "standard") {
                    val id = index.key(item.text("id") ?: return@repeat)
                    val type = item.text("type") ?: return@repeat
                    saved.getOrPut(id) { mutableMapOf() }[type] = item
                }
            }
        }
        val aliases = library.optJSONObject("resumeVault")?.optJSONObject("aliases")
        val linkedUnits = aliases?.keys()?.asSequence()?.mapNotNull { aliases.text(it) }?.toHashSet().orEmpty()
        // Series with absolute numbering have just one coordinate after the complete title ID.
        // Keep this extension local to the calendar. An export retains the original spelling.
        fun unitKey(unit: String): String {
            val canonical = index.key(unit)
            if (canonical != unit || aliases == null) return canonical
            val split = unit.lastIndexOf(':')
            if (split <= 0) return unit
            val parent = aliases.text(unit.substring(0, split)) ?: return unit
            val number = unit.substring(split + 1).toIntOrNull() ?: return unit
            return if (number > 0 && unit.endsWith(":$number")) "$parent:$number" else unit
        }
        val log = library.optJSONObject("watchLog")
        val erasedAt = hashMapOf<String, Long>()
        if (log != null) for ((i, unit) in log.keys().withIndex()) {
            if (i % 512 == 0) checkActive()
            val signal = log.optJSONObject(unit) ?: continue
            val at = maxOf(signal.optLong("reset_at"), signal.optLong("removed_at"))
            if (at <= 0) continue
            val key = unitKey(unit)
            erasedAt[key] = maxOf(erasedAt[key] ?: 0L, at)
        }
        val linkedRemovals = hashMapOf<String, Long>()
        // Sparse title marks can precede the episode that identifies an unsaved series.
        val sources = listOf("history", "continueWatching")
        val series = mutableSetOf<String>()
        fun inferSeries(row: JSONObject, unit: String? = null) {
            val id = row.text("metaId") ?: return
            val video = row.text("videoId") ?: id
            if (unit != null && unit != video) return
            val type = row.text("type")
            if (type != "series" && (video == id || type != null)) return
            val title = index.key(id)
            series += title
            // A title-wide removal covers both spellings of an explicitly linked episode.
            // Only that unit inherits the cutoff. Do not equate its parent titles or siblings.
            val removed = erasedAt[title] ?: return
            if (id == video || !validId(id) || !validId(video)) return
            val episode = unitKey(video)
            if (episode != title && episode in linkedUnits) {
                linkedRemovals[episode] = maxOf(removed, linkedRemovals[episode] ?: 0L)
            }
        }
        if (contexts != null) for ((i, unit) in contexts.keys().withIndex()) {
            if (i % 512 == 0) checkActive()
            contexts.optJSONObject(unit)?.let { inferSeries(it, unit) }
        }
        for (source in sources) {
            val rows = playback.getJSONArray(source)
            repeat(rows.length()) {
                if (it % 512 == 0) checkActive()
                rows.optJSONObject(it)?.let { row -> inferSeries(row) }
            }
        }
        val records = linkedMapOf<Triple<String, String, String>, Candidate>()

        fun include(row: JSONObject, id: String, unit: String, source: Source, timestamp: Long?) {
            if (!validId(id) || !validId(unit)) return
            val title = index.key(id)
            if (!validId(title)) return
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
            val video = if (kind == "series" && unit != id) unitKey(unit) else title
            if (!validId(video)) return
            val at = timestamp?.takeIf { it in 1..now }
            val erased = maxOf(erasedAt[title] ?: 0L, erasedAt[video] ?: 0L,
                if (video != title) linkedRemovals[video] ?: 0L else 0L)
            if (erased > 0 && (at == null || at <= erased)) return
            // Exact episode aliases can link unlinked parents. An opaque ID alone cannot merge two titles.
            val linked = video != title && video in linkedUnits
            val key = Triple(kind, if (linked) "" else title, video)
            val previous = records[key]
            val name = row.safeName(id) ?: metadata?.safeName(id) ?: savedItem?.safeName(id).orEmpty()
            val next = Candidate(WatchRecord(title, kind, name, null, 0.0, 0, at?.let(Instant::ofEpochSecond),
                if (linked && title == id) unit else video, source == Source.HISTORY), source, video == unit)
            if (previous == null || latest.compare(next, previous) > 0) records[key] = next
        }

        for (source in sources) {
            val rows = playback.getJSONArray(source)
            repeat(rows.length()) { position ->
                if (position % 512 == 0) checkActive()
                val row = rows.optJSONObject(position) ?: return@repeat
                val id = row.text("metaId") ?: return@repeat
                val unit = if (row.isNull("videoId")) id else row.text("videoId") ?: return@repeat
                val completed = source == "history"
                if (row.opt("watched") != completed || (!completed && (row.integer("offsetMs") ?: 0) <= 0)) return@repeat
                include(row, id, unit, if (completed) Source.HISTORY else Source.RAIL, row.integer("updatedAt"))
            }
        }

        // The rail retains one episode per title. A retained point must still be active and owned.
        val points = playback.optJSONObject("resumeById")
        if (points != null) for ((i, unit) in points.keys().withIndex()) {
            if (i % 512 == 0) checkActive()
            val point = points.optJSONObject(unit) ?: continue
            if ((point.integer("offsetMs") ?: 0) <= 0 || point.opt("watched") == true) continue
            val context = contexts?.optJSONObject(unit)
            val id = context?.text("metaId") ?: unit.takeIf { saved.containsKey(index.key(it)) } ?: continue
            if ((context?.text("videoId") ?: id) != unit) continue
            if ((!point.isNull("metaId") && point.text("metaId") != id) ||
                (!point.isNull("videoId") && point.text("videoId") != unit) ||
                (!point.isNull("type") && context?.text("type") != null && point.text("type") != context.text("type"))) continue
            val at = index.retainedAt(point, id, unit) ?: continue
            val explicit = point.integer("updatedAt")
            val date = if (explicit != null && explicit > 0) explicit else {
                // A different playhead's clock does not date an undated point.
                val signal = log?.optJSONObject(unit)
                at.takeIf { signal?.integer("resume_ms") == point.integer("offsetMs") &&
                    signal?.integer("resume_at") == it }
            }
            include(point, id, unit, Source.RETAINED, date)
        }
        return records.values.map { it.record }
    }
}
