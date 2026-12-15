package com.vortx.android.player

import android.app.Activity
import android.view.WindowManager
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PlayerLevelControlsTest {
    @get:Rule val compose = createComposeRule()

    @Test fun phoneSlidersExposeIndependentProgressAndResetOnlyTheWindow() {
        var volume by mutableStateOf(40.0)
        lateinit var activity: Activity
        compose.setContent {
            activity = requireNotNull(LocalContext.current.findActivity())
            Column {
                PlayerLevelControls(volume, false, Color.Red, false, { volume = it }, {}, remember { FocusRequester() })
            }
        }
        val sound = compose.onNodeWithContentDescription("Player volume")
        val light = compose.onNodeWithContentDescription("Screen brightness")
        light.assertHeightIsAtLeast(48.dp).performSemanticsAction(SemanticsActions.SetProgress) { it(0.5f) }
        light.performSemanticsAction(SemanticsActions.SetProgress) { it(0f) }
        light.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "1%"))
        compose.runOnIdle {
            assertEquals(0.01f, activity.window.attributes.screenBrightness, 0f)
            assertEquals(40.0, volume, 0.001)
        }
        sound.assertHeightIsAtLeast(48.dp).performSemanticsAction(SemanticsActions.SetProgress) { it(0.75f) }
        sound.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "75%"))
        compose.runOnIdle {
            assertEquals(75.0, volume, 0.001)
            assertEquals(0.01f, activity.window.attributes.screenBrightness, 0f)
        }
        compose.onNodeWithText("Use device brightness").performClick()
        compose.runOnIdle {
            assertEquals(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE, activity.window.attributes.screenBrightness, 0f)
            assertEquals(75.0, volume, 0.001)
        }
    }

    @Test fun tvKeepsItsVolumeControlWithoutBrightnessActions() {
        compose.setContent {
            Column {
                PlayerLevelControls(61.0, true, Color.Red, true, {}, {}, remember { FocusRequester() })
            }
        }
        compose.onNodeWithContentDescription("Player volume")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Muted, 61%"))
        compose.onNodeWithContentDescription("Screen brightness").assertDoesNotExist()
        compose.onNodeWithText("Use device brightness").assertDoesNotExist()
    }
}
