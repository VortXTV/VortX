package com.vortx.android.player

import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type

/** Android owns Back and predictive gestures. Consume the other back keys before Android can
 * synthesize a second Back. A release that came from a child window never closes its parent. */
@Composable
internal fun Modifier.playerSheetBackKeys(owner: Any?, onBack: (() -> Unit)? = null): Modifier {
    if (owner == null) return this
    val dispatcher = LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher
    val pressed = remember(owner) { mutableSetOf<Pair<Int, Int>>() }
    return onPreviewKeyEvent { event ->
        if (event.key != Key.Escape && event.key != Key.Menu && event.key != Key.ButtonB) return@onPreviewKeyEvent false
        val native = event.nativeKeyEvent
        val key = native.deviceId to native.keyCode
        if (event.type == KeyEventType.KeyDown && native.repeatCount == 0) {
            pressed.remove(key)
            if (native.hasNoModifiers()) pressed.add(key)
        }
        if (event.type == KeyEventType.KeyUp && pressed.remove(key) && !native.isCanceled && native.hasNoModifiers()) {
            if (onBack != null) onBack() else dispatcher?.onBackPressed()
        }
        native.hasNoModifiers()
    }
}
