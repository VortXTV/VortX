package com.vortx.android.player.subtitles

import androidx.media3.extractor.Extractor
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Test

class Media3EmbeddedReferenceCaptureRegressionTest {
    @Test fun subtitleCaptureStillRejectsIndexSeeksWhilePlaybackFollowsTheExactSameDataSource() {
        for (replaced in listOf(false, true)) for (withoutText in listOf(false, true)) {
            val load = Any()
            val data = Any()
            val capture = Media3EmbeddedReferenceCapture(load, AtomicBoolean(true))
            if (withoutText) capture.fail()
            capture.dataSourceCreationStarted()
            capture.dataSourceCreated(data)
            fun open(at: Long) {
                val source = if (at > 0L && replaced) Any() else data
                capture.responseOpened(source, at, Media3EmbeddedReferenceCapture.UNBOUNDED_LENGTH)
                capture.responseOpenSucceeded(source)
            }
            open(0L)
            val extractor = Any()
            assertEquals(!withoutText, capture.initialize(extractor))
            val witness = capture.playbackEndWitness
            assertTrue(witness.initialize(extractor))
            witness.seekMap(extractor, 60_000_000L)
            fun jump(start: Long, end: Long, next: Long) {
                val input = Any()
                capture.beginRead(extractor, start)
                witness.beginRead(extractor, input, start, 15_001_391L)
                witness.endRead(extractor, input, end, Extractor.RESULT_SEEK, next, 15_001_391L)
                capture.endRead(extractor, end, Media3EmbeddedReferenceCapture.ReadResult.SEEK_REQUIRED)
                capture.responseClosed(data)
                assertTrue(capture.isUnavailable)
                open(next)
            }
            jump(0L, 48L, 14_993_148L)
            jump(14_993_148L, 15_001_391L, 48L)
            val input = Any()
            witness.beginRead(extractor, input, 48L, 15_001_391L)
            witness.sampleMetadata(extractor, 59_966_666L)
            witness.endRead(extractor, input, 14_993_148L, Extractor.RESULT_CONTINUE, 0L, 15_001_391L)
            witness.beginRead(extractor, input, 14_993_148L, 15_001_391L)
            witness.endRead(extractor, input, 14_993_148L, Extractor.RESULT_END_OF_INPUT, 0L, 15_001_391L)
            capture.responseClosed(data)
            assertTrue(capture.isUnavailable)
            assertEquals(!replaced, witness.readToEnd(load))
        }
    }
}
