package com.vortx.android.ui.badges

import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SourceBadgeEditorTest {
    @get:Rule val compose = createComposeRule()
    private var saved: BadgePack? = null
    private var current = true
    private var closed = false
    private lateinit var inputMode: InputModeManager

    private fun launch(tv: Boolean) {
        val session = BadgeSession(BadgeKeys.forProfile("A", "viewer"), BadgePreferences("plain", true), null,
            { pack -> saved = pack; true }, false, false, { current }, { fail("Unexpected account edit") })
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme { SourceBadgeEditor(tv, session) { closed = true } }
        }
    }

    private fun tap(tag: String) = compose.onNodeWithTag(tag).performScrollTo().performClick()

    private fun await(tag: String) = compose.waitUntil(5_000) {
        compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
    }

    @Test fun phoneImportNeedsPreviewAndSave() {
        launch(false)
        val next = BadgePack("tinted", badgeCategories.reversed(), setOf("quality"))
        tap("badge-import")
        val text = compose.onNodeWithTag("badge-input")
        text.performScrollTo().performTextReplacement("{}")
        tap("badge-review")
        await("badge-invalid")
        compose.onNodeWithTag("badge-use").assertDoesNotExist()
        text.performScrollTo().performTextReplacement(next.json())
        tap("badge-review")
        await("badge-use")
        assertNull(saved)
        tap("badge-use")
        assertNull(saved)
        compose.onNodeWithTag("badge-save").performClick()
        compose.runOnIdle { assertEquals(next, saved); assertTrue(closed) }
    }

    @Test fun remoteShowsHidesAndMovesACategoryBeforeSaving() {
        launch(true)
        fun enter(tag: String, scroll: Boolean = true) {
            compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
            val node = compose.onNodeWithTag(tag)
            if (scroll) node.performScrollTo()
            node.performSemanticsAction(SemanticsActions.RequestFocus)
            compose.waitForIdle()
            node.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
            compose.waitForIdle()
        }
        enter("badge-toggle-audio")
        enter("badge-up-audio")
        enter("badge-save", scroll = false)
        assertEquals(BadgePack("plain").toggle("audio").move("audio", -1), saved)
    }

    @Test fun customTintAndPrivatePreviewAreIndependentOfTheExport() {
        launch(false)
        tap("badge-style-tinted")
        tap("badge-filename")
        compose.onNodeWithTag("badge-name").performScrollTo().performTextReplacement("private.1080p.AAC.mkv")
        tap("badge-colour-audio")
        compose.onNodeWithTag("badge-hex").performScrollTo().performTextReplacement("00aacc")
        tap("badge-hex-apply")
        tap("badge-colour-done")
        compose.onNodeWithTag("badge-save").performClick()
        compose.runOnIdle {
            assertEquals(mapOf("audio" to "#00AACC"), saved?.tints)
            assertFalse(checkNotNull(saved).json().contains("private"))
        }
    }

    @Test fun aRetiredSessionCannotSaveItsDraft() {
        launch(false)
        tap("badge-toggle-quality")
        compose.runOnIdle { current = false }
        compose.onNodeWithTag("badge-save").performClick()
        compose.runOnIdle { assertNull(saved); assertFalse(closed) }
    }
}
