package com.vortx.android

/** Short rolling rate from a single monotonic byte counter and elapsed time. No wall clock or estimates. */
internal class MeasuredByteRate {
    private val samples = ArrayDeque<Pair<Long, Long>>()

    fun sample(nowMs: Long, bytes: Long?): Double? {
        if (nowMs < 0 || bytes == null || bytes < 0) {
            samples.clear()
            return null
        }
        samples.lastOrNull()?.let { (then, count) ->
            if (nowMs <= then || bytes < count) samples.clear()
        }
        while (samples.isNotEmpty() && (nowMs - samples.first().first > 3000 || samples.size >= 8))
            samples.removeFirst()
        val base = samples.firstOrNull()
        samples.addLast(nowMs to bytes)
        return base?.let { (then, count) -> (bytes - count) * 1000.0 / (nowMs - then) }
    }
}
