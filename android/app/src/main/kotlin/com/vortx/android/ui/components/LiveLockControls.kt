package com.vortx.android.ui.components

import android.app.Activity
import android.app.KeyguardManager
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.AddonViewer
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.LiveLockChallenge
import com.vortx.android.iptv.LiveLockRules
import com.vortx.android.iptv.LiveLockStore
import com.vortx.android.iptv.LivePlaylistLocks
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.guideDigest
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun LiveStationBoard.visibilityMessage() = when {
    locks.unavailable -> R.string.live_lock_unavailable
    incompleteLocks -> R.string.live_lock_pending
    channels.isNotEmpty() -> null
    locks.protected -> R.string.live_lock_all
    allChannels.isNotEmpty() -> R.string.live_all_hidden
    else -> null
}

@Composable
private fun LockAction(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false,
    enabled: Boolean = true, description: String? = null, action: () -> Unit,
) {
    val control = modifier.heightIn(min = 48.dp).semantics { if (description != null) contentDescription = description }
    if (tv) TvFilterChip(label, selected, action, control, enabled = enabled, dialog = true)
    else Chip(label, selected, action, control, enabled = enabled, dialog = true)
}

@Composable
private fun LockHeader(tv: Boolean, close: () -> Unit) {
    val focus = remember { FocusRequester() }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        LockAction(tv, stringResource(R.string.live_lock_back), Modifier.focusRequester(focus), action = close)
        Text(stringResource(R.string.live_locks), style = VortXTheme.type.sectionTitle,
            modifier = Modifier.weight(1f).semantics { heading() })
    }
    LaunchedEffect(Unit) { if (tv) focus.requestFocus() }
}

/** The credential only approves the mounted editor. Setup, preview and playback never share a grant. */
private class LiveEdit(
    private val store: LiveLockStore, val snapshot: LiveLockStore.Snapshot,
    private val owner: ContinueWatchingOwner, private val source: String?, private val route: Any,
    private val approval: LiveLockChallenge.Grant,
) {
    fun current() = approval.permits(owner, source, route) && store.read(owner.accountSlot) === snapshot

    suspend fun save(playlist: LivePlaylistLocks? = null, settings: Boolean? = null) = withContext(Dispatchers.IO) {
        current() && store.save(snapshot, owner, source, route, approval, playlist, settings)
    }
}

@Composable
private fun rememberLockSnapshot(owner: ContinueWatchingOwner): LiveLockStore.Snapshot? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val store = app.liveLocks
    val revision by store.savedChanges.collectAsStateWithLifecycle()
    return key(owner, revision) {
        val result by produceState<LiveLockStore.Snapshot?>(null) {
            value = withContext(Dispatchers.IO) { store.read(owner.accountSlot) }
        }
        result.takeIf { store.savedChanges.value === revision }
    }
}

/** Keep the saved lock revision that produced the row, even before collectors redraw it. */
internal class LiveSourceLocks(private val rules: LiveLockRules, private val current: () -> Boolean) {
    fun protectsSource(addon: InstalledAddon) = rules.protectsSource(addon)

    fun withConfiguration(snapshot: AddonManagementSnapshot?, addon: InstalledAddon, action: () -> Boolean): Boolean {
        if (snapshot == null || !addon.isConfigurable || snapshot.addons.none { it === addon }) return false
        var accepted = false
        return snapshot.publishIfCurrent {
            if (!rules.unavailable && !protectsSource(addon) && current()) accepted = action()
        } && accepted
    }
}

@Composable
internal fun rememberLiveSourceLocks(viewer: AddonViewer?): LiveSourceLocks {
    val app = LocalContext.current.applicationContext as? VortXApplication
        ?: return remember { LiveSourceLocks(LiveLockRules()) { true } }
    val owner = remember(viewer) { app.catalogRepository.continueWatchingOwner() }
    val snapshot = rememberLockSnapshot(owner)
    return remember(owner, snapshot) {
        LiveSourceLocks(snapshot?.rules ?: LiveLockRules.denied) {
            snapshot != null && app.liveLocks.read(owner.accountSlot) === snapshot
        }
    }
}

@Suppress("DEPRECATION") // Android's system credential activity also works on API 26 and 27.
@Composable
private fun LiveCredentialGate(
    owner: ContinueWatchingOwner, snapshot: LiveLockStore.Snapshot, source: String?, tv: Boolean,
    modifier: Modifier, current: () -> Boolean, close: () -> Unit,
    playlistTransaction: Boolean = false, content: @Composable (LiveEdit) -> Unit,
) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val manager = app.syncManager
    val profiles = ProfileStore.sharedOrNull()
    val roster = profiles?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val access = profiles?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val recovery = manager?.pickerFileRecoveryPaused?.collectAsStateWithLifecycle()?.value
    val credential = remember(app) { app.getSystemService(KeyguardManager::class.java) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val route = remember(owner, source, snapshot, roster, access, manager, lifecycle) { Any() }
    val epoch = remember(route) { PlaybackOwnerEpoch.capture() }
    fun eligible(): Boolean = epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && !snapshot.rules.unavailable &&
        owner.usesEngineHistory && owner.accountSlot == snapshot.slot && roster != null &&
        manager != null && !manager.pickerFileRecoveryPaused.value && !profiles.selectionPending &&
        owner.principal.equals("account.${roster.account.id}", ignoreCase = true) &&
        access != null && profiles.preparedPlaybackAccess === access &&
        owner.profileId == roster.activeID && profiles.active?.isOwner == true && profiles.isUnrestrictedAdult(roster) &&
        app.isPickerRosterCurrent(manager, roster) && app.liveLocks.read(snapshot.slot) === snapshot &&
        // Only the playlist form supplies its own revision-independent token and identity check.
        current() && (playlistTransaction || app.catalogRepository.continueWatchingOwner() == owner) &&
        PlaybackOwnerEpoch.isCurrent(epoch)

    var challenge by remember(route) { mutableStateOf<LiveLockChallenge?>(null) }
    var edit by remember(route) { mutableStateOf<LiveEdit?>(null) }
    var failed by remember(route) { mutableStateOf(false) }
    val title = stringResource(R.string.live_locks)
    val purpose = stringResource(if (source == null) R.string.live_lock_settings_prompt else R.string.live_lock_groups_prompt)
    fun revoke() {
        challenge?.close()
        challenge = null
        edit = null
    }
    DisposableEffect(route) {
        val observer = LifecycleEventObserver { _, event ->
            // A system prompt pauses the caller before returning its result. Only a completed
            // approval is revoked by a later departure. A pending result still has a hard expiry.
            if (event == Lifecycle.Event.ON_PAUSE && edit != null) revoke()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            challenge?.close()
        }
    }
    val launcher = key(route) {
        rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { reply ->
            val ticket = challenge ?: return@rememberLauncherForActivityResult
            val approved = ticket.finish(reply.resultCode == Activity.RESULT_OK && credential?.isDeviceSecure == true)
            if (approved != null) edit = LiveEdit(app.liveLocks, snapshot, owner, source, route, approved)
            else { revoke(); failed = true }
        }
    }
    val approved = edit
    val validity by lifecycle.currentStateFlow.collectAsStateWithLifecycle()
    LaunchedEffect(approved) {
        if (approved != null) {
            delay(LiveLockChallenge.WINDOW)
            if (edit === approved) revoke()
        }
    }
    BackHandler { revoke(); close() }
    if (approved != null && approved.current() && recovery == false && validity == Lifecycle.State.RESUMED) {
        content(approved)
        return
    }
    LaunchedEffect(approved, recovery, validity) {
        if (approved != null && !approved.current()) revoke()
    }
    val allowed = eligible()
    val secure = credential?.isDeviceSecure == true
    Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).verticalScroll(rememberScrollState())
        .padding(VortXTheme.spacing.edge), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        LockHeader(tv, close)
        Text(stringResource(when {
            snapshot.rules.unavailable -> R.string.live_lock_unavailable
            !allowed -> R.string.live_lock_main
            !secure -> R.string.live_lock_device
            else -> R.string.live_lock_confirm_hint
        }), style = VortXTheme.type.body)
        if (failed) Text(stringResource(R.string.live_lock_failed), style = VortXTheme.type.body,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive })
        if (allowed && secure) LockAction(tv, stringResource(R.string.live_lock_confirm), enabled = challenge == null) {
            if (challenge != null || !eligible() || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return@LockAction
            failed = false
            try {
                val intent = credential.createConfirmDeviceCredentialIntent(title, purpose)
                if (intent == null) failed = true else {
                    challenge = LiveLockChallenge(owner, source, route, ::eligible, SystemClock::elapsedRealtime)
                    launcher.launch(intent)
                }
            } catch (_: Exception) {
                revoke()
                failed = true
            }
        }
    }
}

/** The same check protects the IPTV form and both Live editors, including delayed actions. */
@Composable
internal fun LiveSettingsGate(
    owner: ContinueWatchingOwner, tv: Boolean, modifier: Modifier, current: () -> Boolean, close: () -> Unit,
    sources: Boolean = false, content: @Composable (() -> Boolean) -> Unit,
) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val snapshot = rememberLockSnapshot(owner) ?: return
    if (snapshot.rules.settings || sources && snapshot.rules.protected) {
        LiveCredentialGate(owner, snapshot, null, tv, modifier, current, close, playlistTransaction = sources) { edit ->
            content(edit::current)
        }
    } else {
        val mounted = remember(snapshot) { java.util.concurrent.atomic.AtomicBoolean(true) }
        DisposableEffect(mounted) { onDispose { mounted.set(false) } }
        val live = remember(snapshot) {
            { mounted.get() && current() && app.liveLocks.read(snapshot.slot) === snapshot && mounted.get() }
        }
        content(live)
    }
}

@Composable
internal fun LiveSettingsProtection(
    owner: ContinueWatchingOwner, tv: Boolean, modifier: Modifier, current: () -> Boolean, close: () -> Unit,
) {
    val snapshot = rememberLockSnapshot(owner) ?: return
    LiveCredentialGate(owner, snapshot, null, tv, modifier, current, close) { edit ->
        val scope = rememberCoroutineScope()
        var busy by remember { mutableStateOf(false) }
        var failed by remember { mutableStateOf(false) }
        val enabled = edit.snapshot.rules.settings
        Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).verticalScroll(rememberScrollState())
            .padding(VortXTheme.spacing.edge), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            LockHeader(tv, close)
            Text(stringResource(R.string.live_lock_settings_detail), style = VortXTheme.type.body)
            if (failed) LockError()
            LockAction(tv, stringResource(if (enabled) R.string.live_lock_settings_disable else R.string.live_lock_settings_enable),
                enabled = !busy) {
                if (busy || !edit.current()) return@LockAction
                busy = true
                scope.launch {
                    if (edit.save(settings = !enabled)) close() else { busy = false; failed = true }
                }
            }
        }
    }
}

@Composable
private fun LockError() {
    Text(stringResource(R.string.live_layout_error), style = VortXTheme.type.body,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive })
}

/** Before approval only playlist ordinals are available. Fetch no provider data to populate this screen. */
@Composable
internal fun LiveLockEditor(
    owner: ContinueWatchingOwner, catalogs: List<Catalog>, board: LiveStationBoard, tv: Boolean,
    modifier: Modifier, close: () -> Unit,
) {
    val current = LocalLiveBoardCurrent.current
    val snapshot = rememberLockSnapshot(owner) ?: return
    var source by remember(board) { mutableStateOf<String?>(null) }
    var settings by remember(board) { mutableStateOf(false) }
    val selected = source
    BackHandler(onBack = close)
    when {
        settings -> LiveSettingsProtection(owner, tv, modifier, current) { settings = false }
        selected != null -> LiveCredentialGate(owner, snapshot, selected, tv, modifier, current, { source = null }) { edit ->
            val groups by produceState<List<LiveStationBoard.Rail>?>(null, edit) {
                val result = withContext(Dispatchers.Default) {
                    val rows = catalogs.filter { LiveGuidePolicy.listingBase(it)?.let(::guideDigest) == selected }
                    LiveStationBoard(rows).playlists[selected].orEmpty()
                }
                if (edit.current()) value = result
            }
            groups?.let { LockListing(edit, selected, it, tv, modifier, close) }
        }
        else -> Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).padding(VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            LockHeader(tv, close)
            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp), contentPadding = PaddingValues(6.dp)) {
                item { Text(stringResource(R.string.live_lock_hint), style = VortXTheme.type.body) }
                item {
                    LockAction(tv, stringResource(if (snapshot.rules.settings) R.string.live_lock_settings_on
                        else R.string.live_lock_settings_off)) { if (current()) settings = true }
                }
                itemsIndexed(board.lockSources, key = { _, id -> id }) { index, id ->
                    LockAction(tv, stringResource(R.string.live_lock_playlist, index + 1),
                        selected = id in snapshot.rules.playlists) { if (current()) source = id }
                }
            }
        }
    }
}

@Composable
private fun LockListing(
    edit: LiveEdit, source: String, groups: List<LiveStationBoard.Rail>, tv: Boolean, modifier: Modifier, close: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val original = edit.snapshot.rules.playlists[source] ?: LivePlaylistLocks()
    var draft by remember(edit) { mutableStateOf(original) }
    var group by remember(edit) { mutableStateOf<LiveStationBoard.Rail?>(null) }
    var search by remember(group) { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val selected = group
    val focus = remember { FocusRequester() }
    fun back() { if (selected == null) close() else group = null }
    BackHandler { back() }
    LaunchedEffect(selected) { if (tv) focus.requestFocus() }
    Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).imePadding()
        .padding(horizontal = VortXTheme.spacing.edge, vertical = 8.dp)) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            LockAction(tv, stringResource(if (selected == null) R.string.live_layout_cancel else R.string.live_layout_groups),
                Modifier.focusRequester(focus), action = ::back)
            LockAction(tv, stringResource(R.string.live_layout_save), selected = original != draft,
                enabled = !busy && original != draft) {
                if (busy || !edit.current()) return@LockAction
                val captured = draft
                busy = true
                scope.launch {
                    if (edit.save(playlist = captured)) close() else { busy = false; failed = true }
                }
            }
            if (!draft.empty) LockAction(tv, stringResource(R.string.live_lock_clear), enabled = !busy) {
                draft = LivePlaylistLocks()
            }
        }
        if (failed) LockError()
        LazyColumn(contentPadding = PaddingValues(6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                Text(selected?.title ?: stringResource(R.string.live_locks), style = VortXTheme.type.sectionTitle)
                Text(stringResource(R.string.live_lock_scope), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
                if (groups.any { it.incomplete }) Text(stringResource(R.string.live_lock_partial), style = VortXTheme.type.body)
            }
            if (groups.isEmpty()) item { Text(stringResource(R.string.live_lock_missing), style = VortXTheme.type.body) }
            else item {
                OutlinedTextField(value = search, onValueChange = { search = it }, singleLine = true,
                    label = { Text(stringResource(if (selected == null) R.string.live_layout_find_group
                        else R.string.live_layout_find_channel)) }, modifier = Modifier.fillMaxWidth())
            }
            if (selected == null) {
                itemsIndexed(groups.filter { it.title.contains(search.trim(), true) }, key = { _, row -> row.id }) { _, row ->
                    LockRow(row.title, tv, row.id in draft.groups, !busy, {
                        if (edit.current()) draft = draft.toggleGroup(row)
                    }) {
                        LockAction(tv, stringResource(R.string.live_layout_channels, row.items.size),
                            description = stringResource(R.string.live_layout_in_group, row.title)) { group = row }
                    }
                }
            } else {
                itemsIndexed(selected.items.filter { it.item.name.contains(search.trim(), true) },
                    key = { _, item -> item.channel.stationKey }) { _, item ->
                    LockRow(item.item.name, tv, draft.locked(item.channel), !busy, {
                        if (edit.current()) draft = draft.toggleChannel(item.channel)
                    })
                }
            }
        }
    }
}

@Composable
private fun LockRow(
    title: String, tv: Boolean, locked: Boolean, enabled: Boolean, toggle: () -> Unit, extra: @Composable () -> Unit = {},
) {
    Column(Modifier.fillMaxWidth().background(VortXTheme.colors.control, VortXShapes.card).padding(10.dp)) {
        Text(title, style = VortXTheme.type.cardTitle)
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(5.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            val label = stringResource(if (locked) R.string.live_lock_remove else R.string.live_lock_add)
            LockAction(tv, label, selected = locked, enabled = enabled,
                description = stringResource(R.string.live_layout_toggle, label, title), action = toggle)
            extra()
        }
    }
}
