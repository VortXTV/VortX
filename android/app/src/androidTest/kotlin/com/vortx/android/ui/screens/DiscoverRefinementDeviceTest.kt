package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverStage
import com.vortx.android.model.DiscoverStatus
import com.vortx.android.ui.components.DiscoverFilterDraft
import com.vortx.android.ui.components.DiscoverRefinementFields
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class DiscoverRefinementDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val draft = DiscoverFilterDraft(DiscoverQuery())
    private lateinit var mode: InputModeManager

    private fun editor(tv: Boolean) {
        compose.setContent {
            mode = LocalInputModeManager.current
            VortXTheme {
                Column(Modifier.width(if (tv) 640.dp else 320.dp).verticalScroll(rememberScrollState())) {
                    DiscoverRefinementFields(draft, null, tv)
                }
            }
        }
    }

    @Test fun narrowEditorCanReplaceStatusWithReleaseAndClearInvalidVotes() {
        editor(false)
        compose.onNodeWithTag("discover-all").performScrollTo().performTextReplacement("forest, night")
        compose.onNodeWithTag("discover-votes").performScrollTo().performTextReplacement("2147483648")
        compose.runOnIdle { assertFalse(draft.valid) }
        compose.onNodeWithTag("discover-votes").performScrollTo().performTextReplacement("120")
        compose.onNodeWithTag("discover-ENDED").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(DiscoverStatus.ENDED, draft.query.refinement.status) }
        compose.onNodeWithTag("discover-HOME").performScrollTo().performClick()
        compose.runOnIdle {
            assertTrue(draft.valid)
            assertNull(draft.query.refinement.status)
            assertEquals(DiscoverStage.HOME, draft.query.refinement.stage)
            assertEquals(120, draft.query.refinement.minVotes)
            assertEquals("forest, night", draft.query.refinement.all)
            draft.replace()
            assertFalse(draft.active)
        }
    }

    @Test fun remoteCanTraverseTermFieldsAndSelectStatus() {
        editor(true)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        val all = compose.onNodeWithTag("discover-all")
        all.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        all.assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        compose.onNodeWithTag("discover-any").assertIsFocused()
        val returning = compose.onNodeWithTag("discover-RETURNING")
        returning.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        returning.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.runOnIdle { assertEquals(DiscoverStatus.RETURNING, draft.query.refinement.status) }
    }
}
