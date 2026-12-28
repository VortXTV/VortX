package com.vortx.android.player

import android.net.Uri
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class CuePreviewDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun localDocumentCheckNeverOpensAProvider() {
        val local = "content://com.android.externalstorage.documents/document/primary%3AMovies%2Fexample.srt"
        assertTrue(Uri.parse(local).isLocalCueDocument())
        for (value in listOf("$local?source=other", "$local#other", "$local/other", "file:///example.srt",
            "content://remote.invalid/document/2", "https://example.invalid/test.vtt")) {
            assertFalse(Uri.parse(value).isLocalCueDocument())
        }
    }

    @Test fun remoteNudgesAndTouchUndoSurvivePanelResizeAndRespectRevocation() {
        val sheet = PlayerSheetState().apply { value = ControlSheet.SUBTITLE }
        sheet.openChild(sheet.page, ControlSheet.CUE_PREVIEW)
        var active = true
        val owner = CaptionReadingSession(null) { active && it() }
        val file = ViewerSubtitleFile.loadLocal(
            "1\n00:00:01,000 --> 00:00:03,000\nFirst\n\n2\n00:00:07,000 --> 00:00:09,000\nSecond\n".toByteArray(),
            "",
        ) as ViewerSubtitleFile.Result.Loaded
        val compact = mutableStateOf(false)
        lateinit var input: InputModeManager
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                Box(Modifier.width(if (compact.value) 300.dp else 720.dp)) {
                    CuePreviewSheet(file, owner, sheet, 1_100, true) { sheet.back(sheet.page) }
                }
            }
        }
        fun button(id: Int) = compose.onNodeWithText(context.getString(id)).performScrollTo()
        fun offset(value: String) = compose.onNodeWithText(context.getString(R.string.cue_offset, value),
            useUnmergedTree = true).assertExists()
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        button(R.string.subtitle_timing_r_step_earlier_fine).performSemanticsAction(SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionRight) }
        offset("+0.1")
        compose.runOnIdle { compact.value = true }
        offset("+0.1")
        button(R.string.cue_undo).performClick()
        offset("+0.0")
        button(R.string.cue_next).performClick()
        compose.onNodeWithText("Second", useUnmergedTree = true).assertExists()
        compose.runOnIdle { active = false }
        button(R.string.subtitle_timing_r_step_later_fine).performClick()
        offset("+0.0")
        button(R.string.player_close_back).performClick()
        compose.runOnIdle { assertEquals(ControlSheet.SUBTITLE, sheet.value) }
    }
}
