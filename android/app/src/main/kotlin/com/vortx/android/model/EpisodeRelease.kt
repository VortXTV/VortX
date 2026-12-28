package com.vortx.android.model

import java.time.Instant

/** Follow the same strict date gate as automatic playback, keeping sub-millisecond ordering. */
internal fun Episode.browseRelease(): Instant? {
    val millis = automaticReleaseAtMs?.takeUnless { it == Long.MAX_VALUE } ?: return null
    return if (released?.contains('.') == true) releasedDate else Instant.ofEpochMilli(millis)
}
