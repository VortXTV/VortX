package com.vortx.android.player

import android.media.AudioFormat
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import com.vortx.android.player.audio.AudioRouteKind
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

@UnstableApi
class PlayerSoundPanelTest {
    @Test fun noRequestedOrInputValueCanStandInForAnOutputReading() {
        val unavailable = SoundPanelFacts()
        assertEquals("Unavailable", unavailable.outputLabel)
        assertEquals("Unavailable", unavailable.routeLabel)
        assertEquals("Unavailable", unavailable.delayLabel)
        assertEquals("Media3 controls output automatically", unavailable.requestLabel(false, AudioOutputMode.PASSTHROUGH))
        assertEquals("Requested output · Passthrough", unavailable.requestLabel(true, AudioOutputMode.PASSTHROUGH))
        val stereo = SoundPanelFacts(AudioRouteKind.BLUETOOTH, AudioOutputReading(pcmChannels = 2))
        assertEquals("Bluetooth", stereo.routeLabel)
        assertEquals("PCM · 2 channels", stereo.outputLabel)
        assertFalse(stereo.outputLabel.contains("Passthrough"))
        assertEquals("Unavailable", SoundPanelFacts(AudioRouteKind.UNKNOWN).routeLabel)
    }

    @Test fun mpvReportsItsOutputAndDelayOnlyForRecognizedReadback() {
        for ((offset, text) in listOf(-0.1 to "-100 ms", 0.0 to "0 ms", 0.1 to "+100 ms")) {
            val reading = mpvAudioReading("audiotrack", "float", 6, offset)
            val facts = SoundPanelFacts(AudioRouteKind.HDMI, reading)
            assertEquals("HDMI", facts.routeLabel)
            assertEquals("PCM · 6 channels", facts.outputLabel)
            assertEquals(text, facts.delayLabel)
        }
        val encoded = mpvAudioReading("audiotrack", "spdif-ac3", 2, null)
        assertEquals("Encoded audio", SoundPanelFacts(output = encoded).outputLabel)
        for (ao in listOf(null, "", "null", "unverified")) {
            assertNull(mpvAudioReading(ao, "float", 2, 0.0))
        }
        for (format in listOf(null, "", "ac3", "spdif-nope", "unknown")) {
            val facts = SoundPanelFacts(output = mpvAudioReading("opensles", format, 2, Double.NaN))
            assertEquals("Unavailable", facts.outputLabel)
            assertEquals("Unavailable", facts.delayLabel)
        }
        assertEquals("Unavailable", SoundPanelFacts(output = mpvAudioReading("audiotrack", "s16", 0, 0.0)).outputLabel)
    }

    @Test fun media3UsesOutputConfigNotChannelCountOfEncodedCarrier() {
        val stereo = media3AudioReading(AudioFormat.ENCODING_PCM_16BIT, AudioFormat.CHANNEL_OUT_STEREO)
        assertEquals(AudioOutputReading(pcmChannels = 2, formatLabel = "16-bit PCM", layout = "Stereo"), stereo)
        assertEquals(6, media3AudioReading(AudioFormat.ENCODING_PCM_FLOAT, AudioFormat.CHANNEL_OUT_5POINT1)?.pcmChannels)
        assertEquals(AudioOutputReading(encoded = true, formatLabel = "EAC3"),
            media3AudioReading(AudioFormat.ENCODING_E_AC3, AudioFormat.CHANNEL_OUT_STEREO))
        assertNull(media3AudioReading(AudioFormat.ENCODING_PCM_16BIT, 0))
        assertNull(media3AudioReading(AudioFormat.ENCODING_PCM_16BIT, -1))
        assertNull(media3AudioReading(AudioFormat.ENCODING_INVALID, AudioFormat.CHANNEL_OUT_STEREO))
    }

    private fun outputConfig(mask: Int = AudioFormat.CHANNEL_OUT_5POINT1) =
        AudioSink.AudioTrackConfig(AudioFormat.ENCODING_PCM_16BIT, 48000, mask, false, false, 8192)

    @Test fun delayedTrackReleaseAndSinkErrorsDoNotClearDistinctNewOutput() {
        val inputs = ExoMetadataInputs()
        val previous = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("item", 1L))
        val current = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("item", 2L))
        val stereo = outputConfig(AudioFormat.CHANNEL_OUT_STEREO)
        inputs.observeCurrent(current)
        inputs.output(current, 100L, null, outputConfig())
        inputs.output(current, 110L, null, stereo)
        inputs.clearOutput(current, outputConfig())
        inputs.clearOutput(previous)
        assertEquals(2, inputs.audioOutput(current.load, "item", 90, null)?.pcmChannels)
        inputs.clearOutput(current, outputConfig(AudioFormat.CHANNEL_OUT_STEREO))
        assertNull(inputs.audioOutput(current.load, "item", 90, null))
        inputs.output(current, 130L, null, stereo)
        inputs.clearOutput(null)
        assertNull(inputs.audioOutput(current.load, "item", 90, null))
    }

    @Test fun media3ChangesRequireFreshLoadPeriodAndDeviceEvidence() {
        val inputs = ExoMetadataInputs()
        val first = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("same", 1L))
        val reading = AudioOutputReading(pcmChannels = 6, formatLabel = "16-bit PCM", sampleRate = 48000, layout = "5.1")
        fun read(routeChange: Long = 90, device: Int? = 8) =
            inputs.audioOutput(first.load, "same", routeChange, device)
        inputs.observeCurrent(first)
        inputs.output(first, 100L, 8, outputConfig())
        assertEquals(reading, read())
        fun rejected(block: () -> AudioOutputReading?) {
            inputs.output(first, 100L, 8, outputConfig())
            assertEquals(reading, read())
            assertNull(block())
            assertNull(read())
        }
        rejected { read(100) }
        rejected { read(101) }
        rejected { read(device = 9) }
        rejected { read(device = null) }
        rejected { inputs.audioOutput(Any(), "same", 90, 8) }
        rejected { inputs.audioOutput(first.load, "other", 90, 8) }
        inputs.output(first, 120L, 9, outputConfig(AudioFormat.CHANNEL_OUT_STEREO))
        assertEquals(2, read(101, 9)?.pcmChannels)
        assertNull(read(101, 8))
        assertNull(read(101, 9)) // Losing device evidence must not resurrect the old config on return.
        inputs.output(first, 125L, 9, outputConfig())
        inputs.disableAudio(first)
        assertNull(read(101, 9))
        inputs.output(first, 130L, 8, outputConfig())
        inputs.observeCurrent(first.copy(period = MediaPeriodId("same", 2L)))
        assertNull(read())
        inputs.observeCurrent(first)
        assertNull(read())
        val next = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("same", 3L))
        inputs.observeCurrent(next)
        inputs.output(first, 140L, 8, outputConfig())
        assertNull(inputs.audioOutput(next.load, "same", 90, 8))
        inputs.output(next, 150L, 8, outputConfig())
        assertEquals(reading, inputs.audioOutput(next.load, "same", 90, 8))
        inputs.release()
        assertNull(inputs.audioOutput(next.load, "same", 90, 8))
    }

    @Test fun pollingDropsDeviceAndOwnerChangesAndDoesNotHideCancellation() = runBlocking {
        val hdmi = 1 to AudioRouteKind.HDMI
        val bluetooth = 2 to AudioRouteKind.BLUETOOTH
        var target = hdmi
        var active = true
        val reading = AudioOutputReading(pcmChannels = 2)
        suspend fun sample(block: () -> AudioOutputReading) =
            sampleSoundPanel({ active }, { target }, { block() })
        assertEquals(SoundPanelFacts(AudioRouteKind.HDMI, reading), sample { reading })
        assertEquals(SoundPanelFacts(), sample { target = bluetooth; reading })
        assertEquals(SoundPanelFacts(AudioRouteKind.BLUETOOTH, reading), sample { reading })
        assertEquals(SoundPanelFacts(), sample { throw IllegalStateException("closed output") })
        assertEquals(SoundPanelFacts(), sample { throw UnsatisfiedLinkError("readback unavailable") })
        try {
            sample { throw CancellationException() }
            fail("A retired request must stay cancelled")
        } catch (_: CancellationException) {}
        assertEquals(SoundPanelFacts(), sample { active = false; reading })
        assertEquals(SoundPanelFacts(), sample { throw AssertionError("retired request read the output") })
    }

    @Test fun bothHostsUseTheLiveSettingsPageAndNeverAlterOutputForObservation() {
        val root = File("src/main/kotlin/com/vortx/android")
        for (host in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(File(root, host).readText().contains("PlayerScreen("))
        }
        val screen = File(root, "player/PlayerScreen.kt").readText()
        assertTrue("soundFacts = soundFacts" in screen)
        assertTrue("controlSheet.value == ControlSheet.AUDIO_SETTINGS" in screen)
        val preset = screen.substringAfter("onSelectSessionAudioPreset =").substringBefore("onAdjustAudioDelay =")
        for (guard in listOf("soundPanelActive()", "!pip.isInPip", "routeChangedAtMs == soundRoute",
            "engine.state.value.audioTracks == playerState.audioTracks",
            "engine.state.value.sessionAudioPreset == playerState.sessionAudioPreset",
            "playerState.sessionAudioPreset.canSelect(preset)")) {
            assertTrue(guard, guard in preset.substringBefore("engine.setSessionAudioPreset(preset)"))
        }
        assertTrue("engine.setSessionAudioPreset(preset)" in preset)
        val chrome = File(root, "player/PlayerChrome.kt").readText()
        assertTrue("openSheet = ControlSheet.AUDIO_SETTINGS" in chrome)
        assertTrue("Audio sync isn't available on the Dolby Vision player" !in chrome)
        assertTrue("Audio delay is unavailable on Media3" in chrome)
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
            .substringAfter("override suspend fun readAudioOutput(").substringBefore("override fun setAudioDelay(")
        for (needle in listOf("metadataLoadIdentity.capture", "metadataLoadIdentity.accepts",
            "PROP_CURRENT_AO", "PROP_AUDIO_OUTPUT_CHANNEL_COUNT", "audio-out-params/format", "getPropertyDouble(PROP_AUDIO_DELAY)")) {
            assertTrue(needle, needle in mpv)
        }
        assertFalse("setProperty" in mpv || "audio-params/" in mpv || "audio-spdif" in mpv)
        val exo = File(root, "player/ExoPlayerEngine.kt").readText()
        assertTrue("override fun onAudioTrackInitialized(" in exo)
        assertTrue("override fun onAudioTrackReleased(" in exo)
        assertTrue("override fun onAudioSinkError(" in exo)
    }
}
