package com.vortx.android.home

import com.vortx.android.engine.WatchHistoryFile
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.continueWatchingEpisodeFromVideoIdentity
import com.vortx.android.stats.WatchStats
import java.time.Instant
import org.json.JSONObject

/** Read only the local completion lane. A saved title, badge or single episode never proves a whole show finished. */
internal data class HomeWatchHistory(
    val finished: Set<Pair<MediaType, String>> = emptySet(),
    val recent: List<MetaItem> = emptyList(),
) {
    companion object {
        fun from(
            playback: JSONObject,
            includeRecent: Boolean = true,
            removedAt: (String, String) -> Long = { _, _ -> 0L },
        ): HomeWatchHistory {
            val active = playback.optJSONArray("continueWatching") ?: return HomeWatchHistory()
            val history = playback.optJSONArray("history") ?: return HomeWatchHistory()
            val protected = hashSetOf<Pair<String, String>>()
            val ambiguous = hashSetOf<String>()
            repeat(active.length()) { index ->
                val row = active.optJSONObject(index) ?: return HomeWatchHistory()
                val id = row.opt("metaId") as? String ?: return HomeWatchHistory()
                val kind = row.opt("type") as? String
                if (kind == null || !WatchStats.isVODType(kind)) ambiguous.add(id) else protected.add(kind to id)
            }
            // Choose the latest event before checking completion. An older watched mark cannot override a rewind.
            val latestAllowed = Instant.now().epochSecond + 86_400L
            val latest = linkedMapOf<Pair<MediaType, String>, JSONObject>()
            repeat(history.length()) { index ->
                val row = history.optJSONObject(index) ?: return@repeat
                val id = row.opt("metaId") as? String ?: return@repeat
                val kind = row.opt("type") as? String ?: return@repeat
                if (!WatchStats.isVODType(kind) || WatchStats.isInternalID(id) || !HomeLayout.validLabel(id) ||
                    id == "null" || id != id.trim() || id in ambiguous || (kind to id) in protected) return@repeat
                val key = MediaType.fromId(kind) to id
                val at = row.optLong("updatedAt", 0)
                if (at in 1..latestAllowed && at > (latest[key]?.optLong("updatedAt", 0) ?: 0L)) latest[key] = row
            }
            val finished = hashSetOf<Pair<MediaType, String>>()
            val recent = mutableListOf<Pair<Long, MetaItem>>()
            for ((key, row) in latest) {
                val (type, id) = key
                val at = row.optLong("updatedAt", 0)
                if (row.opt("watched") != true || removedAt(type.id, id) >= at) continue
                val video = if (row.isNull("videoId")) id else row.opt("videoId") as? String ?: continue
                if (!WatchHistoryFile.validUnit(type.id, id, video)) continue
                val name = row.opt("name") as? String
                if (name != null && (!HomeLayout.validLabel(name) || !WatchHistoryFile.validTitle(name))) continue
                val offset = row.optLong("offsetMs", -1)
                val duration = row.optLong("durationMs", -1)
                if (offset < 0 || duration < 0 || offset > duration || offset > 0 && offset < duration * 0.9) continue
                if (type == MediaType.MOVIE) finished.add(key)
                if (!includeRecent || name == null) continue
                val poster = (row.opt("poster") as? String)?.takeIf { it.startsWith("https://") }
                val caption = continueWatchingEpisodeFromVideoIdentity(type, video)
                    ?.takeIf { video == "$id:${it.season}:${it.episode}" }
                    ?.let { "S${it.season} · E${it.episode}" }
                recent.add(at to MetaItem(id, type, name, poster = poster, caption = caption, watched = true))
            }
            return HomeWatchHistory(finished, recent.sortedByDescending { it.first }.map { it.second })
        }
    }
}
