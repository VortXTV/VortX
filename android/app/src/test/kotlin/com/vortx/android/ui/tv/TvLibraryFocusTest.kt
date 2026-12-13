package com.vortx.android.ui.tv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.junit.Assert.*
import org.junit.Test

class TvLibraryFocusTest {
    private val owner = ContinueWatchingOwner("profile", "slot", "account", true, 3)
    private val cards = (0 until 180).map { "series:$it" }
    private val target = 7 * 20 + 13
    private val focus = TvLibraryFocus(owner, cards, cards[target], 128)

    @Test fun rowEightCardFourteenSurvivesSortAndRemovalFallsToOriginalNeighbour() {
        assertEquals(cards[target], focus.target(owner, cards.reversed()))
        val removed = cards - cards[target]
        assertEquals(cards[target + 1], focus.target(owner, removed.reversed() + "movie:$target"))
        assertEquals(cards[target - 1], focus.target(owner, removed - cards[target + 1]))
        assertNull(focus.target(owner, listOf("movie:$target")))
        assertNull(focus.target(owner, emptyList()))
    }

    @Test fun aFreshEquivalentCardRemainsSelectableButStaleOrAmbiguousCopiesDoNot() {
        val original = MetaItem("shared", MediaType.SERIES, "Title")
        val refreshed = original.copy()
        val movie = original.copy(type = MediaType.MOVIE)
        assertSame(refreshed, focus.rebind(original, owner, listOf(movie, refreshed)))
        assertNull(focus.rebind(original, owner.copy(revision = 4), listOf(refreshed)))
        assertNull(focus.rebind(original, owner, listOf(movie)))
        assertNull(focus.rebind(original, owner, listOf(original, refreshed)))
        assertNull(focus.rebind(original, owner, listOf(original.copy(name = "Changed"))))
    }

    @Test fun aNewViewerOrSameViewerRemountCannotInheritFocus() {
        assertNull(focus.target(null, cards))
        assertNull(focus.target(owner.copy(profileId = "next"), cards))
        assertNull(focus.target(owner.copy(principal = "other"), cards))
        assertNull(focus.target(owner.copy(revision = 5), cards))
    }
}
