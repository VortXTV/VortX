package com.vortx.android.sources

import android.content.SharedPreferences
import com.vortx.android.engine.SourceListModel
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.singularity.SourceIndexServeSource
import com.vortx.android.torbox.TorBoxSearchSource
import com.vortx.android.ui.tv.TvSourceItem
import com.vortx.android.ui.tv.tvSourceWindow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy

class SourcePinInstallationTest {
    private val one = "https://provider.invalid/one/manifest.json"
    private val two = "https://provider.invalid/two/manifest.json?choice=private"
    private val first = StreamSource("file#one", "Same", "1080p", bingeGroup = "show123",
        url = "https://media.invalid/file", nativePlaybackToken = "one")
    private val second = first.copy(id = "file#two", nativePlaybackToken = "two")
    private val active = SourcePinContext("series", true)
    private var viewer = "viewer"
    private val values = mutableMapOf<String, String>()
    private val key = SourcePinStore.preferenceKey(viewer)

    private fun descriptor(url: String, name: String = "Same") = JSONObject().put("transportUrl", url)
        .put("manifest", JSONObject().put("name", name).put("id", "same.manifest"))

    private val installed = SourcePinOrigin.installed(viewer, listOf(descriptor(one), descriptor(two)))
    private val a = StreamGroup("Same", listOf(first), one, installed.getValue(one))
    private val b = StreamGroup("Same", listOf(second), two, installed.getValue(two))
    private val groups = listOf(a, b)

    private fun store(): SourcePinStore {
        val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { proxy, method, args ->
            when (method.name) {
                "putString" -> { values[args[0] as String] = args[1] as String; proxy }
                "apply" -> null
                else -> error(method.name)
            }
        }
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            when (method.name) {
                "getString" -> values[args[0]] ?: args[1]
                "edit" -> editor
                else -> error(method.name)
            }
        }
        return SourcePinStore(prefs as SharedPreferences) { viewer }
    }

    private fun pin(scope: SourcePinScope = SourcePinScope.ENTRY): ResolvedPin {
        store().pin(second, b, scope, active)
        return requireNotNull(store().effectivePin(active))
    }

    @Test fun badgesAndRankingSelectOnlyThePinnedInstanceForBothOrderingModes() {
        val pin = pin()
        assertEquals(listOf(false, true), groups.map { SourcePinStore.matches(it.streams.single(), it.pinOrigin, pin) })
        val rows = tvSourceWindow(groups, emptySet(), 40, null).filterIsInstance<TvSourceItem.Row>()
        assertEquals(listOf(false, true), rows.map { SourcePinStore.matches(it.source, it.pinOrigin, pin) })
        for (order in listOf(false, true)) {
            val prefs = SourcePrefsSnapshot.DEFAULT.copy(useAddonOrder = order)
            assertSame(second, StreamRanking.best(groups, prefs, pin))
            assertSame(second, StreamRanking.rankedCandidates(groups, null, prefs = prefs, pin = pin).first())
        }
        val ranked = StreamRanking.rankedGroups(groups, SourcePrefsSnapshot.DEFAULT, pin)
        assertSame(second, ranked.first().streams.single())
        assertSame(b.pinOrigin, ranked.first().pinOrigin)
    }

    @Test fun entryDoesNotSubstituteAnotherInstallOrAnotherBingeGroupAtTheSameQuality() {
        val pin = pin()
        assertFalse(SourcePinStore.matches(first.copy(addon = "Other"), a.pinOrigin, pin))
        assertFalse(SourcePinStore.matches(second.copy(bingeGroup = "other"), b.pinOrigin, pin))
        assertFalse(SourcePinStore.matches(second.copy(bingeGroup = null), b.pinOrigin, pin))
        assertTrue(SourcePinStore.matches(second.copy(addon = "Renamed", title = "720p"), b.pinOrigin, pin))
        assertFalse(SourcePinStore.matches(second, null, pin))
        val quality = pin.copy(pin = pin.pin.copy(bingeGroup = null))
        assertTrue(SourcePinStore.matches(second, b.pinOrigin, quality))
        assertFalse(SourcePinStore.matches(second.copy(title = "720p"), b.pinOrigin, quality))
    }

    @Test fun globalSurvivesNewTitlesAndRenamesButNeverTransfersToARemainingOrReplacementInstall() {
        val pin = pin(SourcePinScope.GLOBAL)
        assertEquals(pin, store().effectivePin(SourcePinContext("different", false)))
        val renamed = SourcePinOrigin.installed(viewer, listOf(descriptor(two, "Renamed")))
        assertTrue(SourcePinStore.matches(second.copy(bingeGroup = "new", title = "720p"), renamed[two], pin))
        val removed = SourcePinOrigin.installed(viewer, listOf(descriptor(one)))
        assertFalse(SourcePinStore.matches(first, removed[one], pin))
        val changed = two.replace("private", "different")
        assertFalse(SourcePinStore.matches(second, SourcePinOrigin.installed(viewer, listOf(descriptor(changed)))[changed], pin))
    }

    @Test fun onlyUniqueLegacyNamesAndHostsMatchAcrossTheEntireInstalledSnapshot() {
        for (name in listOf("SAME", "Provider.invalid")) {
            val old = JSONObject().put("addon", name).put("quality", "1080p")
            values[key] = JSONObject().put("global", old).toString()
            val pin = requireNotNull(store().effectivePin(active))
            assertFalse(SourcePinStore.matches(first, a.pinOrigin, pin)) // second may be disabled or return nothing
            assertFalse(SourcePinStore.matches(second, b.pinOrigin, pin))
            val unique = SourcePinOrigin.installed(viewer, listOf(descriptor(one)))
            assertTrue(SourcePinStore.matches(first, unique.getValue(one), pin))
            assertFalse(SourcePinStore.matches(first, SourcePinOrigin.local("vortx.torbox.search"), pin))
            old.put("installation", JSONObject.NULL)
            values[key] = JSONObject().put("global", old).toString()
            assertFalse(SourcePinStore.matches(first, unique.getValue(one), requireNotNull(store().effectivePin(active))))
        }
    }

    @Test fun legacyCollisionsExplainHowToReplaceOnlyTheEffectivePinUntilTheViewerChooses() {
        val old = JSONObject().put("addon", "SAME").put("quality", "1080p").put("bingeGroup", "show123")
        val global = JSONObject().put("addon", "provider.INVALID").put("quality", "720p")
        values[key] = JSONObject().put("entry", JSONObject().put(active.metaId, old)).put("global", global).toString()
        val before = values.toMap()
        val pins = store()
        val legacy = requireNotNull(pins.effectivePin(active))
        // The second installation may be disabled, filtered out or still waiting for its first row.
        assertEquals("Pin for this show", SourcePinStore.repinAction(legacy, listOf(a), active.entryNoun))
        assertEquals("Pin everywhere", SourcePinStore.repinAction(pins.effectivePin(null), listOf(b), "movie"))
        assertTrue(groups.none { SourcePinStore.matches(it.streams.single(), it.pinOrigin, legacy) })
        assertEquals(before, values)

        pins.pin(second, b, SourcePinScope.ENTRY, active)
        val fresh = requireNotNull(store().effectivePin(active))
        assertNull(SourcePinStore.repinAction(fresh, groups, active.entryNoun))
        assertFalse(SourcePinStore.matches(first, a.pinOrigin, fresh))
        assertTrue(SourcePinStore.matches(second, b.pinOrigin, fresh))
        assertFalse(SourcePinStore.matches(second.copy(bingeGroup = "different"), b.pinOrigin, fresh))
        assertEquals("Pin everywhere", SourcePinStore.repinAction(store().effectivePin(null), groups, "movie"))
    }

    @Test fun aMissingSimilarUnusableOrForeignNameNeverRequestsAReplacement() {
        val old = ResolvedPin(SourcePin("Same", "1080p", ""), SourcePinScope.ENTRY, viewer)
        val near = SourcePinOrigin.installed(viewer, listOf(descriptor(one, "SAME"), descriptor(two, "Same Plus")))
        val unique = a.copy(pinOrigin = near.getValue(one))
        assertTrue(SourcePinStore.matches(first, unique.pinOrigin, old))
        assertNull(SourcePinStore.repinAction(old, listOf(unique), "movie"))
        assertNull(SourcePinStore.repinAction(null, groups, "movie"))
        assertNull(SourcePinStore.repinAction(old.copy(pin = old.pin.copy(addon = "Missing")), groups, "movie"))
        assertNull(SourcePinStore.repinAction(old.copy(pin = old.pin.copy(installation = "")), groups, "movie"))
        assertNull(SourcePinStore.repinAction(old.copy(profile = "other"), groups, "movie"))
        assertNull(SourcePinStore.repinAction(old, listOf(a.copy(pinOrigin = null)), "movie"))
        val archive = first.copy(archive = StreamSource.Archive(0, null, listOf(1L)))
        assertNull(SourcePinStore.repinAction(old, listOf(a.copy(streams = listOf(archive))), "movie"))
        assertEquals("Pin for this movie", SourcePinStore.repinAction(old, listOf(b), "movie"))
        val explicit = old.copy(pin = old.pin.copy(installation = a.pinOrigin!!.token(viewer)))
        assertNull(SourcePinStore.repinAction(explicit, groups, "movie"))
        assertTrue(SourcePinStore.matches(first, a.pinOrigin, explicit))
        assertFalse(SourcePinStore.matches(first.copy(title = "720p"), a.pinOrigin, explicit))
    }

    @Test fun changingBetweenIdenticalLabelsUpdatesBestAndOrderOnAnAlreadyOpenList() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val torbox = TorBoxSearchSource(scope = scope, fetchStreams = { _, _, _, _ -> error("Unexpected provider") })
        val index = SourceIndexServeSource(scope = scope, fetchStreams = { _, _ -> error("Unexpected provider") }, testMarker = Unit)
        val model = SourceListModel(scope, coalesceMs = 0L)
        val pins = store()
        try {
            model.setRawGroups(groups)
            for ((indexInList, group) in listOf(a, b, a).withIndex()) {
                val row = group.streams.single()
                pins.pin(row, group, SourcePinScope.ENTRY, active)
                model.setContext(SourceListModel.Context(metaId = active.metaId, pin = pins.effectivePin(active)))
                if (indexInList == 0) model.bind(torbox, index)
                val result = withTimeout(5_000L) { model.state.first { it.best === row } }
                assertSame(row, result.groups.first().streams.first())
            }
        } finally {
            model.close()
            torbox.close()
            index.close()
            scope.cancel()
        }
    }

    @Test fun legacyLocalLabelsNeverGiveAnInstalledImpostorPreference() {
        for (label in listOf("Singularity", "TorBox Search")) {
            val origin = SourcePinOrigin.installed(viewer, listOf(descriptor(one, label))).getValue(one)
            val old = SourcePin(label.uppercase(), "1080p", "")
            for (scope in SourcePinScope.entries) {
                assertFalse(SourcePinStore.matches(first, origin, ResolvedPin(old, scope, viewer)))
                val explicit = old.copy(installation = requireNotNull(origin.token(viewer)))
                assertTrue(SourcePinStore.matches(first, origin, ResolvedPin(explicit, scope, viewer)))
            }
        }
    }

    @Test fun pendingPickerAndLatePreviousProfileActionsCannotReadReplaceOrRemovePins() {
        val pin = pin()
        val late = store()
        val saved = values.toMap()
        for (other in listOf("default", "", "different")) {
            viewer = other
            assertNull(late.effectivePin(active))
            assertNull(late.entryPin(active))
            assertNull(late.global)
            assertEquals(0, late.pinnedCount)
            late.pin(first, a, SourcePinScope.GLOBAL, active)
            late.unpin(SourcePinScope.ENTRY, active)
            late.clearAll()
            assertEquals(saved, values)
        }
        late.ensureLoaded()
        late.pin(second, b, SourcePinScope.GLOBAL, active)
        assertEquals(saved, values)
        val foreign = SourcePinOrigin.installed(viewer, listOf(descriptor(two))).getValue(two)
        assertFalse(SourcePinStore.matches(second, foreign, pin))
        assertFalse(SourcePinStore.matches(second, foreign, pin.copy(profile = viewer)))
        viewer = "viewer"
        late.ensureLoaded()
        assertEquals(pin, late.effectivePin(active))
    }

    @Test fun unprovenOrStaleRowsCannotOverwriteAValidPin() {
        val pin = pin()
        store().pin(second.copy(), b, SourcePinScope.ENTRY, active)
        store().pin(first, b, SourcePinScope.ENTRY, active)
        store().pin(first, a.copy(pinOrigin = null), SourcePinScope.ENTRY, active)
        assertEquals(pin, store().effectivePin(active))
        assertTrue(values.getValue(key).contains("installation"))
        for (text in listOf(values.getValue(key), pin.toString(), b.pinOrigin.toString())) {
            assertFalse(text.contains("provider.invalid"))
            assertFalse(text.contains("choice"))
            assertFalse(text.contains("private"))
            assertFalse(text.contains("media.invalid"))
        }
        store().unpin(SourcePinScope.ENTRY, active)
        assertNull(store().effectivePin(active))
    }

    @Test fun canonicalTokenMatchesAppleAndAmbiguousCanonicalDuplicatesCannotBind() {
        val base = "HTTPS://PROVIDER.invalid:444/two%20x/manifest.json?tag=A%2FB"
        val alias = "https://provider.invalid:444/two%20x?tag=A%2FB"
        val expected = "5qd2FstIPx/OmfmJ7gcfp2wXSsDfMfTbFWYgcMaj+Cw="
        for (url in listOf(base, alias)) {
            val origin = SourcePinOrigin.installed(viewer, listOf(descriptor(url))).getValue(url)
            assertEquals(expected, origin.token(viewer))
        }
        val invalid = listOf(base, alias, "https://user@provider.invalid/", "https://provider.invalid/#x", "file:/path")
        assertTrue(SourcePinOrigin.installed(viewer, invalid.map { descriptor(it) }).isEmpty())
        assertTrue(SourcePinOrigin.installed("default", listOf(descriptor(one))).isEmpty())
    }

    @Test fun localSourceClassesAreDistinctProfileBoundAndRequireAStableOrigin() {
        val id = "5b04d89a-6c64-46e3-818d-6d9cff4975af"
        val allowed = listOf("mediaserver:" + id, "nzbindexer:" + id, "jsplugin:provider",
            "vortx.torbox.search", "vortx.singularity.sources")
        val tokens = allowed.map {
            val origin = requireNotNull(SourcePinOrigin.local(it))
            val token = requireNotNull(origin.token(viewer))
            assertNotEquals(token, origin.token("other"))
            assertEquals(token, origin.token(viewer))
            token
        }
        assertEquals(allowed.size, tokens.toSet().size)
        for (id in listOf("mediaserver:bad", "nzbindexer:", "jsplugin: ", "Same", two))
            assertNull(SourcePinOrigin.local(id))
    }
}
