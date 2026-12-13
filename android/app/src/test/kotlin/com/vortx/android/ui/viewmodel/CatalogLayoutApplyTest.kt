package com.vortx.android.ui.viewmodel

import com.vortx.android.backup.SettingsBackup
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.home.CatalogLayout
import com.vortx.android.home.CatalogLayoutPolicy
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.ProfileDiscoveryPreferences
import com.vortx.android.profile.ProfileDiscoveryPreferencesStore
import com.vortx.android.ui.UiState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Android Home honours the synced `hiddenCatalogs` and `catalogOrder` exactly as Apple's board does. */
@OptIn(ExperimentalCoroutinesApi::class)
class CatalogLayoutApplyTest {
    private val item = MetaItem("tt1", MediaType.MOVIE, "One")
    private val a = "https://a.example.test/manifest.json|movie|top"
    private val b = "https://b.example.test/manifest.json|movie|top"
    private val c = "https://c.example.test/providers=one,two/manifest.json|series|new"
    private val continueRow = Catalog("continue", "Continue Watching", listOf(item))
    private val topPicks = Catalog("vortx.home.topPicks", "Top Picks for you", listOf(item))
    private fun row(key: String) = Catalog(key, key.substringBefore('|'), listOf(item))

    @Test fun `only add-on catalog rows are hidden and reordered, every other row keeps its slot`() {
        val rows = listOf(continueRow, row(a), topPicks, row(b), row(c))
        val applied = CatalogLayoutPolicy.applyToHome(rows, CatalogLayout(hidden = setOf(b), order = listOf(c, a)))
        assertEquals(listOf("continue", c, "vortx.home.topPicks", a), applied.rows.map { it.id })
        assertEquals(1, applied.hiddenCount)
    }

    @Test fun `an empty layout leaves Home untouched`() {
        val rows = listOf(continueRow, row(a), row(b))
        val applied = CatalogLayoutPolicy.applyToHome(rows, CatalogLayout())
        assertEquals(rows, applied.rows)
        assertEquals(0, applied.hiddenCount)
    }

    @Test fun `hiding a catalog that is not on Home hides nothing`() {
        val applied = CatalogLayoutPolicy.applyToHome(listOf(continueRow, row(a)), CatalogLayout(hidden = setOf(b)))
        assertEquals(0, applied.hiddenCount)
    }

    @Test fun `the store reads the layout another device synced and follows profile switches`() {
        val prefs = LayoutMemoryPreferences()
        ProfileDiscoveryPreferencesStore.apply(
            ProfileDiscoveryPreferences(hiddenCatalogs = listOf(b), catalogOrder = listOf(c, a)), resetUnset = true, prefs = prefs)
        val store = CatalogLayoutStore(prefs, LayoutMemoryPreferences(), capture = {})
        assertEquals(CatalogLayout(hidden = setOf(b), order = listOf(c, a)), store.state.value)

        ProfileDiscoveryPreferencesStore.apply(ProfileDiscoveryPreferences(), resetUnset = true, prefs = prefs)
        assertEquals(CatalogLayout(), store.state.value)
    }

    @Test fun `local edits write the shared fields, capture the profile and retire the note`() {
        val prefs = LayoutMemoryPreferences()
        var captures = 0
        val store = CatalogLayoutStore(prefs, LayoutMemoryPreferences(), capture = { captures++ })
        assertFalse(store.noteSeen)

        store.setHidden(b, hidden = true)
        assertEquals(listOf(b), ProfileDiscoveryPreferencesStore.capture(prefs).hiddenCatalogs)
        assertTrue(store.noteSeen)
        store.setOrder(listOf(c, a))
        assertEquals(listOf(c, a), ProfileDiscoveryPreferencesStore.capture(prefs).catalogOrder)
        store.setHidden(b, hidden = false)
        assertEquals(emptyList<String>(), ProfileDiscoveryPreferencesStore.capture(prefs).hiddenCatalogs)
        store.resetOrder()
        assertEquals(emptyList<String>(), ProfileDiscoveryPreferencesStore.capture(prefs).catalogOrder)
        assertEquals(4, captures)
    }

    @Test fun `the note flag stays on this device and never rides a settings backup`() {
        val settings = LayoutMemoryPreferences()
        val device = LayoutMemoryPreferences()
        val store = CatalogLayoutStore(settings, device, capture = {})
        store.markNoteSeen()
        store.setHidden(b, hidden = true)
        assertTrue(store.noteSeen)
        assertFalse("the settings file a backup reads never holds the flag",
            settings.all.containsKey(CatalogLayoutStore.NOTE_SEEN_KEY))
        val restored = SettingsBackup.makeBackup(settings.all, bundleId = "com.vortx.test")
            ?.let(SettingsBackup::restoreValues).orEmpty()
        assertFalse(restored.containsKey(CatalogLayoutStore.NOTE_SEEN_KEY))
        // The next launch on this device still remembers it.
        assertTrue(CatalogLayoutStore(settings, device, capture = {}).noteSeen)
        assertFalse(CatalogLayoutStore(settings, LayoutMemoryPreferences(), capture = {}).noteSeen)
    }

    @Test fun `an edit keeps saved keys for catalogs this device cannot see`() {
        val prefs = LayoutMemoryPreferences()
        val store = CatalogLayoutStore(prefs, LayoutMemoryPreferences(), capture = {})
        store.setOrder(listOf(a, "elsewhere|movie|x", b))
        store.saveVisibleOrder(listOf(b, a))
        assertEquals(listOf(b, a, "elsewhere|movie|x"), store.state.value.order)
    }

    @Test fun `Home applies the synced layout and shows the note once`() = runTest {
        val prefs = LayoutMemoryPreferences()
        ProfileDiscoveryPreferencesStore.apply(
            ProfileDiscoveryPreferences(hiddenCatalogs = listOf(b), catalogOrder = listOf(c, a)), resetUnset = true, prefs = prefs)
        val store = CatalogLayoutStore(prefs, LayoutMemoryPreferences(), capture = {})
        val fixture = fixture(store, listOf(continueRow, row(a), row(b), row(c)))
        runCurrent()

        assertEquals(listOf("continue", c, a), fixture.viewModel.rowIds())
        assertTrue(fixture.viewModel.catalogLayoutNote.value)

        fixture.viewModel.dismissCatalogLayoutNote()
        assertFalse(fixture.viewModel.catalogLayoutNote.value)
        assertTrue(store.noteSeen)

        // A later synced change repaints Home without a reload, and the note stays retired.
        ProfileDiscoveryPreferencesStore.apply(
            ProfileDiscoveryPreferences(hiddenCatalogs = listOf(a, c), catalogOrder = emptyList()), resetUnset = true, prefs = prefs)
        runCurrent()
        assertEquals(listOf("continue", b), fixture.viewModel.rowIds())
        assertFalse(fixture.viewModel.catalogLayoutNote.value)
        fixture.close()
    }

    @Test fun `no note when nothing on Home was hidden`() = runTest {
        val prefs = LayoutMemoryPreferences()
        ProfileDiscoveryPreferencesStore.apply(
            ProfileDiscoveryPreferences(hiddenCatalogs = emptyList(), catalogOrder = listOf(b, a)), resetUnset = true, prefs = prefs)
        val fixture = fixture(CatalogLayoutStore(prefs, LayoutMemoryPreferences(), capture = {}), listOf(continueRow, row(a), row(b)))
        runCurrent()
        assertEquals(listOf("continue", b, a), fixture.viewModel.rowIds())
        assertFalse(fixture.viewModel.catalogLayoutNote.value)
        fixture.close()
    }

    @Test fun `no note after the viewer hid a row on this device`() = runTest {
        val store = CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})
        val fixture = fixture(store, listOf(continueRow, row(a), row(b)))
        runCurrent()
        store.setHidden(a, hidden = true)
        runCurrent()
        assertEquals(listOf("continue", b), fixture.viewModel.rowIds())
        assertFalse(fixture.viewModel.catalogLayoutNote.value)
        fixture.close()
    }

    private fun TestScope.fixture(store: CatalogLayoutStore, rows: List<Catalog>): Fixture {
        val main = StandardTestDispatcher(testScheduler, "home-main")
        val scope = CoroutineScope(SupervisorJob() + main)
        val viewModel = HomeViewModel(repo = FixedRepository(rows), catalogLayout = store,
            dismissalDispatcher = main, scopeOverride = scope)
        return Fixture(viewModel, scope)
    }

    private class Fixture(val viewModel: HomeViewModel, private val scope: CoroutineScope) {
        fun close() = scope.cancel()
    }

    private class FixedRepository(rows: List<Catalog>) : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
        private val owner = ContinueWatchingOwner("profile", "account.profile", "principal.profile", true, 1L)
        private val updates = MutableSharedFlow<HomeUpdate>(replay = 1).apply {
            tryEmit(HomeUpdate(rows = rows, generation = 1L, sequence = 1L, profileId = "profile", owner = owner))
        }
        override fun continueWatchingOwner(): ContinueWatchingOwner = owner
        override fun homeUpdates(): Flow<HomeUpdate> = updates
    }

    private fun HomeViewModel.rowIds(): List<String> = (state.value as UiState.Success<List<Catalog>>).data.map { it.id }
}
