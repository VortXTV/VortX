package com.vortx.android.ui.library

import android.widget.Toast
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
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
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.isDownloadedPlaybackAdmissionCurrent
import com.vortx.android.downloads.openOfflinePlayback
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.PrivatePlaybackAction
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun OfflineButton(
    label: String, tv: Boolean, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected = false, onClick = onClick, modifier = modifier, enabled = enabled)
    else Chip(label, selected = false, onClick = onClick, modifier = modifier, enabled = enabled)
}

private val quality = Regex("(?:[1-9][0-9]{0,4} × [1-9][0-9]{0,4}|[0-9]{3,4}p|[248]K|(?:Full )?HD|UHD)", RegexOption.IGNORE_CASE)

/** Confirm the displayed row, even when approached through Manage downloads. */
@Composable
internal fun OfflineDeleteAction(
    row: DownloadRecord, title: String, tv: Boolean, enabled: Boolean = true,
    current: () -> Boolean = { true }, onBusy: (Boolean) -> Unit = {},
) {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val token = PlaybackOwnerEpoch.capture()
    var asking by remember(token) { mutableStateOf<DownloadRecord?>(null) }
    var busy by remember(row, token) { mutableStateOf(false) }
    val label = stringResource(R.string.offline_delete)
    OfflineButton(label, tv, Modifier.semantics { contentDescription = "$label, $title" }, enabled && !busy) {
        if (enabled && !busy && current()) asking = row
    }
    if (asking !== row) return
    val cancel = remember { FocusRequester() }
    fun remove() {
        if (asking !== row || !enabled || busy) return
        asking = null
        if (!current()) return
        val selection = captureDownloadedSelection(token) ?: return
        busy = true
        onBusy(true)
        scope.launch {
            val removed = try {
                val policy = readyDownloadsAccess(context)
                // The native policy read stays outside the file gate. Inside, only check the
                // captured profile epoch and access instance and the record's local grant.
                isActive && current() && policy?.isCurrent() == true && selection.isCurrent() &&
                    withContext(Dispatchers.IO) {
                        DownloadStore.removeOffline(row) { isActive && selection.isCurrent() }
                    }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { false }
            finally { busy = false; onBusy(false) }
            if (!removed && current()) Toast.makeText(context, R.string.offline_delete_failed, Toast.LENGTH_SHORT).show()
        }
    }
    AlertDialog(
        onDismissRequest = { asking = null },
        title = { Text(stringResource(R.string.offline_delete_title)) },
        text = { Text(stringResource(R.string.offline_delete_detail, title)) },
        confirmButton = { OfflineButton(label, tv, onClick = ::remove) },
        dismissButton = {
            OfflineButton(stringResource(R.string.offline_cancel), tv, Modifier.focusRequester(cancel)) { asking = null }
            LaunchedEffect(Unit) { cancel.requestFocus() }
        },
    )
}

/** The ready shelf contains only validated copies. Open and delete recheck the viewer and exact index row. */
@Composable
internal fun OfflineHome(
    planner: OfflinePlanner, tv: Boolean, current: () -> Boolean, onPlay: (Playable) -> Unit,
    privatePlay: (DownloadRecord) -> Unit, manage: (() -> Unit)?, modifier: Modifier = Modifier,
) {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val token = PlaybackOwnerEpoch.capture()
    val storage = planner.inventory
    val plan = planner.plan
    val rows = remember(plan.groups) { plan.groups.flatMap { it.records } }
    var working by remember(token) { mutableStateOf(false) }
    var notice by remember(token) { mutableStateOf<Int?>(null) }
    fun playOffline(row: DownloadRecord) {
        if (working || !current() || storage?.sizes?.containsKey(row) != true) return
        val selection = captureDownloadedSelection(token) ?: return
        working = true
        notice = null
        scope.launch {
            try {
                val access = readyDownloadsAccess(context)
                fun allowed() = isActive && selection.isCurrent() && access?.isCurrent() == true && current()
                if (!allowed() || DownloadStore.record(row.id) !== row) {
                    notice = R.string.offline_unavailable
                    return@launch
                }
                val file = openOfflinePlayback(context, row, selection)
                if (file != null && allowed() && isDownloadedPlaybackAdmissionCurrent(file)) onPlay(file)
                else notice = R.string.offline_unavailable
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { notice = R.string.offline_unavailable }
            finally { working = false }
        }
    }

    val colors = VortXTheme.colors
    val style = VortXTheme.type.label.copy(color = colors.textSecondary)
    val spacing = VortXTheme.spacing
    val status = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
    LazyColumn(
        modifier = modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = spacing.sm),
        verticalArrangement = Arrangement.spacedBy(spacing.sm),
    ) {
        item(key = "offline-storage") {
            Column(verticalArrangement = Arrangement.spacedBy(spacing.xs)) {
                if (storage != null) {
                    Text(stringResource(R.string.offline_storage, storage.sizes.size, DownloadStore.formatBytes(storage.bytes)),
                        style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                    Text(storage.free?.let { stringResource(R.string.offline_available, DownloadStore.formatBytes(it)) }
                        ?: stringResource(R.string.offline_capacity_unknown), style = style)
                }
                Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp),
                    horizontalArrangement = Arrangement.spacedBy(spacing.sm)) {
                    if (manage != null) OfflineButton(stringResource(R.string.offline_manage), tv, enabled = !working, onClick = manage)
                    if (!planner.failed) OfflineButton(stringResource(R.string.offline_refresh), tv, enabled = !working) {
                        notice = null
                        planner.retry()
                    }
                }
                if (planner.checking || working) LinearProgressIndicator(Modifier.fillMaxWidth())
                notice?.let { Text(stringResource(it), modifier = status, style = style) }
                OfflineControls(planner, tv)
                if (storage != null && rows.isEmpty()) Text(
                    stringResource(if (storage.sizes.isEmpty()) R.string.offline_empty else R.string.offline_filtered),
                    style = style, modifier = status)
            }
        }
        items(rows, key = { it.id }) { record ->
            val size = storage?.sizes?.get(record) ?: return@items
            val title = if (OfflineSource.safeName(record.name)) record.displayTitle
                else stringResource(R.string.offline_fallback)
            SurfaceCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(spacing.md), verticalArrangement = Arrangement.spacedBy(spacing.xs)) {
                    Text(title, style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                    val dimensions = record.qualityText?.takeIf(quality::matches)
                    Text(listOfNotNull(DownloadStore.formatBytes(size), dimensions).joinToString("  ·  "), style = style)
                    OfflineTimeLabel(record, plan)
                    Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp),
                        horizontalArrangement = Arrangement.spacedBy(spacing.sm)) {
                        val play = stringResource(R.string.offline_play)
                        OfflineButton(play, tv, Modifier.semantics { contentDescription = "$play, $title" }, !working) {
                            playOffline(record)
                        }
                        if (record.serverOriginal == null) PrivatePlaybackAction(tv, !working) { privatePlay(record) }
                        OfflineDeleteAction(record, title, tv, !working, current) { working = it }
                    }
                }
            }
        }
    }
}
