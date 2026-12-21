package com.vortx.android.sources

import android.content.SharedPreferences
import com.vortx.android.backup.SettingsBackup
import com.vortx.android.engine.NativeAccountCoordinator
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.sync.NativePlaylistProfileGateway
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File
import java.lang.reflect.Proxy
import org.junit.Assert.*
import org.junit.Test

class SourcePatternListTest {
    private val empty = SourcePatternList.EMPTY
    private val first = requireNotNull(empty.preview("  H.265\r\nREMUX\nh.265\n\n"))
    private val local = requireNotNull(first.except("remux", true))
    private val sample = StreamSource("pattern-one", "addon", "Movie H.265", url = "https://example.invalid/a")
    private val second = StreamSource("pattern-two", "addon", "Movie REMUX", url = "https://example.invalid/b")

    @Test fun previewIsLiteralAndExceptionsSurviveRefreshWithoutTravelingWithTheList() {
        assertEquals("h.265\nremux", local.export)
        assertTrue(first.matches("movie remux"))
        assertFalse(local.matches("movie remux"))
        assertFalse(local.matches("movie hx265"))
        assertTrue(local.matches("movie h.265"))
        val updated = requireNotNull(local.preview("Remux\nWEB-DL"))
        assertEquals(listOf("web-dl"), updated.terms - local.terms.toSet())
        assertEquals(listOf("h.265"), local.terms - updated.terms.toSet())
        assertFalse(updated.matches("remux"))
        assertTrue(updated.matches("web-dl"))
        assertEquals(updated, SourcePatternList.decode(updated.encoded))
        assertTrue(requireNotNull(empty.preview(updated.export)).matches("remux"))
        val removed = requireNotNull(updated.preview("web-dl"))
        assertFalse(requireNotNull(removed.preview("remux")).matches("remux"))
        assertTrue(requireNotNull(updated.except("remux", false)).matches("remux"))
        assertNull(updated.except("never imported", true))
    }

    @Test fun invalidOrExpensiveInputNeverBecomesAPartialUpdate() {
        for (bad in listOf("", "\n ", "ok\n(a+)+$", "ok\n.*", "ok\nhttps://example.invalid/key",
            "name@example.invalid", "/home/viewer/video", "line\u0000", "test\u202Eabc", "a\n---",
            "x".repeat(49), " ".repeat(2048) + "a", (1..33).joinToString("\n"))) {
            assertNull(local.preview(bad))
            assertEquals(local, SourcePatternList.decode(local.encoded))
        }
        assertNotNull(local.preview((1..32).joinToString("\n") { "a".repeat(46) + it }))
        assertNull(SourcePatternList.decode("v2\n" + local.export))
        assertNull(SourcePatternList.decode(local.encoded + "\n"))
        assertFalse(java.util.Objects.toString(local).contains("remux"))
    }

    @Test fun phoneAndTvListsAutomaticPickAndCachedRanksUseTheSameEffectiveTerms() {
        val groups = listOf(StreamGroup("addon", listOf(sample, second)))
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(patterns = local)
        assertFalse(prefs.noFiltersActive)
        assertTrue(SourcePrefsSnapshot.DEFAULT.noFiltersActive)
        assertNotEquals(prefs.cacheTag, prefs.copy(patterns = first).cacheTag)
        assertFalse(prefs.cacheTag.contains("h.265"))
        for (originalOrder in listOf(false, true)) {
            val current = prefs.copy(useAddonOrder = originalOrder)
            assertEquals(listOf(second), StreamRanking.rankedGroups(groups, current).single().streams)
            assertEquals(listOf(second), StreamRanking.rankedCandidates(groups, null, prefs = current))
            assertEquals(second, StreamRanking.best(groups, current))
            assertEquals(2, StreamRanking.rankedFlat(groups, current.copy(patterns = empty)).size)
        }
        val rank = prefs.copy(avoidBehavior = "rank")
        assertTrue(StreamRanking.passesUserFilters(sample, rank))
        assertFalse(StreamRanking.passesUserFilters(sample, rank.copy(isKids = true)))
        assertEquals(StreamRanking.score(sample, rank.copy(patterns = empty)) - 20_000, StreamRanking.score(sample, rank))
        assertTrue(StreamRanking.pickReason(sample, rank).orEmpty().contains("ranked down by your Avoid list"))
        assertFalse(StreamRanking.pickReason(sample, rank).orEmpty().contains("h.265"))
        // A refreshed response can reuse the handle while changing the title.
        val refreshed = sample.copy(title = "Movie")
        assertEquals(StreamRanking.score(refreshed.copy(id = "pattern-control"), rank), StreamRanking.score(refreshed, rank))
        assertFalse(StreamRanking.pickReason(sample, rank.copy(useAddonOrder = true)).orEmpty().contains("ranked down"))
    }

    @Test fun manualFiltersRemainIndependentAndMatchingBothDemotesOnlyOnce() {
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(patterns = local, keywordsAreRegex = true,
            excludeRegex = Regex("re[m]ux"), includeRegex = Regex("movie"))
        assertFalse(StreamRanking.passesUserFilters(sample, prefs))
        assertTrue(StreamRanking.passesUserFilters(sample.copy(title = "Movie HX265"), prefs))
        assertFalse(StreamRanking.passesUserFilters(second, prefs))
        assertFalse(StreamRanking.passesUserFilters(second.copy(title = "Concert"), prefs))
        val plain = prefs.copy(keywordsAreRegex = false, excludeTerms = listOf("remux", "h.265"))
        assertFalse(StreamRanking.passesUserFilters(second, plain))
        assertEquals(-20_000, StreamRanking.chipScoreOffset("movie h.265", plain.copy(avoidBehavior = "rank")))
        assertEquals(-20_000, StreamRanking.chipScoreOffset("movie h.265", prefs.copy(avoidBehavior = "rank")))
    }

    @Test fun stalePreviewsAndOtherViewersCannotOverwriteOrExportTheSavedList() {
        val values = mutableMapOf(SourcePreferencesStore.EXCLUDE_KEY to "unchanged")
        val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { self, m, args ->
            when (m.name) {
                "putString" -> { values[args!![0] as String] = args[1] as String; self }
                "remove" -> { values.remove(args!![0] as String); self }
                "apply" -> Unit
                else -> error(m.name)
            }
        }
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, args ->
            when (m.name) {
                "getString" -> values[args!![0] as String]
                "edit" -> editor
                else -> error(m.name)
            }
        } as SharedPreferences
        fun viewer(account: String, profile: String) =
            SourceLimitViewer(requireNotNull(sourceLimitKey(account, profile)), PlaybackOwnerToken(), Any())
        val original = viewer("account", "owner")
        var now: SourceLimitViewer? = original
        val store = SourcePatternStore(prefs) { now }
        assertTrue(store.save(original, empty, local))
        var reads = 0
        val retired = SourcePatternStore(prefs) { if (reads++ == 0) original else null }
        assertEquals(empty, retired.rankingPatterns(false))
        assertFalse(store.save(original, empty, first))
        assertNull(store.export(original, first))
        assertEquals(local.export, store.export(original, local))
        val key = values.keys.single { it != SourcePreferencesStore.EXCLUDE_KEY }
        assertNotEquals(key, original.key)
        assertFalse(SettingsBackup.isSyncable(key))
        assertTrue(SourceSettingsRevision.affectsSourceResults(key))
        for (changed in listOf(null, viewer("other", "owner"), viewer("account", "child"),
            original.copy(token = PlaybackOwnerToken()), original.copy(profileAccess = Any()))) {
            now = changed
            assertNull(store.read(original))
            assertNull(store.export(original, local))
            assertFalse(store.save(original, local, empty))
            if (changed != null && changed.key != original.key) assertEquals(empty, store.read(changed))
        }
        now = original
        assertFalse(store.enabled(original))
        assertTrue(store.setEnabled(original, true))
        assertTrue(store.toggleException(original, empty, "remux"))
        val ignored = requireNotNull(store.exceptions(original))
        assertFalse(store.toggleException(original, empty, "av1"))
        assertEquals(local, store.read(original))
        assertEquals(listOf("remux"), ignored.terms)
        val target = object : NativePlaylistProfileGateway.Target {
            override val accountId = "account"
            override val profileId = "owner"
            override val receiptOwner = object : NativePlaylistProfileGateway.ReceiptOwner {}
        }
        val shared = requireNotNull(SourcePatternList.shared("v1\nremux"))
        val capture = NativeAccountCoordinator.PatternCapture(target,
            NativeAccountCoordinator.PatternRevision("writer", 1, shared))
        val projection = MutableStateFlow(SourcePatternSync.Snapshot(original, capture, false, 1))
        assertFalse(store.rankingPatterns(false, projection).matches("remux"))
        assertTrue(store.rankingPatterns(true, projection).matches("remux"))
        val childProjection = MutableStateFlow(SourcePatternSync.Snapshot(original, capture, true, 1))
        assertTrue(store.rankingPatterns(false, childProjection).matches("remux"))
        val exceptKey = values.keys.single { it.endsWith(".patternSync.except") }
        for (unknown in listOf("v2\nremux", "corrupt")) {
            values[exceptKey] = unknown
            assertTrue(store.rankingPatterns(true, projection).matches("remux"))
            assertTrue(store.rankingPatterns(false, projection).matches("remux"))
            assertNull(store.exceptions(original))
            assertFalse(store.toggleException(original, empty, "remux"))
            assertEquals(unknown, values[exceptKey])
        }
        values[exceptKey] = requireNotNull(ignored.wire)
        for (setting in values.keys.filter { it.contains(".patternSync") }) {
            assertFalse(SettingsBackup.isSyncable(setting))
            assertTrue(SourceSettingsRevision.affectsSourceResults(setting))
        }
        now = viewer("other", "owner")
        assertFalse(store.enabled(requireNotNull(now)))
        assertFalse(store.toggleException(original, ignored, "remux"))
        assertFalse(store.setEnabled(original, false))
        now = original
        assertTrue(store.setEnabled(original, false))
        assertNull(store.exceptions(original))
        assertEquals(local, store.rankingPatterns(false))
        assertTrue(store.setEnabled(original, true))
        assertEquals(ignored, store.exceptions(original))
        assertTrue(store.toggleException(original, ignored, "remux"))
        assertTrue(store.setEnabled(original, false))
        assertEquals(local, store.read(original))
        assertTrue(store.save(original, local, empty))
        assertTrue(store.save(original, empty, first))
        assertTrue(store.setEnabled(original, true))
        assertTrue(store.toggleException(original, empty, "remux"))
        forgetSourcePatterns(prefs, "other", "owner")
        assertEquals(first, store.read(original))
        assertTrue(store.enabled(original))
        forgetSourcePatterns(prefs, "account", "owner")
        assertFalse(store.enabled(original))
        assertEquals(empty, store.read(original))
        assertEquals(mapOf(SourcePreferencesStore.EXCLUDE_KEY to "unchanged"), values)
    }

    @Test fun sharedPatternsAlsoMatchEquivalentUnicodeInSourceNames() {
        val composed = "\uAC00"
        val decomposed = "\u1100\u1161"
        val shared = requireNotNull(SourcePatternList.sharedPreview(decomposed))
        assertTrue(shared.matches("video.$decomposed.1080p"))
        assertTrue(shared.matches("video.$composed.1080p"))
        assertFalse(shared.matches("video.\uAC01.1080p"))
        assertFalse(empty.withShared(shared, shared, kids = false).matches(decomposed))
        assertTrue(empty.withShared(shared, shared, kids = true).matches(decomposed))
        val imported = requireNotNull(empty.preview(decomposed))
        assertTrue(imported.matches(composed))
        assertEquals(decomposed, imported.export)
        assertFalse(requireNotNull(imported.except(decomposed, true)).matches(composed))
    }

    @Test fun sharedListIsCanonicalAndExceptionsOnlyAffectThatList() {
        val shared = requireNotNull(SourcePatternList.shared("v1\nremux\ncam"))
        assertEquals("v1\nremux\ncam", shared.wire)
        val mixed = "\u1100\u1161\n\uAC00"
        assertEquals("v1\n\uAC00", SourcePatternList.sharedPreview(mixed)?.wire)
        assertNull(SourcePatternList.shared("v1\n$mixed"))
        assertNull(SourcePatternList.shared("v1\n\u1100\u1161"))
        assertEquals(mixed, empty.preview(mixed)?.export) // preserve the local import format
        assertEquals(empty, SourcePatternList.shared(null))
        assertNull(SourcePatternList.shared("v1\nremux\nremux"))
        assertNull(SourcePatternList.shared("v1\nremux\n\ncam"))
        assertNull(SourcePatternList.shared("v1\n.*"))
        assertNull(SourcePatternList.shared("v1\nhttps://example.invalid"))
        val ignored = requireNotNull(empty.preview("remux\nh.265"))
        val merged = local.withShared(shared, ignored, kids = false)
        assertTrue(merged.matches("h.265"))
        assertTrue(merged.matches("cam"))
        assertFalse(merged.matches("remux"))
        assertTrue(local.withShared(shared, ignored, kids = true).matches("remux"))
        assertEquals(local, local.withShared(empty, ignored, false))
        assertEquals(2, first.withShared(first, empty, false).count)
    }

    @Test fun sharedSettingsAndRankingAreWiredForBothDevices() {
        fun code(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        assertTrue(code("ui/VortXApp").contains("SourcesSettingsScreen(onBack ="))
        assertTrue(code("ui/tv/TvSettingsScreen").contains("SourcesSettingsScreen(onBack ="))
        assertTrue(code("ui/screens/SourcesSettingsScreen").contains("SourcePatternSettings(store.patterns)"))
        assertTrue(code("sources/SourcePreferences").contains("patterns = patterns.rankingPatterns(isKids)"))
        assertTrue(code("ui/viewmodel/DetailViewModel").contains("sourcePrefs.snapshot("))
        assertTrue(code("engine/SourceListModel").contains("StreamRanking.applyUserFilters(direct, ctx.prefs)"))
    }
}
