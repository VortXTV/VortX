package com.vortx.android.ui.tv

import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class TvAppPinsTest {
    @get:Rule val temp = TemporaryFolder()
    private val a = "example.a/example.a.Main"
    private val b = "example.b/example.b.Launcher"
    private val c = "example.c/example.c.Main"

    @Test fun emptyHomeDoesNotDiscoverAppsAndEditsPreserveOrderPerViewer() {
        val file = File(temp.root, "adult")
        val other = TvAppPins({ File(temp.root, "other") }) { true }
        val store = TvAppPins({ file }) { true }
        assertEquals(emptyList<String>(), store.read())
        assertFalse(file.exists())
        assertFalse(store.admits(a) { error("unselected") })
        assertFalse(store.edit(emptyList(), a, TvAppEdit.ADD) { false })
        assertTrue(store.edit(emptyList(), a, TvAppEdit.ADD) { it == a })
        assertFalse(store.edit(listOf(a), a, TvAppEdit.ADD) { true })
        assertFalse(store.edit(emptyList(), b, TvAppEdit.ADD) { true })
        assertTrue(store.edit(listOf(a), b, TvAppEdit.ADD) { true })
        assertTrue(store.edit(listOf(a, b), c, TvAppEdit.ADD) { true })
        assertFalse(store.edit(listOf(a, b, c), a, TvAppEdit.UP))
        assertFalse(store.edit(listOf(a, b, c), c, TvAppEdit.DOWN))
        assertTrue(store.edit(listOf(a, b, c), b, TvAppEdit.UP))
        assertTrue(store.edit(listOf(b, a, c), a, TvAppEdit.DOWN))
        assertEquals(listOf(b, c, a), TvAppPins({ file }) { true }.read())
        assertEquals(emptyList<String>(), other.read())
        assertTrue(store.admits(b) { it == b })
        assertFalse(store.admits(b) { false })
        assertTrue(store.edit(listOf(b, c, a), b, TvAppEdit.REMOVE))
        assertFalse(store.admits(b) { true })
        assertTrue(store.edit(listOf(c, a), c, TvAppEdit.REMOVE))
        assertTrue(store.edit(listOf(a), a, TvAppEdit.REMOVE))
        assertFalse(file.exists())
    }

    @Test fun profileOrForegroundLossDuringRecheckRejectsAddingAndLaunching() {
        var active = true
        val file = File(temp.root, "viewer")
        val store = TvAppPins({ file }) { active }
        assertFalse(store.edit(emptyList(), a, TvAppEdit.ADD) { active = false; true })
        assertFalse(file.exists())
        assertNull(store.read())
        active = true
        assertTrue(store.edit(emptyList(), a, TvAppEdit.ADD) { true })
        assertFalse(store.admits(a) { active = false; true })
        assertFalse(store.edit(listOf(a), a, TvAppEdit.REMOVE))
        active = true
        assertEquals(listOf(a), store.read())
    }

    @Test fun malformedDuplicatedOrOversizeStateIsNeverAQueryOrLaunchTarget() {
        val file = File(temp.root, "viewer")
        val store = TvAppPins({ file }) { true }
        for (bad in listOf("", "example.a", "example.a/", "../x", "a/\n$a", "$a\n$a", "x".repeat(65537))) {
            assertFalse(store.edit(emptyList(), bad, TvAppEdit.ADD) { error("invalid input") })
            file.writeText(bad)
            assertNull(store.read())
            assertFalse(store.admits(a) { error("corrupt state") })
            assertTrue(file.delete())
        }
    }

    @Test fun onlyEnabledPublicUnrestrictedExternalTargetsCanBeOfferedOrResolved() {
        fun allowed(id: String = a, enabled: Boolean = true, exported: Boolean = true,
                    suspended: Boolean = false, permission: String? = null) =
            TvAppPins.offered(id, "example.home", enabled, exported, suspended, permission)
        assertTrue(allowed())
        assertTrue(allowed("example.home.extra/example.home.extra.Launcher"))
        assertFalse(allowed("example.home/example.home.Activity"))
        assertFalse(allowed("example.a/"))
        assertFalse(allowed(enabled = false))
        assertFalse(allowed(exported = false))
        assertFalse(allowed(suspended = true))
        assertFalse(allowed(permission = "example.permission"))
    }

    @Test fun limitAndCancelledEditsLeaveTheSelectedListIntact() {
        val store = TvAppPins({ File(temp.root, "owner") }) { true }
        val ids = (1..TvAppPins.LIMIT).map { "example.app$it/example.app$it.TvActivity" }
        ids.forEachIndexed { index, id ->
            assertTrue(store.edit(ids.take(index), id, TvAppEdit.ADD) { true })
        }
        assertFalse(store.edit(ids, a, TvAppEdit.ADD) { error("at capacity") })
        assertFalse(store.edit(ids, a, TvAppEdit.REMOVE))
        assertEquals(ids, store.read())
    }

    @Test fun remoteReturnsToTheExactActivityOnceAndNeverStealsInitialFocus() {
        val focus = TvAppReturn()
        assertNull(focus.consume(listOf(a, b)))
        focus.launched(b)
        assertEquals(b, focus.consume(listOf(c, b, a)))
        assertNull(focus.consume(listOf(c, b, a)))
        focus.launched(c)
        assertNull(focus.consume(listOf(b, a)))
        assertNull(focus.consume(listOf(c, b, a)))
    }

    @Test fun tvOnlyEditorAndHomeHaveNoSyncBackupOrBroadPackageInventory() {
        val src = sequenceOf("src/main", "app/src/main", "android/app/src/main").map(::File).first(File::isDirectory)
        val tv = File(src, "kotlin/com/vortx/android/ui/tv")
        val code = File(tv, "TvFavouriteApps.kt").readText()
        val manifest = File(src, "AndroidManifest.xml").readText()
        assertTrue("TvFavouriteAppsRow()" in File(tv, "TvShell.kt").readText())
        assertTrue("TvFavouriteAppsEditor()" in File(tv, "TvCustomizeHomeScreen.kt").readText())
        assertTrue("android.intent.category.LEANBACK_LAUNCHER" in manifest.substringAfter("<queries>").substringBefore("</queries>"))
        assertFalse("QUERY_ALL_PACKAGES" in manifest)
        for (token in listOf("noBackupFilesDir", "isUnrestrictedAdult", "usesEngineHistory", "preparedPlaybackAccess",
            "isPickerRosterCurrent", "Lifecycle.State.RESUMED", "CATEGORY_LEANBACK_LAUNCHER", ".setPackage(",
            ".exported", ".enabled", "FLAG_SUSPENDED", "focusRequester", "onDismissRequest", "contentDescription")) {
            assertTrue(token, token in code)
        }
        for (token in listOf("getInstalled", "getSharedPreferences", "rememberSaveable", "Log.", "Intent.ACTION_VIEW")) {
            assertFalse(token, token in code)
        }
    }
}
