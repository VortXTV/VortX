package com.vortx.android.player

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.components.EpisodeFinderIndex
import com.vortx.android.ui.components.EpisodeOrder
import org.junit.Assert.*
import org.junit.Test

class PlayerEpisodeNavigationTest {
    private val rows = (1..1200).map {
        Episode("row-$it", "Secret $it", 2, it, overview = "An unexpected twist")
    }
    private val current = Episode("pilot", "Pilot", 1, 1)
    private val show = MetaDetail("series", MediaType.SERIES, "Fixture", videos = listOf(current) + rows)
    private val index = PlayerBrowseIndex.build(show, current.id, null, null)

    @Test fun failurePickerKeepsRetryAndOnlyAnExplicitJumpMovesPastIt() {
        val choices = rows.mapIndexed { i, row -> PlayerEpisodeChoice(row, selected = i == 51) }
        assertEquals(1, episodeMenuFocusIndex(choices, null, headers = 3, firstHeader = 1))
        assertEquals(1, episodeMenuFocusIndex(choices, "missing", headers = 3, firstHeader = 1))
        assertEquals(1103, episodeMenuFocusIndex(choices, "row-1101", headers = 3, firstHeader = 1))
        assertEquals(54, episodeMenuFocusIndex(choices, "row-52", headers = 3, firstHeader = 1))
        assertEquals(-1, episodeMenuFocusIndex(listOf(choices[51]), null, headers = 1, firstHeader = -1))
    }

    @Test fun playerSearchNeverChangesNextOrIncludesUnadmittedRows() {
        val view = index.navigation(2, setOf("row-7"), true)
        val finder = EpisodeFinderIndex(view)
        assertSame(rows[1100], finder.find("#1101").single())
        assertSame(rows[1100], finder.ranges.last().target)
        assertEquals(listOf(rows[6]), finder.find("unexpected"))
        assertTrue(finder.find("secret 8").isEmpty())
        assertSame(current, finder.find("S1E1").single())
        assertEquals(current.id, index.current)
        assertSame(rows.first(), index.episodes[index.anchor])
        val duplicate = PlayerBrowseIndex.build(show.copy(videos = show.videos + rows[8]), current.id, null, null)
        assertTrue(EpisodeFinderIndex(duplicate.navigation(2, emptySet(), false)).find("#9").isEmpty())
    }

    @Test fun sortingReprojectsTheOriginalNextAnchorAndLeavesOtherSeasonsAlone() {
        val secondary = index.navigation(2, setOf("row-1"), true)
        val projected = index.presented(secondary, EpisodeOrder.UNWATCHED)
        assertSame(current, projected.episodes.first())
        assertSame(rows[1], projected.episodes[1])
        assertSame(rows[0], projected.episodes[projected.anchor])
        assertSame(rows[0], index.episodes[index.anchor])
        assertEquals("row-1", PlayerBrowseRows(projected, emptyList(), emptyList()).initial()?.id)
        assertEquals(projected.anchor, projected.seasonStart(2))
        assertEquals(0, projected.seasonStart(1))
        assertEquals(current.id, projected.current)
    }

    @Test fun remoteStartsAtNextAndCanReachFinderWithoutChangingUpOrSeasonSelection() {
        val layout = PlayerBrowseRows(index, emptyList(), emptyList(), includeFinder = true)
        val next = requireNotNull(layout.initial())
        assertEquals("row-1", next.id)
        assertNull(layout.move(next, 0, -1, next.id))
        val season = layout.move(next, 0, 1, next.id)
        assertEquals(BrowseFocus(BrowseRow.SEASONS, "2"), season)
        val finder = layout.move(season, 0, 1, next.id)
        assertEquals("FINDER", finder?.row?.name)
        assertTrue(index.concealed(next.id, emptySet(), true, finder))
        assertEquals(season, layout.move(finder, 0, -1, next.id))
        val solo = PlayerBrowseIndex(rows, rows[500].id, 501)
        val single = PlayerBrowseRows(solo, emptyList(), emptyList(), includeFinder = true)
        assertEquals("FINDER", single.move(single.initial(), 0, 1, null)?.row?.name)
        assertEquals("row-502", single.initial()?.id)
    }
}
