package com.vortx.android.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.mediaserver.MediaServerPlayback
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** The More menu owns one explicit read. Closing it or changing sources retires even a delayed result. */
internal class JellyfinProgressChoice(
    private val lease: MediaServerPlayback,
    private val playback: () -> PlayerState?,
    private val captureSource: () -> (() -> Boolean)?,
    private val seek: (Long) -> Unit,
) {
    private class Check(val durationMs: Long, val current: () -> Boolean)
    private val pending = AtomicReference<Check?>(null)
    private var job: Job? = null
    private var answer by mutableStateOf<JellyfinProgress?>(null)
    var loading by mutableStateOf(false)
        private set

    private fun activeState() = playback()?.takeIf { state ->
        !state.hasEnded && !state.hasError && state.engineFallbackReason == null &&
            (state.startupEvidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
                state.startupEvidence == PlaybackStartupEvidence.SAME_MEDIA_REMOUNT) &&
            lease.canCheckProgress(state.durationMs)
    }

    fun available() = activeState() != null

    fun check(scope: CoroutineScope): Boolean {
        val state = activeState() ?: return false
        val check = Check(state.durationMs, captureSource() ?: return false)
        if (!check.current() || !pending.compareAndSet(null, check)) return false
        loading = true
        job = scope.launch {
            val result = lease.checkProgress(check.durationMs) { pending.get() === check && check.current() }
            if (pending.get() === check) {
                answer = result?.takeIf { current(check) }
                loading = false
            }
        }
        return true
    }

    private fun current(check: Check) = pending.get() === check && check.current() &&
        activeState()?.durationMs == check.durationMs

    fun preview(): JellyfinProgress? {
        val check = pending.get() ?: return null
        return answer?.takeIf { current(check) }
    }

    fun canSeek(preview: JellyfinProgress, shownPositionMs: Long): Boolean {
        val check = pending.get() ?: return false
        return preview === answer && current(check) && !preview.watched && preview.positionMs in 1L until check.durationMs &&
            shownPositionMs in 0L until check.durationMs && shownPositionMs != preview.positionMs
    }

    /** A forward offer must never become a rewind if playback passed the target before the tap. */
    fun choose(preview: JellyfinProgress, shownPositionMs: Long) {
        if (!canSeek(preview, shownPositionMs)) return
        val live = activeState() ?: return
        if (live.positionMs !in 0L until live.durationMs ||
            preview.positionMs.compareTo(shownPositionMs) != preview.positionMs.compareTo(live.positionMs)) return
        dismiss()
        seek(preview.positionMs)
    }

    fun dismiss() {
        pending.set(null)
        job?.cancel()
        job = null
        loading = false
        answer = null
    }
}
