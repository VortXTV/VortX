package com.vortx.android.mediaserver

import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

/** A synthetic ISO BMFF index. The fixture carries no programme or decoder payload. */
internal fun recordingIndex(
    video: String = "avc1", audio: String = "mp4a", auxiliary: String? = null,
    extra: String? = null, description: Int = 1, external: Boolean = false, sampleBytes: Int = 4,
    duplicateFirstChunk: Boolean = false,
): ByteArray {
    fun words(vararg values: Int) = ByteBuffer.allocate(4 * values.size).apply { values.forEach { putInt(it) } }.array()
    fun box(tag: String, data: ByteArray) = words(data.size + 8) + tag.toByteArray() + data
    val brand = box("ftyp", "isom".toByteArray() + words(0))
    val movie = box("mvhd", words(0, 0, 0, 1000, 3_600_000) + ByteArray(80))
    val refs = box("dinf", box("dref", words(0, 1) + box("url ", words(if (external) 0 else 1))))
    fun track(kind: String, offset: Int): ByteArray {
        val picture = kind == "vide"
        val prefix = ByteArray(if (picture) 78 else 28).also { it[7] = 1 }
        val codec = if (picture) box("avcC", byteArrayOf(1, 100, 0, 31, -1, -31, 0, 1, 103, 1, 0, 1, 104))
            else box("esds", ByteArray(12))
        val entry = box(if (picture) video else audio, prefix + codec + (extra?.let { box(it, words(0)) } ?: byteArrayOf()))
        val mapping = if (duplicateFirstChunk) words(0, 2, 1, 1, description, 1, 1, description)
            else words(0, 1, 1, 1, description)
        val table = box("stbl", box("stsd", words(0, 1) + entry) + box("stts", words(0, 1, 1, 3_600_000)) +
            box("stsc", mapping) + box("stsz", words(0, sampleBytes, 1)) +
            box("stco", words(0, 1, offset)) + (auxiliary?.let { box(it, words(0)) } ?: byteArrayOf()))
        val info = box("minf", box(if (picture) "vmhd" else "smhd", ByteArray(12)) + refs + table)
        val handler = box("hdlr", words(0, 0) + kind.toByteArray() + ByteArray(12))
        val media = box("mdia", box("mdhd", ByteArray(24)) + handler + info)
        return box("trak", box("tkhd", ByteArray(84)) + media)
    }
    fun header(at: Int) = brand + box("moov", movie + track("vide", at) + track("soun", at + 4))
    return header(header(0).size + 8) + box("mdat", ByteArray(16))
}

class RecordingOriginalTest {
    @Test fun verifyEveryTrackAndRejectEncryptedUnknownExternalAndAmbiguousDescriptions() {
        fun clear(bytes: ByteArray) = RecordingOriginal.clear(bytes, bytes.size.toLong(), 3_600_000)
        assertTrue(clear(recordingIndex()))
        assertFalse(clear(recordingIndex(duplicateFirstChunk = true)))
        for (bytes in listOf(recordingIndex(video = "encv"), recordingIndex(audio = "enca"),
            recordingIndex(video = "zzzz"), recordingIndex(audio = "zzzz"), recordingIndex(extra = "sinf"),
            recordingIndex(auxiliary = "senc"), recordingIndex(auxiliary = "sgpd"), recordingIndex(auxiliary = "saio"),
            recordingIndex(auxiliary = "saiz"), recordingIndex(external = true), recordingIndex(description = 2))) {
            assertFalse(clear(bytes))
        }
    }

    @Test fun refuseTruncationFalseSizeUnmatchedDurationAndTrailingData() {
        val bytes = recordingIndex()
        val size = bytes.size.toLong()
        assertFalse(RecordingOriginal.clear(bytes, size, 3_600_001))
        assertFalse(RecordingOriginal.clear(recordingIndex(sampleBytes = 20), size, 3_600_000))
        assertFalse(RecordingOriginal.clear(bytes, size + 1, 3_600_000))
        assertFalse(RecordingOriginal.clear(bytes + bytes, 2 * size, 3_600_000))
        assertFalse(RecordingOriginal.clear(bytes.copyOf(bytes.size / 2), size, 3_600_000))
        assertFalse(RecordingOriginal.clear(bytes.also { it[0] = -1 }, size, 3_600_000))
        assertFalse(RecordingOriginal.clear(ByteArray(RecordingOriginal.PREFIX_LIMIT + 1), Long.MAX_VALUE, 3_600_000))
    }
}
