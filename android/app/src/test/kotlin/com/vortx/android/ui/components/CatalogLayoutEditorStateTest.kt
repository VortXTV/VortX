package com.vortx.android.ui.components

import androidx.compose.runtime.mutableStateOf
import com.vortx.android.data.AddonAccountSetupRequiredException
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.home.CatalogLayout
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.model.InstalledAddon
import com.vortx.android.profile.LayoutMemoryPreferences
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Customize Home catalog section's state: what it loads, how often it reads manifests, and its errors. */
class CatalogLayoutEditorStateTest {
    private val url = "https://addon.example.test/manifest.json"
    private val movies = "$url|movie|top"
    private val shows = "$url|series|top"
    private val addon = InstalledAddon(url, "Extras", rawDescriptorJson = JSONObject().put("transportUrl", url)
        .put("manifest", JSONObject().put("name", "Extras").put("catalogs", JSONArray()
            .put(JSONObject().put("type", "movie").put("id", "top").put("name", "Popular"))
            .put(JSONObject().put("type", "series").put("id", "top").put("name", "Popular"))))
        .toString())

    @Test fun `manifests are read once and the arranged list is reused until the layout changes`() = runTest {
        val layout = mutableStateOf(CatalogLayout())
        val state = state(Repository(Result.success(listOf(addon))), layout)
        state.load()

        val first = state.entries
        assertEquals(listOf(movies, shows), first.map { it.key })
        assertSame("reading the list again re-parses nothing", first, state.entries)

        layout.value = CatalogLayout(hidden = setOf(shows), order = listOf(shows))
        val moved = state.entries
        assertNotSame(first, moved)
        assertEquals(listOf(shows, movies), moved.map { it.key })
        assertTrue(moved.first().hidden)
        assertSame(moved, state.entries)
    }

    @Test fun `a failed load can be tried again`() = runTest {
        val repository = Repository(Result.failure(IllegalStateException("offline")))
        val state = state(repository, mutableStateOf(CatalogLayout()))
        state.load()
        assertEquals(CatalogLayoutEditorState.LoadProblem.FAILED, state.loadProblem)
        assertTrue(state.entries.isEmpty())

        val before = state.loadRequest
        state.retry()
        assertEquals("Try again asks for a fresh load", before + 1, state.loadRequest)
        repository.result = Result.success(listOf(addon))
        state.load()
        assertNull(state.loadProblem)
        assertEquals(listOf(movies, shows), state.entries.map { it.key })
    }

    @Test fun `a viewer who must sign in is told so rather than asked to wait`() = runTest {
        val state = state(Repository(Result.failure(AddonAccountSetupRequiredException())), mutableStateOf(CatalogLayout()))
        state.load()
        assertEquals(CatalogLayoutEditorState.LoadProblem.SIGN_IN, state.loadProblem)
    }

    @Test fun lateManifestResultCannotOverwriteNewerHomeCatalogueInventory() = runTest {
        val pending = CompletableDeferred<Result<List<InstalledAddon>>>()
        var calls = 0
        val newest = addon.copy(transportUrl = "https://bingecat.com/stremio/test/manifest.json")
        val repository = object : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
            override suspend fun homeCatalogAddons(): Result<List<InstalledAddon>> =
                if (++calls == 1) pending.await() else Result.success(listOf(newest))
        }
        val editor = state(repository, mutableStateOf(CatalogLayout()))
        val old = launch(start = CoroutineStart.UNDISPATCHED) { editor.load() }
        editor.load()
        pending.complete(Result.success(listOf(addon)))
        old.join()
        assertEquals(listOf(newest), editor.addons)
        assertTrue(editor.entries.all { it.bingeCat })
    }

    @Test fun unavailableAccountShowsSignInWithoutReadingAnyInventory() = runTest {
        val repository = object : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
            override suspend fun homeCatalogAddons(): Result<List<InstalledAddon>> = error("No account")
        }
        val editor = CatalogLayoutEditorState(CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {}),
            repository, mutableStateOf(CatalogLayout())) { false }
        editor.load()
        assertEquals(CatalogLayoutEditorState.LoadProblem.SIGN_IN, editor.loadProblem)
        assertNull(editor.addons)
    }

    @Test fun profileRetirementWhileLoadingCannotPublishTheOldInventory() = runTest {
        val pending = CompletableDeferred<Result<List<InstalledAddon>>>()
        var current = true
        val repository = object : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
            override suspend fun homeCatalogAddons() = pending.await()
        }
        val editor = CatalogLayoutEditorState(CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {}),
            repository, mutableStateOf(CatalogLayout())) { current }
        val old = launch(start = CoroutineStart.UNDISPATCHED) { editor.load() }
        current = false
        pending.complete(Result.success(listOf(addon)))
        old.join()
        assertNull(editor.addons)
        assertTrue(editor.entries.isEmpty())
    }

    private fun state(repository: CatalogRepository, layout: androidx.compose.runtime.State<CatalogLayout>) =
        CatalogLayoutEditorState(CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {}),
            repository, layout)

    private class Repository(var result: Result<List<InstalledAddon>>) :
        CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
        override suspend fun installedAddons(): Result<List<InstalledAddon>> = error("Customize Home lists the Home order")
        override suspend fun homeCatalogAddons(): Result<List<InstalledAddon>> = result
    }
}
