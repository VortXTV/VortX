package com.vortx.android.player

/**
 * Confined to the engine's player looper or MPV clock lock. A command invalidates the old
 * presentation immediately. Completion and the clock it proves must be published together.
 */
internal class PlaybackSeekReceipt {
    private var revision = 0L
    private var targetMs: Long? = null
    private var moved = false
    private var restarted = false
    private var firstPoll: Long? = null
    var landingMs: Long? = null
        private set

    fun reset(): Long {
        targetMs = null
        moved = false
        restarted = false
        firstPoll = null
        landingMs = null
        return ++revision
    }

    fun begin(target: Long? = null): Long {
        reset()
        targetMs = target
        return revision
    }

    private fun owns(state: PlayerState) = state.seekPending && state.seekRevision == revision

    fun moving(state: PlayerState) {
        if (!owns(state)) return
        moved = true
        restarted = false
        firstPoll = null
    }

    fun mpvRestart(state: PlayerState) {
        if (owns(state) && moved) restarted = true
    }

    // Native relative seeks can land on a keyframe. Read the settled clock, never the request.
    fun needsMpvClock(state: PlayerState) = owns(state) && restarted

    fun media3Ready(state: PlayerState, positionMs: Long, rendered: Boolean = false, poll: Boolean = false): Boolean {
        val target = targetMs ?: return false
        if (!owns(state) || positionMs < 0L) return false
        if (kotlin.math.abs(positionMs - target) <= 2_000L && (moved || rendered)) {
            landingMs = positionMs
            return true
        }
        // A fully buffered seek can skip BUFFERING. A single masked currentPosition is not a receipt.
        if (!poll) return false
        val first = firstPoll
        firstPoll = positionMs.takeIf { it >= target && it - target <= 5_000L }
        if (first == null || positionMs <= first || positionMs - first > 5_000L) return false
        landingMs = first
        return true
    }
}

/** Use the latest accepted command as an input cursor only. Playback history still needs a real landing. */
internal fun PlayerState.followUpSeekMs(deltaMs: Long): Long? =
    if (seekPending && seekTargetMs != null) boundedSeekBy(seekTargetMs, deltaMs, durationMs) else null

internal fun boundedSeekBy(positionMs: Long, deltaMs: Long, durationMs: Long): Long {
    val end = if (durationMs > 0) durationMs else Long.MAX_VALUE
    val start = positionMs.coerceIn(0L, end)
    return start + deltaMs.coerceIn(-start, end - start)
}
