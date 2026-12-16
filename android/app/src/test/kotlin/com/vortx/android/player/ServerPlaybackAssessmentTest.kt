package com.vortx.android.player

import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.player.audio.AudioRouteKind
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class ServerPlaybackAssessmentTest {
    @Test fun onlyClearSupportedTracksFromTheReviewedOriginalCanBeOffered() {
        val current = ServerVideoInput(0, 3840, 2160, PlaybackDynamicRange.DOLBY_VISION,
            selected = true, supported = true, clear = true)
        val second = ServerVideoInput(3, 1920, 1080, PlaybackDynamicRange.SDR,
            selected = false, supported = true, clear = true)
        fun options(vararg videos: ServerVideoInput, hdr: Boolean? = null) = serverVideoAlternatives(videos.toList()) { hdr }
        val available = options(current, second)
        assertEquals(listOf(3), available.map { it.group })
        assertEquals("1920 × 1080 · SDR", available.single().detail)
        assertTrue(options(current).isEmpty())
        assertTrue(options(current, second.copy(selected = true)).isEmpty())
        assertTrue(options(current.copy(selected = false), second).isEmpty())
        assertTrue(options(current, second.copy(group = 0)).isEmpty())
        assertTrue(options(current.copy(clear = false), second).isEmpty())
        for (ineligible in listOf(second.copy(clear = false), second.copy(supported = false), second.copy(width = 0),
            second.copy(height = 32768), second.copy(range = PlaybackDynamicRange.UNKNOWN), second.copy(group = -1))) {
            assertTrue(options(current, ineligible).isEmpty())
        }
        for (range in listOf(PlaybackDynamicRange.HLG, PlaybackDynamicRange.PQ, PlaybackDynamicRange.DOLBY_VISION)) {
            val hdr = second.copy(range = range)
            assertTrue(options(current, hdr).isEmpty())
            assertTrue(options(current, hdr, hdr = false).isEmpty())
            assertEquals(3, options(current, hdr, hdr = true).single().group)
        }
    }

    @Test fun videoChoicesRequireANewCheckOfOwnerDisplayTracksAndLeaseBeforeAnExplicitPick() {
        fun read(name: String) = File("src/main/kotlin/com/vortx/android/player/$name.kt").readText()
        val engine = read("ExoPlayerEngine")
        val adapter = engine.substringAfter("internal fun serverVideoChoices(").substringBefore("internal fun jellyfinTextEvidence(")
        assertTrue("serverVideoAlternatives(" in adapter)
        for (required in listOf("serverReadKey(lease)", "lease.editionHandle", "C.CRYPTO_TYPE_NONE",
            "C.FORMAT_HANDLED", "serverDisplaySupport(", "current()", "TrackSelectionOverride(",
            "MEDIA3_RENDERED_FIRST_FRAME", "activeInputFormats()", "groups.add(group.mediaTrackGroup)")) {
            assertTrue(required, required in adapter)
        }
        assertFalse("setMediaSource(" in adapter || "seekTo(" in adapter || "http" in adapter)
        assertTrue("clearServerVideoOverride()" in engine.substringAfter("private fun load(playable:"))
        val screen = read("PlayerScreen")
        assertTrue("ControlSheet.QUALITY" in screen && "serverVideoChoices(" in screen)
        val chrome = read("PlayerChrome")
        val quality = chrome.substringAfter("ControlSheet.QUALITY ->").substringBefore("ControlSheet.EPISODES ->")
        assertTrue("serverVideoChoices" in quality && "onPick = choice.choose" in quality)
    }

    @Test fun compatibleRoutesUseMeasuredAlternativesAndLeaveSelectionToTheViewer() {
        val alternative = PlayerTrack(13, "private", selected = false, channels = 2, fileAudio = true)
        val choices = original.copy(audioTracks = original.audioTracks + alternative)
        val failed = formats.copy(audio = ServerTrack(12, ServerSupport.UNSUPPORTED))
        val view = rows(choices, failed)
        assertEquals("Audio · supported stereo track available", view["Playback options"])
        assertFalse("private" in view.toString())
        assertNull(rows(choices)["Playback options"])
        assertNull(rows(choices, failed, edition = false)["Playback options"])
        assertNull(rows(choices.copy(audioTracks = original.audioTracks + alternative.copy(fileAudio = false)), failed)["Playback options"])
        assertNull(rows(choices.copy(audioTracks = original.audioTracks + alternative.copy(id = 12)), failed)["Playback options"])
        assertNull(rows(choices.copy(audioTracks = original.audioTracks + alternative.copy(channels = 6)), failed)["Playback options"])
        assertNull(rows(choices, failed.copy(video = ServerSupport.PROTECTED))["Playback options"])
        for (other in listOf(alternative.copy(lang = "fr"), alternative.copy(disposition = TrackDisposition(commentary = true)),
            alternative.copy(disposition = TrackDisposition(described = true)), alternative.copy(id = -1))) {
            assertNull(choices.copy(audioTracks = original.audioTracks + other).serverStereoAlternative())
        }
        assertNull(choices.copy(audioTracks = choices.audioTracks + alternative.copy(id = 14)).serverStereoAlternative())
        assertNull(choices.copy(hasEnded = true).serverStereoAlternative())
        assertNull(choices.copy(startupEvidence = PlaybackStartupEvidence.AWAITING).serverStereoAlternative())
        val surround = choices.copy(audioTracks = listOf(voice.copy(channels = 6, fileAudio = true), alternative),
            metadata = choices.metadata.copy(audioChannels = 6))
        assertEquals(alternative, surround.serverStereoAlternative())
        assertNotNull(rows(surround)["Playback options"])
        assertNull(rows(surround, receiver = SoundPanelFacts())["Playback options"])
        assertNull(rows(surround, receiver = SoundPanelFacts(AudioRouteKind.HDMI, AudioOutputReading(encoded = true)))["Playback options"])
    }

    private val voice = PlayerTrack(12, "private name", selected = true, channels = 2)
    private val original = PlayerState(
        metadata = PlaybackMetadata(1920, 1080, PlaybackDynamicRange.SDR, audioSelected = true,
            audioTrackId = 12, audioChannels = 2),
        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
        audioTracks = listOf(voice),
    )
    private val output = SoundPanelFacts(AudioRouteKind.WIRED, AudioOutputReading(pcmChannels = 2))
    private val formats = ServerFormats(ServerSupport.HANDLED, ServerTrack(12, ServerSupport.HANDLED),
        null, overlay = false)
    private fun rows(state: PlayerState = original, tracks: ServerFormats = formats,
                     receiver: SoundPanelFacts = output, hdr: Boolean? = null, edition: Boolean = true) =
        serverPlaybackAssessment(state, tracks, receiver, hdr, edition).toMap()

    @Test fun selectedFormatsSurviveFortyRoleLayoutAndCaptionCombinationsWithoutReadingLabels() {
        val subtitles = listOf(null, "application/x-subrip", "application/pgs", "application/dvbsubs", "text/vtt")
        for (mime in subtitles) for (forced in listOf(false, true)) for (commentary in listOf(false, true))
            for (sidecar in listOf(false, true)) {
                val selected = voice.copy(disposition = TrackDisposition(commentary = commentary))
                val other = voice.copy(id = 31, selected = false, disposition = TrackDisposition(commentary = !commentary))
                val caption = PlayerTrack(41, "https://private.invalid/token", forced = forced, selected = true)
                val state = original.copy(audioTracks = listOf(other, selected),
                    subtitleTracks = if (mime == null) emptyList() else listOf(caption, caption.copy(id = 39, selected = false)))
                val measured = formats.copy(caption = mime?.let {
                    ServerTrack(41, ServerSupport.HANDLED, serverCaptionType(it), sidecar)
                })
                val info = rows(state, measured)
                assertEquals(info, rows(state.copy(audioTracks = state.audioTracks.reversed(),
                    subtitleTracks = state.subtitleTracks.reversed()), measured))
                assertEquals(commentary, "Commentary" in info.getValue("Audio selection"))
                val result = info.getValue("Captions")
                assertEquals(mime != null && forced, "Forced" in result)
                assertEquals(mime != null && sidecar, "Sidecar" in result)
                assertEquals(mime in listOf("application/pgs", "application/dvbsubs"), "Image" in result)
                assertEquals("Media3 supports the selected formats", info["Compatibility"])
                assertFalse(info.toString().contains("private"))
            }
    }

    @Test fun decoderLimitsImageCaptionsHdrAndReceiverChangesAreExplainedWithoutAConversion() {
        val captions = original.copy(subtitleTracks = listOf(PlayerTrack(32, "", selected = true, forced = true)))
        val image = ServerTrack(32, ServerSupport.UNSUPPORTED, ServerCaptions.IMAGE)
        val report = rows(captions, formats.copy(caption = image))
        assertTrue(report.getValue("Captions").contains("Image"))
        assertTrue(report.getValue("Captions").contains("try a text track"))
        assertTrue(report.getValue("Compatibility").contains("limit"))
        assertTrue(rows(tracks = formats.copy(video = ServerSupport.EXCEEDS)).getValue("Video decoder").contains("exceeds"))
        assertTrue(rows(tracks = formats.copy(audio = ServerTrack(12, ServerSupport.PROTECTED)))
            .getValue("Audio selection").contains("protection"))
        for (range in listOf(PlaybackDynamicRange.PQ, PlaybackDynamicRange.HLG, PlaybackDynamicRange.DOLBY_VISION)) {
            val state = original.copy(metadata = original.metadata.copy(dynamicRange = range))
            assertTrue(rows(state, hdr = false).getValue("Display capability").contains("not advertised"))
            assertTrue(rows(state).getValue("Display capability").contains("unknown"))
            assertTrue(rows(state, hdr = true).getValue("Display capability").contains("advertised"))
        }
        val surround = original.copy(metadata = original.metadata.copy(audioChannels = 6),
            audioTracks = listOf(voice.copy(channels = 6)))
        assertTrue(rows(surround).getValue("Output check").contains("2-channel PCM"))
        assertTrue(rows(receiver = SoundPanelFacts()).getValue("Output check").contains("unknown"))
        assertTrue(rows(receiver = SoundPanelFacts(AudioRouteKind.HDMI, AudioOutputReading(encoded = true)))
            .getValue("Output check").contains("unconfirmed"))
        assertEquals("App-rendered text", rows(tracks = formats.copy(overlay = true))["Captions"])
        assertTrue(rows(edition = false).getValue("Server playback").contains("unconfirmed"))
        assertTrue(rows(original.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))
            .getValue("Compatibility").contains("unconfirmed"))
        assertTrue(rows().getValue("Server playback").contains("no conversion requested"))
    }

    @Test fun unknownFormatsNeverBecomeSupportedAndReusedSelectorsDiscardTheOldRead() {
        assertEquals(ServerCaptions.UNKNOWN, serverCaptionType("https://private.invalid/track.vtt"))
        val replacement = original.copy(audioTracks = listOf(voice.copy(id = 13)))
        assertTrue(rows(replacement).isEmpty())
        assertTrue(rows(original.copy(audioTracks = listOf(voice, voice))).isEmpty())
        assertTrue(rows(original.copy(subtitleTracks = listOf(PlayerTrack(7, "test", selected = true)))).isEmpty())
        assertTrue(rows(original.copy(hasError = true)).isEmpty())
        assertTrue(rows(original.copy(hasEnded = true)).isEmpty())
        assertTrue(rows(original.copy(metadata = original.metadata.copy(audioTrackId = 20)))
            .getValue("Output check").contains("unconfirmed"))
        assertTrue(rows(tracks = formats.copy(video = ServerSupport.UNKNOWN))
            .getValue("Compatibility").contains("unconfirmed"))
    }

    @Test fun reusedAudioSelectorCannotConfirmANewLanguageBeforeTheDecoderCatchesUp() {
        val mismatch = original.copy(metadata = original.metadata.copy(audioLanguage = "en"),
            audioTracks = listOf(voice.copy(lang = "fr")))
        fun info(s: PlayerState) = samplePlaybackInfo({ true }, s, { s }, null, output, { null }, { emptyList() }).toMap()
        assertEquals("Unavailable", info(mismatch)["Player audio output"])
        assertEquals("Unavailable", info(mismatch)["Expected Android route"])
        assertEquals("Compatibility unconfirmed", rows(mismatch)["Compatibility"])
        assertEquals("Current audio input unconfirmed", rows(mismatch)["Output check"])
        assertFalse(rows(mismatch).getValue("Audio selection").contains("supported"))
        val matched = mismatch.copy(metadata = mismatch.metadata.copy(audioLanguage = "fra-FR"))
        assertEquals("Wired", info(matched)["Expected Android route"])
        assertEquals("Media3 supports the selected formats", rows(matched)["Compatibility"])
        assertEquals("2-channel PCM output", rows(matched)["Output check"])
    }

    @Test fun sameTitleDifferentLeaseAndRetiredReaderHaveNoEvidenceOrControls() {
        var active = true
        val original = MediaServerPlayback("opaque", "private", null, { active }, {}, editionHandle = "same")
        val replacement = MediaServerPlayback("opaque", "private", null, { true }, {}, editionHandle = "same")
        assertTrue(serverMountMatches(original, original, "opaque"))
        assertFalse(serverMountMatches(original, replacement, "opaque"))
        assertFalse(serverMountMatches(original, original, "another"))
        active = false
        assertFalse(serverMountMatches(original, original, "opaque"))
        original.close()
        active = true
        assertFalse(serverMountMatches(original, original, "opaque"))
        replacement.close()
    }

    @Test fun alternateServerCutsCannotEnterTheAutomaticReleaseLadder() {
        val hit = com.vortx.android.mediaserver.MediaServerHit(
            com.vortx.android.mediaserver.MediaServerKind.JELLYFIN, "item", "Movie", "movie",
            "mkv", 1080, "private", java.util.UUID.randomUUID(), "Server", 500000000L, "Movie English 1080p",
            mediaSourceId = "cut-one", editionId = "cut-one", partId = "cut-one", hasAlternateCuts = true)
        val source = com.vortx.android.mediaserver.MediaServerRepository.synthetic(hit).copy(nativePlaybackToken = "row")
        val mounted = com.vortx.android.model.Playable("opaque", "Movie", watchPartyVideoId = "film")
        assertTrue(source.isMediaServer)
        assertNull(source.sourceInstallation)
        assertNull(com.vortx.android.engine.WatchedRelease.capture(source, mounted, 1080, "en", 2L))
    }

    @Test fun liveInfoSamplesOnlyTheMountedServerAndNavigationNeverChoosesATrackOrSource() {
        fun read(name: String) = File("src/main/kotlin/com/vortx/android/player/$name.kt").readText()
        val engine = read("ExoPlayerEngine")
        val sample = engine.substringAfter("internal fun serverFileInfo(").substringBefore("private fun activeInputFormats(")
        for (term in listOf("player.currentTracks", "group.isTrackSelected(", "group.getTrackSupport(",
            "mapTracks(tracks)", "ownsSubtitle(", "sidecarIdentities.existingId", "serverPlaybackAssessment(")) {
            assertTrue(term, term in sample)
        }
        val screen = read("PlayerScreen")
        assertTrue("engine.serverFileInfo(" in screen && "serverMountMatches(" in screen)
        assertTrue("engine.serverReadKey(serverFile) != serverRead" in screen && "serverStereoAlternative()" in screen)
        assertTrue("format.cryptoType == C.CRYPTO_TYPE_NONE && format.drmInitData == null" in engine)
        val picker = read("PlayerChrome").substringAfter("ControlSheet.AUDIO ->").substringBefore("ControlSheet.AUDIO_LANGUAGE ->")
        assertTrue("Supported stereo" in picker && "serverStereoTrack() == track" in picker)
        val info = read("PlayerChrome").substringAfter("ControlSheet.INFO ->").substringBefore("ControlSheet.GAMEPAD_SHORTCUTS ->")
        for (sheet in listOf("AUDIO", "SUBTITLE", "SOURCES")) assertTrue("ControlSheet.$sheet" in info)
        for (action in listOf("onSelectAudio(", "onSelectSubtitle(", "onSwitchSource(", "onSelectEnginePreference("))
            assertFalse(action in info)
        assertTrue("playbackInfo().isNotEmpty()" in info)
        assertFalse("http" in sample || "transcod" in sample.lowercase())
    }
}
