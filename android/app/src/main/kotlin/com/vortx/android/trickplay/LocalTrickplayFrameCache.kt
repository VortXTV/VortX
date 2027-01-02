package com.vortx.android.trickplay

import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import java.util.TreeMap

/**
 * One load owns this memory cache. A saved capture may be closer to the scrub destination.
 */
internal class LocalTrickplayFrameCache {
    class Frame(val timeMs: Long, val jpeg: ByteArray)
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
    fun previewAt(targetMs: Long, shield: PreviewShield, playedMs: Long, density: PreviewDensity): Frame? {
        if (density == PreviewDensity.OFF || targetMs !in 0 until shield.duration) return null
        val earlier = frames.floorEntry(targetMs)?.takeIf { permitsFrame(it.key, targetMs, shield, playedMs, density) }
        val later = frames.higherEntry(targetMs)?.takeIf { permitsFrame(it.key, targetMs, shield, playedMs, density) }
        val frame = when {
            later == null -> earlier ?: return null
            earlier == null || later.key - targetMs < targetMs - earlier.key -> later
            else -> earlier
        }
        return Frame(frame.key, frame.value)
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

internal const val MAX_PREVIEW_DISTANCE_MS = 30_000L

// Check the whole interval on every read. A fresh scene plan can hide a previously safe capture.
internal fun permitsFrame(time: Long, target: Long, shield: PreviewShield, played: Long, density: PreviewDensity): Boolean {
    if (density == PreviewDensity.OFF || time !in 0 until shield.duration || target !in 0 until shield.duration ||
        time > Long.MAX_VALUE - 1_000L) return false
    // A deliberate drag may look on either side of a gap. Sampling density controls
    // capture frequency only. Keep the full interval and both capture margins protected.
    if (kotlin.math.abs(time - target) > MAX_PREVIEW_DISTANCE_MS) return false
    if (shield.spoilerSafe && (time > target || target - time > density.everyMs + 2_000L)) return false
    return shield.allows(minOf(target, maxOf(0L, time - 1_000L)), maxOf(target, time + 1_000L), played)
}
