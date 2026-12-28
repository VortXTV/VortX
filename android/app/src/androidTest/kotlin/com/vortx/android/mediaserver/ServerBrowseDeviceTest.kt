package com.vortx.android.mediaserver

import android.view.KeyEvent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.ui.screens.ServerBrowseDialog
import com.vortx.android.ui.theme.VortXTheme
import java.time.LocalDate
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ServerBrowseDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val first = ServerRow("Été", "Movie", facts = ServerBrowseFacts(listOf("Drama")))
    private val other = ServerRow("Echo", "Movie", facts = ServerBrowseFacts(listOf("Drama")))
    private val page = ServerPage(listOf(first, other), 2, total = 10_000)
    private var shown = page.rows
    private var requested: ServerBrowseCursor? = null

    private fun mount(serverSearch: Boolean = true) {
        compose.setContent {
            VortXTheme {
                var open by remember { mutableStateOf(true) }
                if (open) ServerBrowseDialog(page, ServerBrowseCursor(), ServerBrowseFilter(), serverSearch,
                    onDismiss = { open = false },
                    onApply = { filter, cursor ->
                        shown = filter.applyTo(page.rows, LocalDate.now())
                        requested = cursor
                        open = false
                    })
            }
        }
    }

    @Test fun choosingAnInitialAndWordFiltersLocallyWithoutSendingTheSearch() {
        mount()
        compose.onNodeWithText("E").performScrollTo().performClick().assertIsSelected()
        compose.onNodeWithTag("server-browse-query").performTextInput("ete")
        compose.onNodeWithTag("server-browse-apply").performClick()
        compose.runOnIdle { assertSame(first, shown.single()); assertNull(requested) }
    }

    @Test fun remoteChoosesTheExactGenreAndCanCancelWithoutChangingThePage() {
        mount(serverSearch = false)
        // The dialog owns a separate window. Send a real direction to its focused window.
        compose.onNodeWithTag("server-browse-query").assertExists()
        InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_DOWN)
        compose.waitForIdle()
        compose.onNodeWithTag("server-browse-search").assertDoesNotExist()
        compose.onNodeWithTag("server-browse-history").assertDoesNotExist()
        val chip = compose.onNodeWithText("Drama")
        chip.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        chip.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        chip.assertIsFocused().assertIsSelected()
        compose.onNodeWithTag("server-browse-cancel").performClick()
        compose.runOnIdle { assertSame(page.rows, shown); assertNull(requested) }
    }

    @Test fun typingDoesNotSearchUntilRequested() {
        mount()
        compose.onNodeWithTag("server-browse-query").performTextInput("Été")
        compose.runOnIdle { assertNull(requested) }
        compose.onNodeWithTag("server-browse-search").performScrollTo().performClick()
        compose.runOnIdle { assertEquals("Été", requested?.term) }
    }
}
