package com.vortx.android.home

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.PickTogetherDialog
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class PickTogetherDeviceTest {
    @get:Rule val compose = createComposeRule()
    private var opened: MetaItem? = null
    private val live = mutableStateOf(true)
    private val pageLive = mutableStateOf(true)
    private lateinit var input: InputModeManager
    private fun present(tv: Boolean) {
        val movies = listOf("Alpha", "Beta").map {
            MetaItem("id$it", MediaType.MOVIE, it, genres = listOf("Comedy"), groupPreview = GroupPreview("G", 80))
        }
        val pool = GroupPool.sample(sequenceOf(Catalog("a", "Popular", movies, type = "movie", engineIndex = 0))) { it }
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                PickTogetherDialog(tv, pool, current = { live.value }, onOpen = { opened = it.item; true }, close = {},
                    accepts = { pageLive.value })
            }
        }
    }

    private fun tap(key: String) = compose.onNodeWithTag("group-$key").performScrollTo().performClick()

    @Test fun onlyExplicitDetailsOpensTheChosenAlternative() {
        present(false)
        tap("people-3")
        tap("genre-comedy")
        repeat(3) { tap("confirm") }
        compose.onNodeWithText("Alpha").assertExists()
        tap("another")
        compose.onNodeWithText("Beta").assertExists()
        compose.runOnIdle { assertNull(opened) }
        tap("detail")
        compose.runOnIdle { assertEquals("Beta", opened?.name) }
    }

    @Test fun revokedGenrePageRetiresThePreviewBeforeAnyDetailTap() {
        present(false)
        repeat(2) { tap("confirm") }
        compose.onNodeWithText("Alpha").assertExists()
        compose.runOnIdle { pageLive.value = false }
        compose.onNodeWithText("Alpha").assertDoesNotExist()
        compose.onNodeWithTag("group-detail").assertDoesNotExist()
        compose.runOnIdle { assertNull(opened) }
    }

    @Test fun remoteCanRelaxLikesAndARevokedVisitCannotShowTheResult() {
        present(true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        val genre = compose.onNodeWithTag("group-genre-drama")
        genre.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        genre.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        genre.assertIsFocused()
        repeat(2) { tap("confirm") }
        compose.onNodeWithText("Alpha").assertDoesNotExist()
        tap("relax")
        compose.onNodeWithText("Alpha").assertExists()
        compose.runOnIdle { live.value = false }
        compose.onNodeWithText("Alpha").assertDoesNotExist()
        compose.onNodeWithTag("group-detail").assertDoesNotExist()
        compose.runOnIdle { assertNull(opened) }
    }
}
