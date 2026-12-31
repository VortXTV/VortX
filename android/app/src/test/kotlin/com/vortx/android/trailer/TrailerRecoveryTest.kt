package com.vortx.android.trailer

import com.vortx.android.engine.EngineState
import com.vortx.android.home.ContinueWatchingAdmission
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlayerEngineRouter
import java.io.File
import java.io.ByteArrayInputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TrailerRecoveryTest {
    private val video = "https://media.googlevideo.com/videoplayback?clen=5242880&dur=131"
    private val sound = "https://media.googlevideo.com/videoplayback?clen=2100000&dur=131"
    private val master = "https://manifest.googlevideo.com/master.m3u8"
    private val id = "trailer0001"
    private val native = "https://media.example/clip.mp4"

    private fun detail(vararg labels: String?, key: String = id, url: String = native): MetaDetail {
        val streams = JSONArray().put(JSONObject().put("ytId", key))
        labels.forEachIndexed { i, language ->
            streams.put(JSONObject().put("url", if (i == 0) url else "https://media.example/$i.mp4")
                .put("language", language))
        }
        val metadata = JSONObject().put("id", "tt1234567").put("type", "movie").put("name", "Movie")
            .put("trailerStreams", streams)
        val ready = JSONObject().put("type", "Ready").put("content", metadata)
        val root = JSONObject().put("metaItems", JSONArray().put(JSONObject().put("content", ready)))
        return requireNotNull(EngineState.parseMetaDetail(root.toString()))
    }

    private fun response(url: URL, status: Int) = object : HttpURLConnection(url) {
        override fun connect() = Unit
        override fun disconnect() = Unit
        override fun usingProxy() = false
        override fun getResponseCode() = status
    }

    private fun file(pair: Boolean, videoUrl: String = video, playlist: String = master): YouTubeDirectResolver.Resolved {
        val json = JSONObject().put("hlsManifestUrl", playlist)
        val picture = JSONObject().put("url", videoUrl).put("itag", 22).put("height", 720)
            .put("mimeType", "video/mp4; codecs=avc1").put("approxDurationMs", "131000")
        val audio = JSONObject().put("url", sound).put("mimeType", "audio/mp4")
            .put("audioTrack", JSONObject().put("id", "en.1")).put("approxDurationMs", "131000")
        if (pair) json.put("adaptiveFormats", JSONArray().put(picture).put(audio))
        else json.put("formats", JSONArray().put(picture))
        return requireNotNull(YouTubeDirectResolver.pick(json, 720, listOf("en"), "test", 131))
    }

    @Test fun keepOrdinaryPaddingButRejectClearPartialFilesOnBothTracks() {
        for (ms in listOf(128_500, 126_000, 121_000, 117_900, 117_899, 60_000)) {
            val short = "https://media.googlevideo.com/short?dur=${ms / 1000.0}"
            assertEquals("picture $ms", ms < 117_900, partialTrailer(short, sound, emptyList(), 131))
            assertEquals("sound $ms", ms < 117_900, partialTrailer(video, short, emptyList(), 131))
            val row = JSONObject().put("url", video).put("approxDurationMs", ms)
            assertEquals("stated duration $ms", ms < 117_900, partialTrailer(video, null, listOf(row), 131))
        }
        for (ms in listOf(59_999, 60_000, 60_001)) {
            val row = JSONObject().put("url", video).put("approxDurationMs", ms)
            assertEquals("short clip $ms", ms < 60_000, partialTrailer(video, null, listOf(row), 70))
        }
    }

    @Test fun deniedPlaylistPreservesWholeFirstFileOrPairOnlyForTheManualTap() = runBlocking {
        for (pair in listOf(false, true)) {
            val source = file(pair)
            val media = TrailerMedia(open = { response(it, 403) }, proxy = { url, _, _ -> url })
            val chosen = media.select(source, "Test", 2000, manual = true) as? TrailerMedia.Selection.Ready
            assertEquals(video, chosen?.playable?.url)
            assertEquals(if (pair) sound else null, chosen?.playable?.audioUrl)
            assertNull(source.manualFile?.hlsManifestUrl)
            assertSame(TrailerMedia.Selection.Refused, media.select(source, "Preview", 2000))
            val denied = TrailerMedia(open = { response(it, 403) }, proxy = { _, _, _ -> error("blocked") },
                denied = { it == if (pair) sound else video })
            assertSame(TrailerMedia.Selection.Refused, denied.select(source, "Test", 2000, manual = true))
        }
    }

    private fun streamUntilRefused(track: String, audio: Boolean, code: Int = 403): Long {
        val length = if (audio) 2_100_000L else 5_242_880L
        var received = 0L
        val sink = object : OutputStream() {
            override fun write(b: Int) { received++ }
            override fun write(b: ByteArray, off: Int, len: Int) { received += len }
        }
        VXTrailerProxy.streamWindows(sink, track, "test", 0, length - 1, length, audio) { window ->
            val (start, end) = window.query.substringAfter("range=").split("-").map(String::toLong)
            if (start >= (if (audio) 700_000L else 2_097_152L)) response(window, code)
            else object : HttpURLConnection(window) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode() = 206
                override fun getHeaderField(name: String?) = when (name) {
                    "Content-Range" -> "bytes $start-$end/$length"
                    "Content-Length" -> (end - start + 1).toString()
                    else -> null
                }
                override fun getInputStream() = ByteArrayInputStream(ByteArray((end - start + 1).toInt()))
            }
        }
        return received
    }

    @Test fun proxyRefusalOnEitherTrackIsAvailableOnTheFirstTerminalEvent() = runBlocking {
        for (audio in listOf(false, true)) {
            val suffix = "&probe=$audio"
            val source = file(true).copy(videoUrl = video + suffix, audioUrl = sound + suffix,
                hlsManifestUrl = null, manualFile = null)
            val media = TrailerMedia(open = { error("no master") }, proxy = { raw, _, _ -> raw })
            var offers = 0
            val playing = requireNotNull(TrailerCoordinator.selectPlayback(source, "Test", 2000, media,
                onIncomplete = { offers++ }) { error("no fallback") })
            var current = true
            val bound = playing.bindTrailerOffer(id) { current }
            assertNull(bound.refusedTrailerOffer(ended = true, failed = false))
            val track = if (audio) sound + suffix else video + suffix
            assertEquals(if (audio) 1_179_648L else 2_097_152L, streamUntilRefused(track, audio))
            assertTrue(VXTrailerProxy.denied(track))
            assertEquals(0L, streamUntilRefused(track, audio))
            assertEquals(0, offers)
            assertNull(TrailerCoordinator.selectPlayback(source, "Test", 2000, media,
                onIncomplete = { offers++ }) { error("no fallback") })
            assertEquals(1, offers)
            assertNull(playing.refusedTrailerOffer(ended = true, failed = true))
            assertNull(bound.refusedTrailerOffer(ended = false, failed = false))
            assertNull(bound.copy(isLive = true).refusedTrailerOffer(true, false))
            assertNull(bound.copy(url = "https://different.example/clip").refusedTrailerOffer(false, true))
            assertNull(bound.copy(audioUrl = null).refusedTrailerOffer(true, false))
            val error = requireNotNull(bound.refusedTrailerOffer(ended = false, failed = true))
            assertSame(error, bound.refusedTrailerOffer(ended = true, failed = false))
            if (audio) {
                current = false
                assertNull(bound.refusedTrailerOffer(true, false))
                assertNull(error.take())
            } else {
                assertEquals("https://www.youtube.com/watch?v=$id", error.take())
                assertNull(error.take())
            }
        }
    }

    @Test fun refusedPictureOrSoundClosesForKidsEvenOnAPlainEnd() {
        for (audio in listOf(false, true)) {
            val tracks = TrailerRefusals()
            val picture = tracks.Track(video)
            val soundTrack = tracks.Track(sound)
            val clip = Playable(url = video, audioUrl = sound, title = "Trailer", isTrailer = true)
            val delivery = clip.copy(mountIdentity = TrailerDelivery(clip, picture, soundTrack))
            var kids = true
            val bound = delivery.bindTrailerOffer(id) { trailerViewerAllowed(kids, needsPicker = false) }
            assertFalse(bound.shouldCloseFailedTrailer(ended = true, failed = false))
            assertTrue((if (audio) soundTrack else picture).record(403))
            assertFalse(bound.shouldCloseFailedTrailer(ended = false, failed = false))
            assertFalse(bound.copy(url = native).shouldCloseFailedTrailer(ended = true, failed = false))
            assertFalse(bound.copy(audioUrl = null).shouldCloseFailedTrailer(ended = true, failed = false))
            for (ended in listOf(true, false)) {
                assertTrue(bound.shouldCloseFailedTrailer(ended, failed = !ended))
                assertNull(bound.refusedTrailerOffer(ended, failed = !ended))
            }
            kids = false
            val offer = requireNotNull(bound.refusedTrailerOffer(true, false))
            kids = true
            assertTrue(bound.shouldCloseFailedTrailer(true, false))
            assertNull(offer.take())
            assertNull(bound.refusedTrailerOffer(true, false))
        }
    }

    @Test fun aFinalTrailerErrorClosesWithoutOfferingTheFilmOrAnOutsideLink() {
        val direct = Playable(url = native, title = "Trailer", isTrailer = true)
        assertTrue(direct.shouldCloseFailedTrailer(ended = false, failed = true))
        assertFalse(direct.shouldCloseFailedTrailer(ended = true, failed = false))
        assertNull(direct.refusedTrailerOffer(ended = false, failed = true))
        assertFalse(direct.copy(isTrailer = false).shouldCloseFailedTrailer(ended = true, failed = true))
        for (status in listOf(404, 416, 502, 503)) {
            val track = TrailerRefusals().Track(video)
            val bound = direct.copy(mountIdentity = TrailerDelivery(direct, track)).bindTrailerOffer(id) { true }
            assertFalse(track.record(status))
            assertTrue(bound.shouldCloseFailedTrailer(ended = false, failed = true))
            assertNull(bound.refusedTrailerOffer(ended = false, failed = true))
            assertTrue(bound.shouldCloseFailedTrailer(true, false, 176_000L, 700_000L))
            assertNull(bound.refusedTrailerOffer(true, false))
            assertFalse(bound.shouldCloseFailedTrailer(true, false, 697_000L, 700_000L))
            assertFalse(bound.shouldCloseFailedTrailer(true, false, 176_000L, 0L))
            assertFalse(bound.shouldCloseFailedTrailer(false, false, 176_000L, 700_000L))
        }
    }

    @Test fun anEarlyEndClosesDirectTrailersWithoutInventingARefusal() {
        val clip = Playable(url = native, title = "Trailer", isTrailer = true)
        assertTrue(clip.shouldCloseFailedTrailer(true, false, 59_000L, 131_000L))
        assertFalse(clip.shouldCloseFailedTrailer(false, false, 59_000L, 131_000L))
        assertFalse(clip.shouldCloseFailedTrailer(true, false, 129_000L, 131_000L))
        assertFalse(clip.copy(isTrailer = false).shouldCloseFailedTrailer(true, false, 59_000L, 131_000L))
        assertNull(clip.refusedTrailerOffer(true, false))
    }

    @Test fun aRefusedReadAheadCanStillFinishFromBufferButOnlyAnEarlyFailureOffersTheProvider() {
        val track = TrailerRefusals().Track(video)
        val clip = Playable(video, "Trailer", isTrailer = true)
        val bound = clip.copy(mountIdentity = TrailerDelivery(clip, track)).bindTrailerOffer(id) { true }
        assertTrue(track.record(403))
        assertFalse(bound.shouldCloseFailedTrailer(false, false, 60_000L, 131_000L))
        assertTrue(bound.shouldCloseFailedTrailer(true, false, 60_000L, 131_000L))
        assertFalse(bound.shouldCloseFailedTrailer(true, false, 130_000L, 131_000L))
        assertTrue(bound.shouldCloseFailedTrailer(true, false, 60_000L, 0L))
    }

    @Test fun equivalentAddOnLanguageNamesCanBeFirstChoice() {
        for ((label, code) in listOf("eng" to "en", "English" to "en", "ger" to "de", "deu" to "de", "fr-CA" to "fr")) {
            val row = detail(label)
            assertEquals(label, native, row.directTrailer?.preferred(row, code, explicit = true)?.url)
            assertNull(row.directTrailer?.preferred(row, "ja", explicit = true))
        }
    }

    @Test fun aCurrentContinueWatchingPageUsesTheSameTrailerAndNeverInheritsAnotherProfile() {
        val page = detail("en")
        var visible = true
        val watching = ContinueWatchingAdmission { visible }
        fun card(pass: ContinueWatchingAdmission? = watching, peer: Boolean = false, kids: Boolean? = false,
                 picker: Boolean = false, mix: Boolean = false, station: Boolean = false, allowed: Boolean = true,
                 shown: MetaDetail = page) =
            shown.manualTrailerAccess(page.id, page.type, allowed, peer, station, mix, pass?.isCurrent() != false, kids, picker)?.card
        assertNotNull(card())
        assertEquals(card(null), card())
        assertNull(card(peer = true))
        assertNull(card(mix = true))
        assertNull(card(station = true))
        assertNull(card(kids = true))
        assertNull(card(kids = null))
        assertNull(card(picker = true))
        assertNull(card(allowed = false))
        assertNull(card(shown = page.copy(liveEvidence = true)))
        assertNull(card(shown = page.copy(queueBlocked = true)))
        assertNull(card(shown = page.copy(id = "tt98765")))
        assertNull(card(shown = page.copy(type = MediaType.SERIES)))
        val offer = ManualTrailerOffer(id) { card() != null }
        assertTrue(offer.available())
        visible = false
        assertNull(card())
        assertNull(offer.take())
    }

    @Test fun kidsMayPlayTheSameTitlesVerifiedFileButNeverGetDiscoveryOrAnOutsideLink() = runBlocking {
        val page = detail("en", "fr")
        fun access(shown: MetaDetail = page, kids: Boolean? = true, picker: Boolean = false,
                   current: Boolean = true, peer: Boolean = false) =
            shown.manualTrailerAccess(page.id, page.type, true, peer, false, false, current, kids, picker)
        val tap = requireNotNull(access())
        assertNull(tap.card)
        assertSame(page, tap.file)
        assertEquals(native, chooseManualTrailer(tap.file, id, listOf("en"), true, null, { false }) {
            error("the preferred file needs no host lookup")
        }?.url)
        assertNull(chooseManualTrailer(tap.file, id, listOf("en"), true, "ja", { true }) { null })
        assertNull(chooseManualTrailer(tap.file, "trailer0002", listOf("en"), true, null, { true }) { null })
        assertNull(access(kids = null))
        assertNull(access(picker = true))
        assertNull(access(current = false))
        assertNull(access(peer = true))
        assertNull(access(page.copy(id = "tt98765")))
        assertNull(access(page.copy(liveEvidence = true)))
        assertNull(access(page.copy(trailerYouTubeId = "trailer0002"))?.file)
        assertNull(access(page.copy(directTrailer = null))?.card)
        assertNotNull(access(kids = false)?.card)
        PlaybackOwnerEpoch.invalidate()
        assertNull(access()?.file)
        assertNull(chooseManualTrailer(tap.file, id, listOf("en"), true, null, { true }) { null })
    }

    @Test fun aRefreshKeepsTheChosenClipButCannotReplaceItsFileLanguageOrViewer() {
        val page = detail("it", "en")
        val refreshed = detail("it", "en", "de")
        val host = Playable(video, "Trailer", isTrailer = true)
        val picked = requireNotNull(page.directTrailer?.preferred(page, "en", explicit = true))
        assertNotSame(page.directTrailer, refreshed.directTrailer)
        assertTrue(refreshed.sameTrailerChoice(page, picked))
        val changedFirst = detail("it", "en", url = "https://media.example/new.mp4")
        assertTrue(changedFirst.sameTrailerChoice(page, picked))
        for (other in listOf(detail("en", "it"), detail("it"), page.copy(directTrailer = null))) {
            assertTrue(other.sameTrailerChoice(page, host))
            assertFalse(other.sameTrailerChoice(page, picked))
        }
        for (changed in listOf(page.copy(id = "tt88888"), page.copy(type = MediaType.SERIES),
            page.copy(liveEvidence = true), page.copy(queueBlocked = true), detail("it", "en", key = "trailer0002"))) {
            assertFalse(changed.sameTrailerChoice(page, host))
            assertFalse(changed.sameTrailerChoice(page, picked))
        }
        assertFalse(page.sameTrailerChoice(page, host.copy(isTrailer = false)))
        PlaybackOwnerEpoch.invalidate()
        assertFalse(refreshed.sameTrailerChoice(page, host))
        assertFalse(detail("it", "en").sameTrailerChoice(page, picked))
    }

    @Test fun aConfirmedRefusalCanUseTheViewersOtherLanguagesButNeverSubstitutesANamedDub() = runBlocking {
        val page = detail(null, "en", "fr")
        val languages = listOf("ja", "fr", "en")
        val host = Playable("https://media.googlevideo.com/host", "Example", isTrailer = true)
        val item = MetaItem(page.id, page.type, page.name)
        suspend fun choose(shown: MetaDetail, refusal: Boolean, selected: String? = null, response: Playable? = null) =
            chooseManualTrailer(shown, id, languages, true, selected, { refusal }) { response }
        assertSame(host, choose(page, false, response = host))
        assertNull(choose(page, false))
        assertEquals("https://media.example/2.mp4", choose(page, true)?.url)
        assertEquals(native, choose(detail(null), true)?.url)
        assertNull(choose(detail("de"), true))
        assertNull(choose(detail("en", key = "trailer0002"), true))
        assertNull(choose(page, true, selected = "ja"))
        assertNull(choose(detail("ja"), true, selected = "ja"))
        assertEquals(native, chooseManualTrailer(detail("ja"), id, languages, true, null, { false }) {
            error("the requested language is available in the detail response")
        }?.url)
        var current = true
        suspend fun card(refused: String?, stale: Boolean = false) = resolveCardTrailer(item, languages, { current }, { page },
            { current = !stale; null }, explicitLanguage = true, refusedKey = { refused })
        assertNull(card(null))
        assertNull(card("trailer0002"))
        assertEquals("https://media.example/2.mp4", card(id)?.url)
        assertNull(card(id, stale = true))
    }

    @Test fun playlistRecordsOnlyTheCurrentManualDeliveryAndCanUseItsOwnFileOnRetry() = runBlocking {
        var opens = 0
        val body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f,mp4a.40.2\"\nclip.m3u8\n"
        val media = TrailerMedia(open = {
            opens++
            object : HttpURLConnection(it) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode() = 200
                override fun getInputStream() = ByteArrayInputStream(body.toByteArray())
            }
        }, proxy = { url, _, _ -> url })
        val source = file(false)
        var current = true
        suspend fun select(manual: Boolean) =
            (media.select(source, "Example", 2000, manual) as TrailerMedia.Selection.Ready).playable
        val preview = select(false).bindTrailerOffer(id) { true }
        val clip = select(true).bindTrailerOffer(id) { current }
        assertEquals("https://manifest.googlevideo.com/clip.m3u8", clip.url)
        assertEquals(PlayerEngineRouter.Engine.EXOPLAYER, PlayerEngineRouter.choose(clip))
        assertEquals(PlayerEngineRouter.Engine.MPV, PlayerEngineRouter.choose(clip, PlayerEngineRouter.Override.MPV))
        assertEquals(PlayerEngineRouter.Engine.MPV, PlayerEngineRouter.choose(preview))
        assertEquals(PlayerEngineRouter.Engine.MPV, PlayerEngineRouter.choose(clip.copy(url = master)))
        assertFalse(clip.retainTrailerBackBuffer(Int.MAX_VALUE))
        val segment = "https://media.googlevideo.com/segment"
        preview.recordTrailerPlaylistError(403, segment)
        clip.copy(url = master).recordTrailerPlaylistError(403, segment)
        clip.recordTrailerPlaylistError(403, "https://media.googlevideo.com.example/x")
        assertFalse(clip.shouldCloseFailedTrailer(true, false))
        current = false
        clip.recordTrailerPlaylistError(403, segment)
        assertTrue(clip.shouldCloseFailedTrailer(true, false))
        assertNull(clip.refusedTrailerOffer(true, false))
        current = true
        clip.recordTrailerPlaylistError(500, segment)
        assertNull(clip.refusedTrailerOffer(false, true))
        clip.recordTrailerPlaylistError(403, segment)
        assertNull(preview.refusedTrailerOffer(false, true))
        assertEquals("https://www.youtube.com/watch?v=$id", clip.refusedTrailerOffer(false, true)?.take())
        assertEquals(video, select(true).url)
        assertSame(TrailerMedia.Selection.Refused, media.select(source.copy(manualFile = null), "Test", 2000, true))
        assertEquals(2, opens)
    }

    @Test fun aCompleteFileBehindAMasterStillNeedsTheOriginalProviderAndAValidDelivery() = runBlocking {
        val media = TrailerMedia(open = { response(it, 403) }, proxy = { _, _, _ -> error("no delivery") })
        for (url in listOf("https://media.googlevideo.com.example/video", "http://media.googlevideo.com/file",
            "https://media.googlevideo.com:8443/file", "https://media.googlevideo.com/clip.m3u8", video + "&expire=1")) {
            val source = file(false, videoUrl = url)
            assertSame(TrailerMedia.Selection.Refused, media.select(source, "Manual", 2000, true))
        }
    }

    @Test fun onlyVerifiedSmallManualFilesCanRetainTheFirstMinuteWithinBudget() = runBlocking {
        val media = TrailerMedia(proxy = { _, mime, _ -> "http://127.0.0.1/trailer/$mime" })
        val pair = file(true).copy(hlsManifestUrl = null, manualFile = null)
        suspend fun mount(offer: YouTubeDirectResolver.Resolved = pair, manual: Boolean = true): Playable =
            (media.select(offer, "Trailer", 0, manual) as TrailerMedia.Selection.Ready).playable
        val raw = mount()
        val clip = raw.bindTrailerOffer(id) { true }
        val total = 5_242_880 + 2_100_000
        assertFalse(raw.retainTrailerBackBuffer(Int.MAX_VALUE))
        assertTrue(clip.retainTrailerBackBuffer(4 * total))
        assertFalse(clip.retainTrailerBackBuffer(4 * total - 1))
        assertFalse(clip.copy(audioUrl = null).retainTrailerBackBuffer(Int.MAX_VALUE))
        assertFalse(mount(manual = false).bindTrailerOffer(id) { true }.retainTrailerBackBuffer(Int.MAX_VALUE))
        assertEquals(PlayerEngineRouter.Engine.MPV, PlayerEngineRouter.choose(clip))
        for (length in listOf("0", "-1", "bad", "40000000", Long.MAX_VALUE.toString(), "1&clen=1")) {
            val source = pair.copy(audioUrl = "https://media.googlevideo.com/audio?clen=$length")
            assertFalse(length, mount(source).bindTrailerOffer(id) { true }.retainTrailerBackBuffer(Int.MAX_VALUE))
        }
        assertNull(manualFileBytes(video, "https://media.example/audio?clen=1000"))
    }

    @Test fun theResponseParserStampsTheChosenMasterAndFileWithTheActualHttpDate() {
        val sent = 1_500_000_000_000L
        val url = video + "&expire=" + (sent / 1000 + 600)
        val data = JSONObject().put("hlsManifestUrl", master).put("formats", JSONArray().put(
            JSONObject().put("url", url).put("itag", 22).put("height", 720).put("mimeType", "video/mp4")))
        val response = JSONObject().put("streamingData", data)
            .put("playabilityStatus", JSONObject().put("status", "OK"))
            .put("videoDetails", JSONObject().put("lengthSeconds", 131))
        val connection = object : HttpURLConnection(URL("https://media.example/response")) {
            override fun connect() = error("offline fixture")
            override fun disconnect() = Unit
            override fun usingProxy() = false
            override fun getResponseCode() = 200
            override fun getDate() = sent
            override fun getInputStream() = ByteArrayInputStream(response.toString().toByteArray())
        }
        val result = YouTubeDirectResolver.readTrailerResponse(connection, 720, listOf("en"), "test")
        val source = (result as YouTubeDirectResolver.FetchResult.Data).resolved
        assertEquals(master, source.hlsManifestUrl)
        assertEquals(url, source.manualFile?.videoUrl)
        for (selected in listOf(source, requireNotNull(source.manualFile))) {
            assertEquals(sent, selected.hostDateMs)
            val received = selected.receivedElapsedMs
            assertEquals(sent + 1_000L, selected.trailerTime(received + 1_000L, 0L))
            assertFalse(selected.expired(selected.trailerTime(received + 599_000L, 0L)))
            assertTrue(selected.expired(selected.trailerTime(received + 600_000L, 0L)))
        }
    }

    @Test fun responseAgeSurvivesClockSkewAndExpiresEvenOnASlowClock() = runBlocking {
        val sent = 1_500_000_000_000L
        val expiry = sent + 6 * 3_600_000L
        val link = video + "&expire=${expiry / 1000}"
        val source = file(false, link, master + "?expire=${expiry / 1000}").receivedAt(sent, 0)
        for (hours in listOf(-48L, 0L, 7L, 24L)) {
            val now = source.trailerTime(1_000, sent + hours * 3_600_000)
            assertSame(source, source.cachedTrailer(now, manual = true))
            assertSame(source, source.cachedTrailer(now, manual = false))
            assertEquals(now, source.manualFile?.trailerTime(1_000, sent + hours * 3_600_000))
        }
        assertNull(source.cachedTrailer(source.trailerTime(expiry - sent, sent), manual = true))
        assertNull(source.cachedTrailer(source.trailerTime(expiry - sent, sent), manual = false))
        assertEquals(expiry, file(false).receivedAt(0, 0).trailerTime(1_000, expiry))
        val media = TrailerMedia(open = { response(it, 403) }, proxy = { url, _, _ -> url })
        val ready = media.select(source, "Example", 2000, true) as TrailerMedia.Selection.Ready
        assertEquals(link, ready.playable.url)
    }

    @Test fun normalCompletionAndAutomaticPreviewsNeverOwnAConfirmation() = runBlocking {
        val media = TrailerMedia(proxy = { url, _, _ -> url })
        val source = file(false).copy(hlsManifestUrl = null, manualFile = null)
        for (manual in listOf(false, true)) {
            val chosen = (media.select(source, "Test", 0, manual) as TrailerMedia.Selection.Ready).playable
            if (!manual) assertNull(chosen.mountIdentity)
            val bound = chosen.bindTrailerOffer(id) { true }
            assertNull(bound.refusedTrailerOffer(ended = true, failed = false))
            assertNull(bound.refusedTrailerOffer(ended = false, failed = true))
        }
    }

    @Test fun aLiveCardWithAClipKeyDoesNotStartManualPlayback() = runBlocking {
        val live = MetaItem("tt1234567", MediaType.MOVIE, "Live", trailerYouTubeId = id, liveEvidence = true)
        assertFalse(live.supportsCardTrailer())
        assertNull(resolveCardTrailer(live, emptyList(), { true }, { error("no lookup") }, { error("no host") }))
        assertNull(resolveCardTrailer(live.copy(trailerYouTubeId = null, liveEvidence = false), emptyList(),
            { true }, { detail("en").copy(liveEvidence = true) }, { error("no host") }))
    }

    @Test fun earlyDisconnectWithoutAnAccessRefusalCannotOpenAnOffer() = runBlocking {
        val track = video + "&probe=missing"
        val source = file(false).copy(videoUrl = track, hlsManifestUrl = null, manualFile = null)
        val media = TrailerMedia(proxy = { url, _, _ -> url })
        val chosen = (media.select(source, "Test", 0, true) as TrailerMedia.Selection.Ready).playable
        val bound = chosen.bindTrailerOffer(id) { true }
        assertEquals(2_097_152L, streamUntilRefused(track, audio = false, code = 404))
        assertFalse(VXTrailerProxy.denied(track))
        assertNull(bound.refusedTrailerOffer(true, false))
        assertNull(bound.refusedTrailerOffer(false, true))
        assertTrue(media.select(source, "Test", 0, true) is TrailerMedia.Selection.Ready)
    }

    @Test fun theRealCacheUsesTheResponseClockForBothModesWithoutFetchingAnotherAddress() {
        // Read the cache seam directly: a broken assertion must never fall through to a provider lookup.
        val get = YouTubeDirectResolver::class.java.getDeclaredMethod("cacheGet", String::class.java, Boolean::class.javaPrimitiveType)
            .apply { isAccessible = true }
        val sent = 1_500_000_000_000L
        for (manual in listOf(false, true)) {
            val key = "clock-test-$manual"
            val source = file(false, playlist = master + "?expire=" + (sent / 1000 + 600))
                .copy(deferredCacheKey = key, manualFile = null)
            for (age in listOf(0L, 600_000L)) {
                val cached = source.receivedAt(sent + age, android.os.SystemClock.elapsedRealtime())
                YouTubeDirectResolver.finishManifest(cached, remember = true)
                try {
                    val actual = get.invoke(YouTubeDirectResolver, key, manual)
                    if (age == 0L) assertSame(cached, actual) else assertNull(actual)
                } finally {
                    YouTubeDirectResolver.finishManifest(cached, remember = false)
                }
            }
        }
    }

    @Test fun bothHostsCloseOnlyTheFailedMountAndRequireAForegroundConfirmation() {
        fun source(name: String) = File("src/main/kotlin/com/vortx/android/$name.kt").readText()
        val player = source("player/PlayerScreen")
        val failed = player.substringAfter("var sourceFailureDispatched by").substringBefore("if (\n                !effectiveError")
        assertTrue("currentPlayable.isTrailer && playerState.hasEnded" in failed)
        assertTrue("currentPlayable.shouldCloseFailedTrailer(live.hasEnded, failed, live.positionMs, live.durationMs)" in failed)
        assertTrue("live.hasError || stallError" in failed)
        assertTrue("val offer = currentPlayable.refusedTrailerOffer(live.hasEnded, failed)" in failed)
        assertTrue("R.string.card_trailer_unavailable" in failed.substringBefore("currentOnError()"))
        assertTrue("if (currentPlayable.shouldCloseFailedTrailer(s.hasEnded, false, s.positionMs, s.durationMs)) return@LaunchedEffect" in player)
        assertTrue("currentPlayable.isTrailer && effectiveError -> playerState.copy(hasError = false" in player)
        assertTrue("currentOnError()" in failed.substringAfter("sourceFailureDispatched = true"))
        val lite = source("player/ExoPlayerEngine")
        assertTrue("player.playerError === error && displayMediaGeneration() != null" in lite)
        assertTrue("original.recordTrailerPlaylistError(it.responseCode, it.dataSpec.uri.toString())" in lite)
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val shell = source(host)
            assertTrue("rememberFailedTrailer(detailGeneration" in shell)
            val admission = shell.substringAfter("val failedTrailer = rememberFailedTrailer").substringBefore("}")
            assertTrue("playing == null && activeProfile?.isKids == false" in admission && "needsPicker == false" in admission)
            assertTrue("onTrailerRefused = { offer -> if (playing === playable) failedTrailer.value = offer }" in shell)
            assertTrue("reportRefusal?.invoke(offer)" in failed.substringBefore("currentOnError()"))
        }
        val dialog = source("ui/components/TrailerOfferDialog")
        assertTrue("if (tv) TvAmbientBlocker()" in dialog && "SecureFlagPolicy.SecureOn" in dialog)
        assertTrue("card_trailer_unavailable" in dialog.substringBefore("card_trailer_youtube_audio"))
        assertTrue("Lifecycle.State.RESUMED)) offer.take()" in dialog)
        assertTrue("!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) || !active()" in dialog)
        assertTrue("card_trailer_youtube_audio" in File("src/main/res/values-ru/strings_card_trailer.xml").readText())
        val page = source("ui/viewmodel/DetailViewModel").substringAfter("internal fun detailTrailerCard")
            .substringBefore("internal suspend fun preshowTrailer")
        assertFalse("continueWatchingAdmission != null" in page)
        assertTrue("peer = choosingDownloadSource" in page && "routeCurrent = isRouteAdmissionCurrent()" in page)
        assertTrue("kids = profiles.active?.isKids" in page && "it.sameTrailerChoice(detail, resolvedTrailer)" in page)
        assertTrue("detail = if (onIncomplete == null) null else detailTrailerAccess(detail)?.file" in page)
        assertTrue(page.startsWith("(detail: MetaDetail): MetaItem? = detailTrailerAccess(detail)?.card"))
        assertTrue("forcedAudioLanguage = language" in page && "trackPrefs.trailerLanguage == languageSetting" in page)
        assertTrue("resolveManualTrailer(detail, onIncomplete, language, ::mountedCurrent)" in page)
        assertTrue("it.bindTrailerOffer(ytId, current)" in page)
        val mounted = page.substringAfter("fun mountedCurrent()").substringBefore("var refused")
        assertTrue("PlaybackOwnerEpoch.isCurrent(viewer)" in mounted && "detailTrailerCard(detail) != null" in mounted)
        assertTrue("request.profileId == sourceSticky.currentProfileId()" in mounted)
        assertFalse("sourceRequestFence" in mounted || "sameTrailerChoice" in mounted || "admission()" in mounted)
        val menu = source("ui/components/CardTrailerMenu")
        assertTrue("trailerViewerAllowed(profile.isKids, profiles.needsPicker)" in menu)
        assertTrue("bindTrailerOffer(key, ::mountedViewerCurrent)" in menu && "Lifecycle.Event.ON_PAUSE" in menu)
        val viewer = menu.substringAfter("fun mountedViewerCurrent()").substringBefore("fun admitted()")
        assertTrue("PlaybackOwnerEpoch.isCurrent(epoch)" in viewer && "repo?.continueWatchingOwner() == owner" in viewer)
        assertFalse("original?.invoke" in viewer || "watch?.current" in viewer)
        assertTrue("original?.invoke(item, owner)" in menu && "visit === tap && admitted() && sameLanguages()" in menu)
    }
}
