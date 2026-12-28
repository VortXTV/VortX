package com.vortx.android.stats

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
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.iptv.LiveViewing
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Synthetic local data only. No account, guide or provider is created by these controls. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class LiveViewingDeviceTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var input: InputModeManager
    private val actions = mutableListOf<Boolean>()

    private fun show(tv: Boolean, enabled: Boolean, visible: Boolean) {
        compose.setContent {
            input = LocalInputModeManager.current
            var ledger by remember { mutableStateOf(if (enabled) LiveViewing.fresh() else LiveViewing.decode(null)) }
            VortXTheme(useProfileTheme = false) {
                LiveViewingPanel(tv, ledger, null, visible, false, false, {}) { keep ->
                    actions += keep
                    ledger = if (keep) LiveViewing.fresh() else LiveViewing.decode(null)
                }
            }
        }
    }

    private fun control(tag: String) = compose.onNodeWithTag("live-time-list").let {
        it.performScrollToNode(hasTestTag(tag))
        compose.onNodeWithTag(tag)
    }

    @Test fun touchEnablesAndCanCancelOrConfirmEachEraseWithoutOpeningAGuide() {
        show(tv = false, enabled = false, visible = true)
        control("live-time-enable").performClick()
        control("live-time-clear").performClick()
        compose.onNodeWithTag("live-time-cancel").performClick()
        compose.runOnIdle { assertEquals(listOf(true), actions) }
        control("live-time-clear").performClick()
        compose.onNodeWithTag("live-time-confirm").performClick()
        control("live-time-off").performClick()
        compose.onNodeWithTag("live-time-confirm").performClick()
        control("live-time-enable").assertExists()
        compose.runOnIdle { assertEquals(listOf(true, true, false), actions) }
    }

    @Test fun remoteStartsOnCancelAndCanStopTrackingEvenWhenLiveIsHidden() {
        show(tv = true, enabled = true, visible = false)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        val off = control("live-time-off")
        off.performSemanticsAction(SemanticsActions.RequestFocus)
        off.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithTag("live-time-cancel").assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        compose.onNodeWithTag("live-time-confirm").assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithTag("live-time-enable").assertDoesNotExist()
        compose.runOnIdle { assertEquals(listOf(false), actions) }
    }
}
