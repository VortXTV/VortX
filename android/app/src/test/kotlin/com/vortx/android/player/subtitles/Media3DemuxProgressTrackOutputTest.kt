package com.vortx.android.player.subtitles

import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.TrackOutput
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Test

class Media3DemuxProgressTrackOutputTest {
    @Test fun allTrackCallbacksAndDefaultOverloadsStillReachTheOriginalOutputExactlyOnce() {
        val calls = mutableListOf<String>()
        val delegate = object : TrackOutput {
            override fun durationUs(durationUs: Long) { calls += "duration" }
            override fun format(format: Format) { calls += "format" }
            override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean): Int {
                calls += "read"
                return length - 1
            }
            override fun sampleData(data: ParsableByteArray, length: Int) { calls += "array" }
            override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean, sampleDataPart: Int): Int {
                calls += "readPart"
                return length
            }
            override fun sampleData(data: ParsableByteArray, length: Int, sampleDataPart: Int) { calls += "arrayPart" }
            override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int, cryptoData: TrackOutput.CryptoData?) {
                calls += "metadata"
            }
        }
        val extractor = Any()
        val evidence = Media3PlaybackEndWitness(Any(), AtomicBoolean(true))
        evidence.open(0L, -1L)
        assertTrue(evidence.initialize(extractor))
        val input = Any()
        evidence.beginRead(extractor, input, 0L, 100L)
        evidence.seekMap(extractor, 4_000_000L)
        val output = Media3DemuxProgressTrackOutput(delegate, evidence, extractor)
        val reader = DataReader { _, _, length -> length }
        output.durationUs(4_000_000L)
        output.format(Format.Builder().build())
        assertEquals(2, output.sampleData(reader, 3, false))
        output.sampleData(ParsableByteArray(), 4)
        assertEquals(3, output.sampleData(reader, 3, false, 0))
        output.sampleData(ParsableByteArray(), 4, 0)
        output.sampleMetadata(3_999_000L, 0, 4, 0, null)
        evidence.endRead(extractor, input, 100L, Extractor.RESULT_CONTINUE, -1L, 100L)
        evidence.beginRead(extractor, input, 100L, 100L)
        evidence.endRead(extractor, input, 100L, Extractor.RESULT_END_OF_INPUT, -1L, 100L)
        assertTrue(evidence.readToEnd(evidence.loadIdentity))
        assertEquals(listOf("duration", "format", "read", "array", "readPart", "arrayPart", "metadata"), calls)
    }
}
