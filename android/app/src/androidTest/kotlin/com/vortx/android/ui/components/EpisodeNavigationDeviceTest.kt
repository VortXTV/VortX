package com.vortx.android.ui.components

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.Episode
import com.vortx.android.ratings.EpisodeScores
import org.junit.Assert.*
import com.vortx.android.RemoteInputRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class EpisodeNavigationDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val rows = (1..1200).map { Episode("provider-$it", "Secret $it", 2, it, "Hidden ending") }
    private val visit = mutableStateOf(EpisodeVisit(Any(), Any(), "series", 2))
    private val order = mutableStateOf(EpisodeOrder.ASCENDING)
    private val jumps = mutableListOf<Episode>()
    private var browses = 0

    private fun mount(tv: Boolean, admitted: Boolean = true) {
        val navigation = EpisodeNavigation(rows, 2, true, watched = setOf("provider-14"),
            scores = mapOf(14 to EpisodeScores(8.8)))
        if (tv) remote.enable()
        compose.setContent {
            EpisodeNavigationControls(navigation, visit.value, order.value, tv,
                isCurrent = { browses++; admitted },
                onOrder = { order.value = it }, onJump = { jumps += it })
        }
    }

    private fun waitForText(value: String) {
        compose.waitUntil(5000) { compose.onAllNodesWithText(value).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun enteringANumberOnlyNavigatesOnTheExplicitCardPress() {
        mount(tv = false)
        compose.onNodeWithText("Find episode").performClick()
        val field = compose.onNode(hasSetTextAction())
        field.performTextInput("#01150")
        waitForText("S2 E1150 · Preview hidden")
        // A refined query can legitimately keep exactly the same result.
        field.performTextReplacement("#1150")
        waitForText("S2 E1150 · Preview hidden")
        compose.onNodeWithText("Secret 1150").assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()); assertEquals(1, browses) }
        compose.onNodeWithText("S2 E1150 · Preview hidden").performClick()
        compose.runOnIdle { assertSame(rows[1149], jumps.single()) }
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
    }

    @Test fun tvFinderMountsOnlyVisibleCardsAndVisitChangeRetiresTheQuery() {
        mount(tv = true)
        remote.select(compose.onNodeWithText("Find episode"))
        waitForText("Episodes 1–100")
        val shown = compose.onAllNodesWithText("Preview hidden", substring = true).fetchSemanticsNodes()
        assertTrue(shown.size < 100)
        compose.onNode(hasSetTextAction()).performTextInput("#14")
        waitForText("S2 E14 · Secret 14")
        compose.runOnIdle { visit.value = EpisodeVisit(Any(), Any(), "series", 2) }
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        remote.select(compose.onNodeWithText("Find episode"))
        waitForText("Episodes 1–100")
        compose.onNode(hasSetTextAction()).performKeyInput { pressKey(Key.Escape) }
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }

    @Test fun changingOrderRequiresAdmissionAndNeverSelectsAnEpisode() {
        mount(tv = false)
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(3)
        compose.onNodeWithText("Top rated").performClick()
        compose.runOnIdle { assertEquals(EpisodeOrder.RATING, order.value); assertTrue(jumps.isEmpty()) }
        compose.onNodeWithText("Last to first").performClick()
        compose.runOnIdle { assertEquals(EpisodeOrder.DESCENDING, order.value); assertTrue(jumps.isEmpty()) }
    }

    @Test fun newOrdersAreReachableFromTheSeasonStripAndDoNotLaunchPlayback() {
        mount(tv = true)
        val strip = compose.onNode(hasScrollToIndexAction())
        for ((label, expected) in listOf(
            "Unwatched first" to EpisodeOrder.UNWATCHED,
            "Oldest first" to EpisodeOrder.OLDEST,
            "Newest first" to EpisodeOrder.NEWEST,
        )) {
            strip.performScrollToNode(hasText(label))
            remote.select(compose.onNodeWithText(label).assertIsDisplayed())
            compose.runOnIdle { assertEquals(expected, order.value); assertTrue(jumps.isEmpty()) }
        }
    }

    @Test fun aRetiredOwnerCannotOpenTheFinder() {
        mount(tv = false, admitted = false)
        compose.onNodeWithText("Find episode").performClick()
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }
}
