package com.vortx.android.player

import android.view.KeyEvent

/** A closed list of the player's own inputs. OS navigation, digits and analogue axes never enter the editor. */
internal enum class KeyGroup { REMOTE, KEYBOARD, CONTROLLER }

internal enum class PlaybackAction(
    val keyboard: PlayerKeyboardShortcut? = null,
    val controller: ControllerAction? = null,
) {
    TOGGLE(PlayerKeyboardShortcut.TOGGLE_PLAYBACK),
    PLAY, PAUSE,
    BACK(PlayerKeyboardShortcut.SEEK_BACK),
    FORWARD(PlayerKeyboardShortcut.SEEK_FORWARD),
    REWIND, FAST_FORWARD,
    LOUDER(PlayerKeyboardShortcut.VOLUME_UP),
    QUIETER(PlayerKeyboardShortcut.VOLUME_DOWN),
    MUTE(PlayerKeyboardShortcut.TOGGLE_MUTE),
    CAPTIONS(PlayerKeyboardShortcut.PREFERRED_SUBTITLE),
    AUDIO(PlayerKeyboardShortcut.AUDIO_MENU),
    SUBTITLES(PlayerKeyboardShortcut.SUBTITLE_MENU),
    SLOWER(PlayerKeyboardShortcut.SLOWER),
    FASTER(PlayerKeyboardShortcut.FASTER),
    ASPECT(PlayerKeyboardShortcut.NEXT_ASPECT),
    INFO(PlayerKeyboardShortcut.PLAYBACK_INFO),
    SKIP(PlayerKeyboardShortcut.SKIP_SEGMENT),
    PREVIOUS_EPISODE(PlayerKeyboardShortcut.PREVIOUS_EPISODE),
    NEXT_EPISODE(PlayerKeyboardShortcut.NEXT_EPISODE),
    PREVIOUS(controller = ControllerAction.PREVIOUS),
    NEXT(controller = ControllerAction.NEXT),
    SOURCES(controller = ControllerAction.SOURCES),
}

internal enum class PlaybackKey(
    val code: Int, val default: PlaybackAction,
    val group: KeyGroup = KeyGroup.KEYBOARD, val button: ControllerButton? = null,
) {
    MEDIA_TOGGLE(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, PlaybackAction.TOGGLE, KeyGroup.REMOTE),
    MEDIA_REWIND(KeyEvent.KEYCODE_MEDIA_REWIND, PlaybackAction.REWIND, KeyGroup.REMOTE),
    MEDIA_FORWARD(KeyEvent.KEYCODE_MEDIA_FAST_FORWARD, PlaybackAction.FAST_FORWARD, KeyGroup.REMOTE),
    MEDIA_PLAY(KeyEvent.KEYCODE_MEDIA_PLAY, PlaybackAction.PLAY, KeyGroup.REMOTE),
    MEDIA_PAUSE(KeyEvent.KEYCODE_MEDIA_PAUSE, PlaybackAction.PAUSE, KeyGroup.REMOTE),
    SPACE(KeyEvent.KEYCODE_SPACE, PlaybackAction.TOGGLE),
    K(KeyEvent.KEYCODE_K, PlaybackAction.TOGGLE),
    J(KeyEvent.KEYCODE_J, PlaybackAction.BACK),
    L(KeyEvent.KEYCODE_L, PlaybackAction.FORWARD),
    M(KeyEvent.KEYCODE_M, PlaybackAction.MUTE),
    C(KeyEvent.KEYCODE_C, PlaybackAction.CAPTIONS),
    A(KeyEvent.KEYCODE_A, PlaybackAction.AUDIO),
    T(KeyEvent.KEYCODE_T, PlaybackAction.SUBTITLES),
    LEFT_BRACKET(KeyEvent.KEYCODE_LEFT_BRACKET, PlaybackAction.SLOWER),
    RIGHT_BRACKET(KeyEvent.KEYCODE_RIGHT_BRACKET, PlaybackAction.FASTER),
    V(KeyEvent.KEYCODE_V, PlaybackAction.ASPECT),
    I(KeyEvent.KEYCODE_I, PlaybackAction.INFO),
    S(KeyEvent.KEYCODE_S, PlaybackAction.SKIP),
    P(KeyEvent.KEYCODE_P, PlaybackAction.PREVIOUS_EPISODE),
    N(KeyEvent.KEYCODE_N, PlaybackAction.NEXT_EPISODE),
    PAD_START(KeyEvent.KEYCODE_BUTTON_START, PlaybackAction.TOGGLE, KeyGroup.CONTROLLER, ControllerButton.START),
    PAD_X(KeyEvent.KEYCODE_BUTTON_X, PlaybackAction.SUBTITLES, KeyGroup.CONTROLLER, ControllerButton.X),
    PAD_Y(KeyEvent.KEYCODE_BUTTON_Y, PlaybackAction.SOURCES, KeyGroup.CONTROLLER, ControllerButton.Y),
    PAD_SELECT(KeyEvent.KEYCODE_BUTTON_SELECT, PlaybackAction.INFO, KeyGroup.CONTROLLER, ControllerButton.SELECT),
    PAD_L1(KeyEvent.KEYCODE_BUTTON_L1, PlaybackAction.PREVIOUS, KeyGroup.CONTROLLER, ControllerButton.L1),
    PAD_R1(KeyEvent.KEYCODE_BUTTON_R1, PlaybackAction.NEXT, KeyGroup.CONTROLLER, ControllerButton.R1),
}

internal fun playbackKey(
    code: Int, alphabeticKeyboard: Boolean, gamepad: Boolean, controllerEnabled: Boolean,
    physical: Boolean, plain: Boolean,
): PlaybackKey? {
    if (!physical || !plain) return null
    val key = PlaybackKey.entries.firstOrNull { it.code == code } ?: return null
    return key.takeIf {
        when (key.group) {
            KeyGroup.KEYBOARD -> alphabeticKeyboard && !gamepad
            KeyGroup.CONTROLLER -> gamepad && controllerEnabled
            KeyGroup.REMOTE -> !gamepad
        }
    }
}

internal data class KeyAssignment(val tap: PlaybackAction, val hold: PlaybackAction? = null)

@ConsistentCopyVisibility
internal data class PlaybackKeys private constructor(val overrides: Map<PlaybackKey, KeyAssignment>) {
    operator fun get(key: PlaybackKey) = overrides[key] ?: KeyAssignment(key.default)
    val conflicts get() = overrides.filterValues { it.tap == it.hold }.keys

    fun edit(key: PlaybackKey, next: KeyAssignment) =
        if (next == KeyAssignment(key.default)) reset(key) else PlaybackKeys(overrides + (key to next))

    fun reset(key: PlaybackKey) = PlaybackKeys(overrides - key)

    // Store only overrides, never a device id, a typed key sequence or a translated label.
    fun encode() = overrides.entries.joinToString(",", prefix = "v1:") { (key, value) ->
        "${key.name}=${value.tap.name}/${value.hold?.name.orEmpty()}"
    }

    companion object {
        val Default = PlaybackKeys(emptyMap())

        fun decode(raw: String?): PlaybackKeys {
            if (raw == null || raw.length > 2048 || !raw.startsWith("v1:")) return Default
            var result = Default
            val seen = mutableSetOf<PlaybackKey>()
            for (row in raw.removePrefix("v1:").split(',')) {
                val keyId = row.substringBefore('=')
                val actions = row.substringAfter('=', "").split('/')
                if (actions.size != 2) return Default
                val key = PlaybackKey.entries.find { it.name == keyId } ?: return Default
                val tap = PlaybackAction.entries.find { it.name == actions[0] } ?: return Default
                val hold = if (actions[1].isEmpty()) null else PlaybackAction.entries.find { it.name == actions[1] } ?: return Default
                if (tap == hold || !seen.add(key)) return Default
                result = result.edit(key, KeyAssignment(tap, hold))
            }
            return result
        }
    }
}
