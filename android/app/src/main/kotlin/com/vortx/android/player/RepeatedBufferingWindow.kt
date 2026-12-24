package com.vortx.android.player

import com.vortx.android.party.WatchPartyClientSession.UiState.Phase

/** Sample the already running watchdog. A trickle of frames resets its consecutive freeze timer. */
internal class RepeatedBufferingWindow {
    private data class Sample(val at: Long, val position: Long, val waiting: Boolean)
    private val samples = ArrayDeque<Sample>(37)
    private var rate = 0f

    fun reset() = samples.clear()

    fun record(nowMs: Long, positionMs: Long, buffering: Boolean, speed: Float): Boolean {
        if (!speed.isFinite() || speed <= 0f || positionMs < 0) {
            reset()
            return false
        }
        samples.lastOrNull()?.let { previous ->
            val elapsed = nowMs - previous.at
            val moved = positionMs - previous.position
            if (rate != speed || elapsed !in 1..1_750 || moved < 0 || moved > elapsed * speed + 2_000) reset()
        }
        rate = speed
        if (samples.size == 37) samples.removeFirst()
        samples.addLast(Sample(nowMs, positionMs, buffering))
        if (!buffering || samples.size < 37) return false
        val first = samples.first()
        val elapsed = nowMs - first.at
        if (elapsed < 35_000 || positionMs - first.position >= elapsed * speed / 3 ||
            samples.count { it.waiting } < 19) return false
        if (positionMs - samples.first { it.waiting }.position < 250) return false
        reset()
        return true
    }
}

internal fun PlayerState.canSampleRepeatedBuffering(): Boolean =
    !hasError && !hasEnded && !isPaused && !seekPending && engineFallbackReason == null &&
        startupEvidence.canPrepareQualityMenu && positionMs >= 0 && durationMs > 8_000 && durationMs - positionMs > 8_000

internal fun canObserveLocalBuffering(phase: Phase?, panelOpen: Boolean): Boolean =
    !panelOpen && phase != Phase.CONNECTED && phase != Phase.CONNECTING

internal fun PlayerState.confirmsStarvation(sample: PlayerState): Boolean =
    canSampleRepeatedBuffering() && isBuffering && seekLoad == sample.seekLoad && seekRevision == sample.seekRevision &&
        positionMs >= sample.positionMs && positionMs - sample.positionMs <= 250
