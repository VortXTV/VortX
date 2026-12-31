package com.vortx.android.player.subtitles

import androidx.media3.common.C
import androidx.media3.extractor.Extractor
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

/**
 * Independent playback-only EOF witness. It never supplies subtitle or audio-reference evidence.
 * RESULT_SEEK is admitted only when the next reopened input starts at the exact holder target.
 */
internal class Media3PlaybackEndWitness(
    val loadIdentity: Any,
    private val ownerLiveness: AtomicBoolean,
) {
    private val lock = Any()
    private var extractor: Any? = null
    private var inputToken: Any? = null
    private var inputReady = false
    private var readStarted = false
    private var insideRead = false
    private var expectedPosition = 0L
    private var readStartPosition = 0L
    private var pendingSeek = false
    private var pendingTarget = -1L
    private var firstTarget = -1L
    private var firstReadAfter = -1L
    private var secondTarget = -1L
    private var secondReadAfter = -1L
    private var seekCount = 0
    private var progressSinceSeek = false
    private var observedLength = C.LENGTH_UNSET.toLong()
    private var durationUs = C.TIME_UNSET
    private var lastSampleTimeUsSinceSeek = C.TIME_UNSET
    private var sampleSeenSinceSeek = false
    private var reachedEnd = false
    private var retired = false
    private var rejected = false

    // The original input starts at zero. Only a seek explicitly requested
    // by this extractor may reopen the same unbounded resource.
    fun open(position: Long, length: Long) = synchronized(lock) {
        if (length != C.LENGTH_UNSET.toLong() || insideRead || reachedEnd ||
            inputReady || (if (pendingSeek) pendingTarget != position else position != 0L)) reject()
        inputReady = true
    }

    fun initialize(actualExtractor: Any): Boolean = synchronized(lock) {
        if (retired || rejected || !ownerLiveness.get() || extractor != null) return@synchronized false
        extractor = actualExtractor
        true
    }

    fun beginRead(actualExtractor: Any, input: Any, absolutePosition: Long, inputLength: Long) = synchronized(lock) {
        if (!admitted(actualExtractor) || !inputReady || insideRead || reachedEnd || !observeLength(inputLength)) {
            reject()
            return@synchronized
        }
        if (pendingSeek) {
            if (absolutePosition != pendingTarget || inputToken === input) {
                reject()
                return@synchronized
            }
            pendingSeek = false
            seekCount++
            inputToken = input
            expectedPosition = absolutePosition
            progressSinceSeek = false
            sampleSeenSinceSeek = false
            lastSampleTimeUsSinceSeek = C.TIME_UNSET
        } else if (absolutePosition != expectedPosition || !acceptInput(input)) {
            reject()
            return@synchronized
        }
        readStarted = true
        insideRead = true
        readStartPosition = absolutePosition
    }

    fun endRead(
        actualExtractor: Any,
        input: Any,
        absolutePosition: Long,
        result: Int,
        requestedTarget: Long,
        inputLength: Long,
    ) = synchronized(lock) {
        if (!admitted(actualExtractor) || !insideRead || inputToken !== input || absolutePosition < readStartPosition ||
            absolutePosition > inputLength || !observeLength(inputLength)) {
            reject()
            return@synchronized
        }
        insideRead = false
        when (result) {
            Extractor.RESULT_CONTINUE -> {
                expectedPosition = absolutePosition
                if (absolutePosition > readStartPosition) progressSinceSeek = true
            }
            Extractor.RESULT_SEEK -> {
                if (seekCount >= 2 || requestedTarget < 0L || requestedTarget == absolutePosition ||
                    (observedLength != C.LENGTH_UNSET.toLong() && requestedTarget > observedLength)) {
                    reject()
                    return@synchronized
                }
                inputReady = false
                pendingSeek = true
                pendingTarget = requestedTarget
                if (seekCount == 0) {
                    firstTarget = requestedTarget
                    firstReadAfter = absolutePosition
                } else {
                    if (requestedTarget >= firstTarget) {
                        reject()
                        return@synchronized
                    }
                    secondTarget = requestedTarget
                    secondReadAfter = absolutePosition
                }
            }
            Extractor.RESULT_END_OF_INPUT -> {
                expectedPosition = absolutePosition
                val length = observedLength
                val allowance = maxOf(1L, length / 1000L)
                val cleanBytes = length - absolutePosition <= allowance
                val cleanTime = sampleSeenSinceSeek && durationUs > 0L && lastSampleTimeUsSinceSeek >= 0L &&
                    abs(durationUs - lastSampleTimeUsSinceSeek) <= 2_000_000L
                val recognizedSeek = when (seekCount) {
                    0 -> true
                    1 -> firstReadAfter >= length - allowance && firstTarget in 0 until firstReadAfter
                    2 -> firstTarget >= length - allowance && secondReadAfter >= length - allowance &&
                        secondTarget in 0..firstReadAfter && secondTarget < firstTarget
                    else -> false
                }
                if (!pendingSeek && progressSinceSeek && cleanBytes && cleanTime && recognizedSeek) {
                    reachedEnd = true
                } else {
                    reject()
                }
            }
            else -> reject()
        }
    }

    /** Any post-read seek is external/player control; internal RESULT_SEEK uses a reopened input instead. */
    fun seek(actualExtractor: Any, position: Long, timeUs: Long) = synchronized(lock) {
        if (!admitted(actualExtractor)) {
            reject()
            return@synchronized
        }
        if (pendingSeek || readStarted || position != 0L || timeUs != 0L) {
            reject()
            return@synchronized
        }
    }

    /** Receives duration from ExtractorOutput.seekMap, never from subtitle/audio reference capture. */
    fun seekMap(actualExtractor: Any, duration: Long) = synchronized(lock) {
        if (!admitted(actualExtractor) || duration <= 0L || duration == C.TIME_UNSET) {
            reject()
            return@synchronized
        }
        if (durationUs != C.TIME_UNSET && durationUs != duration) reject()
        else durationUs = duration
    }

    /** Receives only non-subtitle TrackOutput.sampleMetadata timestamps. */
    fun sampleMetadata(actualExtractor: Any, timeUs: Long) = synchronized(lock) {
        if (!admitted(actualExtractor) || !insideRead || timeUs < 0L) {
            reject()
            return@synchronized
        }
        sampleSeenSinceSeek = true
        if (lastSampleTimeUsSinceSeek == C.TIME_UNSET || timeUs > lastSampleTimeUsSinceSeek) {
            lastSampleTimeUsSinceSeek = timeUs
        }
    }

    fun readToEnd(load: Any): Boolean = synchronized(lock) {
        load === loadIdentity && isCompleteLocked()
    }

    fun fail() = synchronized(lock) { reject() }

    fun retire() = synchronized(lock) {
        retired = true
        reject()
    }

    private fun admitted(actualExtractor: Any? = extractor): Boolean =
        !retired && !rejected && ownerLiveness.get() && actualExtractor != null && actualExtractor === extractor

    private fun isCompleteLocked(): Boolean = admitted() && readStarted && reachedEnd && !insideRead && !pendingSeek

    private fun acceptInput(input: Any): Boolean {
        val previous = inputToken
        if (previous == null) {
            inputToken = input
            return true
        }
        return previous === input
    }

    private fun observeLength(candidate: Long): Boolean {
        if (candidate <= 0L) return false
        if (observedLength == C.LENGTH_UNSET.toLong()) {
            observedLength = candidate
            return true
        }
        return observedLength == candidate
    }

    private fun reject() {
        rejected = true
        reachedEnd = false
    }
}
