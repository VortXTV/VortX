package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackProblemTest {
    private val playing = ProblemReading(ProblemPlayer.PLATFORM, positionMs = 500L, bufferedMs = 1_500L,
        startup = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, load = 1L)
    private val recorder = PlaybackProblem { true }

    @Test fun requiresConsentAndAnAdultForegroundOwnerForStartMarkReviewAndCopy() {
        assertFalse(recorder.recording)
        recorder.sample(5L, playing)
        assertFalse(recorder.mark(8L, playing))
        assertNull(recorder.report())
        for (kids in listOf(null, true, false)) for (privatePlayback in listOf(true, false)) {
            for (foreground in listOf(true, false)) {
                val eligible = allowsPlaybackProblem(kids, privatePlayback, foreground, ownerActive = true)
                assertEquals(kids == false && !privatePlayback && foreground, eligible)
                assertEquals(eligible, PlaybackProblem { eligible }.start(0L, playing))
            }
        }
        assertFalse(allowsPlaybackProblem(false, false, true, ownerActive = false))
        val owner = PlaybackOwnerToken()
        val active = PlaybackProblem { owner.isActive }
        assertTrue(active.start(0L, playing))
        assertNull(active.report())
        active.stop(1_000L, playing)
        assertTrue(active.report()!!.isNotEmpty())
        owner.retire()
        assertNull(active.report())
        assertFalse(active.start(2_000L, playing))
        assertFalse(active.mark(2_000L, playing))
    }

    @Test fun connectingAcrossInitialPublicationAndRealStartupSignalsForBothPlayers() {
        for ((player, evidence) in listOf(
            ProblemPlayer.PLATFORM to PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            ProblemPlayer.BUILT_IN to PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
        )) {
            val state = playing.copy(player = player, startup = evidence)
            val pending = ProblemReading()
            assertTrue(recorder.start(80_000L, pending))
            assertFalse(recorder.start(82_000L, state))
            recorder.sample(82_000L, state)
            assertTrue(recorder.mark(82_025L, state))
            recorder.sample(83_000L, state.copy(buffering = true))
            recorder.sample(85_000L, state.copy(positionMs = 900L))
            recorder.sample(86_000L, state.copy(error = true))
            recorder.stop(87_000L, state.copy(ended = true))
            val rows = recorder.report()!!
            assertEquals(ProblemPhase.LOADING, rows.first().phase)
            assertEquals(2_000, rows.first { it.player == player }.offsetMs)
            assertEquals(2_025, rows.single { it.marked }.offsetMs)
            assertEquals(1_000, rows.single { it.marked }.aheadMs)
            assertTrue(rows.any { it.phase == ProblemPhase.BUFFERING })
            assertEquals(5_000, rows.single { it.recovered }.offsetMs)
            assertTrue(rows.any { it.phase == ProblemPhase.ERROR })
            assertEquals(ProblemPhase.ENDED, rows.last().phase)
            assertFalse(recorder.start(88_000L, state))
            recorder.discard()
            assertNull(recorder.report())
        }
    }

    @Test fun pausingSeekingAndImmediateSeekReceiptsBreakStallContinuity() {
        recorder.start(0L, playing)
        recorder.sample(3_000L, playing.copy(paused = true, buffering = true))
        recorder.sample(15_000L, playing.copy(paused = true))
        recorder.sample(16_000L, playing)
        recorder.sample(19_000L, playing.copy(seeking = true, positionMs = 22_000L, seek = 1L))
        recorder.sample(32_000L, playing.copy(seek = 1L))
        recorder.sample(35_000L, playing.copy(seek = 2L))
        recorder.sample(36_000L, playing.copy(seek = 2L))
        recorder.sample(41_000L, playing.copy(seek = 2L))
        recorder.stop(42_000L, playing.copy(seek = 2L, positionMs = 1_000L))
        val rows = recorder.report()!!
        assertEquals(41_000, rows.single { it.phase == ProblemPhase.STALLED }.offsetMs)
        assertEquals(42_000, rows.single { it.recovered }.offsetMs)
        assertEquals(ProblemPhase.PAUSED, rows.first { it.offsetMs == 3_000 }.phase)
        assertNull(rows.first { it.phase == ProblemPhase.SEEKING }.positionMs)
        assertTrue(rows.any { it.offsetMs == 35_000 && it.phase == ProblemPhase.SEEKING })
    }

    @Test fun stalePlayersCannotInheritRestartOrReviewThePriorRecording() {
        recorder.start(0L, playing)
        recorder.mark(100L, playing)
        recorder.retire()
        assertFalse(recorder.mark(101L, playing))
        assertFalse(recorder.start(200L, playing))
        assertNull(recorder.report())
        val successor = PlaybackProblem { true }
        assertFalse(successor.recording)
        assertTrue(successor.start(0L, playing))
        successor.sample(3_000L, playing.copy(load = 2L))
        assertFalse(successor.recording)
        assertNull(successor.report())
        var foreground = true
        val current = PlaybackProblem { foreground }
        current.start(0L, playing)
        foreground = false
        assertFalse(current.mark(1_000L, playing))
        foreground = true
        assertFalse(current.recording)
        assertNull(current.report())
    }

    @Test fun boundedClockBookmarksAndStrictMetricLimits() {
        val invalid = playing.copy(positionMs = Long.MAX_VALUE, bufferedMs = Long.MIN_VALUE)
        recorder.start(90_000L, invalid)
        repeat(64) { assertTrue(recorder.mark(90_100L + it, invalid)) }
        assertFalse(recorder.mark(91_000L, invalid))
        assertEquals(64, recorder.markCount)
        repeat(20_000) { i -> recorder.sample(92_000L + i * 10L, invalid.copy(paused = i % 2 == 0)) }
        recorder.sample(10L, playing)
        assertFalse(recorder.mark(1_890_001L, playing))
        assertFalse(recorder.recording)
        assertEquals(1_800_000, recorder.elapsedMs)
        val rows = recorder.report()!!
        assertTrue(rows.size <= 3_667)
        assertTrue(rows.zipWithNext().all { (a, b) -> b.offsetMs >= a.offsetMs })
        assertEquals(64, rows.count { it.marked })
        assertTrue(rows.all { it.positionMs == null && it.aheadMs == null && it.offsetMs in 0..1_800_000 })
    }

    @Test fun fastStartupKeepsFirstEvidenceAndDoesNotCountAnUnconfirmedClock() {
        recorder.start(10_000L, ProblemReading())
        recorder.sample(10_125L, playing.copy(startup = PlaybackStartupEvidence.AWAITING))
        recorder.sample(10_325L, playing)
        recorder.stop(12_000L, playing.copy(positionMs = 2_000L))
        val rows = recorder.report()!!
        assertEquals(325, rows.first { it.phase == ProblemPhase.PLAYING }.offsetMs)
        assertTrue(rows.filter { it.phase == ProblemPhase.LOADING }.all { it.positionMs == null })
    }

    @Test fun playerAndLoadReplacementWinEvenAtTheDeadline() {
        recorder.start(0L, playing)
        recorder.sample(5L, playing.copy(player = ProblemPlayer.BUILT_IN))
        assertFalse(recorder.recording)
        assertNull(recorder.report())
        recorder.start(100L, playing)
        recorder.stop(1_800_100L, playing.copy(load = 2L))
        assertNull(recorder.report())
    }

    @Test fun onlyKnownDecoderCategoriesCanReachTheReport() {
        val sensitive = "https://example.invalid/?user=fixture"
        assertEquals(ProblemDecoder.HARDWARE, problemDecoder(listOf("Video decoder mode" to "Hardware")))
        assertEquals(ProblemDecoder.HARDWARE, problemDecoder(listOf("Hardware decode" to "mediacodec-copy")))
        assertEquals(ProblemDecoder.SOFTWARE, problemDecoder(listOf("Video decoder mode" to "Software")))
        assertNull(problemDecoder(listOf("Video decoder component" to sensitive, "Video decoder mode" to "Hardware $sensitive")))
        assertNull(problemDecoder(listOf("Hardware decode" to "mediacodec", "Video decoder mode" to "Software")))
        val reading = playing.copy(decoder = ProblemDecoder.HARDWARE, bufferedMs = Long.MAX_VALUE)
        recorder.start(100L, reading)
        recorder.stop(5_000L, reading)
        val row = recorder.report()!!.last()
        assertNull(row.aheadMs)
        assertEquals(ProblemDecoder.HARDWARE, row.decoder)
        assertTrue(row.javaClass.declaredFields.all { it.type.isEnum || it.type.isPrimitive ||
            it.type == Int::class.javaObjectType })
    }
}
