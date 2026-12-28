package com.vortx.android.engine

import org.json.JSONObject

/** Use the selected metadata response only. A season finale, end year or final visible row is insufficient. */
internal fun JSONObject.seriesFinaleId(): String? {
    val series = opt("id") as? String ?: return null
    if (!seriesMixMetadata(series) || !isNull("next_episode_to_air")) return null
    val videos = getJSONArray("videos")
    val rows = (0 until videos.length()).map { videos.getJSONObject(it) }
    val regular = rows.filter { it.opt("season")?.toString()?.toIntOrNull() != 0 }
    val last = regular.maxWithOrNull(compareBy({ it.optInt("season") }, { it.optInt("episode") })) ?: return null
    val marked = rows.filter { it.opt("isSeriesFinale") == true || it.opt("episode_type") == "series_finale" }
    val ended = (opt("status") as? String)?.equals("ended", ignoreCase = true) == true
    if (!isNull("status") && !ended || opt("in_production") == true || last.opt("isSeriesFinale") == false) return null
    if (marked.isNotEmpty() && marked.singleOrNull() !== last) return null
    val seasons = last.optInt("season")
    val count = opt("number_of_episodes")?.toString()?.toIntOrNull()
    val seasonCount = opt("number_of_seasons")?.toString()?.toIntOrNull()
    if (!isNull("number_of_episodes") && count != regular.size ||
        !isNull("number_of_seasons") && seasonCount != seasons) return null
    val terminal = optJSONObject("last_episode_to_air")
    if (!isNull("last_episode_to_air") && (terminal == null ||
        terminal.optInt("season_number", -1) != seasons ||
        terminal.optInt("episode_number", -1) != last.optInt("episode"))) return null
    if (marked.isEmpty() && !(ended && count == regular.size && seasonCount == seasons)) return null
    return last.opt("id") as? String
}
