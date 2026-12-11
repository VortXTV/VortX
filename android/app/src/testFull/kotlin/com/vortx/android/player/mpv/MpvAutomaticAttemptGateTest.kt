package com.vortx.android.player.mpv

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The timing machine decides whether a raw mount is checked (design S1, K6). A saved or hand timing, the setting
 * off, or the original chosen leaves the file as delivered, so libmpv commits no correction under that delay.
 */
class MpvAutomaticAttemptGateTest {
    private val source = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
    private val gate = "if (!permitsAutomaticAttempt(subtitleTimingStateReader?.invoke())) {"

    @Test
    fun `every libmpv attempt runs only while the timing machine is checking`() {
        val sites = Regex(Regex.escape("automaticSubtitleAlignment.alignMounted(")).findAll(source)
            .map { it.range.first }.toList()
        assertEquals(2, sites.size)
        for (site in sites) {
            val gateAt = source.lastIndexOf(gate, site)
            assertTrue("gate precedes attempt at $site", gateAt >= 0 && site - gateAt < 500)
            val guarded = source.substring(gateAt, site)
            assertTrue(guarded.contains("result = PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT"))
            assertTrue(guarded.contains("return result"))
        }
    }
}
