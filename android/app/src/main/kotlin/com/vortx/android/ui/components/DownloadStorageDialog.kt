package com.vortx.android.ui.components

import android.app.Activity
import android.content.Context
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DiskAction
import com.vortx.android.downloads.DiskState
import com.vortx.android.downloads.DownloadExport
import com.vortx.android.downloads.DownloadFolder
import com.vortx.android.downloads.DownloadFootprint
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadStorage
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadedSelection
import com.vortx.android.downloads.OfflineOwner
import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.RemovedDownload
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun DownloadStorageButton(tv: Boolean, size: String? = null) {
    val wide = LocalConfiguration.current.screenWidthDp >= 480
    val label = stringResource(if (wide && !tv) R.string.disk_storage else R.string.disk_short)
    StorageEntry(tv, null, if (wide && size != null) "$label · $size" else label)
}

@Composable
internal fun DownloadRemovalButton(record: DownloadRecord, tv: Boolean) {
    when (record.state) {
        DownloadState.DOWNLOADING -> Unit // The adjacent Pause action retains the partial.
        DownloadState.QUEUED -> RecordAction(tv, stringResource(R.string.disk_pause)) {
            if (DownloadStore.record(record.id) === record) DownloadManager.pause(record.id)
        }
        else -> StorageEntry(tv, record, stringResource(R.string.disk_remove))
    }
}

@Composable
private fun StorageEntry(tv: Boolean, initial: DownloadRecord?, label: String) {
    val token = PlaybackOwnerEpoch.capture()
    val boundary = MediaServerRepository.configurationBoundary.value
    var visit by remember(token, boundary, initial) { mutableStateOf<DownloadedSelection?>(null) }
    val open = {
        if (visit == null && token != null && (initial == null || DownloadStore.record(initial.id) === initial))
            visit = captureDownloadedSelection(token)
    }
    if (tv) TvFilterChip(label, false, open) else Chip(label, false, open)
    visit?.let { selection ->
        key(selection) {
            StorageReview(tv, selection, initial) { visit = null }
        }
    }
}

private class StorageAccess(
    val current: () -> Boolean, val approved: () -> Boolean, val admit: (() -> Boolean) -> Boolean,
)

/** Bind both the picker return and the final index transaction to the original adult viewer.
 * The native/account check is outside the index lock. Only state checks run inside that lock. */
private suspend fun storageAccess(context: Context, selection: DownloadedSelection): StorageAccess? {
    if (!selection.isCurrent()) return null
    val app = context.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val roster = profiles.pickerRoster.value ?: return null
    val boundary = MediaServerRepository.configurationBoundary.value
    val policy = readyDownloadsAccess(context) ?: return null
    val mount = app.captureWatchNextMount(selection.ownerToken) ?: return null
    fun current() = selection.isCurrent() && profiles.pickerRoster.value === roster &&
        !profiles.selectionPending && profiles.active?.isKids == false && mount.owner.profileId == selection.owner.profileId &&
        boundary == MediaServerRepository.configurationBoundary.value
    fun approved() = current() && policy.isCurrent() && mount.admit { current() }
    return StorageAccess(::current, ::approved, mount.admit).takeIf { approved() }
}

/** The ready shelf has already asked for confirmation. Use the same viewer and bin as Manage storage. */
internal suspend fun removeOfflineCopy(
    context: Context, selection: DownloadedSelection, row: DownloadRecord, current: () -> Boolean,
): Boolean {
    val owner = storageAccess(context, selection) ?: return false
    if (!current() || row.state != DownloadState.COMPLETED || DownloadStore.record(row.id) !== row ||
        !DownloadManager.storageOwnerCurrent(row)) return false
    val item = DownloadStorage.review(DownloadStore.downloadsDirectory(), row)
    return item.canRemove && owner.approved() && DownloadManager.changeStorage(item, DiskAction.REMOVE, owner.admit) {
        current() && owner.current()
    }
}

private data class Inventory(val entries: List<DownloadFootprint>, val free: Long) {
    val bytes = entries.fold(0L) { sum, item -> sum + item.bytes.coerceAtMost(Long.MAX_VALUE - sum) }
}

private enum class Request(val title: Int, val notice: Int, val action: DiskAction? = null) {
    REMOVE(R.string.disk_remove, R.string.disk_remove_note, DiskAction.REMOVE),
    UNDO(R.string.disk_undo, R.string.disk_undo_note, DiskAction.UNDO),
    PURGE(R.string.disk_erase, R.string.disk_erase_note, DiskAction.PURGE),
    COPY(R.string.disk_copy, R.string.disk_copy_note),
    MOVE(R.string.disk_move, R.string.disk_move_note),
}

private class Choice(val entry: DownloadFootprint, val request: Request)

@Composable
private fun StorageReview(tv: Boolean, selection: DownloadedSelection, initial: DownloadRecord?, close: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var access by remember { mutableStateOf<StorageAccess?>(null) }
    var inventory by remember { mutableStateOf<Inventory?>(null) }
    var failure by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    var choose by remember { mutableStateOf<Choice?>(null) }
    var picker by remember { mutableStateOf<Choice?>(null) }
    var work by remember { mutableStateOf<Job?>(null) }
    var progress by remember { mutableIntStateOf(0) }
    var refresh by remember { mutableIntStateOf(0) }
    val pickerAvailable = remember { DownloadFolder.available(context) }
    fun dismiss() {
        work?.cancel()
        close()
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE && work != null) dismiss()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); work?.cancel() }
    }
    LaunchedEffect(selection) {
        val owner = withContext(Dispatchers.IO) { storageAccess(context, selection) }
        if (owner == null) { failure = true; return@LaunchedEffect }
        var grant = withContext(Dispatchers.IO) { OfflineOwner.currentKey() }
        access = owner
        while (isActive && withContext(Dispatchers.IO) { owner.approved() }) {
            delay(750)
            val opened = withContext(Dispatchers.IO) { OfflineOwner.currentKey() }
            if (opened == grant) continue
            // The last player copy can be in the bin when a cold start reopens its local grant.
            if (grant != null) break
            grant = opened
            refresh++
        }
        dismiss()
    }
    LaunchedEffect(access, refresh) {
        val owner = access ?: return@LaunchedEffect
        failure = false
        inventory = null
        val loaded = withContext(Dispatchers.IO) {
            runCatching {
                check(owner.approved())
                val directory = DownloadStore.downloadsDirectory()
                val active = DownloadStore.records.value
                val removed = DownloadStore.removed.value
                val entries = buildList {
                    fun inspect(row: DownloadRecord, inBin: RemovedDownload?) {
                        check(isActive && owner.current())
                        if ((initial == null || row === initial) && DownloadManager.storageOwnerCurrent(row))
                            add(inBin?.review(directory) ?: DownloadStorage.review(directory, row))
                    }
                    removed.forEach { inspect(it.row, it) }
                    active.forEach { inspect(it, null) }
                }
                check(owner.approved())
                Inventory(entries.distinctBy { it.row.id }, directory.usableSpace)
            }.getOrNull()
        }
        if (!owner.current()) return@LaunchedEffect dismiss()
        if (initial != null) {
            val item = loaded?.entries?.singleOrNull()
            if (item?.canRemove == true && !item.removed) choose = Choice(item, Request.REMOVE) else failure = true
        }
        inventory = loaded
        if (loaded == null) failure = true
    }

    fun run(choice: Choice, folder: Uri? = null) {
        val owner = access ?: return
        if (work != null || !owner.current()) return
        val item = choice.entry
        val request = choice.request
        notice = null
        progress = 0
        work = scope.launch {
            try {
                notice = withContext(Dispatchers.IO) {
                    fun active() = isActive && owner.current() && DownloadManager.storageBindingCurrent(item.row)
                    fun approved() = active() && owner.approved() && DownloadManager.storageOwnerCurrent(item.row)
                    fun change(action: DiskAction) = approved() &&
                        DownloadManager.changeStorage(item, action, owner.admit, ::active)
                    val action = request.action
                    if (action != null) {
                        check(change(action))
                        context.getString(when (action) {
                            DiskAction.REMOVE -> R.string.disk_removed
                            DiskAction.UNDO -> if (item.stamp == null) R.string.disk_restored_entry else R.string.disk_restored
                            DiskAction.PURGE -> R.string.disk_erased
                        })
                    } else {
                        val result = DownloadFolder.export(context, checkNotNull(folder), item, ::active, ::approved,
                            move = if (request == Request.MOVE) ({ change(DiskAction.REMOVE) }) else null,
                            progress = { progress = it })
                        context.getString(when {
                            result.moved -> R.string.disk_moved
                            request == Request.MOVE -> R.string.disk_kept
                            else -> R.string.disk_copied
                        }, result.name)
                    }
                }
                if (initial != null) close()
            } catch (_: CancellationException) {
                notice = context.getString(R.string.disk_cancelled)
            } catch (_: DownloadExport.NoSpace) {
                notice = context.getString(R.string.disk_space, DownloadStore.formatBytes(DownloadExport.MARGIN))
            } catch (_: Exception) {
                notice = context.getString(if (folder == null) R.string.disk_changed else R.string.disk_failed)
            } finally {
                work = null
                choose = null
                if (initial == null) refresh++
            }
        }
    }

    picker?.let { request ->
        key(request) {
            val launcher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
                if (picker !== request) return@rememberLauncherForActivityResult
                picker = null
                val uri = result.data?.data?.takeIf { result.resultCode == Activity.RESULT_OK && result.data?.clipData == null }
                if (uri != null && access?.current?.invoke() == true) run(request, uri)
                else notice = context.getString(R.string.disk_cancelled)
            }
            LaunchedEffect(request) {
                try {
                    if (access?.current?.invoke() != true || lifecycle.currentState != Lifecycle.State.RESUMED) dismiss()
                    else launcher.launch(DownloadFolder.intent().requireDocumentPicker(context))
                } catch (_: Exception) {
                    picker = null
                    notice = context.getString(R.string.disk_picker_missing)
                }
            }
        }
    }

    val selected = choose
    val busy = work != null
    fun back() {
        when {
            busy -> work?.cancel()
            selected != null && initial == null -> { choose = null; picker = null }
            else -> dismiss()
        }
    }
    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false,
        securePolicy = SecureFlagPolicy.SecureOn)) {
        Surface(modifier = Modifier.safeDrawingPadding().widthIn(max = 680.dp).fillMaxWidth().padding(12.dp),
            shape = VortXShapes.card, color = VortXTheme.colors.canvas, contentColor = VortXTheme.colors.textPrimary) {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                key(selected, busy) { RecordHeading(tv, stringResource(selected?.request?.title ?: R.string.disk_storage), ::back) }
                if (busy) {
                    if (selected?.request?.action == null) {
                        RecordNotice(stringResource(if (progress < 50) R.string.disk_copy_progress else R.string.disk_verify_progress))
                        LinearProgressIndicator(progress = { progress / 100f }, modifier = Modifier.fillMaxWidth())
                    } else LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    RecordAction(tv, stringResource(R.string.disk_cancel), click = ::back)
                } else if (selected != null) {
                    Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        FileDetails(selected.entry)
                        val detail = if (selected.request == Request.UNDO && selected.entry.stamp == null)
                            R.string.disk_restore_entry_note else selected.request.notice
                        Text(stringResource(detail), style = VortXTheme.type.body)
                        notice?.let { RecordNotice(it) }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            RecordAction(tv, stringResource(R.string.disk_cancel), click = ::back)
                            RecordAction(tv, stringResource(if (selected.request.action == null) R.string.disk_choose
                                else selected.request.title), enabled = picker == null) {
                                if (selected.request.action == null) picker = selected else run(selected)
                            }
                        }
                    }
                } else {
                    notice?.let { RecordNotice(it) }
                    val rows = inventory
                    when {
                        failure -> RecordNotice(stringResource(R.string.disk_changed))
                        rows == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
                        initial == null -> FileList(rows, tv, pickerAvailable, refresh = { refresh++ }) { choice ->
                            notice = null
                            choose = choice
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun FileList(inventory: Inventory, tv: Boolean, picker: Boolean, refresh: () -> Unit, choose: (Choice) -> Unit) {
    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Text(stringResource(R.string.disk_total, DownloadStore.formatBytes(inventory.bytes),
                DownloadStore.formatBytes(inventory.free)), style = VortXTheme.type.cardTitle)
            Text(stringResource(R.string.disk_bin_note), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
            if (!picker) Text(stringResource(R.string.disk_picker_missing), style = VortXTheme.type.label)
            RecordAction(tv, stringResource(R.string.disk_refresh), click = refresh)
            if (inventory.entries.isEmpty()) Text(stringResource(R.string.disk_empty), style = VortXTheme.type.body)
        }
        items(inventory.entries, key = { it.row.id }) { entry ->
            var focused by remember { mutableStateOf(false) }
            val focusable = if (entry.canRemove) Modifier else Modifier
                .onFocusChanged { focused = it.isFocused }.focusable()
            val border = if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.card) else Modifier
            Column(Modifier.fillMaxWidth().background(VortXTheme.colors.control, VortXShapes.card)
                .then(border).then(focusable).padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (entry.removed) Text(stringResource(R.string.disk_bin), style = VortXTheme.type.label)
                FileDetails(entry)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    val title = storageTitle(entry)
                    @Composable fun action(request: Request) {
                        val label = stringResource(request.title)
                        RecordAction(tv, label, modifier = Modifier.semantics { contentDescription = "$label, $title" }) {
                            choose(Choice(entry, request))
                        }
                    }
                    when {
                        !entry.canRemove -> Text(stringResource(if (entry.state == DiskState.UNAVAILABLE)
                            R.string.disk_unavailable else R.string.disk_stop), style = VortXTheme.type.label)
                        entry.removed -> {
                            if (entry.state != DiskState.MISSING ||
                                DownloadStore.removed.value.any { it.row === entry.row && it.witness == entry.witness })
                                action(Request.UNDO)
                            action(Request.PURGE)
                        }
                        else -> {
                            if (entry.canExport && picker) {
                                action(Request.COPY)
                                action(Request.MOVE)
                            }
                            action(Request.REMOVE)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun storageTitle(entry: DownloadFootprint): String {
    val title = entry.row.displayTitle
    val safe = OfflineSource.safeName(title)
    return if (safe) title else stringResource(R.string.disk_video)
}

@Composable
private fun FileDetails(entry: DownloadFootprint) {
    Text(storageTitle(entry), style = VortXTheme.type.cardTitle, modifier = Modifier.semantics { heading() })
    val status = stringResource(when (entry.state) {
        DiskState.COMPLETE -> R.string.disk_complete
        DiskState.PARTIAL -> R.string.disk_partial
        DiskState.MISSING -> R.string.disk_missing
        DiskState.PENDING -> R.string.disk_pending
        DiskState.UNAVAILABLE -> R.string.disk_unavailable
    })
    val measured = if (entry.state == DiskState.UNAVAILABLE) null
        else stringResource(R.string.disk_measured, DownloadStore.formatBytes(entry.bytes))
    val estimate = entry.estimated?.let { stringResource(R.string.disk_estimate, DownloadStore.formatBytes(it)) }
        ?: stringResource(R.string.disk_unknown)
    Text(listOfNotNull(status, measured, estimate).joinToString(" · "), style = VortXTheme.type.label,
        color = VortXTheme.colors.textSecondary)
}
