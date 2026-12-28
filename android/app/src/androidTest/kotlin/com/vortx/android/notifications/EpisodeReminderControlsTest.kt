package com.vortx.android.notifications

import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.hasTestTag
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.screens.EpisodeReminderPanel
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import com.vortx.android.RemoteInputRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class EpisodeReminderControlsTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private var saved: EpisodeReminderSettings? = null
    private var closed = false

    private fun show(tv: Boolean) {
        if (tv) remote.enable()
        compose.setContent {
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
            val target = if (tag == "reminders-save") compose.onNodeWithTag(tag) else item(tag)
            remote.select(target)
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
