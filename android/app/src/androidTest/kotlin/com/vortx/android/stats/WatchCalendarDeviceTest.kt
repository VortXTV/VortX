package com.vortx.android.stats

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.ui.theme.VortXTheme
import java.time.Instant
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class WatchCalendarDeviceTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var input: InputModeManager

    private fun show(tv: Boolean) {
        val calendar = WatchCalendar(listOf(
            WatchRecord("series", "series", "North Shore", null, 0.0, 0,
                Instant.parse("2024-02-29T21:00:00Z"), "series:2:4", false),
            WatchRecord("film", "movie", "River Glass", null, 0.0, 0,
                Instant.parse("2024-02-28T23:59:59Z"), "film", true),
        ))
        val stats = WatchStats.compute(calendar.records, emptyMap(), "", 8, 6)
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                Column(Modifier.fillMaxSize()) {
                    WatchStatsContent(calendar, stats, null, tv, {}, {})
                }
            }
        }
    }

    @Test fun touchCanSearchExactCoordinatesAndDrillIntoATitle() {
        show(false)
        compose.onNodeWithTag("stats-TITLES").performClick()
        compose.onNodeWithTag("stats-search").performTextReplacement("S02E04")
        compose.waitUntil(5000) { compose.onAllNodesWithText("North Shore").fetchSemanticsNodes().size == 1 }
        compose.onNodeWithText("River Glass").assertDoesNotExist()
        compose.onNodeWithText("North Shore").performClick()
        compose.onNodeWithTag("stats-TITLES").assertIsSelected()
        compose.onNodeWithTag("stats-search").assertExists()
    }

    @Test fun remoteSelectsADayWithoutLosingKeyFocus() {
        show(true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        val tab = compose.onNodeWithTag("stats-CALENDAR")
        tab.performSemanticsAction(SemanticsActions.RequestFocus)
        tab.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        tab.assertIsSelected()
        val day = compose.onNodeWithTag("stats-day-28")
        day.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        day.assertIsFocused().performKeyInput { pressKey(Key.DirectionRight); pressKey(Key.DirectionLeft); pressKey(Key.Enter) }
        day.assertIsFocused().assertIsSelected()
    }
}
