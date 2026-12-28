package com.vortx.android.ui.episodes

import com.vortx.android.model.AlternateOrder
import org.junit.Assert.*
import org.junit.Test

class EpisodeOrderSelectionTest {
    private val proof = orderDetail().numbering!!
    private val review = EpisodeOrderReview(proof, AlternateOrder.DVD, OrderBook())

    @Test fun numericSearchOnlyFindsRealRowsInTheCurrentOrder() {
        assertEquals(listOf(2), review.find(true, "S02 E01"))
        assertEquals(listOf(0, 2), review.find(true, "#1"))
        assertEquals(listOf(3), review.find(false, "6"))
        assertTrue(review.find(false, "2x1").isEmpty())
        assertTrue(review.find(true, "Hidden").isEmpty())
        assertTrue(review.find(false, "#999999999999999999").isEmpty())
    }

    @Test fun eachSelectionIsReversibleAndCannotCrossALinkOrIntroduceManyToMany() {
        val selected = OrderSelection().toggle(review, true, 0)!!
        val both = selected.toggle(review, true, 2)!!
        assertEquals(selected, both.toggle(review, true, 2))
        assertNull(both.toggle(review, false, 4))
        val joined = both.toggle(review, false, 3)!!
        assertNull(joined.toggle(review, false, 1))
        val book = review.add(joined.provider, joined.alternate)!!
        val linked = EpisodeOrderReview(proof, AlternateOrder.DVD, book)
        assertNull(OrderSelection().toggle(linked, false, 3))
        assertNull(OrderSelection().toggle(linked, true, 0))
        assertNull(OrderSelection().toggle(linked, true, 2))
        assertNotNull(OrderSelection().toggle(linked, true, 1))
    }

    @Test fun sharedRowsMustHaveOneCounterpartAndMissingEvidenceNeverOffersAnImpossibleGroup() {
        val meta = orderMeta().apply {
            remove("episodeOrders")
            getJSONArray("videos").getJSONObject(0).put("dvdSeason", 2).put("dvdEpisode", 9)
            getJSONArray("videos").getJSONObject(1).put("dvdSeason", 2).put("dvdEpisode", 10)
        }
        val current = EpisodeOrderReview(orderDetail(meta).numbering!!, AlternateOrder.DVD, OrderBook())
        assertNull(OrderSelection().toggle(current, true, 3))
        val left = OrderSelection().toggle(current, true, 0)!!
        assertNull(left.toggle(current, true, 1))
        assertNull(left.toggle(current, false, 1))
        assertNotNull(left.toggle(current, false, 0))
        assertEquals(listOf(1), current.find(false, "С2 Э10"))
        assertEquals(listOf(0), current.find(false, "№9"))
    }

    @Test fun sideWithNothingLeftToPairKeepsItsOriginalLabel() {
        val previous = review.add(listOf(0), listOf(0, 1, 2, 3))!!
        val depleted = EpisodeOrderReview(proof, AlternateOrder.DVD, previous)
        assertNull(OrderSelection().toggle(depleted, true, 1))
        assertNull(depleted.lookup(true, 1))
        assertEquals(2, depleted.provider[1].number)
    }
}
