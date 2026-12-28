package com.vortx.android.party

import org.junit.Assert.*
import org.junit.Test

class WatchPartyLocalTimingTest {
    @Test fun aManualCorrectionUsesOneFreshSampleThenReturnsToNormalDrift() {
        val control = WatchPartyWire.Control("play", "title", 20_000)
        val local = WatchPartyLocalTiming().edit(WatchPartyLocalTiming.Edit.AHEAD)
        assertTrue(local.pending)
        assertEquals(20_250L, control.adjustment(20_000, 100_000, local)?.seekToMs)
        assertEquals(20_000L, control.positionMs)
        val applied = local.applied()
        assertFalse(applied.pending)
        assertNull(requireNotNull(control.adjustment(20_000, 100_000, applied)).seekToMs)
        assertEquals(20_250L, control.adjustment(15_000, 100_000, applied)?.seekToMs)
        val room = applied.edit(WatchPartyLocalTiming.Edit.ROOM)
        assertEquals(20_000L, control.adjustment(20_250, 100_000, room)?.seekToMs)
        assertNull(requireNotNull(control.adjustment(20_000, 100_000, room)).seekToMs)
        assertEquals(20_000L, control.copy(action = "seek").adjustment(20_000, 100_000, room)?.seekToMs)
    }

    @Test fun offsetsStayLocalAndNeverAdmitAnotherCutOrSeekPastTheEnd() {
        var ahead = WatchPartyLocalTiming()
        var behind = WatchPartyLocalTiming()
        repeat(50) {
            ahead = ahead.edit(WatchPartyLocalTiming.Edit.AHEAD)
            behind = behind.edit(WatchPartyLocalTiming.Edit.BEHIND)
        }
        assertEquals(2_000L, ahead.offsetMs)
        assertEquals(-2_000L, behind.offsetMs)
        val pause = WatchPartyWire.Control("pause", "title", 99_000)
        assertEquals(95_000L, pause.adjustment(20_000, 100_000, ahead)?.seekToMs)
        assertNull(pause.adjustment(20_000, 99_000, behind))
        assertNull(pause.adjustment(20_000, 0, ahead))
        assertNull(pause.copy(action = "select").adjustment(20_000, 100_000, behind))
        assertEquals(0L, pause.copy(positionMs = 100).adjustment(2_000, 100_000, behind)?.seekToMs)
        assertEquals(94_000L, pause.copy(positionMs = 96_000).adjustment(96_000, 100_000, behind)?.seekToMs)
        assertEquals(29_987L, pause.copy(positionMs = 29_987).adjustment(5_000, 30_000, ahead)?.seekToMs)
        assertNull(requireNotNull(pause.adjustment(99_000, 100_000, ahead)).seekToMs)
    }
}
