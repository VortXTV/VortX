package com.vortx.android.player

import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.junit.Assert.*
import com.vortx.android.RemoteInputRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PostPlayDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val first = MetaItem("tt10001", MediaType.MOVIE, "Next film")
    private val second = MetaItem("tmdb:2", MediaType.MOVIE, "Related film")
    private var opened: MetaItem? = null
    private var dismissed = false

    private fun mount(tv: Boolean) {
        val picks = listOf(PostPlayPick(first, true), PostPlayPick(second, false))
        if (tv) remote.enable()
        compose.setContent {
            PostPlayStrip(picks, tv, opening = false, onOpen = { opened = it }, onDismiss = { dismissed = true })
        }
        compose.waitForIdle()
    }

    @Test fun touchOnlyOpensTheRequestedDetail() {
        mount(tv = false)
        compose.onNodeWithText(first.name).assertIsDisplayed().performClick()
        compose.runOnIdle { assertSame(first, opened); assertFalse(dismissed) }
    }

    @Test fun remoteMovesToSecondTitleAndSelectsIt() {
        mount(tv = true)
        compose.onNodeWithText(first.name).assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.DirectionRight); pressKey(Key.Enter) }
        compose.runOnIdle { assertSame(second, opened); assertFalse(dismissed) }
    }

    @Test fun escapeDismissesWithoutChoosingATitle() {
        mount(tv = true)
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        compose.runOnIdle { assertNull(opened); assertTrue(dismissed) }
    }
}
