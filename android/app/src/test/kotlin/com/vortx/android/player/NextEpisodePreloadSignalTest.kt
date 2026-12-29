package com.vortx.android.player

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class NextEpisodePreloadSignalTest {
    @Test fun readinessWakesTheCurrentEpisodeWithoutMovingTheHistoryDeadline() = runTest {
        val wake = NextEpisodePreloadSignal()
        val deadline = 5_000L
        val pending = async { wake.awaitReport(deadline) { testScheduler.currentTime } }
        advanceTimeBy(4_700)
        assertFalse(pending.isCompleted)
        repeat(30) { wake.wake() }
        runCurrent()
        assertFalse("readiness is not a history tick", pending.await())
        // One in-flight signal plus at most one queued notification.
        val second = wake.awaitReport(deadline) { testScheduler.currentTime }
        assertFalse(second)
        val third = async { wake.awaitReport(deadline) { testScheduler.currentTime } }
        advanceTimeBy(299L)
        assertFalse(third.isCompleted)
        assertTrue(third.await())
        assertEquals(deadline, testScheduler.currentTime)
    }

    @Test fun newOwnerCannotHearTheOldEpisode() = runTest {
        val old = NextEpisodePreloadSignal()
        val current = NextEpisodePreloadSignal()
        old.wake()
        assertTrue(current.awaitReport(5_000L) { testScheduler.currentTime })
        assertEquals(5_000L, testScheduler.currentTime)
    }

    @Test fun bothEnginesNeedARealReceiptToCrossIntoEitherWindow() {
        for (receipt in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val initial = PlayerState(positionMs = 399_999L, durationMs = 1_000_000L, startupEvidence = receipt)
            assertEquals(NextEpisodeWindow.WAITING, initial.nextEpisodeWindow())
            assertEquals(NextEpisodeWindow.SOURCES, initial.copy(positionMs = 400_000L).nextEpisodeWindow())
            val ready = initial.copy(positionMs = 640_000L)
            assertEquals(NextEpisodeWindow.VIDEO, ready.nextEpisodeWindow())
            for (blocked in listOf(ready.copy(isPaused = true), ready.copy(isBuffering = true),
                ready.copy(hasEnded = true), ready.copy(seekPending = true),
                ready.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))) {
                assertEquals(NextEpisodeWindow.WAITING, blocked.nextEpisodeWindow())
            }
        }
    }
}
