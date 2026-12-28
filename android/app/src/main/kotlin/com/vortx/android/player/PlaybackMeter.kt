package com.vortx.android.player

import com.vortx.android.MeasuredByteRate
import kotlinx.coroutines.CancellationException

/** Opened on the player looper, exclusively for the visible live view. A null reading retires the lease. */
internal fun interface PlaybackMeterSource {
    fun openPlaybackMeter(): PlaybackMeter?
}

class PlaybackMeter internal constructor(
    internal val read: suspend () -> MeterReading?,
    internal val close: () -> Unit = {},
)

internal data class MeterReading(
    val positionS: Double? = null,
    val endS: Double? = null,
    val aheadS: Double? = null,
    val cacheRange: ClosedFloatingPointRange<Double>? = null,
    val bytes: Long? = null,
    val bytesPerSecond: Double? = null,
    val dropped: Int? = null,
    val decoderDrops: Int? = null,
    val mistimed: Int? = null,
    val avSyncMs: Double? = null,
    val pacing: FramePacing? = null,
    val observesPacing: Boolean = pacing != null,
)

internal data class FramePacing(val medianMs: Double, val p95Ms: Double, val count: Int)

/** The renderer supplies release timestamps, not a measurement of panel scan-out. */
internal class FrameReleaseTimes {
    private val intervals = LongArray(512)
    private var lastNs = 0L
    private var count = 0

    @Synchronized fun reset() {
        lastNs = 0L
        count = 0
    }

    @Synchronized fun record(releaseNs: Long) {
        val gap = releaseNs - lastNs
        if (lastNs > 0 && releaseNs > lastNs && gap <= 1_000_000_000L && count < intervals.size)
            intervals[count++] = gap
        lastNs = releaseNs.coerceAtLeast(0)
    }

    fun take(): FramePacing? {
        val times = synchronized(this) { intervals.copyOf(count).also { count = 0 } }
        if (times.size < 2) return null
        times.sort()
        fun percentile(p: Int) = times[(p * times.size - 1) / 100] / 1_000_000.0
        return FramePacing(percentile(50), percentile(95), times.size)
    }
}

/** Only numeric readings leave the player. No source labels, file identities or decoder text. */
internal data class MeterPoint(
    val atMs: Long,
    val positionS: Double?,
    val endS: Double?,
    val aheadS: Double?,
    val cacheRange: ClosedFloatingPointRange<Double>?,
    val inputMbps: Double?,
    val dropped: Int?,
    val decoderDrops: Int?,
    val mistimed: Int?,
    val avSyncMs: Double?,
    val pacing: FramePacing?,
    val observesPacing: Boolean,
)

private fun Double?.validTime() = this?.takeIf { it.isFinite() && it in 0.0..1.0e9 }

internal class MeterSampler(private val open: () -> PlaybackMeter?, private val clock: () -> Long) {
    private var meter: PlaybackMeter? = null
    private val rate = MeasuredByteRate()
    private val points = ArrayDeque<MeterPoint>()

    fun close() {
        val previous = meter
        meter = null
        points.clear()
        rate.sample(0, null)
        previous?.close?.invoke()
    }

    suspend fun sample(active: () -> Boolean): List<MeterPoint>? {
        var published = false
        try {
            if (!active()) return null
            val source = meter ?: open()?.also { meter = it } ?: return null
            if (!active()) return null
            val started = clock()
            val reading = source.read() ?: return null
            val now = clock()
            if (!active() || started < 0 || now < started || now - started > 3000L) return null
            val last = points.lastOrNull()
            if (last != null && (now <= last.atMs || now - last.atMs > 3000L)) points.clear()
            while (points.isNotEmpty() && (points.size >= 31 || now - points.first().atMs > 30_000L))
                points.removeFirst()
            val position = reading.positionS.validTime()
            val end = reading.endS.validTime()?.takeIf { position != null && it >= position }
            val ahead = reading.aheadS.validTime() ?: if (position != null && end != null) end - position else null
            val flow = rate.sample(now, reading.bytes) ?: reading.bytesPerSecond
            points.addLast(MeterPoint(now, position, end, ahead, reading.cacheRange,
                flow?.takeIf { it.isFinite() && it in 0.0..1.0e12 }?.div(125_000.0),
                reading.dropped?.takeIf { it >= 0 }, reading.decoderDrops?.takeIf { it >= 0 },
                reading.mistimed?.takeIf { it >= 0 }, reading.avSyncMs?.takeIf { it.isFinite() },
                reading.pacing, reading.observesPacing))
            published = true
            return points.toList()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return null
        } catch (_: LinkageError) {
            return null
        } finally {
            if (!published) close()
        }
    }
}
