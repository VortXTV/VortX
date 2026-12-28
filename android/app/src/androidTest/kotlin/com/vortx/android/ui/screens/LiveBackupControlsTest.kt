package com.vortx.android.ui.screens

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.iptv.LiveBackupChoice
import com.vortx.android.iptv.LiveBackupLinks
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LiveBackupPanel
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class LiveBackupControlsTest {
    @get:Rule val compose = createComposeRule()
    private val rows = listOf(Catalog("https://example.invalid/manifest.json|tv|group", "Coast",
        listOf("Alpha", "Bravo", "Delta").map { MetaItem(it, MediaType.TV, it) }, type = "tv"))
    private val choices = LiveStationBoard(rows).rows.single().items.mapIndexed { index, listing ->
        LiveBackupChoice(listing, 1, index + 1, "Coast")
    }
    private val main = choices.first()
    private val backup = choices[1]
    private lateinit var mode: InputModeManager
    private var stored = LiveBackupLinks(main.key)
    private var closed = false
    private var picked: String? = null

    private fun mount(tv: Boolean, playing: Boolean = false) {
        compose.setContent {
            mode = LocalInputModeManager.current
            var draft by remember { mutableStateOf(stored) }
            VortXTheme {
                LiveBackupPanel(choices = if (playing) listOf(main) else choices.drop(1),
                    primary = main, links = draft, tv = tv, playing = playing,
                    busy = false, failed = false, close = { closed = true },
                    save = { stored = draft }, pick = { if (playing) picked = it.key else draft = draft.toggle(it.key) })
            }
        }
        compose.waitForIdle()
    }

    @Test fun touchFiltersAndCancelsWithoutCommitting() {
        mount(false)
        compose.onNodeWithText("Find a station or group").performTextInput("brav")
        compose.onNodeWithText("Delta").assertDoesNotExist()
        compose.onNodeWithText("Bravo").performScrollTo().performClick()
        compose.onNodeWithText("Unlink").assertExists()
        compose.onNodeWithText("Cancel").performClick()
        compose.runOnIdle { assertTrue(closed); assertTrue(stored.stations.isEmpty()); assertNull(picked) }
    }

    @Test fun remoteCanLinkAndSaveWithoutPlaying() {
        mount(true)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        for (label in listOf("Bravo", "Save")) {
            val control = compose.onNodeWithText(label).performScrollTo()
            control.performSemanticsAction(SemanticsActions.RequestFocus)
            control.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
        }
        compose.runOnIdle { assertEquals(setOf(backup.key), stored.stations); assertNull(picked) }
    }

    @Test fun returnToPrimaryNeedsAnExplicitSelection() {
        stored = stored.toggle(backup.key)
        mount(false, playing = true)
        compose.runOnIdle { assertNull(picked) }
        compose.onNodeWithText("Return to primary").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(main.key, picked); assertEquals(setOf(backup.key), stored.stations) }
    }
}
