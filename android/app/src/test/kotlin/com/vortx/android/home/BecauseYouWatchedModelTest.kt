package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class BecauseYouWatchedModelTest {
    @Test
    fun `uses newest continue watching seed and merges recommendations round robin`() = runBlocking {
        val model = BecauseYouWatchedModel { seed ->
            listOf(item("tt0000100"), item("tt-${seed.id}-a"), item("tt-shared"), item("tt-${seed.id}-b"))
        }

        val result = model.refresh(
            continueWatching = listOf(item("tt0000001", "Newest"), item("tt0000002", "Older")),
            library = listOf(item("tt0000100")),
        )

        assertEquals("Because you watched Newest", result.rail?.title)
        assertEquals(
            listOf("tt-tt0000001-a", "tt-tt0000002-a", "tt-tt0000100-a", "tt-shared", "tt-tt0000001-b", "tt-tt0000002-b", "tt-tt0000100-b"),
            result.rail?.items?.map(MetaItem::id),
        )
    }

    @Test
    fun `unchanged history reuses cache without a second fetch`() = runBlocking {
        var calls = 0
        val model = BecauseYouWatchedModel { calls += 1; listOf(item("tt0000009")) }

        assertTrue(model.refresh(listOf(item("tt0000001")), emptyList()).changed)
        assertFalse(model.refresh(listOf(item("tt0000001")), emptyList()).changed)
        assertEquals(1, calls)
    }

    @Test
    fun `changed history clears stale personalized rail before fetching`() = runBlocking {
        val events = mutableListOf<String>()
        val model = BecauseYouWatchedModel { seed ->
            events += "fetch:${seed.id}"
            listOf(item("tt-${seed.id}"))
        }
        model.refresh(listOf(item("tt0000001")), emptyList())
        events.clear()

        model.refresh(listOf(item("tt0000002")), emptyList()) { events += "clear" }

        assertEquals(listOf("clear", "fetch:tt0000002"), events)
    }

    @Test
    fun `cancellation is never swallowed by fail soft seed fetch`() {
        val model = BecauseYouWatchedModel { throw CancellationException("stop") }

        assertThrows(CancellationException::class.java) {
            runBlocking { model.refresh(listOf(item("tt0000001")), emptyList()) }
        }
    }

    @Test
    fun `unwatched library titles do not become recommendation seeds`() = runBlocking {
        val seeds = mutableListOf<String>()
        val model = BecauseYouWatchedModel { seed ->
            seeds += seed.id
            listOf(item("tt-result-${seed.id}"))
        }

        model.refresh(
            continueWatching = listOf(item("tt0000105")),
            library = listOf(item("tt0000104", watched = false, progress = 0f)),
        )

        assertEquals(listOf("tt0000105"), seeds)
    }

    @Test
    fun `watch progress mutation invalidates the cached rail`() = runBlocking {
        var calls = 0
        val model = BecauseYouWatchedModel { calls += 1; listOf(item("tt-result")) }
        val first = item("tt0000001", progress = 0.1f)
        val second = item("tt0000001", progress = 0.2f)

        model.refresh(listOf(first), emptyList())
        model.refresh(listOf(second), emptyList())

        assertEquals(2, calls)
    }

    @Test
    fun `late response from an old owner cannot replace the newest owner rail`() = runBlocking {
        val oldOwnerGate = CompletableDeferred<Unit>()
        val model = BecauseYouWatchedModel { seed ->
            if (seed.id == "tt0000103") oldOwnerGate.await()
            listOf(item("tt-result-${seed.id}"))
        }

        val oldRequest = async {
            model.refresh(listOf(item("tt0000103")), emptyList(), ownerKey = "profile-a")
        }
        yield()
        val newResult = model.refresh(listOf(item("tt0000102")), emptyList(), ownerKey = "profile-b")
        oldOwnerGate.complete(Unit)
        oldRequest.await()

        assertEquals(listOf("tt-result-tt0000102"), newResult.rail?.items?.map(MetaItem::id))
        assertEquals(
            listOf("tt-result-tt0000102"),
            model.refresh(listOf(item("tt0000102")), emptyList(), ownerKey = "profile-b").rail?.items?.map(MetaItem::id),
        )
    }

    @Test
    fun `same profile account change clears immediately through empty history and fences late old finish`() = runBlocking {
        val oldOwnerGate = CompletableDeferred<Unit>()
        val events = mutableListOf<String>()
        val model = BecauseYouWatchedModel { seed ->
            if (seed.id == "tt0000103") oldOwnerGate.await()
            listOf(item("tt-result-${seed.id}"))
        }

        model.refresh(
            continueWatching = listOf(item("tt0000101")),
            library = emptyList(),
            ownerKey = "same-profile|account-a",
        )
        val oldRequest = async {
            model.refresh(
                continueWatching = listOf(item("tt0000103")),
                library = emptyList(),
                ownerKey = "same-profile|account-a",
                onInvalidated = { events += "history-clear" },
            )
        }
        yield()
        assertEquals(listOf("history-clear"), events)

        val accountBoundary = model.refresh(
            continueWatching = emptyList(),
            library = emptyList(),
            ownerKey = "same-profile|account-b",
            onInvalidated = { events += "account-clear" },
        )
        assertEquals(null, accountBoundary.rail)
        assertEquals(listOf("history-clear", "account-clear"), events)

        oldOwnerGate.complete(Unit)
        assertEquals(null, oldRequest.await().rail)
        assertEquals(null, model.refresh(emptyList(), emptyList(), ownerKey = "same-profile|account-b").rail)
    }

    @Test
    fun `home helpers produce requested personalized ordering without duplicates`() {
        val addon = Catalog("addon", "Popular", listOf(item("tt0000000")))
        val top = withTopPicksRail(listOf(Catalog("continue", "Continue", listOf(item("tt0000001"))), addon), listOf(item("tt0000002")))
        val because = withBecauseYouWatchedRail(
            top,
            Catalog(BECAUSE_YOU_WATCHED_CATALOG_ID, "Because", listOf(item("tt0000003"))),
        )
        val external = withExternalWatchlistRails(because, listOf(item("tt0000004")), listOf(item("tt0000005")))

        assertEquals(
            listOf(
                "continue",
                TOP_PICKS_CATALOG_ID,
                BECAUSE_YOU_WATCHED_CATALOG_ID,
                TRAKT_WATCHLIST_CATALOG_ID,
                SIMKL_WATCHLIST_CATALOG_ID,
                "addon",
            ),
            external.map(Catalog::id),
        )
    }

    private fun item(
        id: String,
        name: String = id,
        watched: Boolean = true,
        progress: Float = 0.5f,
    ) = MetaItem(id, MediaType.MOVIE, name, progress = progress, watched = watched)
}
