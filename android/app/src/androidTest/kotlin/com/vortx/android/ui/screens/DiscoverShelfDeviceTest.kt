package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverShortcut
import com.vortx.android.model.DiscoverStatus
import com.vortx.android.model.MediaType
import com.vortx.android.ui.components.DiscoverFilterDraft
import com.vortx.android.ui.components.DiscoverReviewList
import com.vortx.android.ui.components.DiscoverShelfActions
import com.vortx.android.ui.components.DiscoverTasteFields
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class DiscoverShelfDeviceTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var input: InputModeManager

    @Test fun narrowShortcutLeavesAnEditableDraft() {
        val draft = DiscoverFilterDraft(DiscoverQuery())
        compose.setContent {
            VortXTheme {
                Column(Modifier.width(320.dp).verticalScroll(rememberScrollState())) {
                    DiscoverTasteFields(draft, false)
                }
            }
        }
        compose.onNodeWithTag("discover-shortcut-FINISHED").performScrollTo().performClick()
        compose.runOnIdle {
            assertEquals(DiscoverStatus.ENDED, draft.status)
            assertEquals(MediaType.SERIES, draft.taste.kind)
        }
        compose.onNodeWithTag("discover-kind-MOVIE").performScrollTo().performClick()
        compose.runOnIdle {
            assertNull(draft.status)
            assertEquals(MediaType.MOVIE, draft.taste.kind)
            assertTrue(draft.valid)
        }
    }

    @Test fun remoteRetainsTheMovedShelfAndCanRemoveItFromHome() {
        val first = SavedDiscoverDraw("First", DiscoverShortcut.FINISHED.query, home = true)
        val second = first.copy(name = "Second")
        var rows by mutableStateOf(listOf(first, second))
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                Column(Modifier.width(640.dp).verticalScroll(rememberScrollState())) {
                    DiscoverShelfActions(rows, true, onMove = { _, _ -> rows = rows.reversed(); true },
                        onToggle = { entry -> rows = rows.map { if (it == entry) it.copy(home = false) else it }; true })
                }
            }
        }
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNodeWithTag("discover-down-0").performScrollTo()
            .performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
            .performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        compose.onNodeWithTag("discover-toggle-1").assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.runOnIdle {
            assertEquals(second, rows.first())
            assertFalse(rows.last().home)
        }
    }

    @Test fun remoteCanReadTheWholePreviewBeforeChoosingAnApp() {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                DiscoverReviewList(List(20) { "series:tt${1000000 + it}" to null }, tv = true)
            }
        }
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNodeWithTag("discover-review-0").performSemanticsAction(SemanticsActions.RequestFocus)
        repeat(19) { index ->
            compose.onNodeWithTag("discover-review-$index").assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
            compose.waitForIdle()
        }
        compose.onNodeWithTag("discover-review-19").assertIsFocused()
    }
}
