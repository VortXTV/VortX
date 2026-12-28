package com.vortx.android.player

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.Resources
import android.os.PersistableBundle
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.vortx.android.R
import com.vortx.android.profile.ProfileStore
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.delay

/** One holder spans connecting and publication, but never an engine fallback, source or episode switch. */
@Composable
internal fun rememberPlaybackProblem(
    holder: AtomicReference<PlayerEngine?>, owner: PlaybackOwnerToken?, engine: PlayerEngine?,
    tv: Boolean, sheets: PlayerSheetState, enabled: Boolean, privatePlayback: Boolean,
): PlaybackProblemUi? {
    val activity = LocalContext.current.findActivity() ?: return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    fun foreground() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && !activity.isInPictureInPictureMode
    fun eligible(): Boolean {
        val store = ProfileStore.sharedOrNull() ?: return false
        return !store.needsPicker && allowsPlaybackProblem(store.active?.isKids, privatePlayback, foreground(),
            ownerActive = owner?.isActive == true)
    }
    if (!enabled || privatePlayback || owner?.isActive != true) return null
    val problem = remember(holder, lifecycle, owner, activity, tv) { PlaybackProblemUi(tv, holder, ::eligible) }
    var resumed by remember(problem) { mutableStateOf(foreground()) }
    DisposableEffect(problem) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE || !foreground()) problem.discard()
            resumed = foreground()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            problem.retire()
        }
    }
    if (!resumed || !eligible()) {
        SideEffect { problem.discard() }
        return null
    }
    SideEffect { problem.bind(engine) }
    ObserveProblem(problem, sheets)
    return problem
}

@Composable
private fun ObserveProblem(problem: PlaybackProblemUi, sheets: PlayerSheetState) {
    LaunchedEffect(problem, problem.mode) {
        while (problem.mode == PlaybackProblemUi.Mode.ACTIVE) {
            delay(1_000L)
            problem.tick()
        }
    }
    if (problem.open) ProblemDialog(problem, sheets)
}

internal class PlaybackProblemUi(
    val tv: Boolean,
    private val holder: AtomicReference<PlayerEngine?>,
    private val eligible: () -> Boolean,
) {
    enum class Mode {
        IDLE, ACTIVE, REPORT;

        fun showsShortcut(controlsVisible: Boolean) = this == ACTIVE || (this == REPORT && controlsVisible)
    }
    private var engine: PlayerEngine? = null
    private var retired = false
    private var local = true
    private var failed = false
    private fun admitted() = !retired && local && eligible() && (engine == null || holder.get() === engine)
    private val timeline = PlaybackProblem(::admitted)
    var mode by mutableStateOf(Mode.IDLE)
        private set
    var open by mutableStateOf(false)
        private set
    var elapsed by mutableStateOf(0)
        private set
    var marks by mutableStateOf(0)
        private set
    var lastMark by mutableStateOf<Int?>(null)
        private set
    var rows by mutableStateOf<List<ProblemPoint>>(emptyList())
        private set
    val action get() = when (mode) {
        Mode.IDLE -> R.string.playback_problem_start
        Mode.ACTIVE -> R.string.playback_problem_active
        Mode.REPORT -> R.string.playback_problem_report
    }

    fun bind(published: PlayerEngine?) {
        if (engine !== published) {
            if (engine != null) discard()
            engine = published
            if (mode == Mode.ACTIVE) tick()
        }
    }

    fun localPlayback(available: Boolean) {
        if (local == available) return
        local = available
        if (!available) discard()
    }

    fun updateFailure(error: Boolean) {
        failed = error
        if (mode == Mode.REPORT && !timeline.belongsTo(engine?.state?.value?.seekLoad)) discard()
        if (mode == Mode.ACTIVE) tick()
    }

    @androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])
    private fun reading(decoder: ProblemDecoder? = null): ProblemReading {
        val mounted = engine ?: return ProblemReading()
        val state = mounted.state.value
        return ProblemReading(
            player = if (mounted is ExoPlayerEngine) ProblemPlayer.PLATFORM else ProblemPlayer.BUILT_IN,
            positionMs = state.positionMs, bufferedMs = state.bufferedPositionMs, startup = state.startupEvidence,
            paused = state.isPaused, buffering = state.isBuffering, seeking = state.seekPending,
            seek = state.seekRevision, load = state.seekLoad, error = state.hasError || failed,
            ended = state.hasEnded, decoder = decoder,
        )
    }

    fun show() {
        if (!admitted() || !timeline.belongsTo(engine?.state?.value?.seekLoad)) return discard()
        open = true
    }
    fun close() { open = false }
    fun start() {
        if (open && admitted() && mode == Mode.IDLE && timeline.start(SystemClock.elapsedRealtime(), reading())) {
            mode = Mode.ACTIVE
            close()
        }
    }

    fun tick(decoder: ProblemDecoder? = null) {
        if (!admitted()) return discard()
        if (mode != Mode.ACTIVE) return
        timeline.sample(SystemClock.elapsedRealtime(), reading(decoder))
        publish()
    }

    fun mark() {
        if (!admitted()) return discard()
        if (mode != Mode.ACTIVE) return
        timeline.mark(SystemClock.elapsedRealtime(), reading())
        publish()
    }

    fun stop() {
        if (!admitted()) return discard()
        if (mode != Mode.ACTIVE) return
        timeline.stop(SystemClock.elapsedRealtime(), reading())
        publish()
        if (mode == Mode.REPORT) show()
    }

    private fun publish() {
        elapsed = timeline.elapsedMs / 1_000
        marks = timeline.markCount
        lastMark = timeline.lastMarkMs
        if (!timeline.recording) {
            rows = timeline.report() ?: return discard()
            mode = Mode.REPORT
        }
    }

    fun discard() {
        timeline.discard()
        close()
        rows = emptyList()
        elapsed = 0
        marks = 0
        lastMark = null
        mode = Mode.IDLE
    }

    fun retire() {
        retired = true
        timeline.retire()
        discard()
        engine = null
    }

    fun key(event: KeyEvent): Boolean {
        if (mode != Mode.ACTIVE || !event.hasNoModifiers() || !admitted()) return false
        val remote = tv && event.keyCode == KeyEvent.KEYCODE_PROG_RED
        val keyboard = event.keyCode == KeyEvent.KEYCODE_R && event.isFromSource(InputDevice.SOURCE_KEYBOARD) &&
            event.device?.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC
        if (!remote && !keyboard) return false
        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) mark()
        return true
    }

    /** Copy the same immutable snapshot and formatter as the visible report. No clipboard on TV. */
    fun copy(context: Context, reviewed: List<ProblemPoint>): Boolean {
        fun current() = !tv && open && mode == Mode.REPORT && reviewed === rows && admitted() &&
            timeline.belongsTo(engine?.state?.value?.seekLoad)
        if (!current()) return false
        return try {
            val text = reviewed.joinToString("\n") { problemLine(context.resources, it) }
            val clip = ClipData.newPlainText(context.getString(R.string.playback_problem_report), text)
            clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
            val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return false
            if (!current()) return false
            clipboard.setPrimaryClip(clip)
            true
        } catch (_: RuntimeException) {
            false
        }
    }
}

@Composable
internal fun PlaybackProblemSignals(problem: PlaybackProblemUi, state: PlayerState) {
    // Observe transport transitions immediately. Ordinary clock ticks use the one-second sampler.
    LaunchedEffect(problem, state.hasError, state.hasEnded, state.isPaused, state.isBuffering, state.seekPending,
        state.seekRevision, state.seekLoad, state.startupEvidence) { problem.updateFailure(state.hasError) }
}

@Composable
internal fun PlaybackProblemControls(
    problem: PlaybackProblemUi?, modifier: Modifier = Modifier, focus: FocusRequester? = null,
) {
    if (problem == null) return
    val target = if (focus != null) Modifier.focusRequester(focus) else Modifier
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
        if (problem.mode == PlaybackProblemUi.Mode.ACTIVE) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                val mark = if (problem.marks < PlaybackProblem.MAX_MARKS) R.string.playback_problem_mark
                    else R.string.playback_problem_full
                ProblemAction(stringResource(mark, formatTime(problem.elapsed * 1_000L)), target) {
                    if (problem.marks < PlaybackProblem.MAX_MARKS) problem.mark() else problem.show()
                }
                ProblemAction(stringResource(R.string.playback_problem_stop)) { problem.stop() }
            }
            problem.lastMark?.let { offset ->
                Text(stringResource(R.string.playback_problem_marked, problem.marks, formatTime(offset.toLong())),
                    color = Color.White, fontSize = 14.sp, modifier = Modifier
                        .background(Color.Black.copy(.9f), RoundedCornerShape(8.dp)).padding(5.dp)
                        .semantics { liveRegion = LiveRegionMode.Polite })
            }
        } else ProblemAction(stringResource(problem.action), target) { problem.show() }
    }
}

@Composable
private fun ProblemAction(label: String, modifier: Modifier = Modifier, onClick: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    Box(modifier.heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
        .background(if (focused) Color.White else Color(0xFF292A30), RoundedCornerShape(12.dp))
        .clickable(role = Role.Button, onClick = onClick).padding(horizontal = 14.dp, vertical = 10.dp),
        contentAlignment = Alignment.Center) {
        Text(label, color = if (focused) Color.Black else Color.White, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
    }
}

@Composable
private fun ProblemDialog(problem: PlaybackProblemUi, sheets: PlayerSheetState) {
    val origin = remember(problem, sheets) { sheets.page }
    // Back dismisses only the dialog. Explicit completion also leaves its invoking sheet.
    fun finish(action: () -> Unit) {
        action()
        if (!problem.open && sheets.page === origin && origin.sheet != ControlSheet.NONE) sheets.value = ControlSheet.NONE
    }
    val context = LocalContext.current
    val reviewed = problem.rows
    var copied by remember(reviewed) { mutableStateOf<Boolean?>(null) }
    val closeFocus = remember { FocusRequester() }
    Dialog(onDismissRequest = problem::close, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        LaunchedEffect(problem.mode) {
            if (problem.tv) {
                withFrameNanos { }
                try { closeFocus.requestFocus() } catch (_: IllegalStateException) { /* Already dismissed. */ }
            }
        }
        LazyColumn(
            Modifier.playerSheetBackKeys(problem, problem::close)
                .windowInsetsPadding(WindowInsets.safeDrawing).padding(16.dp)
                .widthIn(max = 640.dp).fillMaxWidth().heightIn(max = 560.dp)
                .background(Color(0xFF131418), RoundedCornerShape(20.dp)).padding(18.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            item {
                Text(stringResource(problem.action), color = Color.White, fontSize = 21.sp, fontWeight = FontWeight.Bold,
                    modifier = Modifier.semantics { heading() })
            }
            item {
                val detail = when (problem.mode) {
                    PlaybackProblemUi.Mode.IDLE -> stringResource(R.string.playback_problem_consent)
                    PlaybackProblemUi.Mode.ACTIVE -> stringResource(R.string.playback_problem_progress,
                        formatTime(problem.elapsed * 1_000L), problem.marks)
                    PlaybackProblemUi.Mode.REPORT -> stringResource(R.string.playback_problem_summary,
                        formatTime(problem.elapsed * 1_000L), problem.marks)
                }
                Text(detail, color = Color.White, fontSize = 16.sp)
            }
            if (problem.mode != PlaybackProblemUi.Mode.REPORT) item {
                Text(stringResource(if (problem.tv) R.string.playback_problem_remote else R.string.playback_problem_keyboard),
                    color = Color.LightGray, fontSize = 15.sp)
            }
            item {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    ProblemAction(stringResource(R.string.playback_info_close), Modifier.focusRequester(closeFocus)) {
                        finish(problem::close)
                    }
                    when (problem.mode) {
                        PlaybackProblemUi.Mode.IDLE ->
                            ProblemAction(stringResource(R.string.playback_problem_confirm)) { finish(problem::start) }
                        PlaybackProblemUi.Mode.ACTIVE -> {
                            if (problem.marks < PlaybackProblem.MAX_MARKS)
                                ProblemAction(stringResource(R.string.playback_problem_add), onClick = problem::mark)
                            ProblemAction(stringResource(R.string.playback_problem_stop), onClick = problem::stop)
                        }
                        PlaybackProblemUi.Mode.REPORT -> if (!problem.tv) {
                            ProblemAction(stringResource(R.string.playback_problem_copy)) {
                                copied = problem.copy(context, reviewed)
                            }
                        }
                    }
                    if (problem.mode != PlaybackProblemUi.Mode.IDLE)
                        ProblemAction(stringResource(R.string.playback_problem_discard)) { finish(problem::discard) }
                }
            }
            copied?.let { ok -> item {
                Text(stringResource(if (ok) R.string.playback_problem_copied else R.string.playback_problem_copy_failed),
                    color = Color.White, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            } }
            if (reviewed.isNotEmpty()) {
                val marks = reviewed.filter { it.marked }
                if (marks.isNotEmpty()) {
                    item { ProblemHeading(R.string.playback_problem_marks) }
                    items(marks) { ProblemRow(it, problem.tv) }
                }
                item { ProblemHeading(R.string.playback_problem_timeline) }
                items(reviewed) { ProblemRow(it, problem.tv) }
            }
        }
    }
}

@Composable
private fun ProblemHeading(label: Int) {
    Text(stringResource(label), modifier = Modifier.semantics { heading() }, fontWeight = FontWeight.Bold,
        fontSize = 17.sp, color = Color.White)
}

@Composable
private fun ProblemRow(point: ProblemPoint, tv: Boolean) {
    var focused by remember { mutableStateOf(false) }
    val context = LocalContext.current
    Text(problemLine(context.resources, point),
        fontSize = if (tv) 17.sp else 15.sp,
        color = if (focused) Color.Black else Color.White,
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .background(if (focused) Color.White else if (point.marked) Color(0xFF343F52) else Color.Transparent,
                RoundedCornerShape(8.dp))
            .then(if (tv) Modifier.onFocusChanged { focused = it.isFocused }.focusable() else Modifier)
            .padding(8.dp))
}

private fun problemLine(resources: Resources, point: ProblemPoint): String = with(resources) {
    val phase = when (point.phase) {
        ProblemPhase.LOADING -> R.string.playback_problem_loading
        ProblemPhase.PLAYING -> R.string.playback_problem_playing
        ProblemPhase.PAUSED -> R.string.playback_problem_paused
        ProblemPhase.BUFFERING -> R.string.playback_problem_buffering
        ProblemPhase.STALLED -> R.string.playback_problem_stalled
        ProblemPhase.SEEKING -> R.string.playback_problem_seeking
        ProblemPhase.ENDED -> R.string.playback_problem_ended
        ProblemPhase.ERROR -> R.string.playback_problem_error
    }
    fun precise(ms: Int) = "${formatTime(ms.toLong())}.${(ms % 1_000).toString().padStart(3, '0')}"
    buildList {
        add("+${precise(point.offsetMs)}")
        if (point.marked) add(getString(R.string.playback_problem_bookmark))
        if (point.recovered) add(getString(R.string.playback_problem_recovered))
        add(getString(phase))
        point.positionMs?.let { add(getString(R.string.playback_problem_position, precise(it))) }
        point.aheadMs?.let { add(getString(R.string.playback_problem_ahead, it)) }
        point.player?.let { add(if (it == ProblemPlayer.PLATFORM) "Media3" else "VortX Player") }
        point.decoder?.let { add(getString(if (it == ProblemDecoder.HARDWARE)
            R.string.playback_info_hardware else R.string.playback_info_software)) }
    }.joinToString(" · ")
}
