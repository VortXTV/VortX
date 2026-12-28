package com.vortx.android.stats

import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class WatchHoursTest {
    @Test fun repeatedImportsAndAnEpisodeNumberAreNotElapsedTimeOrPlays() {
        val episode = WatchRecord("t", "series", "Coast", null, 604_800.0, 227,
            Instant.ofEpochSecond(42), "t:1:227", true)
        val rows = listOf(episode, episode, episode.copy(unitId = "t"), episode.copy(unitId = "t:1:228", marked = false))
        val summary = WatchStats.compute(rows, mapOf(("series" to "t") to listOf("Drama", "drama ", " ")), "", 8, 6)
        assertEquals(0.0, summary.totalWatchSeconds, 0.0)
        assertEquals(0, summary.topTitles.single().plays)
        assertEquals(1, summary.episodesCount)
        assertEquals(3, summary.recordCount)
        assertEquals(2, summary.markCount)
        assertNull(summary.longestBinge)
        val genre = summary.topGenres.single()
        assertEquals(0.0, genre.seconds, 0.0)
        assertEquals(1, genre.titles)
    }

    @Test fun aMoreRecentProgressRecordCannotResurrectAnOlderMarkOrAnInternalRow() {
        val mark = WatchRecord("t", "series", "Coast", null, 0.0, 0, Instant.ofEpochSecond(42), "t:11:3", true)
        val progress = mark.copy(marked = false, lastWatched = Instant.ofEpochSecond(43))
        for (rows in listOf(listOf(mark, progress), listOf(progress, mark))) {
            val summary = WatchStats.compute(rows + mark.copy(type = "tv") + mark.copy(id = "vortx:setup"),
                emptyMap(), "All", 8, 6)
            assertEquals(1, summary.recordCount)
            assertEquals(1, summary.titlesCount)
            assertEquals(progress.lastWatched, summary.topTitles.single().lastWatched)
            assertEquals(0, summary.markCount)
            assertEquals(0, summary.episodesCount)
        }
    }

    @Test fun theSameGenreOnDifferentTitlesHasOneRankAndOneVotePerTitle() {
        val one = WatchRecord("a", "movie", "Film", null, 3600.0, 1, Instant.EPOCH, "a", true)
        val two = one.copy(type = "series", id = "b", unitId = "b:5:11")
        val genres = mapOf(("movie" to "a") to listOf("Drama"), ("series" to "b") to listOf("DRAMA", "drama "))
        val summary = WatchStats.compute(listOf(one, two), genres, "", 8, 6)
        assertEquals(2, summary.genreCoverage)
        assertEquals(2, summary.topGenres.single().titles)
        assertEquals(0.0, summary.topGenres.single().seconds, 0.0)
    }

    @Test fun paddedCoordinatesAgreeOnlyWithinTheExactAcceptedSeries() {
        val record = WatchRecord("site:25", "series", "Coast", null, 0.0, 0,
            Instant.ofEpochSecond(1), "site:25:01:002", true)
        val unpadded = record.copy(unitId = "site:25:1:2")
        val absolute = record.copy(unitId = "site:25:002")
        val other = record.copy(unitId = "site:26:01:002")
        val rows = listOf(record, unpadded, absolute, absolute.copy(unitId = "site:25:2"),
            other, other.copy(unitId = "site:26:1:2"), record.copy(unitId = "site:25:01:+2"))
        val result = WatchStats.compute(rows, emptyMap(), "", 8, 6)
        assertEquals(5, result.recordCount)
        assertEquals(5, result.episodesCount)
        val progress = unpadded.copy(marked = false, lastWatched = Instant.ofEpochSecond(2))
        assertEquals(0, WatchStats.compute(listOf(record, progress), emptyMap(), "", 8, 6).markCount)
    }
}
