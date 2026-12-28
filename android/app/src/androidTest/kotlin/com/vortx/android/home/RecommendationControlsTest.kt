package com.vortx.android.home

import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.MetaDetail
import com.vortx.android.player.PlayerBrowseDrawer
import com.vortx.android.player.PlayerBrowseIndex
import com.vortx.android.player.PlayerBrowseTitles
import com.vortx.android.ui.components.*
import com.vortx.android.ui.theme.VortXTheme
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class RecommendationControlsTest {
    @get:Rule val compose = createComposeRule()
    private val movie = MetaItem("opaque:movie", MediaType.MOVIE, "Moonrise", year = "2023")
    private var saved: String? = null
    private val memory = RecommendationMemory({ saved }) { _, value -> saved = value }
    private val live = mutableStateOf(true)
    private lateinit var input: InputModeManager
    private val owner = RecommendationOwner.capture("example", 1, "viewer",
        ContinueWatchingOwner("viewer", "scope", "account.example", true, 3),
        JSONObject("""{"roster":{"profiles":{"viewer":{"deleted":false,"parental":{"kids":false},"account":{"kind":"local_only"}}}}}"""),
    ) { live.value }!!

    private fun mount(tv: Boolean = false) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                val revision = memory.revision.collectAsState().value
                val state = rememberRecommendationEdits(memory, owner, revision)
                if (state != null) Column {
                    if (state.snapshot.related(listOf(movie)).isNotEmpty()) {
                        RecommendationAction(movie, { state.hide(movie) })
                    }
                    RecommendationSettings(state, tv)
                    RecommendationUndo(state)
                }
            }
        }
    }

    @Test fun hideUndoAndRestoreLastTitle() {
        mount()
        compose.onNodeWithText("Not interested").performClick()
        compose.onNodeWithText("Undo").performClick()
        compose.onNodeWithText("Not interested").assertIsDisplayed().performClick()
        compose.onNodeWithText("Done").performClick()
        compose.onNodeWithText("Hidden recommendations", substring = true).performClick()
        compose.onNodeWithText("Moonrise", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Restore").performClick()
        compose.onNodeWithText("Done").performClick()
        compose.onNodeWithText("Not interested").assertIsDisplayed()
        compose.runOnIdle { assertNull(saved) }
    }

    private fun player(
        tv: Boolean,
        title: MetaItem = movie,
        onDismiss: () -> Unit = { fail("Drawer closed") },
        onOpen: (MetaItem) -> Unit = { fail("Unexpected navigation") },
    ) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                val state = rememberRecommendationEdits(memory, owner, memory.revision.collectAsState().value)
                    ?: return@VortXTheme
                PlayerBrowseDrawer(
                    MetaDetail("current", MediaType.MOVIE, "Current movie"), PlayerBrowseIndex(emptyList(), null, 0),
                    PlayerBrowseTitles(related = state.snapshot.related(listOf(title)), loading = false),
                    emptyMap(), null, true, tv, Color.White, { true },
                    { fail("Unexpected playback") }, onOpen, onDismiss,
                    recommendations = state,
                )
            }
        }
    }

    @Test fun remoteCanHideAndUndoTheFinalPlayerRecommendationWithoutOpeningOrPlayingIt() {
        player(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNodeWithText("Not interested").assertDoesNotExist()
        compose.onNode(isDialog()).performKeyInput {
            keyDown(Key.ShiftLeft)
            pressKey(Key.F10)
            keyUp(Key.ShiftLeft)
        }
        compose.onNodeWithText("Not interested").assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.onNodeWithText("Undo").assertIsDisplayed().performClick()
        compose.onNodeWithText("Moonrise").assertIsDisplayed()
        compose.runOnIdle { assertNull(saved) }
    }

    @Test fun menuReturnsToThePreviousLevelWithoutActingOnTheFocusedRecommendation() {
        var closed = 0
        player(tv = true, onDismiss = { closed++ })
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Menu) }
        compose.onNodeWithText("Not interested").assertDoesNotExist()
        compose.runOnIdle { assertEquals(1, closed); assertNull(saved) }
    }

    @Test fun aShortPressStillOpensOnlyTheFocusedTitle() {
        var opened: String? = null
        val title = movie.copy(id = "tt123456")
        player(tv = true, title = title) { opened = it.id }
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(title.id, opened); assertNull(saved) }
    }

    @Test fun anIneligibleTitleHasNoFeedbackActions() {
        player(tv = false, title = movie.copy(serverTitleOnly = true))
        compose.onNodeWithText(movie.name).assert(SemanticsMatcher.keyNotDefined(SemanticsActions.CustomActions))
    }

    @Test fun aHoldOpensOptionsAndNeverNavigatesOrHidesWithoutConfirmation() {
        player(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNode(isDialog()).performKeyInput {
            keyDown(Key.DirectionCenter)
            advanceEventTime(1500)
            keyUp(Key.DirectionCenter)
        }
        compose.onNodeWithText("Not interested").assertIsDisplayed()
        compose.runOnIdle { assertNull(saved); live.value = false }
        compose.onNodeWithText("Not interested").assertDoesNotExist()
    }

    @Test fun playerTouchAndAccessibilityCanReachFeedbackWithoutAVisibleCardButton() {
        player(tv = false)
        val card = compose.onNodeWithText("Moonrise")
        compose.onNodeWithText("Not interested").assertDoesNotExist()
        card.performTouchInput { longClick() }
        compose.onNodeWithText("Not interested").assertIsDisplayed().performClick()
        compose.onNodeWithText("Undo").performClick()
        val actions = card.fetchSemanticsNode().config[SemanticsActions.CustomActions]
        compose.runOnIdle { assertTrue(actions.single { it.label.contains("Not interested") }.action()) }
        compose.onNodeWithText("Not interested").assertIsDisplayed()
        compose.runOnIdle { assertNull(saved) }
    }

    @Test fun remoteUndoIsFocusableAndARevokedProfileImmediatelyDropsItsDialog() {
        mount(tv = true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        val hide = compose.onNodeWithText("Not interested")
        hide.performSemanticsAction(SemanticsActions.RequestFocus)
        hide.performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithText("Undo").assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        hide.performSemanticsAction(SemanticsActions.RequestFocus)
        hide.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        val done = compose.onNodeWithText("Done")
        done.performSemanticsAction(SemanticsActions.RequestFocus)
        done.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        val hidden = compose.onNodeWithText("Hidden recommendations", substring = true)
        hidden.performSemanticsAction(SemanticsActions.RequestFocus)
        hidden.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithText("Moonrise", substring = true).assertIsDisplayed()
        compose.runOnIdle { live.value = false }
        compose.onNodeWithText("Moonrise", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Restore").assertDoesNotExist()
    }
}
