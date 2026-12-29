package com.vortx.android.ui.viewmodel

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.data.PagedCatalogSearch
import com.vortx.android.data.SearchAdmission
import com.vortx.android.data.SearchPageAction
import com.vortx.android.data.SearchPageSnapshot
import com.vortx.android.engine.NativeSearchBatchTest
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.engine.VortxResourceCancellation
import com.vortx.android.engine.VortxResourceTransport
import com.vortx.android.model.Catalog
import com.vortx.android.model.CoreSearchSuggestion
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.search.SearchHistoryStore
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.UiState
import java.lang.reflect.Proxy
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class SearchViewModelBehaviorTest {
    @Test
    fun `trimmed queries below two characters stay idle without repository dispatch`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = RecordingSearchRepository()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.state.collect() }
            runCurrent()

            viewModel.onQueryChange("  x  ")
            advanceUntilIdle()

            assertTrue(repo.queries.isEmpty())
            assertEquals(UiState.Success(emptyList<MetaItem>()), viewModel.state.value)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `eligible query enters loading immediately then dispatches the trimmed value after debounce`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = RecordingSearchRepository()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.state.collect() }
            runCurrent()
            repo.queries.clear()

            viewModel.onQueryChange("  dune  ")
            runCurrent()

            assertEquals(UiState.Loading, viewModel.state.value)
            assertEquals(
                SearchScreenState("  dune  ", UiState.Loading, isLoading = true),
                viewModel.screenState.value,
            )
            assertTrue(repo.queries.isEmpty())

            advanceTimeBy(349)
            runCurrent()
            assertTrue(repo.queries.isEmpty())

            advanceTimeBy(1)
            runCurrent()
            assertEquals(listOf("dune"), repo.queries)
            assertEquals(
                UiState.Success(listOf(MetaItem("dune", MediaType.MOVIE, "dune"))),
                viewModel.state.value,
            )
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `IME bypasses a pending debounce and does not reread a settled query`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            model.onQueryChange("bird")
            advanceTimeBy(200)
            model.submitQuery()
            runCurrent()
            assertEquals(listOf("bird"), repo.queries)
            advanceUntilIdle()
            model.onQueryChange("forest")
            advanceUntilIdle()
            val action = model.screenState.value.pageActions.single()
            model.submitQuery()
            advanceUntilIdle()
            assertEquals(listOf("bird", "forest"), repo.queries)
            assertEquals(action, model.screenState.value.pageActions.single())
            assertTrue(model.history.value.isEmpty())
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `a conflated edit and undo keeps the final search live and a repeated submit does not reload it`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            model.onQueryChange("bird")
            advanceTimeBy(100)
            model.onQueryChange("birds")
            model.onQueryChange("bird")
            advanceUntilIdle()
            assertEquals(listOf("bird"), repo.queries)
            assertEquals("bird", model.screenState.value.query)
            model.submitQuery()
            advanceUntilIdle()
            assertEquals(listOf("bird"), repo.queries)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun hiddenSearchReleasesSuggestionsAndKeepsOneBackWindow() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            var lookups = 0
            var searching = false
            var observingHome = false
            val repo = object : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L), PagedCatalogSearch {
                override fun homeUpdates() = flow<HomeUpdate> {
                    observingHome = true
                    try { awaitCancellation() } finally { observingHome = false }
                }

                override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?) = flow {
                    if (query.isBlank()) return@flow
                    lookups++
                    searching = true
                    try {
                        emit(SearchPageSnapshot(listOf(MetaItem("early", MediaType.MOVIE, query)), true))
                        awaitCancellation()
                    } finally { searching = false }
                }
            }
            val model = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            fun watch() = scope.launch {
                launch { model.screenState.collect() }
                launch { model.suggestions.collect() }
                launch { model.state.collect() }
            }

            model.onQueryChange("bird")
            val initial = watch()
            advanceUntilIdle()
            assertTrue(searching && observingHome)
            initial.cancel()
            runCurrent()
            val hiddenHome = observingHome
            advanceTimeBy(1_000)
            val back = watch()
            runCurrent()
            assertTrue(searching && observingHome)
            assertEquals(1, lookups)
            assertEquals("bird", model.screenState.value.query)
            back.cancel()
            runCurrent()
            advanceTimeBy(4_999)
            assertTrue(searching)
            advanceTimeBy(1)
            runCurrent()
            assertEquals("Home after leaving and active query after five seconds", false to false, hiddenHome to searching)
            assertEquals("", model.screenState.value.query)
            assertEquals("bird", model.query.value)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `inactive search drops cached titles actions and suggestions before the next subscription`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = SearchWithControls()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            val watching = launch {
                launch { viewModel.state.collect() }
                launch { viewModel.suggestions.collect() }
            }
            viewModel.onQueryChange("bird")
            advanceUntilIdle()
            assertEquals("bird", viewModel.screenState.value.query)
            assertTrue((viewModel.state.value as UiState.Success).data.isNotEmpty())
            assertTrue(viewModel.screenState.value.pageActions.single().retry)
            assertTrue("bird suggestion" in viewModel.suggestions.value)
            watching.cancel()
            runCurrent()
            advanceTimeBy(12_000)
            runCurrent()
            assertEquals("", viewModel.screenState.value.query)
            assertTrue(viewModel.screenState.value.pageActions.isEmpty())
            assertEquals(UiState.Success(emptyList<MetaItem>()), viewModel.state.value)
            assertTrue(viewModel.suggestions.value.isEmpty())
            assertEquals("bird", viewModel.query.value)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `a source action belongs to the visible settled query including a repeated search`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val accepted = mutableListOf<SearchPageAction>()
            val repo = object : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L), PagedCatalogSearch {
                override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?) = flow {
                    if (query.length < 2) {
                        emit(SearchPageSnapshot(emptyList(), false))
                        return@flow
                    }
                    val action = SearchPageAction(java.util.UUID.randomUUID(), "Test", false)
                    emit(SearchPageSnapshot(emptyList(), false, listOf(action)))
                    requests.collect { accepted += it }
                }
            }
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.screenState.collect() }
            viewModel.onQueryChange("bird")
            advanceUntilIdle()
            val old = viewModel.screenState.value.pageActions.single()
            viewModel.onQueryChange("fish")
            viewModel.loadSearchPage(old)
            advanceUntilIdle()
            viewModel.onQueryChange("bird")
            advanceUntilIdle()
            val current = viewModel.screenState.value.pageActions.single()
            viewModel.loadSearchPage(old)
            viewModel.loadSearchPage(current)
            runCurrent()
            assertEquals(listOf(current), accepted)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `slow addon results publish incrementally until search settles`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = ReactiveSearchRepository()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.state.collect() }
            runCurrent()
            repo.updateQueries.clear()

            viewModel.onQueryChange("  dune  ")
            runCurrent()
            assertEquals(UiState.Loading, viewModel.state.value)

            advanceTimeBy(350)
            runCurrent()
            assertEquals(listOf("dune"), repo.updateQueries)

            repo.emit("dune", emptyList(), isLoading = true)
            runCurrent()
            assertEquals(UiState.Loading, viewModel.state.value)

            val movie = MetaItem("shared", MediaType.MOVIE, "Movie")
            repo.emit("dune", listOf(movie), isLoading = true)
            runCurrent()
            assertEquals(UiState.Success(listOf(movie)), viewModel.state.value)
            assertTrue(viewModel.screenState.value.isLoading)

            val series = MetaItem("shared", MediaType.SERIES, "Series")
            repo.emit("dune", listOf(movie, series), isLoading = false)
            runCurrent()
            assertEquals(UiState.Success(listOf(movie, series)), viewModel.state.value)
            assertTrue(!viewModel.screenState.value.isLoading)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `clearing to an ineligible query reaches unload stream without running one shot search`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = ReactiveSearchRepository()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.state.collect() }
            runCurrent()
            repo.updateQueries.clear()

            viewModel.onQueryChange("dune")
            advanceTimeBy(350)
            runCurrent()
            viewModel.onQueryChange(" x ")
            runCurrent()

            assertEquals(listOf("dune", "x"), repo.updateQueries)
            assertEquals(0, repo.oneShotSearchCalls)
            assertEquals(UiState.Success(emptyList<MetaItem>()), viewModel.state.value)
            assertTrue(!viewModel.screenState.value.isLoading)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `superseded query cannot republish stale addon results`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val repo = ReactiveSearchRepository()
            val viewModel = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { viewModel.state.collect() }
            runCurrent()

            viewModel.onQueryChange("dune")
            advanceTimeBy(350)
            runCurrent()
            viewModel.onQueryChange("blade")
            runCurrent()
            advanceTimeBy(350)
            runCurrent()

            repo.emit("dune", listOf(MetaItem("old", MediaType.MOVIE, "Old")), isLoading = false)
            runCurrent()
            assertEquals(UiState.Loading, viewModel.state.value)

            val current = MetaItem("new", MediaType.MOVIE, "New")
            repo.emit("blade", listOf(current), isLoading = false)
            runCurrent()
            assertEquals(UiState.Success(listOf(current)), viewModel.state.value)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    private class SearchAccounts {
        val context = SearchTestContext()
        val first = UserProfile(UserProfile.OWNER_ID, "Owner", "star")
        val second = UserProfile(name = "Other", avatar = "cloud")
        val active = MutableStateFlow<UserProfile?>(first)
        val roster = MutableStateFlow<AdmittedPickerRoster?>(null)
        val changes = MutableStateFlow(0L)
        var mounted = true
        val store = SearchHistoryStore(context, active, roster, { mounted }, changes.map { Unit })
        init { select("A", first) }
        fun select(account: String, profile: UserProfile, generation: Long = 1L, pending: Boolean = false) {
            active.value = profile
            roster.value = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account(account, generation),
                listOf(profile), profile.id, pending, !pending)
        }
    }

    @Test
    fun `same default profile across accounts has isolated durable recents and refuses a stale clear`() {
        val accounts = SearchAccounts()
        val store = accounts.store
        store.add("First private term")
        val original = store.viewer()
        accounts.select("B", accounts.first)
        assertTrue(store.load().isEmpty())
        store.add("Second private term")
        store.add("Stale click", original)
        store.clear(original)
        assertEquals(listOf("Second private term"), store.load())
        accounts.select("A", accounts.second)
        assertTrue(store.load().isEmpty())
        accounts.select("A", accounts.first, 2L)
        assertEquals(listOf("First private term"), store.load())
        store.clear(original)
        assertEquals(listOf("First private term"), store.load())
        accounts.select("A", accounts.first, 2L, pending = true)
        assertTrue(store.load().isEmpty())
        store.clear()
        accounts.roster.value = null
        store.add("Missing")
        assertTrue(store.load().isEmpty())
        accounts.select("A", accounts.first, 2L)
        assertEquals(listOf("First private term"), store.load())
    }

    @Test
    fun `same profile id on a different account and profile switches clear active and stopped Search`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            for (inactiveMs in listOf(0L, 12_000L)) {
                val accounts = SearchAccounts()
                val repo = SearchWithControls()
                val model = SearchViewModel(repo, accounts.store, scope)
                fun observe() = launch {
                    launch { model.screenState.collect() }
                    launch { model.suggestions.collect() }
                }
                val first = observe()
                model.onQueryChange("bird")
                advanceUntilIdle()
                model.recordHistory()
                val action = model.screenState.value.pageActions.single()
                assertTrue("bird suggestion" in model.suggestions.value)
                accounts.select("A", accounts.first.copy(accentID = "sky"))
                runCurrent()
                assertEquals("bird", model.screenState.value.query)
                first.cancel()
                runCurrent()
                advanceTimeBy(inactiveMs)
                accounts.select("B", accounts.first)
                model.recordHistory()
                model.loadSearchPage(action)
                runCurrent()
                assertTrue(accounts.store.load().isEmpty())
                assertTrue(model.history.value.isEmpty())
                assertTrue(model.query.value.isEmpty())
                assertTrue(model.screenState.value.query.isEmpty())
                assertTrue(model.suggestions.value.isEmpty())
                val second = observe()
                advanceUntilIdle()
                assertEquals(listOf("bird"), repo.queries)
                assertTrue(model.screenState.value.pageActions.isEmpty())
                model.onQueryChange("fish")
                advanceTimeBy(200)
                accounts.select("B", accounts.second)
                advanceUntilIdle()
                assertEquals("", model.screenState.value.query)
                assertEquals(listOf("bird"), repo.queries)
                second.cancel()
            }
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `a chip searches once without delay and queued controls cannot follow another account`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val accounts = SearchAccounts()
            accounts.store.add("saved")
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, accounts.store, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.suggestions.collect() }
            runCurrent()
            val original = model.controls(model.screenState.value)
            original.pick("saved")
            runCurrent()
            assertEquals(listOf("saved"), repo.queries)
            val results = model.controls(model.screenState.value)
            assertTrue(results.acceptsResult())
            assertTrue("saved suggestion" in model.suggestions.value)
            results.pick("saved suggestion")
            assertTrue(!results.acceptsResult())
            runCurrent()
            assertEquals(listOf("saved", "saved suggestion"), repo.queries)
            advanceUntilIdle()
            assertEquals(listOf("saved"), accounts.store.load())
            accounts.select("B", accounts.first)
            accounts.store.add("other")
            runCurrent()
            original.clear()
            original.pick("saved")
            original.type("stale")
            results.submit()
            assertTrue(!results.acceptsResult())
            assertTrue(!results.open())
            advanceUntilIdle()
            assertEquals(listOf("other"), accounts.store.load())
            assertEquals("", model.query.value)
            assertEquals(listOf("saved", "saved suggestion"), repo.queries)
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `a viewer switch withdraws the previous screen before a slow empty search can finish`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val accounts = SearchAccounts()
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, accounts.store, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.suggestions.collect() }
            model.onQueryChange("bird")
            advanceUntilIdle()
            assertTrue(model.screenState.value.pageActions.single().retry)
            assertTrue(model.suggestions.value.isNotEmpty())
            repo.unload = CompletableDeferred()
            accounts.select("B", accounts.first)
            runCurrent()
            assertEquals("", model.screenState.value.query)
            assertTrue(model.screenState.value.pageActions.isEmpty())
            assertEquals(UiState.Success(emptyList<MetaItem>()), model.screenState.value.content)
            assertTrue(model.suggestions.value.isEmpty())
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun `mount completion admits the current account and retirement drops its pending request`() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        val scope = CoroutineScope(SupervisorJob() + main)
        Dispatchers.setMain(main)
        try {
            val accounts = SearchAccounts()
            accounts.mounted = false
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, accounts.store, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            runCurrent()
            model.onQueryChange("missing")
            advanceUntilIdle()
            assertTrue(repo.queries.isEmpty())
            accounts.mounted = true
            accounts.changes.value++
            runCurrent()
            val viewer = accounts.store.viewer()
            assertTrue(accounts.store.admits(viewer, accounts.roster.value!!.mount, accounts.first.id))
            assertTrue(!accounts.store.admits(viewer, Any(), accounts.first.id))
            model.onQueryChange("admitted")
            advanceUntilIdle()
            assertEquals(listOf("admitted"), repo.queries)
            accounts.mounted = false
            accounts.changes.value++
            runCurrent()
            assertTrue(model.screenState.value.query.isEmpty())
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test fun searchPreferenceChangeWithdrawsVisibleAndPendingQueriesWithoutResubmittingOrErasingRecents() = runTest {
        val accounts = SearchAccounts()
        val scope = CoroutineScope(SupervisorJob() + StandardTestDispatcher(testScheduler))
        val transport = object : VortxResourceTransport {
            override fun makeCancellation(): VortxResourceCancellation = error("Unexpected network")
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("Unexpected network")
        }
        VortxNativeSession.open(VortxAccountScope("A", "owner"), "Owner", NativeSearchBatchTest.Runtime(),
            NativeSearchBatchTest.Store(), transport, true).use { session ->
            try {
                accounts.roster.value = AdmittedPickerRoster(session, SessionOwnerSnapshot.Account("A", 1),
                    listOf(accounts.first), accounts.first.id, false, true)
                val repo = SearchWithControls()
                val model = SearchViewModel(repo, accounts.store, scope)
                backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.suggestions.collect() }
                model.onQueryChange("bird")
                advanceUntilIdle()
                model.recordHistory()
                val old = model.controls(model.screenState.value)
                assertTrue(model.suggestions.value.isNotEmpty())
                assertEquals(1, model.screenState.value.pageActions.size)
                session.retireSearch()
                assertTrue(!old.open())
                runCurrent()
                assertTrue(model.suggestions.value.isEmpty())
                assertTrue(model.screenState.value.pageActions.isEmpty())
                assertEquals("", model.screenState.value.query)
                assertEquals(listOf("bird"), model.history.value)
                model.onQueryChange("new")
                advanceTimeBy(100)
                session.retireSearch()
                advanceUntilIdle()
                assertEquals(listOf("bird"), repo.queries)
                assertTrue(model.query.value.isEmpty())
            } finally { scope.cancel() }
        }
    }

    @Test fun prefixCardsNarrowImmediatelyAndStayTappableUntilAnAuthoritativeReplacement() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        Dispatchers.setMain(main)
        val scope = CoroutineScope(SupervisorJob() + main)
        try {
            val movie = MetaItem("movie", MediaType.MOVIE, "Frozen")
            val show = MetaItem("show", MediaType.SERIES, "FROM")
            val updates = MutableStateFlow(HomeUpdate(listOf(Catalog("top", "Top", listOf(movie, show)))))
            val queries = mutableListOf<String>()
            val pages = MutableSharedFlow<SearchPageSnapshot>(extraBufferCapacity = 2)
            val repo = object : CatalogRepository by PreviewCatalogRepository(0), PagedCatalogSearch {
                override fun homeUpdates() = updates
                override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?) = flow {
                    if (query.length < 2) return@flow
                    queries += query
                    emitAll(pages)
                }
            }
            val model = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.suggestions.collect() }
            runCurrent()
            for (term in listOf("F", "Fr", "Fro", "From")) {
                model.onQueryChange(term)
                runCurrent()
                val expected = if (term == "From") listOf(show) else listOf(movie, show)
                assertEquals(expected, model.screenState.value.items)
                assertEquals(expected.map { it.name }, model.suggestions.value)
                assertTrue(queries.isEmpty())
            }
            val current = model.controls(model.screenState.value)
            assertTrue(current.acceptsTitle(show, null))
            advanceTimeBy(350)
            runCurrent()
            assertEquals(listOf("From"), queries)
            pages.emit(SearchPageSnapshot(emptyList(), false))
            runCurrent()
            assertEquals(listOf(show), model.screenState.value.items)
            assertTrue(model.controls(model.screenState.value).acceptsPeople())
            val updated = show.copy(poster = "new")
            pages.emit(SearchPageSnapshot(listOf(updated), false))
            runCurrent()
            assertEquals(listOf(updated), model.screenState.value.items)
            assertTrue(!current.acceptsTitle(show, null))
            assertTrue(current.acceptsTitle(updated, null))
            model.onQueryChange("F")
            runCurrent()
            assertTrue(!current.acceptsTitle(updated, null))
            assertEquals(listOf(movie, show), model.screenState.value.items)
            updates.value = HomeUpdate(emptyList())
            runCurrent()
            assertTrue(model.screenState.value.items.isEmpty())
            model.onQueryChange(" ")
            runCurrent()
            assertTrue(model.suggestions.value.isEmpty())
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test fun newInputDoesNotWaitForRetiredTransportAndCannotBorrowThePreviousViewer() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        Dispatchers.setMain(main)
        val scope = CoroutineScope(SupervisorJob() + main)
        val release = CompletableDeferred<Unit>()
        try {
            val accounts = SearchAccounts()
            val show = MetaItem("show", MediaType.SERIES, "FROM")
            val repo = object : CatalogRepository by PreviewCatalogRepository(0), PagedCatalogSearch {
                override fun homeUpdates() = flowOf(HomeUpdate(listOf(Catalog("top", "Top", listOf(show))),
                    profileId = accounts.first.id.uppercase()))
                override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?) = flow {
                    if (query != "old") return@flow
                    emit(SearchPageSnapshot(listOf(show.copy(id = "old")), true))
                    try { awaitCancellation() }
                    finally { kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) { release.await() } }
                }
            }
            val model = SearchViewModel(repo, accounts.store, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            model.onQueryChange("old")
            advanceUntilIdle()
            assertEquals("old", model.screenState.value.items.single().id)
            model.onQueryChange("F")
            runCurrent()
            assertEquals(listOf(show), model.screenState.value.items)
            val controls = model.controls(model.screenState.value)
            accounts.select("A", accounts.second)
            runCurrent()
            assertTrue(!controls.acceptsTitle(show, null))
            assertTrue(model.screenState.value.items.isEmpty())
            model.onQueryChange("F")
            runCurrent()
            assertTrue(model.screenState.value.items.isEmpty())
            release.complete(Unit)
            advanceUntilIdle()
            assertTrue(model.screenState.value.items.isEmpty())
        } finally {
            release.complete(Unit)
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    @Test fun refinementActionsRequireTheSameVisibleItemAndQueryAndNeverDispatch() = runTest {
        val main = StandardTestDispatcher(testScheduler)
        Dispatchers.setMain(main)
        val scope = CoroutineScope(SupervisorJob() + main)
        try {
            val repo = SearchWithControls()
            val model = SearchViewModel(repo, SearchHistoryStore(SearchTestContext()) { "local" }, scope)
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { model.screenState.collect() }
            model.onQueryChange("Title")
            advanceUntilIdle()
            val screen = model.screenState.value
            val controls = model.controls(screen)
            val item = (screen.content as UiState.Success).data.single()
            val saved = item.copy(id = "saved")
            var current = true
            val library = com.vortx.android.data.SearchSavedTitles(listOf(saved)) { current }
            assertTrue(controls.acceptsTitle(item, null))
            assertTrue(!controls.acceptsTitle(item.copy(year = "1998"), null))
            assertTrue(controls.acceptsTitle(saved, library))
            current = false
            assertTrue(!controls.acceptsTitle(saved, library))
            model.onQueryChange("New title")
            assertTrue(!controls.acceptsTitle(item, null))
            assertTrue(!controls.acceptsPeople())
            assertEquals(listOf("Title"), repo.queries)
            assertTrue(model.history.value.isEmpty())
        } finally {
            scope.cancel()
            runCurrent()
            Dispatchers.resetMain()
        }
    }

    private class SearchWithControls : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L), PagedCatalogSearch {
        val queries = mutableListOf<String>()
        var unload: CompletableDeferred<Unit>? = null
        override fun searchSuggestionUpdates(query: String) =
            flowOf(if (query.isBlank()) emptyList() else listOf(CoreSearchSuggestion("hint", query + " suggestion", "movie")))
        override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?) = flow {
            if (query.isBlank()) {
                unload?.await()
                emit(SearchPageSnapshot(emptyList(), false))
                return@flow
            }
            queries += query
            val action = SearchPageAction(java.util.UUID.randomUUID(), "Private provider", true)
            emit(SearchPageSnapshot(listOf(MetaItem("private", MediaType.MOVIE, query + " result")), false, listOf(action)))
        }
    }

    private class RecordingSearchRepository : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
        val queries = mutableListOf<String>()

        override fun searchUpdates(query: String): Flow<Pair<List<MetaItem>, Boolean>> = flow {
            if (query.length < 2) {
                emit(emptyList<MetaItem>() to false)
                return@flow
            }
            emit(emptyList<MetaItem>() to true)
            emit(search(query).getOrThrow() to false)
        }

        override suspend fun search(query: String): Result<List<MetaItem>> {
            queries += query
            return Result.success(listOf(MetaItem(query, MediaType.MOVIE, query)))
        }
    }

    private class ReactiveSearchRepository : CatalogRepository by PreviewCatalogRepository(latencyMs = 0L) {
        val updateQueries = mutableListOf<String>()
        var oneShotSearchCalls = 0
        private val updates = mutableMapOf<String, MutableSharedFlow<Pair<List<MetaItem>, Boolean>>>()

        override suspend fun search(query: String): Result<List<MetaItem>> {
            oneShotSearchCalls += 1
            return Result.success(emptyList())
        }

        override fun searchUpdates(query: String): Flow<Pair<List<MetaItem>, Boolean>> = flow {
            updateQueries += query
            if (query.length < 2) {
                emit(emptyList<MetaItem>() to false)
            } else {
                emitAll(updates.getOrPut(query) { MutableSharedFlow(extraBufferCapacity = 4) })
            }
        }

        fun emit(query: String, items: List<MetaItem>, isLoading: Boolean) {
            check(updates.getOrPut(query) { MutableSharedFlow(extraBufferCapacity = 4) }.tryEmit(items to isLoading))
        }
    }

    @Test
    fun `an unproven legacy profile history is never presented nor erased by local clear`() {
        val context = SearchTestContext()
        val oldKey = SearchHistoryStore.KEY_PREFIX + "owner"
        context.stored[oldKey] = """["Legacy term"]"""
        val history = SearchHistoryStore(context) { "owner" }
        assertEquals(emptyList<String>(), history.load())
        history.add("New term")
        assertEquals(listOf("New term"), history.load())
        history.clear()
        assertEquals(emptyList<String>(), history.load())
        assertEquals("""["Legacy term"]""", context.stored[oldKey])
    }

    private class SearchTestContext : ContextWrapper(null) {
        val stored = mutableMapOf<String, String>()
        private val editor = Proxy.newProxyInstance(
            SharedPreferences.Editor::class.java.classLoader, arrayOf(SharedPreferences.Editor::class.java),
        ) { proxy, method, args ->
            when (method.name) {
                "putString" -> proxy.also { stored[args!![0] as String] = args[1] as String }
                "remove" -> proxy.also { stored.remove(args!![0] as String) }
                "apply" -> null
                else -> error("Unexpected editor call")
            }
        } as SharedPreferences.Editor
        private val preferences = Proxy.newProxyInstance(
            SharedPreferences::class.java.classLoader,
            arrayOf(SharedPreferences::class.java),
        ) { _, method, args ->
            when (method.name) {
                "getString" -> stored[args!![0]] ?: args[1]
                "edit" -> editor
                "getStringSet" -> args?.get(1)
                "getAll" -> emptyMap<String, Any>()
                "contains" -> false
                "toString" -> "SearchTestSharedPreferences"
                "hashCode" -> System.identityHashCode(this)
                "equals" -> this === args?.firstOrNull()
                else -> error("Unexpected SharedPreferences call: ${method.name}")
            }
        } as SharedPreferences

        override fun getApplicationContext(): Context = this

        override fun getSharedPreferences(name: String?, mode: Int): SharedPreferences = preferences
    }
}
