package com.vortx.android.player

import android.os.Build
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.RemoteInputRule
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class CaptionLooksDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val viewer = CaptionViewer("fixture", 1L, Any(), Any())
    private val plain = SubtitleStyle.defaults()
    private val state = mutableStateOf(CaptionLooks())
    private var applied: SubtitleStyle? = null
    private lateinit var input: InputModeManager

    private fun menu(): CaptionSettings {
        fun style() = plain.copy(adjustments = state.value.adjustments)
        return CaptionSettings(style(), state.value, viewer, { viewer }, { state.value }, ::style,
            { state.value = CaptionLooks.read(it.encode()) }, { it() })
    }

    private fun mount() {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                Column {
                    savedCaptionActions(menu()) { applied = it }.forEach { action ->
                        TextButton(onClick = action.run) { Text(action.title) }
                    }
                }
            }
        }
        compose.waitForIdle()
    }

    private fun label(id: Int, vararg values: Any) = compose.onNodeWithText(context.getString(id, *values))
    private fun icon(id: Int, name: String) =
        compose.onNodeWithContentDescription(context.getString(id, name)).performScrollTo()

    @Test fun oneTouchSaveThenRenameApplyAndConfirmDeletion() {
        mount()
        label(R.string.caption_edit_named).performClick()
        compose.onNode(hasSetTextAction()).performTextReplacement("Evening")
        label(R.string.caption_save_current).performScrollTo().performClick()
        icon(R.string.caption_rename_named, "Evening").assertHeightIsAtLeast(48.dp).performClick()
        compose.onNode(hasSetTextAction()).performTextReplacement("Night")
        label(R.string.caption_rename).performScrollTo().performClick()
        label(R.string.caption_done).performClick()
        label(R.string.caption_apply_named, "Night").performClick()
        compose.runOnIdle { assertEquals(plain, applied) }
        label(R.string.caption_edit_named).performClick()
        icon(R.string.caption_delete_named, "Night").performClick()
        label(R.string.caption_cancel).performClick()
        compose.runOnIdle { assertEquals("Night", state.value.named.single().name) }
        icon(R.string.caption_delete_named, "Night").performClick()
        label(R.string.caption_delete).performClick()
        compose.runOnIdle { assertTrue(state.value.named.isEmpty()) }
    }

    @Test fun dpadMovesAnExistingStyleAndRetainsReachableFocus() {
        remote.enable()
        state.value = CaptionLooks(named = listOf(CaptionPreset("One", plain), CaptionPreset("Two", plain)))
        mount()
        compose.runOnIdle { assertEquals(InputMode.Keyboard, input.inputMode) }
        remote.select(label(R.string.caption_edit_named))
        remote.select(icon(R.string.caption_earlier, "Two"))
        compose.waitForIdle()
        icon(R.string.caption_rename_named, "Two").assertIsFocused()
        compose.runOnIdle { assertEquals(listOf("Two", "One"), state.value.named.map { it.name }) }
        remote.select(label(R.string.caption_done))
        remote.select(label(R.string.caption_apply_named, "Two"))
        compose.runOnIdle { assertEquals(plain, applied) }
    }

    @Test fun dragMovesOnlyTheDisplayedOrientationAndHonoursPositionLock() {
        val portrait = mutableStateOf(true)
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                Column {
                    CaptionEditPreview(menu(), portrait.value, { portrait.value = it }) { next ->
                        assertTrue(menu().apply(next) { fail("A drag changed synced values") })
                    }
                }
            }
        }
        fun sample(position: Int) = compose.onNodeWithContentDescription(
            context.getString(R.string.caption_preview_spoken, context.getString(R.string.caption_sample),
                context.getString(position), plain.fontSize))
        sample(R.string.caption_bottom).performTouchInput { swipeUp() }
        sample(R.string.caption_top).assertExists()
        label(R.string.caption_landscape).performClick()
        sample(R.string.caption_bottom).assertExists()
        compose.runOnIdle { assertTrue(menu().locks(position = true, size = false)) }
        sample(R.string.caption_bottom).performTouchInput { swipeUp() }
        sample(R.string.caption_bottom).assertExists()
        compose.runOnIdle { assertEquals(CaptionPosition.TOP, state.value.adjustments.positionFor(true)) }
    }

    @Test fun malformedSfntMustPassTheNativeParserBeforeUse() {
        if (Build.VERSION.SDK_INT >= 29) {
            val malformed = ByteArray(100).apply { this[1] = 1 }
            assertNull(CaptionFont.typeface(malformed))
        }
    }
}
