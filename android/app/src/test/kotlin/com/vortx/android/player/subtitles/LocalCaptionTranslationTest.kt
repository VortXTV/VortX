package com.vortx.android.player.subtitles

import com.vortx.android.player.ReadingTrack
import com.vortx.android.player.SubtitleSelectionAuthority
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class LocalCaptionTranslationTest {
    private val cues = List(37) { TimedCue(it * 1000L, it * 1000L + 950, "Line $it") }

    @Test fun missingAndOutOfOrderResultsDoNotMoveAnyOtherCaption() = runBlocking {
        val result = LocalCaptionTranslation.translate(cues, { true }) { lines ->
            assertTrue(lines.size <= 16)
            lines.indices.reversed().filter { lines[it] != "Line 1" }.associateWith { "译文 " + lines[it] }
        }
        assertEquals(36, result.size)
        assertEquals(TimedCue(2000, 2950, "译文 Line 2"), result[1])
        assertEquals(36000L, result.last().startMs)
        assertEquals("Line 1", cues[1].text)
    }

    @Test fun invalidInputAndBrokenResponsesCannotPublishEvenAPartialTrack() {
        for (value in listOf("", " ", "x\u0000", "x\ufffd", "x".repeat(4097))) {
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { LocalCaptionTranslation.translate(listOf(TimedCue(0, 1, value)), { true }) { error("bad input sent") } }
            }
        }
        for (reply in listOf(emptyMap(), mapOf(0 to " "), mapOf(0 to "x\u0000"), mapOf(16 to "wrong batch"))) {
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { LocalCaptionTranslation.translate(cues, { true }) { reply } }
            }
        }
    }

    @Test fun sameFileReselectionAndBackwardSeeksAreIndependent() {
        val choices = SubtitleSelectionAuthority()
        val receipt = checkNotNull(choices.beginSource())
        val result = runBlocking {
            LocalCaptionTranslation.translate(cues, { choices.capture() === receipt }) { lines ->
                lines.indices.filter { lines[it] != "Line 1" }.associateWith { "Translated " + lines[it] }
            }
        }
        val rendered = ReadingTrack(result)
        assertEquals("Translated Line 2", rendered.at(2500, 350))
        assertNull(rendered.at(2299, 350))
        assertEquals("Translated Line 0", rendered.at(500, 350))
        assertThrows(CancellationException::class.java) {
            runBlocking {
                LocalCaptionTranslation.translate(cues, { choices.capture() === receipt }) {
                    choices.beginChoice()
                    choices.beginChoice()
                    mapOf(0 to "late")
                }
            }
        }
    }

    @Test fun revokedViewerAndLateResultsAreDiscarded() {
        var live = true
        assertThrows(CancellationException::class.java) {
            runBlocking {
                LocalCaptionTranslation.translate(cues, { live }) {
                    live = false
                    mapOf(0 to "late")
                }
            }
        }
        assertThrows(CancellationException::class.java) {
            runBlocking { LocalCaptionTranslation.translate(cues, { live }) { error("revoked input sent") } }
        }
    }
}
