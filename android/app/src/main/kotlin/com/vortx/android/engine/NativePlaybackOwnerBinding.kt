package com.vortx.android.engine

import org.json.JSONObject

/**
 * Actual active native identity, not a resource revision or a whole presentation DTO. Full binding
 * equality includes its revision and transaction ID: same-UID relinks and A -> B -> A still revoke.
 * The existing strict binding reader validates the active profile/account projection on both sides.
 */
internal fun nativePlaybackOwnerChanged(before: JSONObject, after: JSONObject): Boolean {
    val previousID = before.getString("activeProfileId")
    val nextID = after.getString("activeProfileId")
    val previous = NativeAccountBinding.read(before, previousID)
    val next = NativeAccountBinding.read(after, nextID)
    return previousID != nextID || !previous.matches(next)
}

/** Sync can retire an edit, a prepared selection, or the viewer itself. Only the last
 * one may interrupt the playing episode and its progress. */
internal enum class NativePlaybackChange { NONE, SOURCES, INSTALLATIONS, VIEWER }

private val selectionFields = listOf(
    "audioLang", "safetyMode", "excludeKeywords", "includeKeywords", "preferKeywords", "avoidBehavior",
    "useAddonOrder", "instantOnly", "hideDeadTorrents", "hdrOnly", "excludeAV1", "keywordsAreRegex",
    "hideUnknownResolution", "preferredAudioOnly", "autoPickBest", "maxFileSizeGB", "maxResolution",
    "minResolution", "titleMatchThreshold", "sourceTypeOrder", "addonOrder",
)

/** The native resolver lists live explicit members first, then additions by time and ID.
 * Never use the clock itself, a removed row or the order document as install identity. */
private fun activeRegistry(state: JSONObject, bucket: String): Map<String, JSONObject> {
    val addons = state.getJSONObject("nativeSync").getJSONObject("addons")
    if (!addons.has(bucket)) return emptyMap()
    val registry = addons.getJSONObject(bucket)
    val records = registry.getJSONObject("records")
    val live = records.keys().asSequence().filter { id ->
        val row = records.getJSONObject(id)
        row.getLong("addedAt") > row.getLong("removedAt")
    }.toMutableSet()
    val ordered = linkedMapOf<String, JSONObject>()
    fun add(id: String) {
        if (live.remove(id)) ordered[id] = records.getJSONObject(id).getJSONObject("value")
    }
    if (registry.has("order")) {
        val ids = registry.getJSONObject("order").getJSONArray("ids")
        for (i in 0 until ids.length()) add(ids.getString(i))
    }
    live.sortedWith(compareBy({ records.getJSONObject(it).getLong("addedAt") }, { it })).forEach(::add)
    return ordered
}

internal fun nativePlaybackChange(
    before: JSONObject, after: JSONObject, primaryID: String,
    previousProfiles: JSONObject? = before.optJSONObject("hostProfilePreferences"),
    previousHost: JSONObject? = before.optJSONObject("nativeHostPreferenceState"),
): NativePlaybackChange {
    if (nativePlaybackOwnerChanged(before, after)) return NativePlaybackChange.VIEWER
    val viewer = before.getString("activeProfileId")
    fun profile(state: JSONObject) = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject(viewer)
    val old = profile(before)
    val new = profile(after)
    fun differs(a: Any?, b: Any?) = !NativeHostPreferences.equal(a, b)
    if (listOf("id", "owner", "deleted", "account", "parental", "pin").any { differs(old.opt(it), new.opt(it)) })
        return NativePlaybackChange.VIEWER

    val profiles = after.optJSONObject("hostProfilePreferences")
    val bucket = when (old.optString("addons")) {
        "own" -> viewer
        "share_primary" -> primaryID
        else -> return NativePlaybackChange.VIEWER
    }
    if (new.optString("addons") !in setOf("own", "share_primary")) return NativePlaybackChange.VIEWER
    if (old.getString("addons") != new.getString("addons") ||
        NativeAddonPreferences.disabled(before, viewer, primaryID, previousProfiles) !=
        NativeAddonPreferences.disabled(after, viewer, primaryID, profiles)) return NativePlaybackChange.INSTALLATIONS
    val orderChanged = try {
        val previous = activeRegistry(before, bucket)
        val current = activeRegistry(after, bucket)
        if (previous.keys != current.keys || previous.any { (id, value) -> differs(value, current[id]) })
            return NativePlaybackChange.INSTALLATIONS
        previous.keys.toList() != current.keys.toList()
    } catch (_: org.json.JSONException) {
        return NativePlaybackChange.VIEWER
    }

    fun ranking(host: JSONObject?): JSONObject? {
        fun override(id: String) = host?.optJSONObject(id)?.optJSONObject("addonPreferences")?.optJSONObject("rankingOverride")
        return override(viewer) ?: override(primaryID)
    }
    fun direct(host: JSONObject?) = host?.optJSONObject("document")?.optJSONObject("globals")?.optJSONObject("fields")
        ?.optJSONObject("stremiox.directLinksOnly")?.opt("value")
    val oldPlayback = previousProfiles?.optJSONObject(viewer)?.optJSONObject("playback")
    val newPlayback = profiles?.optJSONObject(viewer)?.optJSONObject("playback")
    // Saving a profile expands a sparse PlaybackPrefs record. Its missing audio
    // language already meant the empty string. A missing playback record can inherit.
    fun changed(field: String): Boolean {
        val a = oldPlayback?.opt(field)
        val b = newPlayback?.opt(field)
        return if (field == "audioLang" && oldPlayback != null && newPlayback != null)
            differs(a ?: "", b ?: "") else differs(a, b)
    }
    if (orderChanged || differs(old.optJSONObject("settings")?.opt("languages"), new.optJSONObject("settings")?.opt("languages")) ||
        differs(ranking(previousProfiles), ranking(profiles)) ||
        differs(direct(previousHost), direct(after.optJSONObject("nativeHostPreferenceState"))) ||
        selectionFields.any(::changed)) return NativePlaybackChange.SOURCES
    return NativePlaybackChange.NONE
}
