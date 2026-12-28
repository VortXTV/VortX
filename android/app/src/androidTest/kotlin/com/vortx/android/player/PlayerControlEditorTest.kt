package com.vortx.android.player

import android.content.Context
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.ui.theme.VortXTheme
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class PlayerControlEditorTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val file = "test_player_controls_" + UUID.randomUUID()
    private val preferences = context.getSharedPreferences(file, Context.MODE_PRIVATE)
    private val viewer = CaptionViewer("fixture", 1, Any(), Any())
    private fun readStore() = PlayerControlStore(preferences, viewer) { viewer }
    private val store = readStore()
    private val sheet = PlayerSheetState()
    private lateinit var input: InputModeManager
    private var rate = 1f
    private val chapters = mutableStateOf(emptyList<PlayerChapter>())

    @After fun clean() { context.deleteSharedPreferences(file) }

    private fun mount(tv: Boolean = false, controls: PlayerControlStore = store, replay: PlayerReplay? = null) {
        val owner = Any()
        val style = SubtitleStyle.defaults()
        val captions = CaptionSettings(style, CaptionLooks(), null, { null }, { CaptionLooks() }, { style },
            { fail("Unexpected caption write") }, { false })
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                PlayerChrome(
                    playable = Playable("local", "Sample"), scrubOwner = owner, state = PlayerState(durationMs = 90_000L),
                    beginExternalHandoff = { null }, emberAccent = Color.Yellow, speed = 1f, scaleMode = VideoScaleMode.FIT,
                    chapters = chapters.value, subtitleStyle = style, captionSettings = captions, onChangeSubtitleStyle = {},
                    audioDelayAvailable = false, soundFacts = SoundPanelFacts(), audioDelaySeconds = 0.0,
                    audioOutputModeAvailable = false, audioOutputMode = AudioOutputMode.AUTO, onAdjustAudioDelay = {},
                    onSelectAudioOutputMode = {}, onBack = { fail("Unexpected exit") }, onTogglePause = { fail("Pause") },
                    onSeek = { fail("Seek") }, onSeekBy = { fail("Seek") }, onSelectAudio = {}, onSelectSubtitle = {},
                    onSetSpeed = { rate = it }, onSelectScaleMode = {}, onErrorRetry = {}, controlSheet = sheet,
                    isTvPlayer = tv, controlStore = controls, replay = replay, modifier = Modifier.fillMaxSize(),
                )
            }
        }
        compose.waitForIdle()
    }

    private fun icon(id: Int, vararg values: String) =
        compose.onNodeWithContentDescription(context.getString(id, *values))
    private fun option(id: Int) = compose.onNodeWithText(context.getString(id)).performScrollTo()
    private fun openEditor() {
        icon(R.string.player_controls_more).performClick()
        option(R.string.player_controls_edit).performClick()
        compose.onNode(isDialog()).assertExists()
    }

    @Test fun phoneEditsReachRealToolbarAndSpeedPickerAndResetRecoversAllDefaults() {
        mount()
        openEditor()
        val speed = context.getString(R.string.player_controls_speed)
        val subs = context.getString(R.string.player_controls_subtitles)
        icon(R.string.player_controls_replace, speed, subs).performScrollTo().assertHeightIsAtLeast(48.dp).performClick()
        icon(R.string.player_controls_earlier, speed).performScrollTo().performClick()
        compose.onNodeWithText(context.getString(R.string.player_controls_done)).performClick()
        assertEquals(listOf(PlayerShortcut.SOURCES, PlayerShortcut.SPEED, PlayerShortcut.AUDIO),
            readStore().layout.value.pinned)
        icon(R.string.player_controls_subtitles).assertDoesNotExist()
        val speedButton = icon(R.string.player_controls_speed).assertIsDisplayed()
        assertTrue(speedButton.getUnclippedBoundsInRoot().left <
            icon(R.string.player_controls_audio).getUnclippedBoundsInRoot().left)
        speedButton.performClick()
        compose.runOnIdle { assertEquals(ControlSheet.SPEED, sheet.value) }
        compose.onNodeWithText("%.1fx".format(1.5f)).performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1.5f, rate, 0f) }
        icon(R.string.player_controls_more).performClick()
        option(R.string.player_controls_subtitles).performClick()
        compose.runOnIdle {
            assertEquals(ControlSheet.SUBTITLE, sheet.value)
            sheet.value = ControlSheet.NONE
        }
        openEditor()
        compose.onNodeWithText(context.getString(R.string.player_controls_reset)).performClick()
        compose.onNodeWithText(context.getString(R.string.player_controls_done)).performClick()
        icon(R.string.player_controls_subtitles).assertIsDisplayed()
        assertEquals(PlayerControlLayout.Default, readStore().layout.value)
    }

    @Test fun tvCanNavigateAnEmptyToolbarAndReturnToMoreWithoutTouch() {
        store.save(PlayerControlLayout.decode("v1:"))
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        icon(R.string.player_close_back).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
        compose.onRoot().performKeyInput { pressKey(Key.DirectionRight) }
        icon(R.string.player_controls_more).assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_controls_edit).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        val dialog = compose.onNode(isDialog())
        compose.onNode(isFocused() and hasAnyAncestor(isDialog())).assertIsDisplayed()
        dialog.performKeyInput { pressKey(Key.Escape) }
        option(R.string.player_controls_edit).assertIsFocused()
        compose.runOnIdle { assertEquals(ControlSheet.MORE, sheet.value) }
        compose.onRoot().performKeyInput { pressKey(Key.Escape) }
        icon(R.string.player_controls_more).assertIsFocused()
        compose.runOnIdle { assertEquals(ControlSheet.NONE, sheet.value) }
    }

    @Test fun remoteReturnsThroughSettingsOnePageAtATimeAndRefocusesTheOpeningRow() {
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        icon(R.string.player_controls_more).performClick()
        option(R.string.player_controls_settings).performClick()
        option(R.string.player_sleep_timer).performClick()
        compose.onRoot().performKeyInput { pressKey(Key.Escape) }
        option(R.string.player_sleep_timer).assertIsFocused()
        compose.onRoot().performKeyInput { pressKey(Key.ButtonB) }
        option(R.string.player_controls_settings).assertIsFocused()
        compose.onRoot().performKeyInput { pressKey(Key.Menu) }
        icon(R.string.player_controls_more).assertIsFocused()
        compose.runOnIdle { assertEquals(ControlSheet.NONE, sheet.value) }
    }

    @Test fun phoneBackArrowStepsToTracksAndDirectBackReturnsToThePlayer() {
        mount()
        icon(R.string.player_controls_audio).performClick()
        compose.onNodeWithText("Audio Settings").performScrollTo().performClick()
        compose.runOnIdle {
            assertEquals(ControlSheet.AUDIO_SETTINGS, sheet.value)
            assertEquals(ControlSheet.AUDIO, sheet.page.parent?.sheet)
        }
        val arrow = compose.onNode(hasContentDescription(context.getString(R.string.player_close_back)) and
            hasAnySibling(hasText("Audio Settings")))
        arrow.assertIsDisplayed().assertHasClickAction().performTouchInput { click() }
        compose.runOnIdle {
            assertEquals(ControlSheet.AUDIO, sheet.value)
            assertEquals(ControlSheet.AUDIO_SETTINGS, sheet.page.restore)
        }
        compose.onNodeWithText("Audio Settings").performScrollTo().performClick()
        compose.waitForIdle()
        val remote = InstrumentationRegistry.getInstrumentation()
        remote.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        compose.runOnIdle { assertEquals(ControlSheet.AUDIO, sheet.value) }
        remote.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        compose.runOnIdle { assertEquals(ControlSheet.NONE, sheet.value) }
    }

    private fun replayMenu(actions: MutableList<ReplayAction>, rewind: Boolean? = null) = PlayerReplay(
        ReplayMenu(Any(), null, null, captionsOnMute = false, hasCaptions = true, backward = false, forward = false,
            enabled = { it != ReplayAction.END }, pick = actions::add, rewind = rewind),
        mutableStateOf(false), looping = false,
    )

    @Test fun replayOpensFromTouchMoreAndDoesNotAdvertiseUnavailableSteps() {
        val actions = mutableListOf<ReplayAction>()
        mount(replay = replayMenu(actions))
        icon(R.string.player_controls_more).performClick()
        option(R.string.player_replay_tools).performClick()
        option(R.string.player_replay_start).assertHeightIsAtLeast(48.dp)
        compose.onNodeWithText(context.getString(R.string.player_replay_next)).assertDoesNotExist()
        compose.onNodeWithText(context.getString(R.string.player_replay_previous)).assertDoesNotExist()
        compose.onNodeWithText(context.getString(R.string.player_replay_rewind)).assertDoesNotExist()
        option(R.string.player_replay_mute).performClick()
        option(R.string.player_replay_start).performClick()
        compose.runOnIdle {
            assertEquals(listOf(ReplayAction.MUTE, ReplayAction.START), actions)
            assertEquals(ControlSheet.NONE, sheet.value)
        }
    }

    @Test fun rewindOptInIsAnIndependentTouchSwitchAndKeepsTheToolsOpen() {
        val actions = mutableListOf<ReplayAction>()
        mount(replay = replayMenu(actions, rewind = false))
        icon(R.string.player_controls_more).performClick()
        option(R.string.player_replay_tools).performClick()
        option(R.string.player_replay_rewind).assertHeightIsAtLeast(48.dp).assertIsOff().performClick()
        compose.runOnIdle {
            assertEquals(listOf(ReplayAction.REWIND), actions)
            assertEquals(ControlSheet.REPLAY, sheet.value)
        }
    }

    @Test fun remoteCanReachTheRewindSwitchAndChangeItWithoutSeeking() {
        val actions = mutableListOf<ReplayAction>()
        mount(tv = true, replay = replayMenu(actions, rewind = true))
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        icon(R.string.player_controls_more).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_replay_tools).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_replay_rewind).assertIsOn()
            .performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_replay_rewind).assertIsFocused()
        compose.runOnIdle {
            assertEquals(listOf(ReplayAction.REWIND), actions)
            assertEquals(ControlSheet.REPLAY, sheet.value)
        }
    }

    @Test fun remoteSelectOpensReplayAndReturnsFocusToMoreAfterSeeking() {
        val actions = mutableListOf<ReplayAction>()
        mount(tv = true, replay = replayMenu(actions))
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        icon(R.string.player_controls_more).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_replay_tools).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.player_replay_subtitles).assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        icon(R.string.player_controls_more).assertIsFocused()
        compose.runOnIdle { assertEquals(listOf(ReplayAction.SUBTITLES), actions) }
    }

    @Test fun retiringAFocusedChapterButtonRestoresMore() {
        chapters.value = listOf(PlayerChapter("Opening", 0))
        store.save(PlayerControlLayout.decode("v1:chapters"))
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        icon(R.string.player_chapters_action_description)
            .performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
            .assertIsFocused()
        compose.runOnIdle { chapters.value = emptyList() }
        icon(R.string.player_controls_more).assertIsFocused()
    }

    @Test fun blockedViewerGetsStockControlsWithoutAnEditor() {
        store.save(PlayerControlLayout.decode("v1:speed"))
        mount(controls = PlayerControlStore(preferences, null) { null })
        icon(R.string.player_controls_subtitles).assertIsDisplayed()
        icon(R.string.player_controls_speed).assertDoesNotExist()
        icon(R.string.player_controls_more).performClick()
        compose.onNodeWithText(context.getString(R.string.player_controls_edit)).assertDoesNotExist()
        option(R.string.player_controls_speed).performClick()
        compose.runOnIdle { assertEquals(ControlSheet.SPEED, sheet.value) }
    }

    @Test fun noPinnedOrSecondaryControlCanBypassUnavailableActions() {
        store.save(PlayerControlLayout.decode("v1:quality,episodes,chapters"))
        mount()
        for (id in listOf(R.string.player_quality_action_description, R.string.player_episodes,
            R.string.player_chapters_action_description)) icon(id).assertDoesNotExist()
        icon(R.string.player_controls_more).performClick()
        for (id in listOf(R.string.player_quality, R.string.player_episodes, R.string.player_chapters,
            R.string.player_controls_share)) compose.onNodeWithText(context.getString(id)).assertDoesNotExist()
        option(R.string.player_controls_edit).assertIsDisplayed()
    }
}
