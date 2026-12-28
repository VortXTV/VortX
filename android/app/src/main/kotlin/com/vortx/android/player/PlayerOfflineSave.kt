package com.vortx.android.player

import android.os.SystemClock
import android.widget.Toast
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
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
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.OfflineOwner
import com.vortx.android.downloads.OfflineSaveResult
import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.OfflineTransfer
import com.vortx.android.model.Episode
import com.vortx.android.sources.TrackViewer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A confirmed foreground save lives with its exact source, independently of the More sheet. */
@Composable
internal fun rememberPlayerOfflineSave(
    host: State<PlayerSourceSwitchState>, coordinator: PlayerSourceSwitchCoordinator,
    engine: PlayerEngine, frame: PlayerState, episodes: List<Episode>, viewer: TrackViewer?,
    authority: PlayerAuthority?, sheet: PlayerSheetState, eligible: Boolean, ownsPlayer: () -> Boolean,
): SheetOption? {
    val mount = host.value
    if (mount.currentSource == null) return null
    if (!eligible || mount.isSwitching || viewer == null || authority == null ||
        mount.playable.privateSession != null || mount.playable.downloadedPlaybackAdmission != null) return null
    return key(mount.sessionKey, engine, frame.seekLoad, viewer, authority) {
        mountedOfflineSave(mount, host, coordinator, engine, frame, episodes, viewer, authority, sheet, ownsPlayer)
    }
}

@Composable
private fun mountedOfflineSave(
    mount: PlayerSourceSwitchState, host: State<PlayerSourceSwitchState>, coordinator: PlayerSourceSwitchCoordinator,
    engine: PlayerEngine, frame: PlayerState, episodes: List<Episode>, viewer: TrackViewer,
    authority: PlayerAuthority, sheet: PlayerSheetState, ownsPlayer: () -> Boolean,
): SheetOption? {
    val source = mount.currentSource ?: return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsStateWithLifecycle()
    if (!phase.isAtLeast(Lifecycle.State.RESUMED)) return null
    val context = LocalContext.current.applicationContext
    val retained = remember { coordinator.captureSourceWitness(mount.outerSessionId) } ?: return null
    fun current() = retained() && viewer.epoch.isActive && authority.current() &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        host.value.let { !it.isSwitching && it.playable === mount.playable && it.currentSource === source } &&
        engine.state.value.let { it.seekLoad == frame.seekLoad && !it.hasError && !it.hasEnded && it.engineFallbackReason == null }
    val scope = rememberCoroutineScope()
    var running by remember { mutableStateOf<OfflineTransfer?>(null) }
    var notice by remember { mutableStateOf<Int?>(null) }
    var progress by remember { mutableStateOf<OfflineWriteProgress?>(null) }
    DisposableEffect(Unit) {
        onDispose { running?.cancel() }
    }
    if (sheet.value != ControlSheet.MORE || !current()) return null
    val page = sheet.page
    val active = running
    if (active != null) return SheetOption(stringResource(R.string.offline_stop), false,
        detail = offlineWriteLabel(progress, active), dismissOnPick = false, onPick = {
            if (running === active && sheet.page === page) active.cancel()
        })
    val ready = frame.hasPlaybackReceipt()
    val offer = remember(mount, ready, frame.durationMs, frame.startupEvidence, frame.metadata, episodes) {
        OfflineSource.select(mount.playable, source, viewer.profileId, frame, episodes)
    } ?: return null
    var confirm by remember(offer, page) { mutableStateOf(false) }
    fun start() {
        if (!confirm || sheet.page !== page || running != null) return
        confirm = false
        val latest = engine.state.value
        if (!current() || !ownsPlayer() || latest.durationMs != offer.durationMs || !latest.hasPlaybackReceipt() ||
            !mount.playable.providerIsCurrent()) return
        val transfer = OfflineTransfer(offer)
        running = transfer
        progress = null
        notice = null
        scope.launch {
            val result = try {
                withContext(Dispatchers.IO) {
                    if (transfer.cancelled || !current()) return@withContext OfflineSaveResult.CANCELLED
                    val access = OfflineOwner.capture(captionFile(context), authority, viewer.profileId, create = true)
                        ?: return@withContext OfflineSaveResult.FAILED
                    DownloadManager.saveFromPlayer(transfer, access, { isActive && current() }) { bytes, total ->
                        if (isActive && !transfer.cancelled && running === transfer && current() && access.current())
                            progress = offlineWrite(progress, bytes, total, SystemClock.elapsedRealtime())
                    }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { OfflineSaveResult.FAILED }
            finally { if (running === transfer) running = null }
            if (!current()) return@launch
            val message = when (result) {
                OfflineSaveResult.SAVED -> R.string.offline_done
                OfflineSaveResult.SPACE -> R.string.offline_space
                OfflineSaveResult.BUSY -> R.string.offline_busy
                OfflineSaveResult.EXISTS -> R.string.offline_exists
                OfflineSaveResult.CANCELLED -> R.string.offline_cancelled
                OfflineSaveResult.FAILED -> R.string.offline_failed
            }
            notice = message
            Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
        }
    }
    if (confirm) {
        val cancel = remember { FocusRequester() }
        val free by produceState<Long?>(null, offer) {
            value = withContext(Dispatchers.IO) { runCatching {
                DownloadStore.downloadsDirectory().usableSpace.takeIf { it > 0 }
            }.getOrNull() }
        }
        val expected = offer.expectedBytes?.let { stringResource(R.string.offline_expected, DownloadStore.formatBytes(it)) }
            ?: stringResource(R.string.offline_unknown)
        val space = free?.let { stringResource(R.string.offline_available, DownloadStore.formatBytes(it)) }
            ?: stringResource(R.string.offline_capacity_unknown)
        AlertDialog(
            onDismissRequest = { confirm = false },
            title = { Text(stringResource(R.string.offline_save)) },
            text = { Text(stringResource(R.string.offline_confirm, expected, space),
                modifier = Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = { TextButton(onClick = ::start) { Text(stringResource(R.string.offline_save)) } },
            dismissButton = {
                TextButton(onClick = { confirm = false }, modifier = Modifier.focusRequester(cancel)) {
                    Text(stringResource(R.string.offline_cancel))
                }
                LaunchedEffect(Unit) { cancel.requestFocus() }
            },
        )
    }
    return SheetOption(stringResource(R.string.offline_save), false,
        detail = stringResource(notice ?: R.string.offline_offer), dismissOnPick = false,
        onPick = { if (sheet.page === page && current() && ownsPlayer() && running == null) confirm = true })
}

private data class OfflineWriteProgress(val bytes: Long, val total: Long, val atMs: Long, val speed: Double?) {
    fun liveSpeed(now: Long): Double? = speed?.takeIf { now >= atMs && now - atMs < 3000L }
}

// These successful staged writes arrive at byte thresholds, which can be many seconds apart.
private fun offlineWrite(previous: OfflineWriteProgress?, bytes: Long, total: Long, atMs: Long): OfflineWriteProgress {
    val speed = previous?.takeIf {
        it.total == total && bytes > it.bytes && bytes <= total && atMs > it.atMs
    }?.let {
        val bytesPerMs = (bytes - it.bytes) / (atMs - it.atMs).toDouble()
        bytesPerMs / 1000.0
    }
    return OfflineWriteProgress(bytes, total, atMs, speed)
}

@Composable
private fun offlineWriteLabel(update: OfflineWriteProgress?, active: OfflineTransfer): String {
    if (update == null) return stringResource(R.string.offline_starting)
    val saved = stringResource(R.string.offline_progress,
        DownloadStore.formatBytes(update.bytes), DownloadStore.formatBytes(update.total))
    if (active.cancelled) return saved
    val speed = update.liveSpeed(SystemClock.elapsedRealtime()) ?: return saved
    var expired by remember(update) { mutableStateOf(false) }
    if (expired) return saved
    LaunchedEffect(update) {
        delay((3000L - (SystemClock.elapsedRealtime() - update.atMs)).coerceAtLeast(0L))
        expired = true
    }
    val rate = if (speed < .01) stringResource(R.string.playback_meter_small)
        else stringResource(R.string.playback_meter_number, speed)
    return saved + " · " + stringResource(R.string.playback_meter_write, rate)
}
