package com.vortx.android.player

import android.text.format.DateFormat
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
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
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.currentStateAsState
import com.vortx.android.R
import com.vortx.android.home.HomeLayout
import com.vortx.android.iptv.LiveHudRoute
import com.vortx.android.iptv.LiveHudView
import com.vortx.android.iptv.hudIdentity
import com.vortx.android.model.Playable
import com.vortx.android.ui.components.ChannelHistoryAction
import com.vortx.android.ui.components.RecordAction
import com.vortx.android.ui.components.RecordNotice
import com.vortx.android.ui.components.guideProgrammeText
import com.vortx.android.ui.components.guideStationText
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

@Composable
internal fun rememberLiveHudEdits(session: PlayerPlaybackSessionKey, route: LiveHudRoute?) =
    if (session.playable.isLive && session.playable.privateSession == null && route?.canRemember == true)
        remember(session, route) { LiveHudEdits().apply { permitted = { false } } } else null

internal class LiveHudControls(
    initial: LiveHudView, private val edits: LiveHudEdits, private val active: () -> Boolean, val exit: () -> Unit,
) {
    var view by mutableStateOf(initial)
        private set
    var saved by mutableStateOf(initial.saved)
        private set
    var failed by mutableStateOf(false)
        private set

    fun current() = active() && view.current()

    // Progress updates can retire the local provider snapshot. Renew it only on a deliberate
    // action, retaining the original mounted station and viewer throughout the read.
    suspend fun refresh(): Boolean {
        if (!active()) return false
        val before = view
        if (before.current()) return true
        val fresh = before.route.checkedView(before.playable) ?: return false
        if (before !== view) return current()
        if (!active() || !fresh.current() || fresh.station != before.station) return false
        view = fresh
        saved = fresh.saved
        return true
    }

    fun save(reset: Boolean = false): Boolean {
        if (!view.route.canRemember || !current()) return false
        val next = if (reset) LiveStationTuning() else edits.merge(saved)
        if (saved != next && !view.save(next)) {
            failed = true
            return false
        }
        if (reset) edits.clear()
        saved = next
        failed = false
        return true
    }
}

internal suspend fun LiveHudRoute.checkedView(playable: Playable, delayOnly: Boolean = false): LiveHudView? = try {
    if (delayOnly) initialDelay(playable) else read(playable)
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    null
}

/** Playback evidence arrives independently of track discovery. Apply a remembered language once
 * after normal defaults, and keep listening if that track has not arrived yet. */
@Composable
internal fun rememberLiveHud(
    route: LiveHudRoute?, edits: LiveHudEdits?, playable: Playable, engine: PlayerEngine, state: PlayerState,
    phase: DefaultTrackPhase, enabled: Boolean, current: () -> Boolean, exit: () -> Unit, confirmed: (LiveHudView) -> Unit,
    audio: (Int) -> Unit, delay: (Double) -> Unit, fit: (VideoScaleMode) -> Unit,
): LiveHudControls? {
    if (route == null) return null
    val sessionEdits = edits ?: remember(route) { LiveHudEdits() }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val visible by lifecycle.currentStateAsState()
    val latest by rememberUpdatedState(current)
    val leave by rememberUpdatedState(exit)
    val confirm by rememberUpdatedState(confirmed)
    DisposableEffect(sessionEdits, route, engine) {
        sessionEdits.permitted = { route.canRemember && latest() && route.current(playable) }
        onDispose { sessionEdits.permitted = { false } }
    }
    fun active() = latest() && engine.state.value.hasPlaybackReceipt() && route.current(playable)
    var controls by remember(route, sessionEdits, engine) { mutableStateOf<LiveHudControls?>(null) }
    val ready = enabled && visible.isAtLeast(Lifecycle.State.RESUMED) && state.hasPlaybackReceipt()
    LaunchedEffect(route, sessionEdits, engine, ready) {
        if (!ready || !active() || controls?.view?.current() == true) return@LaunchedEffect
        val view = route.checkedView(playable) ?: return@LaunchedEffect
        if (isActive && active() && view.current()) {
            if (route.canRemember) confirm(view)
            controls = LiveHudControls(view, sessionEdits, ::active, { leave() })
        }
    }
    val hud = controls ?: return null
    val viewing = hud.view
    if (route.canRemember && !viewing.station.guideIdentityDisputed && HomeLayout.validLabel(viewing.station.name)) {
        LiveViewingEffect(route.owner, engine, playable, viewing, current = {
            enabled && hud.view === viewing && viewing.playable === playable && hud.current()
        }) { LiveViewingPermit(viewing.station.hudIdentity(), viewing::retained) }
    }
    val scope = rememberCoroutineScope()
    DisposableEffect(hud) {
        var pending: Job? = null
        sessionEdits.save = {
            pending?.cancel()
            if (hud.current()) hud.save()
            else pending = scope.launch { if (hud.refresh() && isActive) hud.save() }
        }
        onDispose { pending?.cancel(); sessionEdits.save = null }
    }
    LaunchedEffect(hud) {
        if (ready && hud.current()) {
            val choice = sessionEdits.restore(hud.saved, engine.audioDelayAvailable)
            choice.fit?.let(fit)
            choice.delayMs?.let { delay(it / 1000.0) }
            // A pick may have preceded local catalogue validation on this same mount.
            hud.save()
        }
    }
    val tracks = state.audioTracks
    LaunchedEffect(hud, ready, tracks, phase) {
        if (ready && phase == DefaultTrackPhase.DEFAULT_APPLIED && hud.current() && engine.state.value.audioTracks == tracks) {
            sessionEdits.restore(hud.saved, engine.audioDelayAvailable).match(tracks)?.let(audio)
        }
    }
    return hud.takeIf { ready }
}

@Composable
internal fun LiveHudButton(modifier: Modifier, hud: LiveHudControls, open: () -> Unit) = key(hud) {
    var focus by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val pill = VortXShapes.pill
    Row(modifier.clip(pill).background(Color.Black.copy(alpha = 0.82f))
        .border(if (focus) 3.dp else 1.dp, Color.White.copy(alpha = if (focus) 1f else 0.6f), pill)
        .onFocusChanged { focus = it.isFocused }.clickable(role = Role.Button) {
            if (!busy) {
                busy = true
                scope.launch {
                    try {
                        if (hud.refresh() && isActive) open()
                        else if (isActive) Toast.makeText(context, R.string.live_hud_error, Toast.LENGTH_SHORT).show()
                    } finally {
                        busy = false
                    }
                }
            }
        }
        .heightIn(min = 48.dp).padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.live_hud_button), style = VortXTheme.type.label, color = Color.White)
    }
}

@Composable
internal fun LiveHudPanel(
    hud: LiveHudControls, tv: Boolean, sync: Boolean, hasAudio: Boolean, current: () -> Boolean,
    close: () -> Unit, open: (ControlSheet) -> Unit,
) = key(hud) {
    val view = hud.view
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var cleared by remember { mutableStateOf(false) }
    val clock = remember(context) { DateFormat.getTimeFormat(context) }
    var programme by remember { mutableStateOf(view.programme(System.currentTimeMillis())) }
    fun admitted() = current() && view === hud.view && hud.current()
    LaunchedEffect(hud) {
        while (isActive && admitted()) {
            programme = view.programme(System.currentTimeMillis())
            delay(1_000)
        }
        if (isActive && current()) close()
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val first = remember { FocusRequester() }
        val keyboard = LocalInputModeManager.current.inputMode == InputMode.Keyboard
        LaunchedEffect(Unit) { if (tv || keyboard) first.requestFocus() }
        val theme = VortXTheme.colors
        Column(Modifier.safeDrawingPadding().padding(12.dp).widthIn(max = 680.dp).fillMaxWidth()
            .clip(VortXShapes.card).background(theme.canvas).playerSheetBackKeys(view, close)
            .verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(guideStationText(view.station), style = VortXTheme.type.sectionTitle, maxLines = 2, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(end = 10.dp).semantics { heading() })
                RecordAction(tv, stringResource(R.string.live_guide_close), modifier = Modifier.focusRequester(first), click = close)
            }
            val airing = programme
            val now = airing?.first
            val next = airing?.second
            if (now == null && next == null) Text(stringResource(R.string.live_hud_no_guide), style = VortXTheme.type.body)
            if (now != null) Text(stringResource(R.string.live_hud_now, guideProgrammeText(view.station, now)), style = VortXTheme.type.cardTitle,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (next != null) Text(stringResource(R.string.live_hud_next, clock.format(Date(next.startMs)), guideProgrammeText(view.station, next)),
                style = VortXTheme.type.body, maxLines = 2, overflow = TextOverflow.Ellipsis)

            val history = view.route.historyEnabled
            if (history) Text(stringResource(R.string.live_recent_channels), style = VortXTheme.type.cardTitle,
                modifier = Modifier.semantics { heading() })
            if (!history) Text(stringResource(R.string.live_history_paused), style = VortXTheme.type.body)
            else if (view.recents.isEmpty()) Text(stringResource(R.string.live_hud_recent_empty), style = VortXTheme.type.body)
            else Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                for (choice in view.recents) key(choice.key) {
                    val name = guideStationText(choice.listing.channel)
                    val duplicate = name != choice.listing.channel.name || name == view.station.name ||
                        view.recents.any { it !== choice && it.listing.channel.name == name }
                    val label = if (duplicate) stringResource(R.string.live_hud_location, name, choice.playlist, choice.position) else name
                    RecordAction(tv, label, modifier = Modifier.widthIn(max = 280.dp), enabled = !busy) {
                        if (busy) return@RecordAction
                        busy = true
                        failed = false
                        scope.launch {
                            try {
                                failed = !view.route.switch(view, choice, {
                                    isActive && admitted() && view.programme(System.currentTimeMillis()) == airing
                                }, hud.exit)
                            } catch (cancel: CancellationException) {
                                throw cancel
                            } catch (_: Exception) {
                                failed = true
                            } finally {
                                busy = false
                            }
                        }
                    }
                }
            }
            if (busy) RecordNotice(stringResource(R.string.live_hud_checking))
            if (failed || hud.failed) RecordNotice(stringResource(R.string.live_hud_error))
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ChannelHistoryAction(tv, history, { !busy && admitted() }) { on ->
                    view.route.setHistory(view, on)
                }
                if (hasAudio) RecordAction(tv, stringResource(R.string.live_hud_audio), enabled = !busy) {
                    if (!busy && admitted()) open(ControlSheet.AUDIO)
                }
                if (sync) RecordAction(tv, stringResource(R.string.live_hud_sync), enabled = !busy) {
                    if (!busy && admitted()) open(ControlSheet.AUDIO_SETTINGS)
                }
                RecordAction(tv, stringResource(R.string.player_controls_aspect), enabled = !busy) {
                    if (!busy && admitted()) open(ControlSheet.VIDEO)
                }
                if (hud.saved != LiveStationTuning()) RecordAction(tv, stringResource(R.string.live_hud_clear), enabled = !busy) {
                    if (!busy && admitted()) cleared = hud.save(reset = true)
                }
            }
            if (cleared) RecordNotice(stringResource(R.string.live_hud_cleared))
            else if (history && !view.route.canRemember) RecordNotice(stringResource(R.string.live_history_enabled))
            else if (history) Text(stringResource(if (sync) R.string.live_hud_saved_sync else R.string.live_hud_saved),
                style = VortXTheme.type.label.copy(color = theme.textSecondary))
        }
    }
}
