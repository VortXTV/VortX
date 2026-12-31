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

/** Compare only the acknowledged viewer's playback permissions and media configuration.
 * Library entries, watch events, presentation fields and sync clocks do not own an episode. */
internal fun nativePlaybackBoundaryChanged(
    before: JSONObject, after: JSONObject, primaryID: String,
    previousProfiles: JSONObject? = before.optJSONObject("hostProfilePreferences"),
    previousHost: JSONObject? = before.optJSONObject("nativeHostPreferenceState"),
): Boolean {
    if (nativePlaybackOwnerChanged(before, after)) return true
    val viewer = before.getString("activeProfileId")
    fun fields(value: JSONObject?, presentation: Set<String>) = JSONObject().also { result ->
        if (value != null) for (key in value.keys()) if (key !in presentation) result.put(key, value.get(key))
    }
    fun projection(state: JSONObject, profiles: JSONObject?, host: JSONObject?): JSONObject {
        val roster = state.getJSONObject("roster").getJSONObject("profiles")
        val profile = roster.getJSONObject(viewer)
        val policy = fields(profile, setOf("name", "avatar", "settings", "updatedAt", "modifiedAt", "revision"))
        policy.put("settings", fields(profile.optJSONObject("settings"), setOf("accent", "oled", "textScale")))
        val config = profiles?.optJSONObject(viewer)
        policy.put("host", fields(config, setOf("id", "name", "email", "avatar", "accentID", "oled", "textScale", "modifiedSeconds")))
        if (viewer != primaryID) {
            // Even a profile with its own add-ons can inherit the owner's ranking and disable list.
            val parent = roster.optJSONObject(primaryID)
            policy.put("primaryDisabled", parent?.optJSONObject("settings")?.optJSONArray("disabledAddons"))
            policy.put("primaryPrefs", profiles?.optJSONObject(primaryID)?.optJSONObject("addonPreferences"))
        }
        val global = host?.optJSONObject("document")?.optJSONObject("globals")?.optJSONObject("fields")
        val choices = JSONObject()
        if (global != null) for (key in global.keys()) {
            if (key.startsWith(NativePlaylist.PREFIX) || key.startsWith("stremiox.theme.") ||
                key.startsWith("vortx.home.") || key.startsWith("vortx.discover.")) continue
            val value = global.getJSONObject(key).get("value")
            if (value != JSONObject.NULL) choices.put(key, value)
        }
        policy.put("globals", choices)
        return policy
    }
    // Keep this in step with NativeCatalogRepository.addonOwner. A sibling's private
    // registry is not an input to this viewer's source selection.
    val profile = before.getJSONObject("roster").getJSONObject("profiles").getJSONObject(viewer)
    val bucket = when (profile.optString("addons")) {
        "own" -> viewer
        "share_primary" -> primaryID
        else -> return true
    }
    val previous = before.getJSONObject("nativeSync").getJSONObject("addons").opt(bucket)
    val current = after.getJSONObject("nativeSync").getJSONObject("addons").opt(bucket)
    if (previous != null && previous !is JSONObject || current != null && current !is JSONObject) return true
    return !NativeHostPreferences.equal(previous, current) ||
        !NativeHostPreferences.equal(projection(before, previousProfiles, previousHost),
            projection(after, after.optJSONObject("hostProfilePreferences"), after.optJSONObject("nativeHostPreferenceState")))
}
