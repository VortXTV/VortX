package com.vortx.android.integrations

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class TraktHistoryImportTest {
    private val movie = """{"movie":{"ids":{"trakt":1,"imdb":"tt1234567","tmdb":20}}}"""
    private val show = """{"show":{"ids":{"trakt":1,"imdb":"tt7654321","tmdb":20}},"seasons":[{"number":0,"episodes":[{"number":2}]}]}"""
    private val film = MetaItem("tt1234567", MediaType.MOVIE, "Film")
    private val series = MetaItem("tt7654321", MediaType.SERIES, "Show")

    @Test fun shortPagesNeedEmptyTerminatorsAndTheDisplayNeverChangesLocalHistory() = runBlocking {
        val pages = listOf("[$movie]", "[]", "[$show]", "[]")
        val paths = mutableListOf<String>()
        val snapshot = requireNotNull(TraktHistoryImport.load({ true }) { request ->
            assertNull(request.body)
            paths.add(request.path)
            request.read(200, pages[paths.lastIndex])
        })
        assertEquals(listOf(
            "/sync/watched/movies?page=1&limit=50", "/sync/watched/movies?page=2&limit=50",
            "/sync/watched/shows?page=1&limit=50&extended=progress",
            "/sync/watched/shows?page=2&limit=50&extended=progress",
        ), paths)
        assertEquals(TraktHistoryImport.Mark.WATCHED, snapshot.mark(film))
        assertFalse(film.watched)
        assertEquals(TraktHistoryImport.Mark.WATCHED, snapshot.mark(film.copy(id = "tmdb:movie:20")))
        assertEquals(TraktHistoryImport.Mark.EPISODES, snapshot.mark(series.copy(id = "tmdb:tv:20")))
        assertEquals(TraktHistoryImport.Mark.EPISODES, snapshot.mark(series))
        assertEquals(TraktHistoryImport.Mark.WATCHED,
            snapshot.mark(series.copy(preferredEpisode = PreferredEpisode(0, 2))))
        assertNull(snapshot.mark(series.copy(preferredEpisode = PreferredEpisode(1, 2))))
        assertNull(snapshot.mark(series.copy(preferredEpisode = PreferredEpisode(0, 2, "other:0:2"))))
        assertNull(snapshot.mark(series.copy(preferredEpisode = PreferredEpisode(0, 2, upNext = true))))
        assertNull(snapshot.mark(film.copy(id = series.id)))
        assertNull(snapshot.mark(film.copy(id = "tmdb:tv:20")))
        assertNull(snapshot.mark(film.copy(type = MediaType.CHANNEL)))
        assertNull(snapshot.mark(film.copy(watched = true)))
        assertNull(snapshot.mark(film.copy(continueWatchingPermit = "local")))
        assertNull(snapshot.mark(film.copy(serverTitleOnly = true)))
        assertNull(snapshot.mark(film.copy(inferredEditorialType = true)))
    }

    @Test fun noPartialOrAmbiguousSnapshotCanReplaceACompletedRead() = runBlocking {
        val broken = listOf(
            listOf("[$movie]", "[$movie]"),
            listOf("[$movie]", "[]", "unavailable"),
            listOf("[$movie]", "[]", "[{}]"),
            listOf("[$movie]", "[]", "[${show.substringBefore(",\"seasons\"")}}]"),
            listOf("[$movie]", "[]", "[${show.replace(":2}", ":false}")}]"),
            listOf("[$movie]", "[]", "[$show]", "unavailable"),
            listOf("[$movie]", "[]", "[$show]", "[$show]"),
            listOf("[${movie.replace("tt1234567", "not-an-id")}]"),
            listOf("[${List(51) { movie }.joinToString()}]"),
        )
        for (pages in broken) {
            var read = 0
            val snapshot = TraktHistoryImport.load({ true }) { request ->
                val body = pages.getOrNull(read++) ?: "[]"
                if (body == "unavailable") request.read(503, "[]") else request.read(200, body)
            }
            assertNull(snapshot)
        }
        val empty = TraktHistoryImport.load({ true }) { it.read(200, "[]") }
        assertNotNull(empty)
        assertNull(empty?.mark(film))
    }

    @Test fun retiredPermissionOrSessionAndCancellationStopEveryPage() = runBlocking {
        var current = false
        var calls = 0
        assertNull(TraktHistoryImport.load({ current }) { calls++; it.read(200, "[]") })
        assertEquals(0, calls)
        current = true
        assertNull(TraktHistoryImport.load({ current }) {
            calls++
            current = false
            it.read(200, "[$movie]")
        })
        assertEquals(1, calls)
        current = true
        val cancelled = CancellationException("test")
        val outcome = runCatching { TraktHistoryImport.load({ current }) { throw cancelled } }
        assertSame(cancelled, outcome.exceptionOrNull())
    }

    @Test fun mountedPhoneAndTvReadOnlyTheCurrentOwnerAndNeverWriteAHistoryFile() {
        fun source(name: String) = File("src/main/kotlin/com/vortx/android/$name.kt").readText()
        val presentation = source("ui/components/TraktHomeBadges")
        for (required in listOf("personalViewer(ratings = false)", "viewer.admitted()",
            "ScrobbleService.toggleChanges", "KEY_TRAKT_IMPORT_WATCHED", "viewModel.ownsAmbientRows(",
            "TraktAuth.personalAction(", "repeatOnLifecycle", "viewer.current()")) {
            assertTrue(required, presentation.contains(required))
        }
        assertTrue(source("ui/screens/HomeScreen").contains("TraktHomeBadges(viewModel, s.data)"))
        assertTrue(source("ui/tv/TvHomeScreen").contains("TraktHomeBadges(viewModel, s.data)"))
        assertTrue(source("ui/components/Poster").contains("if (!continueWatching) TraktWatchedBadge(item)"))
        assertTrue(source("ui/tv/TvComponents").contains("if (showTraktHistory) TraktWatchedBadge(item)"))
        assertTrue(source("ui/tv/TvHomeScreen").contains("showTraktHistory = !tvIsContinueWatchingCatalog(catalog)"))
        val code = source("integrations/TraktHistoryImport") + presentation
        for (forbidden in listOf("setWatched(", "setVideoWatched(", "File(", "SharedPreferences",
            "Log.", "TraktSyncSupport.request(", "rememberSaveable", "copy(watched")) {
            assertFalse(forbidden, code.contains(forbidden))
        }
    }
}
