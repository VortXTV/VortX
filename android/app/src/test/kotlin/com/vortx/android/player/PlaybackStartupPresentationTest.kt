package com.vortx.android.player

import org.junit.Assert.*
import org.junit.Test

class PlaybackStartupPresentationTest {
    private val pending = PlaybackStartupEvidence.AWAITING
    private fun evidence(prior: MpvStartupSample?, next: MpvStartupSample, gapMs: Long = 200L) =
        mpvStartupEvidence(prior, next, gapMs)
    private fun video(clock: Double = 1.0) = MpvStartupSample(clock, null, true, true, false, 1920, 1080, false, false)
    private fun audio(clock: Double = 1.0) = MpvStartupSample(clock, clock, false, false, true, 0, 0, false, false)

    @Test fun onlyPlaybackEvidenceCanStartQualityMenuWork() {
        val window = StartupCoverWindow(0)
        assertFalse(window.pending(12_000, pending, true))
        assertFalse(pending.canPrepareQualityMenu)
        assertFalse(PlaybackStartupEvidence.UNAVAILABLE.canPrepareQualityMenu)
        assertTrue(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME.canPrepareQualityMenu)
        assertTrue(PlaybackStartupEvidence.SAME_MEDIA_REMOUNT.canPrepareQualityMenu)
        assertTrue(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK.canPrepareQualityMenu)
        assertTrue(PlaybackStartupEvidence.AUDIO_ONLY.canPrepareQualityMenu)
    }
    @Test fun deadlineDismissalIsNotAnEngineReceiptAndNeverRearms() {
        val window = StartupCoverWindow(100)
        assertTrue(window.pending(100, pending, true))
        assertTrue(window.pending(12_099, pending, true))
        assertFalse(window.pending(12_100, pending, true))
        assertFalse(window.pending(101, pending, true))
        assertEquals(PlaybackStartupEvidence.AWAITING, pending)
    }
    @Test fun actualSettlingAndHealthyRebufferNeverRearmSameAttempt() {
        PlaybackStartupEvidence.entries.filter { it != pending }.forEach { settled ->
            val window = StartupCoverWindow(0)
            assertTrue(window.pending(0, pending, true))
            assertFalse(window.pending(1, settled, true))
            assertFalse(window.pending(2, pending, true))
            assertEquals(settled, settledStartupEvidence(settled, pending))
        }
    }
    @Test fun unknownUnsupportedOrFailedEngineFailsOpenWithoutFrameClaim() {
        assertFalse(StartupCoverWindow(0).pending(0, PlaybackStartupEvidence.UNAVAILABLE, true))
        assertEquals(PlaybackStartupEvidence.UNAVAILABLE,
            settledStartupEvidence(PlaybackStartupEvidence.UNAVAILABLE, PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME))
    }
    @Test fun ownerTransitionCannotResurrectOldAttemptEvenWhenPublicBindingReturns() {
        val window = StartupCoverWindow(0)
        assertTrue(window.pending(0, pending, true))
        assertFalse(window.pending(1, pending, false))
        assertFalse(window.pending(2, pending, true))
    }
    @Test fun errorExitOrPipDisposalRetiresOnlyThisAttempt() {
        val old = StartupCoverWindow(0)
        assertFalse(old.pending(1, pending, true, allowed = false))
        assertFalse(old.pending(2, pending, true))
        assertTrue(StartupCoverWindow(2).pending(2, pending, true))
    }
    @Test fun clockRollbackFailsOpenRatherThanExtendingDeadline() {
        val window = StartupCoverWindow(100)
        assertFalse(window.pending(99, pending, true))
        assertFalse(window.pending(101, pending, true))
    }
    @Test fun nativeSampleBudgetThrottlesAcrossTimeJumps() {
        val budget = StartupSampleBudget()
        assertTrue(budget.take(0))
        assertFalse(budget.take(0))
        assertFalse(budget.take(199))
        assertTrue(budget.take(200))
        assertTrue(budget.take(12_000))
        assertFalse(budget.take(12_050))
        assertFalse(budget.take(0))
    }
    @Test fun slowLoadOrInitialPartyPauseDoesNotUseUpThePlaybackReceiptWindow() {
        val budget = StartupSampleBudget()
        assertFalse(budget.take(0L, playing = false))
        assertFalse(budget.take(23_999L, playing = false))
        assertTrue(budget.take(24_000L, playing = true))
        assertFalse(budget.take(24_199L, playing = true))
        assertTrue(budget.take(24_200L, playing = true))
        assertFalse(budget.take(25_000L, playing = false))
        assertTrue(budget.take(36_000L, playing = true))
        assertNull(evidence(video(1.0), video(1.2), budget.intervalMs))
        assertTrue(budget.take(36_200L, playing = true))
        assertEquals(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            evidence(video(1.2), video(1.4), budget.intervalMs))
    }
    @Test fun longPauseOrSilentCacheAfterFirstSampleStillAllowsTwoFreshReads() {
        for (silent in listOf(false, true)) {
            val budget = StartupSampleBudget()
            assertTrue(budget.take(0L))
            if (!silent) assertFalse(budget.take(13_000L, playing = false))
            assertTrue(budget.take(13_001L))
            assertNull(evidence(audio(), audio(1.1), budget.intervalMs))
            assertTrue(budget.take(13_201L))
            assertEquals(PlaybackStartupEvidence.AUDIO_ONLY, evidence(audio(1.1), audio(1.3), budget.intervalMs))
        }
    }
    @Test fun deferredResumeJumpAloneIsNeverPlayback() {
        assertNull(evidence(video(), video(850.0)))
        assertNull(evidence(audio(), audio(850.0)))
        assertNull(evidence(audio(), audio(1.2).copy(audioClockSeconds = 850.0)))
        assertEquals(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            evidence(video(850.0), video(850.2)))
    }
    @Test fun aLongBackgroundStartLeavesTwoFreshForegroundPicturesAndABoundedRetry() {
        val budget = StartupSampleBudget()
        repeat(59) { assertTrue(budget.take(it * 200L)) }
        repeat(100) { assertFalse(budget.take(12_000L + it * 200L, background = true)) }
        assertTrue(budget.take(32_000L))
        assertFalse(budget.take(32_200L))
        budget.resumeForeground()
        assertTrue(budget.take(32_201L))
        assertNull(evidence(video(32.0), video(32.2), budget.intervalMs))
        assertFalse(budget.take(32_400L))
        assertTrue(budget.take(32_401L))
        assertEquals(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            evidence(video(32.2), video(32.4), budget.intervalMs))
        assertEquals(58, (1..100).count { budget.take(32_401L + it * 200L) })
    }

    @Test fun nativeSampleBudgetCannotBecomePermanentPolling() {
        val budget = StartupSampleBudget()
        assertEquals(60, (0..1000).count { budget.take(it * 200L) })
        assertFalse(budget.take(Long.MAX_VALUE))
        val intermittent = StartupSampleBudget()
        assertEquals(60, (0..1000).count {
            val now = it * 15_000L
            assertFalse(intermittent.take(now, playing = false))
            intermittent.take(now + 1)
        })
    }
    @Test fun twoSettledConfiguredNativeSamplesAreNotCalledFirstPixels() {
        assertEquals(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            evidence(video(), video(1.2)))
        assertNotEquals(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            evidence(video(), video(1.2)))
        assertNull(evidence(null, video(1.2)))
    }
    @Test fun previousUnsettledOrUnconfiguredVideoCannotSeedReceipt() {
        listOf(video().copy(seeking = true), video().copy(cachePaused = true),
            video().copy(selectedVideo = false), video().copy(hasVideoTracks = false),
            video().copy(videoWidth = 0), video().copy(videoHeight = 0),
            video(Double.NaN), video(-1.0)).forEach { prior ->
            assertNull("Rejected prior: $prior", evidence(prior, video(1.2)))
        }
    }
    @Test fun currentUnknownOrStaticClockCannotDismiss() {
        listOf(video().copy(seeking = true), video().copy(cachePaused = true),
            video().copy(selectedVideo = false), video().copy(hasVideoTracks = false),
            video().copy(videoWidth = 0), video().copy(videoHeight = 0),
            video(Double.NaN), video(Double.POSITIVE_INFINITY), video(-1.0), video(1.0)).forEach { current ->
            assertNull("Rejected current: $current", evidence(video(), current))
        }
    }
    @Test fun definitiveAudioOnlyRequiresSelectedAdvancingAudioInBothSamples() {
        assertEquals(PlaybackStartupEvidence.AUDIO_ONLY, evidence(audio(), audio(1.2)))
        listOf(audio().copy(selectedAudio = false), audio().copy(hasVideoTracks = true),
            audio().copy(audioClockSeconds = null), audio().copy(audioClockSeconds = Double.NaN),
            audio().copy(seeking = true), audio().copy(cachePaused = true)).forEach { prior ->
            assertNull(evidence(prior, audio(1.2)))
        }
        assertNull(evidence(audio(), audio(1.2).copy(hasVideoTracks = true)))
        assertNull(evidence(audio(), audio(1.2).copy(audioClockSeconds = 1.0)))
        assertNull(evidence(video(), audio(1.2)))
    }
    @Test fun absentOrRejectedNativeReadPerformsNoSample() {
        var sampled = 0
        assertNull(withAdmittedStartupRead<Any, Int>(null, { true }) { sampled += 1; 1 })
        assertNull(withAdmittedStartupRead(Any(), { false }) { sampled += 1; 1 })
        assertEquals(0, sampled)
    }
    @Test fun ownerOrEntryChangeDuringFreshReadRejectsResult() {
        var admitted = true
        val read = Any()
        assertNull(withAdmittedStartupRead(read, { admitted }) { admitted = false; 7 })
        assertEquals(7, withAdmittedStartupRead(read, { true }) { 7 })
    }
}
