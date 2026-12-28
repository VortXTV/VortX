package com.vortx.android.player

import androidx.media3.common.C

/** Preserve the actual group/index pair. An out-of-range index would alias another group. */
internal fun media3SelectableTrackId(group: Int, index: Int, support: Int): Int? {
    if (group !in 0 until 4096 || index !in 0 until 1000 || support != C.FORMAT_HANDLED) return null
    return group * 1000 + index
}
