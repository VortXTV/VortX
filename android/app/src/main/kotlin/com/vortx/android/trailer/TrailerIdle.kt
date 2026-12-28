package com.vortx.android.trailer

import android.view.KeyEvent
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.onStart

internal fun previewVolume(
    playing: Boolean,
    idle: Boolean,
    hasAudio: Boolean,
    sound: Boolean,
    muted: Boolean,
    volume: Double,
): Float = ambientTrailerVolume(sound, playing && idle && hasAudio, muted, volume)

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

/** Swallow the entire waking Select or Back press. Directional navigation keeps its normal focus move. */
internal class PreviewWake {
    var wake: (() -> Unit)? = null
    var expand: (() -> Boolean)? = null
    private var key = -1
    private var start = -1L

    fun consume(code: Int, downTime: Long, down: Boolean): Boolean {
        if (code == key && downTime == start) {
            if (!down) key = -1
            return true
        }
        if (!down) return false
        if (wake == null && (code == KeyEvent.KEYCODE_MEDIA_PLAY || code == KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE) &&
            expand?.invoke() == true
        ) {
            key = code
            start = downTime
            return true
        }
        val reveal = wake ?: return false
        reveal()
        when (code) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_SPACE, KeyEvent.KEYCODE_BACK,
            KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_BUTTON_B,
            KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                key = code
                start = downTime
                return true
            }
        }
        return false
    }
}
