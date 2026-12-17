package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TopPicksModelTest {
    @Test
    fun `merges seeds round robin and excludes owned duplicates`() = runBlocking {
        val calls = mutableListOf<String>()
        val model = TopPicksModel { seed ->
            calls += seed.id
            listOf(item("tt0000100"), item("tt-${seed.id}-a"), item("tt-shared"), item("tt-${seed.id}-b"))
        }
        val cw = listOf(item("tt0000001"), item("tt0000002"))
        val library = listOf(item("tt0000100"), item("tt0000003"), item("tt0000004"), item("tt0000005"), item("tt0000006"))

        val result = model.refresh(cw, library)

        assertEquals(listOf("tt0000001", "tt0000002", "tt0000100", "tt0000003", "tt0000004"), calls)
        assertEquals(
            listOf("tt-tt0000001-a", "tt-tt0000002-a", "tt-tt0000100-a", "tt-tt0000003-a", "tt-tt0000004-a", "tt-shared",
                "tt-tt0000001-b", "tt-tt0000002-b", "tt-tt0000100-b", "tt-tt0000003-b", "tt-tt0000004-b"),
            result.items.map { it.id },
        )
        assertTrue(result.changed)
    }

    @Test
    fun `unchanged history performs no second fetch`() = runBlocking {
        var calls = 0
        val model = TopPicksModel { calls += 1; listOf(item("tt0000009")) }

        assertTrue(model.refresh(listOf(item("tt0000001")), emptyList()).changed)
        assertFalse(model.refresh(listOf(item("tt0000001")), emptyList()).changed)
        assertEquals(1, calls)
    }

    @Test
    fun `rail is inserted after Continue Watching and never duplicated`() {
        val rows = listOf(
            Catalog("continue", "Continue Watching", listOf(item("tt0000001"))),
            Catalog("popular", "Popular", listOf(item("tt0000002"))),
        )
        val first = withTopPicksRail(rows, listOf(item("tt0000003")))
        val second = withTopPicksRail(first, listOf(item("tt0000004")))

        assertEquals(listOf("continue", TOP_PICKS_CATALOG_ID, "popular"), second.map { it.id })
        assertEquals(listOf("tt0000004"), second[1].items.map { it.id })
        assertEquals("Top Picks for you", second[1].title)
    }

    @Test
    fun `no eligible history clears existing picks`() = runBlocking {
        val model = TopPicksModel { listOf(item("tt0000009")) }
        model.refresh(listOf(item("tt0000001")), emptyList())

        val cleared = model.refresh(listOf(item("tmdb:1")), emptyList())

        assertTrue(cleared.changed)
        assertTrue(cleared.items.isEmpty())
    }

    @Test
    fun `changed history invalidates stale picks before the replacement fetch`() = runBlocking {
        val events = mutableListOf<String>()
        val model = TopPicksModel { seed ->
            events += "fetch-${seed.id}"
            listOf(item("tt-${seed.id}-pick"))
        }
        model.refresh(listOf(item("tt0000001")), emptyList())
        events.clear()

        val result = model.refresh(listOf(item("tt0000002")), emptyList()) {
            events += "cleared"
        }

        assertEquals(listOf("cleared", "fetch-tt0000002"), events)
        assertEquals(listOf("tt-tt0000002-pick"), result.items.map { it.id })
    }

    private fun item(id: String) = MetaItem(id, MediaType.MOVIE, id)
}
