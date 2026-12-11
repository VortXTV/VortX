package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleCorrectionSummary
import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleReferenceFacts
import com.vortx.android.player.subtitles.SubtitleTimingBaseKind
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingRecord
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.SubtitleTimingStatus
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

        override suspend fun resetDelay(): Boolean = resetConfirms.also { calls += "reset" }
        override fun applyDelay(seconds: Double): Boolean { calls += "delay $seconds"; return true }
        override suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult {
            calls += "prepared $key ${base.id} ${srt?.size}"
            return PlayerSubtitleMountResult.MOUNTED
        }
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

    @Test fun anEmbeddedTrackOnAPlayerWithNoDelayShowsTheFixedLinesAndNoRows() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port, everything.copy(embeddedDelay = false))
        host.mount("embedded:en:x", SubtitleKind.EMBEDDED, eligible = false, record = null, request = null) { }
        val ui = host.ui.value
        assertEquals(listOf(SubtitleTimingStatus.ST_FIXED, SubtitleTimingStatus.ST_FIXED_HINT), ui.statusRows.map { it.entry })
        assertTrue(ui.rows.isEmpty())
        assertFalse(ui.externalActive)
    }

    @Test fun onlyTheRowsThisSurfaceRunsAreOfferedAndOffClearsTheSubtitle() = runBlocking {
        val port = FakePort()
        val (host, _) = host(port)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = false, record = null, request = null) { }
        assertEquals(PlayerSubtitleTimingHost.SURFACE_ROWS.toList().containsAll(host.ui.value.rows), true)
        assertFalse(host.ui.value.rows.contains(SubtitleTimingRow.R_LINE))
        assertFalse(host.ui.value.rows.contains(SubtitleTimingRow.R_RATIO))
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
}
