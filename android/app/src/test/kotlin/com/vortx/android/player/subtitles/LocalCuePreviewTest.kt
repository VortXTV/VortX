package com.vortx.android.player.subtitles

import com.vortx.android.player.SubtitleInspection
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.*
import org.junit.Test

class LocalCuePreviewTest {
    private val sample = """
        WEBVTT

        00:01.000 --> 00:02.200
        <i>Café</i> &amp; &lt;home&gt;

        00:06.000 --> 00:07.500
        Second line

        00:10.000 --> 00:11.200
        Last line
    """.trimIndent()

    private fun local(bytes: ByteArray = sample.toByteArray()) =
        ViewerSubtitleFile.loadLocal(bytes, "") as ViewerSubtitleFile.Result.Loaded

    @Test fun selectedMetadataUsesDeclaredCodecAndOriginOnly() {
        val bitmap = SubtitleInspection.of("hdmv_pgs_subtitle", external = false)
        assertTrue(bitmap.bitmap == true && bitmap.embedded == true)
        assertEquals("PGS", bitmap.codec)
        assertEquals(bitmap, SubtitleInspection.of("application/pgs", external = false))
        assertEquals(false, SubtitleInspection.of("application/x-subrip", external = true).embedded)
        assertEquals(false, SubtitleInspection.of("ass", null).bitmap)
        assertEquals(true, SubtitleInspection.of("application/vobsub", null).bitmap)
        assertNull(SubtitleInspection.of("not-a-codec/signed?text=srt", null).codec)
        assertNull(SubtitleInspection.of("application/x-media3-cues", null).bitmap)
        assertEquals(bitmap, SubtitleInspection.of("application/x-media3-cues", false, wrappedMime = "application/pgs"))
        assertEquals("SRT", SubtitleInspection.of("application/x-media3-cues", false, wrappedMime = "application/x-subrip").codec)
        assertNull(SubtitleInspection.of("application/x-media3-cues", false, wrappedMime = "malformed/pgs").codec)
        assertNull(SubtitleInspection.of(null, false, wrappedMime = "application/pgs").codec)
        assertNull(SubtitleInspection.of(null, null).embedded)
        assertTrue(SubtitleInspection.of("text/vtt", false, protected = true).protected)
    }

    @Test fun onlyChosenLocalTextCanBeExportedAndNeverImplicitly() {
        val unverified = ViewerSubtitleFile.load(sample.toByteArray(), "picked.vtt") as ViewerSubtitleFile.Result.Loaded
        assertNull(unverified.localInput)
        assertNull(unverified.exportLocalSrt(0))
        val file = local()
        assertEquals(LocalCueInput.UTF8, file.localInput)
        val bytes = requireNotNull(file.exportLocalSrt(100))
        assertTrue(bytes.decodeToString().contains("00:00:01,100 --> 00:00:02,300\nCafé &amp; &lt;home&gt;"))
        assertFalse(bytes.decodeToString().contains("<i>"))
        val reopened = local(bytes)
        assertEquals(file.cues.map { it.copy(startMs = it.startMs + 100, endMs = it.endMs + 100) }, reopened.cues)
        assertEquals(1_000L, file.cues.first().startMs)
        assertNull(file.exportLocalSrt(-1_100))
        assertNull(file.exportLocalSrt(Long.MAX_VALUE))
        assertNull(file.exportLocalSrt(0) { false })
    }

    @Test fun unclearEncodingOrDroppedCueNeverProducesAPartialExport() {
        val utf16 = local(sample.toByteArray(Charsets.UTF_16))
        assertEquals(LocalCueInput.UTF16BE, utf16.localInput)
        assertArrayEquals(local().srtBytes(), utf16.exportLocalSrt(0))
        val guessed = local(sample.toByteArray(Charsets.ISO_8859_1))
        assertEquals(LocalCueInput.UNCERTAIN, guessed.localInput)
        assertNull(guessed.exportLocalSrt(0))
        for (bad in listOf("00:08.000 --> 00:07.500", "00:68.000 --> 01:30.500", "00:06.000 --> bad")) {
            val file = local(sample.replace("00:06.000 --> 00:07.500", bad).toByteArray())
            assertEquals(LocalCueInput.INCOMPLETE, file.localInput)
            assertNull(file.exportLocalSrt(0))
        }
    }

    @Test fun guardWholeBlocksAndAssTimesEvenWhenAnotherLineIsReadable() {
        val broken = sample.replace("00:06.000 --> 00:07.500", "00:06.000 -> 00:07.500")
        assertNull(local(broken.toByteArray()).exportLocalSrt(0))
        val ass = """
            [Events]
            Format: Layer, Start, End, Text
            Dialogue: 0,0:00:01.00,0:00:02.00,First
            Dialogue: 0,0:00:60.00,0:01:03.00,Second
        """.trimIndent()
        assertNull(local(ass.toByteArray()).exportLocalSrt(0))
        assertNotNull(local(ass.replace("0:00:60", "0:01:00").toByteArray()).exportLocalSrt(0))
        val sami = "<sami><body><sync start=500><p class=A>One<p class=B>Two<sync start=1200></body></sami>"
        val multi = ViewerSubtitleFile.loadLocal(sami.toByteArray(), "") as ViewerSubtitleFile.Result.Choices
        assertEquals(listOf("One", "Two"), multi.tracks.map {
            local(requireNotNull(it.exportLocalSrt(0))).cues.single().text
        })
        val malformed = byteArrayOf(0xef.toByte(), 0xbb.toByte(), 0xbf.toByte()) + sample.toByteArray() + 0xff.toByte()
        assertNull(local(malformed).exportLocalSrt(0))
        var calls = 0
        assertNull(local().exportLocalSrt(0) { ++calls < 3 })
        assertEquals(3, calls)
    }

    @Test fun missingWebVttSeparatorsNeverMergeOrHideATimingLineDuringExport() {
        for (damaged in listOf(
            sample.replace("\n\n00:06", "\n00:06"),
            sample.replace("WEBVTT\n\n", "WEBVTT\n"),
            sample.replace("\n\n00:06", "\n\nNOTE\n00:06"),
            sample.replace("\n\n00:06", "\n\nSTYLE\n00:06"),
            sample.replace("00:06.000 --> 00:07.500", "00:06.000 --> 00:07.500\n00:06.500 --> 00:07.000"),
        )) {
            val file = local(damaged.toByteArray())
            assertEquals(LocalCueInput.INCOMPLETE, file.localInput)
            assertNull(file.exportLocalSrt(0))
        }
    }

    @Test fun clampToTwoMinutesAndHoldTheWindowAcrossSmallNudges() {
        val draft = CueDraft.open(listOf(TimedCue(180_000, 181_000, "time")), 0)
        assertEquals(draft.window, draft.nudge(-1).window)
        var earlier = draft
        repeat(1_250) { earlier = earlier.nudge(-1) }
        assertEquals(-120_000L, earlier.offsetMs)
        assertFalse(earlier.canRetreat)
        var later = draft
        repeat(1_250) { later = later.nudge(1) }
        assertEquals(120_000L, later.offsetMs)
        assertFalse(later.canAdvance)
        val end = SubtitleReferencePresentationCore.maximumEndMs
        assertFalse(CueDraft.open(listOf(TimedCue(end - 1_000, end, "last")), end).canAdvance)
    }

    @Test fun timelineRetainsRealTimesAcrossLayoutChangesAndClampsToTheFile() {
        val lines = local().cues
        val draft = CueDraft.open(lines, 6_800)
        assertEquals(1, draft.index)
        val adjusted = draft.nudge(1).nudge(1).nudge(-1)
        assertEquals(100L, adjusted.offsetMs)
        assertEquals(200L, adjusted.undo().offsetMs)
        assertEquals(0L, adjusted.reset().offsetMs)
        val span = adjusted.window
        assertEquals(6_100L, adjusted.startMs)
        assertEquals(7_600L, adjusted.endMs)
        assertEquals(1, adjusted.near(7_599).index)
        assertEquals(2, adjusted.move(1).move(1).index)
        assertEquals(0, adjusted.move(-1).move(-1).index)
        assertEquals(span.x(adjusted.startMs, 320f) * 3, span.x(adjusted.startMs, 960f), .001f)
        assertEquals(0f, span.x(-100, 320f), 0f)
        assertEquals(320f, span.x(99_000, 320f), 0f)
        assertEquals(0f, span.x(7_100, 0f), 0f)
        assertNotEquals(span.x(6_000, 320f), span.x(6_100, 320f))
        var earlier = draft
        repeat(30) { earlier = earlier.nudge(-1) }
        assertEquals(-1_000L, earlier.offsetMs)
        assertEquals(0L, earlier.move(-1).startMs)
        assertEquals(0L, earlier.move(-1).window.startMs)
        assertEquals(1_000L, draft.move(-1).startMs)
    }

    @Test fun waveformUsesOnlyTheChosenPcmWindowAndHandlesStereoSilenceAndCancellation() {
        val data = wav()
        val total = AtomicInteger()
        fun sample(start: Long, current: () -> Boolean = { true }) =
            CueWave.read(CueWindow(start), data.size.toLong(), current) { offset, dst ->
                val count = minOf(dst.remaining(), data.size - offset.toInt(), 512)
                if (count <= 0) -1 else {
                    total.addAndGet(count)
                    dst.put(data, offset.toInt(), count)
                    count
                }
            }
        val peaks = requireNotNull(sample(10_000))
        assertEquals(CueWave.BINS, peaks.size)
        assertEquals(CueWave.BINS / 2, peaks.indices.single { peaks[it] > 0 })
        assertEquals(1f, peaks.max(), .0001f)
        assertTrue(total.get() <= 65_536 + 10 * 8_000 * 4)
        assertTrue(requireNotNull(sample(0)).all { it == 0f })
        assertNull(sample(21_000))
        val reads = AtomicInteger()
        assertNull(sample(10_000) { reads.incrementAndGet() < 4 })
        assertTrue(reads.get() >= 4)
        data[20] = 3 // float format, unsupported
        assertNull(sample(10_000))
        data[20] = 1
        data[40] = 3 // corrupt data chunk size
        assertNull(sample(10_000))
    }

    private fun wav(): ByteArray {
        val length = 20 * 8_000 * 4
        return ByteBuffer.allocate(44 + length).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()).putInt(length + 36).put("WAVEfmt ".toByteArray()).putInt(16)
            putShort(1).putShort(2).putInt(8_000).putInt(32_000).putShort(4).putShort(16)
            put("data".toByteArray()).putInt(length)
            putShort(44 + 15 * 8_000 * 4 + 2, Short.MIN_VALUE)
        }.array()
    }
}
