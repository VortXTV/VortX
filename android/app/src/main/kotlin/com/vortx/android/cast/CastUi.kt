package com.vortx.android.cast

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Cast
import androidx.compose.material.icons.filled.CastConnected
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Icon
import androidx.compose.material3.RadioButton
import androidx.compose.material3.TextButton
import androidx.compose.material3.IconButton
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.mediarouter.media.MediaRouteSelector
import androidx.mediarouter.media.MediaRouter
import com.google.android.gms.cast.CastMediaControlIntent
import com.google.android.gms.cast.CastDevice
import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerEngine
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.formatTime
import com.vortx.android.ui.theme.VortXTheme

// Player chrome is always presented over video on a dark ground, so the cast surfaces paint their own dark
// obsidian panels rather than borrowing the app's theme tokens (which target the light browse shell).
private val CastScrim = Color(0xF20E0B0A)

/// The active scan belongs to the chooser. A passive scan with no results must not hide its entry point.
@Composable
fun CastButton(state: CastPlaybackState, emberAccent: Color, onClick: () -> Unit) {
    if (!state.availability.offersVideoChooser) return
    val connected = state.isConnected
    TextButton(onClick = onClick, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
        Icon(
            imageVector = if (connected) Icons.Filled.CastConnected else Icons.Filled.Cast,
            contentDescription = null,
            tint = if (connected) emberAccent else Color.White,
        )
        Spacer(Modifier.width(10.dp))
        Text(stringResource(R.string.cast_action), color = Color.White)
    }
}

private fun PlayerEngine.selectedCastCaption(): String? {
    if (hasUnlistedPrimarySubtitle || secondarySubtitleId >= 0) return null
    val track = state.value.subtitleTracks.singleOrNull { it.selected } ?: return null
    return castSubtitleKey(track.id)
}

/// A self-contained Cast device chooser, presented as a dialog. It enumerates the reachable receivers via
/// `MediaRouter` (the Cast framework's own discovery), and selecting one hands the route to the framework,
/// which establishes the session that [CastManager] then observes and loads media onto. Compose-native so
/// it fits this AppCompat-free, Compose-only app (the SDK's View-based `MediaRouteChooserDialog` needs an
/// AppCompat/MediaRouter theme this app deliberately does not carry).
@Composable
internal fun CastRouteChooserSheet(
    manager: CastManager,
    owner: String,
    playable: Playable,
    engine: PlayerEngine,
    tracks: List<PlayerTrack>,
    mounted: () -> Boolean,
    permitsCaption: () -> Boolean,
    onDismiss: () -> Unit,
) {
    if (!CastEligibility.isCastable(playable) || !playable.providerIsCurrent()) {
        AlertDialog(
            onDismissRequest = onDismiss,
            title = { Text(stringResource(R.string.cast_action)) },
            text = { Text(stringResource(R.string.cast_ineligible_source)) },
            confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(android.R.string.ok)) } },
        )
        return
    }
    val caption = remember(owner, engine, playable, tracks) {
        if (!mounted() || !permitsCaption()) return@remember null
        val selection = engine.captureSubtitleSelection() ?: return@remember null
        val key = engine.selectedCastCaption() ?: return@remember null
        if (CastEligibility.permittedCaption(playable, key) == null) return@remember null
        CastCaptionApproval(key) {
            permitsCaption() && mounted() && engine.isSubtitleSelectionCurrent(selection) && engine.selectedCastCaption() == key
        }
    }
    var shareCaption by remember(caption) { mutableStateOf(false) }
    val context = LocalContext.current
    val router = remember(context) { runCatching { MediaRouter.getInstance(context) } }
    val selector = remember {
        MediaRouteSelector.Builder()
            .addControlCategory(CastMediaControlIntent.categoryForCast(CastConfig.RECEIVER_APP_ID))
            .build()
    }
    var discovery by remember(router, selector) {
        mutableStateOf(router.mapCatching { castRoutes(it, selector) })
    }
    val routes = discovery.getOrDefault(emptyList())

    DisposableEffect(router, selector) {
        val activeRouter = router.getOrNull() ?: return@DisposableEffect onDispose { }
        fun refresh() {
            discovery = runCatching { castRoutes(activeRouter, selector) }
        }
        val callback = object : MediaRouter.Callback() {
            override fun onRouteAdded(r: MediaRouter, route: MediaRouter.RouteInfo) {
                refresh()
            }

            override fun onRouteRemoved(r: MediaRouter, route: MediaRouter.RouteInfo) {
                refresh()
            }

            override fun onRouteChanged(r: MediaRouter, route: MediaRouter.RouteInfo) {
                refresh()
            }
        }
        runCatching { activeRouter.addCallback(selector, callback, MediaRouter.CALLBACK_FLAG_PERFORM_ACTIVE_SCAN) }
            .onFailure { discovery = Result.failure(it) }
        onDispose { runCatching { activeRouter.removeCallback(callback) } }
    }

    Dialog(onDismissRequest = onDismiss) {
        Surface(shape = RoundedCornerShape(16.dp), color = VortXTheme.colors.control) {
            Column(modifier = Modifier.padding(20.dp).widthIn(min = 280.dp).verticalScroll(rememberScrollState())) {
                Text(
                    text = stringResource(R.string.cast_choose_device),
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 16.sp,
                )
                Spacer(Modifier.height(12.dp))
                Text(stringResource(R.string.cast_video_handoff), color = Color.White, fontSize = 14.sp)
                if (CastEligibility.receiverContentType(playable) in listOf("video/x-matroska", "video/quicktime")) {
                    Text(stringResource(R.string.cast_format_warning), color = Color.White, fontSize = 14.sp)
                }
                Spacer(Modifier.height(12.dp))
                if (caption != null) {
                    Row(
                        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                            .toggleable(value = shareCaption, role = Role.Checkbox, onValueChange = { shareCaption = it }),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Checkbox(checked = shareCaption, onCheckedChange = null)
                        Text(stringResource(R.string.cast_share_caption), color = Color.White, fontSize = 14.sp)
                    }
                } else if (tracks.any { it.selected }) {
                    Text(stringResource(R.string.cast_caption_local_only), color = Color.White, fontSize = 14.sp)
                    Spacer(Modifier.height(12.dp))
                }
                if (routes.isEmpty()) {
                    Text(
                        text = stringResource(when (discovery.exceptionOrNull()) {
                            is SecurityException -> R.string.cast_permission_denied
                            null -> R.string.cast_searching
                            else -> R.string.cast_connection_failed
                        }),
                        color = Color.White.copy(alpha = 0.7f),
                        fontSize = 14.sp,
                    )
                } else {
                    routes.forEach { route ->
                        val audioOnly = runCatching { CastDevice.getFromBundle(route.extras)?.canSendVideo() == false }
                            .getOrDefault(false)
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    if (mounted()) {
                                        val approval = caption?.takeIf { shareCaption }
                                        val device = runCatching { CastDevice.getFromBundle(route.extras) }.getOrNull()
                                        manager.requestCast(owner, device, route.isSelected, approval) {
                                            router.getOrThrow().selectRoute(route)
                                        }
                                    }
                                    onDismiss()
                                }
                                .padding(vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Icon(Icons.Filled.Cast, contentDescription = null, tint = Color.White)
                            Spacer(Modifier.width(14.dp))
                            Text(text = if (audioOnly) stringResource(R.string.cast_speaker, route.name) else route.name,
                                color = Color.White, fontSize = 15.sp)
                        }
                    }
                }
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.End)) {
                    Text(stringResource(android.R.string.cancel), color = Color.White)
                }
            }
        }
    }
}

/// The full-screen "Casting to X" surface shown while a receiver is connected. It covers the (paused) local
/// video with an opaque scrim, names the device, and hosts the [CastMiniController] transport row. Drawn
/// over the player chrome so it owns the screen while casting -- the local player is a silent remote control
/// at that point, matching how AirPlay video hands the timeline to the external display.
@Composable
fun CastOverlay(
    state: CastPlaybackState,
    playable: Playable,
    emberAccent: Color,
    onBack: () -> Unit,
    onTogglePlay: () -> Unit,
    onSeekBy: (Long) -> Unit,
    onSeekTo: (Long) -> Unit,
    onStop: () -> Unit,
    onChooseSource: (() -> Unit)?,
    onTrack: (CastReceiverChoice) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier.fillMaxSize().background(CastScrim)
            .windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.cast_back), tint = Color.White)
            }
            Icon(Icons.Filled.CastConnected, contentDescription = null, tint = emberAccent)
            Spacer(Modifier.width(10.dp))
            Text(stringResource(R.string.cast_casting_to, state.deviceName ?: stringResource(R.string.cast_device_generic)),
                color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 16.sp, maxLines = 2)
        }
        Column(
            Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterVertically),
        ) {
            if (!state.videoReported && !state.isBuffering) {
                Text(stringResource(R.string.cast_unreported_video), color = Color.White,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
            if (onChooseSource != null) {
                TextButton(onClick = onChooseSource) { Text(stringResource(R.string.cast_other_sources), color = emberAccent) }
            }
            val panel = state.receiver
            if (panel == null) {
                Text(stringResource(R.string.cast_receiver_checking), color = Color.White)
            } else {
                val name = CastEligibility.catalogueTitle(playable) ?: stringResource(R.string.cast_receiver_video)
                val episode = CastEligibility.episode(playable)
                val title = if (episode?.season != null && episode.number != null)
                    stringResource(R.string.cast_receiver_episode, name, episode.season, episode.number) else name
                Text(title, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 18.sp, maxLines = 2)
                val status = stringResource(when {
                    state.isBuffering -> R.string.cast_buffering
                    state.isPaused -> R.string.cast_receiver_paused
                    state.isPlaying -> R.string.cast_receiver_playing
                    else -> R.string.cast_receiver_checking
                })
                Text(if (state.durationMs > 0L) stringResource(R.string.cast_receiver_progress,
                    status, formatTime(state.positionMs), formatTime(state.durationMs)) else status,
                    color = Color.White.copy(alpha = 0.85f))
                ReceiverControls(panel, emberAccent, onTrack)
            }
        }
        CastMiniController(state, emberAccent, onTogglePlay, onSeekBy, onSeekTo, onStop, Modifier.fillMaxWidth())
    }
}

@Composable
private fun ReceiverControls(panel: CastReceiverPanel, accent: Color, onTrack: (CastReceiverChoice) -> Unit) {
    var sheet by remember(panel) { mutableStateOf<ReceiverTrackKind?>(null) }
    for (kind in listOf(ReceiverTrackKind.AUDIO, ReceiverTrackKind.CAPTION)) {
        val rows = panel.choices.filter { it.kind == kind }
        if (rows.isEmpty()) continue
        val family = stringResource(if (kind == ReceiverTrackKind.AUDIO) R.string.cast_receiver_audio
            else R.string.cast_receiver_captions)
        val selected = rows.singleOrNull { it.selected }
        val label = if (selected == null) stringResource(R.string.cast_receiver_unknown) else trackLabel(selected)
        val text = stringResource(R.string.cast_receiver_active, family, label)
        if (panel.editable && rows.any { !it.selected }) {
            TextButton(onClick = { sheet = kind }) { Text(text, color = accent) }
        } else Text(text, color = Color.White)
        if (sheet == kind && panel.editable) {
            AlertDialog(
                onDismissRequest = { sheet = null },
                title = { Text(family) },
                text = {
                    Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
                        Text(stringResource(R.string.cast_receiver_scope))
                        for (row in rows) {
                            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                                .selectable(selected = row.selected, role = Role.RadioButton, onClick = {
                                    sheet = null
                                    if (!row.selected) onTrack(row)
                                }), verticalAlignment = Alignment.CenterVertically) {
                                RadioButton(selected = row.selected, onClick = null)
                                Spacer(Modifier.width(12.dp))
                                Text(trackLabel(row))
                            }
                        }
                    }
                },
                confirmButton = {
                    TextButton(onClick = { sheet = null }) { Text(stringResource(android.R.string.cancel)) }
                },
            )
        }
    }
    val notice = when (panel.notice) {
        ReceiverNotice.PENDING -> R.string.cast_receiver_pending
        ReceiverNotice.APPLIED -> R.string.cast_receiver_applied
        ReceiverNotice.UNCONFIRMED -> R.string.cast_receiver_unconfirmed
        ReceiverNotice.NONE -> if (panel.choices.isEmpty() || !panel.editable) R.string.cast_receiver_read_only else null
    }
    if (notice != null) Text(stringResource(notice), color = Color.White.copy(alpha = 0.85f),
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
private fun trackLabel(choice: CastReceiverChoice): String = when {
    choice.id == null -> stringResource(R.string.cast_receiver_off)
    choice.name == null -> stringResource(R.string.cast_receiver_track, choice.number)
    else -> stringResource(R.string.cast_receiver_named_track, choice.name, choice.number)
}

/// The compact cast transport: a scrub bar plus play/pause, +/-10s, and stop-casting. Used inside
/// [CastOverlay] and reusable on its own (e.g. a persistent bar on a browse screen while casting). All
/// actions drive the [CastManager] through the callbacks the host wires in; it reads only [state].
@Composable
fun CastMiniController(
    state: CastPlaybackState,
    emberAccent: Color,
    onTogglePlay: () -> Unit,
    onSeekBy: (Long) -> Unit,
    onSeekTo: (Long) -> Unit,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier = modifier.padding(horizontal = 8.dp)) {
        val duration = state.durationMs
        val seekable = state.canSeek && duration > 0L
        val fraction = if (duration > 0L) (state.positionMs.toFloat() / duration.toFloat()).coerceIn(0f, 1f) else 0f
        // Local drag state: while the finger is down the knob follows [dragValue] and NO seek is issued; a
        // single seek is committed on release. Without this the knob fights the receiver's live position and
        // every drag tick floods RemoteMediaClient.seek. Mirrors the local player's scrubber (PlayerChrome).
        var dragValue by remember(state.owner, seekable) { mutableStateOf<Float?>(null) }
        Slider(
            value = dragValue ?: fraction,
            onValueChange = { value -> dragValue = value },
            onValueChangeFinished = {
                val committed = dragValue
                if (committed != null && seekable) onSeekTo((committed * duration).toLong())
                dragValue = null
            },
            enabled = seekable,
            colors = SliderDefaults.colors(
                thumbColor = emberAccent,
                activeTrackColor = emberAccent,
                inactiveTrackColor = Color.White.copy(alpha = 0.3f),
            ),
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = { onSeekBy(-SEEK_STEP_MS) }, enabled = seekable) {
                Icon(
                    Icons.Filled.Replay10,
                    contentDescription = stringResource(R.string.cast_seek_back_10),
                    tint = if (seekable) Color.White else Color.White.copy(alpha = 0.38f),
                )
            }
            IconButton(onClick = onTogglePlay, enabled = state.canTogglePlayback) {
                Icon(
                    imageVector = if (state.isPaused) Icons.Filled.PlayArrow else Icons.Filled.Pause,
                    contentDescription = if (state.isPaused) {
                        stringResource(R.string.cast_play)
                    } else {
                        stringResource(R.string.cast_pause)
                    },
                    tint = if (state.canTogglePlayback) Color.White else Color.White.copy(alpha = 0.38f),
                )
            }
            IconButton(onClick = { onSeekBy(SEEK_STEP_MS) }, enabled = seekable) {
                Icon(
                    Icons.Filled.Forward10,
                    contentDescription = stringResource(R.string.cast_seek_forward_10),
                    tint = if (seekable) Color.White else Color.White.copy(alpha = 0.38f),
                )
            }
            IconButton(onClick = onStop) {
                Icon(
                    Icons.Filled.Stop,
                    contentDescription = stringResource(R.string.cast_stop),
                    tint = Color.White,
                )
            }
        }
    }
}

private fun castRoutes(
    router: MediaRouter,
    selector: MediaRouteSelector,
): List<MediaRouter.RouteInfo> =
    router.routes.filter { it.matchesSelector(selector) && it.isEnabled && !it.isDefault }

private const val SEEK_STEP_MS = 10_000L
