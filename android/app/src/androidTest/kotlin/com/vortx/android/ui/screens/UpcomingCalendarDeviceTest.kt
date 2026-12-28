package com.vortx.android.ui.screens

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
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.home.ReleaseProvider
import com.vortx.android.home.releaseEvents
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.UpcomingCalendarPanel
import com.vortx.android.ui.theme.VortXTheme
import java.time.Instant
import java.time.ZoneId
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class UpcomingCalendarDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val now = Instant.parse("2026-05-05T14:00:00Z")
    private val zone = ZoneId.of("UTC")
    private lateinit var input: InputModeManager
    private var opened: String? = null
    private var active = true

    private fun show(tv: Boolean) {
        val events = listOf("05", "15").flatMap { day ->
            val seed = MetaItem("tt10000$day", MediaType.MOVIE, "Film $day")
            val meta = JSONObject().put("type", "movie").put("id", seed.id)
                .put("released", "2026-05-$day").put("releaseRegion", if (day == "05") "US" else "GB")
            releaseEvents(seed, meta, ReleaseProvider(day, "Studio $day"), now, zone)
        }
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                UpcomingCalendarPanel(tv, events, now, zone, onBack = {}, onOpen = { opened = it.item.id },
                    current = { active })
            }
        }
        if (tv) compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
    }

    private fun choose(tag: String, remote: Boolean = false) {
        compose.onNodeWithTag("calendar-list").performScrollToNode(hasTestTag(tag))
        val node = compose.onNodeWithTag(tag).performScrollTo()
        if (remote) {
            node.performSemanticsAction(SemanticsActions.RequestFocus)
            compose.waitForIdle()
            node.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        } else node.performClick()
        compose.waitForIdle()
    }

    @Test fun touchMonthAndRegionOnlyShowTheirAdmittedReleases() {
        show(false)
        choose("calendar-month")
        choose("calendar-region-GB")
        choose("calendar-title-0")
        compose.runOnIdle { assertEquals("tt1000015", opened) }
        compose.onNodeWithText("Film 05").assertDoesNotExist()
    }

    @Test fun dpadNavigationRetiresStaleSelections() {
        show(true)
        choose("calendar-next", true)
        choose("calendar-title-0", true)
        compose.runOnIdle {
            assertEquals("tt1000015", opened)
            active = false
            opened = null
        }
        choose("calendar-title-0", true)
        compose.runOnIdle { assertNull(opened) }
    }
}
