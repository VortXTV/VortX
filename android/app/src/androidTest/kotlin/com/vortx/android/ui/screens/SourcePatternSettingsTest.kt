package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.sources.SourcePatternList
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SourcePatternSettingsTest {
    @get:Rule val compose = createComposeRule()
    private val saved = mutableStateOf(requireNotNull(SourcePatternList.EMPTY.preview("remux")))
    private var copied: String? = null
    private lateinit var inputMode: InputModeManager

    private fun editor() {
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme {
                Column(Modifier.height(300.dp).verticalScroll(rememberScrollState())) {
                    PatternListEditor(saved.value, onApply = { saved.value = it; true },
                        onCopy = { copied = saved.value.export; true })
                }
            }
        }
    }

    @Test fun phoneEditsInvalidatePreviewAndRequireConfirmationToClear() {
        editor()
        val input = compose.onNodeWithTag("pattern-input")
        input.performTextReplacement("web-dl\nremux")
        compose.onNodeWithTag("pattern-preview").performScrollTo().performClick()
        assertEquals("remux", saved.value.export)
        input.performScrollTo().performTextReplacement("web-dl\n.*")
        compose.onNodeWithTag("pattern-apply").assertDoesNotExist()
        compose.onNodeWithTag("pattern-preview").performScrollTo().performClick()
        compose.onNodeWithTag("pattern-apply").assertDoesNotExist()
        assertEquals("remux", saved.value.export)
        compose.onNodeWithTag("pattern-remove").performScrollTo().performClick()
        assertEquals("remux", saved.value.export)
        compose.onNodeWithTag("pattern-apply").performScrollTo().performClick()
        assertEquals(SourcePatternList.EMPTY, saved.value)
    }

    @Test fun tvCanPreviewExceptApplyAndCopyWithEnter() {
        editor()
        fun enter(tag: String) {
            compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
            compose.onNodeWithTag(tag).performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
            compose.waitForIdle()
            compose.onNodeWithTag(tag).assertIsFocused()
                .performKeyInput { pressKey(Key.Enter) }
            compose.waitForIdle()
        }
        compose.onNodeWithTag("pattern-input").performTextReplacement("web-dl\nremux")
        enter("pattern-preview")
        compose.onNodeWithText("remux").performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        compose.waitForIdle()
        compose.onNodeWithText("remux").assertIsFocused()
            .performKeyInput { pressKey(Key.Enter) }
        enter("pattern-apply")
        assertFalse(saved.value.matches("remux"))
        assertTrue(saved.value.matches("web-dl"))
        assertNull(copied)
        enter("pattern-copy")
        assertEquals("web-dl\nremux", copied)
    }
}
