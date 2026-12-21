package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.vortx.android.VortXApplication
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.model.MetaDetail
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.launch

internal class PersonalViewer(
    val account: SessionOwnerSnapshot.Account,
    val epoch: Long,
    val profileId: String,
    val current: () -> Boolean,
) {
    // Check secure storage outside the transport's first-I/O lock, including on the main thread
    // after the response crosses dispatchers. An unavailable credential cannot publish a result.
    fun admitted() = current() && TraktAuth.watchlistEpoch(account) == epoch && current()
    fun resumeAdmitted() = current() && TraktAuth.resumePermission(account, epoch) && current()
}

@Composable
internal fun personalViewer(ratings: Boolean): PersonalViewer? {
    if (!TraktAuth.isConfigured) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    remember(app) { TraktAuth.init(app) }
    val token = PlaybackOwnerEpoch.capture() ?: return null
    val manager = app.syncManager ?: return null
    val store = ProfileStore.sharedOrNull() ?: return null
    val native = app.nativeStreamingAccounts()
    native.changes.collectAsState().value
    if (manager.sessionUiState.collectAsState().value !is VortXSyncManager.SessionUiState.SignedIn) return null
    val roster = store.pickerRoster.collectAsState().value ?: return null
    if (!app.isPickerRosterCurrent(manager, roster)) return null
    val account = roster.account
    val proof = TraktPersonal.viewerProof(roster, store.profiles, store.active, store.needsPicker) ?: return null
    val access = store.preparedPlaybackAccess ?: return null
    val boundary = TraktAuth.sessionBoundary.collectAsState().value
    val settings = if (ratings) ScrobbleService.toggleChanges.collectAsState().value else null
    return remember(manager, token, proof, access, boundary, settings) {
        if (ratings && !ScrobbleService.watchlistEnabled(app, ScrobbleService.KEY_TRAKT_RATINGS)) return@remember null
        val epoch = TraktAuth.watchlistEpoch(account) ?: return@remember null
        // First-I/O admission already holds the credential guard. Compare publications only here.
        PersonalViewer(account, epoch, roster.activeID) {
            val live = store.pickerRoster.value
            PlaybackOwnerEpoch.isCurrent(token) && app.syncManager === manager &&
                manager.sessionUiState.value is VortXSyncManager.SessionUiState.SignedIn &&
                store.preparedPlaybackAccess === access && TraktAuth.sessionBoundary.value == boundary &&
                live != null && live.account == account && native.isPickerMountCurrent(live.mount, account) &&
                TraktPersonal.viewerProof(live, store.profiles, store.active, store.needsPicker) === proof &&
                (!ratings || ScrobbleService.toggleChanges.value == settings)
        }
    }?.takeIf { it.current() }
}

@Composable
private fun dialogGate(viewer: PersonalViewer, close: () -> Unit): TraktPersonal.Gate {
    val gate = remember(viewer) { TraktPersonal.Gate(viewer.current) }
    DisposableEffect(gate) { onDispose { gate.retire() } }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { gate.retire(); close() }
    return gate
}

@Composable
internal fun TraktRatingAction(detail: MetaDetail, resolving: Boolean, tv: Boolean) {
    val title = remember(detail.type, detail.id) { TraktPersonal.title(detail.type, detail.id) } ?: return
    val viewer = personalViewer(ratings = true) ?: return
    key(viewer, title, resolving) {
        var opened by remember { mutableStateOf(false) }
        val open = { if (!resolving && viewer.admitted()) opened = true }
        val label = "Rate on Trakt"
        if (tv) TvFilterChip(label, false, open, enabled = !resolving)
        else Chip(label, false, open, enabled = !resolving)
        if (opened) RatingDialog(viewer, title, detail.name) { opened = false }
    }
}

@Composable
private fun RatingDialog(viewer: PersonalViewer, title: TraktPersonal.Title, name: String, close: () -> Unit) {
    val gate = dialogGate(viewer, close)
    val scope = rememberCoroutineScope()
    val dismiss = { gate.retire(); close() }
    var choice by remember { mutableStateOf<Int?>(null) }
    var removing by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<TraktPersonal.Result?>(null) }
    val done = result == TraktPersonal.Saved || result == TraktPersonal.Removed
    var checking by remember { mutableStateOf(false) }
    fun perform(request: TraktPersonal.Request) {
        if (pending || done) return
        if (!gate.current() || !viewer.admitted()) { dismiss(); return }
        checking = request.body == null
        if (checking) { choice = null; removing = false }
        pending = true
        scope.launch {
            gate.run({ current -> TraktAuth.personalAction(viewer.account, viewer.epoch, request, current) }) {
                if (!viewer.admitted()) { dismiss(); return@run }
                pending = false
                result = it
            }
        }
    }
    val submit: () -> Unit = submit@{
        val request = if (removing) title.remove() else choice?.let { title.rate(it) } ?: return@submit
        perform(request)
    }
    AlertDialog(
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        onDismissRequest = dismiss,
        title = { Text("Rate on Trakt", maxLines = 1) },
        text = {
            Column {
                Text(name, maxLines = 2)
                if (!done && !pending) {
                    for (start in listOf(1, 6)) Row(Modifier.fillMaxWidth()) {
                        for (score in start..start + 4) TextButton(
                            modifier = Modifier.weight(1f),
                            contentPadding = PaddingValues(0.dp),
                            onClick = { choice = score; removing = false; result = null },
                        ) { Text(score.toString()) }
                    }
                    Row(Modifier.fillMaxWidth()) {
                        TextButton(onClick = { perform(title.rating()) }) { Text("Check rating") }
                        TextButton(onClick = { choice = null; removing = true; result = null }) { Text("Remove rating") }
                    }
                }
                val answer = result
                Text(when {
                    pending && checking -> "Checking Trakt…"
                    pending -> "Sending…"
                    answer is TraktPersonal.Rating -> "Your rating on Trakt is ${answer.score}/10."
                    answer === TraktPersonal.Rejected -> "Reconnect Trakt in Settings."
                    checking && answer == TraktPersonal.Unavailable -> "Could not verify a rating for this title."
                    answer == TraktPersonal.Saved -> "Rating saved on Trakt."
                    answer == TraktPersonal.Removed -> "Rating removed from Trakt."
                    answer == TraktPersonal.Unavailable -> "Could not confirm. Check Trakt before trying again."
                    removing -> "Remove your rating for this title?"
                    choice != null -> "Save $choice/10 on Trakt?"
                    else -> "Choose a score from 1 to 10."
                })
            }
        },
        confirmButton = {
            if (!done) TextButton(onClick = submit, enabled = !pending && (removing || choice != null)) {
                Text(if (removing) "Remove from Trakt" else "Save rating")
            }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text("Close") } },
    )
}

@Composable
internal fun TraktListsAction() {
    val viewer = personalViewer(ratings = false) ?: return
    key(viewer) {
        var opened by remember { mutableStateOf(false) }
        TextButton(onClick = { if (viewer.admitted()) opened = true }) { Text("My Trakt lists") }
        if (opened) ListsDialog(viewer) { opened = false }
    }
}

@Composable
private fun ListsDialog(viewer: PersonalViewer, close: () -> Unit) {
    val gate = dialogGate(viewer, close)
    val scope = rememberCoroutineScope()
    val dismiss = { gate.retire(); close() }
    var catalog by remember { mutableStateOf<TraktPersonal.Lists?>(null) }
    var selection by remember { mutableStateOf<TraktPersonal.PersonalList?>(null) }
    var page by remember { mutableIntStateOf(1) }
    var result by remember { mutableStateOf<TraktPersonal.Result?>(null) }
    var pending by remember { mutableStateOf(false) }

    fun load(list: TraktPersonal.PersonalList? = null, number: Int = 1) {
        if (pending || !gate.current()) return
        val request = if (list == null) TraktPersonal.lists() else list.open(number) ?: return
        pending = true
        result = null
        scope.launch {
            gate.run({ current -> TraktAuth.personalAction(viewer.account, viewer.epoch, request, current) }) { answer ->
                if (!viewer.admitted()) { dismiss(); return@run }
                pending = false
                result = answer
                if (answer is TraktPersonal.Lists) catalog = answer
                if (answer == TraktPersonal.Unavailable || answer === TraktPersonal.Rejected) catalog = null
                selection = list.takeIf { answer is TraktPersonal.Titles }
                page = number
            }
        }
    }

    // The dialog exists only after My Trakt lists was pressed. No request on Settings load.
    LaunchedEffect(gate) { load() }
    val back = {
        if (selection != null && !pending) {
            result = catalog
            selection = null
        } else dismiss()
    }
    AlertDialog(
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        onDismissRequest = back,
        title = { Text(selection?.name ?: "My Trakt lists", maxLines = 2) },
        text = {
            when (val data = result) {
                null -> Text("Loading…")
                is TraktPersonal.Lists -> {
                    if (data.entries.isEmpty()) Text("No personal lists on Trakt.")
                    else LazyColumn(Modifier.fillMaxWidth().heightIn(max = 300.dp)) {
                        items(data.entries) { list ->
                            TextButton(modifier = Modifier.fillMaxWidth(), onClick = { load(list) }) {
                                Text(if (list.privateList) list.name + " (private)" else list.name)
                            }
                        }
                    }
                }
                is TraktPersonal.Titles -> key(page) {
                    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 300.dp)) {
                        if (data.entries.isEmpty()) item { Text("No movies or shows on this page.") }
                        items(data.entries) { item ->
                            var focused by remember { mutableStateOf(false) }
                            Text(item.name + if (item.series) " · Series" else " · Movie",
                                Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
                                    .background(if (focused) MaterialTheme.colorScheme.secondaryContainer else Color.Transparent)
                                    .focusable().padding(10.dp))
                        }
                        item {
                            Row {
                                if (page > 1) TextButton(onClick = { load(selection, page - 1) }) { Text("Previous") }
                                if (data.more) TextButton(onClick = { load(selection, page + 1) }) { Text("Next") }
                            }
                        }
                    }
                }
                TraktPersonal.Rejected -> Text("Reconnect Trakt in Settings.")
                else -> Text("Lists unavailable. Check your Trakt connection and try again.")
            }
        },
        confirmButton = { TextButton(onClick = dismiss) { Text("Close") } },
        dismissButton = {
            if (result == TraktPersonal.Unavailable) TextButton(onClick = { load() }) { Text("Try again") }
            else if (selection != null && !pending) TextButton(onClick = back) { Text("All lists") }
        },
    )
}
