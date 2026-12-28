package com.vortx.android.player

import android.media.AudioFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin
import kotlin.math.pow

/** The output identity and the original playback owner both have to survive every processed write. */
internal class PlaybackGain(private val live: () -> Boolean) {
    private var output: Any? = null
    private var device: (() -> Int?)? = null
    private var knownRate = false
    private var lastDevice: Int? = null
    private class Processing(val boosted: Boolean = false, val preset: SessionAudioPreset = SessionAudioPreset.NORMAL)
    @Volatile private var processing = Processing()

    @Synchronized fun attach(key: Any, sampleRate: Int = 48000, readDevice: () -> Int?) {
        invalidate()
        output = key
        knownRate = sampleRate in 8000..192000
        device = readDevice
    }

    @Synchronized fun detach(key: Any? = null) {
        if (key != null && output !== key) return
        invalidate()
        output = null
        device = null
    }

    @Synchronized fun invalidate(key: Any? = null) {
        if (key != null && key !== output) return
        processing = Processing()
        lastDevice = null
    }

    private fun current(): Boolean {
        val id = if (live()) device?.invoke()?.takeIf { it > 0 } else null
        if (lastDevice != id) {
            invalidate()
            lastDevice = id
        }
        return id != null
    }

    private var boostAllowed = true

    @Synchronized fun setCeiling(percent: Int) {
        val allowed = percent == 100
        if (boostAllowed == allowed) return
        boostAllowed = allowed
        processing = Processing(false, processing.preset)
    }

    @Synchronized fun offer(): PlaybackOverride? =
        if (boostAllowed && current()) PlaybackOverride(processing.boosted, processing) else null

    @Synchronized fun toggle(shown: PlaybackOverride): Boolean {
        if (offer() != shown) return false
        processing = Processing(!processing.boosted, processing.preset)
        return true
    }

    @Synchronized fun presetState(): SessionAudioPresetState =
        if (knownRate && current()) SessionAudioPresetState(processing.preset, SessionAudioPresetAvailability.READY, outputScope = processing)
        else SessionAudioPresetState(availability = SessionAudioPresetAvailability.PCM_UNAVAILABLE)

    @Synchronized fun select(preset: SessionAudioPreset, shown: SessionAudioPresetState): Boolean {
        if (!shown.canSelect(preset) || shown != presetState()) return false
        if (preset != processing.preset) processing = Processing(processing.boosted, preset)
        return true
    }

    fun enabledFor(key: Any): Boolean = processing.boosted && synchronized(this) {
        output === key && current() && processing.boosted
    }

    fun write(key: Any, limiter: LimitedPcm16, buffer: ByteBuffer, sink: (ByteBuffer) -> Boolean): Boolean {
        // No processing or route queries on the ordinary path. A device can change during conversion.
        val choice = processing
        if (!choice.boosted && choice.preset == SessionAudioPreset.NORMAL) return sink(buffer)
        return limiter.write(buffer, choice.preset, choice.boosted, choice) { processed ->
            val active = synchronized(this) { output === key && current() && processing === choice }
            sink(if (active) processed else buffer)
        }
    }
}

internal fun limitedPcmChannels(encoding: Int, mask: Int, tunnel: Boolean, offload: Boolean): Int? {
    if (encoding != AudioFormat.ENCODING_PCM_16BIT || tunnel || offload) return null
    return when (mask) {
        AudioFormat.CHANNEL_OUT_MONO -> 1
        AudioFormat.CHANNEL_OUT_STEREO -> 2
        else -> null
    }
}

/**
 * The final PCM write only. For peak magnitude x in 0..1, x(1.4 − 0.45x²) increases to 0.95.
 * One gain per frame preserves stereo balance. Keep the original buffer untouched for partial writes.
 */
internal class LimitedPcm16(private val channels: Int, private val sampleRate: Int = 48000) {
    private var scratch = ByteBuffer.allocateDirect(0)
    private var speech: SpeechBand? = null
    private var nightScope: Any? = null
    private var nightPeak = 0.0
    private val nightRelease = if (sampleRate in 8000..192000) exp(-1.0 / (0.250 * sampleRate)) else 0.0
    init { require(channels in 1..2) }

    fun write(
        input: ByteBuffer, preset: SessionAudioPreset = SessionAudioPreset.NORMAL,
        boost: Boolean = true, scope: Any = this, sink: (ByteBuffer) -> Boolean,
    ): Boolean {
        val size = input.remaining()
        if (size == 0 || size % (channels * 2) != 0 || input.order() != ByteOrder.nativeOrder() ||
            size > 1024 * 1024) return sink(input)
        if (scratch.capacity() < size) scratch = ByteBuffer.allocateDirect(size).order(ByteOrder.nativeOrder())
        scratch.clear()
        val filter = if (preset == SessionAudioPreset.DIALOGUE && sampleRate in 8000..192000) {
            (speech ?: SpeechBand(sampleRate).also { speech = it }).also { it.begin(scope) }
        } else null
        val night = preset == SessionAudioPreset.NIGHT && nightRelease > 0.0
        val initialPeak = if (night && nightScope === scope) nightPeak else 0.0
        var envelope = initialPeak
        var offset = input.position()
        while (offset < input.limit()) {
            var left = input.getShort(offset).toDouble()
            var right = if (channels == 2) input.getShort(offset + 2).toDouble() else 0.0
            if (filter != null) {
                left = filter.sample(0, left)
                if (channels == 2) right = filter.sample(1, right)
            }
            val peak = maxOf(abs(left), abs(right)) / 32768.0
            // Follow the louder channel with immediate attack and 250 ms release. Applying 4:1
            // in dB to the envelope avoids flattening each cycle of a sustained sound.
            if (night) envelope = maxOf(peak, envelope * nightRelease)
            var factor = when {
                night && envelope > 0.125 -> (0.125 / envelope).pow(0.75)
                filter != null && peak > 0.95 -> 0.95 / peak
                else -> 1.0
            }
            if (boost) {
                val limited = peak * factor
                factor *= 1.4 - 0.45 * limited * limited
            }
            scratch.putShort((left * factor).toInt().toShort())
            if (channels == 2) scratch.putShort((right * factor).toInt().toShort())
            offset += 2 * channels
        }
        scratch.flip()
        try {
            return sink(scratch)
        } finally {
            // A failed write can be retried on this same output. Commit only bytes actually consumed.
            val consumed = scratch.position()
            if (filter != null && consumed != size) filter.keepPrefix(input, channels, consumed)
            if (night) {
                nightScope = scope
                nightPeak = if (consumed == size) envelope else acceptedPeak(input, consumed, initialPeak)
            }
            input.position(input.position() + consumed)
        }
    }

    private fun acceptedPeak(input: ByteBuffer, bytes: Int, initial: Double): Double {
        var level = initial
        var offset = input.position()
        val end = offset + bytes
        while (offset + 2 * channels <= end) {
            val left = abs(input.getShort(offset).toInt())
            val right = if (channels == 2) abs(input.getShort(offset + 2).toInt()) else 0
            level = maxOf(maxOf(left, right) / 32768.0, level * nightRelease)
            offset += 2 * channels
        }
        return level
    }
}

/** Peaking EQ, +3 dB at 1.8 kHz, Q = 1. Delay state is per channel, output and selection. */
private class SpeechBand(sampleRate: Int) {
    private val angle = 2 * PI * 1800 / sampleRate
    private val alpha = sin(angle) / 2
    private val gain = 10.0.pow(3.0 / 40)
    private val divisor = 1 + alpha / gain
    private val b0 = (1 + alpha * gain) / divisor
    private val a1 = -2 * cos(angle) / divisor
    private val b2 = (1 - alpha * gain) / divisor
    private val a2 = (1 - alpha / gain) / divisor
    private val state = DoubleArray(4)
    private val before = DoubleArray(4)
    private var selection: Any? = null

    fun begin(scope: Any) {
        if (scope !== selection) {
            selection = scope
            state.fill(0.0)
        }
        state.copyInto(before)
    }

    fun sample(channel: Int, x: Double): Double {
        val i = 2 * channel
        val y = x * b0 + state[i]
        state[i] = a1 * (x - y) + state[i + 1]
        state[i + 1] = b2 * x - a2 * y
        return y
    }

    // A non-blocking output can accept any number of frames. Retry only unconsumed samples.
    fun keepPrefix(input: ByteBuffer, channels: Int, bytes: Int) {
        before.copyInto(state)
        var offset = 0
        while (offset + 2 <= bytes) {
            sample((offset / 2) % channels, input.getShort(input.position() + offset).toDouble())
            offset += 2
        }
    }
}
