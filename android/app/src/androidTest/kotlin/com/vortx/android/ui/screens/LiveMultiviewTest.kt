package com.vortx.android.ui.screens

import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.RemoteInputRule
import com.vortx.android.iptv.LiveBackupChoice
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.MultiviewSession
import com.vortx.android.iptv.WallStation
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.MultiviewPanel
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class LiveMultiviewTest {
    @get:Rule val remote = RemoteInputRule()
    @get:Rule val compose = createComposeRule()
    private val rows = listOf(Catalog("https://tv.example.invalid/manifest.json|tv|one", "Coast",
        listOf("West", "East").map { MetaItem(it, MediaType.TV, it) }, type = "tv"))
    private val choices = LiveStationBoard(rows).rows.single().items.mapIndexed { index, listing ->
        WallStation(LiveBackupChoice(listing, 1, index + 1, "Coast"), "provider", 4)
    }
    private val wall = MultiviewSession(4) { true }
    private lateinit var mode: InputModeManager
    private var starts = 0
    private fun mount(tv: Boolean) {
        compose.setContent {
            mode = LocalInputModeManager.current
            VortXTheme {
                MultiviewPanel(wall, choices, tv, start = { starts++ }, close = { wall.close() })
            }
        }
        compose.waitForIdle()
    }

    @Test fun touchChoosesPlaysResizesAndRemovesWithoutStartingANeighbour() {
        mount(false)
        compose.onNodeWithText("4 panes").performScrollTo().performClick()
        compose.onNodeWithText("Choose channel 1").performClick()
        compose.runOnIdle { assertEquals(0, starts) }
        compose.onNodeWithText("West").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1, starts) }
        compose.onNodeWithText("Resize").performScrollTo().performClick()
        compose.onNodeWithText("Remove").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1, starts); assertTrue(wall.state.value.panes.all { it == null }) }
    }

    @Test fun increasingTheLimitNeedsConfirmationAndDoesNotFillTheGrid() {
        mount(false)
        compose.onNodeWithText("Streams 0/1").performScrollTo().performClick()
        compose.onNodeWithText("2").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1, wall.state.value.limit) }
        compose.onNodeWithText("Confirm limit of 2").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(2, wall.state.value.limit); assertEquals(0, starts) }
        compose.onNodeWithText("Choose channel 1").performClick()
        compose.onNodeWithText("West").performScrollTo().performClick()
        compose.onNodeWithText("Fullscreen").performScrollTo().performClick()
        remote.enable()
        compose.runOnIdle { assertEquals(InputMode.Keyboard, mode.inputMode) }
        val pane = compose.onNodeWithText("West")
        pane.performSemanticsAction(SemanticsActions.RequestFocus)
        pane.assertIsFocused().performKeyInput { pressKey(Key.Escape) }
        compose.runOnIdle { assertFalse(wall.state.value.fullscreen); assertEquals(1, starts) }
    }

    @Test fun remoteFocusDoesNotTuneAndBackClosesThePickerBeforeTheWall() {
        mount(true)
        remote.enable()
        compose.runOnIdle { assertEquals(InputMode.Keyboard, mode.inputMode) }
        val first = compose.onNodeWithText("Choose channel 1")
        remote.select(first)
        val east = compose.onNodeWithText("East").performScrollTo()
        east.performSemanticsAction(SemanticsActions.RequestFocus)
        east.assertIsFocused()
        compose.runOnIdle { assertEquals(0, starts) }
        east.performKeyInput { pressKey(Key.Back) }
        compose.onNodeWithText("Choose channel 1").assertExists()
        compose.runOnIdle { assertEquals(0, starts) }
    }
}
