package com.vortx.android.ui.screens

import android.app.ActivityManager
import android.content.Context
import android.media.MediaCodecList
import android.view.Display
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import com.vortx.android.ui.keyedContent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.player.PerformanceMode
import com.vortx.android.player.PlaybackAdjustment
import com.vortx.android.player.PlaybackAdvice
import com.vortx.android.player.PlaybackAdviceSettings
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import com.vortx.android.player.displayModeLabel
import com.vortx.android.player.playbackAdviceViewer
import com.vortx.android.player.playbackDecoderFamilies
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private data class PlaybackReport(
    val ram: Long?, val mode: String?, val hdr: Boolean?, val codecs: List<String>,
    val route: AudioRouteKind?, val advice: PlaybackAdvice,
)

// Only the current window's display and Android's media routing hint. Connected devices do not
// establish where a playing AudioTrack is routed. No probe, decoder instance or playback is started.
private fun inspectPlayback(context: Context, display: Display?, settings: PlaybackAdviceSettings): PlaybackReport? {
    val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
    val ram = runCatching {
        ActivityManager.MemoryInfo().also { manager?.getMemoryInfo(it) }.totalMem.takeIf { it > 0 }
    }.getOrNull()
    val lowRam = runCatching { manager?.isLowRamDevice }.getOrNull() == true ||
        (ram != null && ram < PerformanceMode.CONSTRAINED_MEMORY_THRESHOLD)
    val mode = runCatching { display?.takeIf { it.isValid }?.mode?.let {
        displayModeLabel(it.physicalWidth, it.physicalHeight, it.refreshRate)
    } }.getOrNull()
    val hdr = runCatching { display?.takeIf { it.isValid }?.isHdr }.getOrNull()
    val codecs = runCatching {
        playbackDecoderFamilies(MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .filterNot { it.isEncoder }.flatMap { it.supportedTypes.toList() })
    }.getOrDefault(emptyList())
    val route = AudioRoute.reportedMediaDevice(context)?.second
    return PlaybackReport(ram, mode, hdr, codecs, route, settings.preview(lowRam, route) ?: return null)
}

@Composable
internal fun PlaybackCheckSection(onOpenDownloads: () -> Unit, onChanged: () -> Unit) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val store = ProfileStore.sharedOrNull()
    val visit = store?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val paused = app.syncManager?.pickerFileRecoveryPaused?.collectAsStateWithLifecycle()?.value
    val viewer = playbackAdviceViewer(app)
    SettingsSection(stringResource(R.string.playback_check_title), footer = null) {
        Column(Modifier.fillMaxWidth().padding(VortXTheme.spacing.sm),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            if (viewer == null || paused != false) {
                CheckText(stringResource(R.string.playback_check_restricted))
                return@Column
            }
            keyedContent(viewer, visit) {
                val view = LocalView.current
                val scope = rememberCoroutineScope()
                val top = remember { FocusRequester() }
                var check by remember { mutableStateOf<PlaybackAdviceSettings?>(null) }
                var report by remember { mutableStateOf<PlaybackReport?>(null) }
                var error by remember { mutableStateOf(false) }
                val session = check
                val result = report
                val reading = session != null && result == null && !error
                CheckText(stringResource(R.string.playback_check_about))
                GlassButton(modifier = Modifier.fillMaxWidth().focusRequester(top), onClick = {
                    report = null
                    error = false
                    check = if (reading) null else PlaybackAdviceSettings(app, viewer)
                }) {
                    Text(stringResource(when {
                        reading -> R.string.playback_check_cancel
                        session != null -> R.string.playback_check_again
                        else -> R.string.playback_check_run
                    }))
                }
                if (session == null) return@keyedContent
                DisposableEffect(session) {
                    val watch = session.observe {
                        if (check === session) {
                            report = null
                            error = true
                        }
                    }
                    onDispose { watch.close() }
                }
                LaunchedEffect(session) {
                    val display = view.display
                    try {
                        val snapshot = withContext(Dispatchers.IO) { inspectPlayback(app, display, session) }
                        if (session.current() && view.display === display) report = snapshot
                        error = report == null
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        error = true
                    }
                }
                if (error || reading) {
                    CheckStatus(if (error) R.string.playback_check_failed else R.string.playback_check_reading)
                    return@keyedContent
                }
                if (result == null) return@keyedContent
                val preview = result.advice
                var selected by remember(result) { mutableStateOf(emptySet<PlaybackAdjustment>()) }
                var saving by remember { mutableStateOf(false) }
                var status by remember(session) { mutableStateOf<Int?>(null) }

                fun save(undo: PlaybackAdjustment?) {
                    if (saving || report !== result || check !== session) return
                    val choices = selected
                    saving = true
                    scope.launch {
                        try {
                            val route = withContext(Dispatchers.IO) { AudioRoute.reportedMediaDevice(app)?.second }
                            if (report !== result || check !== session) return@launch
                            val saved = session.change(preview.lowRam, route) { current ->
                                if (undo == null) preview.applyTo(current, choices) else preview.undoFrom(current, undo)
                            }
                            val next = if (saved) session.preview(preview.lowRam, route) else null
                            if (next == null) {
                                error = true
                                report = null
                            } else {
                                report = result.copy(advice = next, route = route)
                                onChanged()
                                status = if (undo == null) R.string.playback_check_saved else R.string.playback_check_restored
                            }
                            top.requestFocus()
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Exception) {
                            error = true
                            report = null
                        } finally {
                            saving = false
                        }
                    }
                }

                status?.let { CheckStatus(it) }
                DeviceReadings(result)
                if (preview.active.isNotEmpty()) {
                    CheckHeading(R.string.playback_check_active)
                    preview.active.forEach { field ->
                        val title = adjustmentTitle(field, preview.settings[field])
                        GlassButton({ save(field) }, Modifier.fillMaxWidth(), enabled = !saving) {
                            Text(stringResource(R.string.playback_check_undo, title))
                        }
                    }
                }
                CheckHeading(R.string.playback_check_preview)
                if (preview.offered.isEmpty()) CheckText(stringResource(R.string.playback_check_empty))
                else {
                    CheckText(stringResource(R.string.playback_check_local_only))
                    preview.offered.forEach { field ->
                        key(field) {
                            CheckChoice(field, preview.settings[field], field in selected, !saving) { picked ->
                                selected = if (picked) selected + field else selected - field
                            }
                        }
                    }
                    GlassButton({ save(null) }, Modifier.fillMaxWidth(), enabled = selected.isNotEmpty() && !saving) {
                        Text(stringResource(R.string.playback_check_apply, selected.size))
                    }
                }
                CheckText(stringResource(R.string.playback_check_local))
                GlassButton({
                    if (report === result && check === session && session.current()) onOpenDownloads()
                    else error = true
                }, Modifier.fillMaxWidth(), enabled = !saving) { Text(stringResource(R.string.playback_check_downloads)) }
                GlassButton({
                    report = null
                    check = null
                    top.requestFocus()
                }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.playback_check_close)) }
            }
        }
    }
}

@Composable
private fun DeviceReadings(report: PlaybackReport) {
    ReadingGroup {
        CheckHeading(R.string.playback_check_observed)
        CheckText(stringResource(if (report.advice.builtIn) R.string.playback_check_full else R.string.playback_check_play))
        CheckText(report.ram?.let { stringResource(R.string.playback_check_memory, it / (1024 * 1024)) }
            ?: stringResource(R.string.playback_check_memory_unknown))
        if (report.advice.lowRam) CheckText(stringResource(R.string.playback_check_memory_low))
        CheckText(report.mode?.let { stringResource(R.string.playback_check_mode, it) }
            ?: stringResource(R.string.playback_check_mode_unknown))
    }
    ReadingGroup {
        CheckHeading(R.string.playback_check_advertised)
        CheckText(if (report.codecs.isEmpty()) stringResource(R.string.playback_check_codecs_unknown)
            else stringResource(R.string.playback_check_codecs, report.codecs.joinToString()))
        CheckText(stringResource(when (report.hdr) {
            true -> R.string.playback_check_hdr
            false -> R.string.playback_check_sdr
            null -> R.string.playback_check_hdr_unknown
        }))
        val route = when (report.route) {
            AudioRouteKind.SPEAKER -> stringResource(R.string.playback_info_speakers)
            AudioRouteKind.WIRED -> stringResource(R.string.playback_info_wired)
            AudioRouteKind.BLUETOOTH -> "Bluetooth"
            AudioRouteKind.HDMI -> "HDMI"
            AudioRouteKind.USB -> "USB"
            AudioRouteKind.CAST -> stringResource(R.string.playback_info_remote)
            AudioRouteKind.UNKNOWN, null -> null
        }
        CheckText(if (route == null) stringResource(R.string.playback_check_route_unknown)
            else stringResource(R.string.playback_check_route, route))
        CheckText(stringResource(R.string.playback_check_audio_hint))
    }
}

// Give the remote a stop in each block of results, even on short screens or at large font sizes.
@Composable
private fun ReadingGroup(content: @Composable () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val remote = LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val outline = if (focused) Modifier.border(3.dp, VortXTheme.colors.textPrimary, VortXShapes.control) else Modifier
    Column(Modifier.fillMaxWidth().then(outline).onFocusChanged { focused = it.isFocused }
        .focusable(remote).padding(VortXTheme.spacing.xs),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) { content() }
}

@Composable
private fun CheckHeading(id: Int) {
    Text(stringResource(id), style = VortXTheme.type.sectionTitle, color = VortXTheme.colors.textPrimary,
        modifier = Modifier.semantics { heading() })
}

@Composable
private fun CheckText(value: String) {
    Text(value, style = VortXTheme.type.body, color = VortXTheme.colors.textSecondary)
}

@Composable
private fun CheckStatus(id: Int) {
    Text(stringResource(id), style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
private fun adjustmentTitle(field: PlaybackAdjustment, original: String?) = stringResource(when (field) {
    PlaybackAdjustment.FRAME -> if (original == "fill") R.string.playback_check_framing_fill else R.string.playback_check_framing_stretch
    PlaybackAdjustment.OUTPUT -> if (original == "surround") R.string.playback_check_audio_surround else R.string.playback_check_audio_pass
    PlaybackAdjustment.BUFFER -> if (original == "stall") R.string.playback_check_buffer_stall else R.string.playback_check_buffer_balanced
    PlaybackAdjustment.BACKGROUND -> R.string.playback_check_background
})

@Composable
private fun CheckChoice(field: PlaybackAdjustment, original: String?, checked: Boolean, enabled: Boolean, pick: (Boolean) -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
        .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, VortXShapes.control)
        .onFocusChanged { focused = it.isFocused }
        .toggleable(checked, enabled, Role.Checkbox, onValueChange = pick)
        .padding(VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm), verticalAlignment = Alignment.CenterVertically) {
        Checkbox(checked, onCheckedChange = null, enabled = enabled)
        Column {
            Text(adjustmentTitle(field, original), style = VortXTheme.type.body, color = colors.textPrimary)
            Text(stringResource(when (field) {
                PlaybackAdjustment.FRAME -> R.string.playback_check_frame_why
                PlaybackAdjustment.OUTPUT -> R.string.playback_check_audio_why
                PlaybackAdjustment.BUFFER -> R.string.playback_check_buffer_why
                PlaybackAdjustment.BACKGROUND -> R.string.playback_check_background_why
            }), style = VortXTheme.type.label, color = colors.textSecondary)
        }
    }
}
