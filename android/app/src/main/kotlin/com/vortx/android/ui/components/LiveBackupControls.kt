package com.vortx.android.ui.components

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveBackupChoice
import com.vortx.android.iptv.LiveBackupIndex
import com.vortx.android.iptv.LiveBackupLinks
import com.vortx.android.iptv.LiveBackupMenu
import com.vortx.android.iptv.LiveChannelVisit
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.findBackups
import com.vortx.android.iptv.isGuideChannel
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A picker or profile-policy change retires the old permission even if the same ID returns. */
internal fun liveBackupAccess(
    owner: ContinueWatchingOwner, profiles: ProfileStore?, token: Any? = profiles?.preparedPlaybackAccess,
): () -> Boolean = {
    profiles != null && token != null && profiles.preparedPlaybackAccess === token && profiles.active?.let {
        !it.isKids && it.id == owner.profileId
    } == true
}

@Composable
internal fun rememberLiveBackupAccess(owner: ContinueWatchingOwner, profiles: ProfileStore? = ProfileStore.sharedOrNull()): (() -> Boolean)? {
    profiles ?: return null
    val token by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    return remember(token, owner, profiles) { liveBackupAccess(owner, profiles, token) }.takeIf { it() }
}

private suspend fun <T> readBackupChoices(action: suspend () -> T): T? = try {
    withContext(Dispatchers.Default) { action() }
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    null
}

@Composable
internal fun LiveBackupEditor(
    vm: LiveViewModel, rows: UiState.Success<List<Catalog>>, board: LiveStationBoard, live: LiveTVPreferences,
    expected: LiveTVPreferences.State, publisher: ContinueWatchingOwner, access: () -> Boolean,
    tv: Boolean, modifier: Modifier, close: () -> Unit,
) {
    val boardCurrent = LocalLiveBoardCurrent.current
    val scope = rememberCoroutineScope()
    var index by remember(board) { mutableStateOf<LiveBackupIndex?>(null) }
    var saved by remember(board) { mutableStateOf<LiveBackupLinks?>(null) }
    var draft by remember(board) { mutableStateOf<LiveBackupLinks?>(null) }
    var busy by remember { mutableStateOf(true) }
    var failed by remember { mutableStateOf(false) }
    var closed by remember { mutableStateOf(false) }
    fun valid() = !closed && access() && boardCurrent() && live.backupsCurrent(expected, publisher)
    fun cancel() {
        closed = true
        close()
    }
    BackHandler {
        if (!busy && draft != null) {
            draft = null
            saved = null
            failed = false
        } else cancel()
    }
    LaunchedEffect(board) {
        index = readBackupChoices { vm.backupIndex(board, rows, publisher) { isActive && valid() } }
        failed = index == null
        busy = false
    }
    val list = index
    val links = draft
    val main = links?.let { list?.get(it.primary) }
    val choices = remember(list, main) {
        if (main == null) list?.choices.orEmpty() else {
            // Keep previously linked stations easy to find. Do not move a focused row on each tap.
            val active = saved?.stations.orEmpty()
            val (linked, others) = list?.choices.orEmpty().filterNot { it.key == main.key }.partition { it.key in active }
            linked + others
        }
    }
    key(main?.key) {
        LiveBackupPanel(choices, main, links, tv, playing = false, busy = busy, failed = failed,
            modifier = modifier, close = ::cancel, clear = { draft = main?.let { LiveBackupLinks(it.key) } },
            save = save@{
                if (busy || links == null || !valid()) return@save
                if (links == saved) return@save cancel()
                busy = true
                failed = false
                scope.launch {
                    val ok = readBackupChoices {
                        val fresh = vm.backupIndex(board, rows, publisher) { isActive && valid() }
                            ?: return@readBackupChoices false
                        // A missing backup can still be unlinked, but cannot be newly selected.
                        if (fresh.get(links.primary) == null || links.stations.any {
                                it !in saved?.stations.orEmpty() && fresh.get(it) == null
                            }) return@readBackupChoices false
                        live.saveBackups(expected, publisher, links) { isActive && valid() }
                    }
                    busy = false
                    if (ok == true) cancel() else failed = true
                }
            }, pick = pick@{ choice ->
                if (busy || !valid()) return@pick
                if (links != null) {
                    draft = links.toggle(choice.key)
                } else {
                    busy = true
                    scope.launch {
                        saved = readBackupChoices {
                            live.backups(expected, publisher, choice.key) { isActive && valid() }
                        }
                        failed = saved == null
                        draft = saved
                        busy = false
                    }
                }
            })
    }
}

@Composable
internal fun rememberLiveBackupMenu(
    visit: LiveChannelVisit?, detail: MetaItem?, playable: Playable?, profiles: ProfileStore?,
    onRoute: (Long) -> Boolean, open: (LiveChannelVisit) -> Unit,
): LiveBackupMenu? {
    if (visit?.backupAccess == null || detail == null || !onRoute(visit.generation) || visit.selectionFor(visit.generation, detail) == null ||
        (playable != null && !playable.isGuideChannel(visit.item, visit.owner))) return null
    val board by visit.vm.state.collectAsStateWithLifecycle()
    val owner by visit.vm.boardOwner.collectAsStateWithLifecycle()
    if (board !== visit.board || owner != visit.owner) return null
    val access = rememberLiveBackupAccess(visit.owner, profiles) ?: return null
    val live = rememberLiveTVPreferences(visit.owner)
    val memory = live.state.collectAsStateWithLifecycle().value
    val original = remember(visit) { memory }
    val latestRoute by rememberUpdatedState(onRoute)
    val latestOpen by rememberUpdatedState(open)
    fun current() = access() && latestRoute(visit.generation) && live.backupsCurrent(original, visit.owner) && visit.current()
    if (!live.backupsCurrent(original, visit.owner)) return null
    var menu by remember(visit, access) { mutableStateOf<LiveBackupMenu?>(null) }
    LaunchedEffect(visit, access) {
        menu = readBackupChoices {
            val links = live.backups(original, visit.owner, visit.backupPrimary) { isActive && current() }
                ?.takeIf { it.stations.isNotEmpty() } ?: return@readBackupChoices null
            val stations = live.stationBoard(visit.board.data, original, visit.owner, visit.vm.searchProjection) { isActive && current() }
                ?: return@readBackupChoices null
            val available = LiveBackupMenu(visit, stations, links, ::current) { next ->
                if (current() && next.current()) latestOpen(next)
            }
            available.takeIf { isActive && it.available() != null }
        }
    }
    return menu
}

/** A dialog's coroutine is cancelled on Back. Check the original screen and player again on Main
 * after resolving the exact local installation, before closing any currently playing stream. */
@Composable
internal fun rememberLiveBackupAction(
    menu: LiveBackupMenu?, tv: Boolean, canSwitch: () -> Boolean, exit: () -> Unit, mount: Any? = null,
): (() -> Unit)? {
    if (menu == null) return null
    val lifecycle = LocalLifecycleOwner.current
    var shown by remember(menu, mount) { mutableStateOf(false) }
    val canAct by rememberUpdatedState(canSwitch)
    val leave by rememberUpdatedState(exit)
    fun eligible() = lifecycle.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && canAct() && menu.current()
    if (shown) key(menu, mount) {
        val close = { shown = false }
        Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
            val scope = rememberCoroutineScope()
            var busy by remember { mutableStateOf(true) }
            var options by remember { mutableStateOf<LiveBackupMenu.Options?>(null) }
            LaunchedEffect(menu) {
                options = readBackupChoices { menu.available() }?.takeIf { shown && eligible() }
                busy = false
            }
            LiveBackupPanel(options?.choices.orEmpty(), options?.primary, menu.links, tv, playing = true,
                busy = busy, failed = !busy && options == null,
                modifier = Modifier.widthIn(max = 680.dp).safeDrawingPadding().playerSheetBackKeys(menu, close),
                close = close, save = {},
                pick = pick@{ choice ->
                    if (busy || !shown) return@pick
                    if (!eligible()) {
                        options = null
                        return@pick
                    }
                    busy = true
                    scope.launch {
                        val next = readBackupChoices {
                            menu.visit.vm.selectBackup(menu.visit, menu.board, menu.links, choice.key) {
                                isActive && shown && menu.current()
                            }
                        }
                        busy = false
                        if (next != null && shown && eligible() && next.current()) {
                            close()
                            leave()
                            menu.open(next)
                        } else options = null
                    }
                })
        }
    }
    return { if (eligible()) shown = true }
}

@Composable
internal fun LiveBackupButton(
    menu: LiveBackupMenu?, tv: Boolean, canSwitch: () -> Boolean, exit: () -> Unit, modifier: Modifier = Modifier,
) {
    val show = rememberLiveBackupAction(menu, tv, canSwitch, exit) ?: return
    BackupControl(tv, stringResource(R.string.live_backups), modifier, click = show)
}

@Composable
private fun BackupControl(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false, enabled: Boolean = true,
    click: () -> Unit,
) {
    val control = modifier.heightIn(min = 48.dp)
    if (tv) TvFilterChip(label, selected, click, control, enabled = enabled, dialog = true)
    else Chip(label, selected, click, control, enabled = enabled, dialog = true)
}

@Composable
internal fun LiveBackupPanel(
    choices: List<LiveBackupChoice>, primary: LiveBackupChoice?, links: LiveBackupLinks?, tv: Boolean,
    playing: Boolean, busy: Boolean, failed: Boolean, modifier: Modifier = Modifier,
    close: () -> Unit, save: () -> Unit, clear: (() -> Unit)? = null, pick: (LiveBackupChoice) -> Unit,
) {
    val colors = VortXTheme.colors
    val first = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val focus = LocalFocusManager.current
    val editing = !playing && primary != null
    var search by remember { mutableStateOf("") }
    val shown = remember(choices, search) { choices.findBackups(search) }
    LaunchedEffect(Unit) { if (tv) first.requestFocus() }
    Column(modifier.fillMaxSize().background(colors.canvas).imePadding()
        .padding(horizontal = VortXTheme.spacing.edge, vertical = 8.dp)) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            BackupControl(tv, stringResource(if (playing) R.string.live_backup_close else R.string.live_layout_cancel),
                Modifier.focusRequester(first), click = close)
            if (editing) {
                BackupControl(tv, stringResource(R.string.live_layout_save), selected = true, enabled = !busy, click = save)
                if (clear != null && !links?.stations.isNullOrEmpty()) {
                    BackupControl(tv, stringResource(R.string.live_backup_clear), enabled = !busy, click = clear)
                }
            }
        }
        if (busy || failed) Text(stringResource(if (busy) R.string.live_backup_loading else R.string.live_backup_error),
            style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        LazyColumn(contentPadding = PaddingValues(6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item(key = "title") {
                Text(if (primary != null) stringResource(R.string.live_backup_edit, guideStationText(primary.listing.channel))
                    else stringResource(if (playing) R.string.live_backups else R.string.live_backup_choose),
                    style = VortXTheme.type.sectionTitle,
                    modifier = Modifier.semantics { heading() })
                if (primary != null) Text(location(primary), style = VortXTheme.type.label.copy(color = colors.textSecondary))
                Text(stringResource(when {
                    playing -> R.string.live_backup_live_only
                    editing -> R.string.live_backup_hint
                    else -> R.string.live_backup_explain
                }), style = VortXTheme.type.body)
            }
            if (!playing || choices.size > 6) item(key = "filter") {
                OutlinedTextField(value = search, onValueChange = { search = it }, singleLine = true,
                    label = { Text(stringResource(R.string.live_backup_search)) }, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = {
                        keyboard?.hide()
                        if (!focus.moveFocus(FocusDirection.Down)) first.requestFocus()
                    }))
            }
            if (shown.isEmpty() && !busy && !failed) item(key = "empty") {
                Text(stringResource(if (search.isBlank()) R.string.live_backup_missing else R.string.live_layout_empty),
                    style = VortXTheme.type.body)
            }
            items(shown, key = { it.key }) { choice ->
                var focused by remember { mutableStateOf(false) }
                val linked = editing && choice.key in links?.stations.orEmpty()
                val action = when {
                    playing && primary?.key == choice.key -> R.string.live_backup_primary
                    playing -> R.string.live_backup_sources
                    linked -> R.string.live_backup_unlink
                    editing -> R.string.live_backup_link
                    else -> null
                }
                val state = if (linked) stringResource(R.string.live_backup_linked) else null
                val shape = VortXShapes.card
                Row(Modifier.fillMaxWidth().clip(shape).background(colors.surface1)
                    .border(if (focused) 3.dp else 1.dp, when {
                        focused -> colors.textPrimary
                        linked -> colors.accentBright
                        else -> colors.surface3
                    }, shape)
                    .onFocusChanged { focused = it.isFocused }
                    .semantics { if (state != null) stateDescription = state }
                    .clickable(enabled = !busy, role = Role.Button) { pick(choice) }
                    .heightIn(min = 56.dp).padding(14.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text(guideStationText(choice.listing.channel), style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        Text(location(choice), style = VortXTheme.type.label.copy(color = colors.textSecondary))
                    }
                    if (action != null) Text(stringResource(action), modifier = Modifier.widthIn(max = 148.dp),
                        style = VortXTheme.type.label.copy(color = colors.textPrimary))
                }
            }
        }
    }
}

@Composable
private fun location(choice: LiveBackupChoice) =
    stringResource(R.string.live_backup_location, choice.playlist, choice.group, choice.position)
