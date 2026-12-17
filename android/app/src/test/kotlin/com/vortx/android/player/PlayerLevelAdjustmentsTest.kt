package com.vortx.android.player

import android.media.AudioManager
import org.junit.Assert.*
import org.junit.Test

class PlayerLevelAdjustmentsTest {
    @Test fun fivePointStepsPreserveTheCurrentValueAndStopAtEachLimit() {
        assertEquals(0.66f, PlayerLevel.VOLUME.step(0.61f, true)!!, 0.00001f)
        assertEquals(0.56f, PlayerLevel.VOLUME.step(0.61f, false)!!, 0.00001f)
        assertEquals(0f, PlayerLevel.VOLUME.step(0.025f, false)!!, 0f)
        assertEquals(0.01f, PlayerLevel.BRIGHTNESS.step(0.025f, false)!!, 0f)
        assertNull(PlayerLevel.VOLUME.step(0f, false))
        assertNull(PlayerLevel.BRIGHTNESS.step(0.01f, false))
        // A phone can report zero when inheriting system brightness. Lower must never brighten it.
        assertNull(PlayerLevel.BRIGHTNESS.step(0f, false))
        for (level in PlayerLevel.entries) {
            assertEquals(1f, level.step(0.975f, true)!!, 0f)
            assertNull(level.step(1f, true))
            assertEquals(0.433f, level.step(0.383f, true)!!, 0.00001f)
            for (invalid in listOf(Float.NaN, Float.NEGATIVE_INFINITY, Float.POSITIVE_INFINITY, -1f, 2f)) {
                assertNull(level.step(invalid, true))
                assertNull(level.step(invalid, false))
            }
        }
    }

    @Test fun focusedRemoteKeysFollowLayoutDirection() {
        for (right in listOf(true, false)) for (rtl in listOf(true, false)) {
            assertEquals(if (right != rtl) 0.55f else 0.45f,
                PlayerLevel.VOLUME.remoteStep(0.5f, right, rtl)!!, 0.00001f)
        }
        assertNull(PlayerLevel.VOLUME.remoteStep(1f, right = true, rtl = false))
        assertNull(PlayerLevel.VOLUME.remoteStep(0f, right = true, rtl = true))
    }

    @Test fun androidKeepsControlOfTheMediaStreamWithoutAppVolumeWrites() {
        val calls = mutableListOf<Triple<Int, Int, Int>>()
        val ok = showSystemMediaVolume({ false }) { stream, direction, flags ->
            calls += Triple(stream, direction, flags)
        }
        assertTrue(ok)
        assertEquals(listOf(Triple(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_SAME, AudioManager.FLAG_SHOW_UI)), calls)
    }

    @Test fun aFixedMissingOrRefusedSystemControlNeverIssuesAFallbackWrite() {
        var calls = 0
        assertFalse(showSystemMediaVolume({ true }) { _, _, _ -> calls++ })
        assertFalse(showSystemMediaVolume({ error("No service") }) { _, _, _ -> calls++ })
        assertEquals(0, calls)
        assertFalse(showSystemMediaVolume({ false }) { _, _, _ ->
            calls++
            throw SecurityException("Unavailable")
        })
        assertEquals(1, calls)
    }
}
