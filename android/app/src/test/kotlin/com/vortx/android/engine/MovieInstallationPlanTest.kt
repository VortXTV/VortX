package com.vortx.android.engine

import com.vortx.android.assertDiagnosticOmits
import com.vortx.android.sources.SourcePinOrigin
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MovieInstallationPlanTest {
    private fun descriptor(slot: Int) = JSONObject().put("transportUrl", "https://p$slot.invalid/config/manifest.json")
        .put("manifest", JSONObject().put("id", "provider").put("name", "Provider $slot"))
    private val descriptors = List(6, ::descriptor)
    private fun addon(index: Int): VortxResourceAddon {
        val row = descriptors[index]
        return VortxResourceAddon.fromTransportUrl(row.getString("transportUrl"), row.getJSONObject("manifest").toString())
    }
    private val enabled = listOf(5, 2, 3, 0).map(::addon)
    private fun snapshot(viewer: String = "owner", disabled: List<Int> = listOf(1, 4),
                         ranked: List<Int> = listOf(5, 2, 3, 0)): VortxNativeRead {
        fun urls(values: List<Int>) = JSONArray(values.map { descriptors[it].getString("transportUrl") })
        val prefs = JSONObject().put("disabledAddonURLsOverride", urls(disabled))
            .put("rankingOverride", JSONObject().put("addonOrder", urls(ranked)))
        val state = JSONObject().put("hostProfilePreferences", JSONObject().put(viewer, JSONObject().put("addonPreferences", prefs)))
        return VortxNativeRead(VortxNativeOwner(VortxAccountScope("movie-fixture", "owner"), viewer, 1L), state)
    }

    @Test fun precomputedInstallationWorkRestoresOnlyFreshUrlsAndManifestsInTheOriginalOrder() {
        val plan = checkNotNull(MovieInstallationPlan.prepare(snapshot(), descriptors, enabled))
        val fresh = List(6, ::descriptor)
        fresh[3].getJSONObject("manifest").put("version", "2")
        val result = checkNotNull(plan.restore(snapshot(), fresh))
        assertEquals(enabled.map { it.id }, result.addons.map { it.id })
        assertEquals("2", JSONObject(result.addons[2].manifestJson!!).getString("version"))
        assertEquals(SourcePinOrigin.installed("owner", fresh), result.pins)
        assertDiagnosticOmits(plan, "config")
    }

    @Test fun foreignReorderedOrExcessiveInstallationsDoNotReuseTheProjection() {
        val plan = checkNotNull(MovieInstallationPlan.prepare(snapshot(), descriptors, enabled))
        assertNull(plan.restore(snapshot("other"), descriptors))
        assertNull(plan.restore(snapshot(), descriptors.reversed()))
        assertNull(plan.restore(snapshot(), descriptors.dropLast(1)))
        assertNull(plan.restore(snapshot(), List(6, ::descriptor).also { it[2].put("transportUrl", "https://changed.invalid/manifest.json") }))
        assertNull(MovieInstallationPlan.prepare(snapshot(), List(100, ::descriptor), enabled))
        assertNull(MovieInstallationPlan.prepare(snapshot(), descriptors + descriptors.first(), enabled))
    }

    @Test fun aFreshDisabledOrRankingOverrideRejectsTheOldOrderEvenWithIdenticalRawDescriptors() {
        val plan = checkNotNull(MovieInstallationPlan.prepare(snapshot(), descriptors, enabled))
        assertNull(plan.restore(snapshot(disabled = listOf(1, 2, 4)), descriptors))
        assertNull(plan.restore(snapshot(ranked = listOf(3, 2, 0, 5)), descriptors))
        assertNotNull(plan.restore(snapshot(), descriptors))
    }
}
