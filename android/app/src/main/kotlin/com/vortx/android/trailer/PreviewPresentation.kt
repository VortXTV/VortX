package com.vortx.android.trailer

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlin.math.roundToInt
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

internal enum class PreviewDelay(val millis: Long) {
    AUTO(3_000), ONE(1_000), THREE(3_000), FIVE(5_000), TEN(10_000),
}

internal enum class PreviewFraming { FIT, FILL, ZOOM }
internal enum class PreviewFocal { CENTER, TOP, BOTTOM, LEFT, RIGHT }
internal enum class PreviewTarget { INLINE, BACKDROP, EXPANDED }

/** A user transition belongs to one prepared player. A muted frame must stay muted after expansion. */
internal class PreviewExpansion(private val owner: Any, private val fadesPage: Boolean) {
    private var initialVolume by mutableStateOf<Float?>(null)
    private var retired = false

    fun request(player: Any, playing: Boolean, volume: Float): Boolean {
        if (retired || player !== owner || !playing || initialVolume != null) return false
        initialVolume = volume.takeIf { it.isFinite() }?.coerceIn(0f, 1f) ?: 0f
        return true
    }

    // Home and Discover give an untouched preview the screen, even when the viewer prefers silence.
    // Every other page keeps its controls and source search readable, so idling there only adds sound.
    fun target(playing: Boolean, idle: Boolean): PreviewTarget = when {
        retired || !playing -> PreviewTarget.INLINE
        initialVolume != null -> PreviewTarget.EXPANDED
        idle && fadesPage -> PreviewTarget.BACKDROP
        else -> PreviewTarget.INLINE
    }

    fun volume(target: PreviewTarget, presented: Boolean, allowed: Float): Float = when {
        retired || !allowed.isFinite() -> 0f
        // There is no second surface to wait for. `allowed` is silent until the viewer is idle.
        target == PreviewTarget.INLINE && !fadesPage -> allowed
        !presented -> 0f
        target == PreviewTarget.EXPANDED -> minOf(initialVolume ?: 0f, allowed)
        target == PreviewTarget.BACKDROP -> allowed
        else -> 0f
    }

    fun dismiss() { initialVolume = null }

    fun retire() {
        retired = true
        dismiss()
    }
}

internal data class PreviewFrame(val x: Int, val y: Int, val width: Int, val height: Int)

/** Bounds of the actual video child in the clipped viewport, in display pixels including sample aspect. */
internal fun previewFrame(
    width: Int,
    height: Int,
    aspect: Double,
    framing: PreviewFraming,
    focal: PreviewFocal,
): PreviewFrame {
    if (width <= 0 || height <= 0 || aspect !in 0.125..8.0) return PreviewFrame(0, 0, width, height)
    val fit = framing == PreviewFraming.FIT
    val alongWidth = width / aspect
    val scaledHeight = if (fit) minOf(alongWidth, height.toDouble()) else maxOf(alongWidth, height.toDouble())
    val zoom = if (framing == PreviewFraming.ZOOM) 1.15 else 1.0
    val w = (scaledHeight * aspect * zoom).roundToInt().coerceAtLeast(1)
    val h = (scaledHeight * zoom).roundToInt().coerceAtLeast(1)
    val point = if (fit) PreviewFocal.CENTER else focal
    val x = when (point) {
        PreviewFocal.LEFT -> 0
        PreviewFocal.RIGHT -> width - w
        else -> (width - w) / 2
    }
    val y = when (point) {
        PreviewFocal.TOP -> 0
        PreviewFocal.BOTTOM -> height - h
        else -> (height - h) / 2
    }
    return PreviewFrame(x, y, w, h)
}

/** The caller's focus key cancels this job. Also fence non-cooperative lookups and owner retirement. */
internal suspend fun <T> resolveAfterDwell(
    dwell: PreviewDelay,
    current: () -> Boolean,
    lookup: suspend () -> String?,
    resolve: suspend (String) -> T?,
): T? {
    delay(dwell.millis)
    if (!current()) return null
    val id = lookup() ?: return null
    currentCoroutineContext().ensureActive()
    if (!current()) return null
    val result = resolve(id)
    currentCoroutineContext().ensureActive()
    return result.takeIf { current() }
}
