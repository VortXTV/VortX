package com.vortx.android.player

import com.vortx.android.party.WatchPartyClientSession.UiState.Phase

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RepeatedBufferingWindowTest {
    @Test fun idleRoomDoesNotDisableOrdinaryPlaybackAndLiveStateOverridesOldSample() {
        for (phase in listOf(null, Phase.IDLE, Phase.CLOSED, Phase.FAILED)) {
            assertTrue(canObserveLocalBuffering(phase, false))
            assertFalse(canObserveLocalBuffering(phase, true))
        }
        for (phase in listOf(Phase.CONNECTED, Phase.CONNECTING)) assertFalse(canObserveLocalBuffering(phase, false))
        val sample = PlayerState(positionMs = 5_000, durationMs = 120_000, isBuffering = true,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        assertTrue(sample.confirmsStarvation(sample))
        for (live in listOf(sample.copy(seekPending = true), sample.copy(isBuffering = false),
            sample.copy(positionMs = 7_000L), sample.copy(positionMs = 4_999L), sample.copy(seekRevision = 1L),
            sample.copy(seekLoad = 2L), sample.copy(hasEnded = true))) assertFalse(live.confirmsStarvation(sample))
    }

    private fun sample(
        window: RepeatedBufferingWindow, tick: Int, pos: Long = tick * 160L,
        waiting: Boolean = true, speed: Float = 1f, shift: Int = 0,
    ) = window.record((tick + shift) * 1_000L, pos, waiting, speed)

    @Test fun repeatedBuffersSurviveBriefProgress() {
        val window = RepeatedBufferingWindow()
        for (i in 0..36) assertEquals(i == 36, sample(window, i, i / 6 * 1_000L, i % 6 != 1))
        for (i in 37..45) assertFalse(sample(window, i))
    }

    @Test fun firstFrameIsRequiredAndSamplesCannotCrossTransportBoundaries() {
        val good = PlayerState(positionMs = 5_000, durationMs = 120_000,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        assertTrue(good.canSampleRepeatedBuffering())
        assertTrue(good.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            .canSampleRepeatedBuffering())
        for (s in listOf(good.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
            good.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE),
            good.copy(seekPending = true), good.copy(hasError = true), good.copy(hasEnded = true),
            good.copy(isPaused = true), good.copy(durationMs = 0), good.copy(positionMs = 113_000))) {
            assertFalse(s.canSampleRepeatedBuffering())
        }
        for (cause in 0..5) {
            val window = RepeatedBufferingWindow()
            for (i in 0..35) assertFalse(sample(window, i))
            if (cause == 0) window.reset()
            assertFalse(sample(window, 36, when (cause) { 1 -> 10; 2 -> 60_000; else -> 6_000 },
                speed = if (cause == 3) 1.5f else 1f, shift = if (cause == 4) 10 else if (cause == 5) -5 else 0))
        }
    }

    @Test fun sparseOrHealthyBuffersAndSingleFreezesAreNotPersistentStarvation() {
        for (rate in listOf(0.25f, 0.5f, 1f, 1.75f, 2f)) {
            val window = RepeatedBufferingWindow()
            for (i in 0..100) assertFalse(sample(window, i, (i * 1_000 * rate).toLong(), speed = rate))
        }
        val window = RepeatedBufferingWindow()
        for (i in 0..80) assertFalse(sample(window, i, 1_000, i > 2))
        window.reset()
        for (i in 0..80) assertFalse(sample(window, i, waiting = i % 4 == 0))
        window.reset()
        for (i in 0..36) assertFalse(sample(window, i, waiting = i != 36))
        assertTrue(sample(window, 37))
    }
}
