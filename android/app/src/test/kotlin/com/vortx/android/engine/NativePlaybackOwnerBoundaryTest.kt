package com.vortx.android.engine

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Same-viewer continuity policy: metadata and dormant records stay live; access fences revoke. */
class NativePlaybackOwnerBoundaryTest {
    private fun nativePlaybackOwnerBoundaryChanged(a: JSONObject, b: JSONObject) =
        nativePlaybackBoundaryChanged(a, b, "main")

    @Test fun inheritedSourceRulesAndViewerChangesRetireTheEpisode() {
        val child = state().put("activeProfileId", "other")
        val changed = JSONObject(child.toString())
        changed.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
            .getJSONObject("settings").getJSONArray("disabledAddons").put("https://example.invalid")
        assertTrue(nativePlaybackOwnerBoundaryChanged(child, changed))
        val reordered = JSONObject(child.toString())
        reordered.getJSONObject("hostProfilePreferences").getJSONObject("main")
            .put("addonPreferences", JSONObject().put("rankingOverride", JSONObject()))
        assertTrue(nativePlaybackOwnerBoundaryChanged(child, reordered))
        assertTrue(nativePlaybackOwnerBoundaryChanged(child, state()))
    }

    @Test fun sameViewerPresentationAndInactiveRosterMetadataDoNotRetirePlayback() {
        val before = state()
        val after = JSONObject(before.toString())
        after.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main").put("name", "Renamed")
        after.getJSONObject("roster").getJSONObject("profiles").put("other", profile("other", "shared", "uid-other"))
        after.getJSONObject("hostProfilePreferences").getJSONObject("main")
            .put("accentID", "changed").put("oled", true).put("textScale", 1.15)
        after.getJSONObject("hostProfilePreferences").put("other", JSONObject().put("playback", JSONObject().put("minResolution", 1080)))
        after.getJSONObject("nativeHostPreferenceState").getJSONObject("document").getJSONObject("globals").getJSONObject("fields")
            .getJSONObject("stremiox.theme.accent").put("value", "changed")
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, after))
    }

    @Test fun activeKidsPinDisabledSourceAndHostSourceConfigChangesRetirePlayback() {
        val changes = listOf<(JSONObject) -> Unit>(
            { it.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
                .getJSONObject("parental").put("kids", true) },
            { it.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main").put("pin", "sha256:" + "a".repeat(64)) },
            { it.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
                .getJSONObject("settings").put("disabledAddons", JSONArray().put("addon://blocked")) },
            { it.getJSONObject("hostProfilePreferences").getJSONObject("main")
                .put("playback", JSONObject().put("minResolution", 1080)) },
            { it.getJSONObject("nativeHostPreferenceState").getJSONObject("document").getJSONObject("globals").getJSONObject("fields")
                .getJSONObject("stremiox.directLinksOnly").put("value", true) },
        )
        for (change in changes) assertTrue(nativePlaybackOwnerBoundaryChanged(state(), state().also(change)))
    }

    @Test fun activeBindingAndInstalledSourceRegistryChangesRetirePlayback() {
        assertFalse(nativePlaybackOwnerBoundaryChanged(state(), state()))
        val binding = state().also { it.getJSONObject("nativeSync").getJSONObject("accountSlots").getJSONObject("main")
            .getJSONObject("activeBinding").put("revision", 1).put("transactionId", "relink") }
        assertTrue(nativePlaybackOwnerBoundaryChanged(state(), binding))

        val registry = state().also { it.getJSONObject("nativeSync").getJSONObject("addons").put("main", JSONObject()) }
        assertTrue(nativePlaybackOwnerBoundaryChanged(state(), registry))
    }

    @Test fun onlyTheInstalledRegistryServingTheViewerRetiresTheEpisode() {
        fun change(s: JSONObject, id: String) = JSONObject(s.toString()).also {
            it.getJSONObject("nativeSync").getJSONObject("addons").put(id, JSONObject().put("records", JSONObject()))
        }
        val shared = state().put("activeProfileId", "other")
        assertTrue(nativePlaybackOwnerBoundaryChanged(shared, change(shared, "main")))
        assertFalse(nativePlaybackOwnerBoundaryChanged(shared, change(shared, "other")))
        val own = JSONObject(shared.toString())
        own.getJSONObject("roster").getJSONObject("profiles").getJSONObject("other").put("addons", "own")
        assertTrue(nativePlaybackOwnerBoundaryChanged(shared, own))
        assertTrue(nativePlaybackOwnerBoundaryChanged(own, change(own, "other")))
        assertFalse(nativePlaybackOwnerBoundaryChanged(own, change(own, "main")))
        val malformed = state()
        malformed.getJSONObject("nativeSync").getJSONObject("addons").put("main", "not a registry")
        assertTrue(nativePlaybackOwnerBoundaryChanged(state(), malformed))
    }

    @Test fun inactiveProfileAccessChangesDoNotRetireActiveViewer() {
        val before = state()
        val after = JSONObject(before.toString())
        val other = after.getJSONObject("roster").getJSONObject("profiles").getJSONObject("other")
        other.getJSONObject("parental").put("kids", true).put("familyEdit", true)
        other.put("pin", "sha256:" + "b".repeat(64)).getJSONObject("settings")
            .put("disabledAddons", JSONArray().put("addon://other"))
        after.getJSONObject("hostProfilePreferences").put("other", JSONObject()
            .put("playback", JSONObject().put("minResolution", 2160)).put("addonPreferences", JSONObject().put("disabledAddonURLsOverride", JSONArray().put("addon://other"))))
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, after))
    }

    private fun profile(id: String, kind: String, uid: String) = JSONObject().put("id", id).put("deleted", false)
        .put("owner", id == "main").put("name", id).put("account", JSONObject().put("kind", kind).put("value", uid))
        .put("addons", "share_primary").put("settings", JSONObject().put("accent", "ember").put("oled", false)
            .put("textScale", 1000).put("disabledAddons", JSONArray()))
        .put("parental", JSONObject().put("kids", false).put("familyEdit", false))

    private fun slot(kind: String, uid: String) = JSONObject().put("activeBinding", JSONObject()
        .put("account", JSONObject().put("kind", kind).put("value", uid)).put("revision", 0).put("transactionId", JSONObject.NULL))

    private fun state() = JSONObject().put("activeProfileId", "main")
        .put("roster", JSONObject().put("profiles", JSONObject()
            .put("main", profile("main", "shared", "uid-main"))
            .put("other", profile("other", "shared", "uid-main"))))
        .put("hostProfilePreferences", JSONObject().put("main", JSONObject().put("accentID", "ember").put("oled", false)
            .put("textScale", 1.0)).put("modifiedSeconds", 1.0))
        .put("nativeHostPreferenceState", JSONObject().put("document", JSONObject().put("globals", JSONObject().put("fields", JSONObject()
            .put("stremiox.theme.accent", JSONObject().put("value", "ember"))
            .put("stremiox.directLinksOnly", JSONObject().put("value", false))))))
        .put("nativeSync", JSONObject().put("addons", JSONObject().put("base", JSONObject()))
            .put("accountSlots", JSONObject().put("main", slot("shared", "uid-main"))))
}
