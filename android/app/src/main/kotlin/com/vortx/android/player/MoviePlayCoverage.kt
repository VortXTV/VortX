package com.vortx.android.player

/**
 * A watch receipt can also result from seeking to the credits and leaving. Veto those receipts
 * unless this decoder actually presented most of the movie. No time samples leave the player.
 */
internal class MoviePlayCoverage {
    private var mount: Any? = null
    private var load = 0L
    private var duration = 0L
    private var seek = 0L
    private var previous = -1L
    private var sampledAt = 0L
    private var coveredUntil = 0L
    private var played = 0L
    private var elapsed = 0L

    val observe: (Any, PlayerState?) -> Unit = { source, state -> sample(source, state, System.nanoTime() / 1_000_000L) }

    fun sample(source: Any, state: PlayerState?, nowMs: Long) {
        if (mount !== source || (state != null && (load != state.seekLoad ||
                state.durationMs > 0L && kotlin.math.abs(state.durationMs - duration) > duration / 100))) {
            mount = source
            load = state?.seekLoad ?: 0L
            duration = 0L
            played = 0L
            elapsed = 0L
            coveredUntil = 0L
            previous = -1L
        }
        if (state == null || state.isPaused || !state.hasPlaybackReceipt() ||
            state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY || state.durationMs !in 1..86_400_000L ||
            state.positionMs !in 0..state.durationMs) {
            previous = -1L
            return
        }
        duration = maxOf(duration, state.durationMs)
        val position = state.positionMs
        // An unrelated Compose redraw is not a fresh decoder tick.
        if (position == previous && state.seekRevision == seek) return
        val interval = nowMs - sampledAt
        // Never bridge an explicit seek, a long suspension or an implausible jump. A rewind cannot
        // claim a second copy of a previously presented interval.
        if (previous >= 0 && state.seekRevision == seek && interval in 1..10_000 &&
            position - previous in 1..(4 * interval + 250)) {
            played += (position - maxOf(previous, coveredUntil)).coerceAtLeast(0)
            coveredUntil = maxOf(coveredUntil, position)
            elapsed += interval
        }
        previous = position
        sampledAt = nowMs
        seek = state.seekRevision
    }

    fun qualifies() = duration > 0 && played * 10 >= duration * 9 && played <= 4 * elapsed + 500
}
