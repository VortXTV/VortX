package com.vortx.android.cast

import com.vortx.android.integrations.buildMediaRef
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.Playable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/// Pure gating rules for the Cast lane. Mirrors the Apple `PlayerEngineRouter` loopback gate: only a
/// direct / HLS / debrid HTTP(S) stream a remote receiver can reach is castable; torrents (loopback
/// streaming-server URLs), trailers (UA-locked googlevideo), and non-HTTP URLs never are.
class CastEligibilityTest {

    @Test fun usableFrameworkCanSearchForVideoReceiversBeforePassiveDiscoveryFindsOne() {
        assertFalse(CastAvailability.UNAVAILABLE.offersVideoChooser)
        assertTrue(CastAvailability.NO_DEVICES.offersVideoChooser)
        assertTrue(CastAvailability.AVAILABLE.offersVideoChooser)
        assertTrue(CastAvailability.CONNECTING.offersVideoChooser)
        assertTrue(CastAvailability.CONNECTED.offersVideoChooser)
    }

    @Test fun castLabelsOnlyTheSelectedSeriesAndKeepsExplicitEpisodeNumbers() {
        val media = playable("https://example.org/movie-S5E8.mp4")
        fun episode(series: Boolean, season: Int?, number: Int?) = media.copy(
            mediaRef = MediaRef(isSeries = series, season = season, episode = number),
        )
        assertEquals(null, CastEligibility.episode(media))
        assertEquals(null, CastEligibility.episode(episode(false, 2, 3)))
        val show = episode(true, 0, 6)
        assertEquals(CastEligibility.Episode(0, 6), CastEligibility.episode(show))
        assertEquals(CastEligibility.Episode(null, null), CastEligibility.episode(episode(true, null, null)))
        assertEquals(CastEligibility.Episode(null, null), CastEligibility.episode(episode(true, -1, 0)))
        assertEquals(CastEligibility.Episode(null, 173), CastEligibility.episode(episode(true, null, 173)))
        assertEquals(null, CastEligibility.episode(show.copy(isLive = true)))
        assertEquals(null, CastEligibility.episode(show.copy(isTrailer = true)))
    }

    @Test fun onlyKnownAudioOnlyReceiversRefuseVideoBeforeConnecting() {
        assertFalse(CastEligibility.canSendVideo(audioOut = true, videoOut = false))
        assertTrue(CastEligibility.canSendVideo(audioOut = true, videoOut = true))
        assertTrue(CastEligibility.canSendVideo(audioOut = false, videoOut = true))
        assertTrue(CastEligibility.canSendVideo(audioOut = false, videoOut = false))
    }

    @Test fun castReadsTheMountedCatalogueEvenWhenTrackingDropsNumbersOrDoesNotRecogniseTheId() {
        fun selection(id: String, row: Episode): Playable {
            val context = PlaybackContext(
                PlaybackContext.Owner("viewer", true), id, row.id, "series", row.season, row.episode, "Show", null,
                PlaybackContext.Provenance(null, null, false, null, null), nativeSessionRevision = 4,
                hasExplicitSeason = row.hasExplicitSeason, hasExplicitEpisode = row.hasExplicitEpisode,
            )
            return playable("https://example.org/S5E8.mp4").copy(
                playbackContext = context, watchPartyVideoId = row.id,
                mediaRef = buildMediaRef(MediaType.SERIES, id, row, "Show", null),
            )
        }
        val special = selection("tt1234567", Episode("special", "Preview", 0, 4)).copy(title = "private-filename.mkv")
        assertEquals("Show", CastEligibility.catalogueTitle(special))
        assertEquals(null, CastEligibility.catalogueTitle(special.copy(watchPartyVideoId = "stale")))
        assertEquals(null, CastEligibility.catalogueTitle(special.copy(mediaRef = null, playbackContext = null)))
        val mounted = requireNotNull(special.playbackContext)
        for (name in listOf("  ", mounted.contentId, mounted.videoId, "https://host/link", "MAGNET:link",
                "Header\nValue", "A\u202EB", "X".repeat(121))) {
            assertEquals(null, CastEligibility.catalogueTitle(special.copy(playbackContext = mounted.copy(title = name))))
        }
        assertEquals("Legacy", CastEligibility.catalogueTitle(special.copy(playbackContext = null,
            mediaRef = MediaRef(isSeries = true, title = "Legacy"))))
        assertEquals(null, requireNotNull(special.mediaRef).season)
        assertEquals(CastEligibility.Episode(0, 4), CastEligibility.episode(special))
        val absolute = selection("kitsu:12345", Episode("episode", "Episode 173", 0, 173, hasExplicitSeason = false))
        assertEquals(null, absolute.mediaRef)
        assertEquals(CastEligibility.Episode(null, 173), CastEligibility.episode(absolute))
        val unnumbered = selection("tt1234567", Episode("opaque", "Bonus", 1, 2,
            hasExplicitSeason = false, hasExplicitEpisode = false))
        assertEquals(CastEligibility.Episode(null, null), CastEligibility.episode(unnumbered))
        assertEquals(null, CastEligibility.episode(special.copy(watchPartyVideoId = "other")))
        assertEquals(null, CastEligibility.episode(special.copy(
            playbackContext = requireNotNull(special.playbackContext).copy(type = "movie"),
        )))
    }

    private fun playable(
        url: String,
        isTorrent: Boolean = false,
        isTrailer: Boolean = false,
    ) = Playable(url = url, title = "Test", isTorrent = isTorrent, isTrailer = isTrailer)

    @Test
    fun `direct https stream is castable`() {
        assertTrue(CastEligibility.isCastable(playable("https://cdn.example.com/movie.mp4")))
    }

    @Test
    fun `remote http hls stream is castable`() {
        assertTrue(CastEligibility.isCastable(playable("http://debrid.example.com/stream/index.m3u8")))
    }

    @Test
    fun `loopback streaming-server url is not castable`() {
        assertFalse(CastEligibility.isCastable(playable("http://127.0.0.1:11470/hls/master.m3u8")))
        assertFalse(CastEligibility.isCastable(playable("http://localhost:8080/play.mp4")))
    }

    @Test
    fun `torrent is never castable even with a remote-looking url`() {
        assertFalse(CastEligibility.isCastable(playable("http://127.0.0.1:11470/stream", isTorrent = true)))
    }

    @Test
    fun `trailer is never castable`() {
        assertFalse(
            CastEligibility.isCastable(
                playable("https://rr3.googlevideo.com/videoplayback?x=1", isTrailer = true),
            ),
        )
    }

    @Test
    fun `header-gated stream is not castable because the receiver cannot replay headers`() {
        assertFalse(
            CastEligibility.isCastable(
                Playable(
                    url = "https://cdn.example.com/protected.m3u8",
                    title = "Protected",
                    headers = mapOf("Referer" to "https://addon.example/"),
                ),
            ),
        )
    }

    @Test
    fun `non-http urls are not castable`() {
        assertFalse(CastEligibility.isCastable(playable("magnet:?xt=urn:btih:abcdef")))
        assertFalse(CastEligibility.isCastable(playable("file:///data/local/clip.mp4")))
        assertFalse(CastEligibility.isCastable(playable("content://media/external/video/1")))
    }

    @Test
    fun `content type is guessed from the url extension`() {
        assertEquals("application/x-mpegURL", CastEligibility.contentType("https://x.example/a.m3u8"))
        assertEquals("application/dash+xml", CastEligibility.contentType("https://x.example/a.mpd"))
        assertEquals("video/webm", CastEligibility.contentType("https://x.example/a.webm"))
        assertEquals("video/mp4", CastEligibility.contentType("https://x.example/a.mp4"))
        assertEquals(null, CastEligibility.contentType("https://x.example/stream?id=7"))
        assertEquals(null, CastEligibility.contentType("https://x.example/stream"))
        assertEquals(null, CastEligibility.contentType("https://x.example/file.bin"))
        assertEquals(null, CastEligibility.contentType("https://x.example?download=movie.mp4"))
        assertFalse(CastEligibility.isCastable(playable("https://x.example?download=movie.m3u8")))
    }

    @Test
    fun `unknown private or transient streams cannot be probed`() {
        val stream = playable("https://x.example/stream")
        assertTrue(CastEligibility.isCastable(stream))
        assertFalse(CastEligibility.isCastable(stream.copy(url = "https://x.example/stream?token=sample")))
        assertFalse(CastEligibility.isCastable(stream.copy(communityJsTransport = true)))
        assertFalse(CastEligibility.isCastable(stream.copy(headers = mapOf("Cookie" to "sample"))))
        assertFalse(CastEligibility.isCastable(stream.copy(userAgent = "App")))
        assertFalse(CastEligibility.isCastable(stream.copy(audioUrl = "https://x.example/audio")))
        assertFalse(CastEligibility.isCastable(stream.copy(isTorrent = true)))
        assertTrue(CastEligibility.isCastable(stream.copy(url = "https://x.example/stream.mp4?id=7")))
    }

    @Test
    fun `subtitle content type is guessed from the url extension`() {
        assertEquals("application/x-subrip", CastEligibility.subtitleContentType("https://x.example/s.srt"))
        assertEquals("text/vtt", CastEligibility.subtitleContentType("https://x.example/s.vtt"))
        assertEquals("text/vtt", CastEligibility.subtitleContentType("https://x.example/subs?lang=en"))
    }
}
