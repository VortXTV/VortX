package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleCorrectionSummary
import com.vortx.android.player.subtitles.SubtitleEarTool
import com.vortx.android.player.subtitles.SubtitleFrameRatio
import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleReferenceFacts
import com.vortx.android.player.subtitles.SubtitleTimingBaseKind
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingOriginalReason
import com.vortx.android.player.subtitles.SubtitleTimingRecord
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.SubtitleTimingSource
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingMath
import com.vortx.android.player.subtitles.SubtitleTimingStatus
import com.vortx.android.player.subtitles.TimedCue
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** The S1 host (task K6) with a fake player: effects run in order and verdicts come from the event flow. */
class PlayerSubtitleTimingHostTest {
    private val facts = SubtitleReferenceFacts(200, "eng", false)
    private val srt = "1\n00:00:01,000 --> 00:00:02,000\nx\n\n".toByteArray()

    private class FakePort : PlayerSubtitleTimingPort {
        val calls = mutableListOf<String>()
        var resetConfirms = true
        var reselectWorks = true
        var remountWorks = true
        val saved = mutableMapOf<String, SubtitleTimingRecord?>()
        var remounted: PlayerSubtitleSelection? = null
        /** The kept lines of the original file, as the screen would parse them. */
        var original: List<TimedCue>? = null
        var lastPrepared: ByteArray? = null
        var cueReads = 0
        var whilePreparing: (suspend () -> Unit)? = null
        /** What the player answers for a prepared file: FULL when its subtitle budget is spent. */
        var preparedResult = PlayerSubtitleMountResult.MOUNTED

        override suspend fun resetDelay(): Boolean = resetConfirms.also { calls += "reset" }
        override fun applyDelay(seconds: Double): Boolean { calls += "delay $seconds"; return true }
        override suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult {
            calls += "prepared $key ${base.id} ${srt?.size}"
            lastPrepared = srt
            whilePreparing?.invoke()
            return preparedResult
        }
        override suspend fun originalCues(key: String): List<TimedCue>? = original.also { cueReads += 1 }
        override suspend fun parsedCues(srt: ByteArray): List<TimedCue>? = null
        override fun reselect(key: String, base: SubtitleMountBase): Boolean {
            calls += "reselect $key ${base.id}"
            return reselectWorks
        }
        override suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean {
            if (!remountWorks) return false.also { calls += "remount refused $key" }
            val request = PlayerSubtitleSelection(Any(), Any(), null)
            bind(request)
            remounted = request
            calls += "remount $key"
            return true
        }
        override fun save(key: String, record: SubtitleTimingRecord?) { calls += "save $key"; saved[key] = record }
    }

    private val everything = SubtitleTimingCapabilities(
        settingOn = true, communityGate = true, playerCanCheck = true, embeddedDelay = true, externalDelay = true)

    private fun host(port: FakePort, capabilities: SubtitleTimingCapabilities = everything): Pair<PlayerSubtitleTimingHost, SubtitleTimingSession> {
        val session = SubtitleTimingSession(null)
        return PlayerSubtitleTimingHost(session, port).also { it.updateCapabilities(capabilities) } to session
    }

    private fun corrected(shiftMs: Long, ratePpm: Int = 0) = SubtitleTimingVerdict.Corrected(
        SubtitleCorrectionSummary(shiftMs, ratePpm, 0, foldable = true, confidence = 900), srt, facts)

    @Test fun localCompanionFollowsTheReferenceShiftWithoutChangingTheManualControl() = runBlocking {
        val (host, _) = host(FakePort())
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("file:picked", SubtitleKind.FILE, eligible = true, record = null, request = request) {}
        assertEquals(0L, host.ui.value.companionOffsetMs)
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1_500)))
        val ui = host.ui.value
        assertEquals(0.0, ui.handSeconds, 0.0)
        assertEquals(1_500L, ui.companionOffsetMs)
        val companion = ReadingTrack(lines(1_000, 4_000))
        val offset = checkNotNull(ui.companionOffsetMs)
        assertNull(companion.at(2_499, offset))
        assertEquals("line 0", companion.at(2_500, offset))
        host.step(0.1)
        assertEquals(1_600L, host.ui.value.companionOffsetMs)
    }

    @Test fun localCompanionFollowsTheCommunityShiftAndForgetsItOnUnload() = runBlocking {
        val (host, _) = host(FakePort(), everything.copy(playerCanCheck = false))
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("file:picked", SubtitleKind.FILE, eligible = true, record = null, request = request) {}
        host.communityShift(2_000)
        assertEquals(2_000L, host.ui.value.companionOffsetMs)
        assertEquals(0.0, host.ui.value.handSeconds, 0.0)
        host.load()
        assertNull(host.ui.value.companionOffsetMs)
    }

    @Test fun localCompanionUsesTheRatioAndSignedHandOffsetExactlyOnce() = runBlocking {
        val cues = lines(1_000, 6_000)
        val (host, _) = host(FakePort().apply { original = cues })
        val record = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, SubtitleFrameRatio.R24_25.id, 0, folded = false)
        host.mount("file:picked", SubtitleKind.FILE, eligible = true, record = record, request = null) {}
        val ui = host.ui.value
        val companion = ReadingTrack(checkNotNull(SubtitleTimingMath.retimed(cues, checkNotNull(ui.ratio))))
        val offset = checkNotNull(ui.companionOffsetMs)
        assertEquals(300L, offset)
        assertNull(companion.at(1_259, offset))
        assertEquals("line 0", companion.at(1_260, offset))
        host.step(-0.5)
        assertEquals(-200L, host.ui.value.companionOffsetMs)
    }

    @Test fun localCompanionRefusesAnEngineTimelineEvenWithAHandStep() = runBlocking {
        for (correction in listOf(corrected(800, ratePpm = 40_000), SubtitleTimingVerdict.Corrected(
            SubtitleCorrectionSummary(800, 0, 400, foldable = false, confidence = 900), srt, facts))) {
            val (host, _) = host(FakePort())
            val request = PlayerSubtitleSelection(Any(), Any(), null)
            host.mount("file:picked", SubtitleKind.FILE, eligible = true, record = null, request = request) {}
            host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, correction))
            assertNull(host.ui.value.companionOffsetMs)
            host.step(0.1)
            assertEquals(0.1, host.ui.value.handSeconds, 0.0)
            assertNull(host.ui.value.companionOffsetMs)
        }
    }

    @Test fun aMountResetsTheDelayBeforeTheRawFileAndOnlyItsOwnRequestsVerdictCorrectsIt() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { port.calls += "raw" }
        assertEquals(listOf("reset", "raw"), port.calls)
        assertEquals(SubtitleTimingState.Checking, session.timingState)
        assertEquals(listOf(SubtitleTimingStatus.ST_CHECKING), host.ui.value.statusRows.map { it.entry })
        assertEquals("addon:a", host.ui.value.activeKey)
        assertTrue(host.ui.value.externalActive)

        // A verdict for any other request (an older pick) changes nothing.
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(PlayerSubtitleSelection(Any(), Any(), null), corrected(1500)))
        assertEquals(SubtitleTimingState.Checking, session.timingState)

        host.onPlayerEvent(PlayerSubtitleTimingEvent.Mounted(request))
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        assertTrue(session.timingState is SubtitleTimingState.Corrected)
        val ui = host.ui.value
        assertEquals(SubtitleTimingNotice.N_CORRECTED, ui.notice?.entry)
        assertEquals("+1.5", ui.notice?.d)
        assertEquals(setOf("addon:a"), ui.fits)
        assertEquals(SubtitleTimingRow.R_USE_ORIGINAL, ui.rows.first())
        // The same verdict delivered again is not a second result.
        val serial = ui.noticeSerial
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        assertEquals(serial, host.ui.value.noticeSerial)
    }

    @Test fun aPlayerThatCannotCheckLeavesTheOriginalTimingAndThenTheHeldCommunityShiftApplies() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("pool:7", SubtitleKind.POOL, eligible = true, record = null, request = request) { port.calls += "raw" }
        host.communityShift(2_000)
        assertEquals(SubtitleTimingState.Checking, session.timingState)
        assertFalse(port.calls.any { it.startsWith("delay") })
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, SubtitleTimingVerdict.PlayerCannot))
        assertTrue(port.calls.contains("delay 2.0"))
        assertEquals(SubtitleTimingStatus.ST_COMMUNITY, host.ui.value.statusRows.single().entry)
        assertEquals(SubtitleTimingNotice.N_COMMUNITY, host.ui.value.notice?.entry)
        assertTrue(host.ui.value.fits.isEmpty())
    }

    @Test fun keepingOpeningAndForgettingDownloadedCaptionsNeitherWakeThePoolNorApplyItsOffsets() = runBlocking {
        val port = FakePort()
        val media3 = everything.copy(playerCanCheck = false, embeddedDelay = false)
        val (host, _) = host(port, media3)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        // With consent and a thin inventory the initial lookup can return before a file is picked.
        host.communityShift(2_000)
        val off = host.ui.value.communityExternalActive
        assertFalse(off)
        host.mount("file:chosen", SubtitleKind.FILE, eligible = true, record = null, request = request,
            localDownload = true) { port.calls += "chosen" }
        assertTrue(host.ui.value.externalActive)
        assertTrue(host.ui.value.localDownload)
        assertEquals(off, host.ui.value.communityExternalActive)
        host.subtitleOff()
        assertEquals(off, host.ui.value.communityExternalActive)
        host.mount(DOWNLOAD_CAPTION_KEY, SubtitleKind.FILE, eligible = false, record = null, request = request) {
            port.calls += "reopened"
        }
        host.updateCapabilities(media3)
        host.communityShift(4_000)
        assertTrue(host.ui.value.externalActive)
        assertTrue(host.ui.value.localDownload)
        assertEquals(off, host.ui.value.communityExternalActive)
        assertEquals(listOf("reset", "chosen", "reset", "reopened"), port.calls)
        host.subtitleOff()
        assertEquals(off, host.ui.value.communityExternalActive)
        // The original shift still belongs to ordinary network subtitles. A late result must not replace it.
        host.mount("addon:online", SubtitleKind.ADDON, eligible = true, record = null, request = request) {}
        assertTrue(host.ui.value.communityExternalActive)
        assertEquals("delay 2.0", port.calls.last())
    }

    @Test fun anUnconfirmedResetMountsTheFileWithNoAttempt() = runBlocking {
        val port = FakePort().apply { resetConfirms = false }
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { port.calls += "raw" }
        assertEquals(listOf("reset", "raw"), port.calls)
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL_PLAYER, host.ui.value.statusRows.single().entry)
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        assertFalse(session.timingState is SubtitleTimingState.Corrected)
    }

    @Test fun voiceUsesOnlyTheMountedDocumentAndItsCurrentTiming() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port)
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        val local = lines(1_000, 3_000)
        host.mount("file:a", SubtitleKind.ADDON, true, record, null) {}
        assertNull(host.voiceTimeline("file:a", local))
        host.mount("file:a", SubtitleKind.FILE, true, record, null) {}
        assertNull(host.voiceTimeline("file:b", local))
        val timeline = host.voiceTimeline("file:a", local)!!
        assertEquals(local, timeline.cues)
        assertEquals(1_200, timeline.offsetMs)
        assertTrue(timeline.current())
        assertEquals(0, port.cueReads)
        host.step(-0.5)
        assertFalse(timeline.current())
        val shifted = host.voiceTimeline("file:a", local)!!
        assertEquals(700, shifted.offsetMs)
        host.mount("file:a", SubtitleKind.FILE, true, record, null) {}
        assertFalse(shifted.current())
        port.original = local
        host.chooseRatio(SubtitleFrameRatio.R25_23976)
        val retimed = host.voiceTimeline("file:a", local)!!
        assertEquals(SubtitleTimingMath.retimed(local, SubtitleFrameRatio.R25_23976), retimed.cues)
        host.subtitleOff()
        assertFalse(retimed.current())
        assertNull(host.voiceTimeline("file:a", local))
    }

    @Test fun aSavedHandTimingIsRestoredWithoutAnAttemptAndStepsAreSavedPerSubtitle() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { port.calls += "raw" }
        assertEquals(listOf("raw", "delay 1.2"), port.calls)
        assertEquals(SubtitleTimingStatus.ST_HAND, host.ui.value.statusRows.single().entry)
        assertEquals(1.2, host.ui.value.handSeconds, 0.0)
        assertEquals(SubtitleTimingRow.R_BACK_AUTO, host.ui.value.rows.first())

        port.calls.clear()
        host.step(-0.5)
        assertEquals(listOf("delay 0.7", "save addon:a"), port.calls)
        assertEquals(7L, port.saved["addon:a"]?.handTenths)
        assertTrue(session.timingState is SubtitleTimingState.Hand)
    }

    @Test fun backToAutomaticForgetsTheRecordAndMountsTheFileAgainForANewAttempt() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { port.calls += "raw" }
        port.calls.clear()
        host.pick(SubtitleTimingRow.R_BACK_AUTO)
        assertEquals(listOf("save addon:a", "reset", "reselect addon:a original", "remount addon:a"), port.calls)
        assertNull(port.saved["addon:a"])
        assertEquals(SubtitleTimingState.Checking, session.timingState)
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(checkNotNull(port.remounted), SubtitleTimingVerdict.NoReference))
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL_NOREF, host.ui.value.statusRows.single().entry)
        assertEquals(SubtitleTimingNotice.N_NO_AUTO, host.ui.value.notice?.entry)
    }

    // Rule 1b for every list that resets the delay: when the zero write is not confirmed the machine's answer
    // replaces the rest of the list, so nothing queued behind the reset (an attempt, a save) runs on its own.
    @Test fun anUnconfirmedResetWithTheSettingOffMountsTheFileAndSaysThisPlayerCannotCheck() = runBlocking {
        val port = FakePort().apply { resetConfirms = false }
        val (host, session) = host(port, everything.copy(settingOn = false))
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = null) { port.calls += "raw" }
        assertEquals(listOf("reset", "raw"), port.calls)
        assertEquals(SubtitleTimingState.Original(com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.PLAYER_CANNOT),
            session.timingState)
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL_PLAYER, host.ui.value.statusRows.single().entry)
    }

    @Test fun anUnconfirmedResetAfterUseOriginalLeavesTheCorrectionAndSavesNothing() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { port.calls += "raw" }
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Mounted(request))
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        port.calls.clear()
        port.resetConfirms = false
        host.pick(SubtitleTimingRow.R_USE_ORIGINAL)
        assertEquals(listOf("reset"), port.calls)
        assertFalse(port.saved.containsKey("addon:a"))
        assertEquals(SubtitleTimingState.Corrected(com.vortx.android.player.subtitles.SubtitleTimingSource.REFERENCE, 1500, true),
            session.timingState)
        assertEquals(SubtitleTimingStatus.ST_CORRECTED, host.ui.value.statusRows.single().entry)
        assertEquals(SubtitleTimingRow.R_USE_ORIGINAL, host.ui.value.rows.first())
    }

    @Test fun anUnconfirmedResetOnBackToAutomaticReselectsTheFileWithNoAttempt() = runBlocking {
        for (settingOn in listOf(true, false)) {
            val port = FakePort()
            val (host, session) = host(port, everything.copy(settingOn = settingOn))
            val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
            host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { port.calls += "raw" }
            port.calls.clear()
            port.resetConfirms = false
            host.pick(if (settingOn) SubtitleTimingRow.R_BACK_AUTO else SubtitleTimingRow.R_REMOVE_HAND)
            assertEquals("setting $settingOn", listOf("save addon:a", "reset", "reselect addon:a original"), port.calls)
            assertNull(port.remounted)
            assertEquals(SubtitleTimingState.Original(com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.PLAYER_CANNOT),
                session.timingState)
            assertEquals(SubtitleTimingStatus.ST_ORIGINAL_PLAYER, host.ui.value.statusRows.single().entry)
            assertEquals(if (settingOn) SubtitleTimingNotice.N_NO_AUTO else null, host.ui.value.notice?.entry)
        }
    }

    @Test fun aStepAfterAnEngineCorrectionWithDriftMountsTheEnginesFileFirst() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(800, ratePpm = 40_000)))
        assertEquals(SubtitleTimingStatus.ST_CORRECTED_RATE, host.ui.value.statusRows.single().entry)
        port.calls.clear()
        host.step(0.1)
        assertEquals(listOf("prepared addon:a engineCorrected ${srt.size}", "delay 0.1", "save addon:a"), port.calls)
    }

    // Design 5.7: a viewer change whose prepared file the player cannot show does not happen. The subtitle and its
    // timing stay exactly as they were: no delay is written, nothing is saved and the page does not move.

    @Test fun aStepOnTheEnginesFileThatThePlayerCannotShowChangesNothing() = runBlocking {
        for (refusal in listOf(PlayerSubtitleMountResult.FULL, PlayerSubtitleMountResult.FAILED)) {
            val port = FakePort()
            val (host, session) = host(port)
            val request = PlayerSubtitleSelection(Any(), Any(), null)
            host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
            val summary = SubtitleCorrectionSummary(800, 0, 400, foldable = false, confidence = 900)
            host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, SubtitleTimingVerdict.Corrected(summary, srt, facts)))
            val before = session.timingState
            assertEquals(SubtitleTimingState.Corrected(SubtitleTimingSource.REFERENCE, 800, foldable = false), before)
            val ui = host.ui.value
            port.calls.clear()
            port.preparedResult = refusal
            host.step(0.1)
            host.pick(SubtitleTimingRow.R_STEP_LATER_COARSE)
            val prepared = "prepared addon:a engineCorrected ${srt.size}"
            assertEquals("$refusal", listOf(prepared, prepared), port.calls)
            assertTrue("$refusal", port.saved.isEmpty())
            assertEquals("$refusal", before, session.timingState)
            assertEquals("$refusal", ui.statusRows, host.ui.value.statusRows)
            assertEquals("$refusal", ui.rows, host.ui.value.rows)
            assertEquals("$refusal", 0.0, host.ui.value.handSeconds, 0.0)
            if (refusal == PlayerSubtitleMountResult.FULL) {
                // Said once per load, however many changes the spent budget refuses.
                assertEquals(SubtitleTimingNotice.N_SUB_LIMIT, host.ui.value.notice?.entry)
                assertEquals(ui.noticeSerial + 1, host.ui.value.noticeSerial)
            } else {
                assertEquals(ui.notice, host.ui.value.notice)
                assertEquals(ui.noticeSerial, host.ui.value.noticeSerial)
            }
            // Once the player can show the file, the same step runs as usual.
            port.calls.clear()
            port.preparedResult = PlayerSubtitleMountResult.MOUNTED
            host.step(0.1)
            assertEquals("$refusal", listOf(prepared, "delay 0.1", "save addon:a"), port.calls)
        }
    }

    @Test fun aFrameRateChoiceThatThePlayerCannotShowChangesNothing() = runBlocking {
        for (refusal in listOf(PlayerSubtitleMountResult.FULL, PlayerSubtitleMountResult.FAILED)) {
            val port = FakePort().apply { original = lines(1_000, 600_000) }
            val (host, session) = mounted(port)
            host.step(0.5)
            val before = session.timingState
            val ui = host.ui.value
            port.calls.clear()
            port.saved.clear()
            port.preparedResult = refusal
            host.chooseRatio(SubtitleFrameRatio.R25_23976)
            assertEquals("$refusal", 1, port.calls.size)
            assertTrue("$refusal", port.calls.single().startsWith("prepared addon:a ratio:r25_23976 "))
            assertTrue("$refusal", port.saved.isEmpty())
            assertEquals("$refusal", before, session.timingState)
            assertNull("$refusal", host.ui.value.ratio)
            assertEquals("$refusal", ui.statusRows, host.ui.value.statusRows)
            assertEquals("$refusal", ui.rows, host.ui.value.rows)
            assertEquals("$refusal", 0.5, host.ui.value.handSeconds, 0.0)
            val limit = if (refusal == PlayerSubtitleMountResult.FULL) SubtitleTimingNotice.N_SUB_LIMIT else ui.notice?.entry
            assertEquals("$refusal", limit, host.ui.value.notice?.entry)
        }
    }

    @Test fun aFrameRateChoiceThatCannotBeShownWhileCheckingKeepsTheAttempt() = runBlocking {
        val port = FakePort().apply {
            original = lines(1_000, 600_000)
            preparedResult = PlayerSubtitleMountResult.FULL
        }
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
        host.chooseRatio(SubtitleFrameRatio.R25_23976)
        assertEquals(SubtitleTimingState.Checking, session.timingState)
        assertEquals(SubtitleTimingStatus.ST_CHECKING, host.ui.value.statusRows.single().entry)
        assertEquals(SubtitleTimingNotice.N_SUB_LIMIT, host.ui.value.notice?.entry)
        // The attempt the refused choice would have cancelled still answers.
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        assertTrue(session.timingState is SubtitleTimingState.Corrected)
        assertEquals(SubtitleTimingNotice.N_CORRECTED, host.ui.value.notice?.entry)

        // A new load says the limit again, once.
        host.load()
        host.mount("addon:a", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        val serial = host.ui.value.noticeSerial
        host.chooseRatio(SubtitleFrameRatio.R25_23976)
        host.chooseRatio(SubtitleFrameRatio.R24_25)
        assertEquals(SubtitleTimingNotice.N_SUB_LIMIT, host.ui.value.notice?.entry)
        assertEquals(serial + 1, host.ui.value.noticeSerial)
        assertTrue(port.saved.isEmpty())
    }

    @Test fun anEmbeddedTrackOnAPlayerWithNoDelayShowsTheFixedLinesAndNoRows() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port, everything.copy(embeddedDelay = false))
        host.mount("embedded:en:x", SubtitleKind.EMBEDDED, eligible = false, record = null, request = null) { }
        val ui = host.ui.value
        assertEquals(listOf(SubtitleTimingStatus.ST_FIXED, SubtitleTimingStatus.ST_FIXED_HINT), ui.statusRows.map { it.entry })
        assertTrue(ui.rows.isEmpty())
        assertFalse(ui.externalActive)
    }

    // H6: the viewer's pick of an embedded track is drawn only after the delay of the subtitle before it is gone,
    // exactly where an external subtitle's raw mount goes; a restored hand value is written after the pick.
    @Test fun anEmbeddedPickIsSelectedOnlyAfterTheDelayIsReset() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        host.mount("embedded:eng:1", SubtitleKind.EMBEDDED, eligible = false, record = null, request = null) {
            port.calls += "select"
        }
        assertEquals(listOf("reset", "select"), port.calls)
        assertEquals(SubtitleTimingState.Original(com.vortx.android.player.subtitles.SubtitleTimingOriginalReason.NOT_ELIGIBLE),
            session.timingState)

        port.calls.clear()
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        host.mount("embedded:eng:2", SubtitleKind.EMBEDDED, eligible = false, record = record, request = null) {
            port.calls += "select"
        }
        assertEquals(listOf("select", "delay 1.2"), port.calls)

        // An unconfirmed zero write still shows the viewer's pick, once, after the reset was tried.
        port.calls.clear()
        port.resetConfirms = false
        host.mount("embedded:eng:3", SubtitleKind.EMBEDDED, eligible = false, record = null, request = null) {
            port.calls += "select"
        }
        assertEquals(listOf("reset", "select"), port.calls)
    }

    @Test fun theToolRowsAreOfferedForAnExternalSubtitleAndOffClearsTheSubtitle() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        assertTrue(PlayerSubtitleTimingHost.SURFACE_ROWS.containsAll(host.ui.value.rows))
        assertTrue(host.ui.value.rows.containsAll(listOf(SubtitleTimingRow.R_LINE, SubtitleTimingRow.R_TAP, SubtitleTimingRow.R_RATIO)))
        // No player exposes an embedded track's text: no line tool and no frame rate fix, but the ear tool works.
        host.mount("embedded:eng:0", SubtitleKind.EMBEDDED, eligible = false, record = null, request = null) { }
        assertFalse(host.ui.value.rows.contains(SubtitleTimingRow.R_LINE))
        assertFalse(host.ui.value.rows.contains(SubtitleTimingRow.R_RATIO))
        assertTrue(host.ui.value.rows.contains(SubtitleTimingRow.R_TAP))
        host.subtitleOff()
        assertNull(host.ui.value.activeKey)
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL, host.ui.value.statusRows.single().entry)
    }

    @Test fun aPlayerThatKeepsNoVariantsMountsTheOriginalFileAgainForUseOriginal() = runBlocking {
        val port = FakePort().apply { reselectWorks = false }
        val (host, session) = host(port)
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, corrected(1500)))
        port.calls.clear()
        host.pick(SubtitleTimingRow.R_USE_ORIGINAL)
        assertEquals(listOf("reset", "reselect addon:a original", "remount addon:a", "save addon:a"), port.calls)
        // The original file mounted again carries no attempt: its verdict is not a result. The viewer's choice
        // is a hand timing of zero, which no player may correct over.
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(checkNotNull(port.remounted), corrected(900)))
        assertTrue(session.timingState is SubtitleTimingState.Hand)
        assertEquals(SubtitleTimingStatus.ST_HAND_ORIGINAL, host.ui.value.statusRows.single().entry)
        assertFalse(permitsAutomaticAttempt(session.timingState))
    }

    @Test fun anAttemptThatCannotMountTheFileAgainEndsAsOneThePlayerCannotCheck() = runBlocking {
        val port = FakePort().apply { remountWorks = false }
        val (host, session) = host(port)
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { }
        host.pick(SubtitleTimingRow.R_BACK_AUTO)
        assertTrue(port.calls.contains("remount refused addon:a"))
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL_PLAYER, host.ui.value.statusRows.single().entry)
        assertFalse(session.timingState == SubtitleTimingState.Checking)
    }

    @Test fun aFileThatNeverReachedTheScreenTakesItsTimingStateWithIt() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port)
        val failed = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = failed) {
            host.mountEnded(failed, PlayerExternalSubtitleSelectionResult.FAILED)
        }
        assertNull(host.ui.value.activeKey)
        assertFalse(host.ui.value.externalActive)

        val full = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:b", SubtitleKind.ADDON, eligible = true, record = null, request = full) {
            host.mountEnded(full, PlayerExternalSubtitleSelectionResult.LIMIT)
        }
        assertNull(host.ui.value.activeKey)
        assertEquals(SubtitleTimingNotice.N_SUB_LIMIT, host.ui.value.notice?.entry)

        val shown = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:c", SubtitleKind.ADDON, eligible = true, record = null, request = shown) {
            host.mountEnded(shown, PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT)
        }
        assertEquals("addon:c", host.ui.value.activeKey)
        assertEquals(SubtitleTimingStatus.ST_CHECKING, host.ui.value.statusRows.single().entry)
    }

    @Test fun aNewerMountStopsWhatTheOlderOneHadLeftToDo() = runBlocking {
        val port = FakePort()
        val (host, session) = host(port)
        val record = SubtitleTimingRecord(12, SubtitleTimingBaseKind.NONE, null, 0, folded = false)
        val newer = PlayerSubtitleSelection(Any(), Any(), null)
        // While the older file is mounting, the viewer picks another one.
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = PlayerSubtitleSelection(Any(), Any(), null)) {
            port.calls += "raw a"
            host.mount("addon:b", SubtitleKind.ADDON, eligible = true, record = null, request = newer) { port.calls += "raw b" }
        }
        // The older hand delay is never written over the newer subtitle.
        assertEquals(listOf("raw a", "reset", "raw b"), port.calls)
        assertEquals("addon:b", host.ui.value.activeKey)
        assertEquals(SubtitleTimingState.Checking, session.timingState)
    }

    private fun lines(vararg startsMs: Long) = startsMs.mapIndexed { index, start -> TimedCue(start, start + 1_500, "line $index") }

    private suspend fun mounted(port: FakePort, key: String = "addon:a"): Pair<PlayerSubtitleTimingHost, SubtitleTimingSession> {
        val (host, session) = host(port)
        host.mount(key, SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        port.calls.clear()
        return host to session
    }

    @Test fun aFrameRateChoiceMountsTheKeptLinesRetimedAndOffKeepsTheHandValue() = runBlocking {
        val port = FakePort().apply { original = lines(1_000, 600_000) }
        val (host, session) = mounted(port)
        host.step(0.5)
        port.calls.clear()
        val ratio = SubtitleFrameRatio.R25_23976
        host.chooseRatio(ratio)
        val expected = checkNotNull(SubtitleTimingMath.srt(checkNotNull(SubtitleTimingMath.retimed(lines(1_000, 600_000), ratio))))
        assertEquals(listOf("prepared addon:a ratio:r25_23976 ${expected.size}", "delay 0.5", "save addon:a"), port.calls)
        assertArrayEquals(expected, port.lastPrepared)
        assertEquals(ratio, host.ui.value.ratio)
        assertEquals(ratio, (session.timingState as SubtitleTimingState.Hand).ratio)

        port.calls.clear()
        host.chooseRatio(null)
        assertEquals(listOf("reselect addon:a original", "delay 0.5", "save addon:a"), port.calls)
        val hand = session.timingState as SubtitleTimingState.Hand
        assertEquals(SubtitleTimingBaseKind.NONE, hand.baseKind)
        assertEquals(5L, hand.tenths)
        assertNull(host.ui.value.ratio)
    }

    @Test fun aFrameRateThatPushesALinePastTheTimelineIsRefusedAndNothingChanges() = runBlocking {
        val last = SubtitleTimingContract.CUE_TIMELINE_MAX_MS - 10_000
        val port = FakePort().apply { original = lines(1_000, last) }
        val (host, session) = mounted(port)
        val before = session.timingState
        host.chooseRatio(SubtitleFrameRatio.R25_23976)
        assertTrue(port.calls.isEmpty())
        assertEquals(before, session.timingState)
        // With no kept lines there is nothing to retime either.
        port.original = null
        host.mount("addon:b", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        port.calls.clear()
        host.chooseRatio(SubtitleFrameRatio.R24_25)
        assertTrue(port.calls.isEmpty())
        assertNull(host.ui.value.ratio)
    }

    @Test fun aSavedFrameRateFixIsMountedAgainFromTheKeptLines() = runBlocking {
        val port = FakePort().apply { original = lines(1_000, 600_000) }
        val (host, _) = host(port)
        val record = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, SubtitleFrameRatio.R24_25.id, 0, folded = false)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { port.calls += "raw" }
        val size = SubtitleTimingMath.srt(checkNotNull(SubtitleTimingMath.retimed(lines(1_000, 600_000), SubtitleFrameRatio.R24_25)))?.size
        assertTrue(port.calls.toString(), port.calls.contains("prepared addon:a ratio:r24_25 $size"))
        assertFalse(port.calls.contains("raw"))
    }

    @Test fun aSavedFrameRateFixThatThePlayerCannotShowIsARestoreFailureOnTheOriginalFile() = runBlocking {
        // Design H3, as on Apple: the pick is mounted again without prepared files, so it ends in original
        // (restore failed) on the original file with the delay reset. The saved delay is never written and the
        // record is kept.
        for (refusal in listOf(PlayerSubtitleMountResult.FULL, PlayerSubtitleMountResult.FAILED)) {
            val port = FakePort().apply {
                original = lines(1_000, 600_000)
                preparedResult = refusal
            }
            val (host, session) = host(port)
            val record = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, SubtitleFrameRatio.R24_25.id, 0, folded = false)
            host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = record, request = null) { port.calls += "raw" }
            val size = SubtitleTimingMath.srt(checkNotNull(SubtitleTimingMath.retimed(lines(1_000, 600_000), SubtitleFrameRatio.R24_25)))?.size
            assertEquals("$refusal", listOf("prepared addon:a ratio:r24_25 $size", "reset", "raw"), port.calls)
            assertTrue("$refusal", port.saved.isEmpty())
            assertEquals("$refusal", SubtitleTimingState.Original(SubtitleTimingOriginalReason.RESTORE_FAILED), session.timingState)
            val ui = host.ui.value
            assertEquals("$refusal", SubtitleTimingStatus.ST_RESTORE_FAILED, ui.statusRows.first().entry)
            assertEquals("$refusal", SubtitleTimingNotice.N_RESTORE_FAILED, ui.notice?.entry)
            assertNull("$refusal", ui.ratio)
            assertEquals("$refusal", 0.0, ui.handSeconds, 0.0)
            assertEquals("$refusal", "addon:a", ui.activeKey)
        }
    }

    @Test fun aLinePickedAtAPauseSetsTheHandValueAndResumesOnlyAfterTheToolsOwnPause() = runBlocking {
        val port = FakePort().apply { original = lines(598_000, 601_000, 605_000) }
        val (host, session) = mounted(port)
        host.playback(paused = true, positionMs = 600_000)
        host.openLine()
        val list = checkNotNull(host.ui.value.line)
        assertFalse(list.waiting)
        assertEquals(listOf(0, 1, 2), list.lines.map { it.index })
        assertEquals(1, list.focusIndex) // nearest to the pause less the reaction allowance
        assertEquals("line 1", list.lines[1].text)

        // The viewer paused: the pick does not resume playback.
        assertFalse(host.pickLine(1))
        assertEquals(listOf("delay -1.2"), port.calls)
        assertEquals(SubtitleTimingNotice.N_HAND, host.ui.value.notice?.entry)
        assertNull("the picker closes", host.ui.value.line)

        // Opened while playing: no list, the tool waits. Its own Pause anchors and the pick resumes.
        port.calls.clear()
        host.playback(paused = false, positionMs = 604_000)
        host.openLine()
        assertTrue(checkNotNull(host.ui.value.line).waiting)
        assertTrue(checkNotNull(host.ui.value.line).lines.isEmpty())
        assertFalse("nothing to pick while waiting", host.pickLine(2))
        assertTrue(port.calls.isEmpty())
        assertTrue(host.requestLinePause())
        host.playback(paused = true, positionMs = 606_000)
        assertTrue(host.pickLine(2))
        assertEquals(listOf("delay 0.8"), port.calls)
        assertEquals(8L, (session.timingState as SubtitleTimingState.Hand).tenths)
    }

    @Test fun aSeekWhileTheLineToolIsOpenDropsTheAnchorAndAPauseAfterASeekIsNotAnAnchor() = runBlocking {
        val port = FakePort().apply { original = lines(598_000, 601_000) }
        val (host, _) = mounted(port)
        host.playback(paused = true, positionMs = 600_000)
        host.openLine()
        host.seeked(positionMs = 640_000)
        assertTrue(checkNotNull(host.ui.value.line).waiting)
        assertFalse(host.pickLine(1))
        host.closeLine()
        // Opened while paused but after a seek since the pause: the tool waits for a new pause.
        host.openLine()
        assertTrue(checkNotNull(host.ui.value.line).waiting)
        assertTrue(port.calls.isEmpty())
    }

    @Test fun onlyShowDriftFromTheActiveAndMeasuredCorrection() = runBlocking {
        val (host, _) = host(FakePort())
        for ((verdict, expected) in listOf(
            corrected(900, -1_000) to -3_600L,
            corrected(900, 40_000) to 144_000L,
            SubtitleTimingVerdict.Corrected(SubtitleCorrectionSummary.unmeasured(900), srt, facts) to null,
        )) {
            val request = PlayerSubtitleSelection(Any(), Any(), null)
            host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
            assertNull(host.ui.value.driftPerHourMs)
            host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, verdict))
            assertEquals(expected, host.ui.value.driftPerHourMs)
            host.pick(SubtitleTimingRow.R_USE_ORIGINAL)
            assertNull(host.ui.value.driftPerHourMs)
        }
    }

    @Test fun retiredSelectionDoesNotApplyTheRatioOrItsFallbackEvenWhenThePlayerRemainsCurrent() = runBlocking {
        val port = FakePort().apply { original = lines(60_000, 1_200_000) }
        val (host, _) = mounted(port)
        host.playback(paused = true, positionMs = 60_000L * 1001 / 960 + 250)
        host.openLine()
        host.pickLine(0)
        host.playback(paused = false, positionMs = 70_000)
        host.playback(paused = true, positionMs = 1_200_000L * 1001 / 960 + 250)
        host.openLine()
        port.calls.clear()
        port.preparedResult = PlayerSubtitleMountResult.SUPERSEDED
        host.pickLine(1)
        assertTrue(port.calls.toString(), port.calls.singleOrNull()?.startsWith("prepared ") == true)
        assertNull(host.ui.value.ratio)
        assertFalse(host.ui.value.lineMarked)
        assertTrue(port.saved.isEmpty())
    }

    @Test fun replacingTheFileDuringRatioApplicationDropsTheOldDelayAndSave() = runBlocking {
        val port = FakePort().apply { original = lines(60_000, 1_200_000) }
        val (host, _) = mounted(port)
        port.whilePreparing = {
            host.mount("addon:b", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
            port.calls.clear()
        }
        host.chooseRatio(SubtitleFrameRatio.R25_23976)
        assertEquals("addon:b", host.ui.value.activeKey)
        assertNull(host.ui.value.ratio)
        assertTrue(port.calls.toString(), port.calls.isEmpty())
    }

    @Test fun aRemountEvenWithTheSameLabelCannotReuseTheEarlierCutOrItsAnchor() = runBlocking {
        val port = FakePort().apply { original = lines(60_000, 1_200_000) }
        val (host, session) = mounted(port)
        host.playback(paused = true, positionMs = 60_000L * 1001 / 960 + 400 + 250)
        host.openLine()
        host.pickLine(0)
        host.playback(paused = false, positionMs = 70_000)
        port.original = lines(65_000, 1_251_000)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        port.calls.clear()
        host.playback(paused = true, positionMs = 1_251_900)
        host.openLine()
        host.pickLine(1)
        assertEquals(2, port.cueReads)
        val hand = session.timingState as SubtitleTimingState.Hand
        assertNull(hand.ratio)
        assertEquals(7L, hand.tenths)
        assertFalse(port.calls.any { it.startsWith("prepared ") })
    }

    @Test fun twoMatchedLinesFarApartApplyTheFrameRateFixTheyMeasure() = runBlocking {
        val ratio = SubtitleFrameRatio.R25_23976
        val port = FakePort().apply { original = lines(60_000, 1_200_000) }
        val (host, session) = mounted(port)
        host.playback(paused = true, positionMs = 60_000L * 1001 / 960 + 400 + 250)
        host.openLine()
        host.pickLine(0)
        assertEquals(30L, (session.timingState as SubtitleTimingState.Hand).tenths)
        port.calls.clear()
        host.playback(paused = false, positionMs = 70_000)
        host.playback(paused = true, positionMs = 1_200_000L * 1001 / 960 + 400 + 250)
        host.openLine()
        host.pickLine(1)
        val hand = session.timingState as SubtitleTimingState.Hand
        assertEquals(ratio, hand.ratio)
        assertEquals(4L, hand.tenths)
        assertTrue(port.calls.toString(), port.calls.first().startsWith("prepared addon:a ratio:r25_23976"))
        assertEquals("delay 0.4", port.calls.filter { it.startsWith("delay") }.last())
        assertEquals(SubtitleTimingNotice.N_RATIO, host.ui.value.notice?.entry)
        assertEquals(ratio, host.ui.value.notice?.ratio)
        host.step(0.1)
        host.chooseRatio(null)
        host.step(-0.1)
        assertTrue("A measured shift and its adjustments belong only to this cut", port.saved.isEmpty())
        host.mount("addon:a", SubtitleKind.ADDON, eligible = false, record = port.saved["addon:a"], request = null) { }
        assertNull(host.ui.value.ratio)
        assertEquals(0.0, host.ui.value.handSeconds, 0.0)
        host.step(0.5)
        assertTrue("A fresh manual timing keeps normal saving", port.saved.containsKey("addon:a"))
    }

    @Test fun theEarToolSetsTheHandValueFromTwoPressesAndAPauseBetweenThemCancels() = runBlocking {
        val port = FakePort()
        val (host, session) = mounted(port)
        host.openEar(SubtitleEarTool.Form.TOUCH)
        host.earPress(SubtitleEarTool.Control.HEAR, 100_000)
        assertTrue(checkNotNull(host.ui.value.ear).heard)
        host.earPress(SubtitleEarTool.Control.SEE, 101_500)
        assertEquals(listOf("delay -1.5", "save addon:a"), port.calls)
        assertEquals(-15L, (session.timingState as SubtitleTimingState.Hand).tenths)
        assertNull("an accepted result closes the bar", host.ui.value.ear)

        port.calls.clear()
        host.openEar(SubtitleEarTool.Form.REMOTE)
        host.earPress(SubtitleEarTool.Control.MARK, 200_000)
        assertEquals(1, checkNotNull(host.ui.value.ear).marks)
        host.playback(paused = true, positionMs = 200_100)
        assertEquals(SubtitleTimingNotice.N_TAPS_APART, host.ui.value.notice?.entry)
        assertEquals("the bar starts over", 0, checkNotNull(host.ui.value.ear).marks)
        host.playback(paused = false, positionMs = 200_100)
        host.earPress(SubtitleEarTool.Control.MARK, 300_000)
        host.earPress(SubtitleEarTool.Control.MARK, 300_250)
        assertTrue(checkNotNull(host.ui.value.ear).asking)
        host.earAnswer(SubtitleEarTool.First.SUBTITLE)
        assertEquals(listOf("delay -1.2", "save addon:a"), port.calls)
    }

    @Test fun anUnavailableCheckOffersTheManualActionWithoutApplyingOrSavingAnOffset() = runBlocking {
        for (verdict in listOf(SubtitleTimingVerdict.NoReference, SubtitleTimingVerdict.NotEligible,
            SubtitleTimingVerdict.EngineUnavailable, SubtitleTimingVerdict.PlayerCannot)) {
            val port = FakePort()
            val (host, _) = host(port)
            val request = PlayerSubtitleSelection(Any(), Any(), null)
            host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { }
            port.calls.clear()
            host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(request, verdict))
            val page = host.ui.value
            assertEquals(SubtitleTimingRow.R_TAP, page.rows.first())
            assertEquals(1, page.rows.count { it == SubtitleTimingRow.R_TAP })
            assertTrue(SubtitleTimingRow.R_LINE in page.rows)
            assertTrue(page.fits.isEmpty())
            assertTrue(port.calls.isEmpty())
            assertTrue(port.saved.isEmpty())
        }
    }

    @Test fun aPausedPictureCannotSupplyTwoMarksOrEraseTheAnswerToCompletedMarks() = runBlocking {
        val port = FakePort()
        val (host, _) = mounted(port)
        host.playback(paused = true, positionMs = 60_000L)
        for (form in SubtitleEarTool.Form.entries) {
            host.openEar(form)
            for (control in SubtitleEarTool.Control.entries) repeat(2) { host.earPress(control, 60_000L) }
            assertEquals(SubtitleEarBarUi(form), host.ui.value.ear)
            assertTrue(port.calls.isEmpty())
        }
        host.openEar(SubtitleEarTool.Form.REMOTE)
        host.playback(paused = false, positionMs = 60_000L)
        host.earPress(SubtitleEarTool.Control.MARK, 61_000L)
        host.earPress(SubtitleEarTool.Control.MARK, 62_000L)
        assertTrue(checkNotNull(host.ui.value.ear).asking)
        assertTrue(port.calls.isEmpty())
        host.playback(paused = true, positionMs = 63_000L)
        host.earAnswer(SubtitleEarTool.First.SOUND)
        assertEquals(listOf("delay -1.0", "save addon:a"), port.calls)
        assertNull(host.ui.value.ear)
    }

    @Test fun aSubtitleChangeClosesBothToolsWithNoChange() = runBlocking {
        val port = FakePort().apply { original = lines(598_000, 601_000) }
        val (host, session) = mounted(port)
        host.playback(paused = true, positionMs = 600_000)
        host.openLine()
        host.openEar(SubtitleEarTool.Form.TOUCH)
        host.earPress(SubtitleEarTool.Control.HEAR, 100_000)
        host.mount("addon:b", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        assertNull(host.ui.value.line)
        assertNull(host.ui.value.ear)
        assertFalse(host.pickLine(1))
        host.earPress(SubtitleEarTool.Control.SEE, 100_300)
        assertFalse(port.calls.any { it.startsWith("delay") })
        assertFalse(session.timingState is SubtitleTimingState.Hand)
    }
}
