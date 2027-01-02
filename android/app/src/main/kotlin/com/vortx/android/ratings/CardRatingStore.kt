package com.vortx.android.ratings

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Only public scores are shared across cells. Local metadata and personal-key fills stay with the view. */
object CardRatingStore {
    private val cache = CardRatingCache(read = VortXRatingsClient::ratings)

    suspend fun ratings(id: String, type: String): MdbListRatings? = cache.ratings(id, type)

    /** In-player browsing must never queue a request or await an in-flight card. */
    internal fun cached(id: String, type: String): MdbListRatings? = cache.cached(id, type)
}

internal class CardRatingCache(
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
    private val read: suspend (String, String) -> MdbListRatings?,
) {
    private data class Route(val id: String, val type: String)
    private data class Entry(val scores: MdbListRatings?, val expiresAt: Long)
    private val cache = LinkedHashMap<Route, Entry>(64, 0.75f, true)
    private val inflight = mutableMapOf<Route, CompletableDeferred<Entry?>>()

    fun cached(id: String, type: String): MdbListRatings? = synchronized(cache) {
        cache[Route(id, type)]?.takeIf { clock() < it.expiresAt }?.scores
    }

    suspend fun ratings(id: String, type: String): MdbListRatings? {
        val route = Route(id, type)
        while (true) {
            currentCoroutineContext().ensureActive()
            val mine = CompletableDeferred<Entry?>()
            val request = synchronized(cache) {
                cache[route]?.takeIf { clock() < it.expiresAt }?.let { return it.scores }
                inflight.getOrPut(route) { mine }
            }
            if (request !== mine) {
                // If the first cell disappeared, one surviving cell may take over the lookup.
                val entry = request.await() ?: continue
                if (clock() >= entry.expiresAt) continue
                return entry.scores
            }
            var entry: Entry? = null
            try {
                val scores = read(id, type)
                entry = Entry(scores, clock() + if (scores == null) 60_000L else 30 * 60_000L)
                return scores
            } finally {
                // A cancelled owner must release the slot even when its coroutine can no longer suspend.
                synchronized(cache) {
                    inflight.remove(route)
                    entry?.let {
                        cache[route] = it
                        if (cache.size > 512) cache.remove(cache.keys.first())
                    }
                }
                mine.complete(entry)
            }
        }
    }
}
