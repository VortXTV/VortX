package com.vortx.android.person

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.CastMatchShelf
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class CastMatchShelfTest {
    @get:Rule val compose = createComposeRule()
    private val current = mutableStateOf(true)
    private val actors = listOf("Min Su", "John Kelly")
    private val both = CastMatch(MetaItem("tt1000001", MediaType.MOVIE, "Night Sky"), actors, listOf("Drama"))
    private val solo = CastMatch(MetaItem("tt1000002", MediaType.SERIES, "Cloud"), actors.take(1), emptyList())
    private val page = CastPage(listOf(both, solo), actors, true) { current.value }
    private lateinit var input: InputModeManager
    private var opened: MetaItem? = null

    private fun mount(tv: Boolean) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                CastMatchShelf(page, tv = tv, onOpen = { opened = it })
            }
        }
    }

    @Test fun touchFiltersByBothPerformersAndOpensTheExactMatch() {
        mount(false)
        compose.onNodeWithText("Min Su").performClick()
        compose.onNodeWithText("John Kelly").performClick()
        compose.onNodeWithText("Cloud").assertDoesNotExist()
        compose.onNodeWithText("Drama", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Night Sky").performClick()
        compose.runOnIdle { assertSame(both.item, opened) }
    }

    @Test fun remoteCanSelectATitleAndRevocationRemovesTheShelf() {
        mount(true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        val target = compose.onNodeWithText("Night Sky")
        target.performSemanticsAction(SemanticsActions.RequestFocus)
        target.assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertSame(both.item, opened); current.value = false }
        target.assertDoesNotExist()
    }
}
