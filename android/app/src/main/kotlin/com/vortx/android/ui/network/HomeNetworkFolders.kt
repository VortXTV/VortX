package com.vortx.android.ui.network

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.model.Playable
import com.vortx.android.network.NetworkFolderPin
import com.vortx.android.network.NetworkFolderViewer
import com.vortx.android.network.NetworkShareStore
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.screens.NetworkSharesScreen
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.tv.TvNetworkSharesScreen

@Composable
internal fun rememberNetworkFolderViewer(): NetworkFolderViewer? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val store = ProfileStore.sharedOrNull() ?: return null
    val profile = store.activeProfile.collectAsStateWithLifecycle().value
    val roster = store.pickerRoster.collectAsStateWithLifecycle().value
    val session = manager.sessionOwnerPresentation.collectAsStateWithLifecycle().value
    val epoch = PlaybackOwnerEpoch.capture() ?: return null
    val access = store.preparedPlaybackAccess
    val owner = LastStreamStore.confirmedOwner()
    return remember(manager, session, owner, roster, profile, epoch, access) {
        // A definitive local sign-out clears the native roster. Unknown sessions never get the local slot.
        val id = profile?.id ?: UserProfile.OWNER_ID.takeIf { session is SessionOwnerSnapshot.SignedOutLocal }
        fun retained() = PlaybackOwnerEpoch.isCurrent(epoch) && app.syncManager === manager &&
            manager.sessionOwnerPresentation.value == session && store.active == profile &&
            store.preparedPlaybackAccess === access && !store.activeIsKids && !store.needsPicker &&
            LastStreamStore.confirmedOwner() == owner && store.pickerRoster.value === roster
        NetworkFolderViewer.admit(owner, id, profile?.isKids == true, store.needsPicker, ::retained) {
            retained() && when (session) {
                is SessionOwnerSnapshot.Account -> session.id == owner && roster != null && access != null &&
                    roster.account == session && profile != null &&
                    roster.comparisonAccess(store.profiles, profile, store.needsPicker, profile.id) != null &&
                    app.ownsMediaServerRoster(roster)
                is SessionOwnerSnapshot.SignedOutLocal -> owner == "signed-out" && roster == null &&
                    id == UserProfile.OWNER_ID && manager.sessionOwnerSnapshot() == session
                else -> false
            } && retained()
        }
    }
}

@Composable
internal fun NetworkFolderPinControl(browser: NetworkShareBrowserState, tv: Boolean) {
    val viewer = browser.viewer ?: return
    val level = browser.current ?: return
    val folder = level.folder ?: return
    val pins = browser.store.pins
    val revision = pins.changes.collectAsStateWithLifecycle().value
    val pinned = remember(level, viewer, revision) {
        pins.visible(viewer).any { it.share === level.share && it.url == folder }
    }
    // A failed listing may be unpinned, never added.
    if ((!pinned && browser.entries == null) || NetworkFolderPin.from(viewer, level.share, folder) == null) return
    var failed by remember(level, viewer, revision) { mutableStateOf(false) }
    val update = {
        if (browser.admitted(level) && revision == pins.changes.value) {
            failed = !pins.change(viewer, level.share, folder, listed = browser.entries != null, save = !pinned)
        }
    }
    val title = if (pinned) "Unpin from Home" else "Pin folder to Home"
    if (tv) TvFilterChip(title, pinned, update) else Chip(title, pinned, update)
    if (failed) Text("Couldn’t update this folder on this device.", style = VortXTheme.type.label)
}

/** No listing on composition, focus, or resume. A click opens the one pinned folder, even if catalogs failed. */
@Composable
internal fun ColumnScope.HomeWithPinnedFolders(
    tv: Boolean,
    onPlay: (Playable) -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val context = LocalContext.current.applicationContext
    val store = remember(context) { NetworkShareStore.shared(context) }
    val shares = store.shares.collectAsStateWithLifecycle().value
    if (shares.isEmpty()) {
        content()
        return
    }
    val viewer = rememberNetworkFolderViewer()
    val revision = store.pins.changes.collectAsStateWithLifecycle().value
    val scope = rememberCoroutineScope()
    var open by remember(viewer, shares) { mutableStateOf<NetworkShareBrowserState?>(null) }
    val browser = open
    if (viewer != null && browser != null && viewer.current()) {
        DisposableEffect(browser) { onDispose { browser.retire() } }
        val leave = { open = null }
        if (tv) TvNetworkSharesScreen(leave, onPlay, browser)
        else NetworkSharesScreen(leave, onPlay, homeBrowser = browser)
        return
    }
    val pins = remember(viewer, shares, revision) {
        if (viewer == null) emptyList() else store.pins.visible(viewer)
    }
    if (pins.isNotEmpty() && viewer != null && viewer.current()) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(
            horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.xs),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically) {
            Text("Pinned folders", style = VortXTheme.type.label)
            pins.forEach { pin ->
                val select = {
                    if (open == null && revision == store.pins.changes.value) {
                        val next = NetworkShareBrowserState(store, scope, viewer)
                        if (next.openPinned(pin)) open = next
                    }
                }
                if (tv) TvFilterChip(pin.label, false, select, leadingIcon = Icons.Filled.Folder)
                else Chip(pin.label, false, select, leadingIcon = Icons.Filled.Folder)
            }
        }
    }
    content()
}
