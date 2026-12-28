package com.vortx.android.ui.library

import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Synthetic saved titles only. Exercises the same editor as both live Library entry points. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SeriesMixEditorTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val a = MixSeries("tt001", "North")
    private val b = MixSeries("tt002", "South")
    private val saved = listOf(a, b).associateBy { it.key }
    private var result: SeriesMix? = null
    private lateinit var input: InputModeManager

    private fun mount(tv: Boolean, existing: SeriesMix? = null) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                SeriesMixEditor(existing, listOfNotNull(existing), saved, tv, false) { result = it }
            }
        }
    }

    private fun option(match: SemanticsMatcher): SemanticsNodeInteraction {
        compose.onNode(hasScrollToIndexAction()).performScrollToNode(match)
        return compose.onNode(match)
    }

    @Test fun touchRequiresTwoShowsAndSavesTheChosenMode() {
        mount(tv = false)
        compose.onNode(hasSetTextAction()).performTextInput("Weekends")
        option(hasText(context.getString(R.string.series_mix_add, a.title))).performClick()
        compose.onNodeWithText(context.getString(R.string.series_mix_save, 1)).assertIsNotEnabled()
        option(hasText(context.getString(R.string.series_mix_shuffle))).performClick()
        option(hasText(context.getString(R.string.series_mix_add, b.title))).performClick()
        compose.onNodeWithText(context.getString(R.string.series_mix_save, 2)).assertIsEnabled().performClick()
        compose.runOnIdle {
            assertEquals(SeriesMix("Weekends", listOf(MixShow(a.key, MixMode.SHUFFLE), MixShow(b.key))), result)
        }
    }

    @Test fun tvRemoteCanReorderAndSaveWhilePreservingThePlayedCursor() {
        val original = SeriesMix("Later", listOf(MixShow(a.key, last = MixPoint(1, 2)), MixShow(b.key)), a.key)
        mount(tv = true, existing = original)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        option(hasText(context.getString(R.string.series_mix_down)) and isEnabled())
            .performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
            .performKeyInput { pressKey(Key.DirectionCenter) }
        compose.onNodeWithText(context.getString(R.string.series_mix_save, 2))
            .performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
            .performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(original.copy(shows = original.shows.reversed()), result) }
    }
}
