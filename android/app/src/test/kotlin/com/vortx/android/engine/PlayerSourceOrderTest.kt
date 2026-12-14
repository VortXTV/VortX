package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class PlayerSourceOrderTest {
    private val input = PlayerSourceOrder.Input(7L, 60, SourcePrefsSnapshot.DEFAULT, null, null, setOf("second"))

    @Test fun latePublicationReusesExactlyTheRankedRowsWithoutReadingTheListOnTheCaller() {
        val data = List(3_200) { i ->
            val addon = if (i < 1600) "First" else "Second"
            StreamSource("id-${i / 2}#$i", addon, if (i % 3 == 0) "720p WEB" else "1080p WEB")
        }
        val original = listOf(StreamGroup("First", data.take(1600)), StreamGroup("Second", data.drop(1600)))
        var visits = 0
        val publication = object : AbstractList<StreamGroup>() {
            override val size = original.size
            override fun get(index: Int): StreamGroup { visits++; return original[index] }
        }
        val expected = StreamRanking.rankedCandidates(original, continuity = null, prefs = input.prefs,
            providerPenalty = { it.equals("second", ignoreCase = true) }).take(60)
        val order = PlayerSourceOrder()
        assertNull(order.lookup(input, original))
        order.prepare(7L, publication)
        visits = 0
        val actual = checkNotNull(order.lookup(input, publication))
        assertEquals(0, visits)
        assertEquals(60, actual.size)
        actual.forEachIndexed { index, row -> assertSame(expected[index], row) }
        assertNull(order.lookup(input, original))
        assertNull(order.lookup(input.copy(generation = 8L), publication))
        assertNull(order.lookup(input.copy(unhealthy = emptySet()), publication))
        assertNull(order.lookup(input.copy(prefs = input.prefs.copy(useAddonOrder = !input.prefs.useAddonOrder)), publication))
    }

    @Test fun oldOwnersAndTimeDependentReleasesNeverSupplyPreparedRows() {
        val order = PlayerSourceOrder()
        val rows = List(70) { StreamSource("id-$it", "Addon", "1080p WEB") }
        val publication = listOf(StreamGroup("Addon", rows))
        assertNull(order.lookup(input, publication))
        order.prepare(8L, publication)
        assertNull(order.lookup(input, publication))
        val live = listOf(StreamGroup("Addon", rows + rows.first().copy(nzbUrl = "fixture")))
        order.prepare(7L, live)
        assertNull(order.lookup(input, live))
    }
}
