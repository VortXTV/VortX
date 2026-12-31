package com.vortx.android.trailer

import com.vortx.android.cast.CastEligibility
import com.vortx.android.engine.EngineState
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MediaType
import com.vortx.android.player.canReportPlayerProgress
import com.vortx.android.player.extras.PlayerHandoff
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DirectTrailerTest {
    private val direct = "https://media.example/preview/Trailer%202.mp4"
    private fun row(url: String = direct) = JSONObject().put("url", url)
    private fun detail(vararg streams: JSONObject, links: List<JSONObject> = emptyList()): MetaDetail {
        val meta = JSONObject().put("id", "tt12345").put("type", "movie").put("name", "Movie")
            .put("trailerStreams", JSONArray(streams.toList())).put("links", JSONArray(links))
        val ready = JSONObject().put("type", "Ready").put("content", meta)
        val root = JSONObject().put("metaItems", JSONArray().put(JSONObject().put("content", ready)))
        return requireNotNull(EngineState.parseMetaDetail(root.toString()))
    }

    @Test fun manualDirectTrailerStaysInThePlayerAndCannotAffectMovieHistory() {
        val meta = detail(row().put("name", "private stream description"))
        assertNull(meta.trailerYouTubeId)
        assertTrue(meta.hasManualTrailer)
        val trailer = requireNotNull(meta.copy().manualDirectTrailer(listOf("en")))
        assertEquals(direct, trailer.url)
        assertEquals("Movie", trailer.title)
        assertTrue(trailer.isTrailer)
        assertNull(trailer.mediaRef)
        assertNull(trailer.playbackContext)
        assertNull(trailer.watchPartyVideoId)
        assertEquals(0L, trailer.startPositionMs)
        assertTrue(trailer.headers.isEmpty() && trailer.externalSubtitles.isEmpty())
        assertFalse(canReportPlayerProgress(trailer, 180_000L, 180_000L))
        assertFalse(PlayerHandoff.canRouteExternally(trailer))
        assertFalse(CastEligibility.isCastable(trailer))
        assertFalse(meta.toString().contains(direct))
        assertFalse(trailer.toString().contains("Trailer%20"))
        assertNull(meta.copy(id = "different").manualDirectTrailer(emptyList()))
        assertNull(meta.copy(type = MediaType.SERIES).manualDirectTrailer(emptyList()))
    }

    @Test fun supportedVideoFilesFollowTheViewerLanguageThenProviderOrder() {
        val french = "https://media.example:443/fr.MOV"
        val meta = detail(row(), row(french).put("language", "fr-CA"),
            row("https://media.example/other.webm").put("lang", "fr"))
        assertEquals(french, meta.manualDirectTrailer(listOf("fr", "en"))?.url)
        assertEquals(direct, meta.manualDirectTrailer(listOf("de"))?.url)
        val link = row("https://media.example/clip.m4v").put("category", "Trailer")
        assertTrue(detail(links = listOf(link)).hasManualTrailer)
        assertFalse(detail(links = listOf(row().put("category", "Website"))).hasManualTrailer)
        assertFalse(detail().hasManualTrailer)
        val mixed = detail(row(), JSONObject().put("ytId", "manual00001"))
        assertTrue(mixed.hasManualTrailer)
        assertEquals("manual00001", mixed.trailerYouTubeId)
        assertNull(mixed.manualDirectTrailer(listOf("fr")))
        val native = requireNotNull(mixed.directTrailer)
        assertEquals(direct, native.preferred(mixed, "fr", explicit = false)?.url)
        assertNull(native.preferred(mixed, "fr", explicit = true))
        assertNull(native.preferred(mixed.copy(trailerYouTubeId = "manual00002"), "fr", explicit = false))
        val frenchMixed = detail(row(french).put("language", "fr-CA"), JSONObject().put("ytId", "manual00001"))
        assertEquals(french, frenchMixed.directTrailer?.preferred(frenchMixed, "fr-FR", explicit = true)?.url)
        assertNull(frenchMixed.directTrailer?.preferred(frenchMixed, "en", explicit = true))
        assertFalse(frenchMixed.toString().contains(french))
    }

    @Test fun urlsRequiringExtraAuthorityAndConflictingCopiesStayInert() {
        for (bad in listOf(
            "http://media.example/a.mp4", "file:///a.mp4", "https://localhost/a.mp4",
            "https://127.0.0.1/a.mp4", "https://[::1]/a.mp4", "https://home.internal/a.mp4",
            "https://user@media.example/a.mp4", "https://media.example:8080/a.mp4",
            "https://media.example/a.mp4?token=private", "https://media.example/a.mp4#fragment",
            "https://media.example/../a.mp4", "https://media.example/%2fsecret.mp4",
            "https://media.example/a.m3u8", "https://media.example/a.m3u8.mp4",
            "https://media.example/a.mpd", "https://media.example/a.html",
            "https://media.example/" + "x".repeat(2048) + ".mp4",
        )) assertFalse(detail(row(bad)).hasManualTrailer)
        for (key in listOf("zipUrls", "infoHash", "nzbUrl", "externalUrl", "vortxProvider", "headers", "requestHeaders")) {
            val restricted = row().put(key, JSONObject.NULL)
            assertFalse(key, detail(row(), restricted).hasManualTrailer)
        }
        val restricted = row().put("behaviorHints", JSONObject().put("proxyHeaders", JSONObject()))
        val alias = row("https://MEDIA.example:443/preview/Trailer%202.mp4").put("category", "Trailer")
        assertFalse(detail(restricted, links = listOf(alias)).hasManualTrailer)
        val clean = "https://media.example/clean.mp4"
        assertEquals(clean, detail(restricted, row(clean)).manualDirectTrailer(emptyList())?.url)
    }

    @Test fun tvQrSharingRejectsPrivateSessionsAndTrailersBeforeReadingThePlaybackLink() {
        val source = File("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt").readText()
        val share = source.substringAfter("private fun tvStreamShareLink(playable: Playable): String? {", "")
            .substringBefore("val url = playable.url")
        assertTrue("if (playable.privateSession != null || playable.isTrailer) return null" in share)
    }

    @Test fun bothScreensUseTheSameManualActionAndFencedHandoff() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val text = source(path)
            assertTrue(path, ".hasManualTrailer" in text)
            assertTrue(path, "beginUnqueuedPlayback { viewModel.playTrailer() }" in text)
            assertTrue(path, "!ready.isAdmitted()" in text)
        }
        val body = source("ui/viewmodel/DetailViewModel").substringAfter("fun playTrailer() {")
            .substringBefore("/// The hero Watch/Resume action")
        assertTrue("manualDirectTrailer(trackPrefs.trailerAudioLanguages)" in body)
        assertTrue("playbackResolveFence.begin(request" in body && "publishPlaybackResolve(" in body)
        assertTrue("TrailerCoordinator.trailerPlayable(" in body)
        assertFalse("manualDirectTrailer" in source("ui/tv/TvHeroAmbientTrailer"))
        assertFalse("manualDirectTrailer" in source("trailer/TrailerAutoplay"))
    }
}
