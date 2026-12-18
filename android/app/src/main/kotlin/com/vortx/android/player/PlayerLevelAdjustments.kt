package com.vortx.android.player

import android.media.AudioManager

/** Use the same five percentage points as the keyboard, preserving fine slider adjustments. */
internal enum class PlayerLevel(private val minimum: Float) {
    VOLUME(0f), BRIGHTNESS(MIN_WINDOW_BRIGHTNESS);

    fun step(fraction: Float, increase: Boolean): Float? = when {
        fraction !in 0f..1f -> null
        increase && fraction < 1f -> (fraction + 0.05f).coerceAtMost(1f)
        !increase && fraction > minimum -> (fraction - 0.05f).coerceAtLeast(minimum)
        else -> null
    }

    fun remoteStep(fraction: Float, right: Boolean, rtl: Boolean) = step(fraction, increase = right != rtl)
}

/** Request Android's native media control. Android owns the level and any subsequent adjustment. */
internal fun showSystemMediaVolume(
    fixed: () -> Boolean,
    show: (stream: Int, direction: Int, flags: Int) -> Unit,
): Boolean = try {
    if (fixed()) false else {
        show(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_SAME, AudioManager.FLAG_SHOW_UI)
        true
    }
} catch (_: RuntimeException) {
    false
}
