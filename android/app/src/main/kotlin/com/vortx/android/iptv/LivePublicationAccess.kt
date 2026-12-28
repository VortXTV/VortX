package com.vortx.android.iptv

import com.vortx.android.engine.OHJson
import com.vortx.android.home.GroupPreview
import org.json.JSONObject

/** Provider denials survive projection. Unknown credentials, playback URLs and person data never enter a card. */
internal object LivePublicationAccess {
    private val denied = LiveAccessFlags.restrictions + setOf("adult", "isadult", "sensitive", "issensitive",
        "explicit", "isexplicit", "nsfw", "isnsfw", "draft", "isdraft", "dismissed", "isdismissed")
    private val schedule = setOf("islive", "live", "isscheduled", "scheduled", "hasscheduledvideos")
    private val containers = setOf("behaviorhints", "behaviourhints", "permissions", "rights", "limits", "userinfo")
    private val territories = setOf("allowedregions", "availableregions", "blockedregions", "excludedregions")
    private val license = setOf("drm", "drminfo", "drmlicense", "widevine", "licenseurl", "keysystem",
        "contentprotection", "copyprotection", "clearkey", "keyid")

    fun permits(item: JSONObject, onDemand: Boolean, depth: Int = 0, previewRegion: Boolean = false): Boolean {
        if (depth > 4) return false
        for (field in item.keys()) {
            val name = GroupPreview.fieldName(field)
            when (name) {
                in denied -> if (item.opt(field) != false) return false
                in LiveAccessFlags.grants -> if (item.opt(field) != true) return false
                in license -> return false
                // A movie preview retains the full market list. Other rows have no region evaluator.
                in territories -> if (!previewRegion) return false
                in schedule -> if (onDemand && item.opt(field) != false) return false
                in containers -> if (!permits(item.optJSONObject(field) ?: return false, onDemand, depth + 1,
                    previewRegion && depth == 0 && field in GroupPreview.hintKeys)) return false
            }
        }
        return true
    }

    fun catalogItem(item: JSONObject, live: Boolean): Boolean {
        if (!permits(item, !live, previewRegion = !live)) return false
        if (!live) return item.opt("name") is String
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
