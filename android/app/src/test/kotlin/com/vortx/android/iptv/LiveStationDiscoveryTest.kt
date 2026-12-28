package com.vortx.android.iptv

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.Catalog
import com.vortx.android.model.CoreSearchSuggestion
import com.vortx.android.model.LibraryResult
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.search.SearchHistoryStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.SearchViewModel
import java.lang.reflect.Proxy
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveStationDiscoveryTest {
    private val owner = ContinueWatchingOwner("viewer", "slot", "account.viewer", true, 1)
    private val station = MetaItem("opaque", MediaType.TV, "Local station")
    private val film = MetaItem("film", MediaType.MOVIE, "Local film")
    private val live = Catalog("https://playlist.invalid/manifest.json|tv|main", "Local",
        listOf(station), type = "tv")
    private val movies = Catalog("https://catalog.invalid/manifest.json|movie|popular", "Movies", listOf(film), type = "movie")
    private val updates = MutableStateFlow(HomeUpdate(listOf(live, movies), profileId = owner.profileId, owner = owner))
    private var widened = 0
    private val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
        override fun homeUpdates() = updates
        override fun continueWatchingOwner() = owner
        override suspend fun library(requestJson: String?): Result<LibraryResult> = awaitCancellation()
        override suspend fun ensureLiveCatalogsLoaded(): Result<Boolean> { widened++; return Result.success(true) }
        override fun searchUpdates(query: String) = flowOf(listOf(station, film) to false)
        override fun searchSuggestionUpdates(query: String) = flowOf(listOf(
            CoreSearchSuggestion(station.id, "Local hidden hint", "channel"),
            CoreSearchSuggestion(film.id, "Local film hint", "movie"),
        ))
    }

    @Test fun rawLiveGroupsNeverBecomeOrdinaryHomePostersOrHeroCandidates() = runTest {
        val home = HomeViewModel(repo, activeProfileId = { owner.profileId }, scopeOverride = backgroundScope)
        val stations = LiveViewModel(repo, backgroundScope)
        runCurrent()
        assertEquals(listOf(live), (stations.state.value as UiState.Success).data)
        assertEquals(listOf(movies), (home.state.value as UiState.Success).data)
        updates.value = updates.value.copy(rows = listOf(live), sequence = 1)
        runCurrent()
        assertEquals(emptyList<Catalog>(), (home.state.value as UiState.Success).data)
        assertEquals(listOf(live), (stations.state.value as UiState.Success).data)
    }

    private val context = object : ContextWrapper(null) {
        override fun getApplicationContext(): Context = this
        override fun getSharedPreferences(name: String, mode: Int) = Proxy.newProxyInstance(
            SharedPreferences::class.java.classLoader, arrayOf(SharedPreferences::class.java),
        ) { _, method, _ -> check(method.name == "getString"); null } as SharedPreferences
    }

    @Test fun globalSearchNeverOpensRawStationCardsOrSuggestsHiddenProviderLabels() = runTest {
        val model = SearchViewModel(repo, SearchHistoryStore(context) { owner.profileId }, backgroundScope)
        backgroundScope.launch { model.suggestions.collect() }
        model.onQueryChange("Local")
        model.submitQuery()
        runCurrent()
        assertEquals(listOf(film), (model.screenState.value.content as UiState.Success).data)
        assertEquals(listOf("Local film hint", "Local film"), model.suggestions.value)
        assertEquals(0, widened)
        val publication = model.liveStations.state.value as UiState.Success
        assertEquals(listOf(live), publication.data)
        assertTrue(model.liveStations.isCurrentBoard(publication, owner, owner.profileId))
        val original = LiveStationBoard(publication.data)
        val stationId = original.channels.single().stationKey
        val source = original.playlists.keys.single()
        val layout = LiveChannelLayout(channelNames = mapOf(stationId to "Aerial"), stationNumbers = mapOf(stationId to 324))
        // A second provider may have the same ID but be excluded from Search. Never
        // manufacture an unqualified favourite or let the tap offer its streams.
        val visible = LiveStationBoard(publication.data, mapOf(source to layout), false, searchProjection = true)
        assertFalse(visible.channels.single().legacyAllowed)
        assertTrue(visible.saved(listOf("tv|opaque")).isEmpty())
        val visit = requireNotNull(model.liveStations.channelVisit(station, 1, visible.channels.single().key))
        assertTrue(visit.station.exclusive)
        val transport = listOf("https://playlist.invalid/manifest.json", "https://different.invalid/manifest.json")
        assertEquals(transport.take(1), visit.station.providers(transport, owner, MediaType.TV, station.id) { it })
        val numbers = visible.visibleNumbers(LiveChannelNumbers.lineup(visible.allChannels))
        assertSame(station, visible.searchStations("Aerial", numbers.byKey).single().item)
        assertSame(station, visible.searchStations("324", numbers.byKey).single().item)
        val hidden = LiveStationBoard(publication.data, mapOf(source to layout.toggleChannel(stationId)))
        assertTrue(hidden.searchStations("Local", numbers.byKey).isEmpty())
        updates.value = updates.value.copy(rows = listOf(movies), sequence = 1)
        runCurrent()
        assertFalse(model.liveStations.isCurrentBoard(publication, owner, owner.profileId))
        assertFalse(visit.current())
        assertNull(model.liveStations.boardOwner.value)
        assertEquals(0, widened)
    }
}
