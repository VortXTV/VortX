package com.vortx.android.ui.randompick

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.Episode
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class EpisodeShuffleDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val row = Episode("opaque", "Hidden twist", 2, 3)
    private var state by mutableStateOf(RandomEpisodePickState())
    private val actions = mutableListOf<String>()

    private fun mount(tv: Boolean, privateAllowed: Boolean = true) {
        compose.setContent {
            RandomEpisodePickControls(
                state = state, season = 2, visible = { false }, tv = tv,
                onConfigure = { state = RandomEpisodePickState(options = it) },
                onPick = { state = state.copy(episode = row, seriesName = "Series") },
                onOpen = { actions += "open" },
                onPlay = { actions += "play" },
                onPrivatePlay = if (privateAllowed) ({ actions += "private" }) else null,
            )
        }
    }

    private fun activate(text: String, remote: Boolean) {
        val chip = compose.onNodeWithText(text).performScrollTo().assertIsDisplayed()
        if (remote) chip.performSemanticsAction(SemanticsActions.RequestFocus).performKeyInput { pressKey(Key.DirectionCenter) }
        else chip.performClick()
    }

    @Test fun touchFiltersInvalidateTheOldPreviewAndPrivateNeverDispatchesRegularPlay() {
        mount(false)
        activate("Season 2", false)
        activate("Avoid repeats", false)
        activate("Pick", false)
        compose.onNodeWithText("Hidden twist", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Preview hidden", substring = true).assertExists()
        compose.runOnIdle { assertEquals(EpisodeShuffleOptions(2, true), state.options); assertTrue(actions.isEmpty()) }
        activate("Whole show", false)
        compose.onNodeWithText("Play privately").assertDoesNotExist()
        activate("Pick", false)
        activate("Play privately", false)
        compose.runOnIdle { assertEquals(listOf("private"), actions) }
    }

    @Test fun remotePickAndRedrawNeverPlayAndNoPrivateEntryIsInvented() {
        mount(true, privateAllowed = false)
        activate("Season 2", true)
        activate("Pick", true)
        activate("Pick again", true)
        compose.onNodeWithText("Play privately").assertDoesNotExist()
        compose.runOnIdle { assertTrue(actions.isEmpty()) }
        activate("Open", true)
        compose.runOnIdle { assertEquals(listOf("open"), actions) }
    }
}
