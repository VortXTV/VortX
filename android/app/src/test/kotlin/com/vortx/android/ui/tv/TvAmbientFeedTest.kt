package com.vortx.android.ui.tv

import com.vortx.android.ambient.AmbientSlide
import com.vortx.android.home.HomeRail
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import java.time.Instant
import java.time.ZoneId
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android TV ambient screen builds its rotation from what Home already loaded for the profile. These pin which
 * rows it reads, that an episode still never reaches the screen, and what a Select press can resume.
 */
class TvAmbientFeedTest {
    private val zone = ZoneId.of("Europe/London")
    private val now = Instant.parse("2026-12-13T18:30:00Z")

    private val local = MetaItem(
        id = "tt100", type = MediaType.SERIES, name = "Local Show", background = "https://art/local.jpg",
        resumeSeconds = 1234.0, preferredEpisode = PreferredEpisode(2, 5, "tt100:2:5"),
    )
    private val upNext = MetaItem(
        id = "tt101", type = MediaType.SERIES, name = "Up Next Show", poster = "https://art/upnext.jpg",
        resumeSeconds = 10.0, preferredEpisode = PreferredEpisode(1, 3, "tt101:1:3", upNext = true),
    )
    private val film = MetaItem(id = "tt102", type = MediaType.MOVIE, name = "A Film", poster = "https://art/film.jpg", resumeSeconds = 600.0)
    private val remote = MetaItem(id = "tt200", type = MediaType.SERIES, name = "Remote Only", poster = "https://art/remote.jpg")
    private val airingToday = MetaItem(
        id = "tt300", type = MediaType.SERIES, name = "Tonight Show", poster = "https://still/episode.jpg", caption = "S4E2 · Dec 13",
    )
    private val airingLater = MetaItem(
        id = "tt301", type = MediaType.SERIES, name = "Later Show", poster = "https://still/later.jpg", caption = "S1E1 · Dec 14",
    )
    private val libraryCopyOfTonight = MetaItem(id = "tt300", type = MediaType.SERIES, name = "Tonight Show", background = "https://art/tonight.jpg")
    private val pick = MetaItem(id = "tt400", type = MediaType.MOVIE, name = "Picked Film", poster = "https://art/pick.jpg")
    private val saved = MetaItem(id = "tt500", type = MediaType.SERIES, name = "Saved Show", poster = "https://art/saved.jpg")

    private val rows = listOf(
        Catalog(id = HomeRail.CONTINUE_CATALOG_ID, title = "Continue Watching", items = listOf(local, upNext, film)),
        Catalog(id = HomeRail.TRAKT_CONTINUE_WATCHING.catalogId, title = "Trakt", items = listOf(remote), readOnly = true),
        Catalog(id = HomeRail.UPCOMING_EPISODES.catalogId, title = "Upcoming", items = listOf(airingToday, airingLater)),
        Catalog(id = "addon:series:top", title = "Popular", items = listOf(libraryCopyOfTonight)),
        Catalog(id = "${HomeRail.FOR_YOU.catalogId}:plan", title = "For You", items = listOf(pick), readOnly = true),
    )

    private fun build(isKids: Boolean = false, genericArt: Boolean = false, watchlist: List<MetaItem> = listOf(saved)) =
        buildTvAmbientFeed(rows, watchlist, isKids, genericArt, now, zone, Locale.UK)

    @Test
    fun `rotation reads local continue watching, today's episodes, the watchlist and for you in order`() {
        val feed = build()
        assertEquals(
            listOf(
                "continueWatching:series:tt100", "continueWatching:series:tt101", "continueWatching:movie:tt102",
                "airingToday:series:tt300", "watchlist:series:tt500", "forYou:movie:tt400",
            ),
            feed.slides.map { it.identity },
        )
    }

    @Test
    fun `a read-only continue watching row from another service never resumes`() {
        val feed = build()
        assertTrue(feed.slides.none { it.id == remote.id })
        assertTrue(feed.resumeItems.values.none { it.id == remote.id })
    }

    @Test
    fun `resume carries the stopped episode and position, but up next leaves the episode to the title page`() {
        val slides = build().slides.associateBy { it.id }
        assertEquals("tt100:2:5", slides.getValue("tt100").videoId)
        assertEquals(1234.0, slides.getValue("tt100").resumeSeconds ?: -1.0, 0.0)
        assertNull(slides.getValue("tt101").videoId)
        assertNull(slides.getValue("tt102").videoId)
        assertEquals(600.0, slides.getValue("tt102").resumeSeconds ?: -1.0, 0.0)
    }

    @Test
    fun `today's episode shows its show's own art, never the episode still`() {
        val slide = build().slides.single { it.kind == AmbientSlide.Kind.AIRING_TODAY }
        assertEquals("https://art/tonight.jpg", slide.poster)
        assertEquals("Tonight Show", slide.title)
    }

    @Test
    fun `today's episode with no other art shows no picture rather than the still`() {
        val withoutLibraryCopy = rows.filter { it.id != "addon:series:top" }
        val slide = buildTvAmbientFeed(withoutLibraryCopy, emptyList(), false, false, now, zone, Locale.UK)
            .slides.single { it.kind == AmbientSlide.Kind.AIRING_TODAY }
        assertNull(slide.poster)
    }

    @Test
    fun `a kids profile sees only its continue watching and today's episodes`() {
        val kinds = build(isKids = true).slides.map { it.kind }.toSet()
        assertEquals(setOf(AmbientSlide.Kind.CONTINUE_WATCHING, AmbientSlide.Kind.AIRING_TODAY), kinds)
    }

    @Test
    fun `generic art shows nothing from the viewer and resumes nothing`() {
        val feed = build(genericArt = true)
        assertEquals(listOf(AmbientSlide.GENERIC), feed.slides)
        assertTrue(feed.resumeItems.isEmpty())
    }

    @Test
    fun `select resumes the exact continue watching item Home loaded`() {
        val feed = build()
        val slide = feed.slides.first()
        assertSame(local, feed.resumeItems[slide.identity])
        assertEquals(3, feed.resumeItems.size)
    }
}
