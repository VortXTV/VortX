package com.vortx.android.player.subtitles

import android.net.Uri
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import androidx.media3.extractor.Extractor
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Test

@UnstableApi
class Media3TransportEvidenceTest {
    private class FailingSource(val failure: Throwable) : DataSource {
        override fun addTransferListener(transferListener: TransferListener) = Unit
        override fun getUri(): Uri? = null
        override fun open(dataSpec: DataSpec): Long = throw failure
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int = throw failure
        override fun close() = throw failure
    }

    private fun atEnd(load: Any, alive: AtomicBoolean = AtomicBoolean(true)): Media3EmbeddedReferenceCapture {
        val capture = Media3EmbeddedReferenceCapture(load, alive)
        val witness = capture.playbackEndWitness
        val extractor = Any()
        val input = Any()
        witness.open(0L, -1L)
        assertTrue(witness.initialize(extractor))
        witness.seekMap(extractor, 1_800_000_000L)
        witness.beginRead(extractor, input, 0L, 4000L)
        witness.sampleMetadata(extractor, 1_799_300_000L)
        witness.endRead(extractor, input, 4000L, Extractor.RESULT_CONTINUE, 0L, 4000L)
        witness.beginRead(extractor, input, 4000L, 4000L)
        witness.endRead(extractor, input, 4000L, Extractor.RESULT_END_OF_INPUT, 0L, 4000L)
        assertTrue(witness.readToEnd(load))
        return capture
    }

    @Test fun transportErrorsAreRethrownAndInvalidateBothKindsOfEvidence() {
        val failures = mutableListOf<String>()
        for (error in listOf(IOException(), IllegalStateException())) for (stage in listOf("read", "close")) {
            val load = Any()
            val capture = atEnd(load)
            val wrapped = Media3ReferenceDataSource(FailingSource(error), capture)
            val thrown = runCatching {
                if (stage == "read") wrapped.read(ByteArray(1), 0, 1) else wrapped.close()
            }.exceptionOrNull()
            assertSame(error, thrown)
            assertTrue(capture.isUnavailable)
            if (capture.playbackEndWitness.readToEnd(load)) failures += stage
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun losingOwnershipOrRetiringCancelsEndEvidenceButARejectedSubtitleDoesNot() {
        val load = Any()
        val alive = AtomicBoolean(true)
        val capture = atEnd(load, alive)
        assertFalse(capture.playbackEndWitness.readToEnd(Any()))
        capture.fail()
        assertTrue(capture.playbackEndWitness.readToEnd(load))
        alive.set(false)
        assertFalse(capture.playbackEndWitness.readToEnd(load))
        val retired = atEnd(load)
        retired.retire()
        assertFalse(retired.playbackEndWitness.readToEnd(load))
    }

    @Test fun aFailedOpenOrReplacementNeverReusesEarlierEndEvidence() {
        for (error in listOf(IOException(), IllegalStateException())) {
            val load = Any()
            val capture = atEnd(load)
            val failure = runCatching { capture.transport<Long> { throw error } }.exceptionOrNull()
            assertSame(error, failure)
            assertFalse(capture.playbackEndWitness.readToEnd(load))
            assertTrue(capture.isUnavailable)
        }
        val load = Any()
        val capture = atEnd(load)
        val error = IllegalArgumentException()
        val factory = Media3ReferenceDataSourceFactory({ throw error }, capture)
        assertSame(error, runCatching { factory.createDataSource() }.exceptionOrNull())
        assertFalse(capture.playbackEndWitness.readToEnd(load))
        val reopened = atEnd(load)
        reopened.responseOpened(Any(), 0L, Media3EmbeddedReferenceCapture.UNBOUNDED_LENGTH)
        assertFalse(reopened.playbackEndWitness.readToEnd(load))
    }

    @Test fun incompleteResponsesCannotEstablishAPlaybackEnd() {
        val unknown = Media3EmbeddedReferenceCapture.UNBOUNDED_LENGTH
        for ((start, length) in listOf(200L to unknown, 0L to 4000L)) {
            val load = Any()
            val capture = Media3EmbeddedReferenceCapture(load, AtomicBoolean(true))
            val data = Any()
            capture.dataSourceCreationStarted()
            capture.dataSourceCreated(data)
            capture.responseOpened(data, start, length)
            assertFalse(capture.playbackEndWitness.initialize(Any()))
        }
    }

    @Test fun aRangeMustBeRequestedByTheExtractorAndReachTheLastByte() {
        val capture = Media3EmbeddedReferenceCapture(Any(), AtomicBoolean(true))
        val source = Media3ReferenceDataSource(FailingSource(IOException()), capture)
        fun range(value: String) = mapOf("Content-Range" to listOf(value))
        assertTrue(source.coversSuffix(emptyMap<String, List<String>>(), 0L, 4000L))
        assertTrue(source.coversSuffix(range("bytes 100-3999/4000"), 100L, 3900L))
        assertFalse(source.coversSuffix(range("bytes 0-3999/4000"), 0L, 4000L))
        for (block in listOf("bytes 0-3999/4000", "bytes 100-3998/4000", "bytes 100-3999/*",
            "bytes 100-3999/4010", "bytes 101-3999/4000", "bytes 100-3999/9999999999999999999")) {
            assertFalse(source.coversSuffix(range(block), 100L, 3900L))
        }
        assertFalse(source.coversSuffix(mapOf("Content-Range" to emptyList<String>()), 100L, 3900L))
        assertFalse(source.coversSuffix(range("bytes 100-3999/4000"), 100L, -1L))
    }
}
