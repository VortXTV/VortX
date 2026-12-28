package com.vortx.android.player

import com.vortx.android.skip.AutoSkipCountdownPolicy
import com.vortx.android.skip.AutoSkipCountdownState
import com.vortx.android.skip.AutoSkipKinds
import com.vortx.android.skip.MpvChapter
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipSegments
import org.junit.Assert.*
import org.junit.Test

class ReplaySessionTest {
    private val session = ReplaySession()
    private val targets = mutableListOf<Long>()
    private var revision = 0L
    private var accepted = true
    private var shown = false
    private var owner = 0
    private var shows = 0
    private var restores = 0
    private val commands = ReplayCommands(
        seek = { target ->
            targets += target
            if (accepted) ++revision else null
        },
        captions = {
            val original = owner
            shows++
            shown = true
            ReplayCaption(
                current = { original == owner },
                restore = {
                    if (original == owner) {
                        restores++
                        shown = false
                    }
                },
            )
        },
    )

    private fun at(ms: Long) = ReplayClock(ms, 120_000L, revision)
    private fun mark(ms: Long) = assertTrue(session.pick(ReplayAction.START, at(ms), commands))
    private fun end(ms: Long) = session.pick(ReplayAction.END, at(ms), commands)
    private fun replay(ms: Long) = assertTrue(session.pick(ReplayAction.SUBTITLES, at(ms), commands))
    private fun tick(clock: ReplayClock, muted: Boolean = false) = session.advance(clock, muted, commands)

    @Test fun marksRequireUsableClockAndTwoSecondsAndCannotCaptureTheEndOfPlayback() {
        for (sample in listOf(at(-1), at(0).copy(durationMs = 0), at(118_000), at(120_001),
            at(60_000).copy(busy = true), at(60_000).copy(seeking = true))) {
            assertFalse(session.pick(ReplayAction.START, sample, commands))
        }
        mark(12_000)
        assertFalse(end(11_000))
        assertFalse(end(13_999))
        assertFalse(end(119_900))
        assertTrue(targets.isEmpty())
        assertTrue(end(14_000))
        assertEquals(12_000L, session.startMs)
        assertEquals(14_000L, session.endMs)
        assertEquals(listOf(12_000L), targets)
    }

    @Test fun seekingToChooseBIsAllowedAndOneReturnIsIssuedPerConfirmedPass() {
        mark(10_000)
        revision++
        tick(at(23_000).copy(seeking = true, targetMs = 30_000))
        assertTrue(end(30_000))
        repeat(10) { tick(at(30_050).copy(seeking = true, targetMs = 10_000)) }
        tick(at(10_500).copy(landingMs = 10_100))
        for (deferred in listOf(at(30_200).copy(paused = true), at(30_200).copy(busy = true),
            at(30_200).copy(scrubbing = true))) tick(deferred)
        assertEquals(listOf(10_000L), targets)
        tick(at(30_200))
        assertEquals(listOf(10_000L, 10_000L), targets)
        assertTrue(session.pick(ReplayAction.CLEAR, at(30_200).copy(seeking = true), commands))
        tick(at(10_000))
        tick(at(31_000))
        assertEquals(2, targets.size)
        assertNull(session.startMs)
    }

    @Test fun userSeekWithinRangeKeepsLoopButAnExternalSeekOrTerminalClockRetiresIt() {
        mark(10_000)
        assertTrue(end(30_000))
        tick(at(10_000).copy(landingMs = 10_000))
        revision++
        tick(at(13_000).copy(landingMs = 13_000))
        assertEquals(30_000L, session.endMs)
        revision++
        tick(at(13_000).copy(seeking = true, targetMs = 42_000))
        tick(at(42_000))
        assertNull(session.startMs)
        assertEquals(1, targets.size)
        mark(10_000)
        assertTrue(end(30_000))
        tick(at(10_000).copy(landingMs = 10_000))
        tick(at(119_999))
        assertNull(session.startMs)
        assertEquals(2, targets.size)
    }

    @Test fun endingEligibilityFollowsRealMarkersAndPreservesDisabledCancelledAndManualChoices() {
        val markers = SkipSegments.detect(listOf(MpvChapter("Intro", 1.0), MpvChapter("Story", 15.0),
            MpvChapter("Preview", 100.0), MpvChapter("Post credits", 105.0), MpvChapter("Credits", 115.0)), 120.0)
        val state = AutoSkipCountdownState()
        fun boundaries(items: List<SkipSegment> = markers, waiting: Boolean = false, delay: Int = 1) =
            replayAutomaticTails(items, waiting, delay, AutoSkipKinds(), state)
        assertEquals(listOf(100_000L until 105_000L, 115_000L until 120_000L), boundaries())
        assertTrue(boundaries(waiting = true).isEmpty())
        assertTrue(boundaries(delay = 0).isEmpty())
        assertTrue(boundaries(markers.map { it.copy(serverPrompt = true) }).isEmpty())
        assertTrue(boundaries(markers.map { it.copy(manualOnly = true) }).isEmpty())
        val story = at(105_000).copy(automaticTails = boundaries())
        assertTrue(session.pick(ReplayAction.START, story, commands))
        assertTrue(session.pick(ReplayAction.END, story.copy(positionMs = 110_000), commands))
        AutoSkipCountdownPolicy.cancel(state, markers.first { it.kind == SkipSegment.Kind.CREDITS })
        AutoSkipCountdownPolicy.complete(state, markers.first { it.kind == SkipSegment.Kind.PREVIEW })
        assertTrue(boundaries().isEmpty())
    }

    @Test fun aRepeatCannotStartInOrJumpAcrossAnAutomaticEnding() {
        fun timed(ms: Long) = at(ms).copy(automaticTails = listOf(115_000L until 120_000L))
        assertFalse(session.pick(ReplayAction.START, timed(115_000), commands))
        assertFalse(session.pick(ReplayAction.START, timed(113_000), commands))
        assertTrue(session.pick(ReplayAction.START, timed(110_000), commands))
        assertFalse(session.pick(ReplayAction.END, timed(115_000), commands))
        assertFalse(session.pick(ReplayAction.END, timed(117_000), commands))
        assertTrue(targets.isEmpty())
        assertTrue(session.pick(ReplayAction.END, timed(114_990), commands))
        tick(timed(110_000).copy(landingMs = 110_000))
        // A delayed engine sample has already crossed the marker. The ending must win.
        tick(timed(115_010))
        assertNull(session.endMs)
        assertEquals(listOf(110_000L), targets)
    }

    @Test fun lateEndingRetiresTheWholeRangeEvenAfterTheReturnOrWhilePaused() {
        mark(110_000)
        assertTrue(end(117_000))
        tick(at(110_010).copy(landingMs = 110_000))
        val late = listOf(115_000L until 120_000L)
        tick(at(110_100).copy(automaticTails = late, paused = true))
        assertNull(session.startMs)
        assertNull(session.endMs)
        tick(at(117_000).copy(automaticTails = late))
        assertEquals(listOf(110_000L), targets)
    }

    @Test fun pendingReturnYieldsToLateCreditsWithoutDroppingAMuteHold() {
        assertTrue(session.pick(ReplayAction.MUTE, at(110_000), commands))
        tick(at(110_000), muted = true)
        mark(110_000)
        assertTrue(end(117_000))
        tick(at(117_000).copy(automaticTails = listOf(115_000L until 120_000L),
            seeking = true, busy = true, targetMs = 110_000), muted = true)
        assertNull(session.endMs)
        assertFalse(session.status.pending)
        assertTrue(shown)
        assertTrue(session.captionsOnMute)
        assertEquals(listOf(110_000L), targets)
    }

    @Test fun failedReturnOrWrongLandingOrTimeoutNeverRetries() {
        mark(1_000)
        accepted = false
        assertFalse(end(4_000))
        assertNull(session.startMs)
        accepted = true
        mark(1_000)
        assertTrue(end(4_000))
        tick(at(4_000).copy(landingMs = 4_000))
        repeat(8) { tick(at(4_000)) }
        assertNull(session.endMs)
        mark(1_000)
        assertTrue(end(4_000))
        tick(at(4_000).copy(seeking = true, nowMs = 60_000))
        assertNull(session.endMs)
        assertEquals(3, targets.size)
    }

    @Test fun replayUsesMediaTimeAfterConfirmedSeekAndKeepsCaptionsThroughBufferingAndPause() {
        replay(8_000)
        assertEquals(listOf(0L), targets)
        tick(at(8_000).copy(seeking = true, nowMs = 1_500))
        tick(at(10).copy(landingMs = 0))
        tick(at(7_999).copy(paused = true, nowMs = 80_000))
        tick(at(7_999).copy(busy = true))
        assertTrue(shown)
        tick(at(8_000))
        tick(at(8_200))
        assertFalse(shown)
        assertEquals(1, restores)
    }

    @Test fun overlappingReplaysKeepOriginalReturnPointAndNeverRememberATemporaryChoice() {
        replay(24_000)
        tick(at(14_100).copy(landingMs = 14_000))
        replay(20_000)
        tick(at(10_100).copy(landingMs = 10_000))
        tick(at(20_200))
        assertTrue(shown)
        tick(at(24_100))
        assertEquals(listOf(14_000L, 10_000L), targets)
        assertEquals(1, shows)
        assertEquals(1, restores)
        assertFalse(shown)
    }

    @Test fun previousMuteAndReplayHoldsAreIndependentAndRetirementIsIdempotent() {
        assertTrue(session.pick(ReplayAction.MUTE, at(12_000), commands))
        tick(at(12_000), muted = true)
        replay(14_000)
        tick(at(4_100).copy(landingMs = 4_000), muted = false)
        assertTrue(shown)
        tick(at(14_000), muted = true)
        assertTrue(shown)
        tick(at(14_400), muted = false)
        assertFalse(shown)
        assertEquals(1, shows)
        tick(at(16_000), muted = true)
        session.close()
        session.close()
        assertFalse(shown)
        assertEquals(2, restores)
        assertFalse(session.captionsOnMute)
    }

    @Test fun explicitChoiceWhileMutedWinsEvenWhenTelemetryRepeatsOrOldRequestsFinish() {
        assertTrue(session.pick(ReplayAction.MUTE, at(15_000), commands))
        tick(at(15_000), muted = true)
        owner++
        shown = false
        repeat(6) { tick(at(16_000), muted = true) }
        assertFalse(shown)
        assertEquals(1, shows)
        tick(at(19_000), muted = false)
        replay(21_000)
        owner++
        shown = true
        tick(at(11_000).copy(landingMs = 11_000))
        tick(at(22_000))
        session.close()
        assertTrue(shown)
        assertEquals(0, restores)
    }

    @Test fun missingTrackUnacceptedSeekOrChangedPlaybackDoesNotLeaveCaptionsOn() {
        assertFalse(session.pick(ReplayAction.SUBTITLES, at(10_000), commands.copy(captions = { null })))
        assertFalse(session.pick(ReplayAction.SUBTITLES, at(0), commands))
        assertTrue(targets.isEmpty())
        accepted = false
        assertFalse(session.pick(ReplayAction.SUBTITLES, at(10_000), commands))
        assertFalse(shown)
        accepted = true
        replay(16_000)
        revision++
        tick(at(4_000).copy(seeking = true, targetMs = 0))
        assertFalse(shown)
        replay(16_000)
        session.close()
        assertFalse(shown)
        assertFalse(session.pick(ReplayAction.SUBTITLES, at(12_000), commands))
        assertEquals(3, restores)
    }

    @Test fun stepOnlyDelegatesToTheNativeDriverWhenPausedAndSettled() {
        val steps = mutableListOf<Boolean>()
        val step = commands.copy(step = { back -> steps += back; true })
        val paused = at(10_000).copy(paused = true)
        assertFalse(session.pick(ReplayAction.FORWARD, at(10_000), step))
        assertFalse(session.pick(ReplayAction.FORWARD, paused, commands))
        assertFalse(session.pick(ReplayAction.BACKWARD, paused.copy(seeking = true), step))
        assertTrue(session.pick(ReplayAction.BACKWARD, paused, step))
        assertTrue(session.pick(ReplayAction.FORWARD, paused, step))
        assertEquals(listOf(true, false), steps)
        assertTrue(targets.isEmpty())
    }

    @Test fun aLandingReceiptWithTheOldPublishedClockCannotTriggerAnotherSeek() {
        mark(10_000)
        assertTrue(end(14_000))
        repeat(5) { tick(at(14_020).copy(landingMs = 10_100, nowMs = 300L * it)) }
        assertEquals(listOf(10_000L), targets)
        tick(at(10_400).copy(landingMs = 10_100))
        tick(at(14_100))
        assertEquals(listOf(10_000L, 10_000L), targets)
    }

    @Test fun earlierCaptionClockAfterAnAcceptedSeekDoesNotImmediatelyRestoreOff() {
        replay(25_000)
        tick(at(25_010).copy(landingMs = 15_000))
        assertTrue(shown)
        tick(at(15_150).copy(landingMs = 15_000))
        tick(at(25_000))
        assertFalse(shown)
        assertEquals(1, restores)
    }

    @Test fun verifiedBufferedMedia3PollCanLandTwoSecondsAfterTheTargetAtHighSpeed() {
        mark(10_000)
        assertTrue(end(30_000))
        tick(at(14_100).copy(targetMs = 10_000, landingMs = 12_100))
        assertEquals(30_000L, session.endMs)
        tick(at(30_010))
        assertEquals(listOf(10_000L, 10_000L), targets)
        // A stale landing without matching target evidence is still a failed return.
        tick(at(14_100).copy(landingMs = 12_100))
        assertNull(session.endMs)
    }

    @Test fun aReplayStartedBeyondBCanFinishAndReleasesItsCaptions() {
        mark(10_000)
        assertTrue(end(40_000))
        tick(at(10_100).copy(landingMs = 10_000))
        replay(40_100)
        tick(at(30_100).copy(landingMs = 30_100))
        tick(at(40_000))
        tick(at(40_100))
        assertEquals(listOf(10_000L, 30_100L), targets)
        assertFalse(shown)
    }

    @Test fun aMuteHoldAloneDoesNotPollTheClockOrIssueASeek() {
        assertTrue(session.pick(ReplayAction.MUTE, at(16_000), commands))
        tick(at(16_000), muted = true)
        assertTrue(shown)
        assertFalse(session.status.followClock)
        assertTrue(targets.isEmpty())
        assertTrue(session.pick(ReplayAction.MUTE, at(16_000), commands))
        assertFalse(shown)
    }

    @Test fun explicitSubtitlesArePreservedAndAPendingSecondPressNeverReissues() {
        shown = true
        val playing = commands.copy(captions = { ReplayCaption({ shown }, {}) })
        assertTrue(session.pick(ReplayAction.SUBTITLES, at(30_000), playing))
        assertFalse(session.pick(ReplayAction.SUBTITLES, at(30_000), playing))
        tick(at(20_000).copy(landingMs = 20_000))
        tick(at(30_000))
        assertTrue(shown)
        assertEquals(listOf(20_000L), targets)
        assertEquals(0, shows)
        assertEquals(0, restores)
    }
}
