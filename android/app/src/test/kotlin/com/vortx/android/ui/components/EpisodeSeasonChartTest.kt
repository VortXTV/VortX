package com.vortx.android.ui.components

import com.vortx.android.model.Episode
import com.vortx.android.ratings.EpisodeScores
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class EpisodeSeasonChartTest {
    private val now = Instant.parse("2026-03-10T12:00:00Z").toEpochMilli()
    private val special = Episode("bonus", "Special", 0, 0)
    private val opener = Episode("opaque", "Opener", 1, 1)
    private val finale = Episode("end", "Hidden finale", 1, 40, "Twist", "art")
    private val later = Episode("second", "Future", 2, 1, released = "2027-03-10")
    private val rows = listOf(later, finale, special, opener)

    @Test fun allSeasonsIncludeOnlyListedNumbersAndUseWatchedIdsRegardlessOfOrderOrSearch() {
        val nav = EpisodeNavigation(rows, 1, watched = setOf("bonus", "end", "absent", "second"))
        assertEquals(listOf(finale, opener), nav.ordered(EpisodeOrder.DESCENDING))
        assertEquals(listOf(opener), EpisodeFinderIndex(nav).find("#1"))
        val chart = EpisodeSeasonChart(nav, "series", nowMs = now)
        assertEquals(listOf(0, 1, 2), chart.seasons.map { it.number })
        val (extras, first, upcoming) = chart.seasons
        assertSame(special, chart.target(extras.cells.single()))
        assertEquals(1, extras.watched)
        assertEquals(listOf(1, 40), first.cells.map { it.number })
        assertEquals(listOf(false, true), first.cells.map { it.watched })
        assertEquals(1, first.watched)
        assertEquals(2, first.total)
        assertEquals(0, upcoming.total)
        assertEquals(0, upcoming.watched)
        assertEquals(ChartStatus.UPCOMING, upcoming.cells.single().status)
        assertNull(chart.target(upcoming.cells.single()))
    }

    @Test fun scoresAreSeasonSpecificAndHiddenCellsDoNotRevealWhetherARatingExists() {
        val scores = mapOf(1 to EpisodeScores(8.3), 40 to EpisodeScores(tmdb = 94))
        val nav = EpisodeNavigation(rows, 1, true, watched = setOf("bonus", "opaque"), scores = scores)
        val known = mapOf(0 to mapOf(0 to EpisodeScores(trakt = 76)), 2 to scores, 5 to scores)
        val chart = EpisodeSeasonChart(nav, "series", known, now)
        val (extras, first, future) = chart.seasons
        assertEquals(7.6, extras.cells.single().score)
        assertEquals(8.3, first.cells.first().score)
        val hidden = first.cells.last()
        assertEquals(ChartStatus.HIDDEN, hidden.status)
        assertNull(hidden.score)
        assertSame(finale, chart.target(hidden))
        assertNull(future.cells.single().score)
        val missing = EpisodeSeasonChart(EpisodeNavigation(rows, 1, true), "series", nowMs = now)
        assertEquals(hidden.status, missing.seasons[1].cells.last().status)
        assertNull(missing.target(hidden))
        val revealed = EpisodeNavigation(rows, 1, true, revealed = setOf("end"), scores = scores)
        val visible = EpisodeSeasonChart(revealed, "series", nowMs = now).seasons[1].cells.last()
        assertEquals(9.4, visible.score)
        assertFalse(visible.watched)
    }

    @Test fun observedScoresSurviveOnlyTheMountedTitleVisitAndNeverCarryAnEarlierWatchOrReveal() {
        val viewer = Any()
        val path = Any()
        val seen = mutableMapOf<Int, Map<Int, EpisodeScores>>()
        val first = EpisodeVisit(viewer, path, "title", 1, seen)
        val one = EpisodeNavigation(rows, 1, true, watched = setOf("opaque"), revealed = setOf("end"),
            scores = mapOf(1 to EpisodeScores(8.3), 40 to EpisodeScores(8.7)))
        first.observeScores(one)
        val snapshot = first.scoreSnapshot()
        first.retire()
        val next = EpisodeVisit(viewer, path, "title", 0, seen)
        val extras = EpisodeNavigation(rows, 0, true, scores = mapOf(0 to EpisodeScores(7.6)))
        next.observeScores(extras)
        next.observeScores(EpisodeNavigation(rows, 1, scores = mapOf(1 to EpisodeScores(1.1))))
        first.observeScores(EpisodeNavigation(rows, 1, scores = mapOf(1 to EpisodeScores(1.2))))
        assertEquals(setOf(1), snapshot.keys)
        assertEquals(setOf(0, 1), next.scoreSnapshot().keys)
        val hidden = EpisodeSeasonChart(extras, next.title, next.scoreSnapshot(), now).seasons[1]
        assertEquals(0, hidden.watched)
        assertTrue(hidden.cells.all { it.status == ChartStatus.HIDDEN && it.score == null })
        val visible = EpisodeSeasonChart(EpisodeNavigation(rows, 0), next.title, next.scoreSnapshot(), now).seasons[1]
        assertEquals(listOf(8.3, 8.7), visible.cells.map { it.score })
        assertTrue(first.scoreSnapshot().isEmpty())
        assertTrue(EpisodeVisit(Any(), path, "title", 1).scoreSnapshot().isEmpty())
    }

    @Test fun missingBadAndOutOfSeasonScoresNeverBecomeRatings() {
        val samples = listOf(EpisodeScores(), EpisodeScores(Double.NaN), EpisodeScores(-1.0),
            EpisodeScores(Double.POSITIVE_INFINITY), EpisodeScores(tmdb = 0), EpisodeScores(trakt = 101))
        val episodes = samples.indices.map { opener.copy(id = "id-$it", episode = it + 1) }
        val nav = EpisodeNavigation(episodes + special, 1, scores = samples.mapIndexed { i, row -> i + 1 to row }.toMap())
        val chart = EpisodeSeasonChart(nav, "series", nowMs = now)
        assertTrue(chart.seasons.flatMap { it.cells }.all { it.status == ChartStatus.NO_SCORE && it.score == null })
        val other = EpisodeSeasonChart(EpisodeNavigation(listOf(opener, opener.copy(id = "other", season = 3)),
            1, scores = mapOf(1 to EpisodeScores(9.5))), "series", nowMs = now)
        assertNull(other.seasons.last().cells.single().score)
    }

    @Test fun malformedAmbiguousAndMissingIdentityCannotJumpScoreOrCount() {
        val unsafe = listOf(
            opener.copy(id = " "),
            opener.copy(id = "reused", episode = 2),
            opener.copy(id = "reused", season = 3, episode = 3),
            opener.copy(id = "twin", episode = 4),
            opener.copy(id = "other", episode = 4),
            opener.copy(id = "overlap", episode = 5),
            opener.copy(id = "overlap", hasExplicitSeason = false),
            opener.copy(id = "no episode", episode = 0, hasExplicitEpisode = false),
            opener.copy(id = "negative", season = -1),
            opener.copy(id = "bad", episode = -1),
        )
        val chart = EpisodeSeasonChart(EpisodeNavigation(unsafe, 1, watched = unsafe.map { it.id }.toSet(),
            scores = (0..5).associateWith { EpisodeScores(9.9) }), "series", nowMs = now)
        assertEquals(listOf(1, 3), chart.seasons.map { it.number })
        assertEquals(listOf(1, 2, 4, 5), chart.seasons.first().cells.map { it.number })
        assertTrue(chart.seasons.all { it.total == 0 && it.watched == 0 })
        chart.seasons.flatMap { it.cells }.forEach {
            assertEquals(ChartStatus.UNAVAILABLE, it.status)
            assertNull(it.score)
            assertNull(chart.target(it))
        }
        val unknown = EpisodeNavigation(listOf(opener.copy(hasExplicitSeason = false)), 0)
        assertTrue(EpisodeSeasonChart(unknown, "series", nowMs = now).seasons.isEmpty())
    }

    @Test fun titleIdsAndConflictingEpisodeTuplesCannotBorrowWatchOrScore() {
        val ids = listOf("tt1234567:1:1", "tt7654321:1:3", "tt1234567", "opaque", "tt1234567:1:6",
            "tt1234567:2:7", "tt1234567:1:2147483648")
        val episodes = ids.mapIndexed { i, id -> opener.copy(id = id, episode = i + 2) }
        val visit = EpisodeVisit(Any(), Any(), "tt1234567", 1)
        val nav = EpisodeNavigation(episodes, 1, true, watched = ids.toSet(),
            scores = (2..8).associateWith { EpisodeScores(8.2) })
        visit.observeScores(nav)
        val chart = EpisodeSeasonChart(nav, visit.title, visit.scoreSnapshot(), now)
        val season = chart.seasons.single()
        assertEquals(2, season.total)
        assertEquals(2, season.watched)
        assertEquals(episodes.slice(3..4), season.cells.mapNotNull(chart::target))
        season.cells.filterNot { it.number in 5..6 }.forEach {
            assertEquals(ChartStatus.UNAVAILABLE, it.status)
            assertFalse(it.watched)
            assertNull(it.score)
            assertNull(chart.target(it))
        }
    }

    @Test fun aColonBearingTitleKeepsExactSpecialsAndOpaqueProviderIdsOnly() {
        val parent = "tmdb:series:123"
        val ids = listOf("$parent:0:0", "provider:bonus", "tmdb:series:999:0:2", "$parent:1:3",
            "$parent:0:5", "provider:clip:part-a", parent)
        val episodes = ids.mapIndexed { i, id -> special.copy(id = id, episode = i) }
        val visit = EpisodeVisit(Any(), Any(), parent, 0)
        val nav = EpisodeNavigation(episodes, 0, true, watched = ids.toSet())
        val chart = EpisodeSeasonChart(nav, visit.title, visit.scoreSnapshot(), now)
        val row = chart.seasons.single()
        assertEquals(3, row.total)
        assertEquals(3, row.watched)
        assertEquals(episodes.slice(listOf(0, 1, 5)), row.cells.mapNotNull(chart::target))
    }

    @Test fun kitsuAbsoluteIdsAreExactSeasonOneEpisodesAndNumberedTuplesStillWork() {
        val parent = "kitsu:460"
        val rows = listOf(
            opener.copy(id = "$parent:5", episode = 5),
            opener.copy(id = "$parent:1:6", episode = 6),
            opener.copy(id = "$parent:8", episode = 7),
            opener.copy(id = "kitsu:461:9", episode = 9),
            opener.copy(id = "$parent:0", episode = 0),
            opener.copy(id = "$parent:4", season = 2, episode = 4),
            opener.copy(id = "$parent:2:5", season = 2, episode = 5),
        )
        val nav = EpisodeNavigation(rows, 1, true, watched = rows.map { it.id }.toSet(),
            scores = (0..9).associateWith { EpisodeScores(8.4) })
        val chart = EpisodeSeasonChart(nav, parent, nowMs = now)
        assertEquals(listOf(2, 1), chart.seasons.map { it.watched })
        assertEquals(rows.slice(listOf(0, 1, 6)), chart.seasons.flatMap { it.cells }.mapNotNull(chart::target))
        val first = chart.seasons.first()
        assertEquals(listOf(5, 6), first.cells.filter { it.score == 8.4 }.map { it.number })
        assertTrue(first.cells.filterNot { it.watched }.all { it.status == ChartStatus.UNAVAILABLE })
    }

    @Test fun dateOnlyAndOffsetTimestampsRespectTheBoundaryAndUndatedRowsRemainBrowsable() {
        val dates = listOf(null, "2026-03-10", "2026-03-10T14:00:00+02:00", "2026-03-10T12:00:01Z",
            "2026-03-11", "2026-02-30")
        val episodes = dates.mapIndexed { i, date -> opener.copy(id = "e-$i", episode = i, released = date) }
        val chart = EpisodeSeasonChart(EpisodeNavigation(episodes, 1), "series", nowMs = now)
        val season = chart.seasons.single()
        assertEquals(3, season.total)
        assertEquals(listOf(ChartStatus.NO_SCORE, ChartStatus.NO_SCORE, ChartStatus.NO_SCORE,
            ChartStatus.UPCOMING, ChartStatus.UPCOMING, ChartStatus.UNAVAILABLE), season.cells.map { it.status })
        assertEquals(episodes.take(3), season.cells.mapNotNull(chart::target))
    }

    @Test fun longSparseRowsPageByListedEpisodeAndJumpToExactOriginalEvenAtTheIntLimit() {
        val episodes = (1..1251).map { opener.copy(id = "p-$it", episode = it * 9) } +
            finale.copy(episode = Int.MAX_VALUE)
        val chart = EpisodeSeasonChart(EpisodeNavigation(episodes.reversed(), 1), "series", nowMs = now)
        val row = chart.seasons.single()
        assertTrue(row.pageCount > 1)
        assertTrue(row.page(0).size in 1..50)
        assertTrue(row.page(-1).isEmpty())
        assertTrue(row.page(Int.MAX_VALUE).isEmpty())
        assertEquals(episodes, (0 until row.pageCount).flatMap(row::page).map(chart::target))
        assertSame(episodes.last(), chart.target(row.page(row.pageCount - 1).last()))
    }
}
