package com.vortx.android.player

import com.vortx.android.player.subtitles.ReferenceOutcome
import com.vortx.android.player.subtitles.SubtitleCorrectionSummary
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger
import com.vortx.android.player.subtitles.SubtitleReferenceFacts
import com.vortx.android.player.subtitles.SubtitleReferenceQuery
import com.vortx.android.player.subtitles.SubtitleTimingEvent.VerdictResult
import com.vortx.android.player.subtitles.TimedCue
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.*
import org.junit.Test

/** The player seam for subtitle timing (design 5.5, task K4): pure parts, testable without a player. */
class PlayerSubtitleTimingSeamTest {
    private val facts = SubtitleReferenceFacts(40, "eng", false)
    private val job = "7C7456B1-7B5A-45C9-8630-66CF5D708E20"

    private fun aligned(cues: List<SubtitleReferenceQuery.RetimedCue>, offsetMs: Long = 1200, driftPpm: Int = 0) =
        ReferenceOutcome.Aligned(SubtitleReferenceQuery.Aligned(job, "1\n00:00:01,000 --> 00:00:02,000\nx\n\n".toByteArray(), cues,
            SubtitleReferenceQuery.Correction(offsetMs, driftPpm, 900, 9, 10)), facts)

    private fun sent(vararg starts: Long) = starts.map { TimedCue(it, it + 500, "") }
    private fun returned(vararg starts: Long) = starts.map { SubtitleReferenceQuery.RetimedCue(it, it + 500, "x") }
    private val request = PlayerSubtitleSelection(Any(), Any(), null)
    private val newer = PlayerSubtitleSelection(Any(), Any(), null)

    // The machine owns whether a mount is checked (K6): a player attempts only while it reads Checking, or when
    // no machine reads in at all.
    @Test
    fun anAutomaticAttemptRunsOnlyWhileTheMachineIsChecking() {
        assertTrue(permitsAutomaticAttempt(null))
        assertTrue(permitsAutomaticAttempt(com.vortx.android.player.subtitles.SubtitleTimingState.Checking))
        for (state in listOf(
            com.vortx.android.player.subtitles.SubtitleTimingState.Original(
                com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.SETTING_OFF),
            com.vortx.android.player.subtitles.SubtitleTimingState.Original(
                com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.NONE),
            com.vortx.android.player.subtitles.SubtitleTimingState.Hand(
                5L, com.vortx.android.player.subtitles.SubtitleTimingBaseKind.NONE, null, 0L, folded = false),
            com.vortx.android.player.subtitles.SubtitleTimingState.NoFit,
        )) assertFalse(state.toString(), permitsAutomaticAttempt(state))
    }

    @Test fun everyAdapterOutcomeHasOneVerdictMeasuredFromTheCuesTheAppSent() {
        val corrected = SubtitleTimingVerdict.of(aligned(returned(2000, 5000, 9000)), sent(1000, 4000, 8000))
        assertTrue(corrected is SubtitleTimingVerdict.Corrected)
        corrected as SubtitleTimingVerdict.Corrected
        assertEquals(SubtitleCorrectionSummary(1000, 0, 0, true, 900), corrected.summary)
        assertEquals(facts, corrected.facts)
        assertEquals("1\n00:00:01,000 --> 00:00:02,000\nx\n\n", String(corrected.correctedSrt))
        // Unpairable lists (unequal counts, or a file that was not strict SRT): nothing was measured, so the summary
        // carries no number at all. The engine's own offset and rate never stand in (design decision 2).
        val unmeasured = SubtitleCorrectionSummary.unmeasured(900)
        assertFalse(unmeasured.measured)
        assertEquals(SubtitleCorrectionSummary(0, 0, 0, false, 900, measured = false), unmeasured)
        val unpaired = SubtitleTimingVerdict.of(aligned(returned(2000, 5000), offsetMs = 61_000, driftPpm = 40_000), sent(1000))
        assertEquals(unmeasured, (unpaired as SubtitleTimingVerdict.Corrected).summary)
        val notStrict = SubtitleTimingVerdict.of(aligned(returned(2000), 61_000, 40_000), emptyList())
        assertEquals(unmeasured, (notStrict as SubtitleTimingVerdict.Corrected).summary)
        assertTrue(corrected.summary.measured)
        assertEquals(SubtitleTimingVerdict.Rejected(facts), SubtitleTimingVerdict.of(ReferenceOutcome.Rejected(facts), sent(1)))
        assertEquals(SubtitleTimingVerdict.NotEligible, SubtitleTimingVerdict.of(ReferenceOutcome.InvalidInput, sent(1)))
        assertEquals(SubtitleTimingVerdict.EngineUnavailable, SubtitleTimingVerdict.of(ReferenceOutcome.EngineUnavailable, sent(1)))
    }

    // Anti-goal (design 3): no notice or status line names a number the app did not measure. An unmeasured
    // correction against a full reference shows the copy with no number and never folds into a hand value; against
    // a thin reference nothing proves the shift is small, so it is dropped like the thin-reference bar.
    @Test fun aCorrectionTheAppCouldNotMeasureNeverShowsANumber() {
        val libmpv = com.vortx.android.player.subtitles.SubtitleTimingContext(
            settingOn = true, communityGate = true, playerCanCheck = true, delayAvailable = true)
        for (referenceCues in listOf(200, 40, 39, 8)) {
            val unpaired = SubtitleTimingVerdict.of(aligned(returned(2000, 5000), offsetMs = 61_000, driftPpm = 40_000),
                sent(1000)) as SubtitleTimingVerdict.Corrected
            val machine = com.vortx.android.player.subtitles.SubtitleTimingMachine(context = libmpv)
            machine.apply(com.vortx.android.player.subtitles.SubtitleTimingEvent.Mount(
                "addon:A", com.vortx.android.player.subtitles.SubtitleKind.ADDON, eligible = true, record = null))
            val effects = machine.apply(com.vortx.android.player.subtitles.SubtitleTimingEvent.Verdict(
                machine.liveAttempt ?: 1, VerdictResult.Corrected(unpaired.summary, referenceCues)))
            val where = "reference $referenceCues"
            val shown = effects.filterIsInstance<com.vortx.android.player.subtitles.SubtitleTimingEffect.ShowNotice>().map { it.text } +
                machine.status
            shown.forEach { text ->
                assertNull("$where ${text.entry.id}", text.d)
                assertFalse("$where ${text.render()}", text.render().any(Char::isDigit))
            }
            assertNotEquals(where, com.vortx.android.player.subtitles.SubtitleTimingStatus.ST_IN_TIME, machine.status.entry)
            if (referenceCues >= com.vortx.android.player.subtitles.SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES) {
                assertEquals(where, com.vortx.android.player.subtitles.SubtitleTimingState.CorrectedRate(0), machine.state)
            } else {
                assertEquals(where, com.vortx.android.player.subtitles.SubtitleTimingState.Original(
                    com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.NO_REFERENCE), machine.state)
            }
        }
    }

    @Test fun theCorrectedFileIsOwnedAndComparedByContent() {
        val bytes = "1\n00:00:01,000 --> 00:00:02,000\nx\n\n".toByteArray()
        val summary = SubtitleCorrectionSummary(1, 0, 0, true, 900)
        val verdict = SubtitleTimingVerdict.Corrected(summary, bytes, facts)
        bytes[0] = 0
        assertEquals('1', String(verdict.correctedSrt)[0])
        verdict.correctedSrt[0] = 0
        assertEquals('1', String(verdict.correctedSrt)[0])
        assertEquals(verdict, SubtitleTimingVerdict.Corrected(summary, verdict.correctedSrt, facts))
        assertEquals(verdict.hashCode(), SubtitleTimingVerdict.Corrected(summary, verdict.correctedSrt, facts).hashCode())
        assertNotEquals(verdict, SubtitleTimingVerdict.Corrected(summary, byteArrayOf(1), facts))
        assertFalse(verdict.toString().contains("00:00:01"))
    }

    @Test fun theMachineReadsTheReferenceSizeFromEveryVerdict() {
        val summary = SubtitleCorrectionSummary(1, 0, 0, true, 900)
        assertEquals(VerdictResult.Corrected(summary, 40), SubtitleTimingVerdict.Corrected(summary, byteArrayOf(1), facts).result)
        assertEquals(VerdictResult.Rejected(20), SubtitleTimingVerdict.Rejected(SubtitleReferenceFacts(20)).result)
        assertEquals(VerdictResult.NoReference, SubtitleTimingVerdict.NoReference.result)
        assertEquals(VerdictResult.PlayerCannot, SubtitleTimingVerdict.PlayerCannot.result)
        assertEquals(VerdictResult.EngineUnavailable, SubtitleTimingVerdict.EngineUnavailable.result)
        assertEquals(VerdictResult.NotEligible, SubtitleTimingVerdict.NotEligible.result)
    }

    @Test fun aCorrectionCountsOnlyOnceDrawnAndAReplacedAttemptReportsNothing() {
        val corrected = SubtitleTimingVerdict.Corrected(SubtitleCorrectionSummary(1, 0, 0, true, 900), byteArrayOf(1), facts)
        val rejected = SubtitleTimingVerdict.Rejected(facts)
        for (recorded in listOf(null, corrected, rejected)) assertNull(SubtitleTimingVerdict.reported(recorded, SubtitleAttemptEnd.SUPERSEDED))
        for (recorded in listOf(null, corrected, rejected))
            assertEquals(SubtitleTimingVerdict.PlayerCannot, SubtitleTimingVerdict.reported(recorded, SubtitleAttemptEnd.STOPPED))
        assertEquals(corrected, SubtitleTimingVerdict.reported(corrected, SubtitleAttemptEnd.APPLIED))
        assertNull(SubtitleTimingVerdict.reported(rejected, SubtitleAttemptEnd.APPLIED))
        assertEquals(SubtitleTimingVerdict.PlayerCannot, SubtitleTimingVerdict.reported(corrected, SubtitleAttemptEnd.ENDED))
        assertEquals(rejected, SubtitleTimingVerdict.reported(rejected, SubtitleAttemptEnd.ENDED))
        assertEquals(SubtitleTimingVerdict.NoReference, SubtitleTimingVerdict.reported(null, SubtitleAttemptEnd.ENDED))
    }

    @Test fun theSentCuesAreTheTimingsOfTheFileAsSent() {
        val srt = "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n2\n00:01:00,250 --> 00:01:01,000\nTwo\n\n".toByteArray()
        assertEquals(listOf(TimedCue(1000, 2000, ""), TimedCue(60_250, 61_000, "")), SubtitleTimingVerdict.sentCues(srt))
        assertEquals(emptyList<TimedCue>(), SubtitleTimingVerdict.sentCues("not a subtitle".toByteArray()))
        assertEquals(emptyList<TimedCue>(), SubtitleTimingVerdict.sentCues(byteArrayOf()))
    }

    @Test fun aVerdictFollowsTheMountOfTheSameRequestOnceAndANewLoadResetsTheGate() {
        val sent = mutableListOf<PlayerSubtitleTimingEvent>()
        val gate = SubtitleTimingEventGate(sent::add)
        assertFalse(gate.verdict(request, SubtitleTimingVerdict.NoReference))
        assertTrue(gate.mounted(request))
        assertTrue(gate.verdict(request, SubtitleTimingVerdict.NoReference))
        assertFalse(gate.verdict(request, SubtitleTimingVerdict.EngineUnavailable))
        assertTrue(gate.mounted(newer))
        assertFalse(gate.verdict(request, SubtitleTimingVerdict.NoReference))
        gate.reset()
        assertFalse(gate.verdict(newer, SubtitleTimingVerdict.NoReference))
        assertEquals(listOf(PlayerSubtitleTimingEvent.Mounted(request),
            PlayerSubtitleTimingEvent.Verdict(request, SubtitleTimingVerdict.NoReference),
            PlayerSubtitleTimingEvent.Mounted(newer)), sent)
    }

    @Test fun theReferenceIsKeptForItsOwnLoadOnly() {
        val snapshot = SubtitleReferenceSnapshot(SubtitleReferenceSnapshot.Kind.EMBEDDED,
            SubtitleReferenceQuery.referenceWindowEndMs, List(8) { SubtitleReferenceQuery.Timing(it * 1000L, it * 1000L + 500) },
            SubtitleReferenceFacts(8))
        val retention = SubtitleReferenceRetention()
        retention.retain(snapshot, 1L)
        assertNull(retention.snapshot(1L))
        retention.load(1L)
        retention.retain(snapshot, 1L)
        assertEquals(snapshot, retention.snapshot(1L))
        assertNull(retention.snapshot(2L))
        retention.load(1L)
        assertEquals(snapshot, retention.snapshot(1L))
        retention.load(2L)
        assertNull(retention.snapshot(1L))
        assertNull(retention.snapshot(2L))
        retention.retain(snapshot, 1L)
        assertNull(retention.snapshot(2L))
        retention.load(null)
        assertNull(retention.snapshot(null))
    }

    @Test fun timingVariantsAddNoRowAndTheSubtitleKeepsItsOwnName() {
        val ledger = SubtitleMountLedger()
        ledger.record("addon:A", SubtitleMountBase.Original, 3, 10)
        ledger.record("addon:A", SubtitleMountBase.EngineCorrected, 4, 10)
        ledger.record("addon:B", SubtitleMountBase.Original, 5, 10)
        val embedded = PlayerTrack(1, "English", "eng", selected = false)
        val tracks = listOf(embedded, PlayerTrack(3, "Subtitle A", "eng", selected = false),
            PlayerTrack(4, "sub 4", "", selected = true), PlayerTrack(5, "Subtitle B", "fre", selected = false))
        val shown = ledger.presenting(tracks)
        assertEquals(listOf(1, 4, 5), shown.map { it.id })
        assertEquals("Subtitle A", shown[1].title)
        assertEquals("eng", shown[1].lang)
        assertTrue(shown[1].selected)
        // Nothing selected for the subtitle: its original row stands for it.
        val idle = ledger.presenting(tracks.map { it.copy(selected = false) })
        assertEquals(listOf(1, 3, 5), idle.map { it.id })
        assertEquals(tracks, SubtitleMountLedger().presenting(tracks))
        // A variant whose original row is not listed still shows once.
        val only = ledger.presenting(listOf(embedded, PlayerTrack(4, "sub 4", "", selected = false)))
        assertEquals(listOf(1, 4), only.map { it.id })
    }

    @Test fun playersWithoutAutomaticTimingRefuseEverySeamCall() = runBlocking {
        val engine = SilentEngine()
        // An engine that does not say it can check is treated as unable to (design S1: ST_ORIGINAL_PLAYER).
        assertFalse(engine.canCheckSubtitleTiming)
        assertNull(engine.retainedSubtitleReference)
        assertFalse(engine.resetSubtitleDelay())
        assertEquals(PlayerSubtitleMountResult.FAILED, engine.mountPreparedSubtitle(byteArrayOf(1), "eng", request,
            "addon:A", SubtitleMountBase.EngineCorrected))
        assertFalse(engine.reselectMountedSubtitle("addon:A", SubtitleMountBase.Original, request))
        assertNull(withTimeoutOrNull(50) { engine.subtitleTimingEvents.collect { fail("unexpected $it") } })
        assertTrue(engine.subtitleTimingEvents.replayCache.isEmpty())
    }

    private class SilentEngine : PlayerEngine {
        override val state = MutableStateFlow(PlayerState())
        override fun load(playable: com.vortx.android.model.Playable) = Unit
        override fun play() = Unit
        override fun pause() = Unit
        override fun togglePause() = Unit
        override fun seekTo(positionMs: Long) = Unit
        override fun setPlaybackSpeed(speed: Float) = Unit
        override fun selectAudioTrack(id: Int) = Unit
        override fun selectSubtitleTrack(id: Int?) = Unit
        override fun addExternalSubtitle(url: String) = Unit
        override fun setSubtitleDelay(seconds: Double) = Unit
        override fun onEnterBackground() = Unit
        override fun onEnterForeground() = Unit
        override fun release() = Unit
        @androidx.compose.runtime.Composable
        override fun VideoSurface(modifier: androidx.compose.ui.Modifier, emberArgb: Int, scaleMode: VideoScaleMode) = Unit
    }
}
