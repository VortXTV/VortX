package com.vortx.android.metadata

import com.vortx.android.metadata.LocalizedMetadataCache.Viewer
import com.vortx.android.metadata.LocalizedMetadataStore.LocalizedMeta
import com.vortx.android.player.PlaybackOwnerToken
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LocalizedMetadataStoreTest {
    private var now = 0L
    private var viewer = Viewer(PlaybackOwnerToken(), "es", 1L, Any())
    private val cache = LocalizedMetadataCache({ viewer }, { now })

    private fun take(vararg ids: String): LocalizedMetadataCache.Batch {
        assertTrue(cache.enqueue(viewer, ids.toList()))
        return requireNotNull(cache.take())
    }

    @Test fun offlineAndMalformedResponsesRetryWithoutPersistingAbsence() {
        for (bad in listOf(null, JSONObject(), JSONObject().put("items", "offline"))) {
            val batch = take("tt1")
            val result = requireNotNull(cache.receive(batch, bad))
            assertFalse(result.changed)
            assertTrue(result.backfill.isEmpty())
            assertEquals(0, cache.snapshot().length())
            now += 29_999
            assertFalse(cache.enqueue(viewer, listOf("tt1")))
            now++
        }
        val success = take("tt1")
        val data = JSONObject("""{"items":{"tt1":{"title":"Recuperado"}}}""")
        assertTrue(requireNotNull(cache.receive(success, data)).changed)
        assertEquals("Recuperado", cache.entries.value["es|tt1"]?.title)
        assertFalse(cache.enqueue(viewer, listOf("tt1")))
    }

    @Test fun onlyExplicitMissesCanBackfillAndUnknownNeighboursRetrySooner() {
        val batch = take("tt1", "tt2", "tt3", "tt4", "tt5", "tt6")
        val reply = JSONObject("""{"items":{"tt1":{"posterPath":"/art.jpg"},"tt2":null,
            "tt3":{"title":false},"tt4":{},"tt6":{"title":"","posterPath":"","logoPath":""},
            "foreign":{"title":"Other"}}}""")
        val result = requireNotNull(cache.receive(batch, reply))
        assertEquals(listOf("tt2", "tt6"), result.backfill)
        assertEquals(setOf("es|tt1"), cache.entries.value.keys)
        assertEquals(1, cache.snapshot().length())
        now += 30_000
        val next = take(*batch.ids.toTypedArray())
        assertEquals(listOf("tt3", "tt4", "tt5"), next.ids)
        cache.receive(next, null)
        now = 3_599_999
        assertFalse(cache.enqueue(viewer, result.backfill))
        now++
        assertTrue(cache.enqueue(viewer, result.backfill))
    }

    @Test fun legacyEmptyRecordsAreDroppedAndDiskHydrationCannotOverwriteNewerResults() {
        val batch = take("tt1")
        cache.receive(batch, JSONObject("""{"items":{"tt1":{"title":"New"}}}"""))
        cache.restore(JSONObject("""{"es|tt1":{"title":"Old"},"es|tt2":{"title":"","posterPath":"","logoPath":""},
            "es|tt3":{"title":8},"fr|tt1":{"title":"Bonjour"}}"""))
        assertEquals("New", cache.entries.value["es|tt1"]?.title)
        assertEquals("Bonjour", cache.entries.value["fr|tt1"]?.title)
        assertEquals(2, cache.snapshot().length())
        assertEquals(listOf("tt2", "tt3"), take("tt1", "tt2", "tt3").ids)
    }

    @Test fun profileLanguageAndCredentialChangesRetireQueuedReadsAndLateArtwork() {
        val reply = JSONObject("""{"items":{"tt1":{"title":"Retired"},"tt2":null}}""")
        for (change in 0..3) {
            val before = viewer
            val old = take("tt1", "tt2")
            assertTrue(cache.enqueue(before, listOf("tt3")))
            viewer = when (change) {
                0 -> before.copy(owner = PlaybackOwnerToken())
                1 -> before.copy(language = "de")
                2 -> before.copy(selection = Any())
                else -> before.copy(revision = before.revision + 1)
            }
            assertNull(cache.receive(old, reply))
            assertFalse(cache.enqueue(before, listOf("tt4")))
            assertNull(cache.take())
            val miss = take("tt2")
            assertEquals(listOf("tt2"), requireNotNull(cache.receive(miss, reply)).backfill)
            viewer.owner.retire()
            assertFalse(cache.backfill(miss, mapOf("tt2" to LocalizedMeta("Old", "", ""))))
            assertFalse(cache.enqueue(viewer, listOf("tt4")))
            viewer = viewer.copy(owner = PlaybackOwnerToken())
            assertTrue(cache.entries.value.isEmpty())
        }
    }

    @Test fun repeatedCardsShareOneReadAndOnlyEightConfirmedMissesCanStartBackfill() {
        val ids = List(75) { "tt$it" }
        assertTrue(cache.enqueue(viewer, ids + ids))
        val first = requireNotNull(cache.take())
        assertEquals(ids.take(60), first.ids)
        assertFalse(cache.enqueue(viewer, ids))
        val items = JSONObject()
        first.ids.forEach { items.put(it, JSONObject.NULL) }
        val result = requireNotNull(cache.receive(first, JSONObject().put("items", items)))
        assertEquals(ids.take(8), result.backfill)
        assertTrue(cache.backfill(first, mapOf("tt0" to LocalizedMeta("New", "", ""))))
        assertEquals("New", cache.entries.value["es|tt0"]?.title)
        assertEquals(ids.drop(60), requireNotNull(cache.take()).ids)
    }
}
