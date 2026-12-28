package com.vortx.android.player

import android.media.AudioFormat
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import java.io.File
import org.junit.Assert.*
import org.junit.Test
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking

@UnstableApi
class PlaybackInfoDetailsTest {
    private val state = PlayerState(
        metadata = PlaybackMetadata(width = 3840, height = 1600, dynamicRange = PlaybackDynamicRange.HLG,
            audioSelected = true, audioCodec = "audio/opus", audioChannels = 6, audioTrackId = 7),
        audioTracks = listOf(PlayerTrack(7, "untrusted", null, selected = true, channels = 6)), seekLoad = 8,
    )

    private fun rows(
        stats: List<Pair<String, String>>, input: PlayerState = state, actual: () -> PlayerState = { input },
        sound: SoundPanelFacts = SoundPanelFacts(),
    ) = samplePlaybackInfo({ true }, input, actual, null, sound, { null }, { stats }).toMap()

    @Test fun activeMeasurementsAreDistinctFromInputAndDisplayCapabilities() {
        val info = rows(listOf("Player" to "Media3", "Container" to "video/x-matroska",
            "Video format" to "video/hevc", "Video decoder mode" to "Hardware",
            "Audio decoder mode" to "Software", "Audio bitrate" to "384 kbps",
            "Input layout" to "5.1(side)", "Sample rate" to "48000 Hz"))
        assertEquals("Media3", info["Player"])
        assertEquals("Matroska", info["Container"])
        assertEquals("HEVC", info["Video codec"])
        assertEquals("Hardware", info["Video decoder mode"])
        assertEquals("Software", info["Audio decoder mode"])
        assertEquals("384 kbps", info["Audio bitrate"])
        assertEquals("5.1(side)", info["Input layout"])
        assertEquals("48000 Hz", info["Sample rate"])
        assertEquals("Unavailable", info["Player audio output"])
        assertEquals("Unknown", info["Display HDR output"])
    }

    @Test fun loadReplacementWithIdenticalMetadataDropsTheSampleBeforeAndAfterRead() {
        var current = state
        val prior = state.copy(seekLoad = 7)
        assertTrue(rows(emptyList(), prior, { current }).isEmpty())
        val info = samplePlaybackInfo({ true }, state, { current }, null, SoundPanelFacts(), { null }, {
            current = state.copy(seekLoad = 9)
            listOf("Frame rate" to "23.976 fps")
        })
        assertTrue(info.isEmpty())
    }

    @Test fun invalidNumbersAndArbitraryNamesAreOmittedEvenForAnAdmittedTrack() {
        val info = rows(listOf("Player" to "private", "Container" to "private.mkv",
            "Video format" to "private.hevc", "Video decoder mode" to "private",
            "Audio decoder mode" to "private", "Input layout" to "7.1", "Audio bitrate" to "0 kbps",
            "Sample rate" to "0 Hz", "Frame rate" to "0.000 fps", "Video bitrate" to "0 kbps"))
        for (key in listOf("Player", "Container", "Video codec", "Video decoder mode", "Audio decoder mode",
            "Input layout", "Audio bitrate", "Sample rate", "Frame rate", "Video bitrate")) assertFalse(key, key in info)
    }

    @Test fun unconfirmedAudioAndAbsentVideoCannotSupplyDecoderOrLayoutRows() {
        val stats = listOf("Video format" to "av1", "Video decoder mode" to "Software",
            "Audio decoder mode" to "Hardware", "Input layout" to "5.1", "Audio bitrate" to "640 kbps")
        val video = rows(stats, state.copy(audioTracks = emptyList()))
        assertEquals("AV1", video["Video codec"])
        for (key in listOf("Audio decoder mode", "Input layout", "Audio bitrate")) assertFalse(key, key in video)
        val audio = rows(stats, state.copy(metadata = state.metadata.copy(width = 0, height = 0)))
        assertEquals("Hardware", audio["Audio decoder mode"])
        assertFalse("Video codec" in audio || "Video decoder mode" in audio)
    }

    @Test fun phoneAndTvShareDirectMoreEntryAndOnlySampleInsideVisibleInfo() {
        fun source(path: String) = File("src/$path/kotlin/com/vortx/android/player")
        val chrome = source("main").resolve("PlayerChrome.kt").readText()
        val more = chrome.substringAfter("ControlSheet.MORE ->").substringBefore("ControlSheet.PLAYER_SETTINGS ->")
        assertTrue(PlayerShortcut.INFO in PlayerControlLayout.Default.more { true })
        assertEquals(ControlSheet.INFO, PlayerShortcut.INFO.sheet)
        assertTrue("PlayerShortcut.INFO -> liveEngineLabel" in more && "activate(action, ::openMoreSubsheet)" in more)
        val screen = source("main").resolve("PlayerScreen.kt").readText()
        assertTrue("!pip.isInPip" in screen.substringAfter("fun playbackInfoActive()").substringBefore("val adjustment ="))
        val polling = screen.substringAfter("val (soundFacts, infoRows)").substringBefore("fun gamepadContext()")
        assertTrue("repeatOnLifecycle(Lifecycle.State.STARTED)" in polling && "engine.readPlaybackInfo(" in polling)
        assertTrue("playerState.seekLoad" in polling && "finally" in polling && "rows = emptyList()" in polling)
        val exo = source("main").resolve("ExoPlayerEngine.kt").readText()
        for (kind in listOf("Audio", "Video")) {
            assertTrue("on${kind}DecoderInitialized(" in exo)
            assertTrue("on${kind}DecoderReleased(" in exo)
        }
        val native = source("full").resolve("mpv/MpvPlayer.kt").readText().substringAfter("override suspend fun readPlaybackInfo(")
            .substringBefore("override fun decodedVideoSize(")
        for (field in listOf("Dispatchers.IO", "metadataLoadIdentity.capture", "metadataLoadIdentity.accepts",
            "readMpvPlaybackInfo(")) assertTrue(field, field in native)
    }

    @Test fun decoderReceiptsRetireAcrossEqualLoadsAndLateEventsCannotRepopulateThem() {
        val metadata = ExoMetadataInputs()
        val first = ExoMetadataInputs.Context(metadata.begin(), MediaPeriodId("same", 1L))
        metadata.observeCurrent(first)
        metadata.decoder(first, true, "c2.android.avc.decoder")
        metadata.decoder(first, false, "c2.android.opus.decoder")
        assertEquals("c2.android.avc.decoder", metadata.decoderFor(true)?.name)
        assertEquals("c2.android.opus.decoder", metadata.decoderFor(false)?.name)
        val next = first.copy(period = MediaPeriodId("next", 2L))
        metadata.observeCurrent(next)
        assertNull(metadata.decoderFor(true))
        metadata.observeCurrent(first)
        assertNull(metadata.decoderFor(true))
        metadata.observeCurrent(next)
        metadata.decoder(next, true, "c2.android.hevc.decoder")
        metadata.releaseDecoder(first, true, "c2.android.avc.decoder")
        assertEquals("c2.android.hevc.decoder", metadata.decoderFor(true)?.name)
        metadata.releaseDecoder(next, true, "c2.android.hevc.decoder")
        assertNull(metadata.decoderFor(true))
        val second = ExoMetadataInputs.Context(metadata.begin(), MediaPeriodId("same", 1L))
        metadata.observeCurrent(second)
        metadata.decoder(first, false, "c2.android.aac.decoder")
        assertNull(metadata.decoderFor(false))
        metadata.decoder(second, false, "c2.android.aac.decoder")
        metadata.disableAudio(second)
        assertNull(metadata.decoderFor(false))
        metadata.release()
        metadata.decoder(second, true, "c2.android.avc.decoder")
        assertNull(metadata.decoderFor(true))
    }

    @Test fun outputReceiptDistinguishesDecodedPcmFromEncodedTransport() {
        val pcm = media3AudioReading(AudioFormat.ENCODING_PCM_FLOAT, AudioFormat.CHANNEL_OUT_STEREO, 48000)
        val rows = rows(listOf("Sample rate" to "96000 Hz"), sound = SoundPanelFacts(output = pcm))
        assertEquals("96000 Hz", rows["Sample rate"])
        assertEquals("48000 Hz", rows["Output sample rate"])
        assertEquals("Float PCM", rows["Output format"])
        assertEquals("Stereo", rows["Output layout"])
        assertEquals("PCM · 2 channels", rows["Player audio output"])
        val encoded = mpvAudioReading("audiotrack", "spdif-eac3", 2, null, 192000, "stereo")
        val carrier = rows(emptyList(), sound = SoundPanelFacts(output = encoded))
        assertEquals("Encoded audio", carrier["Player audio output"])
        assertEquals("EAC3", carrier["Output format"])
        assertNull(carrier["Output layout"])
        assertNull(carrier["Output sample rate"])
        assertFalse("passthrough" in carrier.toString().lowercase())
        val noInput = rows(emptyList(), state.copy(audioTracks = emptyList()), sound = SoundPanelFacts(output = pcm))
        for (key in listOf("Output sample rate", "Output format", "Output layout")) assertNull(noInput[key])
    }

    @Test fun groupedPresentationRemovesMissingValuesAndKeepsProviderClaimsAwayFromReadings() {
        val sections = playbackInfoSections(listOf("Source claims" to "4K · Dolby Vision",
            "Video input" to "1920 × 800 · SDR", "Player" to "Media3", "Display HDR output" to "Unknown",
            "Active Android audio route" to "Unavailable", "Dropped frames" to "0", "Output format" to "16-bit PCM",
            "Sample rate" to "48000 Hz", "Audio input" to "Opus", "Video decoder" to "supported by Media3"))
        assertEquals(listOf(PlaybackInfoSection.PLAYER, PlaybackInfoSection.VIDEO, PlaybackInfoSection.AUDIO,
            PlaybackInfoSection.OUTPUT, PlaybackInfoSection.PERFORMANCE, PlaybackInfoSection.SOURCE), sections.keys.toList())
        assertEquals("0", sections.getValue(PlaybackInfoSection.PERFORMANCE).single().second)
        assertEquals("1920 × 800 · SDR", sections.getValue(PlaybackInfoSection.VIDEO).single().second)
        assertTrue(sections.getValue(PlaybackInfoSection.SOURCE).any { it.first == "Source claims" })
        assertFalse("Unknown" in sections.toString() || "Unavailable" in sections.toString())
        assertTrue(playbackInfoSections(listOf("Video input" to "Unknown")).isEmpty())
    }

    @Test fun onlyAnExactRegisteredDecoderCanProveAcceleratedOrSoftwareDecoding() {
        val avc = "c2.android.avc.decoder"
        val hevc = "OMX.vendor.hevc.decoder"
        val codecs = mapOf(avc to DecoderMode.SOFTWARE, hevc to DecoderMode.HARDWARE)
        assertEquals("Software", media3DecoderRows("Video", avc, codecs).toMap()["Video decoder mode"])
        assertEquals(hevc, media3DecoderRows("Video", hevc, codecs).toMap()["Video decoder component"])
        assertEquals("Hardware", media3DecoderRows("Video", hevc, codecs).toMap()["Video decoder mode"])
        assertTrue(media3DecoderRows("Video", avc, emptyMap()).isEmpty())
        assertTrue(media3DecoderRows("Audio", null, codecs).isEmpty())
        assertTrue(media3DecoderRows("Audio", "OMX.vendor/private", mapOf("OMX.vendor/private" to DecoderMode.HARDWARE)).isEmpty())
        val unknown = media3DecoderRows("Video", hevc, mapOf(hevc to DecoderMode.UNKNOWN)).toMap()
        assertNull(unknown["Video decoder mode"])
        assertEquals(hevc, unknown["Video decoder component"])
    }

    @Test fun closingOrCancellingTheSheetDuringBackgroundReadsCannotPublishThePreviousSample() = runBlocking {
        var active = false
        suspend fun read(block: () -> List<Pair<String, String>>?) =
            readVisiblePlaybackInfo({ active }) { block() }
        assertNull(read { throw AssertionError("read a hidden sheet") })
        active = true
        val stats = listOf("Player" to "Media3")
        assertEquals(stats, read { stats })
        assertNull(read { null })
        assertNull(read { throw IllegalStateException("retired") })
        assertNull(read { throw UnsatisfiedLinkError("retired") })
        try {
            read { throw CancellationException() }
            fail("The cancelled reader must exit")
        } catch (_: CancellationException) {}
        assertNull(read { active = false; stats })
    }

    @Test fun phoneAndTvUseReadableGroupedRowsAndLocalizedActions() {
        val source = File("src/main/kotlin/com/vortx/android/player")
        val chrome = source.resolve("PlayerChrome.kt").readText()
        val info = chrome.substringAfter("ControlSheet.INFO ->").substringBefore("ControlSheet.GAMEPAD_SHORTCUTS ->")
        assertTrue("LocalGlassOpaque provides true" in info)
        val rows = source.resolve("PlaybackInfoRows.kt").readText()
        for (needle in listOf("playbackInfoSections(rows)", "heading()", "mergeDescendants = true",
            "key(section, label)", ".focusable()", "min = 48.dp")) assertTrue(needle, needle in rows)
        fun labels(folder: String): Set<String> {
            val file = File("src/main/res/$folder/strings_playback_info.xml")
            val tags = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(file).getElementsByTagName("string")
            return (0 until tags.length).map { index ->
                val element = tags.item(index) as org.w3c.dom.Element
                assertTrue(element.textContent.isNotBlank())
                element.getAttribute("name")
            }.toSet()
        }
        val defaults = labels("values")
        assertEquals(defaults, labels("values-ru"))
        for (key in listOf("title", "close", "empty", "section_video", "section_audio", "section_output",
            "section_performance", "section_source")) assertTrue("playback_info_$key" in defaults)
    }

    @Test fun invalidOrMismatchedOutputFieldsNeverLeakThroughTheDisplay() {
        val bad = AudioOutputReading(pcmChannels = 2, formatLabel = "private/path", sampleRate = -1, layout = "5.1")
        val info = rows(emptyList(), sound = SoundPanelFacts(output = bad))
        for (key in listOf("Output format", "Output sample rate", "Output layout")) assertFalse(key, key in info)
        val crossed = rows(emptyList(), sound = SoundPanelFacts(output = bad.copy(formatLabel = "EAC3")))
        assertFalse("Output format" in crossed)
        val encoded = rows(emptyList(), sound = SoundPanelFacts(output = bad.copy(encoded = true, formatLabel = "Float PCM")))
        assertFalse("Output format" in encoded || "Output layout" in encoded)
    }

    @Test fun audioOnlyPlaybackCannotRetainVideoRangeAndItsInputCodecIsPreserved() {
        val input = state.metadata.copy(width = 0, height = 0, filterOutputRange = PlaybackDynamicRange.PQ)
        for ((codec, expected) in mapOf("audio/vnd.dts.hd" to "DTS-HD", "audio/vorbis" to "Vorbis", "ac4" to "AC4")) {
            val audio = rows(emptyList(), state.copy(metadata = input.copy(audioCodec = codec)))
            assertEquals("Unknown", audio["Video input"])
            assertNull(audio["Video after filters"])
            assertEquals("$expected · 6 channels", audio["Audio input"])
        }
    }
}
