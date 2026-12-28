package com.vortx.android.ui.details

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.RemoteInputRule
import com.vortx.android.engine.EngineState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.ui.components.EpisodeNavigation
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DetailReadingDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val detail = requireNotNull(EngineState.parseMetaDetail(
        """{"metaItems":[{"content":{"type":"Ready","content":{"id":"tt1234567","type":"series",
          "name":"Series","videos":[{"id":"tt1234567:1:1","title":"Pilot","season":1,"episode":1,
          "overview":"The guest arrives","guestStars":[{"name":"Lily Jones","tmdbId":8,"role":"Pilot"}]}]}}}]}"""
    ))
    private val roles = listOf(CastMember(8, "Lily Jones", "Guest", null))
    private val row = detail.videos.single()
    private val page = DetailPage(DetailPreferences(), { true }) { _, _ -> true }
    private val text = "The full story continues. ".repeat(35) + "Final line."
    private val jumps = mutableListOf<Episode>()

    private fun title(tv: Boolean, synopsis: String?) {
        if (tv) remote.enable()
        compose.setContent {
            Column(Modifier.width(224.dp)) {
                DetailReadingControl(page, detail, tv, synopsis, null, null, roles,
                    EpisodeNavigation(detail.videos, 1), { detail.videos }, { true },
                    { error("unexpected person navigation") }, { jumps += it })
            }
        }
    }

    @Test fun narrowHandsetCanReadTheLastLineAndIndependentlyHideTheText() {
        title(tv = false, text)
        compose.onNodeWithText("Full details").performClick()
        compose.onNodeWithText(text).assertExists().performTouchInput { swipeUp() }
        compose.onNodeWithText("Page settings").performClick()
        compose.onNodeWithText("Hide synopses").performClick()
        compose.onNodeWithText("Save").performClick()
        compose.onNodeWithText("Full details").performClick()
        compose.onNodeWithText(text).assertDoesNotExist()
        compose.onNodeWithText("Lily Jones · Guest").assertExists()
        compose.onNodeWithText("S1 · E1").performClick()
        compose.runOnIdle {
            assertTrue(page.options.hideText)
            assertFalse(page.options.hideCast)
            assertSame(row, jumps.single())
        }
    }

    @Test fun tvVeilPreventsMountingTextAndGuestsThenEscapeRestoresTheTrigger() {
        remote.enable()
        val shown = mutableStateOf(false)
        compose.setContent {
            val revealed = if (shown.value) setOf(row.id) else emptySet()
            val navigation = EpisodeNavigation(detail.videos, 1, true, revealed = revealed)
            EpisodeReadingControl(page, detail, row, true, navigation, roles, { true }, { true }) {
                error("unexpected person navigation")
            }
        }
        compose.onNodeWithText("Episode details").assertDoesNotExist()
        compose.onNodeWithText("Lily Jones", substring = true).assertDoesNotExist()
        compose.runOnIdle { shown.value = true }
        remote.select(compose.onNodeWithText("Episode details"))
        compose.onNodeWithText("The guest arrives").assertExists()
        compose.onNodeWithText("Lily Jones · Pilot").assertExists()
        compose.onNodeWithText("Close").assertIsFocused().performKeyInput { pressKey(Key.Escape) }
        compose.onNodeWithText("Episode details").assertIsFocused()
        compose.onNodeWithText("The guest arrives").assertDoesNotExist()
    }

    @Test fun remoteChangesPagesWithoutOpeningATitle() {
        remote.enable()
        val titles = (1..13).map { MetaItem("m$it", MediaType.MOVIE, "Item $it") }
        compose.setContent {
            Column(Modifier.width(210.dp)) {
                RelatedPages(titles, true, Modifier) { Text(it.first().name) }
            }
        }
        compose.onNodeWithText("Item 1").assertExists()
        remote.select(compose.onNodeWithText("Next"))
        compose.onNodeWithText("Page 2 of 2").assertExists()
        compose.onNodeWithText("Item 13").assertExists()
        remote.select(compose.onNodeWithText("Previous"))
        compose.onNodeWithText("Item 1").assertExists()
    }
}
