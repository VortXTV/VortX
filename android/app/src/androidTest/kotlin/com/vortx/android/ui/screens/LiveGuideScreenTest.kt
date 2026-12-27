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

    private fun mount(tv: Boolean, tied: Boolean = false) {
        val now = System.currentTimeMillis()
        fun programme(minutes: Int, title: String) = JSONObject().put("id", "show$minutes")
            .put("title", title).put("released", Instant.ofEpochMilli(now + minutes * 60_000L).toString())
            .put("overview", "About $title")
        val meta = JSONObject().put("id", channel.id).put("type", channel.type).put("videos",
            JSONArray().put(programme(-10, "City v United")).put(programme(40, "Tennis"))
                .put(programme(85, "News")).put(programme(200, "Film")))
        if (tied) meta.getJSONArray("videos").put(programme(40, "Cricket").put("id", "other"))
        val live = LiveTVPreferences(storage, owner = { "test" })
        compose.setContent {
            mode = LocalInputModeManager.current
            val scope = rememberCoroutineScope()
            val loader = remember { LiveGuideLoader(scope) { reads++; JSONObject().put("meta", meta).toString() } }
            VortXTheme {
                CompositionLocalProvider(LocalLiveBoardCurrent provides { true }) {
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
}
