package com.vortx.android.player

import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.collection
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.playlists.SavedMovieList
import com.vortx.android.playlists.SavedPlaylistHandle
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class PlayerBrowseTest {
    private val episodes = listOf(1 to 1, 1 to 2, 2 to 1, 2 to 2, 3 to 1).map { (s, e) ->
        Episode("$s:$e", "Secret", s, e, overview = "One two three four five six", thumbnail = "still")
    }
    private val show = MetaDetail("tt123456", MediaType.SERIES, "Show", videos = episodes.reversed())
    private val index = PlayerBrowseIndex.build(show, "1:2", null, "1:1")
    private val movies = (1..40).map { MetaItem("tmdb:$it", MediaType.MOVIE, "Movie $it") }
    private val rows = PlayerBrowseRows(index, emptyList(), movies)

    @Test fun episodeMenuKeepsTheRetryRouteEvenWhenTheOldPlayerIsHealthy() {
        assertEquals(ControlSheet.BROWSE, episodeControlSheet(true, false, null))
        assertEquals(ControlSheet.EPISODES, episodeControlSheet(true, true, null))
        assertEquals(ControlSheet.EPISODES, episodeControlSheet(true, false, episodes.last()))
        assertEquals(ControlSheet.EPISODES, episodeControlSheet(false, false, null))
    }

    @Test fun focusRevealsOnlyOnePreviewAndScrollDoesNotReveal() {
        val watched = setOf("1:1")
        val next = rows.initial()!!
        assertEquals("2:1", next.id)
        assertTrue(index.concealed(next.id, watched, true, null))
        assertFalse(index.concealed(next.id, watched, true, next))
        val right = rows.move(next, 1, 0, next.id)!!
        assertTrue(index.concealed(next.id, watched, true, right))
        assertFalse(index.concealed(right.id, watched, true, right))
        assertTrue(index.concealed(right.id, watched, true, null))
        assertFalse(index.concealed(next.id, watched, false, null))
        assertFalse(index.concealed("1:1", watched, true, null))
        assertFalse(index.concealed("1:2", watched, true, null))
        assertEquals("1:2", rows.move(next, -1, 0, null)?.id)
    }

    @Test fun downThroughSeasonsAndBackToControls() {
        val start = rows.initial()!!
        assertEquals(listOf(BrowseRow.EPISODES, BrowseRow.SEASONS, BrowseRow.RELATED), rows.rows)
        val season = rows.move(start, 0, 1, start.id)!!
        assertEquals(BrowseFocus(BrowseRow.SEASONS, "2"), season)
        assertEquals(start, rows.move(season, 0, -1, start.id))
        assertEquals(BrowseRow.RELATED, rows.move(season, 0, 1, start.id)?.row)
        assertEquals(0, index.seasonStart(1))
        assertEquals(2, index.seasonStart(2))
        assertEquals(4, index.seasonStart(3))
        assertNull(rows.move(start, 0, -1, start.id))
    }

    @Test fun hidingRelatedRetainsRemoteNavigationAndCannotReassignAnEpisodeOrCollection() {
        val first = BrowseFocus(BrowseRow.RELATED, movies.first().id)
        val last = BrowseFocus(BrowseRow.RELATED, movies.last().id)
        assertEquals(BrowseFocus(BrowseRow.RELATED, movies[1].id), rows.afterHidingRelated(first))
        assertEquals(BrowseFocus(BrowseRow.RELATED, movies[movies.lastIndex - 1].id), rows.afterHidingRelated(last))
        val show = PlayerBrowseRows(index, emptyList(), movies.take(1))
        assertNull(show.afterHidingRelated(first))
        assertNull(show.afterHidingRelated(show.initial()!!))
        val film = PlayerBrowseRows(PlayerBrowseIndex(emptyList(), null, 0), movies.takeLast(3), movies.take(1))
        assertNull(film.afterHidingRelated(first))
        assertNull(film.afterHidingRelated(film.initial()!!))
    }

    @Test fun refreshDoesNotChangeAnExplicitSelection() {
        val older = PlayerBrowseIndex.build(show.copy(videos = episodes.take(2)), "1:2", null, null)
        val first = PlayerBrowseRows(older, emptyList(), emptyList())
        assertEquals(listOf(BrowseRow.EPISODES), first.rows)
        val focus = first.move(first.initial(), -1, 0, null)!!
        assertTrue(rows.contains(focus))
        assertEquals("1:1", index.byId[focus.id]?.id)
        val dup = show.copy(videos = show.videos + episodes.first())
        assertFalse(PlayerBrowseRows(PlayerBrowseIndex.build(dup, "1:2", null, null), emptyList(), movies).contains(focus))
    }

    @Test fun missingIdsFutureAndAmbiguousEpisodesCannotBecomeNext() {
        val future = show.copy(videos = episodes.take(2) + episodes[2].copy(released = "2030-01-01"))
        val current = MediaRef(isSeries = true, season = 1, episode = 2)
        assertEquals(1, PlayerBrowseIndex.build(future, "old:2", current, null, 10L).anchor)
        val dup = show.copy(videos = episodes + episodes[2])
        assertEquals(1, PlayerBrowseIndex.build(dup, "1:2", null, null).anchor)
        assertEquals(4, PlayerBrowseIndex.build(show, "3:1", null, null).anchor)
    }

    @Test fun movieCollectionIsUsableWhileOneRecommendationProviderIsPending() = runBlocking {
        val collection = CollectionClient.MovieCollection(1, "Franchise", movies.take(2), movies.first().id)
        val pending = CompletableDeferred<List<MetaItem>>()
        val updates = mutableListOf<PlayerBrowseTitles>()
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            publishPlayerBrowseTitles(collection, setOf(movies[2].id), { true }, { updates += it }) {
                listOf(movies[1], movies[3]) + pending.await()
            }
        }
        val early = updates.toList()
        pending.complete(listOf(movies[2], movies[4], movies[3]))
        job.join()

        val ids = setOf(movies[2].id)
        assertEquals(listOf(PlayerBrowseTitles(collection, resolvedIds = ids)), early)
        assertEquals(early + PlayerBrowseTitles(collection, movies.slice(3..4), false, ids), updates)
        val film = PlayerBrowseIndex(emptyList(), null, 0)
        val first = PlayerBrowseRows(film, early.single().collection!!.parts, emptyList())
        val focus = first.move(first.initial(), 1, 0, null)!!
        val loaded = PlayerBrowseRows(film, updates.last().collection!!.parts, updates.last().related)
        assertEquals(BrowseFocus(BrowseRow.COLLECTION, movies[1].id), focus)
        assertTrue(loaded.contains(focus))
        assertEquals(BrowseRow.RELATED, loaded.move(focus, 0, 1, null)?.row)
    }

    @Test fun changedOwnerAndCancelledSearchCannotPublishLateRows() = runBlocking {
        val collection = CollectionClient.MovieCollection(1, "Franchise", movies.take(2), movies.first().id)
        val updates = mutableListOf<PlayerBrowseTitles>()
        var current = true
        publishPlayerBrowseTitles(collection, emptySet(), { current }, { updates += it }) {
            current = false
            movies
        }
        publishPlayerBrowseTitles(collection, emptySet(), { current }, { updates += it }) { movies }
        assertEquals(listOf(PlayerBrowseTitles(collection)), updates)

        updates.clear()
        val job = launch {
            publishPlayerBrowseTitles(null, emptySet(), { true }, { updates += it }) {
                cancel()
                movies
            }
        }
        job.join()
        assertTrue(job.isCancelled)
        assertTrue(updates.isEmpty())
    }

    @Test fun unnamedCollectionHasAHeadingAndNamedCollectionKeepsItsTitle() {
        val collection = CollectionClient.MovieCollection(1, "Two movies", movies.take(2), movies.first().id)
        assertEquals("Two movies", PlayerBrowseTitles(collection).collectionHeading)
        for (blank in listOf("", "   ")) {
            assertEquals(CollectionClient.collectionRowTitle(""), PlayerBrowseTitles(collection.copy(name = blank)).collectionHeading)
        }
    }

    @Test fun knownMovieAliasesAreAvailableBeforeRelatedResultsAndAfterwards() = runBlocking {
        val imdb = movies.first().copy(id = "tt123456")
        val group = CollectionClient.MovieCollection(1, "First films", movies.take(2), movies.first().id)
        val list = SavedMovieList(SavedPlaylistHandle("first", Any()), "Custom",
            listOf(imdb, movies[0], movies[4]))
        val other = SavedMovieList(SavedPlaylistHandle("second", Any()), "Other", movies.take(2))
        val updates = mutableListOf<PlayerBrowseTitles>()
        publishPlayerBrowseTitles(group, setOf(imdb.id), { true }, { updates += it }) { movies }
        assertEquals(2, updates.size)
        for (update in updates) {
            val aliases = update.playingAliases(imdb.id, imdb.id)
            val result = requireNotNull(playerMovieOrder(listOf(list), aliases))
            assertEquals(imdb.id, result.second.currentPartId)
            assertEquals(listOf(imdb, movies[4]), result.second.parts)
            assertNull(playerMovieOrder(listOf(list, other), aliases))
            assertTrue(imdb.id in update.playingAliases(movies[0].id, movies[0].id))
        }
    }

    @Test fun uniqueSavedOrderKeepsItsNameExactIdsAndCurrentMovieThroughRelatedUpdates() {
        val alias = movies.first().copy(id = "tmdb:movie:1")
        val list = SavedMovieList(SavedPlaylistHandle("list", Any()), "Across franchises",
            listOf(movies[3], alias, movies[0], movies[2]))
        val (handle, collection) = requireNotNull(playerMovieOrder(listOf(list), setOf("tmdb:1")))
        assertSame(list.handle, handle)
        assertEquals(alias.id, collection.currentPartId)
        assertEquals(listOf(movies[3], alias, movies[2]), collection.parts)
        var current = true
        val order = PlayerSavedOrder(collection, { current }) { true }
        val fallback = PlayerBrowseTitles(CollectionClient.MovieCollection(1, "Franchise", movies.take(2)),
            listOf(movies[0], movies[2], movies[7]), false)
        val early = order.overlay(PlayerBrowseTitles(), null)
        val late = order.overlay(fallback, "existing")
        assertEquals(list.name, early.collectionHeading)
        assertEquals(list.name, late.collectionHeading)
        assertEquals(listOf(movies[7]), late.related)
        assertEquals("existing", late.collection!!.parts[1].poster)
        assertEquals(early.collection!!.parts.map { it.id }, late.collection!!.parts.map { it.id })
        current = false
        assertSame(fallback, order.overlay(fallback, null))
    }

    @Test fun noSavedOrderForAmbiguityDuplicatesOnlyOpaqueIdsOrOtherMovies() {
        fun list(vararg items: MetaItem) = SavedMovieList(SavedPlaylistHandle("list", Any()), "Order", items.toList())
        val playing = setOf("tmdb:1", "tt123456")
        val first = list(movies[0], movies[1])
        val second = list(movies[3], movies[1].copy(id = "tt123456"))
        assertNull(playerMovieOrder(listOf(first, second), playing))
        assertNull(playerMovieOrder(listOf(first), setOf("tmdb:99")))
        assertNull(playerMovieOrder(listOf(list(movies[0], movies[0].copy(id = "tt123456"))), playing))
        assertNull(playerMovieOrder(listOf(list(movies[0], movies[1].copy(id = "private:item"))), playing))
        assertNull(playerMovieOrder(listOf(list(movies[0], movies[1].copy(type = MediaType.SERIES))), playing))
        assertNull(playerMovieOrder(emptyList(), playing))
    }

    @Test fun guideProgressAndOrderAreLocalToTheRailAndDoNotRestartLookups() {
        val a = FilmWatchOrders.Film("tt0000123", 4, "First", 2021, 2)
        val b = FilmWatchOrders.Film("tt0000124", 5, "Second", 2022, 1)
        val guide = FilmWatchOrders.Match("Films", a, listOf(a, b))
        val movie = MetaDetail(a.imdb, MediaType.MOVIE, a.title, filmGuide = guide)
        val watched = guide.copy(completed = setOf(b.imdb))
        val baseline = movie.browseQuery(a.imdb)
        assertEquals(baseline, movie.copy(filmGuide = watched).browseQuery(a.imdb))
        assertNotEquals(baseline, movie.copy(genres = listOf("Drama")).browseQuery(a.imdb))
        assertNotEquals(baseline, movie.copy(filmGuide = null).browseQuery(a.imdb))
        assertNull(movie.browseQuery(b.imdb).guide)
        assertEquals(b.imdb, watched.collection(false).parts.first().id)
        assertTrue(watched.collection(false).parts.first().watched)
        assertFalse(guide.collection(false).parts.first().watched)
        assertEquals(b.imdb, watched.collection(true).parts.last().id)
        assertTrue(watched.collection(true).parts.last().watched)
        val next = watched.collection(true).parts.last()
        assertTrue(next.background!!.contains("/background/big/${b.imdb}/"))
        assertNotEquals(next.poster, next.background)
    }

    @Test fun aMovieStartsAtTheFollowingPartButCanMoveBackToEarlierFilms() {
        val film = PlayerBrowseIndex(emptyList(), null, 0)
        val rows = PlayerBrowseRows(film, movies, emptyList(), movies[13].id)
        val next = BrowseFocus(BrowseRow.COLLECTION, movies[14].id)
        assertEquals(next, rows.initial())
        assertEquals(BrowseFocus(BrowseRow.COLLECTION, movies[13].id), rows.move(next, -1, 0, null))
        assertEquals(movies.last().id, PlayerBrowseRows(film, movies, emptyList(), movies.last().id).initial()?.id)
        assertEquals(movies.first().id, PlayerBrowseRows(film, movies, emptyList(), null).initial()?.id)
    }

    @Test fun compactCaptionsAndRealCollections() {
        assertEquals("One two three four five…", PlayerBrowseText.teaser(" One \ntwo  three\tfour five six  "))
        assertEquals("One two three four five", PlayerBrowseText.teaser(" One two three four five \n "))
        assertEquals("", PlayerBrowseText.teaser(null))
        assertEquals(57, PlayerBrowseText.teaser("猫".repeat(60)).length)
        val film = PlayerBrowseIndex.build(show.copy(type = MediaType.MOVIE), null, null, null)
        assertEquals(listOf(BrowseRow.RELATED), PlayerBrowseRows(film, emptyList(), movies).rows)
        assertEquals(listOf(BrowseRow.COLLECTION, BrowseRow.RELATED), PlayerBrowseRows(film, movies, movies).rows)
        assertEquals(movies.drop(2).take(24), PlayerBrowseText.related(movies + movies, setOf("tmdb:1", "tmdb:2")))
        assertNull(PlayerBrowseText.catalog("opaque:123", MediaType.MOVIE))
        assertNull(PlayerBrowseText.catalog("tmdb:tv:123", MediaType.MOVIE))
        assertEquals("tmdb:123", PlayerBrowseText.catalog("tmdb:tv:123", MediaType.SERIES))
    }
}
