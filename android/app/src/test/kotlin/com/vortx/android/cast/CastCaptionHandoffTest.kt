package com.vortx.android.cast

import com.vortx.android.model.ExternalSubtitle
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

class CastCaptionHandoffTest {
    private val video = Playable("https://cdn.example/movie.mp4", "Movie")
    private val english = "https://cdn.example/subs/en.vtt"
    private val key = SubtitleTimingMemory.addonSubtitleKey(english)!!

    @Test fun episodeAndAccessibilityTracksMustStillUseTheSamePublicHost() {
        for (path in listOf("captions/tt1234567/s01e03/en.sdh.vtt", "subtitles/tt1234567/pt-BR.cc.vtt")) {
            val url = "https://cdn.example/$path"
            val selected = SubtitleTimingMemory.addonSubtitleKey(url)
            assertEquals(url, CastEligibility.permittedCaption(video.copy(externalSubtitles = listOf(url)), selected))
            assertNull(CastEligibility.permittedCaption(video.copy(externalSubtitles = listOf(url, url)), selected))
        }
        val withTrack = video.copy(externalSubtitles = listOf(english))
        assertNull(CastEligibility.permittedCaption(withTrack.copy(isLive = true), key))
        assertNull(CastEligibility.permittedCaption(withTrack.copy(url = video.url + "?access=private"), key))
        assertTrue(CastEligibility.isCastable(withTrack.copy(isLive = true)))
    }

    @Test fun `only a uniquely selected approved public WebVTT caption may leave the device`() {
        val tracks = listOf(ExternalSubtitle("https://cdn.example/subs/fr.vtt"), ExternalSubtitle(english))
        val typed = video.copy(externalSubtitleTracks = tracks)
        assertEquals(english, CastEligibility.permittedCaption(typed, key))
        assertEquals(english, CastEligibility.permittedCaption(video.copy(externalSubtitles = listOf(english)), key))
        assertNull(CastEligibility.permittedCaption(typed, null))
        assertNull(CastEligibility.permittedCaption(typed, "embedded"))
        assertNull(CastEligibility.permittedCaption(typed, SubtitleTimingMemory.poolSubtitleKey("viewer")))
        assertNull(CastEligibility.permittedCaption(typed.copy(communityJsTransport = true), key))
        assertNull(CastEligibility.permittedCaption(typed.copy(providerAdmission = { false }), key))
        assertNull(CastEligibility.permittedCaption(typed.copy(headers = mapOf("Cookie" to "test")), key))
        val protected = ExternalSubtitle(english, mapOf("Authorization" to "test"))
        assertNull(CastEligibility.permittedCaption(typed.copy(externalSubtitleTracks = tracks + protected), key))
        assertNull(CastEligibility.permittedCaption(video.copy(externalSubtitleTracks = listOf(protected),
            externalSubtitles = listOf(english)), key))
    }

    @Test fun `a selected URL cannot smuggle credentials unknown formats private endpoints or cross origin`() {
        for (url in listOf(
            "https://cdn.example/subs/en.srt", "https://cdn.example/subs/en", "https://cdn.example/subs/en.ass",
            "$english?sig=example", "$english#", "https://user@cdn.example/subs/en.vtt",
            "https://cdn.example/private/key/en.vtt", "https://cdn.example/subs/%65n.vtt",
            "https://cdn.example/subs/../en.vtt", "https://elsewhere.example/subs/en.vtt",
            "http://cdn.example/subs/en.vtt", "https://cdn.example:8443/subs/en.vtt", "file:///en.vtt",
        )) {
            val source = video.copy(externalSubtitleTracks = listOf(ExternalSubtitle(url)))
            assertNull(url, CastEligibility.permittedCaption(source, SubtitleTimingMemory.addonSubtitleKey(url)))
        }
        for (host in listOf("localhost", "192.168.1.1", "100.64.0.5", "[::1]", "box.lan", "box.local",
            "box.home.arpa", "metadata.google.internal", "127.1", "0x7f000001", "media.corp", "media.localdomain",
            "media.private", "media.onion", "xn--bcher-kva.example")) {
            val url = "https://$host/en.vtt"
            val source = video.copy(url = "https://$host/movie.mp4", externalSubtitles = listOf(url))
            assertNull(host, CastEligibility.permittedCaption(source, SubtitleTimingMemory.addonSubtitleKey(url)))
        }
    }

    @Test fun `chooser permission reaches a single active receiver track and never enumerates all links`() {
        fun source(path: String): String {
            val relative = "src/main/kotlin/com/vortx/android/$path"
            return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
                .first(File::isFile).readText()
        }
        val ui = source("cast/CastUi.kt")
        val request = source("cast/CastMediaRequest.kt")
        val manager = source("cast/CastManager.kt")
        assertTrue(ui.contains("remember(caption) { mutableStateOf(false) }"))
        assertTrue(ui.contains("caption?.takeIf { shareCaption }"))
        assertTrue(ui.contains("engine.isSubtitleSelectionCurrent(selection) && engine.selectedCastCaption() == key"))
        assertTrue(ui.contains("Dialog(onDismissRequest = onDismiss)"))
        assertTrue(ui.contains(".verticalScroll(rememberScrollState())"))
        assertTrue(ui.contains(".toggleable(value = shareCaption, role = Role.Checkbox"))
        assertTrue(ui.contains("Checkbox(checked = shareCaption, onCheckedChange = null)"))
        assertTrue(manager.contains("handle(coordinator.freshStatus(binding,"))
        val stop = manager.substringAfter("private fun handle(stop:").substringBefore("private fun syncCallback()")
        assertTrue(stop.contains("val status = client.mediaStatus ?: return"))
        assertTrue(stop.contains("val info = status.mediaInfo ?: return"))
        assertTrue(stop.contains("stop.claim(coordinator.binding, info.customData?.opt(CastMediaRequest.LOAD_ID_KEY) as? String,"))
        assertTrue(stop.contains("info.contentId, info.contentUrl, status.isPlayingAd)) {"))
        assertTrue(stop.indexOf("client.stop()") > stop.indexOf("stop.claim("))
        assertTrue(manager.contains("ticket.caption?.currentKey() != captionKey"))
        assertTrue(ui.contains("hasUnlistedPrimarySubtitle || secondarySubtitleId >= 0"))
        assertTrue(ui.contains("permitsCaption() && mounted() && engine.isSubtitleSelectionCurrent(selection)"))
        val load = manager.substringAfter("private fun load(ticket:").substringBefore("private fun handle(stop:")
        val resolve = load.indexOf("CastMediaProbe.resolve(")
        val position = load.indexOf("val start = positionProvider()")
        val dispatch = load.indexOf("client.load(request)")
        assertTrue(resolve >= 0 && position > resolve && dispatch > position)
        assertTrue(load.indexOf("localIntentProvider()") in (resolve + 1) until dispatch)
        assertTrue(load.contains("CastMediaRequest.build(playable, start, id, captionKey, localStart.autoplay, destination)"))
        assertTrue(load.contains("localIntentProvider() === localIntent"))
        assertTrue(load.contains("localSeekProvider() == localSeek"))
        assertTrue(manager.contains("positionMs = status.streamPosition"))
        assertFalse(manager.contains("approximateStreamPosition"))
        assertTrue(manager.contains("MediaStatus.COMMAND_PAUSE"))
        assertTrue(manager.contains("MediaStatus.COMMAND_SEEK"))
        assertTrue(ui.contains("state.canTogglePlayback"))
        assertTrue(ui.contains("state.canSeek"))
        assertTrue(load.contains("coordinator.begin(ticket, id, now(), destination.url"))
        assertTrue(load.contains("receiverURL = destination.url"))
        assertTrue(request.contains("MediaInfo.Builder(destination.url)"))
        assertTrue(request.contains(".setContentType(destination.contentType)"))
        val owner = source("player/PlayerScreen.kt").substringAfter("castManager.setNowPlaying(").substringBefore("timeline =")
        assertTrue(owner.contains("sourceSwitchState.sessionKey == playbackSessionKey"))
        assertTrue(owner.contains("!sourceSwitchState.isSwitching"))
        assertTrue(owner.contains("engineHolder.get() === engine"))
        assertTrue(owner.contains("engine.state.value.positionMs"))
        assertTrue(owner.contains("engine.state.value.castSeekStamp(skipSeekRevision)"))
        assertTrue(request.contains(".setAutoplay(autoplay)"))
        assertTrue(source("player/PlayerScreen.kt").contains("playbackIntent.snapshot().shouldPlay && !engine.state.value.isPaused"))
        assertTrue(request.contains("CastEligibility.permittedCaption(playable, key)"))
        assertTrue(request.contains("setMediaTracks(listOf(caption))"))
        assertTrue(request.contains("setActiveTrackIds(longArrayOf(SUBTITLE_TRACK_ID))"))
        assertFalse(request.contains("externalSubtitles"))
        assertFalse(request.contains("externalSubtitleTracks"))
        assertTrue(request.contains("if (playable.isLive) MediaInfo.STREAM_TYPE_LIVE"))
        assertTrue(request.contains("if (!playable.isLive) setCurrentTime("))
        assertTrue(source("player/ExoPlayerEngine.kt").contains("sidecarIdentities.existingId(it.url) == selected"))
        assertTrue(source("player/PlayerEngine.kt").contains("fun castSubtitleKey(trackId: Int): String? = mountedSubtitleKey(trackId)"))
    }
}
