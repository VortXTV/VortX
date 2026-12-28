package com.vortx.android.player

import android.view.KeyEvent

/** One physical press has one outcome. Keep a cancelled or fired latch until its release is paired. */
internal class PlaybackPresses(private val fire: (PlaybackAction) -> Unit) {
    private data class Id(val device: Int, val key: PlaybackKey)
    private data class Press(val start: Long, var pending: KeyAssignment?)
    private val pressed = mutableMapOf<Id, Press>()

    val next get() = pressed.values.filter { it.pending != null }.minOfOrNull { it.start + HOLD_MS }

    fun cancel(device: Int? = null) {
        for ((id, press) in pressed) if (device == null || id.device == device) press.pending = null
    }

    fun navigationDown(code: Int): Boolean {
        if (code != KeyEvent.KEYCODE_BACK && code != KeyEvent.KEYCODE_ESCAPE && code != KeyEvent.KEYCODE_BUTTON_B) return false
        cancel()
        return true
    }

    fun disconnect(device: Int) { pressed.keys.removeAll { it.device == device } }

    /** Null leaves the original player handler in charge. False lets the focused UI own the event. */
    fun key(
        device: Int, key: PlaybackKey, start: Long, at: Long, down: Boolean, repeat: Boolean,
        cancelled: Boolean, assignment: KeyAssignment?, allowed: Boolean,
    ): Boolean? {
        val id = Id(device, key)
        val active = pressed[id]
        if (active != null && (start <= active.start || repeat || !down)) {
            if (start != active.start) return true
            if (!allowed || cancelled || assignment != active.pending || at < start) active.pending = null
            if (!down) {
                pressed.remove(id)
                active.pending?.let { fire(if (at - start >= HOLD_MS) it.hold ?: it.tap else it.tap) }
            }
            return true
        }
        pressed.remove(id)
        if (assignment == null) return null
        val shieldTransport = key.group != KeyGroup.KEYBOARD
        if (!down || repeat || cancelled || at < start || !allowed) return shieldTransport
        val deferred = assignment.takeIf { it.hold != null }
        pressed[id] = Press(start, deferred)
        if (deferred == null) fire(assignment.tap)
        return true
    }

    fun tick(now: Long) {
        // Opening a sheet can synchronously cancel other due keys.
        for (press in pressed.values.toList()) {
            val hold = press.pending?.hold ?: continue
            if (now - press.start < HOLD_MS) continue
            press.pending = null
            fire(hold)
        }
    }

    companion object { const val HOLD_MS = 500L }
}
