package com.vortx.android.player.subtitles

import androidx.media3.extractor.Extractor
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Test

class Media3PlaybackEndWitnessTest {
    private class Trace(val length: Long = 100_600L, duration: Long = 4_000_000L) {
        private val load = Any()
        private val extractor = Any()
        private var input = Any()
        private var cursor = 0L
        val evidence = Media3PlaybackEndWitness(load, AtomicBoolean(true))

        init {
            evidence.open(0L, -1L)
            assertTrue(evidence.initialize(extractor))
            evidence.seekMap(extractor, duration)
        }

        fun jump(end: Long, target: Long, reopenAt: Long = target, sample: Long? = null) {
            evidence.beginRead(extractor, input, cursor, length)
            if (sample != null) evidence.sampleMetadata(extractor, sample)
            evidence.endRead(extractor, input, end, Extractor.RESULT_SEEK, target, length)
            input = Any()
            cursor = reopenAt
            evidence.open(reopenAt, -1L)
        }

        fun finish(end: Long = length, sample: Long? = 4_041_666L, finalLength: Long = length,
                   replacement: Boolean = false, seek: Boolean = false): Boolean {
            evidence.beginRead(extractor, input, cursor, length)
            if (sample != null) evidence.sampleMetadata(extractor, sample)
            evidence.endRead(extractor, input, end, Extractor.RESULT_CONTINUE, 0L, length)
            if (seek) evidence.seek(extractor, end, 0L)
            if (replacement) input = Any()
            evidence.beginRead(extractor, input, end, finalLength)
            evidence.endRead(extractor, input, end, Extractor.RESULT_END_OF_INPUT, 0L, finalLength)
            return evidence.readToEnd(load)
        }
    }

    @Test fun aFullProgressiveReadNeedsAnActualNearDurationSampleAndAStableKnownLength() {
        assertTrue(Trace().finish())
        assertFalse(Trace().finish(sample = null))
        assertFalse(Trace().finish(sample = 1_000_000L))
        assertFalse(Trace(-1L).finish())
        assertFalse(Trace().finish(finalLength = 100_601L))
        assertFalse(Trace().finish(end = 96_140L))
        assertFalse(Trace().finish(end = 100_700L))
        assertFalse(Trace().finish(replacement = true))
        assertFalse(Trace().finish(seek = true))
        assertFalse(Trace().apply { evidence.fail() }.finish())
    }

    @Test fun anMp4IndexReturnNeedsFreshMediaOnItsLastInput() {
        fun mp4() = Trace(15_001_391L, 60_000_000L).apply {
            jump(48L, 14_993_148L, sample = 59_966_666L)
            jump(15_001_391L, 48L)
        }
        assertTrue(mp4().finish(14_993_148L, 59_966_666L))
        assertFalse(mp4().finish(14_993_148L, null))
        assertFalse(mp4().finish(14_993_148L, 55_000_000L))
    }

    @Test fun onlyTheExactBoundedIndexRoundTripIsAccepted() {
        fun mkv() = Trace(98_783L, 4_023_000L).apply { jump(765L, 98_755L) }
        assertTrue(mkv().apply { jump(98_783L, 765L) }.finish(98_755L, 4_017_000L))
        assertFalse(mkv().apply { jump(98_783L, 765L, reopenAt = 766L) }.finish())
        assertFalse(mkv().apply { jump(98_783L, 98_755L) }.finish())
        assertFalse(mkv().apply { jump(98_783L, 765L); jump(10_000L, 48L) }.finish())
        assertFalse(Trace().apply { jump(100_600L, 48L) }.finish(96_140L))
        assertFalse(Trace().apply { jump(700L, 99_990L) }.finish())
        assertTrue(Trace().apply { jump(100_600L, 48L) }.finish())
    }
}
