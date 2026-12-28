package com.vortx.android.ui.search

import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SearchTitleRefinementDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val state = SearchTitleRefinement()
    private val match = CastMember(28, "Amelia Stone", null, null)
    private var chosen: CastMember? = null

    private fun show(tv: Boolean) {
        compose.setContent {
            VortXTheme {
                SearchRefinementBar(state, listOf(MetaItem("m", MediaType.MOVIE, "River")), null,
                    "Amelia Stnoe", listOf(match), { chosen = it }, tv)
            }
        }
    }

    @Test fun touchCancelsWithoutChangingResultsAndCanApplyThenReset() {
        show(tv = false)
        compose.onNodeWithTag("refine-titles").performClick()
        compose.onNodeWithTag("alternate-name").performScrollTo().performTextInput("Riv")
        compose.onNodeWithTag("cancel-titles").performClick()
        compose.runOnIdle { assertFalse(state.applied.active) }
        compose.onNodeWithTag("refine-titles").performClick()
        compose.onNodeWithTag("alternate-name").performScrollTo().performTextInput("River")
        compose.onNodeWithTag("apply-titles").performClick()
        compose.runOnIdle { assertEquals("River", state.applied.title) }
        compose.onNodeWithTag("reset-titles").performClick()
        compose.runOnIdle { assertFalse(state.applied.active); assertNull(chosen) }
    }

    @Test fun remoteOpensAndDismissesTheEditorAndOnlyExplicitlySelectsThePerson() {
        show(tv = true)
        fun select(tag: String) {
            compose.onNodeWithTag(tag).performSemanticsAction(SemanticsActions.RequestFocus)
                .performKeyInput { pressKey(Key.DirectionCenter) }
        }
        select("refine-titles")
        compose.onNodeWithTag("apply-titles").assertIsFocused()
        select("cancel-titles")
        compose.onNodeWithTag("refine-titles").assertIsFocused()
        compose.runOnIdle { assertNull(chosen) }
        select("nearby-person")
        compose.runOnIdle { assertSame(match, chosen) }
    }
}
