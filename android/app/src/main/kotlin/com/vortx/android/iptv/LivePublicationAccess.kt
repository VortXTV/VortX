package com.vortx.android.iptv

import com.vortx.android.engine.OHJson
import com.vortx.android.home.GroupPreview
import org.json.JSONObject

private val imdbSeriesId = Regex("""tt[0-9]{6,10}""")

// Only a title can describe an episode calendar. Never apply this exception
// to a publication envelope, an individual video or a stream.
internal fun JSONObject.episodeCalendarHints(): JSONObject? {
    if (opt("type") != "series") return null
    val hints = optJSONObject("behaviorHints") ?: return null
    if (hints.opt("hasScheduledVideos") != true || !isNull("season") || !isNull("episode")) return null
    if (GroupPreview.hintKeys.any { it != "behaviorHints" && !isNull(it) }) return null
    val id = (opt("id") ?: opt("_id") ?: opt("metaId")) as? String ?: return null
    if (!imdbSeriesId.matches(id) || has("_id") && opt("_id") != id || has("metaId") && opt("metaId") != id)
        return null
    for (field in listOf("defaultVideoId", "featuredVideoId", "default_video_id", "featured_video_id"))
        if (!isNull(field) || !hints.isNull(field)) return null
    // Catalogues can include videos on a preview. A schedule there still
    // identifies live content even when the title has an episode calendar.
    if (!isNull("videos")) {
        val videos = optJSONArray("videos") ?: return null
        if (videos.length() > 10_000 || (0 until videos.length()).any { videos.optJSONObject(it)?.liveEvidence() != false })
            return null
    }
    return hints
}

/** Provider denials survive projection. Unknown credentials, playback URLs and person data never enter a card. */
internal object LivePublicationAccess {
    private val denied = LiveAccessFlags.restrictions + setOf("adult", "isadult", "sensitive", "issensitive",
        "explicit", "isexplicit", "nsfw", "isnsfw", "draft", "isdraft", "dismissed", "isdismissed")
    private val schedule = setOf("islive", "live", "isscheduled", "scheduled", "hasscheduledvideos")
    private val containers = setOf("behaviorhints", "behaviourhints", "permissions", "rights", "limits", "userinfo")
    private val territories = setOf("allowedregions", "availableregions", "blockedregions", "excludedregions")
    private val license = setOf("drm", "drminfo", "drmlicense", "widevine", "licenseurl", "keysystem",
        "contentprotection", "copyprotection", "clearkey", "keyid")

    fun permits(item: JSONObject, onDemand: Boolean, depth: Int = 0, previewRegion: Boolean = false) =
        permits(item, onDemand, depth, previewRegion, null)

    fun permitsTitle(item: JSONObject, previewRegion: Boolean = false) =
        permits(item, true, 0, previewRegion, item.episodeCalendarHints())

    private fun permits(item: JSONObject, onDemand: Boolean, depth: Int,
                        previewRegion: Boolean, calendar: JSONObject?): Boolean {
        if (depth > 4) return false
        for (field in item.keys()) {
            val name = GroupPreview.fieldName(field)
            when (name) {
                in denied -> if (item.opt(field) != false) return false
                in LiveAccessFlags.grants -> if (item.opt(field) != true) return false
                in license -> return false
                // A movie preview retains the full market list. Other rows have no region evaluator.
                in territories -> if (!previewRegion) return false
                in schedule -> if (onDemand && item.opt(field) != false &&
                    !(item === calendar && field == "hasScheduledVideos")) return false
                in containers -> if (!permits(item.optJSONObject(field) ?: return false, onDemand, depth + 1,
                    previewRegion && depth == 0 && field in GroupPreview.hintKeys, calendar)) return false
            }
        }
        return true
    }

    fun catalogItem(item: JSONObject, live: Boolean): Boolean {
        if (!live) return item.opt("name") is String && permitsTitle(item, previewRegion = true)
        if (!permits(item, false)) return false
        val id = (item.opt("id") ?: item.opt("_id")) as? String ?: return false
        return !item.has("_id") || item.opt("_id") == id
    }

    private fun children(row: JSONObject, field: String, allowed: (JSONObject) -> Boolean): Boolean {
        if (!row.has(field)) return true
        val children = row.optJSONArray(field) ?: return false
        for (i in 0 until children.length()) if (!allowed(children.optJSONObject(i) ?: return false)) return false
        return true
    }

    // Valid, explicitly live stream options are excluded separately by the stream projection.
    // A denied, malformed or ambiguous reply cannot approve an embedded or a cached alternative.
    private fun stream(item: JSONObject) = permits(item, true) ||
        item.liveEvidence() && permits(item, false)

    fun metadata(row: JSONObject) = permits(row, true) && !row.liveEvidence() &&
        children(row, "streams", ::stream) && children(row, "videos") { video ->
            permits(video, true) && !video.liveEvidence() && children(video, "streams", ::stream)
        }

    fun envelope(text: String?, onDemand: Boolean): Boolean {
        if (text == null) return false
        return try {
            OHJson.Obj(text.toByteArray())
            val raw = JSONObject(text)
            permits(raw, onDemand) && (!onDemand || children(raw, "streams", ::stream))
        } catch (_: Exception) { false }
    }
}
