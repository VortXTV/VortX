package com.vortx.android.player

import android.content.Context
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.RemoteInputRule
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class PlaybackKeyEditorTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val file = "test_playback_keys_" + UUID.randomUUID()
    private val preferences = context.getSharedPreferences(file, Context.MODE_PRIVATE)
    private val viewer = CaptionViewer("fixture", 1, Any(), Any())
    private fun read() = PlayerControlStore(preferences, viewer) { viewer }
    private val store = read()
    private val showing = mutableStateOf(true)
    @get:Rule val remote = RemoteInputRule()

    @After fun clean() { context.deleteSharedPreferences(file) }

    private fun mount(tv: Boolean = false) {
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                if (showing.value) PlaybackKeyEditor(tv, store, controllerEnabled = false) { showing.value = false }
            }
        }
        compose.waitForIdle()
    }

    private fun button(id: Int) = compose.onNodeWithText(context.getString(id))
    private fun pick(id: Int) = button(id).performScrollTo().performClick()
    private fun closePage() = button(R.string.playback_keys_back).performClick()

    @Test fun touchConflictThenSaveRevertAndResetApplyOnlyOnSave() {
        mount()
        pick(R.string.playback_keys_remote)
        pick(R.string.playback_keys_media)
        pick(R.string.playback_keys_long)
        pick(R.string.player_transport_toggle)
        val conflict = context.getString(R.string.playback_keys_conflict, context.getString(R.string.playback_keys_media))
        compose.onNodeWithText(conflict).assertExists()
        closePage()
        button(R.string.playback_keys_save).assertIsNotEnabled()
        pick(R.string.playback_keys_media)
        pick(R.string.playback_keys_long)
        pick(R.string.pad_info)
        closePage()
        assertEquals(PlaybackKeys.Default, read().keys.value)
        button(R.string.playback_keys_save).performClick()
        val saved = read().keys.value
        assertEquals(PlaybackAction.INFO, saved[PlaybackKey.MEDIA_TOGGLE].hold)
        compose.runOnIdle { showing.value = true }
        pick(R.string.playback_keys_reset)
        pick(R.string.playback_keys_revert)
        button(R.string.playback_keys_save).assertIsNotEnabled()
        assertEquals(saved, read().keys.value)
        pick(R.string.playback_keys_reset)
        button(R.string.playback_keys_save).performClick()
        assertEquals(PlaybackKeys.Default, read().keys.value)
    }

    @Test fun tvSelectAndBackKeysReturnToTheSameKeyAndCancelTheDraft() {
        remote.enable()
        mount(tv = true)
        remote.select(button(R.string.playback_keys_media))
        remote.select(button(R.string.playback_keys_short).assertIsFocused())
        button(R.string.player_transport_toggle).assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Menu) }
        button(R.string.playback_keys_short).assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.ButtonB) }
        button(R.string.playback_keys_media).assertIsFocused()
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        compose.onNode(isDialog()).assertDoesNotExist()
        assertEquals(PlaybackKeys.Default, read().keys.value)
    }
}
