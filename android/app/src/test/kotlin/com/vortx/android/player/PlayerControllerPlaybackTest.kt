package com.vortx.android.player

import java.io.File
import com.vortx.android.R
import com.vortx.android.sync.NativeAccountSyncTest
import com.vortx.android.model.TrackPreferencesStore
import org.junit.Assert.*
import org.junit.Test

class PlayerControllerPlaybackTest {
    @Test fun freshDeviceKeepsBothLegacyStepsAndNoControllerThenPersistsIndependentOverrides() {
        val context = NativeAccountSyncTest.TestContext()
        SeekStepSetting.setCurrent(context, "15")
        val legacy = SeekStepSetting.current(context)
        val inherited = PlayerInputSettings.steps(context)
        assertFalse(PlayerInputSettings.controllerEnabled(context))
        assertEquals(15_000L, inherited.stepMs(true, legacy))
        assertEquals(15_000L, inherited.stepMs(false, legacy))
        assertEquals(10_000L, inherited.stepMs(true, "-2"))
        val steps = PlayerSeekSteps("10", "30", chapterEdges = true)
        PlayerInputSettings.setSteps(context, steps)
        PlayerInputSettings.setControllerEnabled(context, true)
        assertTrue(PlayerInputSettings.controllerEnabled(context))
        assertEquals(steps, PlayerInputSettings.steps(context))
        assertEquals("15", SeekStepSetting.current(context))
        assertEquals(setOf(SeekStepSetting.KEY, ControllerActionTable.SETTING_KEY),
            context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, 0).all.keys)
        assertEquals(50_000L, steps.edgeTarget(false, legacy, 60_000L, 120_000L, emptyList(), false))
        assertEquals(90_000L, steps.edgeTarget(true, legacy, 60_000L, 120_000L, emptyList(), false))
    }

    @Test fun chaptersAreBoundedAndEdgesNeverSkipToAnotherEpisode() {
        val chapters = listOf(-1L, 75_050L, 0L, 60_000L, 60_000L, 135_000L).map { PlayerChapter("", it) }
        val steps = PlayerSeekSteps("10", "30", chapterEdges = true)
        fun target(next: Boolean, at: Long) = steps.edgeTarget(next, "15", at, 100_000L, chapters, false)
        assertEquals(0L, target(false, 0))
        assertEquals(0L, target(false, 60_500))
        assertEquals(60_000L, target(false, 65_000))
        assertEquals(75_050L, target(true, 60_000))
        assertEquals(100_000L, target(true, 95_000))
        assertNull(steps.edgeTarget(false, "15", 60_000, 100_000, chapters, true))
        assertNull(steps.edgeTarget(true, "15", 60_000, 0, chapters, false))
        val pad = GamepadContext(false, 60_000, 100_000, chapters, false, true, true, 10_000, 30_000)
        assertEquals(ControllerShoulderTarget.Chapter(75.05), pad.shoulder(true))
        assertEquals(ControllerShoulderTarget.Episode, pad.copy(position = 99_000).shoulder(true))
        assertEquals(ControllerShoulderTarget.None, pad.copy(live = true).shoulder(true))
        assertEquals(ControllerShoulderTarget.None, pad.copy(chapters = emptyList()).shoulder(false))
    }

    @Test fun hintsFollowTheActualChapterEpisodeSourceAndLiveContext() {
        val game = GamepadContext(false, 10_000, 90_000, listOf(PlayerChapter("", 20_000)), false, true,
            true, 10_000, 30_000)
        fun GamepadContext.rows() = hints(ControllerGlyphFamily.XBOX) { id, args ->
            (listOf(id) + args.asList()).joinToString()
        }.toMap()
        val actions = game.rows()
        assertEquals("Y", actions[R.string.player_sources.toString()])
        assertEquals("RB · Right bumper", actions[R.string.pad_chapter_next.toString()])
        assertEquals("LT · Left trigger", actions[R.string.pad_rewind.toString() + ", 10"])
        assertEquals("RT · Right trigger", actions[R.string.pad_forward.toString() + ", 30"])
        assertFalse(actions.containsKey(R.string.pad_episode_next.toString()))
        val last = game.copy(position = 50_000, sources = false).rows()
        assertEquals("RB · Right bumper", last[R.string.pad_episode_next.toString()])
        assertFalse(last.containsKey(R.string.player_sources.toString()))
        val live = game.copy(live = true, sources = false).rows()
        assertEquals(setOf("Menu", "X", "View", "B"), live.values.toSet())
    }

    @Test fun digitalAndAnalogUseOnePressOneRepeatClockAndACompleteReleaseInEitherOrder() {
        val trigger = ControllerButton.R2
        for (keyFirst in listOf(true, false)) {
            val pad = PlayerGamepadButtons()
            fun press(key: Boolean, at: Long) = if (key) pad.key(trigger, true, false, at, true)
                else pad.axis(trigger, .8, at, true)
            fun release(key: Boolean, at: Long) = if (key) pad.key(trigger, false, false, at, true)
                else pad.axis(trigger, .1, at, true)
            assertEquals(ControllerAction.SEEK_FORWARD, press(keyFirst, 0).single().action)
            assertTrue(press(!keyFirst, 2).isEmpty())
            assertTrue(pad.key(trigger, true, true, 50, true).isEmpty())
            assertEquals(400L, pad.next)
            assertEquals(1, pad.tick(400).single().multiplier)
            assertEquals(6, pad.tick(2000).single().multiplier)
            assertTrue(release(keyFirst, 2020).isEmpty())
            assertTrue(press(keyFirst, 2040).isEmpty())
            release(true, 2050)
            release(false, 2060)
            assertNull(pad.next)
            assertEquals(1, press(keyFirst, 2100).size)
        }
    }

    @Test fun suspendedPlayerCannotFireUnderASheetOrResumeAHeldTrigger() {
        val pad = PlayerGamepadButtons()
        for (button in ControllerButton.entries.filter { ControllerActionTable.systemOwns(it, ControllerPlatform.ANDROID) }) {
            assertTrue(pad.key(button, true, false, 0, true).isEmpty())
        }
        assertTrue(pad.key(ControllerButton.Y, true, false, 0, false).isEmpty())
        assertTrue(pad.key(ControllerButton.Y, true, true, 300, true).isEmpty())
        assertTrue(pad.key(ControllerButton.Y, false, false, 310, true).isEmpty())
        assertEquals(ControllerAction.SOURCES, pad.key(ControllerButton.Y, true, false, 320, true).single().action)
        assertTrue(pad.key(ControllerButton.Y, true, true, 330, true).isEmpty())
        assertEquals(1, pad.axis(ControllerButton.L2, .9, 400, true).size)
        pad.suspendInput()
        assertNull(pad.next)
        assertTrue(pad.tick(1000).isEmpty())
        assertTrue(pad.axis(ControllerButton.L2, .9, 1010, true).isEmpty())
        pad.axis(ControllerButton.L2, 0.0, 1020, true)
        assertEquals(1, pad.axis(ControllerButton.L2, .9, 1030, true).size)
    }

    @Test fun releaseAwayFromThePlayerDoesNotCostAFreshPressOrRearmAnActiveAxis() {
        val pad = PlayerGamepadButtons()
        assertEquals(1, pad.key(ControllerButton.X, true, false, 0, true).size)
        pad.suspendInput()
        assertTrue(pad.key(ControllerButton.X, true, true, 300, true).isEmpty())
        assertEquals(1, pad.key(ControllerButton.X, true, false, 500, true).size)
        assertTrue(pad.key(ControllerButton.X, true, false, 501, true).isEmpty())
        assertEquals(1, pad.key(ControllerButton.R2, true, false, 510, true).size)
        assertTrue(pad.axis(ControllerButton.R2, .9, 515, true).isEmpty())
        pad.suspendInput()
        assertTrue(pad.axis(ControllerButton.R2, .9, 530, false).isEmpty())
        assertTrue(pad.key(ControllerButton.R2, true, false, 535, true).isEmpty())
        assertTrue(pad.axis(ControllerButton.R2, .9, 540, true).isEmpty())
        assertTrue(pad.tick(2000).isEmpty())
        pad.key(ControllerButton.R2, false, false, 2200, true)
        pad.axis(ControllerButton.R2, .1, 2210, true)
        assertEquals(1, pad.axis(ControllerButton.R2, .9, 2220, true).size)
    }

    @Test fun phoneAndTvWireTheSameControllerAndDirectionalSteps() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        val screen = source("player/PlayerScreen")
        val chrome = source("player/PlayerChrome")
        val settings = source("ui/screens/PlaybackSettingsScreen")
        assertTrue("PlayerScreen(" in source("ui/VortXApp"))
        assertTrue("isTvPlayer = true" in source("ui/tv/TvApp").substringAfter("PlayerScreen("))
        assertTrue("PlaybackSettingsScreen(" in source("ui/tv/TvSettingsScreen"))
        assertTrue("PlaybackSettingsScreen(" in source("ui/VortXApp"))
        assertTrue("gamepad buttons must reach the focused player", "gamepad.key(native)" in screen)
        assertTrue("analogue triggers must reach the mounted player", "playerGamepadMotion?.invoke(event)" in source("MainActivity"))
        assertTrue("onDispose" in source("player/PlayerGamepadInput"))
        val engine = screen.substringAfter("val engine = builtEngine")
        assertTrue("rememberPlayerGamepadInput(" in engine.substringBefore("if (engine == null) {"))
        assertTrue("gamepad.bindPlayback(" in engine.substringAfter("if (engine == null) {"))
        assertTrue("MotionEvent.ACTION_CANCEL" in source("player/PlayerGamepadInput"))
        assertTrue("ControllerAction.TRACKS -> PlayerKeyboardShortcut.SUBTITLE_MENU" in source("player/PlayerKeyboardShortcut"))
        val tracks = chrome.substringAfter("ControlSheet.SUBTITLE -> ControlSelectionSheet(")
            .substringBefore("ControlSheet.SECOND_SUBTITLE ->")
        assertTrue("openSheet = ControlSheet.AUDIO" in tracks)
        assertTrue(tracks.indexOf("R.string.pad_audio") in
            tracks.indexOf("onSelectSubtitle(null)") until tracks.indexOf("state.subtitleTracks.forEach"))
        assertTrue("KEYCODE_BUTTON_A" in screen && "KEYCODE_BUTTON_B" in screen)
        assertTrue("return super.dispatchGenericMotionEvent(event)" in source("MainActivity"))
        assertTrue("onDismiss = { openSheet = ControlSheet.PLAYER_SETTINGS }" in
            chrome.substringAfter("ControlSheet.GAMEPAD_SHORTCUTS ->").substringBefore("ControlSheet.KEYBOARD_SHORTCUTS ->"))
        assertTrue("ControllerShoulder.resolve(" in source("player/PlayerGamepadInput"))
        assertTrue("ControllerAction.SOURCES ->" in screen && "controlSheet.value = ControlSheet.SOURCES" in screen)
        assertTrue("performKeyboardShortcut(shortcut," in screen)
        assertTrue("ControlSheet.GAMEPAD_SHORTCUTS ->" in chrome && "gamepadHints" in chrome)
        assertTrue("PlayerInputSettings.setControllerEnabled(" in settings)
        assertTrue("PlayerInputSettings.setSteps(" in settings)
        assertTrue("userEdgeSeek(forward)" in screen.substringAfter("onDoubleTap = { offset ->"))
        assertTrue("userEdgeSeek(forward)" in screen.substringAfter("HIDDEN-CHROME D-PAD NUDGE"))
        assertTrue("backStepMs" in chrome && "backStepMs" in source("player/PlayerGestures"))
    }
}
