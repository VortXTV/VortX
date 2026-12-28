package com.vortx.android.player

import android.app.Activity
import android.hardware.input.InputManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.ViewTreeObserver
import android.view.accessibility.AccessibilityManager
import android.view.inputmethod.InputMethodManager
import androidx.compose.runtime.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

internal fun Activity.acceptsPlaybackKeys() =
    getSystemService(AccessibilityManager::class.java)?.isTouchExplorationEnabled != true &&
        getSystemService(InputMethodManager::class.java)?.isAcceptingText != true &&
        currentFocus?.onCheckIsTextEditor() != true

/** Only the focused player window can start a shortcut. Background media sessions keep their system commands. */
internal class PlaybackKeyInput : InputManager.InputDeviceListener {
    private val handler = Handler(Looper.getMainLooper())
    private var keys = PlaybackKeys.Default
    private var controllerEnabled = false
    private var current: () -> Boolean = { false }
    private var perform: (PlaybackAction) -> Unit = {}
    private val presses = PlaybackPresses { action ->
        if (current()) perform(action)
        if (!current()) cancel()
    }
    private val timer = Runnable {
        if (!current()) cancel() else {
            presses.tick(SystemClock.uptimeMillis())
            schedule()
        }
    }

    fun bind(
        layout: PlaybackKeys, controller: Boolean,
        admitted: () -> Boolean, execute: (PlaybackAction) -> Unit,
    ) {
        keys = layout
        controllerEnabled = controller
        current = admitted
        perform = execute
    }

    fun cancel() {
        handler.removeCallbacks(timer)
        presses.cancel()
    }

    fun unbind() {
        cancel()
        current = { false }
        perform = {}
    }

    private fun schedule() {
        handler.removeCallbacks(timer)
        presses.next?.let { handler.postAtTime(timer, it) }
    }

    fun key(event: KeyEvent): Boolean? {
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) return null
        if (event.action == KeyEvent.ACTION_DOWN && presses.navigationDown(event.keyCode)) {
            handler.removeCallbacks(timer)
            return null
        }
        val key = PlaybackKey.entries.find { it.code == event.keyCode } ?: return null
        val assignment = keys.overrides[key]?.takeIf {
            playbackKey(
                event.keyCode,
                event.isFromSource(InputDevice.SOURCE_KEYBOARD) &&
                    event.device?.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC,
                event.isFromSource(InputDevice.SOURCE_GAMEPAD), controllerEnabled,
                event.device?.isVirtual == false && event.flags and (KeyEvent.FLAG_SOFT_KEYBOARD or KeyEvent.FLAG_FALLBACK) == 0,
                event.hasNoModifiers(),
            ) == key
        }
        val result = presses.key(event.deviceId, key, event.downTime, event.eventTime,
            event.action == KeyEvent.ACTION_DOWN, event.repeatCount > 0, event.isCanceled, assignment,
            allowed = assignment != null && current())
        if (result != null) schedule()
        return result
    }

    override fun onInputDeviceRemoved(deviceId: Int) { presses.disconnect(deviceId); schedule() }
    override fun onInputDeviceChanged(deviceId: Int) { presses.cancel(deviceId); schedule() }
    override fun onInputDeviceAdded(deviceId: Int) = Unit
}

@Composable
internal fun BindPlaybackKeys(
    input: PlaybackKeyInput, host: Activity?, engine: PlayerEngine, session: PlayerPlaybackSessionKey, revision: Long,
    store: PlayerControlStore, controllerEnabled: Boolean, enabled: Boolean,
    allowed: () -> Boolean, perform: (PlaybackAction) -> Unit,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val keys by key(store) { store.keys.collectAsState() }
    val layout = if (enabled) keys else PlaybackKeys.Default
    DisposableEffect(input, engine, session, revision, store, layout, controllerEnabled) {
        onDispose { input.unbind() }
    }
    val accessibility = remember(host) { host?.getSystemService(AccessibilityManager::class.java) }
    SideEffect {
        input.bind(layout, controllerEnabled, {
            host != null && host.hasWindowFocus() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                host.acceptsPlaybackKeys() && allowed() && store.currentKeys(layout)
        }, perform)
        if (layout != PlaybackKeys.Default && !allowed()) input.cancel()
    }
    if (layout != PlaybackKeys.Default && host != null) DisposableEffect(input, lifecycle, accessibility) {
        val devices = host.getSystemService(InputManager::class.java)
        devices?.registerInputDeviceListener(input, null)
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) input.cancel() }
        lifecycle.addObserver(observer)
        val tree = host.window.decorView.viewTreeObserver
        val focus = ViewTreeObserver.OnWindowFocusChangeListener { if (!it) input.cancel() }
        tree.addOnWindowFocusChangeListener(focus)
        val exploration = AccessibilityManager.TouchExplorationStateChangeListener { input.cancel() }
        accessibility?.addTouchExplorationStateChangeListener(exploration)
        onDispose {
            accessibility?.removeTouchExplorationStateChangeListener(exploration)
            if (tree.isAlive) tree.removeOnWindowFocusChangeListener(focus)
            lifecycle.removeObserver(observer)
            devices?.unregisterInputDeviceListener(input)
            input.cancel()
        }
    }
}
