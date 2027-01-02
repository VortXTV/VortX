package com.vortx.android.player

import androidx.media3.common.MimeTypes
import androidx.media3.common.Format
import androidx.media3.common.Timeline
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ExoPlayerEngineStatePolicyTest {
    @Test
    fun `error then healthy load starts from fresh per-item state`() {
        val failed = PlayerState(
            positionMs = 42_000L,
            durationMs = 90_000L,
            bufferedPositionMs = 60_000L,
            isBuffering = true,
            hasEnded = true,
            audioTracks = listOf(PlayerTrack(1, "Old audio")),
        ).withPlaybackError()

        assertTrue(failed.hasError)
        val healthy = freshPlayerStateForLoad().withPlaybackStatus(buffering = false, ended = false)

        assertEquals(PlayerState(), healthy)
        assertFalse(healthy.hasError)
        assertFalse(healthy.hasEnded)
        assertTrue(healthy.audioTracks.isEmpty())
    }

    @Test
    fun `ended and error transitions are mutually exclusive`() {
        val error = PlayerState(hasEnded = true, isBuffering = true).withPlaybackError()
        assertTrue(error.hasError)
        assertFalse(error.hasEnded)
        assertFalse(error.isBuffering)

        val ended = freshPlayerStateForLoad().withPlaybackStatus(buffering = true, ended = true)
        assertTrue(ended.hasEnded)
        assertFalse(ended.hasError)
        assertFalse(ended.isBuffering)
    }

    @Test
    fun `late Media3 callbacks cannot buffer or finish an already failed item`() {
        val failed = PlayerState(positionMs = 8_000L, isBuffering = true).withPlaybackError()
        for (buffering in listOf(false, true)) for (ended in listOf(false, true)) {
            assertEquals(failed, failed.withPlaybackStatus(buffering, ended))
        }
        val next = freshPlayerStateForLoad().withPlaybackStatus(buffering = true, ended = false)
        assertTrue(next.isBuffering)
        assertFalse(next.hasError)
        assertFalse(next.hasEnded)
    }

    @Test
    fun `repeated mute and unmute preserve the desired volume`() {
        val firstMute = ExoMuteState().transitionTo(requestedMuted = true, currentVolume = 0.72f)
        val changedWhileMuted = firstMute.state.withRequestedVolume(0.44f)
        val repeatedMute = changedWhileMuted.state.transitionTo(
            requestedMuted = true,
            currentVolume = changedWhileMuted.outputVolume,
        )
        val firstUnmute = repeatedMute.state.transitionTo(requestedMuted = false, currentVolume = repeatedMute.outputVolume)
        val repeatedUnmute = firstUnmute.state.transitionTo(requestedMuted = false, currentVolume = firstUnmute.outputVolume)

        assertEquals(0f, firstMute.outputVolume, 0f)
        assertEquals(0f, changedWhileMuted.outputVolume, 0f)
        assertEquals(0.44f, repeatedMute.state.restoreVolume, 0f)
        assertEquals(0.44f, firstUnmute.outputVolume, 0f)
        assertEquals(0.44f, repeatedUnmute.outputVolume, 0f)
    }

    @Test
    fun `resume admission uses one strict five-second floor`() {
        assertNull(admittedResumePosition(-1L))
        assertNull(admittedResumePosition(0L))
        assertNull(admittedResumePosition(5_000L))
        assertEquals(5_001L, admittedResumePosition(5_001L))
        assertEquals(45_000L, admittedResumePosition(45_000L))
    }

    @Test
    fun `load and callbacks stay wired to state resume and subtitle policies`() {
        val source = readSource("ExoPlayerEngine.kt")
        val loadStart = source.indexOf("override fun load(playable: Playable)")
        val loadEnd = source.indexOf("override fun play()", startIndex = loadStart)
        val load = source.substring(loadStart, loadEnd)
        val serverBranch = load.indexOf("if (server != null)")

        assertTrue(load.indexOf("_state.value = freshPlayerStateForLoad()") in 0 until serverBranch)
        assertTrue(load.indexOf("val subtitleConfigs =") in 0 until serverBranch)
        assertEquals(3, load.split("admittedResumePosition(playable.startPositionMs)").size - 1)
        loadRoutes(source).forEach { route ->
            val prepare = route.indexOf("player.prepare()")
            val resume = route.indexOf("(remountPositionMs ?: admittedResumePosition(playable.startPositionMs))?.let(player::seekTo)")
            assertTrue(resume in 0 until prepare)
            assertTrue(route.indexOf("createExternalSubtitleSources(subtitleConfigs,") in 0 until resume)
        }
        assertTrue(source.contains("_state.value = _state.value.withPlaybackError()"))
        assertTrue(source.contains("_state.value = _state.value.withPlaybackStatus("))
    }

    @Test
    fun `subtitle remount preserves paused and early playback intent`() {
        val paused = ExoPlayerEngine.ExoSubtitleRemountIntent(2_000L, false)
        assertEquals(2_000L, paused.positionMs)
        assertFalse(paused.playWhenReady)
        val playing = ExoPlayerEngine.ExoSubtitleRemountIntent(0L, true)
        assertEquals(0L, playing.positionMs)
        assertTrue(playing.playWhenReady)
        val source = readSource("ExoPlayerEngine.kt")
        assertTrue(source.contains("ExoSubtitleRemountIntent(player.currentPosition.coerceAtLeast(0L), player.playWhenReady)"))
        assertTrue(source.contains("load(updated, playWhenReady = intent.playWhenReady, remountPositionMs = intent.positionMs)"))
        assertEquals(3, source.split("player.playWhenReady = playWhenReady").size - 1)
        loadRoutes(source).forEach { route ->
            val media = route.indexOf("player.setMediaSource(")
            val intent = route.indexOf("player.playWhenReady = playWhenReady")
            assertTrue(media in 0 until intent)
            assertTrue(intent in 0 until route.indexOf("player.prepare()"))
        }
        assertFalse(source.contains("player.playWhenReady = true"))
    }

    @Test
    fun `trusted ordinary Media3 streams use a redirect-capable default factory`() {
        val source = readSource("ExoPlayerEngine.kt")
        val loadStart = source.indexOf("override fun load(playable: Playable)")
        val loadEnd = source.indexOf("override fun play()", startIndex = loadStart)
        val load = source.substring(loadStart, loadEnd)

        assertTrue(source.contains("val http = DefaultHttpDataSource.Factory().apply"))
        assertTrue(source.contains("setAllowCrossProtocolRedirects(true)"))
        assertTrue(source.contains("DefaultDataSource.Factory(appContext, http)"))
        assertTrue(source.contains("CommunityJsMedia3DataSourceFactory(rootUrl, scopedHeaders)"))
        assertFalse(source.contains("DefaultDataSource.Factory(appContext, CommunityJsMedia3DataSourceFactory"))
        assertTrue(load.contains("val videoDataSource = media3DataSourceFactory"))
        assertTrue(load.contains("SingleSampleMediaSource") || source.contains("SingleSampleMediaSource.Factory"))
        assertFalse(load.contains("else {\n            DefaultMediaSourceFactory(appContext)"))
    }

    @Test
    fun `signed and declared extensionless subtitle urls resolve safely`() {
        assertEquals(
            MimeTypes.APPLICATION_SUBRIP,
            externalSubtitleMimeDecision("https://cdn.example/subtitle.srt?X-Amz-Signature=abc").mimeType,
        )
        assertEquals(
            MimeTypes.TEXT_VTT,
            externalSubtitleMimeDecision("https://cdn.example/subtitle?id=7&format=vtt&sig=abc").mimeType,
        )
        assertEquals(
            MimeTypes.APPLICATION_SUBRIP,
            externalSubtitleMimeDecision(
                "https://cdn.example/download?response-content-disposition=attachment%3B%20filename%3Dmovie.srt&sig=abc",
            ).mimeType,
        )
        assertEquals(
            MimeTypes.APPLICATION_SUBRIP,
            externalSubtitleMimeDecision("https://cdn.example/subtitle.srt?format=vtt&sig=abc").mimeType,
        )
    }

    @Test
    fun `unsafe or opaque extensionless subtitle is rejected with an explicit reason`() {
        listOf(
            "https://cdn.example/subtitle/opaque-token?sig=abc",
            "https://cdn.example/subtitle.xml?sig=abc",
            "https://cdn.example/subtitle?format=%broken",
        ).forEach { url ->
            val decision = externalSubtitleMimeDecision(url)
            assertNull(decision.mimeType)
            assertNotNull(decision.rejectionReason)
        }
    }

    @Test
    fun `capability policy stays explicit and chrome gates unsupported controls`() {
        val engineContract = readSource("PlayerEngine.kt")
        val chrome = readSource("PlayerChrome.kt")

        listOf(
            "subtitleDelayAvailable",
            "audioDelayAvailable",
            "audioOutputModeAvailable",
            "hdrToneMapAvailable",
            "secondarySubtitleAvailable",
            "hardwareDecodingAvailable",
        ).forEach { capability ->
            assertTrue("$capability must default closed", engineContract.contains("val $capability: Boolean get() = false"))
        }
        assertTrue(chrome.contains("if (hardwareDecodingAvailable)"))
        assertTrue(chrome.contains("if (hdrToneMapAvailable)"))
        assertTrue(chrome.contains("if (secondarySubtitleAvailable && state.subtitleTracks.size >= 2)"))
        assertTrue(visibleAudioOutputModes(available = false).isEmpty())
        assertEquals(AudioOutputMode.entries, visibleAudioOutputModes(available = true))
    }

    @Test
    fun `metadata replacement uses distinct load identity even for same URL ABA`() {
        val inputs = ExoMetadataInputs()
        val format = Format.Builder().setWidth(3840).setHeight(2160).build()
        val first = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", 1L))
        inputs.observeCurrent(first); inputs.video(first, format)
        assertEquals(format, inputs.snapshot(first.load, "A").first)
        val second = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("B", 2L))
        inputs.observeCurrent(second)
        inputs.video(first, format) // Delayed old decoder event cannot label B.
        assertNull(inputs.snapshot(second.load, "B").first)
        val third = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", 3L))
        inputs.observeCurrent(third); inputs.video(first, format)
        assertNull(inputs.snapshot(third.load, "A").first)
        inputs.video(third, format)
        assertEquals(format, inputs.snapshot(third.load, "A").first)
        assertNull(inputs.snapshot(first.load, "A").first)
    }

    @Test
    fun `metadata current period and sequence must match decoder event`() {
        val inputs = ExoMetadataInputs()
        val tag = inputs.begin()
        val current = ExoMetadataInputs.Context(tag, MediaPeriodId("period", 1L))
        val future = ExoMetadataInputs.Context(tag, MediaPeriodId("period", 2L))
        val format = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_AAC).build()
        inputs.observeCurrent(current); inputs.audio(future, format)
        assertNull(inputs.snapshot(tag, "period").second)
        inputs.observeCurrent(future)
        assertEquals(format, inputs.snapshot(tag, "period").second)
        assertNull(inputs.snapshot(tag, "foreign-period").second)
        inputs.observeCurrent(null)
        assertNull(inputs.snapshot(tag, "period").second)
    }

    @Test
    fun `metadata failure is sticky until fresh load and release cannot reopen`() {
        val inputs = ExoMetadataInputs()
        val first = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", 1L))
        val format = Format.Builder().setWidth(1920).setHeight(1080).build()
        inputs.observeCurrent(first); inputs.video(first, format); inputs.fail()
        inputs.observeCurrent(first); inputs.video(first, format)
        assertNull(inputs.snapshot(first.load, "A").first)
        val second = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("B", 2L))
        inputs.observeCurrent(second); inputs.video(second, format)
        assertEquals(format, inputs.snapshot(second.load, "B").first)
        inputs.release()
        val afterRelease = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("C", 3L))
        inputs.observeCurrent(afterRelease); inputs.video(afterRelease, format)
        assertTrue(inputs.isReleased)
        assertNull(inputs.snapshot(afterRelease.load, "C").first)
        val state = PlayerState(positionMs = 42L, metadata = PlaybackMetadata(1920, 1080)).withPlaybackError()
        assertEquals(PlaybackMetadata(), state.metadata)
        assertEquals(42L, state.positionMs)
        assertTrue(state.hasError)
        assertFalse(state.hasEnded)
    }

    @Test
    fun `disabled renderer clears only its attributed lane`() {
        val inputs = ExoMetadataInputs()
        val active = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", 1L))
        val format = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_AAC).build()
        inputs.observeCurrent(active); inputs.video(active, format); inputs.audio(active, format)
        val other = ExoMetadataInputs.Context(ExoMetadataInputs.Load(), MediaPeriodId("other", 2L))
        inputs.disableAudio(other)
        assertEquals(format, inputs.snapshot(active.load, "A").second)
        inputs.disableAudio(active)
        assertNull(inputs.snapshot(active.load, "A").second)
        assertEquals(format, inputs.snapshot(active.load, "A").first)
        inputs.disableVideo(null) // Missing attribution omits facts; it never fabricates a period.
        assertNull(inputs.snapshot(active.load, "A").first)
    }

    @Test
    fun `same load disable retires prebuffered input from another reading period`() {
        val inputs = ExoMetadataInputs()
        val tag = inputs.begin()
        val playing = ExoMetadataInputs.Context(tag, MediaPeriodId("P1", 1L))
        val reading = ExoMetadataInputs.Context(tag, MediaPeriodId("P2", 2L))
        val format = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_AAC).build()
        inputs.observeCurrent(playing)
        inputs.audio(reading, format); inputs.video(reading, format)
        inputs.disableAudio(playing); inputs.disableVideo(playing)
        inputs.observeCurrent(reading)
        assertNull(inputs.snapshot(tag, "P2").first)
        assertNull(inputs.snapshot(tag, "P2").second)
        inputs.audio(reading, format); inputs.video(reading, format)
        assertEquals(format, inputs.snapshot(tag, "P2").first)
        assertEquals(format, inputs.snapshot(tag, "P2").second)
    }

    @Test
    fun `metadata adapter rejects missing timeline period and negative sequence`() {
        assertNull(exoMetadataContext(Timeline.EMPTY, 0, null))
        assertNull(exoMetadataContext(Timeline.EMPTY, 0, MediaPeriodId("missing", 1L)))
        val inputs = ExoMetadataInputs()
        val invalid = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", -1L))
        inputs.observeCurrent(invalid)
        inputs.video(invalid, Format.Builder().setWidth(1920).setHeight(1080).build())
        assertNull(inputs.snapshot(invalid.load, "A").first)
    }

    @Test
    fun `metadata engine hooks retire before release and never sample retained format caches`() {
        val source = readSource("ExoPlayerEngine.kt")
        val metadataStart = source.indexOf("private fun activeMetadata()")
        val metadataEnd = source.indexOf("private fun mapTracks(", metadataStart)
        assertTrue(metadataStart >= 0 && metadataEnd > metadataStart)
        val metadata = source.substring(metadataStart, metadataEnd)
        assertFalse(metadata.contains("player.videoFormat"))
        assertFalse(metadata.contains("player.audioFormat"))
        assertEquals(3, source.split(".setTag(metadataLoad)").size - 1)
        loadRoutes(source).forEach { route ->
            assertTrue(route.indexOf(".setTag(metadataLoad)") in 0 until route.indexOf("player.setMediaSource("))
        }
        assertTrue(source.contains("player.addAnalyticsListener(metadataListener)"))
        assertTrue(source.contains("player.removeAnalyticsListener(metadataListener)"))
        val releaseStart = source.indexOf("override fun release()")
        val release = source.substring(releaseStart, source.indexOf("@Composable", releaseStart))
        val retire = release.indexOf("metadataInputs.release()")
        val clear = release.indexOf(
            "copy(metadata = PlaybackMetadata(), startupEvidence = PlaybackStartupEvidence.UNAVAILABLE,"
        )
        assertTrue(retire in 0 until clear)
        val audioClear = release.indexOf("sessionAudioPreset = SessionAudioPresetState()", clear)
        assertTrue(clear in 0 until audioClear)
        assertTrue(audioClear in 0 until release.indexOf("player.release()"))
        assertTrue(source.contains("if (metadataInputs.isReleased) return"))
        assertTrue(source.contains("metadataInputs.fail()\n            _state.value = _state.value.withPlaybackError()"))
    }

    /** Check the leased server, split audio and ordinary routes independently. Duplicates cannot cover a missing path. */
    private fun loadRoutes(source: String): List<String> {
        val start = source.indexOf("private fun load(playable: Playable,")
        val server = source.indexOf("if (server != null)", start)
        val split = source.indexOf("if (playable.audioUrl != null)", server)
        val ordinary = source.indexOf("val trailerUa =", split)
        val end = source.indexOf("private fun createExternalSubtitleSources(", ordinary)
        assertTrue(start >= 0 && start < server && server < split && split < ordinary && ordinary < end)
        return listOf(source.substring(server, split), source.substring(split, ordinary), source.substring(ordinary, end))
    }

    private fun readSource(name: String): String {
        val sourcePath = sequenceOf(
            Path.of("src/main/kotlin/com/vortx/android/player/$name"),
            Path.of("app/src/main/kotlin/com/vortx/android/player/$name"),
        ).first(Files::exists)
        return String(Files.readAllBytes(sourcePath), StandardCharsets.UTF_8)
    }
}
