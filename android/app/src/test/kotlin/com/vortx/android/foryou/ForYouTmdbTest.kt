package com.vortx.android.foryou

import com.vortx.android.model.MediaType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException

@OptIn(ExperimentalCoroutinesApi::class)
class ForYouTmdbTest {
    private fun page() = JSONObject().put("results", JSONArray().apply {
        for (id in 1..12) put(JSONObject().put("id", id).put("title", "Title $id").put("poster_path", "/$id.jpg"))
    })

    private fun number(path: String) = path.split('/')[2].toInt()
    private fun mapped(id: Int) = JSONObject().put("imdb_id", "tt${1_000_000 + id}")

    @Test fun orderedRowDoesNotWaitForOrRequestTheSpareCandidates() = runTest {
        val calls = mutableListOf<Int>()
        var active = 0
        var peak = 0
        val row = ForYouTmdb.ruleTitles("movies", "shows", limit = 8) { path ->
            if (path.startsWith("/discover/")) return@ruleTitles page()
            val slot = number(path) * 2 - if (path.startsWith("/movie/")) 1 else 0
            calls += slot
            active++
            peak = maxOf(peak, active)
            try {
                delay(when {
                    slot > 8 -> 10_000L
                    slot == 1 -> 100L
                    else -> 10L
                })
                mapped(slot)
            } finally {
                active--
            }
        }
        assertEquals((1..8).toList(), calls.sorted())
        assertEquals(6, peak)
        assertEquals(100L, testScheduler.currentTime)
        assertFalse(row.incomplete)
        assertEquals((1..8).map { "tt${1_000_000 + it}" }, row.items.map { it.id })
        assertEquals(List(4) { listOf(MediaType.MOVIE, MediaType.SERIES) }.flatten(), row.items.map { it.type })
        assertTrue(row.items.all { !it.poster.isNullOrBlank() })
    }

    @Test fun aWrongOrMalformedProviderIdCannotFillARecommendationSlot() = runTest {
        for (wrong in listOf(42, "1", JSONObject.NULL, true, 1.25, 4_294_967_297L)) {
            val calls = mutableListOf<Int>()
            val row = ForYouTmdb.ruleTitles("movies", null, limit = 2) { path ->
                if (path.startsWith("/discover/")) return@ruleTitles page()
                val id = number(path)
                calls += id
                mapped(id).put("id", if (id == 1) wrong else id.toLong())
            }
            assertTrue(row.incomplete)
            assertEquals(listOf(1, 2, 3), calls.sorted())
            assertEquals(listOf("Title 2", "Title 3"), row.items.map { it.name })
        }
    }

    @Test fun lateHigherRankedDuplicateWinsAndOnlyActualGapsAreRefilled() = runTest {
        val calls = mutableListOf<Int>()
        val row = ForYouTmdb.ruleTitles("movies", null, limit = 4) { path ->
            if (path.startsWith("/discover/")) return@ruleTitles page()
            val id = number(path)
            calls += id
            delay(if (id == 1) 100L else 1L)
            when (id) {
                2 -> mapped(1)
                3 -> JSONObject().put("imdb_id", JSONObject.NULL)
                4 -> throw IOException("fixture")
                else -> mapped(id)
            }
        }
        assertTrue(row.incomplete)
        assertEquals((1..7).toList(), calls.sorted())
        assertEquals(listOf("Title 1", "Title 5", "Title 6", "Title 7"), row.items.map { it.name })
        assertEquals(101L, testScheduler.currentTime)
    }

    @Test fun missingIdsStopAtTheExistingBudgetAndCancellationIsNotAnEmptyResult() = runTest {
        var calls = 0
        val row = ForYouTmdb.ruleTitles("movies", null, limit = 3) { path ->
            if (path.startsWith("/discover/")) return@ruleTitles page()
            calls++
            JSONObject().put("imdb_id", JSONObject.NULL)
        }
        assertEquals(6, calls)
        assertTrue(row.items.isEmpty())
        assertFalse(row.incomplete)
        try {
            ForYouTmdb.ruleTitles("movies", null, limit = 1) { path ->
                if (path.startsWith("/discover/")) page() else throw CancellationException("retired")
            }
            fail("ID lookup cancellation must reach the caller")
        } catch (_: CancellationException) { }
    }

    @Test fun concurrentRowsShareSixPermitsAndRetiringOneReleasesThem() = runTest {
        var issued = 0
        val blocked = async {
            ForYouTmdb.ruleTitles("movies", null, limit = 8) { path ->
                if (path.startsWith("/discover/")) return@ruleTitles page()
                issued++
                awaitCancellation()
            }
        }
        runCurrent()
        assertEquals(6, issued)
        var resumed = 0
        val other = async {
            ForYouTmdb.ruleTitles("other", null, limit = 2) { path ->
                if (path.startsWith("/discover/")) return@ruleTitles page()
                resumed++
                mapped(number(path))
            }
        }
        runCurrent()
        assertEquals(0, resumed)
        blocked.cancelAndJoin()
        assertEquals(2, other.await().items.size)
        assertEquals(6, issued)
        assertEquals(2, resumed)
    }
}
