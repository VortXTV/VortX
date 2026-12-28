package com.vortx.android.notifications

import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.screens.EpisodeReminderPanel
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class EpisodeReminderControlsTest {
    @get:Rule val compose = createComposeRule()
    private var saved: EpisodeReminderSettings? = null
    private var closed = false
    private lateinit var inputMode: InputModeManager

    private fun show(tv: Boolean) {
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme {
                EpisodeReminderPanel(tv, "Test viewer", EpisodeReminderSettings(),
                    listOf(MetaItem("tt1", MediaType.SERIES, "Example")),
                    save = { saved = it; true }, close = { closed = true })
            }
        }
    }

    private fun item(tag: String) = compose.onNodeWithTag("reminders-list")
        .performScrollToNode(hasTestTag(tag)).let { compose.onNodeWithTag(tag) }

    @Test fun cancellingPhoneDraftDoesNotMuteTheSeries() {
        show(false)
        item("reminders-series-0").performClick().assertIsOff()
        compose.onNodeWithTag("reminders-cancel").performClick()
        compose.runOnIdle { assertTrue(closed); assertNull(saved) }
    }

    @Test fun remoteEditsLimitQuietWindowAndSeriesTogether() {
        show(true)
        fun enter(tag: String) {
            compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
            val target = if (tag == "reminders-save") compose.onNodeWithTag(tag) else item(tag)
            target.performSemanticsAction(SemanticsActions.RequestFocus)
            target.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
            compose.waitForIdle()
        }
        enter("reminders-limit-3")
        enter("reminders-quiet")
        enter("reminders-start-next")
        enter("reminders-series-0")
        assertNull(saved)
        enter("reminders-save")
        compose.runOnIdle {
            assertTrue(closed)
            assertEquals(EpisodeReminderSettings(limit = 3, quiet = true, start = 23).withSeries("tt1", false), saved)
        }
    }
}
