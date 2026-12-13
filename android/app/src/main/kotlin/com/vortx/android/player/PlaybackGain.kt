package com.vortx.android.player

import android.media.AudioFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

/** The output identity and the original playback owner both have to survive every boosted write. */
internal class PlaybackGain(private val live: () -> Boolean) {
    private var output: Any? = null
    private var device: (() -> Int?)? = null
    private var visit = Any()
    private var lastDevice: Int? = null
    @Volatile private var enabled = false

    @Synchronized fun attach(key: Any, readDevice: () -> Int?) {
        invalidate()
        output = key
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
        visit = Any()
        enabled = false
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

    @Synchronized fun offer(): PlaybackOverride? =
        if (current()) PlaybackOverride(enabled, visit) else null

    @Synchronized fun toggle(shown: PlaybackOverride): Boolean {
        if (offer() != shown) return false
        visit = Any()
        enabled = !enabled
        return true
    }

    fun enabledFor(key: Any): Boolean = enabled && synchronized(this) {
        output === key && current() && enabled
    }

    fun write(key: Any, limiter: LimitedPcm16, buffer: ByteBuffer, sink: (ByteBuffer) -> Boolean): Boolean {
        // No processing or route queries on the ordinary path. A device can change during conversion.
        if (!enabled) return sink(buffer)
        return limiter.write(buffer) { processed ->
            sink(if (enabledFor(key)) processed else buffer)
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
internal class LimitedPcm16(private val channels: Int) {
    private var scratch = ByteBuffer.allocateDirect(0)
    init { require(channels in 1..2) }

    fun write(input: ByteBuffer, sink: (ByteBuffer) -> Boolean): Boolean {
        val size = input.remaining()
        if (size == 0 || size % (channels * 2) != 0 || input.order() != ByteOrder.nativeOrder() ||
            size > 1024 * 1024) return sink(input)
        if (scratch.capacity() < size) scratch = ByteBuffer.allocateDirect(size).order(ByteOrder.nativeOrder())
        scratch.clear()
        var offset = input.position()
        while (offset < input.limit()) {
            val left = input.getShort(offset).toInt()
            val right = if (channels == 2) input.getShort(offset + 2).toInt() else 0
            val peak = maxOf(abs(left), abs(right)) / 32768.0
            val factor = 1.4 - 0.45 * peak * peak
            scratch.putShort((left * factor).toInt().toShort())
            if (channels == 2) scratch.putShort((right * factor).toInt().toShort())
            offset += 2 * channels
        }
        scratch.flip()
        val complete = sink(scratch)
        input.position(input.position() + scratch.position())
        return complete
    }
}
