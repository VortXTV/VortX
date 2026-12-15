package com.vortx.android.party

import com.vortx.android.sync.SessionOwnerSnapshot
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

/** A fresh store instance simulates a fresh process. Only the encrypted record crosses that boundary. */
@OptIn(ExperimentalCoroutinesApi::class)
class WatchPartyHostStoreTest {
    private val viewer = SessionAuth().owner()
    private val account = SessionOwnerSnapshot.Account(viewer.accountId, viewer.ownerEpoch)

    private class TestDisk : WatchPartyHostStore.Disk {
        val key = SecretKeySpec(ByteArray(32) { it.toByte() }, "AES")
        var bytes: ByteArray? = null
        var unavailable = false
        override fun read(scope: String): WatchPartyHostStore.Ticket? {
            check(!unavailable)
            return bytes?.let { WatchPartyHostSeal.open(scope, key, it) }
        }
        override fun write(scope: String, ticket: WatchPartyHostStore.Ticket) {
            check(!unavailable)
            bytes = WatchPartyHostSeal.seal(scope, key, ticket)
        }
        override fun clear() { bytes = null }
    }

    @Test fun sealedRecordIsBoundToTheViewerTitleAndAccountEvenAfterRestart() = runTest {
        val disk = TestDisk()
        fun store() = WatchPartyHostStore(backgroundScope, disk) { SessionValues.epoch + testScheduler.currentTime }
        val original = store()
        original.follow(account)
        val ticket = original.save(viewer, SessionValues.handle, SessionValues.expiresAt)
        runCurrent()
        val bytes = checkNotNull(disk.bytes)
        for (value in listOf(SessionValues.handle, viewer.accountId, viewer.profileId, viewer.titleToken)) {
            assertFalse(bytes.toString(Charsets.ISO_8859_1).contains(value))
            assertFalse(ticket.toString().contains(value))
        }
        val recovered = store()
        recovered.follow(account)
        runCurrent()
        assertEquals(SessionValues.handle, recovered.find(viewer)?.handle)
        assertEquals(SessionValues.expiresAt, recovered.find(viewer)?.expiresAtMs)
        assertNull(recovered.find(viewer.copy(profileId = "other")))
        assertNull(recovered.find(viewer.copy(titleToken = "X".repeat(43))))
        assertNull(recovered.find(viewer.copy(ownerEpoch = 2)))
        assertNotNull(recovered.find(viewer.copy(sourceRevision = 55, profileLifetime = Any())))
        assertTrue(runCatching { WatchPartyHostSeal.open("another-account", disk.key, bytes) }.isFailure)
        bytes[bytes.lastIndex] = (bytes.last().toInt() xor 1).toByte()
        val tampered = store()
        tampered.follow(account)
        runCurrent()
        assertNull(tampered.find(viewer))
        assertNull(disk.bytes)
    }

    @Test fun latestOnlyAndDelayedClearCannotRetireANewerHost() = runTest {
        val disk = TestDisk()
        val store = WatchPartyHostStore(backgroundScope, disk) { SessionValues.epoch + testScheduler.currentTime }
        val old = store.save(viewer, SessionValues.handle, SessionValues.expiresAt)
        val next = viewer.copy(titleToken = "X".repeat(43))
        val latest = store.save(next, "L".repeat(32), SessionValues.expiresAt)
        store.forget(old)
        runCurrent()
        assertNull(store.find(viewer))
        assertSame(latest, store.find(next))
        assertNotNull(disk.bytes)
        store.forget(latest)
        runCurrent()
        assertNull(disk.bytes)
    }

    @Test fun signOutAndAccountChangesEraseTheReservationEvenAcrossAnOwnerAba() = runTest {
        val disk = TestDisk()
        val store = WatchPartyHostStore(backgroundScope, disk) { SessionValues.epoch }
        for (change in listOf(SessionOwnerSnapshot.SignedOutLocal(2), account.copy(generation = 3),
            SessionOwnerSnapshot.Account("12345678-1234-1234-1234-123456789ddd", 2))) {
            store.save(viewer, SessionValues.handle, SessionValues.expiresAt)
            runCurrent()
            assertNotNull(disk.bytes)
            store.follow(change)
            assertNull(store.save(viewer, SessionValues.handle, SessionValues.expiresAt))
            store.follow(account)
            runCurrent()
            assertNull(store.find(viewer))
            assertNull(disk.bytes)
        }
    }

    @Test fun hardExpiryClearsDiskAndKeystoreFailureNeverFallsBackToPlaintext() = runTest {
        val disk = TestDisk()
        val store = WatchPartyHostStore(backgroundScope, disk) { SessionValues.epoch + testScheduler.currentTime }
        store.save(viewer, SessionValues.handle, SessionValues.epoch + 1000)
        runCurrent(); assertNotNull(disk.bytes)
        advanceTimeBy(1_000); runCurrent()
        assertNull(store.find(viewer))
        assertNull(disk.bytes)
        disk.unavailable = true
        val latest = store.save(viewer, "A".repeat(32), SessionValues.expiresAt)
        runCurrent()
        assertSame(latest, store.find(viewer))
        assertNull(disk.bytes)
    }
}
