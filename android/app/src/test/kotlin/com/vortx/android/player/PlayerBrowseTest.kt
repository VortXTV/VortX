package com.vortx.android.player

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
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
