package com.vortx.android.trickplay

import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import java.util.TreeMap

/**
 * Owned by one load, with no shared or persistent lookup. A URL, title and duration can all be
 * identical after a file replacement. Store the original small JPEG and exact capture timestamp.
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
        if (targetMs - frame.key > density.everyMs + 2_000L) return null
        // A new scene plan can protect a previously safe capture. Recheck the whole interval,
        // including the same one-second renderer margin used when admitting the frame.
        val first = maxOf(0L, frame.key - 1_000L)
        val last = maxOf(targetMs, frame.key + 1_000L)
        return frame.value.takeIf { shield.allows(first, last, playedMs) }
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
