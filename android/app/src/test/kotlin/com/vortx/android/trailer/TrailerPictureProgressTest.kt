package com.vortx.android.trailer

import com.vortx.android.model.Playable
import com.vortx.android.trailer.TrailerPictureProgress.Action
import org.junit.Assert.assertEquals
import org.junit.Test

class TrailerPictureProgressTest {
    @Test fun aFirstFrameOrAudioAloneCannotRevealAPreview() {
        val preview = TrailerPictureProgress(preview = true)
        assertEquals(Action.WAIT, preview.sample(0, 0, 1))
        assertEquals(Action.WAIT, preview.sample(500, 500, 1))
        assertEquals(Action.WAIT, preview.sample(1_000, 500, 10))
        assertEquals(Action.MOVING, preview.sample(1_500, 1_000, 11))
        assertEquals(Action.WAIT, preview.sample(2_000, 1_500, 11))
        assertEquals(Action.STOP, preview.sample(3_500, 3_000, 11))
        assertEquals(Action.WAIT, preview.sample(4_000, 3_500, 16))
    }

    @Test fun waitingForAnInitialPictureHasABoundAndNeverSeeksToZero() {
        val preview = TrailerPictureProgress(preview = true)
        for (i in 0L..14L) assertEquals(Action.WAIT, preview.sample(i * 1000, i * 1000, null))
        assertEquals(Action.STOP, preview.sample(15_000, 15_000, null))
        assertEquals(0, preview.resumeMs)
    }

    @Test fun aBriefBufferWaitAllowsRealPicturesToResumeButRepeatedNotificationsDoNotExtendIt() {
        val p = TrailerPictureProgress(preview = true)
        p.sample(0, 0, 1)
        assertEquals(Action.MOVING, p.sample(1_000, 1_000, 8))
        for (s in 2L..5L) assertEquals(Action.WAIT, p.sample(s * 1000, 1_000, 8, buffering = true))
        assertEquals(Action.MOVING, p.sample(6_000, 1_300, 12))
        for (s in 7L..11L) assertEquals(Action.WAIT, p.sample(s * 1000, 1_300, 12, buffering = true))
        assertEquals(Action.STOP, p.sample(12_000, 1_300, 12, buffering = true))
    }

    @Test fun temporaryCounterLossDoesNotKillThePreviewWhenTheDecoderResumes() {
        val p = TrailerPictureProgress(preview = true)
        p.sample(0, 0, 4)
        assertEquals(Action.MOVING, p.sample(500, 500, 12))
        for (i in 2L..8L) assertEquals(Action.WAIT, p.sample(i * 500, 500, null, buffering = true))
        assertEquals(Action.WAIT, p.sample(4_500, 500, 12))
        assertEquals(Action.MOVING, p.sample(5_000, 820, 19))
        // The next ordinary frozen picture still gets the short deadline.
        assertEquals(Action.WAIT, p.sample(6_000, 1_820, 19))
        assertEquals(Action.STOP, p.sample(7_000, 2_820, 19))
    }

    private fun refused(audio: Boolean): TrailerPictureProgress {
        val tracks = TrailerRefusals()
        val clip = Playable("https://media.example/picture", "Test",
            isTrailer = true, audioUrl = "https://media.example/sound")
        val video = tracks.Track(clip.url)
        val sound = tracks.Track(requireNotNull(clip.audioUrl))
        val playable = clip.copy(mountIdentity = TrailerDelivery(clip, video, sound))
            .bindTrailerOffer("trailer0001") { true }
        check((if (audio) sound else video).record(403))
        return TrailerPictureProgress(preview = false, playable = playable)
    }

    @Test fun mpvStopsOnlyAfterTheRefusedLegStopsAdvancingWithoutReplayingTheFirstMinute() {
        for (audio in listOf(true, false)) for (missing in listOf(true, false)) {
            val p = refused(audio)
            for (s in 52L..60L) assertEquals(Action.WAIT,
                p.sampleMpv(s * 1000, s.toDouble(), s.toDouble(), 131_000L))
            for (s in 61L..66L) {
                val still = if (missing) null else 60.0
                val answer = p.sampleMpv(s * 1000, if (audio) still else s.toDouble(),
                    if (audio) s.toDouble() else still, 131_000L)
                assertEquals(if (s == 66L) Action.STOP else Action.WAIT, answer)
            }
            assertEquals(Action.WAIT, p.sampleMpv(67_000L, 60.0, 67.0, 131_000L))
        }
    }

    @Test fun media3RequiresARealDryTrackAndResetsAcrossPausesAndSeeks() {
        for (audio in listOf(true, false)) {
            val p = refused(audio)
            fun sample(s: Long, at: Long, moving: Boolean) =
                p.sampleMedia3(s * 1000L, at * 1000L, 131_000L,
                    if (audio || moving) s * 30 else 30L, if (!audio || moving) s * 45 else 45L, true)
            for (s in 0L..5L) assertEquals(Action.WAIT, sample(s, 50 + s, false))
            p.interrupted()
            for (s in 6L..11L) assertEquals(Action.WAIT, sample(s, 50 + s, false))
            for (s in 12L..17L) assertEquals(Action.WAIT, sample(s, s, false))
            for (s in 18L..30L) assertEquals(Action.WAIT, sample(s, s, true))
            for (s in 31L..36L) assertEquals(Action.WAIT, sample(s, s, false))
            assertEquals(Action.STOP, sample(37, 37, false))
        }
    }

    @Test fun aRefusedReadAheadDoesNotStopABufferedFinishOrUnknownOffloadedAudio() {
        val mpv = refused(audio = true)
        val media3 = refused(audio = true)
        for (s in 1L..131L) {
            assertEquals(Action.WAIT, mpv.sampleMpv(s * 1000L, minOf(s, 126).toDouble(), s.toDouble(), 131_000L))
            assertEquals(Action.WAIT, media3.sampleMedia3(s * 1000L, s * 1000L, 131_000L, s * 30, null, true))
        }
    }

    @Test fun oneManualRetryReturnsToTheLastMovingPictureAndASecondFailureStops() {
        val p = TrailerPictureProgress(preview = false)
        p.sample(0, 59_000, 101)
        assertEquals(Action.MOVING, p.sample(1_000, 60_000, 102))
        for (s in 2L..6L) assertEquals(Action.WAIT, p.sample(s * 1000, 59_000 + s * 1000, 102))
        assertEquals(Action.RECOVER, p.sample(7_000, 66_000, 102))
        assertEquals(60_000, p.resumeMs)
        p.interrupted()
        p.sample(8_000, 60_000, 102)
        assertEquals(Action.MOVING, p.sample(9_000, 61_000, 103))
        for (s in 10L..14L) p.sample(s * 1000, 52_000 + s * 1000, 103)
        assertEquals(Action.STOP, p.sample(15_000, 67_000, 103))
        assertEquals(Action.WAIT, p.sample(16_000, 68_000, 103))
    }

    @Test fun mpvClockDriftReturnsToThePictureTimestampNotTheAudioClock() {
        val p = TrailerPictureProgress(preview = false)
        p.sample(0, 20_000, 19_600, picturePositionMs = 19_600)
        p.sample(1_000, 21_000, 20_600, picturePositionMs = 20_600)
        for (s in 2L..6L) p.sample(s * 1000, 20_000 + s * 1000, 20_600, picturePositionMs = 20_600)
        assertEquals(Action.RECOVER, p.sample(7_000, 27_000, 20_600, picturePositionMs = 20_600))
        assertEquals(20_600, p.resumeMs)
    }

    @Test fun pausesSeeksClockGapsAndCounterResetNeverReuseStalePositions() {
        val p = TrailerPictureProgress(preview = false)
        p.sample(0, 15_000, 51)
        p.sample(1_000, 16_000, 52)
        assertEquals(Action.WAIT, p.sample(9_000, 23_000, 52))
        assertEquals(Action.WAIT, p.sample(10_000, 90_000, 59))
        assertEquals(Action.WAIT, p.sample(11_000, 89_000, 60))
        assertEquals(Action.WAIT, p.sample(12_000, 90_000, 1))
        p.interrupted()
        assertEquals(Action.WAIT, p.sample(22_000, 95_000, 1))
        assertEquals(Action.MOVING, p.sample(23_000, 96_000, 2))
        for (s in 24L..40L) {
            assertEquals(Action.WAIT, p.sample(s * 1000, 96_000, 2, buffering = true))
        }
        assertEquals(Action.WAIT, p.sample(41_000, 97_000, 3))
        assertEquals(Action.MOVING, p.sample(42_000, 98_000, 4))
    }

    @Test fun aRecoveryThatNeverRendersAnotherPictureStillStops() {
        val p = TrailerPictureProgress(preview = false)
        p.sample(0, 59_000, 101)
        p.sample(1_000, 60_000, 102)
        for (s in 2L..6L) p.sample(s * 1000, 59_000 + s * 1000, 102)
        assertEquals(Action.RECOVER, p.sample(7_000, 66_000, 102))
        for (s in 8L..13L) assertEquals(Action.WAIT, p.sample(s * 1000, 52_000 + s * 1000, 102))
        assertEquals(Action.STOP, p.sample(14_000, 66_000, 102))
    }
}
