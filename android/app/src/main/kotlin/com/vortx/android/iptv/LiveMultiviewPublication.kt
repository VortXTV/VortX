package com.vortx.android.iptv

import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.ui.UiState
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Retain the exact installed list and board. A new publication needs a fresh viewer gesture. */
internal class WallPublication(
    val choices: List<WallStation>, val current: () -> Boolean,
    private val visit: (LiveStationBoard.Listing) -> LiveChannelVisit?,
) {
    private val byKey = choices.associateBy { it.key }

    fun read(station: WallStation, fetch: (LiveGuideChannel) -> WallDelivery?): WallDelivery? {
        if (byKey[station.key] !== station || !current()) return null
        val listing = station.choice.listing
        val selected = visit(listing) ?: return null
        if (!selected.current() || !current()) return null
        return fetch(listing.channel)?.takeIf {
            selected.current() && current() && selected.vm.admitsChannel(selected, listing.item) && current()
        }
    }
}

internal suspend fun wallPublication(
    repository: CatalogRepository, vm: LiveViewModel, rows: UiState.Success<List<Catalog>>,
    board: LiveStationBoard, viewer: ContinueWatchingOwner, access: () -> Boolean,
): WallPublication? {
    val epoch = PlaybackOwnerEpoch.capture() ?: return null
    fun admitted() = PlaybackOwnerEpoch.isCurrent(epoch) && access() &&
        vm.isCurrentBoard(rows, viewer, viewer.profileId) && repository.continueWatchingOwner() == viewer
    if (!admitted()) return null
    val snapshot = repository.addonManagementSnapshot().getOrNull() ?: return null
    val retired = AtomicBoolean(false)
    fun retained(): Boolean {
        if (retired.get()) return false
        if (!admitted() || !snapshot.publishIfCurrent {} || !admitted()) retired.set(true)
        return !retired.get()
    }
    currentCoroutineContext().ensureActive()
    if (!retained() || repository.admitClientHomeRows(rows.data, viewer).getOrNull() != rows.data) return null
    val choices = multiviewStations(rows.data, board, snapshot.addons)
    currentCoroutineContext().ensureActive()
    if (choices.isEmpty() || !retained()) return null
    return WallPublication(choices, ::retained) { listing ->
        vm.channelVisit(listing.item, 0, listing.channel.key)?.takeIf {
            it.board === rows && it.owner == viewer && vm.admitsChannel(it, listing.item)
        }
    }
}
