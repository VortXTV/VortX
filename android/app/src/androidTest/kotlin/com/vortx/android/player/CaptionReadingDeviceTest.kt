package com.vortx.android.player

import android.graphics.Bitmap
import android.os.Build
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class CaptionReadingDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val sheet = PlayerSheetState().apply { value = ControlSheet.SUBTITLE }
    private val reading = CaptionReadingSession(null) { it() }
    private lateinit var mode: InputModeManager

    @Test
    @androidx.annotation.OptIn(UnstableApi::class)
    fun media3PreservesOriginalTextAndSkipsImages() {
        val text = Cue.Builder().setText("云").build()
        val bitmap = Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888)
        try {
            val image = Cue.Builder().setBitmap(bitmap).build()
            assertNull(listOf(image).readingText())
            assertEquals("云", listOf(text, image).readingText())
            if (Build.VERSION.SDK_INT >= 29) {
                val provider = platformPinyin()
                if (provider != null) assertEquals("yún", CaptionPronunciation(platform = provider).read("云")?.pinyin)
            }
            assertEquals("云", text.text)
        } finally { bitmap.recycle() }
    }

    private fun mount(tv: Boolean) {
        val style = SubtitleStyle.defaults()
        val captions = CaptionSettings(style, CaptionLooks(), null, { null }, { CaptionLooks() }, { style },
            { fail("Changed appearance") }, { false })
        val owner = Any()
        compose.setContent {
            mode = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                PlayerChrome(
                    playable = Playable("local", "Sample"), scrubOwner = owner, state = PlayerState(durationMs = 60_000),
                    beginExternalHandoff = { null }, emberAccent = Color.Yellow, speed = 1f, scaleMode = VideoScaleMode.FIT,
                    chapters = emptyList(), subtitleStyle = style, captionSettings = captions, captionReading = reading,
                    onChangeSubtitleStyle = { fail("Changed style") }, audioDelayAvailable = false, soundFacts = SoundPanelFacts(),
                    audioDelaySeconds = 0.0, audioOutputModeAvailable = false, audioOutputMode = AudioOutputMode.AUTO,
                    onAdjustAudioDelay = {}, onSelectAudioOutputMode = {}, onBack = { fail("Exited playback") },
                    onTogglePause = { fail("Paused") }, onSeek = { fail("Sought") }, onSeekBy = { fail("Sought") },
                    onSelectAudio = {}, onSelectSubtitle = { fail("Changed track") }, onSetSpeed = {},
                    onSelectScaleMode = {}, onErrorRetry = {}, controlSheet = sheet, isTvPlayer = tv,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
    }

    private fun option(id: Int) = compose.onNodeWithText(context.getString(id)).performScrollTo()

    @Test fun remoteEnablesPinyinAndBackReturnsToSubtitles() {
        mount(tv = true)
        compose.runOnIdle { assertTrue(mode.requestInputMode(InputMode.Keyboard)) }
        option(R.string.reading_title).performSemanticsAction(SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        option(R.string.reading_pinyin).assertIsFocused().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertTrue(reading.enabled) }
        option(R.string.reading_back).performSemanticsAction(SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(ControlSheet.SUBTITLE, sheet.value) }
    }

    @Test fun touchBookmarksOneWordAndShowsTheSecondLineOnlyOutsideTheSheet() {
        mount(tv = false)
        option(R.string.reading_title).performClick()
        option(R.string.reading_pinyin).performClick()
        compose.runOnIdle {
            reading.live = CaptionPronunciation().read("你好")
            reading.recent = reading.live!!.words
            reading.secondary = "Hello"
        }
        option(R.string.reading_review).performClick()
        compose.onNodeWithText("你好", substring = true).performScrollTo().performClick()
        compose.runOnIdle { assertEquals("你好\tnǐ hǎo", reading.temporaryGlossary) }
        compose.onNodeWithText("Hello").assertDoesNotExist()
        compose.runOnIdle { sheet.value = ControlSheet.NONE }
        compose.onNodeWithText("nǐ hǎo").assertIsDisplayed()
        compose.onNodeWithText("Hello").assertIsDisplayed()
    }
}
