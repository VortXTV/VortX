package com.vortx.android.deeplink

import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A link's time is offered by the title page it opened, for the linked movie or the linked episode only, until the
 * title's own saved progress moves. Play stays the viewer's tap.
 */
class VortXLinkStartTest {
    private val movie = VortXDeepLink(MediaType.MOVIE, "tt1", startSeconds = 754)
    private val episodeLink = VortXDeepLink(MediaType.SERIES, "tt2", season = 2, episode = 5, startSeconds = 61)
    private fun progress(videoId: String? = null, offsetMs: Long = 0L, timesWatched: Int = 0) =
        VortXLinkStart.Progress(videoId, offsetMs, timesWatched, flaggedWatched = 0)

    @Test fun `a link with no time offers nothing`() {
        assertNull(VortXLinkStart.of(VortXDeepLink(MediaType.MOVIE, "tt1")))
        assertNull(VortXLinkStart.of(VortXDeepLink(MediaType.SERIES, "tt2", season = 1, episode = 1)))
    }

    @Test fun `a series time with no episode is never offered`() {
        assertNull(VortXLinkStart.of(VortXDeepLink(MediaType.SERIES, "tt2", startSeconds = 30)))
    }

    @Test fun `a movie link starts at its time until the movie's progress moves`() {
        val offer = requireNotNull(VortXLinkStart.of(movie))
        offer.settle(null)
        assertEquals(754_000L, offer.startMs(null, null, null))
        assertEquals("asking again changes nothing", 754_000L, offer.startMs(null, null, null))
        assertNull("the viewer played from here, so Resume goes back to where they stopped",
            offer.startMs(null, null, progress(offsetMs = 800_000L)))
    }

    @Test fun `a movie the viewer had started still opens at the link's time`() {
        val offer = requireNotNull(VortXLinkStart.of(movie))
        val earlier = progress(offsetMs = 3_000_000L)
        offer.settle(earlier)
        assertEquals(754_000L, offer.startMs(null, null, earlier))
        assertNull(offer.startMs(null, null, earlier.copy(offsetMs = 3_010_000L)))
    }

    @Test fun `an episode link only starts the linked episode at its time`() {
        val offer = requireNotNull(VortXLinkStart.of(episodeLink))
        offer.settle(progress(videoId = "tt2:1:1", offsetMs = 10_000L))
        val unchanged = progress(videoId = "tt2:1:1", offsetMs = 10_000L)
        assertEquals(61_000L, offer.startMs(2, 5, unchanged))
        assertNull(offer.startMs(2, 6, unchanged))
        assertNull(offer.startMs(3, 5, unchanged))
        assertNull(offer.startMs(null, null, unchanged))
    }

    @Test fun `the first progress the page loads with is kept, and later settles change nothing`() {
        val offer = requireNotNull(VortXLinkStart.of(movie))
        offer.settle(null)
        offer.settle(progress(offsetMs = 5_000L))
        assertEquals(754_000L, offer.startMs(null, null, null))
        assertNull(offer.startMs(null, null, progress(offsetMs = 5_000L)))
    }

    @Test fun `an offer asked before it settled takes the progress it is asked with as the start point`() {
        val offer = requireNotNull(VortXLinkStart.of(movie))
        val loaded = progress(offsetMs = 42_000L)
        assertEquals(754_000L, offer.startMs(null, null, loaded))
        offer.settle(null)
        assertEquals(754_000L, offer.startMs(null, null, loaded))
    }

    @Test fun `a watched flag or a finished viewing also counts as progress moving`() {
        val offer = requireNotNull(VortXLinkStart.of(movie))
        offer.settle(progress(offsetMs = 1_000L))
        assertNull(offer.startMs(null, null, progress(offsetMs = 1_000L, timesWatched = 1)))
    }

    @Test fun `progress is read from the library item and is null for a title with none`() {
        assertNull(VortXLinkStart.progressOf(null))
        val item = LibraryItemInfo(id = "tt1", removed = false, temp = false, videoId = "tt1", timeOffsetMs = 9_000L,
            durationMs = 100_000L, timesWatched = 2, flaggedWatched = 1)
        assertEquals(VortXLinkStart.Progress("tt1", 9_000L, 2, 1), VortXLinkStart.progressOf(item))
    }

    @Test fun `a link route belongs to one title page visit`() {
        val route = VortXLinkRoute(episodeLink, generation = 12)
        assertTrue(route.isFor(MediaType.SERIES, "tt2", 12))
        assertFalse(route.isFor(MediaType.SERIES, "tt2", 13))
        assertFalse(route.isFor(MediaType.MOVIE, "tt2", 12))
        assertFalse(route.isFor(MediaType.SERIES, "tt3", 12))
    }
}
