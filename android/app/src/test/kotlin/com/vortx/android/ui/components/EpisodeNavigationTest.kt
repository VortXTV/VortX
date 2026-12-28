package com.vortx.android.ui.components

import com.vortx.android.model.Episode
import com.vortx.android.ratings.EpisodeScores
import org.junit.Assert.*
import org.junit.Test

class EpisodeNavigationTest {
    private val special = Episode("provider:bonus", "Bonus", 0, 0)
    private val match = Episode("provider:014x", "Éléphant", 2, 14, overview = "A naïve visitor")
    private val others = listOf(
        Episode("part", "A different day", 2, 114),
        Episode("same number", "One", 1, 14),
        Episode("clip", "Déjà vu", 2, 4, overview = "Café 14"),
        Episode("future", "New season", 2, 141, released = "2999-01-01"),
    )
    private val all = others + match + special
    private val navigation = EpisodeNavigation(all, 2)
    private val search = EpisodeFinderIndex(navigation)

    @Test fun exactEpisodeThenPartialNumbersAndTextStayInTheChosenSeason() {
        assertSame(match, search.find("14").first())
        assertEquals(listOf("provider:014x", "clip", "part", "future"), search.find("14").map { it.id })
        assertEquals(listOf(match), search.find("#014"))
        assertEquals(listOf(match), search.find("  ELEPHANT "))
        assertEquals(listOf(match), search.find("NaïVe VIS"))
        assertEquals(listOf(others[2]), search.find("deja"))
        assertTrue(search.find("bonus").isEmpty())
        assertTrue(search.find("missing").isEmpty())
        assertEquals(navigation.natural, search.find("   "))
    }

    @Test fun addressesUseExistingCoordinatesAndOriginalProviderIdentityOnly() {
        val fromFirst = EpisodeFinderIndex(EpisodeNavigation(all, 1))
        for (q in listOf("S2E14", "s02e014", "2x14", " 2 X 014 ")) {
            assertSame(q, match, fromFirst.find(q).single())
        }
        assertSame(special, fromFirst.find("S00E00").single())
        for (q in listOf("S99E1", "S2E99", "S2147483648E0", "#9999999999999")) {
            assertTrue(q, fromFirst.find(q).isEmpty())
        }
        val ambiguous = listOf(match, match.copy(season = 1), match.copy(id = " "),
            special.copy(hasExplicitSeason = false), special.copy(id = "no number", hasExplicitEpisode = false))
        val guarded = EpisodeFinderIndex(EpisodeNavigation(ambiguous, 2))
        assertTrue(guarded.find("S2E14").isEmpty())
        assertTrue(guarded.find("S0E0").isEmpty())
    }

    @Test fun obscureTextAndScoresCannotBeProbedThroughResultsOrOrder() {
        val scores = mapOf(14 to EpisodeScores(9.9))
        val hidden = EpisodeNavigation(all, 2, true, setOf("clip"), scores = scores)
        val finder = EpisodeFinderIndex(hidden)
        assertFalse(hidden.canRate)
        assertFalse(hidden.visible(match))
        assertNull(hidden.score(match))
        assertEquals(hidden.natural, hidden.ordered(EpisodeOrder.RATING))
        assertTrue(finder.find("eleph").isEmpty())
        assertTrue(finder.find("naive").isEmpty())
        assertEquals(listOf(others[2]), finder.find("cafe"))
        assertSame(match, finder.find("S2E14").single())
        val revealed = EpisodeNavigation(all, 2, true, emptySet(), setOf(match.id), scores)
        assertTrue(revealed.canRate)
        assertEquals(listOf(match), EpisodeFinderIndex(revealed).find("naive"))
        assertTrue(EpisodeFinderIndex(revealed).find("cafe").isEmpty())
    }

    @Test fun orderIsPresentationOnlyAndMissingScoresSortLastWithStableTies() {
        val before = all.toList()
        val scores = mapOf(
            4 to EpisodeScores(imdb = 8.0),
            14 to EpisodeScores(tmdb = 91),
            114 to EpisodeScores(trakt = 80),
            141 to EpisodeScores(imdb = Double.NaN),
        )
        val view = EpisodeNavigation(all, 2, scores = scores)
        assertTrue(view.canRate)
        assertEquals(listOf(141, 114, 14, 4), view.ordered(EpisodeOrder.DESCENDING).map { it.episode })
        assertEquals(listOf(14, 4, 114, 141), view.ordered(EpisodeOrder.RATING).map { it.episode })
        assertEquals(listOf(4, 14, 114, 141), view.ordered(EpisodeOrder.ASCENDING).map { it.episode })
        assertNull(view.score(others[1]))
        assertNull(view.score(others.last()))
        assertEquals(before, all)
        assertSame(match, view.ordered(EpisodeOrder.RATING).first())
        assertFalse(EpisodeNavigation(all, 2, scores = mapOf(4 to EpisodeScores(11.0))).canRate)
    }

    @Test fun watchedAndDateSortUseExactIdsActualInstantsAndStableUndatedTies() {
        val days = listOf(null, "2024-01-03", "2024-01-02T01:00:00+02:00", "bad", "2024-01-03T00:00:00Z")
        val rows = days.mapIndexed { index, date -> Episode("v$index", "T", 1, index + 1, released = date) }
        val view = EpisodeNavigation(rows.reversed(), 1, true, setOf("v0", "v3", "another-season"))
        fun order(type: EpisodeOrder) = view.ordered(type).map { it.episode }
        assertEquals(listOf(2, 3, 5, 1, 4), order(EpisodeOrder.UNWATCHED))
        assertEquals(listOf(3, 2, 5, 1, 4), order(EpisodeOrder.OLDEST))
        assertEquals(listOf(2, 5, 3, 1, 4), order(EpisodeOrder.NEWEST))
        assertEquals(rows, view.natural)
        assertEquals(rows.reversed(), view.all)
    }

    @Test fun finderKeepsNumberPriorityAndRangesEvenWhenTheSeasonIsSorted() {
        val rows = (1..150).map { Episode("id-$it", "Secret", 1, it) }
        val nav = EpisodeNavigation(rows, 1, true, setOf("id-1", "id-4"))
        val finder = EpisodeFinderIndex(nav, EpisodeOrder.DESCENDING)
        assertSame(rows.last(), finder.find("").first())
        assertSame(rows.first(), finder.ranges.first().target)
        assertSame(rows[3], finder.find("4").first())
        assertSame(rows[148], finder.find("4")[1])
        assertEquals(listOf(rows[3], rows[0]), finder.find("secret"))
        assertSame(rows[1], EpisodeFinderIndex(nav, EpisodeOrder.UNWATCHED).find("").first())
    }

    @Test fun reorderingFollowsTheLastDeliberateTargetThenTheResumeEpisodeThenTheFirstAvailableRow() {
        val reversed = navigation.ordered(EpisodeOrder.DESCENDING)
        assertEquals(match.id, episodeOrderTarget(reversed, match.id, "part"))
        assertEquals("part", episodeOrderTarget(reversed, "restricted", "part"))
        assertEquals("future", episodeOrderTarget(reversed, "restricted", "previous-season"))
        assertNull(episodeOrderTarget(emptyList(), match.id, "part"))
    }

    @Test fun thousandEpisodeRangesSkipHolesAndNeverInventACard() {
        val videos = (1..1234).filterNot { it == 101 || it in 201..300 }.map {
            Episode("original-$it", "Title", 3, it)
        }.reversed()
        val finder = EpisodeFinderIndex(EpisodeNavigation(videos, 3))
        assertEquals(12, finder.ranges.size)
        val second = finder.ranges[1]
        assertEquals(101, second.first)
        assertEquals(200, second.last)
        assertEquals(102, second.target.episode)
        assertEquals(301, finder.ranges[2].first)
        val last = finder.ranges.last()
        assertEquals(1201, last.first)
        assertEquals(1234, last.last)
        assertSame(videos.first { it.episode == 1201 }, last.target)
        assertSame(videos.first(), finder.find("#1234").single())
        assertTrue(search.ranges.isEmpty())
    }

    @Test fun callbacksRetireOnDismissOrAChangeOfViewerPathTitleOrSeason() {
        val viewer = Any()
        val path = Any()
        val visit = EpisodeVisit(viewer, path, "A", 2)
        assertTrue(visit.current(viewer, path, "A", 2))
        assertFalse(visit.current(Any(), path, "A", 2))
        assertFalse(visit.current(viewer, Any(), "A", 2))
        assertFalse(visit.current(viewer, path, "B", 2))
        assertFalse(visit.current(viewer, path, "A", 1))
        visit.retire()
        assertFalse(visit.current(viewer, path, "A", 2))
    }
}
