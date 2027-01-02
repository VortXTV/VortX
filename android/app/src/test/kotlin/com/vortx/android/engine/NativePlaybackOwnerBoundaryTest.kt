package com.vortx.android.engine

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Same-viewer continuity policy: metadata and dormant records stay live; access fences revoke. */
class NativePlaybackOwnerBoundaryTest {
    private fun nativePlaybackOwnerBoundaryChanged(a: JSONObject, b: JSONObject) =
        nativePlaybackChange(a, b, "main") != NativePlaybackChange.NONE

    @Test fun inheritedSourceRulesRetirePreparedSourcesOnlyWhenUsed() {
        val child = state().put("activeProfileId", "other")
        child.getJSONObject("hostProfilePreferences").put("other", JSONObject().put("addonPreferences", JSONObject()))
        val changed = JSONObject(child.toString())
        changed.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
            .getJSONObject("settings").getJSONArray("disabledAddons").put("https://example.invalid")
        assertTrue(nativePlaybackChange(child, changed, "main") == NativePlaybackChange.INSTALLATIONS)
        for (s in listOf(child, changed)) s.getJSONObject("hostProfilePreferences").getJSONObject("other")
            .getJSONObject("addonPreferences").put("disabledAddonURLsOverride", JSONArray())
        assertFalse(nativePlaybackOwnerBoundaryChanged(child, changed))
        val reordered = JSONObject(child.toString())
        reordered.getJSONObject("hostProfilePreferences").getJSONObject("main")
            .put("addonPreferences", JSONObject().put("rankingOverride", JSONObject()))
        assertTrue(nativePlaybackOwnerBoundaryChanged(child, reordered))
        assertTrue(nativePlaybackOwnerBoundaryChanged(child, state()))
    }

    @Test fun sameViewerPresentationAndInactiveRosterMetadataDoNotRetirePlayback() {
        val before = state()
        val after = JSONObject(before.toString())
        after.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
            .put("name", "Renamed").put("rev", 8).put("updatedAt", 45)
        after.getJSONObject("roster").getJSONObject("profiles").put("other", profile("other", "shared", "uid-other"))
        after.getJSONObject("hostProfilePreferences").getJSONObject("main")
            .put("accentID", "changed").put("oled", true).put("textScale", 1.15)
        after.getJSONObject("hostProfilePreferences").put("other", JSONObject().put("playback", JSONObject().put("minResolution", 1080)))
        after.getJSONObject("nativeHostPreferenceState").getJSONObject("document").getJSONObject("globals").getJSONObject("fields")
            .getJSONObject("stremiox.theme.accent").put("value", "changed")
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, after))
    }

    @Test fun fillingInTheDefaultLanguageOfAnExistingCaptionRecordKeepsNext() {
        fun withPlayback(language: String?) = state().also {
            it.getJSONObject("hostProfilePreferences").getJSONObject("main")
                .put("playback", JSONObject().put("subColor", "yellow").put("audioLang", language))
        }
        val sparse = withPlayback(null)
        val empty = withPlayback("")
        assertFalse(nativePlaybackOwnerBoundaryChanged(sparse, empty))
        assertFalse(nativePlaybackOwnerBoundaryChanged(empty, sparse))
        assertTrue(nativePlaybackOwnerBoundaryChanged(withPlayback("fr"), empty))
        assertTrue(nativePlaybackOwnerBoundaryChanged(state(), empty))
    }

    @Test fun unrelatedPreferencesAndCaptionStyleNeverChangeSourceAdmission() {
        val before = state()
        val after = state()
        after.getJSONObject("hostProfilePreferences").getJSONObject("main")
            .put("playback", JSONObject().put("subSize", "large").put("subFont", "Other").put("subColor", "yellow")
                .put("subBackground", "black").put("subtitleLang", "de"))
            .put("tabOrder", JSONArray(listOf("home", "library")))
        val globals = after.getJSONObject("nativeHostPreferenceState").getJSONObject("document")
            .getJSONObject("globals").getJSONObject("fields")
        for (key in listOf("playerSize", "subSize", "trailerAutoplay", "language", "posterWidth", "spoilerBlur")) {
            globals.put("stremiox.$key", JSONObject().put("value", "changed").put("updatedAt", 3))
        }
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, after))
    }

    private fun installed(order: List<String> = emptyList(), clock: Long = 10): JSONObject {
        val records = JSONObject()
        for (id in listOf("a", "b")) {
            records.put(id, JSONObject().put("addedAt", clock).put("removedAt", 0).put("valueAt", clock)
                .put("value", JSONObject().put("transportUrl", id).put("manifest", JSONObject().put("name", id).put("id", id))))
        }
        return state().also { it.getJSONObject("nativeSync").getJSONObject("addons").put("main",
            JSONObject().put("records", records).put("order", JSONObject().put("ids", JSONArray(order)).put("updatedAt", clock))) }
    }

    @Test fun sameLiveInstallationsAndTheirEffectiveOrderSurviveNewClocks() {
        val before = installed()
        val after = installed(listOf("a", "b"), clock = 20)
        after.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main")
            .getJSONObject("records").put("retired", JSONObject().put("addedAt", 2).put("removedAt", 9)
                .put("valueAt", 2).put("value", JSONObject.NULL))
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, after))
        assertTrue(nativePlaybackChange(before, installed(listOf("b", "a")), "main") == NativePlaybackChange.SOURCES)
        val later = installed()
        val registry = later.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main")
        registry.getJSONObject("records").getJSONObject("a").put("addedAt", 11)
        assertTrue(nativePlaybackChange(before, later, "main") == NativePlaybackChange.SOURCES)
        registry.getJSONObject("order").put("ids", JSONArray(listOf("gone", "a")))
        assertFalse(nativePlaybackOwnerBoundaryChanged(before, later))
        for (key in listOf("manifest", "remove")) {
            val altered = installed()
            val row = altered.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main")
                .getJSONObject("records").getJSONObject("a")
            if (key == "manifest") row.getJSONObject("value").getJSONObject("manifest").put("name", "updated")
            else row.put("removedAt", 100)
            assertTrue(nativePlaybackChange(before, altered, "main") == NativePlaybackChange.INSTALLATIONS)
        }
    }

    @Test fun identicalLocalInstallationsCanFollowANewPublicationWithoutRevivingItsRows() {
        val installation = com.vortx.android.model.SourceInstallation()
        val slot = NativeInstalledSource(installation, 0, "channel")
        assertTrue(slot.match(0, "channel") === installation)
        assertTrue(slot.match(2, "channel") === installation)
        assertTrue(slot.match(1, "different") == null)
        assertTrue(slot.match(1, "") == null)
        assertTrue(NativeInstalledSource(installation, 0, null).match(1, null) == null)
        assertTrue(NativeInstalledSource(installation, 0, " ").match(1, " ") == null)
    }

    @Test fun familyEditAndManifestVersionKeepSourceButAccessAndCapabilitiesDoNot() {
        fun profile(state: JSONObject) = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("main")
        val before = installed()
        val version = installed()
        val manifest = version.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main")
            .getJSONObject("records").getJSONObject("a").getJSONObject("value").getJSONObject("manifest")
        manifest.put("version", "3.12.0")
        assertTrue(nativePlaybackChange(before, version, "main") == NativePlaybackChange.NONE)
        val anonymous = installed()
        anonymous.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main")
            .getJSONObject("records").getJSONObject("a").getJSONObject("value").getJSONObject("manifest").remove("id")
        manifest.remove("id")
        assertTrue(nativePlaybackChange(anonymous, version, "main") == NativePlaybackChange.INSTALLATIONS)
        manifest.put("id", "a").put("resources", JSONArray().put("stream"))
        assertTrue(nativePlaybackChange(before, version, "main") == NativePlaybackChange.INSTALLATIONS)
        val edit = installed()
        profile(edit).getJSONObject("parental").put("familyEdit", true)
        assertTrue(nativePlaybackChange(before, edit, "main") == NativePlaybackChange.NONE)
        profile(edit).getJSONObject("parental").put("maxAge", 12)
        assertTrue(nativePlaybackChange(before, edit, "main") == NativePlaybackChange.VIEWER)
    }

    @Test fun addingAnotherViewerKeepsOnlyAnUnchangedPlaybackPolicy() {
        val single = state()
        single.getJSONObject("roster").getJSONObject("profiles").remove("other")
        val expanded = state()
        assertFalse(nativePlaybackOwnerBoundaryChanged(single, expanded))
        val policy = expanded.getJSONObject("roster").getJSONObject("profiles")
            .getJSONObject("main").getJSONObject("parental")
        policy.put("maturityCeiling", 12)
        assertTrue(nativePlaybackChange(single, expanded, "main") == NativePlaybackChange.VIEWER)
    }

    @Test fun onlyViewerAndAccessChangesRetireCurrentPlayback() {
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
        val expected = listOf(NativePlaybackChange.VIEWER, NativePlaybackChange.VIEWER, NativePlaybackChange.INSTALLATIONS,
            NativePlaybackChange.SOURCES, NativePlaybackChange.SOURCES)
        changes.forEachIndexed { index, change ->
            org.junit.Assert.assertEquals(expected[index], nativePlaybackChange(state(), state().also(change), "main"))
        }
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
            it.getJSONObject("nativeSync").getJSONObject("addons").put(id,
                installed().getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("main"))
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
