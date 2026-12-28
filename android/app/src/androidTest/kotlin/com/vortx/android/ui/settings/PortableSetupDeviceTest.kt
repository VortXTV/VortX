package com.vortx.android.ui.settings

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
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
class PortableSetupDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private var raw: String? = null

    private fun mount(tv: Boolean, permitted: Boolean = true) {
        val viewer = ViewerLayoutState(ViewerLayoutSession({ true }, { raw }, { raw = it }), permitted)
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                CompositionLocalProvider(LocalViewerLayout provides viewer) { PortableSetupButton(viewer, tv) }
            }
        }
    }
    private fun control(res: Int) = compose.onNodeWithText(context.getString(res))

    @Test fun restrictedViewerHasNoTransferControl() {
        mount(tv = false, permitted = false)
        control(R.string.setup_transfer).assertDoesNotExist()
    }

    @Test fun previewIsReadOnlyUntilAChoiceIsEnabledAndConfirmed() {
        mount(tv = false)
        control(R.string.setup_transfer).performClick()
        compose.onNode(hasSetTextAction()).performTextInput("VX1-G2-F2-C1")
        control(R.string.setup_preview).performScrollTo().performClick()
        control(R.string.setup_apply).assertIsNotEnabled()
        control(R.string.viewer_background).performScrollTo().performClick()
        compose.runOnIdle { assertNull(raw) }
        control(R.string.setup_apply).performScrollTo().performClick()
        compose.runOnIdle { assertEquals(ViewerLayout(background = ViewerBackground.OCEAN), ViewerLayout.decode(raw)) }
        control(R.string.setup_undo).performScrollTo().performClick()
        compose.runOnIdle { assertNull(raw) }
    }

    @Test fun tvRemoteCanExportAndCloseWithoutWriting() {
        mount(tv = true)
        control(R.string.setup_transfer).requestFocus().performKeyInput { pressKey(Key.DirectionCenter) }
        control(R.string.setup_export).requestFocus().performKeyInput { pressKey(Key.Enter) }
        control(R.string.viewer_safe).performScrollTo().requestFocus().performKeyInput { pressKey(Key.DirectionCenter) }
        control(R.string.setup_create).performScrollTo().requestFocus().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithText("VX1-M0").assertExists()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        control(R.string.setup_transfer).assertIsFocused()
        compose.runOnIdle { assertNull(raw) }
    }
}
