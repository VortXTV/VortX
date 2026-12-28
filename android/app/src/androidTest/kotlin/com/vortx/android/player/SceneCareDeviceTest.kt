package com.vortx.android.player

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.media3.common.text.Cue
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SceneCareDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val open = mutableStateOf(true)
    private var saved: ScenePlan? = null
    private lateinit var input: InputModeManager
    private val scene = SceneRange(15_000, 20_000, SceneAction.WARN)

    private fun mount(tv: Boolean) {
        val menu = SceneMenu(Any(), ScenePlan(true, listOf(scene)), 90_000, true, { 31_000L }) {
            saved = it
            true
        }
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                if (open.value) SceneCareEditor(menu, tv) { open.value = false }
            }
        }
    }

    private fun option(id: Int) = compose.onNodeWithText(context.getString(id))

    @Test fun touchCanUndoADeletionAndKeepAnAdditionalRange() {
        mount(false)
        option(R.string.scene_care_remove).performScrollTo().performClick()
        option(R.string.scene_care_undo).performScrollTo().performClick()
        option(R.string.scene_care_add).performScrollTo().performClick()
        option(R.string.scene_care_mute).performScrollTo().performClick()
        option(R.string.scene_care_apply).performClick()
        option(R.string.scene_care_save).performClick()
        compose.runOnIdle {
            assertFalse(open.value)
            assertEquals(listOf(scene, SceneRange(31_000, 41_000, SceneAction.MUTE)), saved?.ranges)
        }
    }

    @Test fun tvFocusStaysInTheEditorAndEscapeDiscardsAnUnsavedChange() {
        mount(true)
        compose.runOnIdle { input.requestInputMode(InputMode.Keyboard) }
        option(R.string.scene_care_ranges).assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.scene_care_ranges).assertIsOff()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        compose.runOnIdle {
            assertFalse(open.value)
            assertNull(saved)
        }
    }

    @Test fun aMaskedCueKeepsItsCoordinatesAndDoesNotMutateTimingInput() {
        val original = Cue.Builder().setText("A sample line").setPosition(.3f).setLine(.7f, Cue.LINE_TYPE_FRACTION).build()
        val cues = listOf(original)
        val filtered = maskSceneCues(cues, SceneWords(setOf("sample"))).single()
        assertEquals("A •••••• line", filtered.text.toString())
        assertEquals(.3f, filtered.position, 0f)
        assertEquals(.7f, filtered.line, 0f)
        assertEquals("A sample line", original.text.toString())
        assertSame(cues, maskSceneCues(cues, null))
        assertSame(original, maskSceneCues(cues, SceneWords(setOf("word"))).single())
    }
}
