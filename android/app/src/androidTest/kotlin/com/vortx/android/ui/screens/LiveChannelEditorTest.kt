package com.vortx.android.ui.screens

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveChannelLayout
import com.vortx.android.iptv.LiveReminder
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.key
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveTVStorage
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LiveChannelEditor
import com.vortx.android.ui.components.LocalLiveBoardCurrent
import com.vortx.android.ui.components.LiveReminderBanner
import com.vortx.android.ui.components.LocalLiveStationBoard
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class LiveChannelEditorTest {
    @get:Rule val compose = createComposeRule()
    private val storage = object : LiveTVStorage {
        private val values = mutableMapOf<String, String>()
        override fun read(key: String) = values[key]
        override fun write(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
        override fun clear() = values.clear()
    }
    private val viewer = ContinueWatchingOwner("viewer", "slot", "account.test", true, 1)
    private val live = LiveTVPreferences(storage, viewer.profileId, owner = { "test" })
    private val rows = listOf(Catalog("https://example.invalid/manifest.json|tv|group", "Coast",
        listOf(MetaItem("a", MediaType.TV, "Alpha"), MetaItem("b", MediaType.TV, "Bravo")), type = "tv"))
    private val board = LiveStationBoard(rows)
    private val source = board.playlists.keys.single()
    private fun layout() = live.channelLayout(live.state.value, viewer, source) { true }
    private lateinit var mode: InputModeManager
    @Volatile private var closed = false

    private fun mount(tv: Boolean, board: LiveStationBoard = this.board) {
        val expected = live.state.value
        compose.setContent {
            mode = LocalInputModeManager.current
            VortXTheme {
                CompositionLocalProvider(LocalLiveBoardCurrent provides { true }) {
                    LiveChannelEditor(board, live, expected, viewer, tv) { closed = true }
                }
            }
        }
        compose.waitForIdle()
    }

    @Test fun reminderBannerShowsOnlyTheCurrentlyVisibleAlias() {
        val station = board.channels.first()
        val reminder = LiveReminder(station.key, station.name, "Evening programme", 100, 200,
            stationKey = station.stationKey)
        val alternate = rows.single().copy(id = "https://example.invalid/manifest.json|tv|other",
            items = listOf(rows.single().items.first().copy(name = "Visible station")))
        val layout = LiveChannelLayout().toggleGroup(board.rows.single().id)
        val visible = LiveStationBoard(rows + alternate, mapOf(source to layout))
        compose.setContent {
            VortXTheme {
                CompositionLocalProvider(LocalLiveStationBoard provides visible) {
                    LiveReminderBanner(reminder, 120) {}
                }
            }
        }
        compose.onNodeWithText("Visible station", substring = true).assertExists()
        compose.onNodeWithText("Alpha", substring = true).assertDoesNotExist()
    }

    @Test fun touchCanManageChannelsAndCancelWithoutWriting() {
        mount(false)
        compose.onNodeWithContentDescription("Channels in Coast").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Hide Alpha").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Show Alpha").assertExists()
        compose.onNodeWithText("Cancel").performClick()
        compose.runOnIdle { assertTrue(closed); assertEquals(LiveChannelLayout(), layout()) }
    }

    @Test fun touchCanPreviewRenameAndUndoABatchBeforeSaving() {
        mount(false)
        compose.onNodeWithContentDescription("Channels in Coast").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Edit Alpha").performScrollTo().performClick()
        compose.onNodeWithText("Display name").performTextReplacement("Local")
        compose.onNodeWithText("Channel number").performTextReplacement("240")
        compose.onNodeWithText("Apply").performClick()
        compose.onNodeWithContentDescription("Select Local").performScrollTo().performClick()
        compose.onNodeWithText("Hide selected").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Show Local").assertExists()
        compose.onNodeWithText("Undo").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Hide Local").assertExists()
        compose.onNodeWithText("Save").performClick()
        compose.waitUntil(5_000) { closed }
        val station = board.channels.first().stationKey
        assertEquals("Local", layout()?.channelNames?.get(station))
        assertEquals(240, layout()?.stationNumbers?.get(station))
        assertTrue(requireNotNull(layout()).hiddenChannels.isEmpty())
    }

    @Test fun remoteCanRestoreAnEntirelyHiddenLineup() {
        val hidden = LiveChannelLayout().toggleGroup(board.rows.single().id)
        assertTrue(live.saveChannelLayout(live.state.value, viewer, source, hidden) { true })
        val empty = LiveStationBoard(rows, mapOf(source to hidden))
        assertTrue(empty.channels.isEmpty())
        mount(true, empty)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        for (text in listOf("Reset", "Save")) {
            val control = compose.onNodeWithText(text)
            control.performSemanticsAction(SemanticsActions.RequestFocus)
            control.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
        }
        compose.waitUntil(5_000) { closed }
        assertEquals(LiveChannelLayout(), layout())
    }
}
