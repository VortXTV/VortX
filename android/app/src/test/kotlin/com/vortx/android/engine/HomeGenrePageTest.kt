package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeLayoutStore
import com.vortx.android.home.applyHomeLayout
import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.homeRowsWithFolders
import com.vortx.android.ui.homeRowsWithHub
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class HomeGenrePageTest {
    private val url = "https://fixture.test/private/manifest.json"
    private val manifest = """{"id":"org.demo","resources":[{"name":"catalog","types":["movie"]}],"catalogs":[
        {"id":"recent","type":"movie","name":"Recent","extra":[{"name":"genre","options":["Drama","None"]},{"name":"skip"}]}]}"""
    private val installed = VortxResourceAddon.fromTransportUrl(url, manifest)
    private val entry = CatalogLayoutEditor.catalogs(listOf(
        InstalledAddon(url, "Fixture", rawDescriptorJson = """{"manifest":$manifest}"""))).single()
    private val row = entry.localId
    private val choice = entry.genres.filterValues { it == "None" }.keys.single()
    private val folder = HomeLayout.folderKey("folder")
    private val layout = HomeLayout().group(folder, "Films", listOf(row)).selectGenre(row, choice)
    private val initial = Catalog(entry.key, "Recent", listOf(item(1)), hasNextPage = true, pageGeneration = UUID.randomUUID())
    private val mount = Any()
    private var owner: HomeLayoutStore.Owner? = HomeLayoutStore.Owner("viewer", "adult", Any(), Any())
    private val store = HomeLayoutStore({ owner }, { layout.encode() }) { _, _ -> }
    private fun access(hidden: Set<String> = emptySet()) =
        HomeLayoutAccess(store, checkNotNull(owner), store.revision.value, hidden, mount)
    private fun item(index: Int) = MetaItem("tt$index", MediaType.MOVIE, "Film $index")

    @Test fun filteredSlotsNeverShowOrPageTheOriginalBoardEvenDuringAChange() {
        val pending = layout.applyHomeLayout(listOf(initial)).single()
        assertTrue(pending.items.isEmpty())
        assertFalse(pending.hasNextPage)
        assertNull(pending.pageGeneration)
        val grouped = homeRowsWithFolders(homeRowsWithHub(listOf(pending), null), layout, null)
        assertTrue(grouped.single() is HomeRowItem.FolderRow)
        assertTrue(layout.toggleHidden(folder).applyHomeLayout(listOf(initial)).isEmpty())
        assertEquals(listOf(initial), layout.selectGenre(row, null).applyHomeLayout(listOf(initial)))
    }

    @Test fun directRequestIsOneInstalledTypedCatalogueAndNeverFallsBack() {
        val access = access()
        val (request, addons) = checkNotNull(homeGenreRequest(listOf(installed), access, row))
        assertEquals(VortxResourceRequest.Resource.CATALOG, request.resource)
        assertEquals("recent", request.id)
        assertEquals(listOf("genre" to "None"), request.extra)
        assertSame(installed, addons.single())
        assertNull(homeGenreRequest(listOf(installed), access(setOf(row)), row))
        assertNull(homeGenreRequest(listOf(installed, installed), access, row))
        for (changed in listOf(manifest.replace("None", "none"), manifest.replace("org.demo", "replacement"),
            manifest.replace("\"catalog\"", "\"meta\""), manifest.replace("\"options\"", "\"isRequired\":true,\"options\""))) {
            assertNull(homeGenreRequest(listOf(installed.copy(manifestJson = changed)), access, row))
        }
        assertNull(homeGenreRequest(listOf(VortxResourceAddon.fromTransportUrl(url.replace("private", "other"), manifest)), access, row))
        assertTrue(access.save(layout.toggleHidden(folder)))
        assertNull(homeGenreRequest(listOf(installed), access, row))
        assertNull(homeGenreRequest(listOf(installed), access(), row))
    }

    @Test fun oversizedSinglePageIsDisclosedAndCannotAdvancePastTheBound() = runBlocking {
        val model = HomeGenreRow(entry, "None", { true }) {
            Result.success(HomeCataloguePage((1..2001).map(::item), { true }, null))
        }
        model.load(model.state.value)
        assertEquals(2000, model.state.value.items.size)
        assertFalse(model.state.value.hasNextPage)
        assertTrue(model.limited)
    }

    @Test fun cancelledFirstRequestCanResumeAfterReopening() = runBlocking {
        val started = CompletableDeferred<Unit>()
        var calls = 0
        val model = HomeGenreRow(entry, "None", { true }) {
            if (++calls == 1) {
                started.complete(Unit)
                kotlinx.coroutines.awaitCancellation()
            }
            Result.success(HomeCataloguePage(listOf(item(2)), { true }, null))
        }
        val active = launch { model.startWhenVisible() }
        withTimeout(3000) { started.await() }
        active.cancel()
        // The next composition can enter before the prior request finishes unwinding cancellation.
        val reopened = launch(start = CoroutineStart.UNDISPATCHED) { model.startWhenVisible() }
        withTimeout(3000) { active.join(); reopened.join() }
        assertEquals(2, calls)
        assertEquals(listOf(item(2)), model.state.value.items)
    }

    @Test fun filteredRailKeepsPageIdentityRetriesAndStopsLateCompletions() = runBlocking {
        val access = access()
        var calls = 0
        val gate = CompletableDeferred<Unit>()
        val started = CompletableDeferred<Unit>()
        val rowPage = HomeGenreRow(entry, "None", access::isSnapshotCurrent) {
            calls++
            Result.success(HomeCataloguePage(listOf(item(2), item(3)), access::isSnapshotCurrent) {
                calls++
                if (calls == 2) Result.failure(IllegalStateException("temporarily unavailable"))
                else Result.success(HomeCataloguePage(listOf(item(3), item(4)), access::isSnapshotCurrent) {
                    calls++
                    started.complete(Unit)
                    gate.await()
                    Result.success(HomeCataloguePage(listOf(item(5)), access::isSnapshotCurrent, null))
                })
            })
        }
        assertEquals(0, calls)
        val pending = rowPage.state.value
        rowPage.load(pending)
        val first = rowPage.state.value
        val projected = layout.applyHomeLayout(listOf(initial), mapOf(row to first))
        val expanded = homeRowsWithFolders(homeRowsWithHub(projected, null), layout, folder)
        assertSame(first, (expanded[1] as HomeRowItem.CatalogRow).catalog)
        assertSame(first, (expanded[0] as HomeRowItem.FolderRow).members.single())
        assertEquals("Recent • None", first.title)
        assertEquals(listOf(item(2), item(3)), first.items)
        assertTrue(rowPage.accepts(first, item(2)))
        assertFalse(rowPage.accepts(first, item(1)))
        rowPage.load(pending)
        assertEquals(1, calls)
        rowPage.load(first)
        assertFalse(rowPage.accepts(first, item(2)))
        val retry = rowPage.state.value
        assertEquals(CatalogPagePrompt.RETRY, retry.pagePrompt)
        assertEquals(first.items, retry.items)
        rowPage.load(retry)
        assertEquals(listOf(item(2), item(3), item(4)), rowPage.state.value.items)
        val more = launch { rowPage.load(rowPage.state.value) }
        withTimeout(3000) { started.await() }
        assertTrue(rowPage.accepts(rowPage.state.value, item(2)))
        owner = owner!!.copy(access = Any())
        assertFalse(rowPage.accepts(rowPage.state.value, item(2)))
        gate.complete(Unit)
        more.join()
        assertFalse(item(5) in rowPage.state.value.items)
        assertNull(homeGenreRequest(listOf(installed), access, row))
    }
}
