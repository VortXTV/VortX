package com.vortx.android.player

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.RemoteInputRule
import com.vortx.android.model.Playable
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class PlaybackMeterDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val sheet = PlayerSheetState().apply { value = ControlSheet.INFO }
    private val admitted = mutableStateOf(true)
    private var opened = 0
    private var closed = 0
    private val source = PlaybackMeterSource {
        opened++
        PlaybackMeter(read = { MeterReading(positionS = 2.0, endS = 6.25, bytesPerSecond = 1_000_000.0,
            dropped = 7, pacing = FramePacing(40.0, 48.0, 24)) }, close = { closed++ })
    }

    private fun mount(tv: Boolean) {
        val owner = Any()
        val style = SubtitleStyle.defaults()
        val captions = CaptionSettings(style, CaptionLooks(), null, { null }, { CaptionLooks() }, { style },
            { fail("Changed style") }, { false })
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                PlayerChrome(
                    playable = Playable("local", "Sample"), scrubOwner = owner, state = PlayerState(durationMs = 60_000),
                    beginExternalHandoff = { null }, emberAccent = Color.Yellow, speed = 1f, scaleMode = VideoScaleMode.FIT,
                    chapters = emptyList(), subtitleStyle = style, captionSettings = captions, onChangeSubtitleStyle = {},
                    audioDelayAvailable = false, soundFacts = SoundPanelFacts(), audioDelaySeconds = 0.0,
                    audioOutputModeAvailable = false, audioOutputMode = AudioOutputMode.AUTO, onAdjustAudioDelay = {},
                    onSelectAudioOutputMode = {}, onBack = { fail("Exited") }, onTogglePause = { fail("Paused") },
                    onSeek = { fail("Sought") }, onSeekBy = { fail("Sought") }, onSelectAudio = {}, onSelectSubtitle = {},
                    onSetSpeed = {}, onSelectScaleMode = {}, onErrorRetry = {}, controlSheet = sheet, isTvPlayer = tv,
                    playbackInfo = { listOf("Source claims" to "Synthetic claim") },
                    playbackMeters = { PlaybackMeterPanel(source, tv) { admitted.value } },
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
        compose.onNodeWithText("Synthetic claim").assertExists()
        compose.runOnIdle { assertEquals(0, opened) }
    }

    private fun row(id: Int) = compose.onNodeWithText(context.getString(id)).performScrollTo()

    @Test fun touchOnlyStartsOnExplicitRequestAndStopsWhenTheOwnerChanges() {
        mount(false)
        row(R.string.playback_meter_start).performClick()
        compose.onNodeWithText("Synthetic claim").assertDoesNotExist()
        val seconds = context.getString(R.string.playback_meter_number, 4.25)
        compose.onNodeWithText(context.getString(R.string.playback_meter_seconds, seconds))
            .performScrollTo().assertHeightIsAtLeast(48.dp)
        compose.runOnIdle {
            assertEquals(1, opened)
            admitted.value = false
        }
        compose.onNodeWithText(context.getString(R.string.playback_meter_buffer)).assertDoesNotExist()
        compose.runOnIdle { assertEquals(1, closed) }
        row(R.string.playback_meter_stop).performClick()
        compose.onNodeWithText("Synthetic claim").assertExists()
    }

    @Test fun remoteReadsTheLiveValuesAndClosingTheSheetReleasesTheMeter() {
        remote.enable()
        mount(true)
        remote.select(row(R.string.playback_meter_start))
        row(R.string.playback_meter_stop).assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        row(R.string.playback_meter_buffer).assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        row(R.string.playback_meter_input).assertIsFocused()
        remote.select(row(R.string.playback_info_close))
        compose.runOnIdle {
            assertEquals(ControlSheet.NONE, sheet.value)
            assertEquals(1, opened)
            assertEquals(1, closed)
        }
    }
}
