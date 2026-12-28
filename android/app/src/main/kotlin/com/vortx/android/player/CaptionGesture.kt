package com.vortx.android.player

import kotlin.math.abs
import kotlin.math.roundToInt

/** A gesture is relative to the original sample. Only its final value goes to the player. */
internal fun SubtitleStyle.previewChange(
    portrait: Boolean, verticalFraction: Float, zoom: Float, lockPosition: Boolean, lockSize: Boolean,
): SubtitleStyle {
    val scale = if (lockSize || !zoom.isFinite() || zoom <= 0f || abs(zoom - 1f) < .025f) sizeScale
        else (sizeScale * zoom).coerceIn(SubtitleStyle.SIZE_SCALE_RANGE).let { (it * 100).roundToInt() / 100.0 }
    val origin = adjustments.positionFor(portrait)
    val position = if (lockPosition || !verticalFraction.isFinite()) origin else {
        val target = when (origin) {
            CaptionPosition.TOP -> .15f
            CaptionPosition.RAISED -> .55f
            CaptionPosition.BOTTOM -> .85f
        } + verticalFraction
        when {
            target < .35f -> CaptionPosition.TOP
            target < .70f -> CaptionPosition.RAISED
            else -> CaptionPosition.BOTTOM
        }
    }
    return copy(sizeScale = scale, adjustments = adjustments.withPosition(portrait, position))
}
