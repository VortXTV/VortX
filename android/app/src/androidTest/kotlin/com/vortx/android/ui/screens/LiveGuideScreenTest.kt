package com.vortx.android.ui.screens

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.ui.components.FixtureViewer
import com.vortx.android.ui.components.LocalFixtureViewer
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LocalLiveStationBoard
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveTVStorage
import com.vortx.android.ui.components.LocalLiveBoardCurrent
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvLiveGuideContent
import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class LiveGuideScreenTest {
    @get:Rule val compose = createComposeRule()
    private val saved = mutableMapOf<String, String>()
    private val storage = object : LiveTVStorage {
        override fun read(key: String) = saved[key]
        override fun write(key: String, value: String?) {
            if (value != null) saved[key] = value else saved.remove(key)
        }
        override fun clear() = saved.clear()
    }
    private val channel = LiveGuideChannel("one", "tv", "Coast", null, "https://a.example/manifest.json")
    private var opened: LiveGuideChannel? = null
    private var reads = 0
    private lateinit var mode: InputModeManager

    private fun mount(tv: Boolean, tied: Boolean = false, scored: Boolean = false) {
        val now = System.currentTimeMillis()
        fun programme(minutes: Int, title: String) = JSONObject().put("id", "show$minutes")
            .put("title", title).put("released", Instant.ofEpochMilli(now + minutes * 60_000L).toString())
            .put("overview", "About $title")
        val meta = JSONObject().put("id", channel.id).put("type", channel.type).put("videos",
            JSONArray().put(programme(-10, if (scored) "City v United 3-1" else "City v United")).put(programme(40, "Tennis"))
                .put(programme(85, "News")).put(programme(200, "Film")))
        if (tied) meta.getJSONArray("videos").put(programme(40, "Cricket").put("id", "other"))
        val live = LiveTVPreferences(storage, owner = { "test" })
        val viewer = FixtureViewer(ContinueWatchingOwner(live.state.value.profileId, "slot", "account.test", true, 1)) { true }
        compose.setContent {
            mode = LocalInputModeManager.current
            val scope = rememberCoroutineScope()
            val board = remember { LiveStationBoard(listOf(Catalog("${channel.addonBase}|tv|all",
                "Region", listOf(MetaItem(channel.id, MediaType.TV, channel.name)), type = "tv"))) }
            val loader = remember { LiveGuideLoader(scope) { reads++; JSONObject().put("meta", meta).toString() } }
            VortXTheme {
                CompositionLocalProvider(LocalLiveBoardCurrent provides { true }, LocalFixtureViewer provides viewer, LocalLiveStationBoard provides board) {
                    if (tv) TvLiveGuideContent(listOf(channel), { opened = it }, {}, live, loader, storage)
                    else LiveGuideContent(listOf(channel), { opened = it }, {}, live, loader, storage)
                }
            }
        }
        compose.waitForIdle()
    }

    @Test fun touchCanResizeResetAndInspectAFutureEventWithoutTuning() {
        mount(false)
        fun height() = compose.onNodeWithTag("guide-row").fetchSemanticsNode().boundsInRoot.height
        val standard = height()
        compose.onNodeWithText("Standard").performClick()
        compose.onNodeWithText("Compact").performScrollTo().performClick()
        assertTrue(height() < standard)
        compose.onNodeWithText("Compact").performClick()
        compose.onNodeWithText("Large").performScrollTo().performClick()
        assertTrue(height() > standard)
        compose.onNodeWithText("Large").performClick()
        compose.onNodeWithText("Reset to Standard").performScrollTo().performClick()
        assertEquals(standard, height(), 1f)
        compose.onNodeWithText("Sports & events").performScrollTo().performClick()
        compose.onNodeWithTag("guide-search").performTextReplacement("tennis")
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasTestTag("guide-result"))
            .fetchSemanticsNodes().size == 1 }
        compose.onNodeWithTag("guide-result").performClick()
        compose.onNodeWithText("About Tennis").assertExists()
        compose.onNodeWithText("Watch live").assertDoesNotExist()
        assertNull(opened)
        assertEquals(1, reads)
    }

    @Test fun aTiedSlotDoesNotOfferRemindersInDetailsOrChannelActions() {
        mount(false, tied = true)
        val tennis = compose.onNodeWithText("Tennis")
        val actions = tennis.fetchSemanticsNode().config[SemanticsActions.CustomActions]
        assertEquals(listOf("Add to favourites"), actions.map { it.label })
        tennis.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Add to favourites").assertExists()
        compose.onNodeWithText("Remind me").assertDoesNotExist()
        compose.onNodeWithText("Add to favourites").performClick()
        tennis.performClick()
        compose.onNodeWithText("About Tennis").assertExists()
        compose.onNodeWithText("Remove from favourites").assertExists()
        compose.onNodeWithText("Remind me").assertDoesNotExist()
        compose.onNodeWithText("Cancel reminder").assertDoesNotExist()
        assertNull(opened)
    }

    @Test fun remoteCanReturnToNowAndOnlyWatchFromAnExplicitLiveAction() {
        mount(true)
        fun select(text: String) {
            compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
            compose.onNodeWithText(text).performSemanticsAction(SemanticsActions.RequestFocus)
            compose.onNodeWithText(text).assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
        }
        select("Later")
        compose.onNodeWithText("City v United").assertDoesNotExist()
        select("Standard")
        select("Large")
        compose.onNodeWithText("City v United").assertDoesNotExist()
        select("Now")
        select("City v United")
        assertNull(opened)
        compose.onNodeWithText("About City v United").assertExists()
        select("Watch live")
        assertEquals(channel, opened)
        assertEquals(1, reads)
    }

    @Test fun touchAgendaFollowsAndCorrectsWithoutTuningOrLoading() {
        mount(false)
        compose.onNodeWithText("Sports agenda").performScrollTo().performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-card"))
            .fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-card"))[0].performClick()
        compose.onNodeWithText("Follow City").performScrollTo().performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasText("Unfollow City"))
            .fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Correct channel").performScrollTo().performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-choice"))
            .fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("fixture-choice").performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasText("Clear correction"))
            .fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Clear correction").performScrollTo().performClick()
        assertNull(opened)
        assertEquals(1, reads)
    }

    @Test fun tvAgendaMasksScoresAndWaitsForExplicitChannelSelection() {
        mount(true, scored = true)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        fun select(node: androidx.compose.ui.test.SemanticsNodeInteraction) {
            node.performSemanticsAction(SemanticsActions.RequestFocus)
            node.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
            compose.waitForIdle()
        }
        select(compose.onNodeWithText("Sports agenda"))
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-card"))
            .fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("3-1", substring = true).assertDoesNotExist()
        select(compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-card"))[0])
        compose.onNodeWithText("3-1", substring = true).assertDoesNotExist()
        assertNull(opened)
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasTestTag("fixture-watch"))
            .fetchSemanticsNodes().isNotEmpty() }
        select(compose.onNodeWithTag("fixture-watch"))
        assertEquals(channel, opened)
        assertEquals(1, reads)
    }

    @Test fun touchGuideEditorCanApplyAndResetLocalOptionsWithoutOpeningAStation() {
        mount(false)
        fun tap(label: String) = compose.onNodeWithText(label).performScrollTo().performClick()
        compose.onNodeWithTag("guide-edit-open").performScrollTo().performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasText("Save guide")).fetchSemanticsNodes().isNotEmpty() }
        tap("Opening group")
        tap("Region")
        tap("Save guide")
        compose.waitUntil(5_000) { saved.keys.any { it.endsWith(".guide") } }
        compose.onNodeWithTag("guide-edit-open").performScrollTo().performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(androidx.compose.ui.test.hasText("Save guide")).fetchSemanticsNodes().isNotEmpty() }
        tap("Reset guide")
        tap("Save guide")
        compose.waitUntil(5_000) { saved.keys.none { it.endsWith(".guide") } }
        assertNull(opened)
        assertEquals(1, reads)
    }

    @Test fun remoteEditorCanCancelWithFocusAndNoWrite() {
        mount(true)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        val edit = compose.onNodeWithTag("guide-edit-open")
        edit.performSemanticsAction(SemanticsActions.RequestFocus)
        edit.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.onNodeWithTag("guide-edit-cancel").assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.onNodeWithTag("guide-edit-cancel").assertDoesNotExist()
        assertTrue(saved.keys.none { it.endsWith(".guide") })
        assertNull(opened)
        assertEquals(1, reads)
    }
}
