package com.vortx.android.player

import android.app.Activity
import android.hardware.input.InputManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.ViewTreeObserver
import androidx.activity.ComponentActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.vortx.android.MainActivity
import com.vortx.android.R
import com.vortx.android.ui.tv.TvActivity

internal fun shoulderTarget(
    next: Boolean, positionMs: Long, durationMs: Long, chapters: List<PlayerChapter>,
    hasPrevious: Boolean, hasNext: Boolean, live: Boolean,
): ControllerShoulderTarget = ControllerShoulder.resolve(
    if (next) ControllerShoulder.Direction.NEXT else ControllerShoulder.Direction.PREVIOUS,
    positionMs / 1000.0, chapters.filter { it.startMs in 0 until durationMs }.map { it.startMs / 1000.0 },
    hasPrevious, hasNext, live,
)

/** Each physical pad owns one hold per button, even when a trigger reports both a key and an axis. */
internal class PlayerGamepadButtons {
    private val keys = mutableSetOf<ControllerButton>()
    private val suspendedKeys = mutableSetOf<ControllerButton>()
    private val axes = mapOf(ControllerButton.L2 to ControllerAnalogGate.trigger(), ControllerButton.R2 to ControllerAnalogGate.trigger())
    private val input = ControllerInputState(ControllerPlatform.ANDROID, ControllerContext.PLAYER)

    private fun down(button: ControllerButton) = button in keys || axes[button]?.isPressed == true

    private fun edge(button: ControllerButton, wasDown: Boolean, at: Long, allowed: Boolean): List<ControllerInputEvent> {
        if (!allowed) suspendInput()
        return when {
            !down(button) -> input.release(button, at)
            !allowed || wasDown -> emptyList()
            else -> input.press(button, at)
        }
    }

    fun key(button: ControllerButton, pressed: Boolean, repeat: Boolean, at: Long, allowed: Boolean): List<ControllerInputEvent> {
        // A dialog may have received the release. A fresh down supersedes the old digital edge, never a held axis.
        if ((!pressed || !repeat) && suspendedKeys.remove(button)) keys.remove(button)
        val held = down(button)
        if (pressed) keys.add(button) else keys.remove(button)
        return edge(button, held || (pressed && repeat), at, allowed)
    }

    fun axis(button: ControllerButton, value: Double, at: Long, allowed: Boolean): List<ControllerInputEvent> {
        val held = down(button)
        axes[button]?.update(value)
        return edge(button, held, at, allowed)
    }

    val next: Long? get() = input.nextRepeatMs
    fun tick(at: Long): List<ControllerInputEvent> = input.tick(at)

    /** Keep physical edges latched. Closing a sheet or replacing a source cannot restart a held seek. */
    fun suspendInput() {
        suspendedKeys.addAll(keys)
        input.setContext(ControllerContext.PLAYER)
    }
}

internal class PlayerGamepadInput(
    private val enabled: Boolean,
    private val focused: () -> Boolean,
) : InputManager.InputDeviceListener {
    private var accept: () -> Boolean = { false }
    private var perform: ((ControllerInputEvent) -> Unit)? = null
    private fun allowed() = enabled && focused() && accept()

    // The player stays mounted between physical engines. Keep observing releases, with no action target.
    @Composable
    fun bindPlayback(engine: PlayerEngine, allowed: () -> Boolean, onAction: (ControllerInputEvent) -> Unit) {
        DisposableEffect(this, engine) {
            onDispose {
                accept = { false }
                perform = null
                suspendInput()
            }
        }
        SideEffect {
            accept = allowed
            perform = onAction
            if (!allowed()) suspendInput()
        }
    }
    private val pads = mutableMapOf<Int, PlayerGamepadButtons>()
    private val handler = Handler(Looper.getMainLooper())
    private var lastDevice: Int? = null
    var family by mutableStateOf(ControllerGlyphFamily.GENERIC)
        private set
    private val repeat = object : Runnable {
        override fun run() {
            val now = SystemClock.uptimeMillis()
            if (!allowed()) return suspendInput()
            publish(pads.values.flatMap { it.tick(now) })
        }
    }

    private fun publish(events: List<ControllerInputEvent>) {
        handler.removeCallbacks(repeat)
        for (event in events) {
            if (!allowed()) break
            perform?.invoke(event)
        }
        if (!allowed()) return suspendInput()
        pads.values.mapNotNull { it.next }.minOrNull()?.let { handler.postAtTime(repeat, it) }
    }

    fun observeFamily(event: KeyEvent) {
        if (enabled && event.isFromSource(InputDevice.SOURCE_GAMEPAD)) observeFamily(event.device)
    }

    private fun observeFamily(device: InputDevice?) {
        if (device == null) return
        lastDevice = device.id
        family = ControllerGlyphFamily.forUsbDevice(device.vendorId, device.productId)
    }

    fun key(event: KeyEvent): Boolean {
        if (!enabled || !event.isFromSource(InputDevice.SOURCE_GAMEPAD)) return false
        val button = playerGamepadButton(event.keyCode, fromGamepad = true) ?: return false
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) return false
        val pad = pads.getOrPut(event.deviceId) { PlayerGamepadButtons() }
        publish(pad.key(button, event.action == KeyEvent.ACTION_DOWN, event.repeatCount > 0,
            SystemClock.uptimeMillis(), allowed() && !event.isCanceled))
        // Consume both halves, even when the down opened a sheet. Android can remap an unclaimed Y to Back.
        return true
    }

    fun motion(event: MotionEvent) {
        if (!enabled || !event.isFromSource(InputDevice.SOURCE_JOYSTICK)) return
        if (event.actionMasked == MotionEvent.ACTION_CANCEL) {
            pads[event.deviceId]?.suspendInput()
            publish(emptyList())
            return
        }
        if (event.actionMasked != MotionEvent.ACTION_MOVE) return
        observeFamily(event.device)
        val pad = pads.getOrPut(event.deviceId) { PlayerGamepadButtons() }
        val now = SystemClock.uptimeMillis()
        val triggers = playerGamepadTriggerValues { event.getAxisValue(it) }
        publish(triggers.flatMap { (button, value) -> pad.axis(button, value, now, allowed()) })
    }

    fun suspendInput() {
        handler.removeCallbacks(repeat)
        pads.values.forEach { it.suspendInput() }
    }

    override fun onInputDeviceRemoved(deviceId: Int) {
        pads.remove(deviceId)
        if (deviceId == lastDevice) {
            lastDevice = null
            family = ControllerGlyphFamily.GENERIC
        }
    }
    override fun onInputDeviceChanged(deviceId: Int) { pads[deviceId]?.suspendInput() }
    override fun onInputDeviceAdded(deviceId: Int) = Unit
}

/** Keep trigger timers and activity observation within this player's ownership and foreground lifetime. */
@Composable
internal fun rememberPlayerGamepadInput(host: Activity?, enabled: Boolean): PlayerGamepadInput {
    val activity = (host as? ComponentActivity)?.takeIf { it is MainActivity || it is TvActivity }
    val pad = remember(activity, enabled) {
        PlayerGamepadInput(enabled && activity != null) {
            activity != null && activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                activity.hasWindowFocus() && (activity !is TvActivity || activity.acceptsPlaybackKeys())
        }
    }
    DisposableEffect(activity, pad) {
        if (!enabled || activity == null) return@DisposableEffect onDispose {}
        val motion: (MotionEvent) -> Unit = pad::motion
        when (activity) {
            is MainActivity -> activity.playerGamepadMotion = motion
            is TvActivity -> activity.playerGamepadMotion = motion
        }
        val input = activity.getSystemService(InputManager::class.java)
        input?.registerInputDeviceListener(pad, null)
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) pad.suspendInput() }
        activity.lifecycle.addObserver(observer)
        val tree = activity.window.decorView.viewTreeObserver
        val focus = ViewTreeObserver.OnWindowFocusChangeListener { focused -> if (!focused) pad.suspendInput() }
        tree.addOnWindowFocusChangeListener(focus)
        onDispose {
            when (activity) {
                is MainActivity -> if (activity.playerGamepadMotion === motion) activity.playerGamepadMotion = null
                is TvActivity -> if (activity.playerGamepadMotion === motion) activity.playerGamepadMotion = null
            }
            input?.unregisterInputDeviceListener(pad)
            activity.lifecycle.removeObserver(observer)
            if (tree.isAlive) tree.removeOnWindowFocusChangeListener(focus)
            pad.suspendInput()
        }
    }
    return pad
}

internal data class GamepadContext(
    val live: Boolean, val position: Long, val duration: Long, val chapters: List<PlayerChapter>,
    val previous: Boolean, val next: Boolean, val sources: Boolean,
    val backMs: Long, val forwardMs: Long, val audio: Boolean = false, val skip: Boolean = false,
) {
    val canSeek: Boolean get() = !live && duration > 0
    fun shoulder(ahead: Boolean) = shoulderTarget(ahead, position, duration, chapters, previous, next, live)

    fun hints(
        family: ControllerGlyphFamily, keys: PlaybackKeys = PlaybackKeys.Default,
        text: (Int, Array<out Any>) -> String,
    ): List<Pair<String, String>> = buildList {
        val custom = keys.overrides.entries.mapNotNull { (key, value) -> key.button?.let { it to value } }.toMap()
        fun row(button: ControllerButton, label: Int, vararg args: Any) {
            if (button in custom) return
            val glyph = ControllerGlyphs.glyph(button, family)
            val detail = if (glyph.spoken == "${glyph.label} button") glyph.label else "${glyph.label} · ${glyph.spoken}"
            add(text(label, args) to detail)
        }
        row(ControllerButton.START, R.string.pad_play)
        row(ControllerButton.X, R.string.pad_tracks)
        if (sources) row(ControllerButton.Y, R.string.player_sources)
        row(ControllerButton.SELECT, R.string.pad_info)
        if (canSeek) {
            row(ControllerButton.L2, R.string.pad_rewind, backMs / 1000)
            row(ControllerButton.R2, R.string.pad_forward, forwardMs / 1000)
        }
        for (ahead in listOf(false, true)) {
            val button = if (ahead) ControllerButton.R1 else ControllerButton.L1
            when (shoulder(ahead)) {
                is ControllerShoulderTarget.Chapter -> row(button, if (ahead) R.string.pad_chapter_next else R.string.pad_chapter_previous)
                ControllerShoulderTarget.Episode -> row(button, if (ahead) R.string.pad_episode_next else R.string.pad_episode_previous)
                ControllerShoulderTarget.None -> Unit
            }
        }
        for ((button, binding) in custom) {
            val glyph = ControllerGlyphs.glyph(button, family).label
            hintLabel(binding.tap)?.let { add(text(it, emptyArray()) to text(R.string.playback_keys_short_value, arrayOf(glyph))) }
            binding.hold?.let { action ->
                hintLabel(action)?.let { add(text(it, emptyArray()) to text(R.string.playback_keys_long_value, arrayOf(glyph))) }
            }
        }
        row(ControllerButton.B, R.string.pad_back)
    }
}
