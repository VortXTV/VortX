package com.vortx.android.trailer

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.onStart

internal fun audibleTrailer(visible: Boolean, playing: Boolean, hasAudio: Boolean, volume: Float): Boolean =
    visible && playing && hasAudio && volume > 0f && volume.isFinite()

/** No polling. Focus, lifecycle and media changes dispose the subscription along with its timer. */
internal suspend fun observeTrailerIdle(input: Flow<Unit>, setIdle: (Boolean) -> Unit) {
    try {
        input.onStart { emit(Unit) }.collectLatest {
            setIdle(false)
            delay(5_000L)
            setIdle(true)
        }
    } finally {
        setIdle(false)
    }
}
