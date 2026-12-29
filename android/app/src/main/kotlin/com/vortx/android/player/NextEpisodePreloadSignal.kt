package com.vortx.android.player

import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull

/** One accepted episode owns this signal. It never carries a link, position or permission across a wait. */
internal class NextEpisodePreloadSignal {
    private val changes = Channel<Unit>(Channel.CONFLATED)

    fun wake() { changes.trySend(Unit) }

    /** A new frame or source wakes the normal checks early without advancing or delaying history writes. */
    suspend fun awaitReport(reportAtMs: Long, nowMs: () -> Long): Boolean {
        val remaining = reportAtMs - nowMs()
        if (remaining <= 0L) return true
        return withTimeoutOrNull(remaining) { changes.receive() } == null || nowMs() >= reportAtMs
    }
}

internal enum class NextEpisodeWindow { WAITING, SOURCES, VIDEO }

/** Wake only on entry or re-entry, including a seek or a resume from a long pause. */
internal fun PlayerState.nextEpisodeWindow(): NextEpisodeWindow = when {
    isPaused || !hasPlaybackReceipt() -> NextEpisodeWindow.WAITING
    NextEpisodePreloadPolicy.isTransportRewarmEligible(positionMs, durationMs) -> NextEpisodeWindow.VIDEO
    NextEpisodePreloadPolicy.isCommitted(positionMs, durationMs) -> NextEpisodeWindow.SOURCES
    else -> NextEpisodeWindow.WAITING
}
