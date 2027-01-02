package com.vortx.android.player.mpv

import com.vortx.android.player.PlayerState

/**
 * A restart or cache notification may have been lost. Take at most five fresh reads per second
 * while waiting, under the player's load gate. Never infer a rendered frame from this clock.
 */
internal class MpvBufferingRecovery {
    private var sampledAt: Long? = null
    private var previousSeconds: Double? = null

    fun reset() {
        sampledAt = null
        previousSeconds = null
    }

    fun moving(state: PlayerState, nowMs: Long, settledClock: () -> Double?): Boolean {
        if (!state.isBuffering || state.isPaused || state.seekPending || state.hasEnded || state.hasError ||
            state.engineFallbackReason != null) {
            reset()
            return false
        }
        val interval = sampledAt?.let { nowMs - it }
        if (interval != null && interval in 0L until 200L) return false
        val previous = previousSeconds
        sampledAt = nowMs
        val position = settledClock()?.takeIf { it.isFinite() && it >= 0.0 }
        previousSeconds = position
        // Match the startup clock limits: a discontinuity or a long gap starts a new pair.
        if (previous == null || position == null || interval == null || interval !in 200L..2_000L ||
            position <= previous || position - previous > interval * 0.004 + 0.25) return false
        reset()
        return true
    }
}
