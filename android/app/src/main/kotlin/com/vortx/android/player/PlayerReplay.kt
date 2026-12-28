package com.vortx.android.player

import android.os.SystemClock
import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.model.TrackPreferences
import kotlinx.coroutines.delay

internal data class PlayerReplay(
    val menu: ReplayMenu?,
    val scrubbing: MutableState<Boolean>,
    val looping: Boolean,
    val rewindInput: RewindInput? = null,
)

/** Only explicit transport gestures pass through this input. A chapter or an engine seek never does. */
internal class RewindInput {
    var capture: (() -> (() -> Unit)?)? = null
    private var last: Pair<Long, PlayerTrack>? = null

    fun manual(seek: () -> Unit) {
        val accepted = capture?.invoke()
        seek()
        accepted?.invoke()
    }

    fun rememberTrack(load: Long, track: PlayerTrack) {
        last = load to track.copy(selected = false)
    }

    fun previous(load: Long) = last?.takeIf { it.first == load }?.second

    /** Freeze the selection receipt and track before seeking. Never substitute a new track on landing. */
    fun prepare(engine: PlayerEngine, load: Long, preferences: TrackPreferences, allowed: () -> Boolean):
        (() -> ReplayCaption?)? {
        fun track(): PlayerTrack? {
            if (engine.hasUnlistedPrimarySubtitle || engine.state.value.subtitleTracks.any { it.selected }) return null
            return replayCandidate(engine.replaySubtitleTracks(), preferences, previous(load))
        }
        val before = engine.state.value
        if (before.seekLoad != load || !allowed() || !before.seekPending && !before.hasPlaybackReceipt()) return null
        val original = engine.captureSubtitleSelection() ?: return null
        val chosen = if (engine.hasTemporarySubtitle) null else track() ?: return null
        return {
            val after = engine.state.value
            if (chosen == null || after.seekLoad != load || !after.hasPlaybackReceipt() || !allowed() ||
                !engine.isSubtitleSelectionCurrent(original) || track() != chosen) null
            else engine.showReplaySubtitle(chosen, original)
        }
    }
}

internal fun replayCandidate(tracks: List<PlayerTrack>, preferences: TrackPreferences, previous: PlayerTrack?): PlayerTrack? {
    if (tracks.isEmpty()) return null
    val eligible = tracks.filterNot {
        it.selected || it.forced || it.disposition.commentary || it.title.contains("forced", ignoreCase = true)
    }
    return eligible.singleOrNull { it == previous }
        ?: TrackSelector.preferredCaption(eligible, preferences, allowForcedFallback = false)
}

internal class ReplayMenu(
    val owner: Any,
    val startMs: Long?,
    val endMs: Long?,
    val captionsOnMute: Boolean,
    val hasCaptions: Boolean,
    val backward: Boolean,
    val forward: Boolean,
    val enabled: (ReplayAction) -> Boolean,
    val pick: (ReplayAction) -> Boolean,
    val rewind: Boolean? = null,
)

/** Same source/engine and local seek path as the transport. No account preference or tracker writes. */
@Composable
internal fun rememberPlayerReplay(
    engine: PlayerEngine,
    key: PlayerPlaybackSessionKey,
    state: PlayerState,
    sheet: MutableState<ControlSheet>,
    preferences: TrackPreferences,
    rewindInput: RewindInput,
    rewindSettings: CaptionSettings?,
    eligible: Boolean,
    muted: Boolean,
    automaticTails: List<LongRange>,
    canIssue: () -> Boolean,
    captionsReady: () -> Boolean,
    gestureSeek: () -> Boolean,
    wantsPlayback: () -> Boolean,
    seek: (Long) -> Unit,
): PlayerReplay? {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    if (!eligible || !phase.isAtLeast(Lifecycle.State.RESUMED) || !state.startupEvidence.canPrepareQualityMenu ||
        state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY || state.durationMs <= 0) return null

    val load = state.seekLoad
    val session = remember(key, engine, load) { ReplaySession() }
    DisposableEffect(session) { onDispose { session.close() } }
    val scrubbing = remember(session) { mutableStateOf(false) }
    var status by remember(session) { mutableStateOf(session.status) }
    val context = LocalContext.current
    val latestTails by rememberUpdatedState(automaticTails)
    fun valid() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && canIssue() && engine.canReplay(load)
    fun clock(): ReplayClock {
        val live = engine.state.value
        return ReplayClock(engine.currentPositionMs, live.durationMs, live.seekRevision, live.seekTargetMs,
            live.seekLandingMs, live.seekPending, live.isPaused || !wantsPlayback(), live.isBuffering,
            scrubbing.value || gestureSeek(), SystemClock.elapsedRealtime(), latestTails)
    }
    fun visible() = engine.hasUnlistedPrimarySubtitle || engine.state.value.subtitleTracks.any { it.selected }
    fun candidate(previous: PlayerTrack? = null) = replayCandidate(engine.replaySubtitleTracks(), preferences, previous)
    val rewindEnabled = rewindSettings?.looks?.captionsOnRewind == true
    fun rewindTrack() = if (!captionsReady() || visible()) null else candidate(rewindInput.previous(load))
    val capture by rememberUpdatedState<() -> (() -> Unit)?>(capture@{
        val borrow = rewindInput.prepare(engine, load, preferences) {
            valid() && rewindSettings?.rewindCaptionsEnabled() == true && captionsReady()
        } ?: return@capture null
        val before = clock()
        return@capture {
            val after = engine.state.value
            if (after.seekLoad == load && after.durationMs == before.durationMs && after.seekRevision == before.revision + 1) {
                session.userSeek(before, after.seekRevision, after.seekTargetMs, borrow)
                status = session.status
            }
        }
    })
    DisposableEffect(session, rewindInput, rewindEnabled) {
        if (rewindEnabled) rewindInput.capture = { capture() }
        onDispose {
            rewindInput.capture = null
            session.cancelRewind()
            status = session.status
        }
    }
    val commands = ReplayCommands(
        seek = seek@{ target ->
            if (!valid()) return@seek null
            val before = engine.state.value
            if (!before.hasPlaybackReceipt() || before.seekLoad != load || target !in 0 until before.durationMs)
                return@seek null
            seek(target)
            val after = engine.state.value
            after.seekRevision.takeIf { after.seekLoad == load && it != before.seekRevision }
        },
        captions = pick@{
            if (!valid() || !captionsReady()) return@pick null
            val original = engine.captureSubtitleSelection() ?: return@pick null
            // Preserve active embedded, dual, downloaded and app-drawn captions without touching their slots.
            if (visible()) ReplayCaption({ engine.isSubtitleSelectionCurrent(original) && visible() }, {})
            else engine.showReplaySubtitle(candidate() ?: return@pick null, original)
        },
        step = { back -> valid() && engine.stepFrame(back) },
        toggleRewind = {
            val saved = rewindSettings != null && (rewindEnabled || rewindTrack() != null) &&
                rewindSettings.setRewindCaptions(!rewindEnabled)
            if (saved && rewindEnabled) session.cancelRewind()
            saved
        },
    )

    fun unavailable() = Toast.makeText(context, R.string.player_replay_unavailable, Toast.LENGTH_SHORT).show()
    val tick by rememberUpdatedState {
        if (load != engine.state.value.seekLoad || !valid()) {
            session.cancel()
        } else {
            session.advance(clock(), muted, commands)
            if (session.status.failed && !status.failed) unavailable()
        }
        status = session.status
    }
    // Rewinds use the existing landing and progress events, plus one timeout for a lost receipt.
    LaunchedEffect(session, status.rewindDeadlineMs) {
        val deadline = status.rewindDeadlineMs ?: return@LaunchedEffect
        delay((deadline - SystemClock.elapsedRealtime()).coerceAtLeast(0L))
        tick()
    }
    // A short loop needs a finer clock than the one-second progress publisher. Idle tools never poll.
    LaunchedEffect(session, status, automaticTails, muted, state.seekRevision, state.seekPending, state.isPaused, state.isBuffering,
        state.subtitleTracks, state.durationMs, state.seekLandingMs, scrubbing.value, gestureSeek(),
        status.rewindUntilMs?.let { state.positionMs >= it }) {
        if (status.active || status.startMs != null) tick()
        while (status.followClock && (status.pending || !state.isPaused && !state.isBuffering)) {
            delay(125)
            tick()
        }
    }
    val opening = sheet.value == ControlSheet.MORE || sheet.value == ControlSheet.REPLAY
    val menu = if (!opening || status.closed || !valid()) null else {
        val replaySheet = sheet.value == ControlSheet.REPLAY
        val ready = replaySheet && captionsReady()
        val showing = ready && visible()
        val tracks = if (ready && !showing) engine.replaySubtitleTracks() else emptyList()
        val available = showing || replayCandidate(tracks, preferences, null) != null
        val canRewind = replaySheet && rewindSettings != null && (rewindEnabled ||
            !showing && (available || replayCandidate(tracks, preferences, rewindInput.previous(load)) != null))
        val at = clock()
        ReplayMenu(
            session, status.startMs, status.endMs, status.captionsOnMute, available,
            rewind = rewindEnabled.takeIf { canRewind },
            backward = replaySheet && state.isPaused && engine.canStepFrame(true),
            forward = replaySheet && state.isPaused && engine.canStepFrame(false),
            enabled = { session.enabled(it, at) },
            pick = pick@{ action ->
                if (sheet.value != ControlSheet.REPLAY || !valid()) return@pick false
                val picked = session.pick(action, clock(), commands)
                status = session.status
                if (!picked) unavailable()
                else if (action == ReplayAction.START || action == ReplayAction.END) {
                    val start = formatTime(requireNotNull(status.startMs))
                    val text = status.endMs?.let { context.getString(R.string.player_replay_range, start, formatTime(it)) }
                        ?: context.getString(R.string.player_replay_first, start)
                    Toast.makeText(context, text, Toast.LENGTH_SHORT).show()
                }
                picked
            },
        )
    }
    return PlayerReplay(menu, scrubbing, status.endMs != null, rewindInput)
}
