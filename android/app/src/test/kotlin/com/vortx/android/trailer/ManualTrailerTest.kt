package com.vortx.android.trailer

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackOwnerEpoch
import java.io.ByteArrayInputStream
import java.io.File
import java.net.HttpURLConnection
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ManualTrailerTest {
    private val video = "https://media.googlevideo.com/videoplayback?clen=27597654&dur=97.0"
    private val sound = "https://media.googlevideo.com/videoplayback?clen=1587325&dur=97.0"
    private val id = "trailer0001"
    private val master = "https://manifest.googlevideo.com/a.m3u8"
    private val pair = YouTubeDirectResolver.Resolved(video, sound, 1080, false, "fixture", "hi", listOf("en", "hi"))
    private fun media(denied: (String) -> Boolean = { false }) =
        TrailerMedia(open = { error("unexpected master") }, proxy = { url, _, _ -> url }, denied = denied)

    @Test fun cachedRefusalOnEitherTrackStopsAVOnlyForTheManualTap() = runBlocking {
        for (limited in listOf(video, sound)) {
            val playback = media { it == limited }
            var offers = 0
            repeat(2) {
                assertNull(TrailerCoordinator.selectPlayback(pair, "Test", 2_000L, playback,
                    onIncomplete = { offers++ }) { error("no alternate lookup after refusal") })
            }
            assertEquals(2, offers)
            assertTrue(playback.select(pair, "Preview", 2_000L) is TrailerMedia.Selection.Ready)
        }
    }

    @Test fun expiredFileAudioAndMasterAreNotReusableFromTheMenuOrPreviewCache() = runBlocking {
        val now = 1_800_000_000_000L
        val expired = video + "&expire=1"
        val valid = video + "&expire=1800000100"
        assertFalse(pair.copy(videoUrl = valid).expired(now))
        assertTrue(pair.copy(videoUrl = expired).expired(now))
        assertTrue(pair.copy(audioUrl = sound + "&expires=1800000000000").expired(now))
        assertTrue(pair.copy(hlsManifestUrl = "https://manifest.googlevideo.com/expire/1799999999/a.m3u8").expired(now))
        for (source in listOf(pair.copy(videoUrl = expired), pair.copy(audioUrl = sound + "&expires=1"),
            pair.copy(hlsManifestUrl = master + "?expire=1"))) {
            assertSame(TrailerMedia.Selection.Refused, media().select(source, "Test", 0, manual = true))
        }
    }

    private fun clip(seconds: Long?, videoMs: Long?, audioMs: Long?): YouTubeDirectResolver.Resolved {
        val rows = JSONArray()
            .put(JSONObject().put("url", video.substringBefore('?')).put("mimeType", "video/mp4; codecs=avc1")
                .put("height", 720).put("approxDurationMs", videoMs))
            .put(JSONObject().put("url", sound.substringBefore('?') + "?audio=1").put("mimeType", "audio/mp4")
                .put("approxDurationMs", audioMs).put("audioTrack", JSONObject().put("id", "hi.1")))
        return requireNotNull(YouTubeDirectResolver.pick(JSONObject().put("adaptiveFormats", rows), 720,
            listOf("hi"), "test", seconds))
    }

    @Test fun shortPictureOrSoundDoesNotStartAKnownIncompleteFile() = runBlocking {
        for (limited in listOf(clip(97, 55_000, 97_001), clip(97, 97_000, 60_000),
            clip(97, 60_000, 60_000), clip(null, 55_000, 97_000))) {
            assertTrue(limited.incompleteFile)
            assertNull(limited.manualFile)
            assertSame(TrailerMedia.Selection.Refused, media().select(limited, "Test", 2000, manual = true))
        }
        assertTrue(partialTrailer(video, sound.replace("97.0", "55.0"), emptyList(), null))
        assertSame(TrailerMedia.Selection.Refused, media().select(pair.copy(audioUrl = null), "Test", 0, manual = true))
    }

    @Test fun missingDurationShortClipsAndLongClipsKeepTheirSelectedAudio() = runBlocking {
        for (source in listOf(clip(97, null, null), clip(null, 55_000, null), clip(12, 11_930, 12_001),
            clip(97, 96_999, 97_001), clip(145, 144_987, 145_001))) {
            val playable = requireNotNull(TrailerCoordinator.selectPlayback(source, "Test", 0, media(),
                onIncomplete = { error("no refusal") }) { error("no worker") })
            assertEquals(source.videoUrl, playable.url)
            assertEquals(source.audioUrl, playable.audioUrl)
            assertEquals("hi", source.selectedAudioLanguage)
            assertTrue(playable.isTrailer)
        }
    }

    @Test fun healthyCombinedFileWinsForManualPlaybackWithoutChangingPreviewSelection() = runBlocking {
        val full = "https://media.googlevideo.com/full.mp4"
        val short = "https://media.googlevideo.com/partial.mp4"
        val formats = JSONArray().put(JSONObject().put("itag", 22).put("url", short).put("approxDurationMs", "55000"))
            .put(JSONObject().put("itag", 18).put("url", full).put("approxDurationMs", "97000"))
        val source = requireNotNull(YouTubeDirectResolver.pick(JSONObject().put("formats", formats), 720,
            listOf("en"), "test", 97))
        assertTrue(source.incompleteFile)
        assertEquals(full, source.manualFile?.videoUrl)
        val preview = media().select(source, "Preview", 2000) as TrailerMedia.Selection.Ready
        assertEquals(short, preview.playable.url)
        val manual = media().select(source, "Manual", 2000, manual = true) as TrailerMedia.Selection.Ready
        assertEquals(full, manual.playable.url)
        assertNull(manual.playable.audioUrl)
        val refusals = TrailerRefusals()
        assertTrue(refusals.record(short, 403))
        val cached = media { refusals.denial(it) != null }
        val retry = cached.select(source, "Retry", 0, manual = true) as TrailerMedia.Selection.Ready
        assertEquals(full, retry.playable.url)
        assertTrue(refusals.record(full, 403))
        assertSame(TrailerMedia.Selection.Refused, cached.select(source, "Test", 0, manual = true))
    }

    @Test fun aSharedRefusedOrExpiredTrackCannotReturnThroughTheAlternate() = runBlocking {
        val preview = pair.copy(videoUrl = video.replace("97.0", "55.0"), incompleteFile = true, manualFile = pair)
        val playback = media { it == preview.videoUrl }
        val selected = playback.select(preview, "Test", 0, manual = true) as TrailerMedia.Selection.Ready
        assertEquals(video, selected.playable.url)
        assertEquals(sound, selected.playable.audioUrl)
        assertSame(TrailerMedia.Selection.Refused, media { it == sound }.select(preview, "Test", 0, manual = true))
        for (alternative in listOf(pair.copy(audioUrl = sound + "&expires=1"), pair.copy(videoUrl = video + "&expire=1"),
            pair.copy(incompleteFile = true), pair.copy(audioUrl = null))) {
            assertSame(TrailerMedia.Selection.Refused, playback.select(preview.copy(manualFile = alternative),
                "Test", 0, manual = true))
        }
    }

    private fun withMasterAndAlternate(playlist: String): YouTubeDirectResolver.Resolved {
        val formats = JSONArray()
            .put(JSONObject().put("itag", 22).put("url", video + "&preview=1").put("approxDurationMs", "55000"))
            .put(JSONObject().put("itag", 18).put("url", video).put("approxDurationMs", "97000"))
        val response = JSONObject().put("hlsManifestUrl", playlist).put("formats", formats)
        val source = requireNotNull(YouTubeDirectResolver.pick(response, 720, listOf("en"), "fixture", 97))
        assertEquals(playlist, source.hlsManifestUrl)
        assertEquals(video, source.manualFile?.videoUrl)
        return source
    }

    @Test fun refusedMasterCanUseOnlyItsOwnAlreadyOfferedCompleteManualFile() = runBlocking {
        val offer = withMasterAndAlternate(master)
        var opens = 0
        val denied = mutableSetOf<String>()
        val player = TrailerMedia(open = {
            opens++
            object : HttpURLConnection(it) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode() = 403
            }
        }, proxy = { url, _, _ -> url }, denied = denied::contains)
        repeat(2) {
            val chosen = requireNotNull(TrailerCoordinator.selectPlayback(offer, "Test", 2000, player,
                onIncomplete = { error("a complete manual file exists") }) { error("no other lookup") })
            assertEquals(video, chosen.url)
            assertNull(chosen.audioUrl)
        }
        assertSame(TrailerMedia.Selection.Refused, player.select(offer, "Preview", 2000))
        assertSame(TrailerMedia.Selection.Refused, player.select(offer.copy(manualFile = null), "Test", 2000, manual = true))
        denied.add(sound)
        val split = offer.copy(manualFile = pair)
        assertSame(TrailerMedia.Selection.Refused, player.select(split, "Denied audio", 2000, manual = true))
        denied.clear()
        denied.add(video)
        assertSame(TrailerMedia.Selection.Refused, player.select(split, "Denied video", 2000, manual = true))
        assertSame(TrailerMedia.Selection.Refused, player.select(offer, "Denied combined", 2000, manual = true))
        assertEquals(1, opens)
    }

    @Test fun expiredMasterKeepsOnlyAnUnexpiredManualFileOnACacheHit() = runBlocking {
        val now = 1_800_000_000_000L
        val offer = withMasterAndAlternate(master + "?expire=1")
        assertNull(offer.cachedTrailer(now, manual = false))
        val cached = requireNotNull(offer.cachedTrailer(now, manual = true))
        assertNull(cached.hlsManifestUrl)
        assertEquals(0, cached.hlsHeightCap)
        for (source in listOf(offer, cached)) {
            val ready = media().select(source, "Test", 2000, manual = true) as TrailerMedia.Selection.Ready
            assertEquals(video, ready.playable.url)
            assertSame(TrailerMedia.Selection.Refused, media { it == video }.select(source, "Test", 2000, manual = true))
        }
        for (file in listOf(pair.copy(videoUrl = video + "&expire=1"), pair.copy(audioUrl = sound + "&expire=1"))) {
            val expired = offer.copy(manualFile = file)
            assertNull(expired.cachedTrailer(now, manual = true))
            assertSame(TrailerMedia.Selection.Refused, media().select(expired, "Test", 2000, manual = true))
        }
        val healthy = withMasterAndAlternate(master)
        assertSame(healthy, healthy.cachedTrailer(now, manual = true))
        assertSame(healthy, healthy.cachedTrailer(now, manual = false))
    }

    @Test fun completeHlsWinsEvenWhenTheOfferedFileCannotFinish() = runBlocking {
        val child = "https://manifest.googlevideo.com/clip.m3u8"
        val body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f,mp4a.40.2\"\nclip.m3u8\n"
        val source = pair.copy(hlsManifestUrl = master, hlsHeightCap = 720, incompleteFile = true)
        for (status in listOf(200, 403)) {
            val playback = TrailerMedia(open = {
                object : HttpURLConnection(it) {
                    override fun connect() = Unit
                    override fun disconnect() = Unit
                    override fun usingProxy() = false
                    override fun getResponseCode() = status
                    override fun getInputStream() = ByteArrayInputStream(body.toByteArray())
                }
            }, proxy = { _, _, _ -> error("no file") })
            val result = playback.select(source, "Test", 2000, manual = true)
            if (status == 403) assertSame(TrailerMedia.Selection.Refused, result)
            else assertEquals(child, (result as TrailerMedia.Selection.Ready).playable.url)
        }
    }

    @Test fun selectedDubCannotSwitchLanguagesToObtainALongerCopy() = runBlocking {
        val rows = JSONArray().put(JSONObject().put("url", video).put("mimeType", "video/mp4; codecs=avc1")
            .put("height", 720))
        fun audio(code: String, duration: Int, bitrate: Int) = JSONObject()
            .put("url", sound + "&lang=$code&br=$bitrate").put("mimeType", "audio/mp4")
            .put("audioTrack", JSONObject().put("id", "$code.1")).put("bitrate", bitrate)
            .put("approxDurationMs", duration)
        rows.put(audio("hi", 55_000, 128)).put(audio("en", 97_000, 128))
        val formats = JSONArray().put(JSONObject().put("itag", 22).put("url", video))
        val data = JSONObject().put("adaptiveFormats", rows).put("formats", formats).put("hlsManifestUrl", master)
        fun pick() = requireNotNull(YouTubeDirectResolver.pick(data, 720, listOf("hi", "en"), "test", 97))
        val first = pick()
        assertEquals("hi", first.selectedAudioLanguage)
        assertNull(first.hlsManifestUrl)
        assertSame(TrailerMedia.Selection.Refused, media().select(first, "Test", 0, manual = true))
        rows.put(audio("hi", 97_000, 96))
        val ready = media().select(pick(), "Test", 0, manual = true) as TrailerMedia.Selection.Ready
        assertEquals(sound + "&lang=hi&br=96", ready.playable.audioUrl)
    }

    @Test fun cancellationDuringTheLastDenialCheckCannotPublishAnOffer() = runBlocking {
        var offers = 0
        val pending = launch {
            val caller = coroutineContext.job
            val playback = media { caller.cancel(); true }
            TrailerCoordinator.selectPlayback(pair, "Test", 2_000, playback, onIncomplete = { offers++ }) {
                error("cancelled")
            }
        }
        pending.join()
        assertTrue(pending.isCancelled)
        assertEquals(0, offers)
    }

    @Test fun theOldViewerCannotOpenTheTrailerAfterAnOwnerTransition() {
        val viewer = requireNotNull(PlaybackOwnerEpoch.capture())
        val offer = ManualTrailerOffer(id) { PlaybackOwnerEpoch.isCurrent(viewer) }
        assertTrue(offer.available())
        PlaybackOwnerEpoch.invalidate()
        assertNull(offer.take())
    }

    @Test fun onlyManualHostsOfferAnOfficialPlayerAfterASecondTap() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (screen in listOf("ui/tv/TvDetailScreen", "ui/screens/DetailScreen")) {
            assertTrue("DetailTrailerOffer(viewModel, playback," in source(screen))
        }
        val phone = source("ui/screens/DetailScreen")
        assertTrue("viewModel.playTrailer(m.data.trailerYouTubeId, language)" in phone)
        assertFalse("forceNextAudioLanguage" in phone)
        val host = source("ui/components/TrailerOfferDialog")
        assertTrue("onDismissRequest = ::stop" in host && "Lifecycle.Event.ON_PAUSE" in host)
        assertTrue("viewModel.playback.value === playback" in host)
        assertTrue("context.launchYouTube(url, tv)" in host.substringAfter("else TextButton(onClick = {"))
        assertFalse("context.launchYouTube" in host.substringBefore("else TextButton(onClick = {"))
        val menu = source("ui/components/CardTrailerMenu")
        assertTrue("ManualTrailerOffer(key, ::current)" in menu)
        assertTrue("TrailerOfferDialog(choice, tv," in menu)
        val ambient = source("ui/tv/TvHeroAmbientTrailer")
        assertFalse("onIncomplete" in ambient || "launchYouTube" in ambient)
    }

    @Test fun anotherTapOnTheSameCardCanResolveAfterCancellingAChoice() = runBlocking {
        var visit: Any? = null
        val refused = media { it == sound }
        var resolutions = 0
        suspend fun open(): ManualTrailerOffer {
            val tap = Any()
            visit = tap
            var answer: ManualTrailerOffer? = null
            assertNull(TrailerCoordinator.selectPlayback(pair, "Test", 0, refused, onIncomplete = {
                resolutions++
                answer = ManualTrailerOffer(id) { visit === tap }
            }) { error("no worker") })
            return requireNotNull(answer)
        }
        val first = open()
        first.dismiss()
        visit = null
        assertNull(first.take())
        val retry = open()
        assertEquals(2, resolutions)
        assertFalse(first.current())
        assertEquals("https://www.youtube.com/watch?v=$id", retry.take())
        assertNull(retry.take())
        val old = open()
        val fresh = open()
        assertNull(old.take())
        assertTrue(fresh.available())
        val menu = File("src/main/kotlin/com/vortx/android/ui/components/CardTrailerMenu.kt").readText()
        assertTrue("visit = Any()" in menu && "LaunchedEffect(tap)" in menu)
        assertTrue("var offer by remember(tap)" in menu && "if (visit !== tap) return" in menu)
    }

    @Test fun tvReturnsToTheCurrentTriggerOnlyAfterResumeAndAFrame() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path.kt").readText()
        val dialog = source("components/TrailerOfferDialog")
        val restore = dialog.substringAfter("internal fun RestoreTrailerFocus").substringBefore("internal fun DetailTrailerOffer")
        assertTrue("repeatOnLifecycle(Lifecycle.State.RESUMED)" in restore)
        assertTrue("if (active())" in restore.substringAfter("withFrameNanos").substringBefore("trigger.requestFocus()"))
        assertTrue("Playback.Idle && previous.current()" in dialog)
        assertTrue("Modifier.focusRequester(focus)" in dialog.substringAfter("dismissButton ="))
        assertTrue("R.string.card_trailer_youtube_audio" in dialog)
        assertTrue("trigger = secondaryFocus.takeIf { hasTrailer }" in source("tv/TvDetailScreen"))
        for (path in listOf("tv/TvLibraryPosterCard", "tv/TvCinemaCards", "tv/TvComponents")) {
            val card = source(path)
            assertTrue(path, ".focusRequester(trailerTrigger)" in card)
            assertTrue(path, "trigger = trailerTrigger" in card || "trailerTrigger = trailerTrigger" in card)
        }
        val card = source("components/CardTrailerMenu")
        assertTrue("RestoreTrailerFocus(trigger, { visit == null && admitted() })" in card)
        assertTrue("trigger = trailerTrigger" in source("components/PosterCard"))
    }

    @Test fun officialChoiceIsSingleUseAndBoundToItsOriginalTap() {
        var current = true
        val offer = ManualTrailerOffer(id) { current }
        assertTrue(offer.available())
        assertFalse(offer.toString().contains(id))
        assertEquals("https://www.youtube.com/watch?v=$id", offer.take())
        assertNull(offer.take())
        val back = ManualTrailerOffer(id) { current }
        back.dismiss()
        assertNull(back.take())
        val changed = ManualTrailerOffer(id) { current }
        current = false
        assertNull(changed.take())
        current = true
        assertNull(changed.take())
        assertNull(ManualTrailerOffer("$id&list=private") { true }.take())
    }

    @Test fun mixedMetadataPreservesLanguageOwnershipAndAnExplicitChoice() = runBlocking {
        val title = MetaItem("tt1234567", MediaType.MOVIE, "Test")
        val file = "https://media.example/trailer.mp4"
        fun mixed(language: String?): MetaDetail {
            val rows = JSONArray().put(JSONObject().put("ytId", id))
                .put(JSONObject().put("url", file).put("language", language))
            val meta = JSONObject().put("id", title.id).put("type", "movie").put("trailerStreams", rows)
            val direct = requireNotNull(DirectTrailer.from(meta, title.type, emptySet(), id))
            return MetaDetail(title.id, title.type, title.name, trailerYouTubeId = id, directTrailer = direct)
        }
        val named = mixed("fr-FR")
        val unspecified = mixed(null)
        val yt = Playable("https://media.example/other.mp4", "Test", isTrailer = true)
        suspend fun select(detail: MetaDetail, language: String, explicit: Boolean = false) =
            resolveCardTrailer(title, listOf(language), { true }, { detail }, { assertEquals(id, it); yt },
                explicitLanguage = explicit)
        assertEquals(file, select(named, "fr")?.url)
        assertSame(yt, select(named, "en", explicit = true))
        assertSame(yt, select(unspecified, "fr", explicit = true))
        assertEquals(file, select(unspecified, "fr")?.url)
        assertNull(named.directTrailer?.preferred(named.copy(trailerYouTubeId = "different01"), "fr", true))
        assertNull(named.directTrailer?.preferred(named.copy(id = "tt7654321"), "fr", true))
    }
}
