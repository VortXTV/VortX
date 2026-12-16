package com.vortx.android.player

import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.model.StreamSource
import com.vortx.android.player.audio.AudioRouteKind
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PlayerPlaybackInfoTest {
    private val claims = SourceRowFacts("4K", listOf("DV", "ATMOS 7.1"),
        listOf("private"), emptyList(), showsCached = true, languages = listOf("en"), size = "4 GB")
    private val input = PlaybackMetadata(1920, 800, PlaybackDynamicRange.PQ,
        audioSelected = true, audioLanguage = "fr", audioCodec = "audio/true-hd", audioChannels = 8,
        audioTrackId = 9)
    private val audio = PlayerTrack(9, "private filename", "fr", selected = true)
    private val state = PlayerState(metadata = input, audioTracks = listOf(audio),
        subtitleTracks = listOf(PlayerTrack(3, "private", "es-ES", selected = true)))
    private val sound = SoundPanelFacts(AudioRouteKind.BLUETOOTH, AudioOutputReading(pcmChannels = 2))

    private fun rows(s: PlayerState, source: SourceRowFacts? = claims, route: SoundPanelFacts = sound,
        stats: List<Pair<String, String>> = emptyList()) =
        samplePlaybackInfo({ true }, s, { s }, source, route,
            { displayModeLabel(3840, 2160, 59.94f) }, { stats }).toMap()

    @Test fun activeAndroidAudioRouteIsDistinctFromTheHintAndNeedsAnAdmittedInput() {
        val routed = sound.copy(output = AudioOutputReading(encoded = true, activeRoute = AudioRouteKind.HDMI))
        val info = rows(state, route = routed)
        assertEquals("Bluetooth", info["Expected Android route"])
        assertEquals("HDMI", info["Active Android audio route"])
        assertEquals("Encoded audio", info["Player audio output"])
        assertEquals("Unavailable", rows(state.copy(audioTracks = emptyList()), route = routed)["Active Android audio route"])
        assertEquals("Unavailable", rows(state)["Active Android audio route"])
    }

    @Test fun claimsInputAndOutputCanDisagreeWithoutAnyInferredDolbyDetails() {
        val info = rows(state)
        assertEquals("4K · Dolby Vision · ATMOS 7.1 · English audio · 4 GB", info["Source claims"])
        assertEquals("1920 × 800 · HDR (PQ)", info["Video input"])
        assertEquals("3840 × 2160 · 59.94 Hz", info["Display mode"])
        assertEquals("Unknown", info["Display HDR output"])
        assertEquals("Unknown", info["Dolby Vision layer"])
        assertEquals("Unknown", info["Dolby Vision content mapping"])
        assertEquals("French · TrueHD · 8 channels", info["Audio input"])
        assertEquals("Spanish", info["Selected subtitle track"])
        assertEquals("PCM · 2 channels", info["Player audio output"])
        assertEquals("Bluetooth", info["Expected Android route"])
        assertFalse("private" in info.toString())
    }

    @Test fun postFilterTransferIsSeparateFromInputAndScreenAndDoesNotChangeExistingPillPolicy() {
        val mpv = input.copy(filterOutputRange = PlaybackDynamicRange.SDR)
        val info = rows(state.copy(metadata = mpv))
        assertEquals("1920 × 800 · HDR (PQ)", info["Video input"])
        assertEquals("SDR", info["Video after filters"])
        assertEquals("Unknown", info["Display HDR output"])
        assertFalse(mpv.pills().any { it.id == "range" })
        assertEquals("HDR", input.pills().single { it.id == "range" }.text)
        assertFalse("Video after filters" in rows(state))
    }

    @Test fun dvInputAndJocAreNeverOutputEvidenceAndNoLayerOrMappingIsGuessed() {
        for (codec in listOf("audio/eac3", "audio/eac3-joc")) {
            val info = rows(state.copy(metadata = input.copy(
                dynamicRange = PlaybackDynamicRange.DOLBY_VISION, audioCodec = codec)),
                claims.copy(pills = listOf("MEL", "FEL", "CM 4.0", "DV")), SoundPanelFacts())
            assertEquals("1920 × 800 · Dolby Vision", info["Video input"])
            val expected = if (codec.endsWith("-joc")) "EAC3 (JOC)" else "EAC3"
            assertEquals("French · $expected · 8 channels", info["Audio input"])
            assertEquals("Unavailable", info["Player audio output"])
            assertEquals("Unknown", info["Display HDR output"])
            assertFalse(listOf("MEL", "FEL", "CM 4.0", "Atmos").any { it in info.toString() })
        }
    }

    @Test fun noProviderOrStatsTextCanBecomeRuntimeEvidence() {
        val invalid = claims.copy(quality = "private", size = "private", languages = listOf("private"),
            pills = listOf("private", "DV private"))
        val info = rows(state.copy(metadata = input.copy(audioLanguage = "private", audioCodec = "private",
            audioChannels = 0), subtitleTracks = listOf(audio.copy(lang = "private"))), invalid,
            stats = listOf("Resolution" to "3840x2160", "Audio codec" to "Atmos", "Video codec" to "private",
                "Private label" to "123", "Frame rate" to "25.000 fps", "Video bitrate" to "2000 kbps",
                "Buffer ahead" to "3.2s", "Dropped frames" to "10", "Sample rate" to "private"))
        assertEquals("Unknown", info["Source claims"])
        assertEquals("Unknown", info["Audio input"])
        assertEquals("Unknown", info["Selected subtitle track"])
        assertEquals("1920 × 800 · HDR (PQ)", info["Video input"])
        assertEquals("25.000 fps", info["Frame rate"])
        assertEquals("2000 kbps", info["Video bitrate"])
        assertEquals("3.2s", info["Buffer ahead"])
        assertEquals("10", info["Dropped frames"])
        assertFalse("private" in info.toString().lowercase() || "Atmos" in info.toString())
    }

    @Test fun unknownAndAmbiguousSelectionsSuppressPriorFacts() {
        val info = rows(PlayerState(), null)
        for (key in listOf("Source claims", "Video input", "Audio input", "Selected subtitle track"))
            assertEquals(key, "Unknown", info[key])
        assertEquals("Unavailable", info["Player audio output"])
        val ambiguous = rows(state.copy(audioTracks = listOf(audio, audio.copy(id = 2)),
            subtitleTracks = listOf(audio, audio.copy(id = 3))))
        assertEquals("Unknown", ambiguous["Selected subtitle track"])
        assertEquals("Unknown", ambiguous["Audio input"])
        assertEquals("Unavailable", ambiguous["Player audio output"])
        assertNull(displayModeLabel(0, 1080, 60f))
        assertNull(displayModeLabel(1920, 1080, Float.NaN))
    }

    @Test fun onlyStructuredBytesCanSupplyTheClaimedFileSize() {
        val source = StreamSource("fixture", "private", "HDR · 12 Gbps · 2.4 GiB")
        assertNull(playbackSourceFacts(source).size)
        assertNull(playbackSourceFacts(source.copy(videoSize = -1)).size)
        val claims = playbackSourceFacts(source.copy(videoSize = 4_200_000_000L))
        assertEquals("4.20 GB", claims.size)
        val text = rows(state, claims).getValue("Source claims")
        assertTrue("4.20 GB" in text)
        assertFalse("12 GB" in text || "2.4 GB" in text || "private" in text)
    }

    @Test fun unpairedDecoderAndSelectionCallbacksSuppressEveryAudioDiagnostic() {
        val stats = listOf("Sample rate" to "48000 Hz", "Audio output" to "audiotrack")
        val cases = listOf(
            state.copy(audioTracks = emptyList()),
            state.copy(audioTracks = listOf(audio.copy(selected = false))),
            state.copy(audioTracks = listOf(audio, audio.copy(id = 11))),
            state.copy(audioTracks = listOf(audio.copy(id = 11))),
            state.copy(audioTracks = listOf(audio.copy(lang = "eng"))),
            state.copy(audioTracks = listOf(audio.copy(channels = 2))),
            state.copy(metadata = input.copy(audioTrackId = null)),
        )
        for (changed in cases) {
            val info = rows(changed, stats = stats)
            assertEquals("Unknown", info["Audio input"])
            assertEquals("Unavailable", info["Player audio output"])
            assertEquals("Unavailable", info["Expected Android route"])
            assertFalse("Sample rate" in info || "Audio driver" in info)
            assertEquals("1920 × 800 · HDR (PQ)", info["Video input"])
        }
        val resumed = rows(state.copy(audioTracks = listOf(audio.copy(lang = "fra", channels = 8))), stats = stats)
        assertEquals("French · TrueHD · 8 channels", resumed["Audio input"])
        assertEquals("48000 Hz", resumed["Sample rate"])
        assertEquals("audiotrack", resumed["Audio driver"])
    }

    @Test fun audioOnlyInputCannotResurrectVideoCounters() {
        val info = rows(state.copy(metadata = input.copy(width = 0, height = 0,
            dynamicRange = PlaybackDynamicRange.UNKNOWN)), stats = listOf(
            "Frame rate" to "25.000 fps", "Video codec" to "hevc", "Video bitrate" to "5500 kbps",
            "Hardware decode" to "mediacodec", "Dropped frames" to "42", "Buffer ahead" to "3.2s",
            "Sample rate" to "44100 Hz"))
        for (key in listOf("Frame rate", "Video codec", "Video bitrate", "Hardware decode", "Dropped frames"))
            assertFalse(key, key in info)
        assertEquals("3.2s", info["Buffer ahead"])
        assertEquals("44100 Hz", info["Sample rate"])
    }

    @Test fun media3StatsAndMetadataShareTheTaggedPlayingPeriod() {
        val exo = File("src/main/kotlin/com/vortx/android/player/ExoPlayerEngine.kt").readText()
        val lookup = exo.substringAfter("private fun activeInputFormats(").substringBefore("private fun activeMetadata(")
        val metadata = exo.substringAfter("private fun activeMetadata(").substringBefore("private fun acceptsStartupEvent(")
        val stats = exo.substringAfter("override fun playbackStats(").substringBefore("override fun videoFrameProfile(")
        assertTrue("metadataInputs.snapshot(tag, period.uid)" in lookup && "player.isPlayingAd" in lookup)
        assertTrue("activeInputFormats()" in metadata && "activeInputFormats()" in stats)
        assertTrue("audioTrackId = " in metadata && "matchingAudioTrackId" in metadata)
        assertFalse("player.videoFormat" in stats || "player.audioFormat" in stats)
    }

    @Test fun retainedTracksCannotSupplyEvidenceBeforeTheNewLoadHasMetadata() {
        val info = rows(state.copy(metadata = PlaybackMetadata(), startupEvidence = PlaybackStartupEvidence.AWAITING),
            stats = listOf("Frame rate" to "25.000 fps", "Dropped frames" to "42", "Sample rate" to "44100 Hz"))
        assertEquals("Unknown", info["Selected subtitle track"])
        assertEquals("Unavailable", info["Player audio output"])
        assertFalse("Frame rate" in info || "Dropped frames" in info || "Sample rate" in info)
    }

    @Test fun decoderAndDriverDetailsUseOnlyKnownNamesOnAnAdmittedTrack() {
        val info = rows(state, stats = listOf("Hardware decode" to "mediacodec-copy", "Audio output" to "audiotrack",
            "Video codec" to "avc1.64001f"))
        assertEquals("avc1", info["Video codec"])
        assertEquals("hevc", rows(state, stats = listOf("Video codec" to "hevc (private)"))["Video codec"])
        assertEquals("mediacodec-copy", info["Hardware decode"])
        assertEquals("audiotrack", info["Audio driver"])
        val hostile = rows(state, stats = listOf("Hardware decode" to "private", "Audio output" to "private"))
        assertFalse("private" in hostile.toString())
    }

    @Test fun ownershipOrLoadOrTrackChangeRetiresTheEntireReading() {
        var active = false
        var current = state
        var reads = 0
        fun sample(block: () -> Unit = {}) = samplePlaybackInfo({ active }, state, { current }, claims, sound,
            { null }, { reads++; block(); emptyList() })
        assertTrue(sample().isEmpty())
        assertEquals(0, reads)
        active = true
        assertTrue(sample { active = false }.isEmpty())
        active = true
        for (next in listOf(PlayerState(), state.copy(hasEnded = true), state.copy(hasError = true),
            state.copy(engineFallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED),
            state.copy(audioTracks = listOf(audio.copy(id = 2))), state.copy(subtitleTracks = emptyList()))) {
            current = state
            assertTrue(sample { current = next }.isEmpty())
            assertTrue(sample().isEmpty())
        }
        current = state.copy(positionMs = 3000)
        assertTrue(sample().isNotEmpty())
        assertTrue(sample { throw IllegalStateException("engine retired") }.isEmpty())
    }

    @Test fun bothHostsActuallyRenderGuardedEvidenceInsteadOfReleaseAndDynamicRangeStrings() {
        val root = File("src/main/kotlin/com/vortx/android")
        for (host in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) assertTrue("PlayerScreen(" in File(root, host).readText())
        val chrome = File(root, "player/PlayerChrome.kt").readText()
        val info = chrome.substringAfter("ControlSheet.INFO ->").substringBefore("ControlSheet.GAMEPAD_SHORTCUTS ->")
        assertTrue(info.contains("playbackInfo()") && info.contains("PlaybackInfoRows"))
        assertFalse("playbackInfoOptions(" in chrome || "dynamicRange: String?" in chrome)
        val screen = File(root, "player/PlayerScreen.kt").readText()
        val guards = screen.substringAfter("fun evidenceActive()").substringBefore("val (soundFacts, infoRows)")
        for (term in listOf("originalPlaybackOwner?.isActive", "sourceSwitchState.isSwitching",
            "sourceSwitchState.sessionKey == playbackSessionKey", "engineHolder.get() === engine",
            "builtEngine === engine", "!castOwned", "!playerExitRequested", "ControlSheet.INFO",
            "ControlSheet.AUDIO_SETTINGS")) assertTrue(term, term in guards)
        assertTrue("active = { playbackInfoActive() && diagnosticsView.display === panel }" in screen && "samplePlaybackInfo(" in screen)
        assertTrue("panel.isHdrSdrRatioAvailable" in screen && "panel.hdrSdrRatio" in screen)
        assertTrue("if (soundPanelActive() && engine.audioOutputModeAvailable" in screen)
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
            .substringAfter("val observed = if (metadataRead == null)").substringBefore("val admitted =")
        assertTrue("audioTrackId = selected?.id" in mpv)
        assertTrue("filterOutputRange =" in mpv && "video-out-params/gamma" in mpv && "video-params/gamma" in mpv)
    }
}
