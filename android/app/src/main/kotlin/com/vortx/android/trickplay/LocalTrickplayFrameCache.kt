package com.vortx.android.trickplay

import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import java.util.TreeMap

/**
 * One load owns this memory cache. Separate, edition-bound saved frames are read only on a miss.
 */
internal class LocalTrickplayFrameCache {
    private val frames = TreeMap<Long, ByteArray>()
    private var bytes = 0

    @Synchronized
    fun store(timeMs: Long, jpeg: ByteArray): Boolean {
        if (timeMs < 0 || jpeg.size !in 1..MAX_FRAME_BYTES || frames.size >= MAX_FRAMES ||
            bytes + jpeg.size > MAX_BYTES || frames.containsKey(timeMs)) return false
        frames[timeMs] = jpeg
        bytes += jpeg.size
        return true
    }

    @Synchronized
    fun previewAt(targetMs: Long, shield: PreviewShield, playedMs: Long, density: PreviewDensity): ByteArray? {
        if (density == PreviewDensity.OFF || targetMs !in 0 until shield.duration) return null
        val frame = frames.floorEntry(targetMs) ?: return null
        return frame.value.takeIf { permitsFrame(frame.key, targetMs, shield, playedMs, density) }
    }

    @Synchronized
    fun clear() {
        frames.clear()
        bytes = 0
    }

    companion object {
        const val MAX_BYTES = 16 * 1024 * 1024
        const val MAX_FRAMES = 600
        const val MAX_FRAME_BYTES = 192 * 1024
    }
}

// Check the whole interval on every read. A fresh scene plan can hide a previously safe capture.
internal fun permitsFrame(time: Long, target: Long, shield: PreviewShield, played: Long, density: PreviewDensity): Boolean {
    if (density == PreviewDensity.OFF || time !in 0..target || target !in 0 until shield.duration ||
        target - time > density.everyMs + 2_000L || time > Long.MAX_VALUE - 1_000L) return false
    return shield.allows(maxOf(0L, time - 1_000L), maxOf(target, time + 1_000L), played)
}
