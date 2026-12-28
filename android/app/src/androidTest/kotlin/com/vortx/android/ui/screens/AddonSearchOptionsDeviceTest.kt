package com.vortx.android.ui.screens

import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.engine.AddonSearchChoice
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class AddonSearchOptionsDeviceTest {
    @get:Rule val compose = createComposeRule()
    private var saved: AddonSearchChoice? = null

    private fun show(tv: Boolean, supported: AddonSearchChoice) {
        compose.setContent {
            VortXTheme {
                AddonSearchOptionsDialog(tv, supported, AddonSearchChoice(), saving = false,
                    cancel = {}, save = { saved = it })
            }
        }
    }

    @Test fun touchChangesOnlyTheChosenTypeOnSave() {
        show(false, AddonSearchChoice())
        compose.onNodeWithTag("search-movies").performScrollTo().assertIsOn().performClick().assertIsOff()
        compose.onNodeWithTag("search-series").assertIsOn()
        compose.runOnIdle { assertNull(saved) }
        compose.onNodeWithTag("search-save").performClick()
        compose.runOnIdle { assertEquals(AddonSearchChoice(false, true), saved) }
    }

    @Test fun remoteCanTurnOffTheOnlySupportedType() {
        show(true, AddonSearchChoice(false, true))
        compose.onNodeWithTag("search-movies").assertDoesNotExist()
        for (tag in listOf("search-series", "search-save")) {
            val action = compose.onNodeWithTag(tag)
            action.performSemanticsAction(SemanticsActions.RequestFocus)
            action.performKeyInput { pressKey(Key.DirectionCenter) }
        }
        compose.runOnIdle { assertEquals(AddonSearchChoice(true, false), saved) }
    }
}
