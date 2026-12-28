package com.vortx.android.player

import org.junit.Assert.*
import org.junit.Test

class PictureTuningTest {
    @Test fun presetValuesAreRealDistinctAndBoundedForEachAdapter() {
        for (type in PictureOutput.entries) {
            val presets = PicturePreset.entries.map { it.values(type) }
            assertEquals(PictureValues(), presets.first())
            assertEquals(presets.size, presets.toSet().size)
            assertTrue(presets.all { it == it.bounded(type) })
            assertTrue(presets.all { it.bounded(type) == it.bounded(type).bounded(type) })
        }
        assertEquals(PictureValues(-25, 25, 25), PictureValues(Int.MIN_VALUE, 254, 30).bounded(PictureOutput.COLOUR))
        assertEquals(PictureValues(40, -20, 0), PictureValues(100, -90, 8).bounded(PictureOutput.SHADE))
        assertEquals(0, PictureValues().shade())
        assertNotEquals(PictureValues(10, -15).shade(), PictureValues(10, 15).shade())
        assertTrue(PictureValues(200, 200).shade() ushr 24 <= 140)
    }

    @Test fun closingOrChangingTheVisitRestoresExactlyTheOriginalPicture() {
        val writes = mutableListOf<PictureValues>()
        var current = true
        val session = PictureVisit(PictureOutput.COLOUR, { current }) { writes.add(it) }
        assertTrue(writes.isEmpty())
        assertTrue(session.change(PictureValues(200)))
        assertEquals(PictureValues(25), writes.single())
        assertTrue(session.change(PictureValues()))
        assertEquals(PictureValues(), writes.last())
        assertTrue(session.change(PictureValues(9)))
        current = false
        assertFalse(session.change(PictureValues(20)))
        session.close()
        assertEquals(listOf(PictureValues(25), PictureValues(), PictureValues(9), PictureValues()), writes)
        current = true
        assertFalse(session.change(PictureValues(9)))
        session.close()
        assertEquals(4, writes.size)
        val next = PictureVisit(PictureOutput.SHADE, { true }) { writes.add(it) }
        next.close()
        assertEquals(4, writes.size)
    }

    @Test fun evenALostReadBackMustAttemptToRestoreTheOriginalValues() {
        var readable = true
        val actual = mutableMapOf("brightness" to 1, "contrast" to 2, "saturation" to -3)
        val colour = NativePicture({ key -> actual[key].takeIf { readable } }) { key, value -> actual[key] = value }
        assertTrue(colour.apply(PictureValues(7, 7, 7)))
        readable = false
        assertFalse(colour.apply(PictureValues()))
        assertEquals(mapOf("brightness" to 1, "contrast" to 2, "saturation" to -3), actual)
    }

    @Test fun aFailedChangeMustRetryResetOrCloseEvenIfTheLastConfirmedPictureIsOriginal() {
        for (useReset in listOf(false, true)) {
            val actual = mutableMapOf("brightness" to 1, "contrast" to 2, "saturation" to -3)
            var recover = false
            val colour = NativePicture(actual::get) { key, value ->
                if (recover || key == "brightness" && value == 7) actual[key] = value
            }
            val visit = PictureVisit(PictureOutput.COLOUR, { true }, colour::apply)
            assertFalse(visit.change(PictureValues(7, 7, 7)))
            assertEquals(7, actual["brightness"])
            assertFalse(visit.change(PictureValues()))
            recover = true
            if (useReset) {
                assertTrue(visit.change(PictureValues()))
                assertEquals(1, actual["brightness"])
            }
            visit.close()
            assertEquals(mapOf("brightness" to 1, "contrast" to 2, "saturation" to -3), actual)
        }
    }

    @Test fun failedNativeWriteRestoresEveryChannelAndReportsFailure() {
        val actual = mutableMapOf("brightness" to 1, "contrast" to 2, "saturation" to -3)
        val colour = NativePicture(actual::get) { key, value -> if (key != "contrast" || value == 2) actual[key] = value }
        assertFalse(colour.apply(PictureValues(7, 7, 7)))
        assertEquals(mapOf("brightness" to 1, "contrast" to 2, "saturation" to -3), actual)
        assertTrue(colour.apply(PictureValues(8, 2, -1)))
        assertEquals(8, actual["brightness"])
        assertTrue(colour.apply(PictureValues()))
        assertEquals(1, actual["brightness"])
        assertEquals(-3, actual["saturation"])
        assertFalse(NativePicture({ null }) { _, _ -> fail() }.apply(PictureValues(10)))
    }
}
