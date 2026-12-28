package com.vortx.android.ui.settings

import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusRequester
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
import com.vortx.android.ui.settings.SettingsSlot.*
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SettingsOrderEditorTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private var saved: String? = null
    private lateinit var input: InputModeManager
    private val menu = SettingsMenu<String>().apply {
        section(PROFILES, "Personal", body = "profile row")
        section(PLAYBACK, "Player", body = "playback row")
        section(SOURCES, "Providers", body = "source row")
    }

    private fun mount(tv: Boolean) {
        val state = SettingsOrderState(tv, SettingsOrderSession({ true }, { saved }, { saved = it }))
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false, oled = tv) {
                Column {
                    SettingsOrderControls(state, menu) { label, _, focus, open ->
                        Button(onClick = open, modifier = Modifier.focusRequester(focus)) { Text(label) }
                    }
                    menu.visible(state.layout, state.showAll).forEach { Text(it.body) }
                }
            }
        }
    }

    private fun action(id: Int) = compose.onNodeWithText(context.getString(id))
    private fun icon(id: Int, name: String) = compose.onNodeWithContentDescription(context.getString(id, name))

    @Test fun touchEditsApplyTogetherAndShowAllLeavesTheSavedOrderAlone() {
        mount(tv = false)
        action(R.string.settings_order_edit).performClick()
        icon(R.string.settings_order_hide, "Personal").assertDoesNotExist()
        icon(R.string.settings_order_pin, "Providers").performScrollTo().assertHeightIsAtLeast(48.dp).performClick()
        icon(R.string.settings_order_hide, "Player").performScrollTo().performClick()
        compose.runOnIdle { assertNull(saved) }
        action(R.string.settings_order_apply).performClick()
        compose.onNodeWithText("playback row").assertDoesNotExist()
        val hidden = SettingsOrder.Default.pin(SOURCES).hide(PLAYBACK)
        compose.runOnIdle { assertEquals(hidden, SettingsOrder.decode(saved)) }
        action(R.string.settings_order_all).performClick()
        compose.onNodeWithText("playback row").assertExists()
        compose.runOnIdle { assertEquals(hidden, SettingsOrder.decode(saved)) }
        action(R.string.settings_order_edit).performClick()
        action(R.string.settings_order_reset).performClick()
        action(R.string.settings_order_apply).performClick()
        compose.runOnIdle { assertNull(saved) }
        action(R.string.settings_order_all).assertDoesNotExist()
    }

    @Test fun repeatingRemoteMovesKeepsTheSameArrowVisibleAndFocusedOnALongList() {
        SettingsSlot.entries.filterNot { it in menu.ids }.forEach {
            menu.section(it, it.id, body = it.id)
        }
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        action(R.string.settings_order_edit).performClick()
        val down = icon(R.string.settings_order_down, "Player")
        down.performScrollTo().requestFocus()
        repeat(16) {
            down.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
            down.assertIsDisplayed().assertIsFocused()
        }
        val up = icon(R.string.settings_order_up, "Player")
        up.requestFocus()
        repeat(16) {
            up.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
            up.assertIsDisplayed().assertIsFocused()
        }
    }

    @Test fun remoteReordersThenCancelsWithoutWritingAndReturnsToTheInvokingControl() {
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        action(R.string.settings_order_edit).performClick()
        icon(R.string.settings_order_pin, "Personal").assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        icon(R.string.settings_order_unpin, "Personal").assertIsFocused()
        icon(R.string.settings_order_up, "Providers").performScrollTo().requestFocus()
            .performKeyInput { pressKey(Key.Enter) }
        icon(R.string.settings_order_pin, "Providers").assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        action(R.string.settings_order_edit).assertIsFocused()
        compose.runOnIdle { assertNull(saved) }
    }
}
