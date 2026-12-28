package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.hasHomeBadgeTargets
import com.vortx.android.ui.components.posterMenuFor
import com.vortx.android.ui.tv.tvIsContinueWatchingCatalog
import org.junit.Assert.*
import org.junit.Test

class HomeWatchIntegrationTest {
    private val local = Catalog(HomeRail.CONTINUE_CATALOG_ID, "Continue", listOf(
        MetaItem("one", MediaType.MOVIE, "One"), MetaItem("two", MediaType.SERIES, "Two")))
    private val options = HomeWatchOptions(split = true, recent = true)
    private val labels = HomeWatchLabels("Movies", "Series", "Other", "Recent")
    private val history = HomeWatchHistory(recent = listOf(MetaItem("three", MediaType.MOVIE, "Three")))

    @Test fun localSplitRetainsMenusRemoteCardsStayReadOnlyAndPrivateRowsDoNotEnrich() {
        val rows = options.project(listOf(local), history, labels).rows
        assertEquals(listOf(PosterCardMenu.CONTINUE_WATCHING, PosterCardMenu.CONTINUE_WATCHING, PosterCardMenu.NONE),
            rows.map(::posterMenuFor))
        assertEquals(listOf(true, true, false), rows.map(::tvIsContinueWatchingCatalog))
        assertEquals(rows.take(2), continueWatchingHeroCatalogs(rows))
        val remote = options.project(listOf(local.copy(readOnly = true)), history, labels).rows
        assertTrue(remote.all { posterMenuFor(it) == PosterCardMenu.NONE })
        assertTrue(continueWatchingHeroCatalogs(remote).isEmpty())
    }

    @Test fun enablingOnlyLocalHistoryCannotStartAnExternalBadgeLookup() {
        val historyOnly = options.project(emptyList(), history, labels).rows
        assertEquals(HOME_RECENT_ID, historyOnly.single().id)
        assertFalse(hasHomeBadgeTargets(historyOnly))
        assertFalse(hasHomeBadgeTargets(emptyList()))
        assertTrue(hasHomeBadgeTargets(historyOnly + local.copy(id = "addon|movie|popular")))
    }

    @Test fun splitAndRecentRemainRailsInThePosterWall() {
        val rows = options.project(listOf(local), history, labels).rows
        assertEquals(3, rows.size)
        rows.forEach { assertEquals(HomeCatalogPresentation.RAIL, HomeCatalogLayoutPolicy.presentation(it, HomeCatalogLayout.WALL)) }
    }
}
