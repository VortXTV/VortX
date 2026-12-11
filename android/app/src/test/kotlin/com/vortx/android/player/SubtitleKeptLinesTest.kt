package com.vortx.android.player

import androidx.media3.common.util.UnstableApi
import com.vortx.android.player.subtitles.Media3AddonSubtitleParser
import com.vortx.android.player.subtitles.TimedCue
import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The kept lines the hand tools read (design S2, S3): a community file's local copy is read only when its kind
 * is known and its size is within the download bound, and nothing is read for anything else.
 */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
class SubtitleKeptLinesTest {
    private val dir: File = Files.createTempDirectory("kept-lines").toFile().apply { deleteOnExit() }
    private val cue = TimedCue(1_000L, 2_500L, "line")

    private fun file(name: String, bytes: Int): File = File(dir, name).apply {
        writeBytes(ByteArray(bytes) { 'a'.code.toByte() })
        deleteOnExit()
    }

    @Test fun aLocalCopyIsParsedInTheFormatItsNameGives() {
        val formats = mutableListOf<Media3AddonSubtitleParser.Format>()
        val parse: (ByteArray, Media3AddonSubtitleParser.Format) -> List<TimedCue>? = { bytes, format ->
            formats += format
            assertEquals(10, bytes.size)
            listOf(cue)
        }
        for ((name, format) in listOf("a.srt" to Media3AddonSubtitleParser.Format.SRT,
            "b.VTT" to Media3AddonSubtitleParser.Format.VTT, "c.ass" to Media3AddonSubtitleParser.Format.ASS,
            "d.ssa" to Media3AddonSubtitleParser.Format.ASS)) {
            assertEquals(listOf(cue), SubtitleKeptLines.readLocal(file(name, 10).absolutePath, parse = parse))
            assertEquals(format, formats.last())
        }
    }

    @Test fun nothingIsReadForAnUnknownKindAMissingFileOrAFileOverTheBound() {
        var parsed = 0
        val parse: (ByteArray, Media3AddonSubtitleParser.Format) -> List<TimedCue>? = { _, _ -> parsed += 1; listOf(cue) }
        assertNull(SubtitleKeptLines.readLocal(file("e.txt", 10).absolutePath, parse = parse))
        assertNull(SubtitleKeptLines.readLocal(File(dir, "missing.srt").absolutePath, parse = parse))
        assertNull(SubtitleKeptLines.readLocal(file("f.srt", 0).absolutePath, parse = parse))
        assertNull(SubtitleKeptLines.readLocal(file("g.srt", 11).absolutePath, maxBytes = 10, parse = parse))
        assertNull(SubtitleKeptLines.readLocal("relative.srt", parse = parse))
        assertEquals(0, parsed)
        assertTrue(SubtitleKeptLines.readLocal(file("h.srt", 10).absolutePath, maxBytes = 10, parse = parse) != null)
    }
}
