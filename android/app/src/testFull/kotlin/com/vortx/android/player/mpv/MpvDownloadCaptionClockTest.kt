package com.vortx.android.player.mpv

import org.junit.Assert.*
import org.junit.Test

class MpvDownloadCaptionClockTest {
    private val grant = Any()
    private val entry = MpvMetadataLoadIdentity.Read(9, 47)
    private val clock = MpvDownloadCaptionClock(grant, entry)

    @Test fun loadAndViewerCannotBeSubstitutedEvenAtTheSamePlaybackPosition() {
        assertTrue(clock.accepts(grant, entry))
        assertFalse(clock.accepts(Any(), entry))
        assertFalse(clock.accepts(grant, null))
        assertFalse(clock.accepts(grant, entry.copy(generation = 10)))
        assertFalse(clock.accepts(grant, entry.copy(entryID = 48)))
        val state = MpvMetadataLoadIdentity()
        state.begin(9)
        state.commandReturned(9, 47)
        state.started(47)
        assertFalse(clock.accepts(grant, state.capture(9, 47)))
        state.loaded()
        assertTrue(clock.accepts(grant, state.capture(9, 47)))
        state.queueOverflow()
        assertFalse(clock.accepts(grant, state.capture(9, 47)))
    }

    @Test fun eachDrawUsesTheNativeClockAndDelayUnderAnUnbrokenManualChoice() {
        var allowed = true
        var time = 123.45
        fun sample() = clock.sample({ allowed }) { if (it == "time-pos") time else -0.25 }
        assertEquals(123_450L, sample()?.positionMs)
        assertEquals(-250L, sample()?.delayMs)
        time = 29.25
        assertEquals(29_250L, sample()?.positionMs)
        assertNull(clock.sample({ allowed }) { allowed = false; 2.0 })
        assertNull(clock.sample({ false }) { fail("Off cannot read the player clock"); null })
        for (bad in listOf(null, Double.NaN, Double.POSITIVE_INFINITY, -2.0, Double.MAX_VALUE)) {
            assertNull(clock.sample({ true }) { if (it == "time-pos") bad else 0.0 })
        }
        assertNull(clock.sample({ true }) { if (it == "time-pos") 2.0 else Double.NaN })
    }

    @Test fun hidingTheHeldTrackDoesNotDependOnASecondPositionSample() {
        var hidden = false
        var seeks = 0
        fun seconds(name: String): Double? = when {
            name == "sub-delay" -> 0.0
            ++seeks == 2 -> null
            else -> 5.0
        }
        assertTrue(clock.activate({ true }, ::seconds, { hidden = true }, { hidden }))
        assertEquals(1, seeks)
        assertNull(clock.sample({ true }, ::seconds))
        assertEquals(5_000L, clock.sample({ true }, ::seconds)?.positionMs)
    }

    @Test fun changingTheEntryOrChoosingOffCannotWriteToTheNewSelection() {
        var read = entry
        var writes = 0
        fun allowed() = clock.owns(read)
        assertFalse(clock.activate(::allowed, {
            if (it == "sub-delay") read = entry.copy(entryID = 99)
            0.0
        }, { writes++ }, { true }))
        assertEquals(0, writes)

        read = entry
        assertFalse(clock.activate(::allowed, { 0.0 }, {
            writes++
            read = entry.copy(generation = 10)
        }, { fail("no visibility read on the next load"); false }))
        assertEquals(1, writes)
        assertFalse(clock.activate({ true }, { 0.0 }, {}, { false }))
    }
}
