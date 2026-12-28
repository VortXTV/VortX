package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.TMDBPersonClient
import java.time.LocalDate
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ServerBrowseTest {
    private val today = LocalDate.parse("2026-12-28")
    private fun row(title: String, facts: ServerBrowseFacts = ServerBrowseFacts()) =
        ServerRow(title, "Movie", facts = facts)

    @Test fun unicodeIndexSearchAndGenrePreserveOriginalRowsIncludingNamesakes() {
        val genre = ServerBrowseFacts(genres = listOf("Drama", "Science fiction"))
        val first = row("Été", genre)
        val second = row("E\u0301te\u0301", ServerBrowseFacts(genres = listOf("Drama", "Action")))
        val rows = List(10_000) { row("Item $it") } + listOf(first, second, row("東京"), row("𐐀awn"), row("🎬"), row("9"))
        val result = ServerBrowseFilter(query = "  ETE ", genre = "drama").applyTo(rows, today)
        assertEquals(listOf(first, second), result)
        assertSame(first, result.first())
        assertSame(second, result.last())
        assertEquals(listOf("東京"), ServerBrowseFilter(initial = "東").applyTo(rows, today).map { it.title })
        assertEquals(listOf("𐐀awn"), ServerBrowseFilter(initial = "𐐀").applyTo(rows, today).map { it.title })
        assertEquals(listOf("🎬", "9"), ServerBrowseFilter(initial = "#").applyTo(rows, today).map { it.title })
        assertEquals(listOf(first, second), ServerBrowseFilter(initial = "E").applyTo(rows, today))
        assertEquals(listOf(second), ServerBrowseFilter(genre = "Action").applyTo(rows, today))
        assertEquals(10_004, ServerBrowseFilter(genre = "").applyTo(rows, today).size)
        assertSame(rows, ServerBrowseFilter().applyTo(rows, today))
        assertEquals(listOf("Action", "Drama", "Science fiction"), serverGenreChoices(rows))
        assertEquals(setOf("E", "I", "東", "𐐀", "#"), serverInitials(rows).toSet())
    }

    @Test fun thirtyUtcDaysAreIndependentOfHistoryYearAndMissingFacts() {
        val recent = row("Old film", ServerBrowseFacts(added = today.minusDays(29), played = true))
        val released = row("Just out", ServerBrowseFacts(added = today.minusDays(30), released = today, played = false))
        val future = row("Next year", ServerBrowseFacts(released = today.plusDays(1)))
        val empty = row("No metadata")
        val rows = listOf(recent, released, future, empty)
        assertEquals(listOf(recent), ServerBrowseFilter(date = ServerDateFilter.ADDED).applyTo(rows, today))
        assertEquals(listOf(released), ServerBrowseFilter(date = ServerDateFilter.RELEASED).applyTo(rows, today))
        assertEquals(listOf(future, empty), ServerBrowseFilter(date = ServerDateFilter.ADDED_UNKNOWN).applyTo(rows, today))
        assertEquals(listOf(recent, empty), ServerBrowseFilter(date = ServerDateFilter.RELEASED_UNKNOWN).applyTo(rows, today))
        assertEquals(listOf(future, empty), ServerBrowseFilter(status = ServerPlayedFilter.UNKNOWN).applyTo(rows, today))
        assertEquals(listOf(recent), ServerBrowseFilter(status = ServerPlayedFilter.PLAYED).applyTo(rows, today))
        assertEquals(listOf(released), ServerBrowseFilter(status = ServerPlayedFilter.UNWATCHED).applyTo(rows, today))
        assertTrue(ServerBrowseFilter(date = ServerDateFilter.ADDED, status = ServerPlayedFilter.UNWATCHED).applyTo(rows, today).isEmpty())
    }

    @Test fun malformedOrPrivateFieldsAndAmbiguousIdsCannotBecomeFacts() {
        val bad = JSONObject("""{"ProductionYear":2026,"PremiereDate":"2026-02-29",
            "DateCreated":"2026-12-22T00:00:00","UserData":{"Played":"false","PlaybackPositionTicks":1},
            "Genres":[" Drama ","DRAMA","secret-value","https://private","/media/file","token=private",42],
            "ProviderIds":{"Tmdb":"396","TMDB":"398","Imdb":"not-an-id"}}""")
        val facts = ServerBrowseFacts.jellyfin(bad, MediaType.MOVIE, "secret-value", watchAllowed = true)
        assertNull(facts.added)
        assertNull(facts.released)
        assertNull(facts.played)
        assertTrue(facts.ids.isEmpty())
        assertEquals(listOf("Drama"), facts.genres)
        val plex = ServerBrowseFacts.plex(JSONObject("""{"viewCount":-1,"year":2026,
            "addedAt":1772804400123,"originallyAvailableAt":"2026-13-03","Guid":[
            {"id":"fakeimdb://tt123"},{"id":"tmdb://0123"}]}"""), MediaType.MOVIE, "secret-value", watchAllowed = true)
        assertTrue(plex.ids.isEmpty())
        assertNull(plex.released)
        assertNull(plex.added)
        assertNull(plex.played)
    }

    @Test fun filmographyKeepsSameNumberInDifferentNamespacesAndRejectsUnconfirmedTypes() {
        val raw = JSONObject("""{"id":9,"cast":[
            {"id":42,"title":"Film","poster_path":"/a","media_type":"movie"},
            {"id":42,"name":"Show","poster_path":"/b","media_type":"tv"},
            {"id":42,"name":"Again","poster_path":"/c","media_type":"tv"},
            {"id":47,"name":"Unconfirmed","poster_path":"/d"}]}""")
        val items = TMDBPersonClient.creditItems(9, raw)
        assertEquals(listOf("Film", "Show"), items.map { it.name })
        assertTrue(TMDBPersonClient.creditItems(10, raw).isEmpty())
        val movie = ServerCreditId(MediaType.MOVIE, "tmdb:42")
        assertSame(items.first(), items.filter { movie.matches(it) }.single())
        assertFalse(movie.matches(MetaItem("tmdb:62", MediaType.MOVIE, "Film")))
    }

    @Test fun creditPagesAreReplacedOnRefreshAndIsolatedAcrossServerLibraryAndGrant() {
        val a = UUID.randomUUID()
        val b = UUID.randomUUID()
        val index = ServerCreditIndex()
        val owner = Any()
        val profile = Any()
        val roster = Any()
        val current = ServerCreditScope(owner, profile, roster, 5L)
        val movie = ServerCreditId(MediaType.MOVIE, "tmdb:42")
        val show = ServerCreditId(MediaType.SERIES, "tmdb:42")
        index.record(current, a, "one", 0, setOf(movie))
        index.record(current, a, "two", 0, setOf(show))
        index.record(current, b, "one", 0, setOf(show))
        assertEquals(setOf(movie, show), index.known(current, a))
        assertEquals(setOf(show), index.known(current, b))
        index.record(current, a, "one", 0, emptySet())
        assertEquals(setOf(show), index.known(current, a))
        assertTrue(index.known(ServerCreditScope(owner, Any(), roster, 5L), a).isEmpty())
        assertTrue(index.known(ServerCreditScope(Any(), profile, roster, 5L), b).isEmpty())
        assertTrue(index.known(ServerCreditScope(owner, profile, Any(), 5L), b).isEmpty())
        assertTrue(index.known(ServerCreditScope(owner, profile, roster, 6L), b).isEmpty())
    }

    @Test fun jumpsValidateWireTotalsAndRestoreTheExactPageAfterSearchOrPrevious() {
        val start = ServerBrowseCursor()
        val page = ServerPage(emptyList(), 3, total = 10_000)
        val next = checkNotNull(start.next(page))
        assertEquals(3, next.offset)
        val last = checkNotNull(next.jump("10000", page))
        assertEquals(9_999, last.offset)
        assertSame(next, last.previous)
        assertSame(start, next.previous)
        assertNull(start.previous)
        assertNull(last.next(ServerPage(emptyList(), null)))
        for (bad in listOf("-1", "0", "10001", "999999999999999", "3.2", "")) assertNull(start.jump(bad, page))
        assertNull(start.jump("2", ServerPage(emptyList(), null)))
        assertNull(start.jump(Int.MAX_VALUE.toString(), ServerPage(emptyList(), null, total = Int.MAX_VALUE)))
        val search = next.search("Moon")
        assertSame(next, search.returnTo)
        assertNull(search.previous)
        assertEquals("Moon", search.term)
        val more = checkNotNull(search.next(page))
        assertEquals("Moon", more.term)
        assertSame(next, more.returnTo)
        assertSame(next, more.search("Sky").returnTo)
    }

    @Test fun serverCreditFilterMatchesOnlyItsOwnTypedIdentifiersAndRechecksOnTap() {
        val movie = MetaItem("tmdb:42", MediaType.MOVIE, "Shared name")
        val series = MetaItem("tmdb:42", MediaType.SERIES, "Shared name")
        val other = MetaItem("tmdb:44", MediaType.MOVIE, "Shared name")
        val imdb = MetaItem("tt123", MediaType.MOVIE, "Shared name")
        var current = true
        val first = ServerCreditChoice("Duplicate", setOf(ServerCreditId(movie.type, movie.id))) { current }
        val second = ServerCreditChoice("Duplicate", setOf(ServerCreditId(series.type, series.id),
            ServerCreditId(imdb.type, imdb.id))) { true }
        val titles = listOf(movie, series, other, imdb)
        assertSame(movie, first.filter(titles).single())
        assertEquals(listOf(series, imdb), second.filter(titles))
        assertTrue(first.accepts(movie))
        assertFalse(first.accepts(series))
        current = false
        assertTrue(first.filter(titles).isEmpty())
        assertFalse(first.accepts(movie))
        assertTrue(second.accepts(series))
    }

    @Test fun initialsJumpBetweenVisitedPagesWithoutCrossingSearchOrLibraryBoundaries() {
        val start = ServerBrowseCursor()
        val old = ServerPage(listOf(row("Été"), row("東京")), 24, total = 10_000)
        start.index(old)
        val late = checkNotNull(start.jump("9001", old))
        val page = ServerPage(listOf(row("Zeta"), row("3 Days")), 9024, total = 10_000)
        late.index(page)
        assertEquals(setOf("E", "東", "Z", "#"), late.initials.toSet())
        val jump = checkNotNull(late.jumpToInitial("東", page))
        assertEquals(0, jump.offset)
        assertSame(late, jump.previous)
        assertNull(late.jumpToInitial("Z", page))
        assertNull(late.jumpToInitial("A", page))
        assertTrue(late.search("Zeta").initials.isEmpty())
        assertTrue(ServerBrowseCursor().initials.isEmpty())
        jump.index(ServerPage(listOf(row("First")), 1, total = 2))
        assertEquals(listOf("F"), jump.initials)
        assertNull(jump.jumpToInitial("Z", old))
    }

    @Test fun earlierInitialsAndTypedCreditsSurviveTenThousandPagedTitles() {
        val scope = ServerCreditScope(Any(), Any(), Any(), 1L)
        val server = UUID.randomUUID()
        val index = ServerCreditIndex()
        var cursor = ServerBrowseCursor()
        val total = 10_000
        while (true) {
            val end = minOf(total, cursor.offset + ServerLibrary.PAGE_SIZE)
            val rows = (cursor.offset until end).map { rank ->
                val ids = setOf(ServerCreditId(MediaType.MOVIE, "tmdb:${rank + 1}"))
                row(if (rank == 0) "Été" else "Movie $rank", ServerBrowseFacts(ids = ids))
            }
            val page = ServerPage(rows, end.takeIf { it < total }, total = total)
            cursor.index(page)
            index.record(scope, server, "movie", cursor.offset, rows.flatMap { it.facts!!.ids }.toSet())
            cursor = cursor.next(page) ?: break
        }
        assertEquals(0, cursor.jumpToInitial("E", ServerPage(listOf(row("Movie 9999")), null, total = total))?.offset)
        assertEquals(total, index.known(scope, server).size)
    }

    @Test fun caseVariantProviderKeysMustAgreeEvenWhenOneValueIsMalformed() {
        val raw = JSONObject("""{"ProviderIds":{"TMDB":"42","Tmdb":42.7,"Imdb":"tt100"}}""")
        assertTrue(ServerBrowseFacts.jellyfin(raw, MediaType.MOVIE, "password").ids.isEmpty())
    }
}
