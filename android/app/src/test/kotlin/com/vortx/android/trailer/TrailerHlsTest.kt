package com.vortx.android.trailer

import com.vortx.android.model.Playable
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TrailerHlsTest {
    private val master = "https://manifest.googlevideo.com/api/manifest/hls_variant/a/index.m3u8"
    private val track = "https://media.googlevideo.com/videoplayback?clen=6"
    private val agent = "fixture"
    private val av = "avc1.4d401f,mp4a.40.2"
    private fun variant(height: Int, url: String, codecs: String = av, extra: String = "") =
        "#EXT-X-STREAM-INF:BANDWIDTH=1200000,CODECS=\"$codecs\",RESOLUTION=1280x$height$extra\n$url\n"

    private class Playlist(url: URL, private val code: Int, text: String) : HttpURLConnection(url) {
        private val body = ByteArrayInputStream(text.toByteArray())
        var closed = false
        override fun connect() = Unit
        override fun usingProxy() = false
        override fun disconnect() { closed = true }
        override fun getResponseCode() = code
        override fun getInputStream() = body.also { check(code == 200) }
    }

    private suspend fun TrailerMedia.playable(source: YouTubeDirectResolver.Resolved, title: String, budget: Long) =
        TrailerCoordinator.selectPlayback(source, title, budget, this) { null }

    private fun offer(dub: Boolean = false): JSONObject {
        fun audio(code: String) = JSONObject().put("url", "$track&lang=$code")
            .put("mimeType", "audio/mp4").put("audioTrack", JSONObject().put("id", "$code.1"))
        val adaptive = JSONArray()
            .put(JSONObject().put("url", track).put("mimeType", "video/mp4; codecs=avc1").put("height", 720))
            .put(audio("en"))
        if (dub) adaptive.put(audio("hi"))
        return JSONObject().put("adaptiveFormats", adaptive).put("hlsManifestUrl", master)
    }

    @Test fun hlsWinsOverSplitAndNeverEntersTheFileProxy() = runBlocking {
        val source = requireNotNull(YouTubeDirectResolver.pick(offer(), 720, listOf("en"), agent))
        val response = Playlist(URL(master), 200, "#EXTM3U\n" +
            variant(360, "small.m3u8") + variant(1080, "over.m3u8") + variant(720, "ok.m3u8?a=x%2By"))
        val media = TrailerMedia(open = { assertEquals(master, it.toString()); response },
            proxy = { _, _, _ -> error("manifest entered file proxy") })
        val clip = requireNotNull(media.playable(source, "Fixture", 2_000L))
        assertTrue(clip.isTrailer && response.closed)
        assertEquals("https://manifest.googlevideo.com/api/manifest/hls_variant/a/ok.m3u8?a=x%2By", clip.url)
        assertNull(clip.audioUrl)
        assertEquals(agent, clip.userAgent)
        assertEquals(agent, response.getRequestProperty("User-Agent"))
        assertFalse(response.instanceFollowRedirects)
    }

    @Test fun hlsOnlyCanPlayButAnUnprovenAudioOrHeightNeverBecomesAFile() = runBlocking {
        val source = requireNotNull(YouTubeDirectResolver.pick(JSONObject().put("hlsManifestUrl", master),
            720, listOf("en"), agent))
        for (row in listOf(variant(720, "clip.m3u8", "avc1.4d401f"), variant(720, "clip.m3u8", "mp4a.40.2"),
            variant(720, "clip.m3u8", "avc1.unknown,mp4a.40.invalid"),
            variant(720, "clip.m3u8", extra = ",AUDIO=\"dub\""), variant(1080, "over.m3u8"),
            variant(720, "https://elsewhere.invalid/clip.m3u8"), variant(720, "clip.mpd"),
            variant(720, "clip.m3u8", extra = ",RESOLUTION=160x144"), "#EXTINF:10,\na.ts\n")) {
            val media = TrailerMedia(open = { Playlist(it, 200, "#EXTM3U\n$row") },
                proxy = { _, _, _ -> error("manifest entered file proxy") })
            assertNull(media.playable(source, "Fixture", 2_000L))
        }
        val media = TrailerMedia(open = { Playlist(it, 200, "#EXTM3U\n" + variant(720, "ok.m3u8")) })
        assertTrue(media.playable(source, "Fixture", 2_000L)?.url?.endsWith("ok.m3u8") == true)
    }

    @Test fun selectedDubRetainsTheOriginalSidecarAndNeverFetchesAMaster() = runBlocking {
        val resolved = requireNotNull(YouTubeDirectResolver.pick(offer(dub = true), 1080, listOf("hi", "en"), agent))
        val media = TrailerMedia(open = { error("must keep requested dub") }, proxy = { url, _, _ -> url })
        val clip = requireNotNull(media.playable(resolved, "Fixture", 2_000L))
        assertEquals("hi", resolved.selectedAudioLanguage)
        assertEquals(listOf("en", "hi"), resolved.availableAudioLanguages)
        assertEquals("$track&lang=hi", clip.audioUrl)
        assertEquals(track, clip.url)
    }

    @Test fun aRefusalNeverTriggersTheDirectLegsOrASecondRequest() = runBlocking {
        val source = requireNotNull(YouTubeDirectResolver.pick(offer(), 720, listOf("en"), agent))
        var opened = 0
        val media = TrailerMedia(open = { opened++; Playlist(it, 403, "") },
            proxy = { _, _, _ -> error("refusal cannot start fallback") })
        repeat(2) { assertNull(media.playable(source, "Fixture", 2_000L)) }
        assertEquals(1, opened)
    }

    @Test fun badOrOversizedPlaylistsKeepAnExistingAuthorizedFilePair() = runBlocking {
        val source = requireNotNull(YouTubeDirectResolver.pick(offer(), 720, listOf("en"), agent))
        val body = "#EXTM3U\n" + variant(720, "clip.m3u8") + "#".repeat(140_000)
        val media = TrailerMedia(open = { Playlist(it, 200, body) }, proxy = { url, _, _ -> url })
        val clip = requireNotNull(media.playable(source, "Fixture", 2_000L))
        assertEquals(track, clip.url)
        assertEquals("$track&lang=en", clip.audioUrl)
    }

    @Test fun aProviderPlaylistCannotEscapeThroughAFileFieldOrAPlayerProxy() {
        for (path in listOf("api/manifest/hls_variant/v", "api/manifest/hls_playlist/v",
            "api/manifest/dash/v", "clip.m3u8", "clip.mpd")) {
            val url = "https://manifest.googlevideo.com/$path"
            assertTrue(isTrailerPlaylist(url))
            assertNull(VXTrailerProxy.proxied(url, "video/mp4", agent))
        }
        val playlistInFile = JSONObject().put("formats", JSONArray().put(JSONObject().put("itag", 22)
            .put("url", track).put("mimeType", "application/vnd.apple.mpegurl")))
        assertNull(YouTubeDirectResolver.pick(playlistInFile, 1080, listOf("en"), agent))
    }

    @Test fun exhaustedBudgetDoesNotStartAManifestReadOrExposeAnOverCapFile() = runBlocking {
        val formats = JSONArray().put(JSONObject().put("itag", 22).put("url", track).put("height", 720))
        val source = requireNotNull(YouTubeDirectResolver.pick(JSONObject().put("hlsManifestUrl", master)
            .put("formats", formats), 360, listOf("en"), agent))
        val media = TrailerMedia(open = { error("no budget for I/O") },
            proxy = { _, _, _ -> error("too large") })
        assertNull(media.playable(source, "Fixture", 0))
    }

    private fun onlyMaster() = requireNotNull(YouTubeDirectResolver.pick(
        JSONObject().put("hlsManifestUrl", master), 720, listOf("en"), agent))

    @Test fun coordinatorUsesConfiguredWorkerOnceForAnUnsupportedMaster() = runBlocking {
        var requests = 0
        val media = TrailerMedia(open = {
            requests++
            Playlist(it, 200, "#EXTM3U\n" + variant(720, "video-only.m3u8", "avc1.4d401f"))
        }, proxy = { _, _, _ -> error("a playlist is never a file") })
        val fallback = Playable(url = "https://synthetic.invalid/clip", title = "Fixture", isTrailer = true)
        var workers = 0
        val selected = TrailerCoordinator.selectPlayback(onlyMaster(), "Fixture", 2_000L, media) {
            workers++
            fallback
        }
        assertSame(fallback, selected)
        assertEquals(1, workers)
        assertEquals(1, requests)
    }

    @Test fun coordinatorUsesWorkerForAnExhaustedValidationBudgetWithoutOpeningAConnection() = runBlocking {
        val media = TrailerMedia(open = { error("outside budget") }, proxy = { _, _, _ -> error("no file") })
        val fallback = Playable(url = "https://synthetic.invalid/clip", title = "Fixture", isTrailer = true)
        assertSame(fallback, TrailerCoordinator.selectPlayback(onlyMaster(), "Fixture", 0, media) { fallback })
    }

    @Test fun coordinatorUsesTheWorkerOnTimeoutButKeepsAUsablePairWhenAvailable() = runBlocking {
        val media = TrailerMedia(open = { throw java.net.SocketTimeoutException() },
            proxy = { url, _, _ -> url })
        val fallback = Playable(url = "https://synthetic.invalid/clip", title = "Fixture", isTrailer = true)
        assertSame(fallback, TrailerCoordinator.selectPlayback(onlyMaster(), "Fixture", 2_000, media) { fallback })
        val pair = requireNotNull(YouTubeDirectResolver.pick(offer(), 720, listOf("en"), agent))
        val selected = TrailerCoordinator.selectPlayback(pair, "Fixture", 2_000, media) { error("file is usable") }
        assertEquals(track, selected?.url)
        assertEquals("$track&lang=en", selected?.audioUrl)
    }

    @Test fun coordinatorDoesNotConsultAnotherSourceAfterAnExplicitDenial() = runBlocking {
        val refused = onlyMaster()
        var opens = 0
        val media = TrailerMedia(open = { opens++; Playlist(it, 403, "") },
            proxy = { _, _, _ -> error("no file on refusal") })
        repeat(2) {
            assertNull(TrailerCoordinator.selectPlayback(refused, "Fixture", 2_000L, media) {
                error("denial cannot start worker")
            })
        }
        assertEquals(1, opens)
    }

    @Test fun onlyProviderOfferedSecureHlsMastersAreEligible() {
        for (url in listOf("http://manifest.googlevideo.com/a.m3u8", "https://evilgooglevideo.com/a.m3u8",
            "https://googlevideo.com.evil.example/a.m3u8", "https://user@googlevideo.com/a.m3u8",
            "https://googlevideo.com:8080/a.m3u8", "https://googlevideo.com/a.mpd",
            "https://googlevideo.com/a.mp4?file=.m3u8")) {
            assertNull(YouTubeDirectResolver.pick(JSONObject().put("hlsManifestUrl", url), 1080, listOf("en"), agent))
        }
        val wrongField = JSONObject().put("formats", JSONArray().put(JSONObject().put("itag", 22).put("url", master)))
        assertNull(YouTubeDirectResolver.pick(wrongField, 1080, listOf("en"), agent))
    }
}
