package com.vortx.android.ui.episodes

import com.vortx.android.model.AlternateOrder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger

class EpisodeOrderStoreTest {
    @get:Rule val root = TemporaryFolder()
    private val proof = requireNotNull(orderDetail().numbering)
    private fun store(account: String = "account-one", profile: String = "viewer-one") =
        EpisodeOrderStore(root.root, account, profile, proof)
    private val empty = OrderBook()
    private val review = EpisodeOrderReview(proof, AlternateOrder.DVD, empty)
    private val edited = review.add(listOf(0, 1), listOf(3))!!

    @Test fun accountProfileSourceAndSeriesAreIsolatedAndOnlyDigestsAndPositionsPersist() = runBlocking {
        val shelf = store()
        assertTrue(shelf.save(empty, edited) { true })
        assertEquals(edited, store().read())
        assertEquals(empty, store("account-two").read())
        assertEquals(empty, store(profile = "viewer-two").read())
        val other = orderDetail(base = "https://guide.invalid/changed/manifest.json").numbering!!
        assertEquals(empty, EpisodeOrderStore(root.root, "account-one", "viewer-one", other).read())
        val files = root.root.walk().filter { it.isFile }.toList()
        val raw = files.single().readBytes().toString(Charsets.ISO_8859_1)
        for (secret in listOf("account-one", "viewer-one", "guide.invalid", "configured", series, "disc-d", "Hidden plot")) {
            assertFalse(files.single().path.contains(secret))
            assertFalse(raw.contains(secret))
        }
        assertTrue(store(profile = "viewer-two").save(empty, edited) { true })
        forgetEpisodeOrders(root.root, "account-one", "viewer-one")
        assertEquals(empty, shelf.read())
        assertEquals(edited, store(profile = "viewer-two").read())
        assertTrue(store(profile = "viewer-two").save(edited, empty) { true })
        assertTrue(root.root.walk().none { it.isFile })
    }

    @Test fun staleConcurrentOrCancelledEditsNeverOverwriteAndDeletionDoesNotResurrect() = runBlocking {
        val shelf = store()
        assertFalse(shelf.save(empty, edited) { false })
        val calls = AtomicInteger()
        assertFalse(shelf.save(empty, edited) { calls.incrementAndGet() == 1 })
        assertTrue(calls.get() > 1)
        assertEquals(empty, shelf.read())
        try {
            shelf.save(empty, edited) { throw CancellationException() }
            fail("Cancellation swallowed")
        } catch (_: CancellationException) { }
        assertTrue(shelf.save(empty, edited) { true })
        assertFalse(store().save(empty, review.add(listOf(2), listOf(3))!!) { true })
        assertEquals(edited, shelf.read())
        var checks = 0
        assertFalse(shelf.save(edited, review.add(listOf(0), listOf(0))!!) {
            if (++checks == 2) forgetEpisodeOrders(root.root, "account-one", "viewer-one")
            true
        })
        assertEquals(empty, shelf.read())
        assertTrue(root.root.walk().none { it.isFile })
    }

    @Test fun wrongCatalogueAndDamagedFilesCannotAuthorizeNewLinks() = runBlocking {
        val shelf = store()
        assertFalse(shelf.save(empty, edited.copy(stamp = "0".repeat(64))) { true })
        assertFalse(shelf.save(empty, edited.copy(links = edited.links + edited.links)) { true })
        assertTrue(shelf.save(empty, edited) { true })
        val file = root.root.walk().single { it.isFile }
        val bytes = file.readBytes()
        for (bad in listOf(bytes + 0, bytes.take(9).toByteArray(), bytes.clone().also { it[it.lastIndex] = 0x7f })) {
            Files.write(file.toPath(), bad)
            assertTrue(runCatching { shelf.read() }.isFailure)
            assertFalse(runCatching { shelf.save(empty, edited) { true } }.getOrDefault(false))
            assertArrayEquals(bad, file.readBytes())
        }
    }

    @Test fun aReconnectedStreamingOwnerCannotReadAReusedProfileSlot() = runBlocking {
        val a = EpisodeOrderStore(root.root, "account-one", "viewer-one", proof, "first-binding")
        val b = EpisodeOrderStore(root.root, "account-one", "viewer-one", proof, "replacement-binding")
        assertTrue(a.save(empty, edited) { true })
        assertEquals(empty, b.read())
        assertTrue(b.save(empty, edited) { true })
        forgetEpisodeOrders(root.root, "account-one", "viewer-one")
        assertEquals(empty, a.read())
        assertEquals(empty, b.read())
    }
}
