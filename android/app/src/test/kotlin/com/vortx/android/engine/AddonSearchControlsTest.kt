package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeLayout
import com.vortx.android.data.SearchPageAction
import com.vortx.android.data.SearchPageSnapshot
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.withTimeout
import org.junit.Rule
import org.junit.rules.TemporaryFolder
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AddonSearchControlsTest {
    @get:Rule val temporary = TemporaryFolder()
    private fun settings(client: String = "ordinary") = AddonSearchStore(client) { temporary.root }
    private val first = "https://fixture.invalid/Case/manifest.json"
    private val second = "https://fixture.invalid/case/manifest.json"
    private val dedicated = "https://bingecat.com/stremio/fixture/manifest.json"

    @Test fun genericTypingNeverDispatchesToExplicitOnlySearch() = runBlocking {
        val transport = Recording()
        open(transport, listOf(first, dedicated)).use { session ->
            val repo = NativeCatalogRepository { session }
            assertEquals(2, repo.search("synthetic").getOrThrow().size)
            assertEquals(setOf(first to "movie", first to "series"), transport.calls.toSet())
            val row = HomeLayout.rowKey(CatalogLayoutKey.of(dedicated, "series", "top"))
            assertTrue(repo.bingeCatPage(row, "synthetic") { _, _ -> true }.isSuccess)
            assertEquals(dedicated to "series", transport.calls.last())
        }
    }

    private suspend fun NativeCatalogRepository.save(url: String, movies: Boolean, series: Boolean) {
        val snapshot = addonManagementSnapshot().getOrThrow()
        val row = snapshot.addons.single { it.transportUrl == url }
        val edit = editAddonSearch(snapshot, row).getOrThrow()
        assertTrue(saveAddonSearch(edit, AddonSearchChoice(movies, series)).isSuccess)
    }

    @Test fun exactInstallationsAndTypesPreserveDisabledProvidersAndIndependentViewers() = runBlocking {
        val transport = Recording()
        val disabled = "https://fixture.invalid/off/manifest.json"
        open(transport, listOf(first, second, disabled), listOf(disabled)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val snapshot = repo.addonManagementSnapshot().getOrThrow()
            val row = snapshot.addons.single { it.transportUrl == first }
            assertTrue(repo.editAddonSearch(snapshot, snapshot.addons.single { it.isDisabled }).isFailure)
            assertTrue(repo.editAddonSearch(snapshot, row.copy(transportUrl = "unknown")).isFailure)
            val stale = repo.editAddonSearch(snapshot, row).getOrThrow()
            repo.save(first, false, true)
            assertTrue(repo.saveAddonSearch(stale, AddonSearchChoice(true, false)).isFailure)
            repo.save(second, true, false)
            assertTrue(transport.calls.isEmpty())
            val reopened = NativeCatalogRepository(addonSearch = settings()) { session }
            assertEquals(2, reopened.search("synthetic").getOrThrow().size)
            assertEquals(setOf(first to "series", second to "movie"), transport.calls.toSet())
            val files = temporary.root.walk().filter { it.isFile }.toList()
            assertEquals(2, files.size)
            assertTrue(files.all { it.name.matches(Regex("[a-f0-9]{64}")) && it.readText().matches(Regex("[01]{2}")) })
            val otherClient = NativeCatalogRepository(addonSearch = settings("test")) { session }
            assertEquals(4, otherClient.search("synthetic").getOrThrow().size)
            val before = reopened.addonManagementSnapshot().getOrThrow()
            val edit = reopened.editAddonSearch(before, before.addons.first { it.transportUrl == first }).getOrThrow()
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            assertTrue(reopened.saveAddonSearch(edit, AddonSearchChoice(false, false)).isFailure)
            assertEquals(6, reopened.search("synthetic").getOrThrow().size)
        }
    }

    @Test fun withdrawalCancelsActiveLegsWithoutSendingQueuedWorkOrPublishingLatePages() = runBlocking {
        val entered = CountDownLatch(4)
        val release = CountDownLatch(1)
        val transport = Recording { entered.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
        open(transport, listOf(first, second, "https://fixture.invalid/third/manifest.json")).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val old = session.searchChanges.value
            val pending = async(Dispatchers.Default) { repo.search("synthetic") }
            try {
                assertTrue(entered.await(3, TimeUnit.SECONDS))
                repo.save(second, false, false)
                assertNotSame(old, session.searchChanges.value)
            } finally { release.countDown() }
            assertTrue(withTimeout(3000) { pending.await() }.isFailure)
            assertEquals(4, transport.calls.size)
        }
    }

    @Test fun withdrawnRetriesAndMoreCannotReachTransportOrResurrectAnOldResult() = runBlocking {
        for (fail in listOf(true, false)) {
            val transport = Recording { if (fail) error("unavailable") }
            open(transport, listOf(first)).use { session ->
                val repo = NativeCatalogRepository(addonSearch = settings()) { session }
                repo.save(first, true, false)
                val pages = Channel<SearchPageSnapshot>(Channel.UNLIMITED)
                val requests = Channel<SearchPageAction>(Channel.UNLIMITED)
                val pending = async(Dispatchers.Default) {
                    runCatching { repo.searchPages("synthetic", requests.receiveAsFlow()).collect { pages.send(it) } }
                }
                val ready = withTimeout(3000) { pages.receiveAsFlow().first { !it.loading } }
                val action = ready.actions.single()
                assertEquals(fail, action.retry)
                repo.save(first, false, false)
                requests.send(action)
                requests.close()
                withTimeout(3000) { pending.await() }
                assertEquals(listOf(first to "movie"), transport.calls)
                assertTrue(repo.search("synthetic").getOrThrow().isEmpty())
                assertEquals(1, transport.calls.size)
            }
        }
    }

    @Test fun dedicatedOffDoesNotChangeBrowseOrEnableAnOldContinuation() = runBlocking {
        val transport = Recording()
        open(transport, listOf(dedicated)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val row = HomeLayout.rowKey(CatalogLayoutKey.of(dedicated, "series", "top"))
            val before = repo.bingeCatSearchRows { _, _ -> true }.first()
            assertTrue(row in before.second)
            val old = repo.bingeCatPage(row, "synthetic", before.first) { _, _ -> true }.getOrThrow()
            repo.save(dedicated, true, false)
            assertFalse(old.current())
            val after = repo.bingeCatSearchRows { _, _ -> true }.first()
            assertFalse(row in after.second)
            assertEquals(1, after.second.size)
            assertTrue(repo.bingeCatSearchRows { _, _ -> false }.first().second.isEmpty())
            assertTrue(checkNotNull(old.next).invoke().isFailure)
            assertTrue(repo.bingeCatPage(row, "synthetic") { _, _ -> true }.isFailure)
            assertEquals(1, transport.calls.size)
            assertTrue(repo.bingeCatPage(row, null) { _, _ -> true }.isSuccess)
            assertEquals(2, transport.calls.size)
            repo.save(dedicated, true, true)
            assertTrue(repo.bingeCatPage(row, "synthetic", before.first) { _, _ -> true }.isFailure)
            assertEquals(2, transport.calls.size)
        }
    }

    @Test fun titleMatchingRequiresCurrentInstalledCatalogAndPermittedType() = runBlocking {
        val transport = Recording()
        val official = "https://v3-cinemeta.strem.io/manifest.json"
        open(transport, listOf(first)).use { session ->
            assertFalse(NativeCatalogRepository(addonSearch = settings()) { session }
                .titleSearch()?.allows("movie", "synthetic") == true)
        }
        open(transport, listOf(official)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val held = checkNotNull(repo.titleSearch())
            assertTrue(held.allows("movie", "synthetic"))
            repo.save(official, false, true)
            assertFalse(held.allows("series", "synthetic"))
            val fresh = checkNotNull(repo.titleSearch())
            assertFalse(fresh.allows("movie", "synthetic"))
            assertTrue(fresh.allows("series", "synthetic"))
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            assertFalse(fresh.allows("series", "synthetic"))
            assertTrue(transport.calls.isEmpty())
        }
    }

    @Test fun cachedHomeSuggestionsObeySearchChoicesWithoutChangingHomeOrStartingAnotherLoad() = runBlocking {
        val transport = Recording()
        open(transport, listOf(first, second)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val home = repo.home().getOrThrow()
            assertEquals(4, home.sumOf { it.items.size })
            repo.save(first, true, false)
            repo.save(second, false, false)
            val suggested = repo.searchHomeUpdates { mount, _ -> mount === session }.first()
            assertEquals(listOf("movie"), suggested.rows.flatMap { it.items }.map { it.type.id })
            assertEquals(home, repo.homeUpdates().first().rows)
            assertEquals(4, transport.calls.size)
        }
    }

    @Test fun damagedRecordRequiresRepairAndNeverBecomesDefaultOn() = runBlocking {
        val transport = Recording()
        open(transport, listOf(first)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            repo.save(first, false, true)
            temporary.root.walk().single { it.isFile }.writeText("damage")
            assertTrue(repo.search("synthetic").getOrThrow().isEmpty())
            val snapshot = repo.addonManagementSnapshot().getOrThrow()
            val damaged = repo.editAddonSearch(snapshot, snapshot.addons.single()).getOrThrow()
            assertNull(damaged.choice)
            assertTrue(repo.saveAddonSearch(damaged, AddonSearchChoice(false, true)).isSuccess)
            assertEquals(1, repo.search("synthetic").getOrThrow().size)
            assertEquals(listOf(first to "series"), transport.calls)
        }
    }

    @Test fun aPermittedSeriesCatalogCannotReintroduceBlockedMovies() = runBlocking {
        val transport = Recording().apply { reportedType = "movie" }
        open(transport, listOf(first, dedicated)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            repo.save(first, false, true)
            repo.save(dedicated, false, true)
            assertTrue(repo.search("synthetic").getOrThrow().isEmpty())
            val row = HomeLayout.rowKey(CatalogLayoutKey.of(dedicated, "series", "top"))
            assertTrue(repo.bingeCatPage(row, "synthetic") { _, _ -> true }.getOrThrow().items.isEmpty())
            assertEquals(listOf(first to "series", dedicated to "series"), transport.calls)
        }
    }

    @Test fun viewerWithdrawalAfterQueueingStopsTheTransportWorker() = runBlocking {
        val waiting = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        val active = java.util.concurrent.atomic.AtomicBoolean(true)
        val transport = Recording().apply {
            onPrepare = { waiting.countDown(); check(proceed.await(5, TimeUnit.SECONDS)) }
        }
        open(transport, listOf(first)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val pending = async(Dispatchers.Default) {
                runCatching { repo.searchPages("synthetic", kotlinx.coroutines.flow.emptyFlow()) { _, _ -> active.get() }.collect() }
            }
            try {
                assertTrue(waiting.await(3, TimeUnit.SECONDS))
                active.set(false)
            } finally { proceed.countDown() }
            assertTrue(withTimeout(3000) { pending.await() }.isFailure)
            assertTrue(transport.calls.isEmpty())
        }
    }

    @Test fun aCatalogResourceWithNarrowerTypesCannotBeWidenedBySaving() = runBlocking {
        val transport = Recording()
        val official = "https://v3-cinemeta.strem.io/manifest.json"
        open(transport, listOf(official), onlySeries = true).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val snapshot = repo.addonManagementSnapshot().getOrThrow()
            val edit = repo.editAddonSearch(snapshot, snapshot.addons.single()).getOrThrow()
            assertEquals(AddonSearchChoice(false, true), edit.supported)
            assertFalse(checkNotNull(repo.titleSearch()).allows("movie", "synthetic"))
            assertEquals(1, repo.search("synthetic").getOrThrow().size)
            assertEquals(listOf(official to "series"), transport.calls)
            repo.save(official, true, false)
            assertTrue(repo.search("synthetic").getOrThrow().isEmpty())
            assertEquals(1, transport.calls.size)
        }
    }

    @Test fun kidsAndRetiredViewerCannotAcquireSettingsOrFallbackTitleAccess() = runBlocking {
        val transport = Recording()
        val official = "https://v3-cinemeta.strem.io/manifest.json"
        open(transport, listOf(official), kids = true).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            val rows = repo.addonManagementSnapshot().getOrThrow()
            assertTrue(repo.editAddonSearch(rows, rows.addons.single()).isFailure)
            assertNull(repo.titleSearch())
        }
        open(transport, listOf(official)).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings(), captureSearchViewer = { { _, _ -> false } }) { session }
            assertNull(repo.titleSearch())
            val rows = repo.addonManagementSnapshot().getOrThrow()
            assertTrue(repo.editAddonSearch(rows, rows.addons.single()).isFailure)
            assertTrue(repo.search("synthetic").isFailure)
            assertTrue(transport.calls.isEmpty())
        }
    }

    @Test fun unrecognizedPrivateProviderAddressesNeverReceiveOrdinaryQueriesOrSuggestHomeTitles() = runBlocking {
        val private = listOf("$dedicated?option=1", "https://bingecat.com/alternate/manifest.json",
            "https://BINGECAT.com./stremio/abc/manifest.json", "https://api.bingecat.com/manifest.json",
            "http://bingecat.com:8080/manifest.json", "https://bingecat.com%2e/manifest.json")
        val transport = Recording()
        open(transport, private + first).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            assertEquals(2, repo.search("synthetic").getOrThrow().size)
            assertEquals(setOf(first to "movie", first to "series"), transport.calls.toSet())
            assertTrue(repo.bingeCatSearchRows { _, _ -> true }.first().second.isEmpty())
            val suggested = repo.searchHomeUpdates { _, _ -> true }.first()
            assertEquals(2, suggested.rows.sumOf { it.items.size })
        }
    }

    @Test fun brokenSearchDeclarationsDoNotEscapeThroughAnotherValidProvider() = runBlocking {
        val transport = Recording()
        open(transport, listOf(first, second), malformed = first).use { session ->
            val repo = NativeCatalogRepository(addonSearch = settings()) { session }
            assertEquals(2, repo.search("synthetic").getOrThrow().size)
            assertEquals(setOf(second to "movie", second to "series"), transport.calls.toSet())
        }
    }

    private fun open(transport: Recording, urls: List<String>, disabled: List<String> = emptyList(),
        onlySeries: Boolean = false, kids: Boolean = false, malformed: String? = null): VortxNativeSession {
        val scope = VortxAccountScope("search-fixture", "owner")
        val store = NativeSearchBatchTest.Store()
        val runtime = NativeSearchBatchTest.Runtime()
        VortxNativeSession.open(scope, "Owner", runtime, store, transport, true).close()
        val state = JSONObject(store.value!!)
        val records = JSONObject()
        urls.forEach { url ->
            val manifest = JSONObject().put("id", "same.id").put("name", "Fixture").put("resources", JSONArray(listOf("catalog")))
                .put("catalogs", JSONArray(listOf("movie", "series").map { type ->
                    JSONObject().put("type", type).put("id", "top").put("extraSupported", JSONArray(listOf("skip", "search")))
                }))
            if (onlySeries) manifest.put("resources", JSONArray().put(JSONObject().put("name", "catalog")
                .put("types", JSONArray(listOf("series")))))
            if (url == malformed) manifest.put("catalogs", JSONArray("""[
                {"type":"movie","id":"a","extra":[{"name":"search","options":"not an array"}]},
                {"type":"movie","id":"b","extra":[{"name":"search"},{"name":"search"}]},
                {"type":"series","id":"c","extraSupported":["search",1]},
                {"type":"movie","id":"d","extra":[{"name":"search","isRequired":"true"}]},
                {"type":"series","id":"e","extraSupported":["search"],"extraRequired":{}}
            ]"""))
            val descriptor = JSONObject().put("transportUrl", url).put("flags", JSONObject()).put("manifest", manifest)
            records.put(url, JSONObject().put("addedAt", 1).put("removedAt", 0).put("valueAt", 1).put("value", descriptor))
        }
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject().put("records", records)
            .put("order", JSONObject().put("ids", JSONArray())))
        state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("settings")
            .put("disabledAddons", JSONArray(disabled))
        if (kids) state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner")
            .getJSONObject("parental").put("kids", true)
        store.value = state.toString()
        return VortxNativeSession.open(scope, "Owner", runtime, store, transport)
    }

    private class Recording(val onCall: () -> Unit = {}) : VortxResourceTransport {
        var reportedType: String? = null
        var onPrepare: () -> Unit = {}
        val calls = CopyOnWriteArrayList<Pair<String, String>>()
        override fun makeCancellation() = object : VortxResourceCancellation {
            override fun cancel() {}
            override fun close() {}
        }.also { onPrepare() }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson)
            val request = input.getJSONObject("request")
            val addon = input.getJSONArray("addons").getJSONObject(0)
            val type = request.getString("type")
            calls += addon.getString("transportUrl") to type
            onCall()
            val item = JSONObject().put("id", addon.getString("id") + type).put("type", reportedType ?: type).put("name", "Title")
            val group = JSONObject().put("addonId", addon.getString("id")).put("status", "ready")
                .put("content", JSONObject().put("metas", JSONArray().put(item)))
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId"))
                .put("generation", input.getLong("generation")).put("request", request).put("cancelled", false)
                .put("groups", JSONArray().put(group)).toString()
        }
    }
}
