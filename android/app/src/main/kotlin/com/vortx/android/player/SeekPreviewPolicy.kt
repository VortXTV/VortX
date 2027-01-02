package com.vortx.android.player

import com.vortx.android.skip.SkipTimeline
import com.vortx.android.trickplay.LocalTrickplayFrameCache
import com.vortx.android.trickplay.previewWindowSeconds
import kotlin.math.abs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull

internal enum class PreviewDensity(val everyMs: Long) {
    OFF(0), LIGHT(20_000), STANDARD(10_000), DENSE(5_000)
}

internal data class SeekPreviewSettings(val density: PreviewDensity = PreviewDensity.STANDARD, val delayMs: Int = 0) {
    fun encode() = "${density.name}:$delayMs"

    /** The destination owns the delay. Moving the drag cancels it before decoding another JPEG. */
    suspend fun <T> readAt(target: Long, shield: PreviewShield, current: () -> Long?, read: suspend (Long) -> T?): T? {
        if (density == PreviewDensity.OFF) return null
        delay(delayMs.toLong())
        val position = current() ?: return null
        if (!shield.allows(target, target, position)) return null
        val frame = try {
            withTimeoutOrNull(300L) { read(position) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { null }
        currentCoroutineContext().ensureActive()
        val now = current() ?: return null
        return frame?.takeIf { (!shield.spoilerSafe || now >= position) && shield.allows(target, target, now) }
    }

    companion object {
        val delays = listOf(0, 250, 500, 1_000)

        fun decode(stored: String?): SeekPreviewSettings {
            if (stored == null) return SeekPreviewSettings()
            val density = PreviewDensity.entries.firstOrNull { it.name == stored.substringBefore(':') } ?: PreviewDensity.OFF
            val delay = stored.substringAfter(':', "").toIntOrNull()?.takeIf { it in delays } ?: 250
            return SeekPreviewSettings(density, delay)
        }
    }
}

/** Limit both dimensions before allocating a native copy. Unknown or protected video is ineligible. */
internal fun surfacePreviewSize(
    width: Int, height: Int, limit: Int, clear: Boolean, sdr: Boolean, dolbyVision: Boolean,
): Pair<Int, Int>? {
    if (!clear || !sdr || dolbyVision || limit <= 0 || width !in 1..16_384 || height !in 1..16_384 ||
        width.toLong() * height > 64L * 1024 * 1024) return null
    val edge = maxOf(width, height)
    val size = minOf(edge, 480, limit)
    fun scaled(value: Int) = maxOf(1, value * size / edge)
    return scaled(width) to scaled(height)
}

/** Inclusive range from the earliest possible frame through the scrub destination. Unknown means hidden. */
internal data class PreviewShield(
    val duration: Long, val timeline: SkipTimeline, val scenes: List<SceneRange>?,
    val waiting: Boolean, val spoilerSafe: Boolean,
) {
    // A community sheet is indexed by duration bucket. Never approximate an edited timeline.
    val permitsCommunity: Boolean
        get() = !waiting && scenes?.isEmpty() == true && duration > 0 &&
            timeline.protectedUntil == 0.0 && timeline.permitsPreview(0, 0)

    fun allows(first: Long, last: Long, played: Long): Boolean =
        !waiting && scenes != null && first in 0..last && last < duration &&
            (!spoilerSafe || last <= played) && timeline.permitsPreview(first, last) &&
            scenes.none { first < it.endMs && last >= it.startMs }
}

/** Keep the first duration for a proven source, renderer, viewer binding and load.
 * Successive estimates must not slide the anchor to another edit. */
internal class PreviewTimeline(
    private val key: PlayerPlaybackSessionKey, private val engine: Any, private val viewer: Any,
    private val load: Long, val durationMs: Long,
) {
    private val toleranceMs = previewWindowSeconds(key.playable.mediaRef?.isSeries == true) * 1_000L

    fun ownsClock(nextLoad: Long, measured: Long): Boolean =
        load == nextLoad && durationMs > 0L && measured > 0L && abs(measured - durationMs) <= toleranceMs

    fun follow(
        source: PlayerPlaybackSessionKey, renderer: Any, owner: Any, nextLoad: Long, measured: Long,
    ): PreviewTimeline = if (viewer === owner && key.ownsPlaybackReceipt(source, engine === renderer) &&
        (ownsClock(nextLoad, measured) || nextLoad == load && measured == 0L)) this
        else PreviewTimeline(source, renderer, owner, nextLoad, measured)
}

internal data class CaptureStamp(val load: Long, val revision: Long, val duration: Long, val position: Long) {
    fun matches(next: CaptureStamp): Boolean = load == next.load && revision == next.revision &&
        duration == next.duration && position in 0 until duration && next.position in position until duration &&
        next.position - position <= 1_000
}

/** A single load's budget survives pauses, seeks, density changes and cancelled captures. */
internal class PreviewBudget {
    private var bytesLeft = LocalTrickplayFrameCache.MAX_BYTES
    private var attempts = LocalTrickplayFrameCache.MAX_FRAMES
    private var remainingMs = 12_000L
    private var started: Long? = null
    private var lastStart: Long? = null
    private var lastPosition: Long? = null

    val timeoutMs get() = minOf(remainingMs, 850L)
    val exhausted get() = attempts <= 0 || remainingMs <= 0 || bytesLeft <= 0

    fun begin(now: Long, position: Long, density: PreviewDensity): Boolean {
        if (exhausted || density == PreviewDensity.OFF || started != null || position < 0 ||
            lastStart?.let { now - it < density.everyMs } == true ||
            lastPosition?.let { abs(position - it) < density.everyMs / 2 } == true) return false
        attempts--
        lastPosition = position
        started = now
        lastStart = now
        return true
    }

    fun finish(now: Long, bytes: Int): Boolean {
        val elapsed = now - (started ?: return false)
        started = null
        if (elapsed !in 0..timeoutMs || bytes !in 0..minOf(bytesLeft, LocalTrickplayFrameCache.MAX_FRAME_BYTES)) {
            remainingMs = 0
            return false
        }
        remainingMs -= elapsed
        bytesLeft -= bytes
        return bytes > 0
    }
}

/** Only OK commits. Repeated arrows in inspection mode never seek or notify party guests. */
internal class PreviewCursor {
    var target: Long? = null
        private set
    private var duration = 0L
    fun start(position: Long, duration: Long) {
        this.duration = duration.coerceAtLeast(0)
        target = position.coerceIn(0L, this.duration)
    }
    fun move(delta: Long) {
        val from = target ?: return
        target = from + delta.coerceIn(-from, duration - from)
    }
    fun cancel() { target = null }
    fun commit(): Long? = target.also { cancel() }
}
