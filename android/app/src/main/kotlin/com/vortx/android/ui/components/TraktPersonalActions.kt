package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.integrations.SIMKLAuth
import com.vortx.android.integrations.TrackerActions
import com.vortx.android.integrations.TrackerOwner
import com.vortx.android.model.MediaType
import com.vortx.android.sync.ProviderRetryOutbox.Provider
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
    val service: Provider,
    private val tracking: Boolean,
    private val requireValid: Boolean,
    val current: () -> Boolean,
) {
    // Check secure storage outside the transport's first-I/O lock, including on the main thread
    // after the response crosses dispatchers. An unavailable credential cannot publish a result.
    val ledger = NativeProviderAccess.trackerActions(account, profileId, epoch, service)
    fun admitted() = current() && when {
        tracking -> NativeProviderAccess.trackerEpoch(account, service, requireValid) == epoch
        service == Provider.TRAKT -> TraktAuth.watchlistEpoch(account) == epoch
        else -> false
    } && current()
    fun resumeAdmitted() = current() && TraktAuth.resumePermission(account, epoch) && current()
}

@Composable
internal fun personalViewer(
    ratings: Boolean, service: Provider = Provider.TRAKT, tracking: Boolean = ratings,
    requireValid: Boolean = true,
): PersonalViewer? {
    if (if (service == Provider.TRAKT) !TraktAuth.isConfigured else !SIMKLAuth.isConfigured) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    remember(app, service) { if (service == Provider.TRAKT) TraktAuth.init(app) else SIMKLAuth.init(app) }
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
    store.preparedPlaybackChanges.collectAsState().value
    val access = store.preparedPlaybackAccess ?: return null
    val boundary = TraktAuth.sessionBoundary.collectAsState().value
    val settings = if (tracking) ScrobbleService.toggleChanges.collectAsState().value else null
    return remember(manager, token, proof, access, boundary, settings, service, tracking, ratings, requireValid) {
        if (ratings && !ScrobbleService.watchlistEnabled(app, ScrobbleService.KEY_TRAKT_RATINGS)) return@remember null
        val owner = if (tracking) TrackerOwner.capture(account) ?: return@remember null else null
        val epoch = when {
            tracking -> NativeProviderAccess.trackerEpoch(account, service, requireValid)
            service == Provider.TRAKT -> TraktAuth.watchlistEpoch(account)
            else -> null
        } ?: return@remember null
        // First-I/O admission already holds the credential guard. Compare publications only here.
        PersonalViewer(account, epoch, roster.activeID, service, tracking, requireValid) {
            val live = store.pickerRoster.value
            PlaybackOwnerEpoch.isCurrent(token) && app.syncManager === manager &&
                manager.sessionUiState.value is VortXSyncManager.SessionUiState.SignedIn &&
                store.preparedPlaybackAccess === access && TraktAuth.sessionBoundary.value == boundary &&
                live != null && live.account == account && native.isPickerMountCurrent(live.mount, account) &&
                TraktPersonal.viewerProof(live, store.profiles, store.active, store.needsPicker) === proof &&
                (owner == null || owner.current()) && (!tracking || ScrobbleService.toggleChanges.value == settings)
        }
    }?.takeIf { it.current() }
}

@Composable
private fun dialogGate(viewer: PersonalViewer, close: () -> Unit, route: () -> Boolean = { true }): TraktPersonal.Gate {
    val gate = remember(viewer) { TraktPersonal.Gate { viewer.current() && route() } }
    DisposableEffect(gate) { onDispose { gate.retire() } }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { gate.retire(); close() }
    return gate
}

@Composable
internal fun TraktRatingAction(
    detail: MetaDetail, resolving: Boolean, tv: Boolean, selected: String?, routeCurrent: () -> Boolean,
) {
    if (detail.liveEvidence || detail.hasEpisodeChoices || resolving || !routeCurrent()) return
    val title = remember(detail.type, detail.id) { TraktPersonal.title(detail.type, detail.id) } ?: return
    val episode = remember(detail, selected) { TraktPersonal.episode(detail, selected) }
    val viewer = personalViewer(ratings = true)
    key(detail, selected) {
        if (viewer != null) {
            RatingOpener(viewer, title, detail, tv, routeCurrent)
            if (episode != null) RatingOpener(viewer, episode, detail, tv, routeCurrent)
        }
        if (detail.type == MediaType.SERIES) TrackerActionDrop(detail, tv, routeCurrent)
    }
}

@Composable
private fun RatingOpener(
    viewer: PersonalViewer, title: TraktPersonal.Title, detail: MetaDetail, tv: Boolean, current: () -> Boolean,
) {
    val label = when {
        title.season != null -> stringResource(R.string.tracker_episode, title.season, requireNotNull(title.number))
        detail.type == MediaType.SERIES -> stringResource(R.string.tracker_series)
        else -> stringResource(R.string.tracker_movie)
    }
    key(viewer, title) {
        var opened by remember { mutableStateOf(false) }
        val open = { if (current() && viewer.admitted()) opened = true }
        if (tv) TvFilterChip(label, false, open) else Chip(label, false, open)
        if (opened) RatingDialog(viewer, title, detail, label, current) { opened = false }
    }
}

@Composable
private fun RatingDialog(
    viewer: PersonalViewer, title: TraktPersonal.Title, detail: MetaDetail, label: String,
    routeCurrent: () -> Boolean, close: () -> Unit,
) {
    val gate = dialogGate(viewer, close, routeCurrent)
    val scope = rememberCoroutineScope()
    val dismiss = { gate.retire(); close() }
    var choice by remember { mutableStateOf<Int?>(null) }
    var removing by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<TraktPersonal.Result?>(null) }
    val done = result == TraktPersonal.Saved || result == TraktPersonal.Removed
    var checking by remember { mutableStateOf(false) }
    fun perform(request: TraktPersonal.Request) {
        if (pending || done || (result == TraktPersonal.Uncertain && request.body != null)) return
        if (!gate.current() || !viewer.admitted()) { dismiss(); return }
        checking = request.body == null
        val desired = when {
            checking -> null
            removing -> "remove"
            else -> "rating:" + (choice ?: return)
        }
        choice = null
        removing = false
        pending = true
        scope.launch {
            gate.run({ current ->
                if (!viewer.resumeAdmitted()) return@run TraktPersonal.Blocked
                TrackerActions.perform(viewer.ledger, title.receiptKey, desired, current) {
                    TraktAuth.personalAction(viewer.account, viewer.epoch, request, current)
                }
            }) {
                if (!viewer.admitted()) { dismiss(); return@run }
                pending = false
                result = it
            }
        }
    }
    val submit: () -> Unit = submit@{
        val request = if (removing && title.canRemove) title.remove() else choice?.let { title.rate(it) } ?: return@submit
        perform(request)
    }
    AlertDialog(
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        onDismissRequest = dismiss,
        title = { Text(label) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(detail.name, maxLines = 2)
                if (detail.type == MediaType.SERIES) {
                    Text(stringResource(if (title.canRemove) R.string.tracker_series_note else R.string.tracker_episode_note))
                }
                if (!done && !pending && result != TraktPersonal.Uncertain) {
                    for (start in listOf(1, 6)) Row(Modifier.fillMaxWidth()) {
                        for (score in start..start + 4) TextButton(
                            modifier = Modifier.weight(1f).semantics { selected = choice == score },
                            contentPadding = PaddingValues(0.dp),
                            onClick = { choice = score; removing = false; result = null },
                        ) { Text(score.toString(), color = if (choice == score) MaterialTheme.colorScheme.onPrimaryContainer
                            else MaterialTheme.colorScheme.primary, modifier = Modifier.background(
                                if (choice == score) MaterialTheme.colorScheme.primaryContainer else Color.Transparent
                            ).padding(6.dp)) }
                    }
                    if (title.canRemove) TextButton(onClick = { choice = null; removing = true; result = null }) {
                        Text(stringResource(R.string.tracker_rating_remove))
                    }
                }
                if (!done && !pending) TextButton(onClick = { perform(title.rating()) }) {
                    Text(stringResource(R.string.tracker_rating_check))
                }
                val answer = result
                Text(when {
                    pending && checking -> stringResource(R.string.tracker_checking)
                    pending -> stringResource(R.string.tracker_send, "Trakt")
                    answer is TraktPersonal.Rating -> stringResource(R.string.tracker_rating_current, answer.score)
                    answer === TraktPersonal.Rejected -> stringResource(R.string.tracker_reconnect)
                    answer == TraktPersonal.Saved -> stringResource(R.string.tracker_rating_saved)
                    answer == TraktPersonal.Removed -> stringResource(R.string.tracker_rating_removed)
                    answer == TraktPersonal.Blocked -> stringResource(R.string.tracker_blocked)
                    answer == TraktPersonal.Uncertain -> stringResource(R.string.tracker_rating_uncertain)
                    answer == TraktPersonal.Unavailable -> stringResource(R.string.tracker_rating_unknown)
                    removing -> stringResource(R.string.tracker_rating_remove_prompt)
                    choice != null -> stringResource(R.string.tracker_rating_save, requireNotNull(choice))
                    else -> stringResource(R.string.tracker_rating_choose)
                }, Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
        },
        confirmButton = {
            if (!done && result != TraktPersonal.Uncertain) TextButton(
                onClick = submit, enabled = !pending && (removing || choice != null),
            ) { Text(stringResource(if (removing) R.string.tracker_rating_remove_confirm else R.string.tracker_rating_save_confirm)) }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.tracker_close)) } },
    )
}

@Composable
private fun TrackerActionDrop(detail: MetaDetail, tv: Boolean, routeCurrent: () -> Boolean) {
    val target = remember(detail) { TrackerActions.dropTarget(detail) } ?: return
    val app = LocalContext.current.applicationContext
    val viewer = personalViewer(ratings = false, service = Provider.SIMKL, tracking = true) ?: return
    if (!ScrobbleService.watchlistEnabled(app, ScrobbleService.KEY_SIMKL_WATCHLIST)) return
    key(viewer, target) {
        val label = stringResource(R.string.tracker_drop)
        var opened by remember { mutableStateOf(false) }
        val open = { if (routeCurrent() && viewer.admitted()) opened = true }
        if (tv) TvFilterChip(label, false, open) else Chip(label, false, open)
        if (opened) {
            val gate = dialogGate(viewer, { opened = false }, routeCurrent)
            val dismiss = { gate.retire(); opened = false }
            val scope = rememberCoroutineScope()
            var pending by remember { mutableStateOf(false) }
            var result by remember { mutableStateOf<TraktPersonal.Result?>(null) }
            AlertDialog(
                properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
                onDismissRequest = dismiss, title = { Text(label) },
                text = {
                    Text(when {
                        pending -> stringResource(R.string.tracker_send, "SIMKL")
                        result == TraktPersonal.Saved -> stringResource(R.string.tracker_drop_success)
                        result == TraktPersonal.Blocked -> stringResource(R.string.tracker_blocked)
                        result != null -> stringResource(R.string.tracker_drop_unknown)
                        else -> stringResource(R.string.tracker_drop_prompt, detail.name)
                    }, Modifier.verticalScroll(rememberScrollState()).semantics { liveRegion = LiveRegionMode.Polite })
                },
                confirmButton = {
                    if (result == null) TextButton(enabled = !pending, onClick = {
                        if (!pending && result == null && gate.current() && viewer.admitted()) {
                            pending = true
                            scope.launch {
                                gate.run({ current ->
                                    TrackerActions.drop(viewer.account, viewer.profileId, viewer.epoch, target, current)
                                }) {
                                    if (!viewer.admitted()) { dismiss(); return@run }
                                    pending = false
                                    result = it
                                }
                            }
                        }
                    }) { Text(label) }
                },
                dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(
                    if (result == null && !pending) R.string.tracker_cancel else R.string.tracker_close)) } },
            )
        }
    }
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
