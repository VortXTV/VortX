package com.vortx.android.usenet

/**
 * Decides when a playing usenet release has really played. One progress point proves nothing: the player
 * flushes a last point when it closes, even for a source that never showed a frame, and the first point of a
 * resumed source is only where it was asked to start. A release counts as played once a later point from the
 * same source is at least [ADVANCE_MS] past that source's first point. Answers yes once per source; a new
 * source (a failover or another episode) starts again.
 */
class UsenetPlayedLatch<S : Any> {
    private var source: S? = null
    private var firstMs = 0L
    private var proved = false

    /** True exactly once per source: on the point that proves it played. */
    @Synchronized
    fun progress(source: S, positionMs: Long): Boolean {
        if (this.source !== source) {
            this.source = source
            firstMs = positionMs
            proved = false
            return false
        }
        if (proved || positionMs - firstMs < ADVANCE_MS) return false
        proved = true
        return true
    }

    companion object {
        /** Real playback past the first point. Progress ticks while playing are 5 s apart. */
        const val ADVANCE_MS = 2_000L
    }
}
