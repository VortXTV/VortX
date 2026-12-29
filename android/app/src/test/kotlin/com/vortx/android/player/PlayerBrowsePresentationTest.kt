package com.vortx.android.player

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.catalogueArtworkUrl
import com.vortx.android.catalog.tmdbCardBackdrop
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.ui.prefs.PosterStylePreferences
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PlayerBrowsePresentationTest {
    private val movies = (1..8).map {
        MetaItem("tmdb:$it", MediaType.MOVIE, "Movie $it", "https://images.example/poster-$it", background = "https://images.example/wide-$it")
    }
    private val empty = PlayerBrowseIndex(emptyList(), null, 0)
    private val group = CollectionClient.MovieCollection(1, "Films", movies.take(5), movies[2].id)
    private val rows = PlayerBrowseRows(empty, group.parts, movies.drop(5), group.currentPartId)

    @Test fun mirroredRowsMoveByScreenDirectionWithoutChangingVerticalNavigationOrIds() {
        val next = rows.initial()!!
        assertEquals(movies[4].id, rows.move(next, -1, 0, null, rtl = true)?.id)
        assertEquals(movies[2].id, rows.move(next, 1, 0, null, rtl = true)?.id)
        assertEquals(movies[4].id, rows.move(next, 1, 0, null)?.id)
        assertEquals(rows.move(next, 0, 1, null), rows.move(next, 0, 1, null, rtl = true))
        val last = next.copy(id = movies[4].id)
        assertEquals(last, rows.move(last, -1, 0, null, rtl = true))
    }

    @Test fun returningFromRelatedDefaultsToNextFilmInsteadOfJumpingBackToTheFirst() {
        val next = rows.initial()!!
        val related = rows.move(next, 0, 1, null)
        assertEquals(BrowseFocus(BrowseRow.COLLECTION, movies[3].id), next)
        assertEquals(next, rows.move(related, 0, -1, null))
    }

    @Test fun savedOrderUsesOnlyMatchedCatalogueArtworkAndKeepsTheOriginalIds() {
        val saved = movies.take(2).map { it.copy(id = it.id.replace(":", ":movie:"), poster = null, background = null) }
        val privateList = CollectionClient.MovieCollection(0, "Saved", saved, saved.first().id)
        val order = PlayerSavedOrder(privateList, { true }) { true }
        val overlay = order.overlay(PlayerBrowseTitles(group), null).collection!!
        assertEquals(saved.map { it.id }, overlay.parts.map { it.id })
        assertEquals(listOf("https://images.example/wide-1", "https://images.example/wide-2"), overlay.parts.map { it.background })
        assertEquals(listOf("https://images.example/poster-1", "https://images.example/poster-2"), overlay.parts.map { it.poster })
    }

    @Test fun focusSurvivesRowChangesButRemovedIdsCannotBecomeTargets() {
        val next = rows.initial()!!
        val last = BrowseFocus(BrowseRow.RELATED, movies.last().id)
        val remembered = mapOf(BrowseRow.COLLECTION to movies[1].id, BrowseRow.RELATED to last.id)
        assertEquals(last, rows.move(next, 0, 1, null, remembered))
        assertEquals(movies[1].id, rows.move(last, 0, -1, null, remembered)?.id)
        assertEquals(next, rows.move(last, 0, -1, null, mapOf(BrowseRow.COLLECTION to "removed")))
    }

    @Test fun restoredPosterStyleIsAppliedOnMountAndDuringTheVisitOnly() {
        val key = PosterStylePreferences.LANDSCAPE_KEY
        val preferences = LayoutMemoryPreferences(mapOf(key to true, PosterStylePreferences.WIDTH_KEY to "dense"))
        val updates = mutableListOf<PosterStylePreferences.State>()
        val stop = observeBrowseStyle(preferences) { updates += it }
        assertEquals(PosterStylePreferences.State(PosterStylePreferences.WidthPreset.DENSE, landscape = true), updates.single())
        preferences.edit().putBoolean("other", false).apply()
        preferences.edit().remove(key).apply()
        preferences.edit().putBoolean(key, true).apply()
        preferences.edit().putString(PosterStylePreferences.RADIUS_KEY, "pill").apply()
        preferences.edit().remove(PosterStylePreferences.WIDTH_KEY).apply()
        stop()
        preferences.edit().clear().apply()
        assertEquals(listOf(true, false, true, true, true), updates.map { it.landscape })
        assertEquals(PosterStylePreferences.State(radius = PosterStylePreferences.RadiusPreset.PILL, landscape = true), updates.last())
    }

    @Test fun televisionCardsMatchHomeAndHonourProfileCornersAndPosterWidth() {
        val defaults = PosterStylePreferences.State()
        val custom = defaults.copy(width = PosterStylePreferences.WidthPreset.LARGE, radius = PosterStylePreferences.RadiusPreset.CLASSIC)
        fun tv(row: BrowseRow, style: PosterStylePreferences.State) = BrowseCardLayout(1280.dp, tv = true, row, style, reduced = false)
        assertEquals(390.dp, tv(BrowseRow.EPISODES, defaults).width)
        for (row in listOf(BrowseRow.SEASONS, BrowseRow.COLLECTION, BrowseRow.RELATED)) {
            assertEquals(200.dp, tv(row, defaults).width)
            assertEquals(custom.width.tvWidth, tv(row, custom).width)
            assertEquals(390.dp, tv(row, custom.copy(landscape = true)).width)
            assertEquals(26.dp, tv(row, defaults).radius)
            assertEquals(10.dp, tv(row, custom).radius)
        }
    }

    @Test fun openingAnchorStillLeadsAtTheFinalCellAndFocusFitsBothEdges() {
        val style = PosterStylePreferences.State(landscape = true)
        for (tv in listOf(true, false)) for (width in listOf(216, 320, 390, 760, 1024, 1920)) {
            for (row in listOf(BrowseRow.EPISODES, BrowseRow.COLLECTION)) {
                val card = BrowseCardLayout(width.dp, tv, row, style, reduced = false)
                assertTrue(card.width > 0.dp)
                assertEquals(width.dp, card.leading + card.width + card.gutter + card.tail)
                assertTrue(card.gutter >= card.width * (card.focusScale - 1f) / 2)
                assertTrue(card.headroom >= card.lift + card.width * (9f / 16) * (card.focusScale - 1f) / 2)
                assertTrue(card.tail >= card.leading - card.gutter)
            }
        }
    }

    @Test fun touchLayoutFollowsTheDrawerWidthAndReducedMotionNeverMovesArt() {
        fun touch(viewport: Int, reduced: Boolean = false) =
            BrowseCardLayout(viewport.dp, false, BrowseRow.EPISODES, PosterStylePreferences.State(), reduced)
        assertEquals(167.dp, touch(390).width)
        assertEquals(192.dp, touch(744).width)
        assertEquals(264.dp, touch(1024).width)
        assertEquals(1.04f, touch(390).focusScale)
        assertEquals(3.dp, touch(390).lift)
        assertEquals(1f, touch(390, reduced = true).focusScale)
        assertEquals(0.dp, touch(390, reduced = true).lift)
    }

    @Test fun posterCaptionsRemainVisibleInShortRailsWithoutShrinkingOrdinaryWideCards() {
        val style = PosterStylePreferences.State()
        val tv = BrowseCardLayout(960.dp, true, BrowseRow.RELATED, style, false, 372.dp)
        val wide = BrowseCardLayout(960.dp, true, BrowseRow.EPISODES, style, false, 372.dp)
        val phone = BrowseCardLayout(760.dp, false, BrowseRow.RELATED, style, false, 236.dp)
        assertTrue("TV title below viewport", tv.headroom + tv.width * 1.5f + 24.dp + 38.dp + 10.dp <= 372.dp)
        assertEquals(390.dp, wide.width)
        val season = BrowseCardLayout(960.dp, true, BrowseRow.SEASONS, style, false, 372.dp)
        assertEquals(1, season.labelLines)
        assertEquals(2, tv.labelLines)
        assertTrue(season.width > tv.width)
        assertTrue(season.headroom + season.width * 1.5f + 24.dp + 19.dp + 10.dp <= 372.dp)
        assertTrue("Phone title below viewport", phone.headroom + phone.width * 1.5f + 24.dp + 34.dp + 6.dp <= 236.dp)
    }

    @Test fun glassUsesOneQuarterProfileTintAndRetainsTheOpaqueAccessibilityFallback() {
        val tint = Color(0xFF4D81BB)
        val surface = Color(0xFF121315)
        assertEquals(tint.copy(alpha = .25f), browsePanelColor(false, tint, surface))
        assertEquals(surface, browsePanelColor(true, tint, surface))
    }

    @Test fun incompleteCardsScrollOnlyTheClippedDistance() {
        assertEquals(0, browseScrollDelta(10, 110, 300))
        assertEquals(16, browseScrollDelta(206, 110, 300))
        assertEquals(-8, browseScrollDelta(-8, 110, 300))
        assertEquals(0, browseScrollDelta(0, 360, 300))
        // The next cell is not composed yet. Advance by one card, not an entire viewport.
        assertEquals(118, browseScrollDelta(198, 92, 276, neighbor = 104))
        assertEquals(-104, browseScrollDelta(0, 92, 276, neighbor = -104))
    }

    @Test fun catalogueResponsesKeepLandscapeAndPortraitArtSeparate() {
        val json = JSONObject().put("poster_path", "/poster.jpg").put("backdrop_path", "/wide.jpg")
        assertTrue(json.tmdbCardBackdrop()!!.endsWith("/w780/wide.jpg"))
        assertNull(json.put("backdrop_path", JSONObject.NULL).tmdbCardBackdrop())
        assertNull(json.put("backdrop_path", " ").tmdbCardBackdrop())
        assertNull(json.put("backdrop_path", "/../poster.jpg").tmdbCardBackdrop())
        assertNull(json.put("backdrop_path", "/wide.jpg?query=1").tmdbCardBackdrop())
        assertNull(json.put("background", "file:///poster.png").optString("background").catalogueArtworkUrl())
        assertNull(json.put("background", "https:///no-host").optString("background").catalogueArtworkUrl())
        assertEquals("https://images.example/scene", json.put("background", "https://images.example/scene").optString("background").catalogueArtworkUrl())
        val detail = MetaDetail("playing", MediaType.MOVIE, "Film", "original", background = "current")
        for (row in listOf(BrowseRow.COLLECTION, BrowseRow.RELATED)) {
            val movie = movies.first()
            val cell = BrowseFocus(row, movie.id)
            fun art(wide: Boolean, card: MetaItem = movie) =
                empty.artwork(cell, detail, card, null, wide, protect = true, hidden = false)
            assertTrue(art(true).wide)
            assertFalse(art(false).wide)
            assertEquals(listOf("https://images.example/wide-1"), art(true).backdrops)
            assertEquals(listOf("https://images.example/poster-1"), art(true).posters)
            val fallback = art(true, movie.copy(background = " "))
            assertTrue(fallback.wide)
            assertTrue(fallback.backdrops.isEmpty())
            assertEquals(listOf("https://images.example/poster-1"), fallback.posters)
            assertTrue(art(true, movie.copy(background = "file:///private/scene")).backdrops.isEmpty())
        }
    }

    @Test fun seasonArtUsesOnlySafeStillsAndConcealedEpisodesNeverOfferTheirThumbnail() {
        val episodes = (1..3).map { Episode("id-$it", "Hidden", 2, it, thumbnail = "https://images.example/still-$it") }
        val detail = MetaDetail("show", MediaType.SERIES, "Series", "https://images.example/show-poster", background = "https://images.example/series-wide",
            videos = episodes, watchedVideoIds = setOf("id-2"))
        val index = PlayerBrowseIndex(episodes, "id-3", 0)
        val season = BrowseFocus(BrowseRow.SEASONS, "2")
        val episode = BrowseFocus(BrowseRow.EPISODES, "id-1")
        fun art(cell: BrowseFocus, wide: Boolean, hidden: Boolean = false, protect: Boolean = true) =
            index.artwork(cell, detail, null, "https://images.example/season-poster", wide, protect, hidden)
        assertEquals(listOf("https://images.example/still-2", "https://images.example/series-wide"), art(season, true).backdrops)
        assertEquals(listOf("https://images.example/season-poster", "https://images.example/show-poster"), art(season, false).posters)
        assertFalse(art(season, false).wide)
        assertEquals("https://images.example/still-1", art(season, true, protect = false).backdrops.first())
        assertTrue(art(episode, false).wide)
        assertEquals("https://images.example/still-1", art(episode, false).backdrops.first())
        assertTrue(art(episode, true, hidden = true).backdrops.isEmpty())
        assertEquals(listOf("https://images.example/show-poster"), art(episode, true, hidden = true).posters)
        val noneWatched = index.copy(current = null).artwork(season, detail.copy(watchedVideoIds = emptySet()),
            null, "https://images.example/season-poster", true, protect = true, hidden = false)
        assertEquals(listOf("https://images.example/series-wide"), noneWatched.backdrops)
        val unavailable = listOf(episodes[0].copy(released = "2999-01-01"), episodes[1].copy(released = "invalid"))
        val unreleased = PlayerBrowseIndex(unavailable, null, 0).artwork(season, detail, null, null,
            true, protect = false, hidden = false)
        assertEquals(listOf("https://images.example/series-wide"), unreleased.backdrops)
    }

    @Test fun remoteReleaseNeverOpensAnItemAfterAHoldCancellationOrRetarget() {
        val title = movies.first()
        val press = BrowsePress(title, 23, 100L)
        assertEquals(BrowseActivation.OPEN, press.release(title, 23, 160L, 500L, cancelled = false))
        assertEquals(BrowseActivation.OPTIONS, press.release(title, 23, 600L, 500L, cancelled = false))
        assertNull(press.release(title, 23, 150L, 500L, cancelled = true))
        assertNull(press.release(movies[1], 23, 150L, 500L, cancelled = false))
        assertNull(press.release(title.copy(), 23, 150L, 500L, cancelled = false))
        assertNull(press.release(title, 66, 150L, 500L, cancelled = false))
    }
}
