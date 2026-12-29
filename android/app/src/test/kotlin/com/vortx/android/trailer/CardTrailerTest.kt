package com.vortx.android.trailer

import com.vortx.android.home.ContinueWatchingAdmission
import com.vortx.android.home.HomeRail
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CardTrailerTest {
    private val movie = MetaItem("tt1234567", MediaType.MOVIE, "Test")
    private val detail = MetaDetail(movie.id, movie.type, movie.name, trailerYouTubeId = "manual00001")
    private val trailer = Playable(url = "https://media.example/clip.mp4", title = "Test", isTrailer = true)

    @Test fun readOnlyRecommendationListsOfferATrailerButAnEditorPreviewDoesNot() {
        val editor = Catalog("smartCollection.preview", "", listOf(movie), readOnly = true)
        assertFalse(editor.offersReadOnlyTrailers())
        for (id in listOf("continue", "${HomeRail.FOR_YOU.catalogId}:one", "${HomeRail.SMART_COLLECTIONS.catalogId}:two")) {
            assertTrue(id, editor.copy(id = id).offersReadOnlyTrailers())
        }
    }

    @Test fun aMenuOnlyDescribesTheActionAndPlaybackStartsFromTheSelectedTitle() = runTest {
        var lookups = 0
        val resolved = mutableListOf<String>()
        suspend fun play(item: MetaItem) = resolveCardTrailer(item, listOf("en"), { true }, {
            lookups++
            detail.copy(type = it.type, id = it.id)
        }, youtube = { id -> resolved += id; trailer })
        assertTrue(movie.supportsCardTrailer())
        assertEquals(0, lookups)
        assertSame(trailer, play(movie.copy(type = MediaType.SERIES, trailerYouTubeId = "preview0001")))
        assertEquals(0, lookups)
        assertSame(trailer, play(movie))
        assertEquals(1, lookups)
        assertEquals(listOf("preview0001", "manual00001"), resolved)
    }

    @Test fun stalePrivateUnsupportedOrUnadmittedCardsNeverStartALookup() = runTest {
        val unavailable = movie.copy(continueWatchingPermit = "opaque")
        for (item in listOf(movie.copy(type = MediaType.TV), movie.copy(type = MediaType.CHANNEL),
            movie.copy(serverTitleOnly = true), movie.copy(inferredEditorialType = true),
            movie.copy(id = "tt0000000"), movie.copy(id = "tt12345678901"),
            movie.copy(id = "https://private.invalid/secret"), movie.copy(id = "tmdb:tv:99"),
            movie.copy(continueWatchingUnavailableMessage = "unavailable"), unavailable,
            unavailable.copy(continueWatchingAdmission = ContinueWatchingAdmission { false }))) {
            assertNull(resolveCardTrailer(item, emptyList(), { true }, { error("metadata") }, { error("play") }))
        }
        assertNull(resolveCardTrailer(movie, emptyList(), { false }, { error("metadata") }, { error("play") }))
    }

    @Test fun tmdbMappingStaysInTheSelectedNamespaceAndRejectsStaleOrInvalidResults() = runTest {
        val tv = movie.copy(type = MediaType.SERIES, id = "tmdb:tv:99")
        val film = movie.copy(id = "tmdb:99")
        val requests = mutableListOf<Pair<String, MediaType>>()
        val resolved = tv.cardTrailerTarget({ true }) { id, type -> requests += id to type; movie.id }
        assertEquals(tv.copy(id = movie.id), resolved)
        assertSame(film, film.cardTrailerTarget({ true }) { id, type -> requests += id to type; null })
        assertEquals(listOf("tmdb:99" to MediaType.SERIES, "tmdb:99" to MediaType.MOVIE), requests)
        assertNull(tv.cardTrailerTarget({ true }) { _, _ -> "tt0000000" })
        assertNull(tv.cardTrailerTarget({ true }) { _, _ -> "tmdb:movie:123" })
        assertNull(tv.cardTrailerTarget({ false }) { _, _ -> error("stale") })
        var current = true
        assertNull(tv.cardTrailerTarget({ current }) { _, _ -> current = false; movie.id })
    }

    @Test fun aContinueWatchingTapRetainsItsAdmissionThroughBothSuspensions() = runTest {
        var current = true
        val item = movie.copy(continueWatchingPermit = "opaque",
            continueWatchingAdmission = ContinueWatchingAdmission { current })
        assertSame(trailer, resolveCardTrailer(item, emptyList(), { true }, { detail }, { trailer }))
        assertNull(resolveCardTrailer(item, emptyList(), { true }, { current = false; detail }, { error("play") }))
        current = true
        assertNull(resolveCardTrailer(item, emptyList(), { true }, { detail }, { current = false; trailer }))
    }

    @Test fun lateMetadataAfterCancellationCannotStartThePlayerResolver() = runTest {
        val started = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        var played = false
        val request = launch {
            resolveCardTrailer(movie, emptyList(), { true }, {
                started.complete(Unit)
                withContext(NonCancellable) { finish.await(); detail }
            }, { played = true; trailer })
        }
        started.await()
        request.cancel()
        finish.complete(Unit)
        request.join()
        assertTrue(request.isCancelled)
        assertFalse(played)
    }

    @Test fun aMatchedPublicTitleWithoutATrailerCanDiscoverOneButNeverAfterTheCardIsRetired() = runTest {
        val empty = detail.copy(trailerYouTubeId = null)
        var current = true
        var discoveries = 0
        var plays = 0
        suspend fun lookup(result: MetaDetail?, retire: Boolean = false) = resolveCardTrailer(
            movie, listOf("en"), { current }, { result },
            youtube = { id -> assertEquals("trailer0001", id); plays++; trailer },
            discover = { discoveries++; if (retire) current = false; "trailer0001" },
        )
        assertNull(lookup(null))
        assertNull(lookup(empty.copy(id = "tt7654321")))
        assertNull(lookup(empty.copy(type = MediaType.SERIES)))
        assertNull(lookup(empty.copy(trailerYouTubeId = "../bad")))
        assertEquals(0, discoveries)
        assertSame(trailer, lookup(empty))
        assertNull(lookup(empty, retire = true))
        assertEquals(2, discoveries)
        assertEquals(1, plays)
    }

    @Test fun rejectMismatchedMetadataBadKeysOrFeaturePlayables() = runTest {
        for (meta in listOf(null, detail.copy(id = "tt7654321"), detail.copy(type = MediaType.SERIES),
            detail.copy(trailerYouTubeId = null), detail.copy(trailerYouTubeId = "../play?key"))) {
            assertNull(resolveCardTrailer(movie, emptyList(), { true }, { meta }, { error("play") }))
        }
        assertNull(resolveCardTrailer(movie, emptyList(), { true }, { detail }, { trailer.copy(isTrailer = false) }))
    }

    @Test fun manualDirectTrailersUseTheSelectedProvidersValidatedFileAndLanguage() = runTest {
        val files = JSONArray()
        for (lang in listOf("de", "en")) files.put(JSONObject().put("language", lang)
            .put("url", "https://media.example/$lang.mp4"))
        val meta = JSONObject().put("id", movie.id).put("type", "movie").put("trailerStreams", files)
        val direct = requireNotNull(DirectTrailer.from(meta, movie.type, emptySet()))
        val ready = detail.copy(trailerYouTubeId = null, directTrailer = direct)
        val result = requireNotNull(resolveCardTrailer(movie, listOf("en"), { true }, { ready }, { error("lookup") }))
        assertEquals("https://media.example/en.mp4", result.url)
        assertTrue(result.isTrailer)
        assertNull(result.mediaRef)
        assertNull(result.playbackContext)
    }

    @Test fun sharedActionUsesTheExistingPlayerOnBothFormFactors() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (file in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            assertTrue(file, "LocalCardTrailerPlayer provides" in source(file))
        }
        for (file in listOf("ui/components/PosterCard", "ui/tv/TvLibraryPosterCard", "ui/screens/HomeScreen")) {
            assertTrue(file, "CardTrailerMenu(" in source(file))
        }
        val menu = source("ui/components/CardTrailerMenu")
        assertFalse("repo.meta(" in menu)
        assertFalse("peekMeta(" in menu)
        val billboard = source("ui/screens/HomeScreen")
        assertTrue("canOfferCardTrailer(selected)" in billboard)
        assertTrue("CardTrailerMenu(selected, trailerMenu," in billboard)
        assertTrue("cardTrailerMetadata(" in menu)
        assertTrue("LocalCardTrailerAdmission provides" in source("ui/tv/TvLibraryRoutes"))
        for (file in listOf("ui/screens/OtherScreens", "ui/screens/MergedDiscoverSearchScreen", "ui/tv/TvSearchScreen")) {
            assertTrue(file, "controls.acceptsResult()" in source(file))
        }
        assertFalse("resolveRelatedDetailTitle(" in menu)
        assertTrue("TMDBPersonClient.recommendationSeed(" in menu)
        assertTrue("combinedClickable(" in source("ui/screens/HomeScreen"))
        assertTrue("LocalCardTrailerAdmission provides" in source("ui/components/HomeWatchSurface"))
        assertTrue("LocalCardTrailerAdmission provides" in source("ui/components/MoviePlayBadges"))
        for (file in listOf("ui/tv/TvCinemaCards", "ui/tv/TvComponents", "ui/screens/OtherScreens",
            "ui/screens/DetailScreen", "ui/screens/PersonScreen", "ui/components/CollectionsHub")) {
            assertTrue(file, "TRAILER_ONLY" in source(file))
        }
    }
}
