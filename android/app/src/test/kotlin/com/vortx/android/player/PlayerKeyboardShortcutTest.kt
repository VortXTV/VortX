package com.vortx.android.player

import android.view.KeyEvent
import android.view.MotionEvent
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PlayerKeyboardShortcutTest {
    @Test
    fun `only an unmodified alphabetic keyboard can invoke player shortcuts`() {
        assertEquals(PlayerKeyboardShortcut.PREFERRED_SUBTITLE, shortcut(KeyEvent.KEYCODE_C))
        assertEquals(PlayerKeyboardShortcut.TOGGLE_PLAYBACK, shortcut(KeyEvent.KEYCODE_SPACE))
        assertEquals(PlayerKeyboardShortcut.SKIP_SEGMENT, shortcut(KeyEvent.KEYCODE_S))
        assertEquals(PlayerKeyboardShortcut.PREVIOUS_EPISODE, shortcut(KeyEvent.KEYCODE_P))
        assertEquals(PlayerKeyboardShortcut.NEXT_EPISODE, shortcut(KeyEvent.KEYCODE_N))
        assertEquals(PlayerKeyboardShortcut.SEEK_PERCENT, shortcut(KeyEvent.KEYCODE_9))
        assertNull(shortcut(KeyEvent.KEYCODE_C, keyboard = false))
        assertNull(shortcut(KeyEvent.KEYCODE_C, alphabetic = false))
        assertNull(shortcut(KeyEvent.KEYCODE_SPACE, unmodified = false))
        assertNull(shortcut(KeyEvent.KEYCODE_ENTER))
        assertNull(shortcut(KeyEvent.KEYCODE_ESCAPE))
        assertNull(shortcut(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE))
    }

    @Test
    fun `TV directions are reserved for remote navigation while letter shortcuts still work`() {
        val directions = mapOf(
            KeyEvent.KEYCODE_DPAD_LEFT to PlayerKeyboardShortcut.SEEK_BACK,
            KeyEvent.KEYCODE_DPAD_RIGHT to PlayerKeyboardShortcut.SEEK_FORWARD,
            KeyEvent.KEYCODE_DPAD_UP to PlayerKeyboardShortcut.VOLUME_UP,
            KeyEvent.KEYCODE_DPAD_DOWN to PlayerKeyboardShortcut.VOLUME_DOWN,
        )
        directions.forEach { (key, expected) ->
            assertEquals(expected, shortcut(key))
            assertNull(shortcut(key, tv = true))
            assertNull(shortcut(key, alphabetic = false))
        }
        assertEquals(PlayerKeyboardShortcut.SEEK_BACK, shortcut(KeyEvent.KEYCODE_J, tv = true))
        assertEquals(PlayerKeyboardShortcut.SEEK_FORWARD, shortcut(KeyEvent.KEYCODE_L, tv = true))
        assertEquals(
            directions.values.toSet(),
            PlayerKeyboardShortcut.entries.filter { it.repeats }.toSet(),
        )
    }

    @Test
    fun `episode keys only choose unambiguous neighbours in the current season`() {
        val first = Episode("a", "One", 1, 1)
        val second = Episode("b", "Two", 1, 2)
        val third = Episode("c", "Three", 1, 3)
        val nextSeason = Episode("d", "Four", 2, 1)
        val episodes = listOf(nextSeason, third, first, second)
        val current = MediaRef(isSeries = true, season = 1, episode = 2)

        assertEquals(first, adjacentKeyboardEpisode(episodes, current, next = false))
        assertEquals(third, adjacentKeyboardEpisode(episodes, current, next = true))
        assertNull(adjacentKeyboardEpisode(episodes, current.copy(episode = 3), next = true))
        assertNull(adjacentKeyboardEpisode(episodes, current.copy(episode = 9), next = true))
        assertNull(adjacentKeyboardEpisode(episodes, current.copy(isSeries = false), next = true))
        assertNull(adjacentKeyboardEpisode(episodes + third.copy(id = "other"), current, next = true))
        assertNull(adjacentKeyboardEpisode(episodes + second.copy(id = "other"), current, next = true))
    }

    @Test
    fun `a gamepad gets the shared controller map and a keyboard keeps its shortcuts`() {
        val expected = mapOf(
            KeyEvent.KEYCODE_BUTTON_L1 to ControllerAction.PREVIOUS,
            KeyEvent.KEYCODE_BUTTON_R1 to ControllerAction.NEXT,
            KeyEvent.KEYCODE_BUTTON_L2 to ControllerAction.SEEK_BACK,
            KeyEvent.KEYCODE_BUTTON_R2 to ControllerAction.SEEK_FORWARD,
            KeyEvent.KEYCODE_BUTTON_X to ControllerAction.TRACKS,
            KeyEvent.KEYCODE_BUTTON_Y to ControllerAction.SOURCES,
            KeyEvent.KEYCODE_BUTTON_START to ControllerAction.PLAY_PAUSE,
            KeyEvent.KEYCODE_BUTTON_SELECT to ControllerAction.INFO,
        )
        expected.forEach { (key, action) ->
            assertEquals(action, playerGamepadAction(key, fromGamepad = true))
            assertNull("only a gamepad event uses the controller map", playerGamepadAction(key, fromGamepad = false))
            assertNull("the keyboard branch never answers a gamepad button", shortcut(key))
        }
        // Android already turns A, B and the D-pad into centre, back and focus moves.
        for (key in listOf(
            KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN,
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_BACK,
            KeyEvent.KEYCODE_BUTTON_MODE, KeyEvent.KEYCODE_BUTTON_THUMBL, KeyEvent.KEYCODE_SPACE, KeyEvent.KEYCODE_K,
        )) {
            assertNull("key $key is not the controller map's", playerGamepadAction(key, fromGamepad = true))
        }
        assertEquals(PlayerKeyboardShortcut.TOGGLE_PLAYBACK, shortcut(KeyEvent.KEYCODE_SPACE))
        assertEquals(PlayerKeyboardShortcut.NEXT_EPISODE, shortcut(KeyEvent.KEYCODE_N))
    }

    @Test
    fun `analogue trigger axes are the shoulder triggers, whichever axis the pad reports`() {
        assertEquals(ControllerButton.L2, playerGamepadTriggerAxis(MotionEvent.AXIS_LTRIGGER))
        assertEquals(ControllerButton.L2, playerGamepadTriggerAxis(MotionEvent.AXIS_BRAKE))
        assertEquals(ControllerButton.R2, playerGamepadTriggerAxis(MotionEvent.AXIS_RTRIGGER))
        assertEquals(ControllerButton.R2, playerGamepadTriggerAxis(MotionEvent.AXIS_GAS))
        assertNull(playerGamepadTriggerAxis(MotionEvent.AXIS_X))
        assertNull(playerGamepadTriggerAxis(MotionEvent.AXIS_HAT_X))
        val axes = mapOf(MotionEvent.AXIS_LTRIGGER to 0.2f, MotionEvent.AXIS_BRAKE to 0.7f, MotionEvent.AXIS_GAS to 0.4f)
        assertEquals(
            mapOf(ControllerButton.L2 to 0.7f.toDouble(), ControllerButton.R2 to 0.4f.toDouble()),
            playerGamepadTriggerValues { axes[it] ?: 0f },
        )
    }

    @Test
    fun `controller actions reuse the keyboard shortcut where one already exists`() {
        assertEquals(PlayerKeyboardShortcut.TOGGLE_PLAYBACK, ControllerAction.PLAY_PAUSE.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.SEEK_BACK, ControllerAction.SEEK_BACK.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.SEEK_FORWARD, ControllerAction.SEEK_FORWARD.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.SUBTITLE_MENU, ControllerAction.TRACKS.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.PLAYBACK_INFO, ControllerAction.INFO.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.PREVIOUS_EPISODE, ControllerAction.PREVIOUS.keyboardEquivalent())
        assertEquals(PlayerKeyboardShortcut.NEXT_EPISODE, ControllerAction.NEXT.keyboardEquivalent())
        // Sources has no keyboard shortcut yet, and choosing, going back and moving stay with the focus system.
        for (action in listOf(
            ControllerAction.SOURCES, ControllerAction.SELECT, ControllerAction.BACK, ControllerAction.MOVE_UP,
            ControllerAction.MOVE_DOWN, ControllerAction.MOVE_LEFT, ControllerAction.MOVE_RIGHT,
        )) {
            assertNull(action.id, action.keyboardEquivalent())
        }
    }

    private fun shortcut(
        key: Int,
        keyboard: Boolean = true,
        unmodified: Boolean = true,
        alphabetic: Boolean = true,
        tv: Boolean = false,
    ) = playerKeyboardShortcut(key, keyboard, unmodified, alphabetic, tv)
}
