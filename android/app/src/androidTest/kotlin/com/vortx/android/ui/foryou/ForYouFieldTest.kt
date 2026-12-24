package com.vortx.android.ui.foryou

import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ForYouFieldTest {
    @get:Rule val compose = createComposeRule()

    @Test fun remoteCanCrossPeopleSearchInBothDirectionsWithoutClearingText() {
        lateinit var inputMode: InputModeManager
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme {
                Column {
                    Button(onClick = {}) { Text("Previous") }
                    ForYouPeoplePicker(emptyList(), {}, { _, _, _, _ -> }, tv = true)
                    Button(onClick = {}) { Text("Next") }
                }
            }
        }
        val before = compose.onNodeWithText("Previous")
        val field = compose.onNode(hasSetTextAction())
        val after = compose.onNodeWithText("Next")
        compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
        before.performSemanticsAction(SemanticsActions.RequestFocus)
        before.assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        // A single letter is enough to check retention without triggering a provider lookup.
        field.assertIsFocused().performTextInput("A")
        field.performKeyInput { pressKey(Key.DirectionDown) }
        after.assertIsFocused().performKeyInput { pressKey(Key.DirectionUp) }
        field.assertIsFocused().assertTextContains("A").performKeyInput { pressKey(Key.DirectionUp) }
        before.assertIsFocused()
    }
}
