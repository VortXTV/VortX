package com.vortx.android.ui.components

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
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
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.media3.common.util.UnstableApi
import com.vortx.android.R
import com.vortx.android.iptv.LivePlayerChannels
import com.vortx.android.iptv.LiveRecordHttp
import com.vortx.android.iptv.LiveRecordIssue
import com.vortx.android.iptv.LiveRecordRun
import com.vortx.android.iptv.LiveRecordStatus
import com.vortx.android.iptv.LiveRecordStore
import com.vortx.android.iptv.isLiveRecordTransport
import com.vortx.android.model.Playable
import com.vortx.android.player.ExoPlayerEngine
import com.vortx.android.player.LiveRecordMount
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun RecordAction(
    tv: Boolean, label: String, selected: Boolean = false, enabled: Boolean = true,
    modifier: Modifier = Modifier, click: () -> Unit,
) {
    var focus by remember { mutableStateOf(false) }
    val sized = modifier.heightIn(min = 48.dp)
    if (tv) TvFilterChip(label, selected, click, sized, enabled = enabled, dialog = true)
    else Chip(label, selected, click, sized.onFocusChanged { focus = it.isFocused }
        .then(if (focus) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.pill) else Modifier),
        enabled = enabled, dialog = true)
}

@Composable
internal fun RecordHeading(tv: Boolean, title: String, close: () -> Unit) {
    val focus = remember { FocusRequester() }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.weight(1f).semantics { heading() })
        RecordAction(tv, stringResource(R.string.live_guide_close), modifier = Modifier.focusRequester(focus), click = close)
    }
    LaunchedEffect(Unit) { if (tv) focus.requestFocus() }
}

@Composable
internal fun RecordNotice(text: String) {
    Text(text, style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
private class Recorder(
    private val scope: CoroutineScope, private val base: File, private val channels: LivePlayerChannels,
    private val playable: Playable, private val engine: ExoPlayerEngine, private val foreground: () -> Boolean,
) {
    private val visit = channels.visit
    private val channel = visit.station.channel
    private val profile = liveBackupAccess(visit.owner, ProfileStore.sharedOrNull())
    private var job: Job? = null
    private var mount: LiveRecordMount? = null
    private var disposed = false
    private var interrupted = false
    var active by mutableStateOf(false)
        private set
    var session by mutableStateOf<LiveRecordRun?>(null)
        private set
    var issue by mutableStateOf<LiveRecordIssue?>(null)
        private set

    private fun schedule() = playable.liveProgramme?.recordingSchedule(channel, playable.url, System.currentTimeMillis())
    private fun owner() = channels.recordingCurrent(playable) && schedule() != null
    private fun canRun() = !disposed && !interrupted && foreground() && owner()

    fun begin(saving: Boolean) {
        if (active || disposed || !foreground()) return
        active = true
        interrupted = false
        issue = null
        job = scope.launch {
            try {
                val library = withContext(Dispatchers.IO) {
                    check(owner() && visit.vm.admitsChannel(visit, visit.item))
                    val board = checkNotNull(channels.recordingBoard())
                    val sources = checkNotNull(visit.vm.recordingSources(board, visit.board, visit.owner, ::owner))
                    check(channel.stationKey in sources.stations)
                    LiveRecordStore(base, visit.owner, setOf(channel.stationKey)) {
                        profile() && channels.recordingViewerCurrent() && sources.current()
                    }
                }
                check(canRun())
                val offer = checkNotNull(engine.recordingMount(playable))
                val rows = checkNotNull(schedule())
                mount = offer
                offer.detach()
                check(canRun())
                val run = LiveRecordRun(playable.url, channel.stationKey, offer.targetSeconds, offer.seed,
                    library, rows, LiveRecordHttp(playable.url) { owner() && library.valid() }, current = ::owner)
                if (saving) run.save(true)
                session = run
                withContext(Dispatchers.IO) {
                    run.run(approved = true, ready = { buffer ->
                        withContext(Dispatchers.Main.immediate) {
                            check(canRun() && session === run)
                            offer.attach(buffer)
                        }
                    })
                }
                issue = run.status.value.problem
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                issue = LiveRecordIssue.UNAVAILABLE
            } finally {
                session?.stop()
                session = null
                active = false
                mount?.stop()
                restore()
            }
        }
    }

    fun checkActive() {
        if (active && !interrupted && (!canRun() || mount?.current?.invoke() == false)) {
            issue = LiveRecordIssue.CHANGED
            stop()
        }
    }

    fun stop() {
        interrupted = true
        session?.stop()
        mount?.stop()
        job?.cancel()
    }

    fun dispose() {
        disposed = true
        stop()
    }

    fun restore() {
        if (!active && !disposed && foreground() && channels.recordingCurrent(playable)) {
            val replacement = mount ?: return
            mount = null
            replacement.restore()
        }
    }

    fun save(enabled: Boolean) {
        if (active && canRun()) session?.save(enabled)
    }

    fun target(delta: Long?): Long? = if (active && canRun()) mount?.target(delta) else null
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
internal fun BoxScope.rememberLiveRecording(
    channels: LivePlayerChannels?, playable: Playable, engine: ExoPlayerEngine?, tv: Boolean,
    play: (Boolean) -> Unit, seek: (Long) -> Unit, current: () -> Boolean,
): (() -> Unit)? {
    if (channels == null || playable.liveProgramme == null || !playable.isLiveRecordTransport()) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val context = LocalContext.current
    val latest by rememberUpdatedState(current)
    fun permitted() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && latest()
    if (engine == null) return {
        if (permitted()) Toast.makeText(context, R.string.record_media3, Toast.LENGTH_LONG).show()
    }
    return key(channels.visit, engine, playable.mountIdentity, playable.liveProgramme, lifecycle) {
        val scope = rememberCoroutineScope()
        val recorder = remember { Recorder(scope, context.noBackupFilesDir, channels, playable, engine, ::permitted) }
        var shown by remember { mutableStateOf(false) }
        val active = recorder.active
        val status = recorder.session?.status?.collectAsStateWithLifecycle()?.value ?: LiveRecordStatus()
        DisposableEffect(recorder) {
            val listener = LifecycleEventObserver { _, event ->
                when (event) {
                    Lifecycle.Event.ON_PAUSE -> { shown = false; recorder.stop() }
                    Lifecycle.Event.ON_RESUME -> recorder.restore()
                    else -> Unit
                }
            }
            lifecycle.addObserver(listener)
            onDispose {
                lifecycle.removeObserver(listener)
                recorder.dispose()
            }
        }
        LaunchedEffect(active) {
            while (active && isActive) {
                recorder.checkActive()
                delay(250)
            }
        }
        val issue = recorder.issue
        LaunchedEffect(issue) { if (issue != null && permitted()) shown = true }
        if (active && !shown && permitted()) {
            Text(stringResource(if (status.saving) R.string.record_saving else R.string.record_buffer),
                color = Color.White, style = VortXTheme.type.label, modifier = Modifier.align(Alignment.TopEnd)
                    .padding(top = 64.dp, end = 18.dp).background(Color.Black.copy(alpha = 0.8f), VortXShapes.pill)
                    .padding(horizontal = 12.dp, vertical = 6.dp).semantics { liveRegion = LiveRegionMode.Polite })
        }
        if (shown && permitted()) {
            val close = { shown = false }
            GuideDialog(close) {
                val state by engine.state.collectAsStateWithLifecycle()
                Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    RecordHeading(tv, stringResource(R.string.record_controls), close)
                    if (issue != null) RecordNotice(stringResource(when (issue) {
                        LiveRecordIssue.FULL -> R.string.record_full
                        LiveRecordIssue.CHANGED -> R.string.record_changed
                        LiveRecordIssue.STALLED -> R.string.record_stalled
                        LiveRecordIssue.UNAVAILABLE -> R.string.record_unavailable
                    }))
                    if (!active) {
                        Text(stringResource(R.string.record_consent), style = VortXTheme.type.body)
                        Text(stringResource(R.string.record_scope), style = VortXTheme.type.body)
                        var allowed by remember { mutableStateOf(false) }
                        RecordAction(tv, stringResource(R.string.record_permission), allowed) { allowed = !allowed }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            RecordAction(tv, stringResource(R.string.record_enable), enabled = allowed) {
                                if (allowed && permitted()) recorder.begin(false)
                            }
                            RecordAction(tv, stringResource(R.string.record_now), enabled = allowed) {
                                if (allowed && permitted()) recorder.begin(true)
                            }
                        }
                    } else {
                        if (status.bufferMs == 0L) RecordNotice(stringResource(R.string.record_starting))
                        else {
                            Text(stringResource(R.string.record_duration, status.bufferMs / 60_000, status.bufferMs / 1000 % 60),
                                style = VortXTheme.type.body)
                            if (status.saved > 0) RecordNotice(stringResource(R.string.record_saved))
                            if (status.conflict) RecordNotice(stringResource(R.string.record_overlap))
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                RecordAction(tv, stringResource(if (state.isPaused) R.string.record_resume else R.string.record_pause)) {
                                    if (permitted()) play(state.isPaused)
                                }
                                for ((label, delta) in listOf(R.string.record_rewind to -30_000L,
                                    R.string.record_forward to 30_000L, R.string.record_return to null)) {
                                    RecordAction(tv, stringResource(label), enabled = recorder.target(delta) != null) {
                                        recorder.target(delta)?.let {
                                            seek(it)
                                            if (delta == null) play(true)
                                        }
                                    }
                                }
                            }
                            RecordAction(tv, stringResource(if (status.saving) R.string.record_finish else R.string.record_now),
                                selected = status.saving) { recorder.save(!status.saving) }
                        }
                        RecordAction(tv, stringResource(R.string.record_disable)) { recorder.stop(); close() }
                    }
                }
            }
        }
        val show: () -> Unit = { if (permitted()) shown = true }
        show
    }
}
