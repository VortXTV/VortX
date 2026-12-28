package com.vortx.android.iptv

import com.vortx.android.player.PlayerState
import com.vortx.android.player.hasPlaybackReceipt
import java.util.UUID
import kotlin.math.abs

private const val DAY_MS = 86_400_000L
private const val LAST_DAY = 2_932_896L // 9999-12-31 UTC

/** The UTC clock chooses a date. Only the elapsed clock can contribute a duration. */
internal class LiveViewingClock {
    private class Tick(val elapsed: Long, val utc: Long, val position: Long, val load: Long, val seek: Long)
    private var previous: Tick? = null
    private val days = mutableMapOf<Long, Long>()
    var pending = 0L
        private set

    fun tick(elapsed: Long, utc: Long, state: PlayerState, eligible: Boolean) {
        val start = previous
        previous = null
        if (!eligible || !state.hasPlaybackReceipt() || state.isPaused || state.positionMs < 0 ||
            elapsed < 0 || utc !in 0 until (LAST_DAY + 1) * DAY_MS) return
        previous = Tick(elapsed, utc, state.positionMs, state.seekLoad, state.seekRevision)
        if (start == null || start.load != state.seekLoad || start.seek != state.seekRevision) return
        val interval = elapsed - start.elapsed
        // Do not bridge a suspended collector, a seek, a frozen renderer or a manual clock change.
        // Movement proves playback, but a speed change never multiplies the time watched.
        if (interval !in 1L..2_500L || utc <= start.utc || abs(utc - start.utc - interval) > 1_000L ||
            state.positionMs - start.position !in 1..(4 * interval + 500)) return
        val day = start.utc / DAY_MS
        val first = minOf(interval, DAY_MS - start.utc % DAY_MS)
        days[day] = (days[day] ?: 0) + first
        if (interval > first) days[day + 1] = (days[day + 1] ?: 0) + interval - first
        pending += interval
    }

    fun drain(): Map<Long, Long> {
        val result = days.toMap()
        days.clear()
        pending = 0
        return result
    }
}

internal enum class ViewingRange(val days: Int?) { TODAY(1), WEEK(7), MONTH(30), ALL(null) }

internal data class LiveViewingSummary(val totalMs: Long, val top: List<Pair<String, Long>>)

/** A new consent or erasure rotates the token. A delayed save can never recreate erased history.
 * Each row stores only UTC day, a station digest and elapsed milliseconds in that day. */
internal class LiveViewing private constructor(
    val token: String?,
    private val buckets: Map<Pair<Long, String>, Long>,
) {
    fun adding(station: String, elapsed: Map<Long, Long>): LiveViewing? {
        if (token == null || !digest.matches(station) || elapsed.isEmpty() || elapsed.size > LIMIT) return null
        val next = buckets.toMutableMap()
        for ((day, delta) in elapsed) {
            if (day !in 0..LAST_DAY || delta !in 1..DAY_MS) return null
            val total = next.entries.sumOf { if (it.key.first == day) it.value else 0L }
            if (total + delta > DAY_MS) return null
            val key = day to station
            next[key] = (next[key] ?: 0) + delta
        }
        while (next.size > LIMIT) next.remove(next.keys.minBy { it.first })
        return LiveViewing(token, next)
    }

    fun summary(today: Long, range: ViewingRange, visible: Set<String>): LiveViewingSummary {
        val first = range.days?.let { today - it + 1 } ?: 0L
        val totals = mutableMapOf<String, Long>()
        for ((key, millis) in buckets) {
            val (day, id) = key
            if (day in first..today && id in visible) totals[id] = (totals[id] ?: 0) + millis
        }
        val top = totals.toList().sortedWith(compareByDescending<Pair<String, Long>> { it.second }.thenBy { it.first })
        return LiveViewingSummary(totals.values.sum(), top.take(8))
    }

    fun encode(): String? = token?.let {
        buildString {
            append("1:").append(it)
            for ((key, value) in buckets) {
                append('\n').append(key.first).append(':').append(key.second).append(':').append(value)
            }
        }
    }

    companion object {
        const val LIMIT = 2_048
        private val digest = Regex("[a-f0-9]{64}")
        private val version = Regex("1:[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}")
        fun fresh() = LiveViewing(UUID.randomUUID().toString(), emptyMap())

        fun decode(text: String?): LiveViewing? {
            if (text == null) return LiveViewing(null, emptyMap())
            if (text.length > 38 + LIMIT * 82) return null
            val lines = text.lineSequence().iterator()
            val header = lines.next()
            if (!version.matches(header)) return null
            val buckets = linkedMapOf<Pair<Long, String>, Long>()
            val totals = mutableMapOf<Long, Long>()
            for (line in lines) {
                if (buckets.size >= LIMIT || line.length !in 68..81) return null
                val parts = line.split(':')
                if (parts.size != 3 || !digest.matches(parts[1])) return null
                val day = parts[0].toLongOrNull()?.takeIf { it in 0..LAST_DAY } ?: return null
                val ms = parts[2].toLongOrNull()?.takeIf { it in 1..DAY_MS } ?: return null
                if (buckets.put(day to parts[1], ms) != null) return null
                val sum = (totals[day] ?: 0) + ms
                if (sum > DAY_MS) return null
                totals[day] = sum
            }
            return LiveViewing(header.substring(2), buckets)
        }
    }
}
