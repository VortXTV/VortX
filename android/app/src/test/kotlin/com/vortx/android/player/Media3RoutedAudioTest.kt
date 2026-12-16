package com.vortx.android.player

import android.media.AudioDeviceInfo
import android.media.AudioFormat
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioSink.AudioTrackConfig
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import org.junit.Assert.*
import org.junit.Test

@UnstableApi
class Media3RoutedAudioTest {
    private val config = AudioTrackConfig(AudioFormat.ENCODING_PCM_16BIT, 48000, AudioFormat.CHANNEL_OUT_STEREO,
        false, false, 8192)
    private val devices = Media3RoutedAudio()
    private val inputs = ExoMetadataInputs()
    private val item = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("episode", 1L))
    private val headphones = 8 to AudioRouteKind.BLUETOOTH
    private val speaker = 13 to AudioRouteKind.SPEAKER

    private fun start(read: () -> Pair<Int, AudioRouteKind>?) {
        inputs.observeCurrent(item)
        devices.attach(config, read)
        inputs.output(item, 100L, speaker.first, config, devices.bind(config))
    }

    @Test fun theActualDeviceCanDifferFromTheHintAndMoveWhileTheSameTrackKeepsPlaying() {
        var live: Pair<Int, AudioRouteKind>? = headphones
        start { live }
        fun read(at: Long) = inputs.audioOutput(item.load, "episode", at, speaker.first)
        val before = SoundPanelFacts(speaker.second, read(80))
        assertEquals("Speakers", before.routeLabel)
        assertEquals("Bluetooth", before.activeRouteLabel)
        assertEquals("PCM · 2 channels", before.outputLabel)
        live = null
        assertNull(read(150))
        live = speaker
        assertEquals(AudioRouteKind.SPEAKER, read(150)?.activeRoute)
        live = 5 to AudioRouteKind.HDMI
        assertEquals(AudioRouteKind.HDMI, read(180)?.activeRoute)
        assertEquals(AudioRouteKind.HDMI, inputs.audioOutput(item.load, "episode", 200, null)?.activeRoute)
    }

    @Test fun noInferenceFromAnExpectedRouteWhenNoOutputIsActivelyRouted() {
        start { null }
        val facts = SoundPanelFacts(speaker.second, inputs.audioOutput(item.load, "episode", 90, speaker.first))
        assertEquals("Unavailable", facts.activeRouteLabel)
        assertEquals("PCM · 2 channels", facts.outputLabel)
        assertEquals("Unavailable", SoundPanelFacts(speaker.second, mpvAudioReading("audiotrack", "s16", 2, 0.0)).activeRouteLabel)
    }

    @Test fun replacementReleasePeriodOwnerAndChangingRoutesAreFenced() {
        var reads = 0
        start { if (++reads == 1) speaker else headphones }
        assertNull(inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        assertEquals(AudioRouteKind.BLUETOOTH, inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        devices.attach(config) { speaker }
        assertNull(inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        inputs.output(item, 110L, 13, config, devices.bind(config))
        assertEquals(AudioRouteKind.SPEAKER, inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        assertNull(inputs.audioOutput(Any(), "episode", 90, 13))
        inputs.output(item, 120L, 13, config, devices.bind(config))
        assertNull(inputs.audioOutput(item.load, "other", 90, 13))
        inputs.output(item, 130L, 13, config, devices.bind(config))
        devices.clear()
        assertNull(inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        inputs.release()
        assertNull(inputs.audioOutput(item.load, "episode", 90, 13))
    }

    @Test fun delayedReleaseOfAnIdenticalConfigurationDoesNotRetireTheNewOutput() {
        inputs.observeCurrent(item)
        val first = devices.attach(config) { headphones }
        inputs.output(item, 100L, speaker.first, config, devices.bind(config))
        val old = devices.bind(config)!!
        val replacement = AudioTrackConfig(config.encoding, config.sampleRate, config.channelConfig,
            config.tunneling, config.offload, config.bufferSize)
        val second = devices.attach(replacement) { speaker }
        inputs.output(item, 130L, speaker.first, replacement, devices.bind(replacement))
        assertFalse(old.current())
        first.onReleased()
        inputs.clearOutput(item, config)
        assertEquals(AudioRouteKind.SPEAKER, inputs.audioOutput(item.load, "episode", 90, 13)?.activeRoute)
        second.onReleased()
        assertNull(devices.bind(replacement))
        inputs.clearOutput(item, replacement)
        assertNull(inputs.audioOutput(item.load, "episode", 90, 13))
    }

    @Test fun mismatchedConfigsReleasedOutputsAndMidReadReplacementsSupplyNoEvidence() {
        devices.attach(config) { headphones }
        assertNull(devices.bind(AudioTrackConfig(AudioFormat.ENCODING_AC3,48000,AudioFormat.CHANNEL_OUT_STEREO,
            false, false, 8192)))
        devices.attach(config) { devices.attach(config) { speaker }; headphones }
        assertNull(devices.bind(config)!!.invoke())
        devices.attach(config) { throw IllegalStateException("released") }
        assertNull(devices.bind(config)!!.invoke())
        devices.clear()
        assertNull(devices.bind(config))
    }

    @Test fun uncertainOutputsCannotBecomeAnObservedReceiver() {
        assertNull(AudioRoute.reportedSink(1, AudioDeviceInfo.TYPE_LINE_DIGITAL, true))
        assertNull(AudioRoute.reportedSink(0, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, true))
        assertNull(AudioRoute.reportedSink(3, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, false))
        assertEquals(headphones, AudioRoute.reportedSink(8, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, true))
        assertEquals(5 to AudioRouteKind.HDMI, AudioRoute.reportedSink(5, AudioDeviceInfo.TYPE_HDMI_EARC, true))
        assertEquals(7 to AudioRouteKind.WIRED, AudioRoute.reportedSink(7, AudioDeviceInfo.TYPE_WIRED_HEADSET, true))
    }
}
