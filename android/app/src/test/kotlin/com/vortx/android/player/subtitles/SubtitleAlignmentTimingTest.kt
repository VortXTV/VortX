package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingEffect.ApplyDelay
import com.vortx.android.player.subtitles.SubtitleTimingEffect.CancelAttempt
import com.vortx.android.player.subtitles.SubtitleTimingEffect.MountRaw
import com.vortx.android.player.subtitles.SubtitleTimingEffect.ResetDelay
import com.vortx.android.player.subtitles.SubtitleTimingEffect.Save
import com.vortx.android.player.subtitles.SubtitleTimingEffect.StartAttempt
import org.junit.Assert.*
import org.junit.Test

class SubtitleAlignmentTimingTest {
    private val admit: ((() -> Boolean) -> Boolean) = { it() }

    @Test fun pendingAlignmentHoldsCommunityUntilTheExactAttemptFinishes() {
        val session = SubtitleTimingSession(null)
        val first = session.beginAlignment()!!
        assertFalse(session.applyCommunityAccepted(900, true, admit) { true })
        val second = session.beginAlignment()!!
        assertFalse(session.finishAlignment(first, aligned = false))
        assertFalse(session.applyCommunityAccepted(900, true, admit) { true })
        assertTrue(session.finishAlignment(second, aligned = false))
        assertTrue(session.applyCommunityAccepted(900, true, admit) { true })
    }

    @Test fun onlyAppliedCommunityTimingCanBeResetForNativeCapture() {
        val session = SubtitleTimingSession(null)
        assertTrue(session.applyCommunityAccepted(900, true, admit) { true })
        val attempt = session.beginAlignment()!!
        var clears = 0
        assertFalse(session.prepareAlignment(attempt, admit) { false })
        assertTrue(session.prepareAlignment(attempt, admit) { clears++; true })
        assertTrue(session.prepareAlignment(attempt, admit) { clears++; true })
        assertEquals(1, clears)
        assertTrue(session.finishAlignment(attempt, aligned = true))
        assertFalse(session.applyCommunityAccepted(1500, true, admit) { true })
    }

    /**
     * Two halves (design 5.3 rule 1). A hand value is never cleared for the subtitle it belongs to, to gain
     * capability or for anything automatic. A change to a subtitle with no record of its own resets the
     * player-wide delay before that subtitle is mounted and checked, so a value set on one file is never
     * drawn on another; the first file's value stays in its record and comes back with it.
     */
    @Test fun savedAndNewManualTimingAreNeverClearedToGainCapability() {
        for (manual in listOf(0.0, 1.4, -0.7)) {
            val session = SubtitleTimingSession(manual)
            val attempt = session.beginAlignment()!!
            assertTrue(session.prepareAlignment(attempt, admit) { fail("Manual offset was cleared"); false })
            assertTrue(session.finishAlignment(attempt, aligned = false))
            assertFalse(session.applyCommunityAccepted(900, true, admit) { true })
        }
        val session = SubtitleTimingSession(null)
        val pending = session.beginAlignment()!!
        assertTrue(session.applyManualAccepted(0.0, true, admit) { true })
        assertFalse(session.finishAlignment(pending, aligned = false))
        assertFalse(session.applyCommunityAccepted(900, true, admit) { true })

        // First half through the timing machine: the subtitle's own record is restored with no reset and
        // no attempt, automatic events cannot touch it, and mounting it again writes the same value again.
        for (tenths in listOf(0L, 14L, -7L)) {
            val timing = SubtitleTimingSession(null, LIBMPV)
            val record = handRecord(tenths)
            val restore = timing.timing(mount("addon:A", record))
            assertEquals(listOf(CancelAttempt, MountRaw("addon:A"), ApplyDelay(tenths * 100)), restore)
            assertTrue(timing.timing(SubtitleTimingEvent.CommunityShift(900)).isEmpty())
            assertTrue(timing.timing(SubtitleTimingEvent.Verdict(1, correctedBy(1_500))).isEmpty())
            assertTrue(timing.timing(SubtitleTimingEvent.DelayResetFailed).isEmpty())
            assertEquals(restore, timing.timing(mount("addon:A", record)))
            assertEquals(SubtitleAutoResync.OffsetSource.MANUAL, timing.timingState.offsetSource)
        }

        // Second half: hand on A, then B with no record resets the delay before B is mounted and checked.
        val timing = SubtitleTimingSession(null, LIBMPV)
        timing.timing(mount("addon:A", handRecord(14)))
        val saved = timing.timing(SubtitleTimingEvent.Step(0.3)).filterIsInstance<Save>().single()
        assertEquals(Save("addon:A", handRecord(17)), saved)
        val toB = timing.timing(mount("addon:B", null))
        assertEquals(listOf(CancelAttempt, ResetDelay, MountRaw("addon:B"), StartAttempt("addon:B", 1)), toB)
        assertTrue(toB.indexOf(ResetDelay) < toB.indexOfFirst { it is StartAttempt })
        assertTrue(timing.isLiveTimingAttempt(1))
        // Nothing is lost: A's value is in A's record and is applied again, with no reset, when A returns.
        assertEquals(listOf(CancelAttempt, MountRaw("addon:A"), ApplyDelay(1_700)), timing.timing(mount("addon:A", saved.record)))
        assertFalse(timing.isLiveTimingAttempt(1))
    }

    @Test fun retiredOrDeniedTimingSessionsApplyNothing() {
        val denied = SubtitleTimingSession(null, LIBMPV)
        assertTrue(denied.timing(mount("addon:A", null)) { false }.isEmpty())
        assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.NONE), denied.timingState)
        val session = SubtitleTimingSession(null, LIBMPV)
        session.timing(mount("addon:A", null))
        assertTrue(session.isLiveTimingAttempt(1))
        session.retire()
        assertFalse(session.isLiveTimingAttempt(1))
        assertTrue(session.timing(SubtitleTimingEvent.Verdict(1, correctedBy(1_500))).isEmpty())
        assertEquals(SubtitleTimingState.Checking, session.timingState)
    }

    @Test fun anUnknownPlayerNeverChecksOrShiftsUntilItSaysItCan() {
        val session = SubtitleTimingSession(null)
        assertEquals(listOf(CancelAttempt, ResetDelay, MountRaw("addon:A")), session.timing(mount("addon:A", null)))
        assertTrue(session.timing(SubtitleTimingEvent.CommunityShift(900)).isEmpty())
        session.updateTimingContext(LIBMPV)
        assertEquals(listOf(CancelAttempt, ResetDelay, MountRaw("addon:B"), StartAttempt("addon:B", 1)),
            session.timing(mount("addon:B", null)))
    }

    private companion object {
        val LIBMPV = SubtitleTimingContext(settingOn = true, communityGate = true, playerCanCheck = true, delayAvailable = true)

        fun handRecord(tenths: Long) = SubtitleTimingRecord(tenths, SubtitleTimingBaseKind.NONE, null, 0, false)

        fun mount(key: String, record: SubtitleTimingRecord?) = SubtitleTimingEvent.Mount(key, SubtitleKind.ADDON, true, record)

        fun correctedBy(shiftMs: Long) = SubtitleTimingEvent.VerdictResult.Corrected(
            SubtitleCorrectionSummary(shiftMs, 0, 0, foldable = true, confidence = 920), referenceCues = 200)
    }

    @Test fun rejectedManualWriteDoesNotReleasePendingAlignment() {
        val session = SubtitleTimingSession(null)
        val attempt = session.beginAlignment()!!
        assertFalse(session.applyManualAccepted(1.0, true, admit) { false })
        assertFalse(session.applyCommunityAccepted(900, true, admit) { true })
        assertTrue(session.finishAlignment(attempt, aligned = true))
    }

    @Test fun ownerDenialAndRetirementCannotResetOrSeedAnotherScope() {
        val session = SubtitleTimingSession(null)
        assertTrue(session.applyCommunityAccepted(900, true, admit) { true })
        val attempt = session.beginAlignment()!!
        assertFalse(session.prepareAlignment(attempt, { false }) { fail("Retired owner wrote native delay"); false })
        session.retire()
        assertFalse(session.prepareAlignment(attempt, admit) { fail("Retired source wrote native delay"); false })
        assertFalse(session.finishAlignment(attempt, aligned = true))
        assertNull(session.beginAlignment())
        val next = SubtitleTimingSession(null)
        assertTrue(next.applyCommunityAccepted(900, true, admit) { true })
    }
}
