package com.vortx.android.player

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.RemoteInputRule
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class EpisodeEndDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val target = Episode("two", "Hidden title", 1, 2, "Hidden synopsis", "https://image.invalid/hidden")
    private val admitted = mutableStateOf(true)
    private val actions = mutableListOf<String>()
    private lateinit var input: InputModeManager
    private fun option(label: Int) = compose.onNodeWithText(context.getString(label))

    private fun mount(tv: Boolean = false, automatic: Boolean = false, credits: Boolean = false) {
        val options = EpisodeEndOptions(autoplay = automatic, compact = true, countdown = false)
        if (tv) remote.enable()
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                EpisodeEndPrompt(
                    preview = options.preview(target, protected = true), options = options, tv = tv,
                    current = { admitted.value }, onPlayNow = { actions += "play" },
                    onAutoAdvance = { actions += "automatic" }, onCancel = { actions += "cancel" },
                    onRetire = { actions += "retired" }, onChooseSource = { actions += "sources" },
                    onPauseCredits = if (credits) ({ actions += "pause" }) else null,
                    onKeepCredits = { actions += "keep" },
                )
            }
        }
    }

    @Test fun hiddenCountdownStillAnnouncesAutoplayAndSourceConfirmationCanBeCancelled() {
        mount(automatic = true)
        option(R.string.episode_end_autoplay_pending).assertExists()
        for (spoiler in listOf(target.title, requireNotNull(target.overview), requireNotNull(target.thumbnail))) {
            compose.onNodeWithText(spoiler, substring = true, useUnmergedTree = true).assertDoesNotExist()
            compose.onNodeWithContentDescription(spoiler, substring = true, useUnmergedTree = true).assertDoesNotExist()
        }
        option(R.string.episode_end_choose_source).performScrollTo().performClick()
        compose.onNodeWithText(context.getString(R.string.episode_end_confirm_source, 1, 2)).assertExists()
        option(R.string.episode_end_return).performClick()
        option(R.string.episode_end_paused).assertExists()
        option(R.string.episode_end_cancel).performScrollTo().performClick()
        compose.runOnIdle { assertEquals(listOf("cancel"), actions) }
    }

    @Test fun sourceSelectionWorksWithAutoplayOffAndNeedsAnExplicitConfirmation() {
        mount()
        option(R.string.episode_end_autoplay_off).assertExists()
        option(R.string.episode_end_choose_source).performScrollTo().performClick()
        compose.runOnIdle { assertTrue(actions.isEmpty()) }
        option(R.string.episode_end_open_sources).performClick()
        compose.runOnIdle { assertEquals(listOf("sources"), actions) }
    }

    @Test fun tvStartsOnWatchCreditsAndEscapeKeepsTheCurrentFile() {
        mount(tv = true, credits = true)
        compose.runOnIdle { assertEquals(InputMode.Keyboard, input.inputMode) }
        option(R.string.episode_end_watch_credits).assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        compose.runOnIdle { assertEquals(listOf("keep", "cancel"), actions) }
    }

    @Test fun retiringADestinationDuringConfirmationRemovesEveryAction() {
        mount()
        option(R.string.episode_end_choose_source).performScrollTo().performClick()
        compose.runOnIdle { admitted.value = false }
        option(R.string.episode_end_open_sources).assertDoesNotExist()
        compose.runOnIdle { assertTrue(actions.none { it != "retired" }) }
    }
}
