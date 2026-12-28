package com.vortx.android.ui.screens

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.diagnostics.HealthReading
import com.vortx.android.diagnostics.HealthService
import com.vortx.android.diagnostics.HealthStatus
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ServiceHealthScreenTest {
    @get:Rule val compose = createComposeRule()
    private val rows = mutableStateOf(HealthService.entries.associateWith {
        if (it == HealthService.TRAKT) HealthReading(HealthStatus.REACHABLE, 0, 173L)
        else HealthReading(HealthStatus.UNKNOWN)
    })
    private var cleared = 0
    private lateinit var inputMode: InputModeManager

    private fun open(tv: Boolean) {
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                ServiceHealthContent(rows.value, offline = true, tv = tv, onBack = {}, onClear = {
                    cleared++
                    rows.value = rows.value.mapValues { HealthReading(HealthStatus.UNKNOWN) }
                })
            }
        }
    }

    @Test fun clearOnTouchAndRetireAnOpenView() {
        open(false)
        compose.onNodeWithText("173", substring = true).performScrollTo()
        compose.onNodeWithTag("service-health-clear").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1, cleared) }
        compose.onNodeWithText("173", substring = true).assertDoesNotExist()
        compose.runOnIdle { rows.value = emptyMap() }
        compose.onNodeWithTag("service-health-clear").assertDoesNotExist()
        compose.onNodeWithText("Trakt").assertDoesNotExist()
    }

    @Test fun remoteCanReadRowsAndClearWithEnter() {
        open(true)
        compose.runOnIdle { inputMode.requestInputMode(InputMode.Keyboard) }
        val first = compose.onNodeWithTag("service-health-ADDONS")
        first.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        first.assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        compose.onNodeWithTag("service-health-TRAKT").assertIsFocused()
        val clear = compose.onNodeWithTag("service-health-clear")
        clear.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        clear.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.runOnIdle { assertEquals(1, cleared) }
        compose.onNodeWithText("173", substring = true).assertDoesNotExist()
    }
}
