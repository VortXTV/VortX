package com.vortx.android.ui.library

import androidx.compose.foundation.layout.Column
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
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.FinishTime
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.randompick.RandomLibraryPickHeader
import com.vortx.android.ui.randompick.RandomLibraryPickState
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class FinishWithinControlsTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var inputs: InputModeManager
    private val rows = listOf("unknown", "short", "long").map { MetaItem(it, MediaType.MOVIE, it) }
    private val times = mapOf((MediaType.MOVIE to "short") to FinishTime(1_800_000),
        (MediaType.MOVIE to "long") to FinishTime(3_600_001))
    private var shown = emptyList<MetaItem>()

    private fun launch(tv: Boolean) {
        compose.setContent {
            inputs = LocalInputModeManager.current
            VortXTheme {
                var choice by remember { mutableStateOf(FinishWithin.OFF) }
                val plan = choice.library(rows, times)
                shown = plan.items
                Column {
                    FinishWithinControls(choice, plan.matching, plan.unknown, tv, onSelect = { choice = it })
                    RandomLibraryPickHeader(RandomLibraryPickState(), onPick = {}, onOpen = {}, onPlay = {},
                        tv = tv, finishActive = choice != FinishWithin.OFF)
                }
            }
        }
        compose.onNodeWithTag("finish-0").assertIsSelected()
        compose.onNodeWithTag("finish-random-paused").assertDoesNotExist()
    }

    @Test fun touchFiltersAndRestoresTheUnmodifiedList() {
        launch(false)
        for (m in listOf(30, 60, 120, 0)) {
            compose.onNodeWithTag("finish-$m").performScrollTo().performClick().assertIsSelected()
            val paused = compose.onNodeWithTag("finish-random-paused")
            if (m == 0) paused.assertDoesNotExist() else paused.assertExists()
            compose.runOnIdle { assertEquals(if (m == 30 || m == 60) rows.take(2) else rows, shown) }
        }
    }

    @Test fun remoteKeepsFocusOnTheChosenLimitAndCanClearIt() {
        launch(true)
        compose.runOnIdle { assertTrue(inputs.requestInputMode(InputMode.Keyboard)) }
        val chip = compose.onNodeWithTag("finish-30")
        chip.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        chip.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        chip.assertIsSelected().assertIsFocused()
        compose.onNodeWithTag("finish-random-paused").assertExists()
        compose.runOnIdle { assertEquals(rows.take(2), shown) }
        chip.performKeyInput { pressKey(Key.DirectionLeft) }
        val off = compose.onNodeWithTag("finish-0")
        off.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        off.assertIsSelected()
        compose.onNodeWithTag("finish-random-paused").assertDoesNotExist()
        compose.runOnIdle { assertEquals(rows, shown) }
    }
}
