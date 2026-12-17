package com.vortx.android.home

import com.vortx.android.home.HomeProjection.Item
import com.vortx.android.home.HomeProjection.Row
import com.vortx.android.home.HomeProjection.Selection
import org.junit.Assert.*
import org.junit.Test

class HomeProjectionTest {
    private val rows = listOf(
        Row(false, 2, listOf(Item(1), Item(2))),
        Row(true, 3, listOf(Item(1), Item(4, 20), Item(3, 20), Item(3, 21), Item(5, 25, false), Item(6))),
        Row(true, 4, listOf(Item(3), Item(0), Item(0), Item(5), Item(4))),
        Row(false, 1, listOf(Item(4)), allowed = false),
        Row(true, 1, emptyList()),
    )
    private val expected = listOf(Selection(0, listOf(0,1)), Selection(1, listOf(3,1,5)), Selection(2, listOf(1,2,3)))

    @Test fun stablePinOrderExclusionsAndUnverifiedItems() {
        assertEquals(expected, HomeProjection.project(true, true, setOf(1, 0), rows, false) { error("trial off") })
        assertEquals(listOf(expected.first()), HomeProjection.project(true, false, setOf(1), rows, false))
        assertEquals(emptyList<Selection>(), HomeProjection.project(false, true, setOf(1), rows, true) { error("viewer retired") })
        assertTrue(HomeProjection.project(true, true, emptySet(), emptyList(), true) { error("no rows") }.isEmpty())
    }

    @Test fun onlyVerifiedMediaOfTheSameTypeShareAnIdentity() {
        val movie = HomeProjection.identity("movie", "tt1234567")!!
        val show = HomeProjection.identity("series", "tt1234567")!!
        assertNotEquals(movie, show)
        assertNull(HomeProjection.identity("series", "tt1234567:1:2"))
        assertNull(HomeProjection.identity("tv", "tt1234567"))
        val top = listOf(movie, show)
        val watched = listOf(movie, null, null)
        val reverse = HomeProjection.suggestions(top, watched, true, setOf(show)).rows
        val result = HomeProjection.project(true, true, emptySet(), reverse, true) { input ->
            assertFalse(input.toString().contains("tt1234567"))
            assertFalse(input.toString().contains("series"))
            null
        }
        assertEquals(listOf(Selection(0, listOf(0,1,2)), Selection(1, listOf(1))), result)
        val normal = HomeProjection.suggestions(top, watched, false, setOf(show)).rows
        assertEquals(listOf(Selection(0, listOf(1,0)), Selection(1, listOf(1,2))),
            HomeProjection.project(true, true, emptySet(), normal, false))
    }

    @Test fun noExclusionOrRerankingOfExplicitLists() {
        val ordinary = Row(false, 2, listOf(Item(1), Item(1, 3), Item(2, 5)))
        val ranked = Row(true, 2, listOf(Item(1), Item(2, 7), Item(3, 7)))
        assertEquals(listOf(Selection(0, listOf(0,1)), Selection(1, listOf(1,2))),
            HomeProjection.project(true, true, setOf(1), listOf(ordinary, ranked), false))
        assertTrue(HomeProjection.project(true, true, emptySet(), listOf(ranked.copy(allowed = false)), false).isEmpty())
    }

    @Test fun onlyExactEngineSlotsCanReplaceTheLocalResult() {
        var asked = 0
        val verified = expected.map { it.copy() }
        val got = HomeProjection.project(true, true, setOf(1,0), rows, true) { request ->
            asked++
            assertEquals(setOf("viewerEligible", "tasteEnabled", "excluded", "rows"), request.keys().asSequence().toSet())
            val row = request.getJSONArray("rows").getJSONObject(1)
            assertEquals(setOf("slot", "allowed", "personalised", "cap", "items"), row.keys().asSequence().toSet())
            val item = row.getJSONArray("items").getJSONObject(3)
            assertEquals(setOf("slot", "identity", "taste", "allowed"), item.keys().asSequence().toSet())
            assertEquals(21, item.getInt("taste"))
            assertEquals(1, request.getJSONArray("excluded").length())
            verified
        }
        assertSame(verified, got)
        assertEquals(1, asked)
        for (bad in listOf(null, emptyList(), verified.reversed(), listOf(Selection(0, listOf(9,9))))) {
            assertEquals(expected, HomeProjection.project(true, true, setOf(1), rows, true) { bad })
        }
    }
}
