package com.vortx.android.ui.prefs

internal enum class AmbientEffects { SYSTEM, ALWAYS, OFF }

internal fun ambientMotion(setting: AmbientEffects, onBattery: Boolean, lightweight: Boolean, motion: Boolean) =
    motion && !lightweight && (setting == AmbientEffects.ALWAYS || setting == AmbientEffects.SYSTEM && !onBattery)

/** Leave ordinary HD and larger screens at Coil's measured size unless lightweight is requested. */
internal fun browseArtworkLimit(longEdge: Int, lightweight: Boolean): Int? = when {
    longEdge in 1..1_280 -> longEdge
    lightweight -> 1_280
    else -> null
}

/** Quantize close layouts into one request size, keeping even the longest decoded edge bounded. */
internal fun artworkDecodeSize(width: Int, height: Int, limit: Int): Int {
    val edge = minOf(maxOf(width, height).takeIf { it > 0 } ?: limit, limit)
    return if (edge < 64) edge else edge / 64 * 64
}
