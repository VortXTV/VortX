package com.vortx.android.player.mpv

import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.SoundPanelFacts
import com.vortx.android.player.mpvAudioReading
import com.vortx.android.player.samplePlaybackInfo
import org.junit.Assert.*
import org.junit.Test

class MpvPlaybackInfoTest {
    private val state = PlayerState(
        metadata = PlaybackMetadata(1920, 800, audioTrackId = 7, audioSelected = true,
            audioChannels = 6, audioCodec = "ac3"),
        audioTracks = listOf(PlayerTrack(7, "", null, selected = true, channels = 6)),
    )
    private val properties = mutableMapOf(
        "vid" to "1", "aid" to "7", "video-params/w" to "1920", "video-params/h" to "800",
        "hwdec-current" to "no", "video-format" to "hevc", "file-format" to "matroska",
        "audio-params/samplerate" to "48000", "audio-params/channel-count" to "6",
        "audio-params/format" to "floatp", "audio-params/hr-channels" to "5.1(side)", "audio-codec-name" to "ac3",
        "video-bitrate" to "6500000", "audio-bitrate" to "384000",
        "video-params/primaries" to "bt.2020", "current-ao" to "audiotrack",
        "frame-drop-count" to "7", "demuxer-cache-duration" to "3.25", "container-fps" to "23.976",
    )

    private fun sample(input: PlayerState = state, active: () -> Boolean = { true }, hook: (String) -> Unit = {}) =
        readMpvPlaybackInfo(input, active, { hook(it); properties[it] },
            { properties[it]?.toIntOrNull() }, { properties[it]?.toDoubleOrNull() })?.toMap()

    @Test fun readsActualDecoderSelectedTracksAndRatesOnly() {
        val actual = requireNotNull(sample())
        assertEquals("VortX Player", actual["Player"])
        assertEquals("matroska", actual["Container"])
        assertEquals("hevc", actual["Video format"])
        assertEquals("Software", actual["Video decoder mode"])
        assertEquals("23.976 fps", actual["Frame rate"])
        assertEquals("6500 kbps", actual["Video bitrate"])
        assertEquals("384 kbps", actual["Audio bitrate"])
        assertEquals("48000 Hz", actual["Sample rate"])
        assertEquals("5.1(side)", actual["Input layout"])
        assertEquals("7", actual["Dropped frames"])
        assertEquals("3.3s", actual["Buffer ahead"])
        properties["hwdec-current"] = "mediacodec-copy"
        assertEquals("Hardware", sample()?.get("Video decoder mode"))
        properties.remove("hwdec-current")
        properties["hwdec"] = "mediacodec-copy"
        assertNull(sample()?.get("Video decoder mode"))
    }

    @Test fun physicalLoadSelectorAndDecoderChangesInvalidateTheWholeResult() {
        assertNull(sample(active = { false }))
        var active = true
        assertNull(sample(active = { active }) { if (it == "file-format") active = false })
        for ((field, replacement) in mapOf("aid" to "8", "vid" to "2", "video-params/w" to "1280",
            "audio-params/channel-count" to "2", "audio-codec-name" to "aac")) {
            val saved = properties[field]!!
            assertNull(field, sample { if (it == "file-format") properties[field] = replacement })
            properties[field] = saved
        }
        properties["aid"] = "8"
        assertNull(sample())
    }

    @Test fun missingValuesAreNeverInferredFromConfigurationOrFilenames() {
        for (key in listOf("file-format", "video-format", "audio-params/hr-channels", "container-fps"))
            properties.remove(key)
        properties["filename"] = "title.uhd.dolby.7.1.mkv"
        properties["video-bitrate"] = "NaN"
        properties["audio-bitrate"] = "-1"
        val info = requireNotNull(sample())
        for (key in listOf("Container", "Video format", "Input layout", "Frame rate", "Video bitrate", "Audio bitrate"))
            assertFalse(key, key in info)
    }

    @Test fun encodedCarrierNeverSuppliesDecodedCountRateOrLayoutAndDoesNotHideSelectedInputOrOutput() {
        properties["audio-params/channel-count"] = "2"
        properties["audio-params/hr-channels"] = "stereo"
        properties["audio-params/samplerate"] = "192000"
        properties["audio-codec-name"] = "eac3"
        val output = SoundPanelFacts(output = mpvAudioReading("audiotrack", "spdif-eac3", 2, null, 192000, "stereo"))
        for (format in listOf("spdif-eac3", "spdif-new", "unknown", null)) {
            if (format == null) properties.remove("audio-params/format") else properties["audio-params/format"] = format
            for (demuxChannels in listOf(0, 6)) {
                val count = mpvDecodedAudioChannels(properties::get) { properties[it]?.toIntOrNull() }
                assertEquals(0, count)
                val input = state.copy(metadata = state.metadata.copy(audioCodec = "eac3", audioChannels = count),
                    audioTracks = listOf(state.audioTracks.single().copy(channels = demuxChannels)))
                val stats = requireNotNull(sample(input))
                val rows = samplePlaybackInfo({ true }, input, { input }, null, output, { null },
                    { stats.toList() }).toMap()
                assertEquals("EAC3", rows["Audio input"])
                assertEquals("Encoded audio", rows["Player audio output"])
                assertEquals("EAC3", rows["Output format"])
                assertEquals("audiotrack", rows["Audio driver"])
                assertEquals("384 kbps", rows["Audio bitrate"])
                for (key in listOf("Sample rate", "Input layout", "Output layout", "Output sample rate"))
                    assertFalse(key, key in rows)
                assertFalse("192000" in rows.toString() || "Stereo" in rows.toString())
            }
        }
    }

    @Test fun aFormatChangeWithTheSameChannelCountInvalidatesTheEntireRead() {
        assertNull(sample { if (it == "file-format") properties["audio-params/format"] = "spdif-ac3" })
    }

    @Test fun theMetadataReaderRequiresAStablePcmFormatBeforeReportingChannels() {
        assertEquals(6, mpvDecodedAudioChannels(properties::get) { properties[it]?.toIntOrNull() })
        assertEquals(0, mpvDecodedAudioChannels(properties::get) {
            properties["audio-params/format"] = "spdif-eac3"
            2
        })
        assertEquals(0, mpvDecodedAudioChannels(properties::get) { throw AssertionError("carrier count read") })
        val source = java.io.File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue("mpvDecodedAudioChannels(" in source.substringAfter("val observed = if (metadataRead == null)")
            .substringBefore("val admitted ="))
    }
}
