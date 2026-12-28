package com.vortx.android.engine

import org.json.JSONObject

private val scheduleFlags = listOf("live", "isLive", "scheduled", "isScheduled", "hasScheduledVideos")
private val episodeTypes = setOf("episode", "series")

/** Live flags and explicit parent identities can disappear when building a Detail row.
 * Check the original metadata before accepting a mix or scheduling a reminder. */
internal fun JSONObject.onDemandMetadata(): Boolean {
    fun allowed(row: JSONObject) = scheduleFlags.all { row.isNull(it) || row.opt(it) == false }
    return allowed(this) && (isNull("behaviorHints") || optJSONObject("behaviorHints")?.let(::allowed) == true)
}

internal fun JSONObject.onDemandEpisode(seriesId: String): Boolean =
    (isNull("type") || opt("type") in episodeTypes) &&
        (isNull("seriesId") || opt("seriesId") == seriesId) &&
        (isNull("metaId") || opt("metaId") == seriesId) && onDemandMetadata()

internal fun JSONObject.seriesMixMetadata(seriesId: String): Boolean {
    if (opt("id") != seriesId || opt("type") != "series" || !onDemandMetadata()) return false
    val videos = optJSONArray("videos") ?: return false
    return videos.length() in 1..10_000 && (0 until videos.length()).all { i ->
        val video = videos.optJSONObject(i) ?: return@all false
        video.opt("id") is String && video.onDemandEpisode(seriesId)
    }
}
