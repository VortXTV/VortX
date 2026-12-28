package com.vortx.android.ui.components

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.RemoteInputRule
import com.vortx.android.home.ContinueAction
import com.vortx.android.home.ContinueArt
import com.vortx.android.home.ContinueShelfOptions
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ContinueShelfControlsTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private lateinit var input: InputModeManager
    private var latest = ContinueShelfOptions()
    private var unknown = false

    private fun mount(tv: Boolean) {
        if (tv) remote.enable()
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                var choices by remember { mutableStateOf(latest) }
                var other by remember { mutableStateOf(false) }
                ContinueShelfControls(choices, tv, 1, 2, other,
                    { other = it; unknown = it }, { choices = it; latest = it })
            }
        }
    }

    @Test fun touchSeparatesUnknownAndConfiguresTheCard() {
        mount(false)
        for (m in listOf(30, 60, 120)) {
            compose.onNodeWithTag("cw-finish-$m").performScrollTo().performClick().assertIsSelected()
        }
        compose.onNodeWithTag("cw-unknown").performScrollTo().performClick().assertIsSelected()
        compose.runOnIdle { assertTrue(unknown) }
        compose.onNodeWithTag("cw-options").assertIsDisplayed().performClick()
        for (id in listOf("cw-art-POSTER", "cw-badge", "cw-labels", "cw-action-SOURCES")) {
            compose.onNodeWithTag(id).performScrollTo().performClick()
        }
        compose.runOnIdle {
            assertEquals(ContinueAction.SOURCES, latest.touch)
            assertEquals(ContinueAction.PLAY, latest.tv)
            assertEquals(ContinueArt.POSTER, latest.art)
            assertFalse(latest.labels)
            assertFalse(latest.badge)
        }
    }

    @Test fun remoteKeepsFocusOnTheLimitAndRestoresTheOptionsButton() {
        mount(true)
        compose.runOnIdle { assertEquals(InputMode.Keyboard, input.inputMode) }
        fun press(tag: String) {
            val chip = compose.onNodeWithTag(tag)
            chip.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
            chip.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        }
        press("cw-finish-30")
        compose.onNodeWithTag("cw-finish-30").assertIsSelected().assertIsFocused()
        press("cw-options")
        press("cw-action-DETAILS")
        compose.onNodeWithTag("cw-action-DETAILS").assertIsSelected().assertIsFocused()
        compose.runOnIdle { assertEquals(ContinueAction.DETAILS, latest.tv) }
        press("cw-done")
        compose.onNodeWithTag("cw-options").assertIsFocused()
    }
}
