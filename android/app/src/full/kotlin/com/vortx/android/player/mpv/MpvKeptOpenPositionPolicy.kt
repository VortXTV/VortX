package com.vortx.android.player.mpv

/**
 * For an armed file only. At a truncated end mpv can seek itself to the advertised duration, even
 * restarting from cache before time-pos arrives. Only an accepted app command owns its first SEEK.
 * Subsequent native seeks need a clean restart, and the last half-second is never progress for them.
 * The player serialises commands and FIFO events under prefetchLock and resets on each load.
 */
internal class MpvKeptOpenPositionPolicy {
    private enum class Phase { PLAYING, EXPECTING_APP_SEEK, APP_SEEK, NATIVE_SEEK }
    private var phase = Phase.PLAYING

    fun reset() { phase = Phase.PLAYING }
    fun commandAccepted() { phase = Phase.EXPECTING_APP_SEEK }

    fun observeSeek() {
        phase = if (phase == Phase.EXPECTING_APP_SEEK) Phase.APP_SEEK else Phase.NATIVE_SEEK
    }

    val awaitingRestart: Boolean get() = phase == Phase.NATIVE_SEEK

    fun observeRestart(settled: Boolean) {
        if (phase == Phase.NATIVE_SEEK && settled) phase = Phase.PLAYING
    }

    fun validPosition(position: Double): Boolean = position.isFinite() && position >= 0.0

    fun delivers(position: Double, duration: Double?, settled: Boolean, knownDurationMs: Long = 0L): Boolean {
        if (!validPosition(position)) return false
        if (phase == Phase.EXPECTING_APP_SEEK || phase == Phase.APP_SEEK) return true
        if (!settled || phase == Phase.NATIVE_SEEK) return false
        val end = duration?.takeIf { it.isFinite() && it > 0.0 }
            ?: knownDurationMs.takeIf { it > 0L }?.div(1000.0)
            ?: return true
        return position < end - 0.5
    }
}
