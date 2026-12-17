package com.vortx.android.ratings

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CardRatingCacheTest {
    @Test fun scopesRequestsToTheRouteAndRetriesMissesAfterBackoff() = runBlocking {
        var clock = 100L
        val requested = mutableListOf<String>()
        val cache = CardRatingCache(clock = { clock }) { _, type ->
            requested += type
            when (requested.size) {
                1 -> MdbListRatings(imdb = 7.5)
                2 -> null
                else -> MdbListRatings(mal = 8.4)
            }
        }
        assertEquals(MdbListRatings(imdb = 7.5), cache.ratings("tt1", "movie"))
        assertNull(cache.ratings("tt1", "series"))
        assertNull(cache.ratings("tt1", "series"))
        clock += 61_000
        assertEquals(MdbListRatings(mal = 8.4), cache.ratings("tt1", "series"))
        assertEquals(MdbListRatings(imdb = 7.5), cache.ratings("tt1", "movie"))
        assertEquals(listOf("movie", "series", "series"), requested)
    }

    @Test fun cancelledCardsDoNotStrandLaterReaders() = runBlocking {
        var calls = 0
        val cache = CardRatingCache { _, _ ->
            if (++calls == 1) awaitCancellation()
            MdbListRatings(kitsu = 86)
        }
        val first = async(start = CoroutineStart.UNDISPATCHED) { cache.ratings("tt2", "series") }
        val other = async(start = CoroutineStart.UNDISPATCHED) { cache.ratings("tt2", "series") }
        first.cancelAndJoin()
        withTimeout(2000) {
            assertEquals(MdbListRatings(kitsu = 86), other.await())
            assertEquals(MdbListRatings(kitsu = 86), cache.ratings("tt2", "series"))
        }
        assertEquals(2, calls)
    }

    @Test fun aDelayedWaiterUsesTheNewerResultIfTheMissExpired() = runBlocking {
        var clock = 0L
        var calls = 0
        val deferred = CompletableDeferred<Unit>()
        val cache = CardRatingCache(clock = { clock }) { _, _ ->
            if (++calls == 1) {
                deferred.await()
                null
            } else MdbListRatings(imdb = 7.9)
        }
        val owner = async(start = CoroutineStart.UNDISPATCHED) { cache.ratings("tt4", "series") }
        val waiter = async(start = CoroutineStart.UNDISPATCHED) { cache.ratings("tt4", "series") }
        deferred.complete(Unit)
        kotlinx.coroutines.yield()
        assertTrue(owner.isCompleted)
        clock = 61_000
        assertEquals(MdbListRatings(imdb = 7.9), cache.ratings("tt4", "series"))
        assertEquals(MdbListRatings(imdb = 7.9), waiter.await())
        assertEquals(2, calls)
    }

    @Test fun overlappingCellsShareOneSuccessfulRead() = runBlocking {
        val result = CompletableDeferred<MdbListRatings?>()
        var calls = 0
        val cache = CardRatingCache { _, _ -> calls++; result.await() }
        val cells = List(3) { async(start = CoroutineStart.UNDISPATCHED) { cache.ratings("tt3", "movie") } }
        result.complete(MdbListRatings(imdb = 8.1))
        for (cell in cells) assertEquals(MdbListRatings(imdb = 8.1), cell.await())
        assertEquals(1, calls)
    }
}
