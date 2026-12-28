package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.R
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.key
import com.vortx.android.iptv.searchStations
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import com.vortx.android.ui.screens.ChannelRail
import com.vortx.android.ui.tv.TvChannelRow
import com.vortx.android.ui.tv.TvLiveRail
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.SearchViewModel
import com.vortx.android.ui.viewmodel.SearchScreenState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal val LocalLiveTileNumbers = compositionLocalOf<Map<String, Int>> { emptyMap() }

/** Only an opted-in, confirmed adult viewer can mount Live on Home. The row has no VOD or quick-view path. */
@Composable
internal fun rememberLiveHomeRow(
    factory: ViewModelProvider.Factory, enabled: Boolean, tv: Boolean, open: (LiveViewModel, MetaItem, String) -> Unit,
): (@Composable () -> Unit)? {
    if (!enabled) return null
    val home = viewModel<HomeViewModel>(factory = factory)
    val owner = home.homeWatchOwner.collectAsStateWithLifecycle().value ?: return null
    val generation = home.contentOwnerGeneration.collectAsStateWithLifecycle().value
    val access = rememberLiveBackupAccess(owner) ?: return null
    val live = rememberLiveTVPreferences(owner)
    val state = live.state.collectAsStateWithLifecycle().value
    fun admitted() = access() && home.homeWatchOwnerCurrent(owner, generation) && live.layoutCurrent(state, owner)
    if (!admitted()) return null
    val selected = key(owner, generation, access, state.binding, state.layoutRevision) {
        produceState(false) {
            value = try {
                withContext(Dispatchers.Default) {
                    live.stationChoices(state, owner) { isActive && admitted() }?.home != null
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                false
            }
        }.value
    }
    if (!selected || !admitted()) return null
    val vm = viewModel<LiveViewModel>(factory = factory)
    val publication = vm.state.collectAsStateWithLifecycle().value as? UiState.Success ?: return null
    val publisher = vm.boardOwner.collectAsStateWithLifecycle().value ?: return null
    if (publisher != owner) return null
    val current = { admitted() && vm.isCurrentBoard(publication, publisher, state.profileId) }
    if (!current()) return null
    val board = rememberLiveBoard(publication.data, live, state, publisher, current) ?: return null
    val rail = remember(board) { board.homeRow } ?: return null
    val choose: (LiveStationBoard.Listing) -> Unit = { station ->
        if (current()) open(vm, station.item, station.channel.key)
    }
    return {
        if (current()) CompositionLocalProvider(LocalLiveStationBoard provides board, LocalLiveBoardCurrent provides current) {
            val numbers = rememberLiveNumbers(board.channels, live, state, current)
            val title = stringResource(R.string.live_station_home_title, guideListingText(rail.title))
            CompositionLocalProvider(LocalLiveTileNumbers provides numbers.byKey) {
                if (tv) TvChannelRow(TvLiveRail(rail.id, title, rail.items), state, live, choose, {}, null)
                else ChannelRail(title, rail.items, state, live, choose)
            }
        }
    }
}

/** Use the existing Search publication. A partial board cannot change Live's saved number assignments. */
@Composable
internal fun rememberLiveSearchRow(
    search: SearchViewModel,
    screen: SearchScreenState,
    tv: Boolean, open: ((LiveViewModel, MetaItem, String) -> Unit)?,
): (@Composable () -> Unit)? {
    val query = screen.query.trim()
    if (open == null || query.isEmpty() || query.length == 1 && !query.first().isDigit()) return null
    val vm = search.liveStations
    val publication = vm.state.collectAsStateWithLifecycle().value as? UiState.Success ?: return null
    val owner = vm.boardOwner.collectAsStateWithLifecycle().value ?: return null
    val access = rememberLiveBackupAccess(owner) ?: return null
    val live = rememberLiveTVPreferences(owner)
    val state = live.state.collectAsStateWithLifecycle().value
    val controls = search.controls(screen)
    val boardCurrent = { access() && live.layoutCurrent(state, owner) &&
        vm.isCurrentBoard(publication, owner, state.profileId) }
    if (!boardCurrent()) return null
    val board = rememberLiveBoard(publication.data, live, state, owner, boardCurrent, searchProjection = true) ?: return null
    val numbers = rememberLiveNumbers(board.channels, live, state, boardCurrent, board).byKey
    val current = { boardCurrent() && controls.acceptsResult() }
    val matches = key(query, board, numbers) {
        produceState<List<LiveStationBoard.Listing>>(emptyList()) {
            value = withContext(Dispatchers.Default) { board.searchStations(query, numbers) { ensureActive() } }
        }.value
    }
    if (matches.isEmpty() || !current()) return null
    val choose: (LiveStationBoard.Listing) -> Unit = { station ->
        if (current() && controls.open() && current()) open(vm, station.item, station.channel.key)
    }
    return {
        if (current()) CompositionLocalProvider(LocalLiveStationBoard provides board,
            LocalLiveBoardCurrent provides current, LocalLiveTileNumbers provides numbers) {
            val title = stringResource(R.string.live_guide_stations)
            if (tv) TvChannelRow(TvLiveRail("search-live", title, matches), state, live, choose, {}, null)
            else ChannelRail(title, matches, state, live, choose)
        }
    }
}
