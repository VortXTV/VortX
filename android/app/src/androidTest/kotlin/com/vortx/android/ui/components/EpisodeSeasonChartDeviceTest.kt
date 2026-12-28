package com.vortx.android.ui.components

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.Episode
import com.vortx.android.ratings.EpisodeScores
import org.junit.Assert.*
import com.vortx.android.RemoteInputRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class EpisodeSeasonChartDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val rows = (1..1200).map { Episode("id-$it", "Secret $it", 2, it, "Ending", "private.jpg") }
    private val special = Episode("special", "Extra", 0, 0)
    private val visit = mutableStateOf(EpisodeVisit(Any(), Any(), "series", 2))
    private val jumps = mutableListOf<Episode>()
    private var admitted = true

    private fun mount(tv: Boolean, all: List<Episode> = rows + special) {
        val nav = EpisodeNavigation(all, 2, true, watched = setOf("id-1"),
            scores = mapOf(1 to EpisodeScores(8.5), 2 to EpisodeScores(9.9)))
        if (tv) remote.enable()
        compose.setContent {
            EpisodeNavigationControls(nav, visit.value, EpisodeOrder.DESCENDING, tv,
                isCurrent = { admitted }, onOrder = { error("Unexpected sort") }, onJump = { jumps += it })
        }
    }

    private fun open(tv: Boolean = false) {
        if (compose.onAllNodesWithText("Season chart").fetchSemanticsNodes().isEmpty()) {
            compose.onNode(hasScrollToIndexAction()).performScrollToIndex(1)
        }
        val launch = compose.onNodeWithText("Season chart")
        if (tv) remote.select(launch) else launch.performClick()
    }

    private fun waitForCell(description: String) {
        compose.waitUntil(5000) { compose.onAllNodesWithContentDescription(description).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun chartHasNoSpoilerTextAndJumpsOnlyOnAnExplicitCellPress() {
        mount(tv = false, all = rows)
        open()
        val label = "Season 2, episode 2, Hidden, Unwatched"
        waitForCell(label)
        compose.onNodeWithContentDescription("Season 2, episode 1, 8.5 out of 10, Watched").assertExists()
        listOf("Secret", "Ending", "private.jpg", "9.9").forEach {
            compose.onNodeWithText(it, substring = true, useUnmergedTree = true).assertDoesNotExist()
            compose.onNodeWithContentDescription(it, substring = true, useUnmergedTree = true).assertDoesNotExist()
        }
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
        val press = compose.onNodeWithContentDescription(label).fetchSemanticsNode().config[SemanticsActions.OnClick].action!!
        // Deliver a duplicate activation before recomposition removes the cell. An
        // Android click action is invalid after its Modifier node detaches.
        compose.runOnIdle { press(); press() }
        compose.runOnIdle { assertSame(rows[1], jumps.single()) }
        compose.onNodeWithContentDescription("Close season chart").assertDoesNotExist()
    }

    @Test fun televisionCanPageThroughLongRowsAndDismissWithEscapeWithoutDispatch() {
        mount(tv = true, all = rows)
        open(tv = true)
        waitForCell("Season 2, episode 1, 8.5 out of 10, Watched")
        remote.select(compose.onNodeWithText("26–50"))
        compose.onNodeWithContentDescription("Season 2, episode 26, Hidden, Unwatched").assertExists()
        assertTrue(compose.onAllNodesWithContentDescription("Hidden", substring = true).fetchSemanticsNodes().size < 25)
        compose.onNodeWithContentDescription("Close season chart").performKeyInput { pressKey(Key.Escape) }
        compose.onNodeWithContentDescription("Close season chart").assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }

    @Test fun exactSpecialJumpWorksAcrossSeasonsAndRequiresCurrentAdmission() {
        mount(tv = true, all = listOf(rows.first(), special))
        val label = "Specials, episode 0, Hidden, Unwatched"
        open(tv = true)
        waitForCell(label)
        compose.runOnIdle { admitted = false }
        remote.select(compose.onNodeWithContentDescription(label))
        compose.runOnIdle { assertTrue(jumps.isEmpty()); admitted = true }
        open(tv = true)
        waitForCell(label)
        remote.select(compose.onNodeWithContentDescription(label))
        compose.runOnIdle { assertSame(special, jumps.single()) }
    }

    @Test fun futureAndAmbiguousCardsCarryNoRatingOrAction() {
        mount(tv = false, all = listOf(rows.first().copy(released = "2999-01-02"),
            rows[1], rows[1].copy(id = "duplicate-coordinate")))
        open()
        val future = "Season 2, episode 1, Upcoming"
        waitForCell(future)
        compose.onNodeWithContentDescription(future).assertIsNotEnabled().assertHasNoClickAction()
        compose.onNodeWithContentDescription("Season 2, episode 2, Unavailable")
            .assertIsNotEnabled().assertHasNoClickAction()
        compose.onNodeWithText("8.5", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithText("9.9", useUnmergedTree = true).assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }

    @Test fun aSingleEpisodeStillShowsProgressAndANewVisitRetiresTheWindow() {
        mount(tv = false, all = rows.take(1))
        open()
        waitForCell("Season 2, episode 1, 8.5 out of 10, Watched")
        compose.runOnIdle { visit.value = EpisodeVisit(Any(), Any(), "series", 2) }
        compose.onNodeWithContentDescription("Close season chart").assertDoesNotExist()
        compose.runOnIdle { admitted = false }
        open()
        compose.onNodeWithContentDescription("Close season chart").assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }
}
