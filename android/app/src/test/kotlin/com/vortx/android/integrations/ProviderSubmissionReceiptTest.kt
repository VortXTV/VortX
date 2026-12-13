package com.vortx.android.integrations

import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.UUID
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread
import org.junit.Assert.*
import org.junit.Test

class ProviderSubmissionReceiptTest {
    private val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
    private val profile = UUID.randomUUID().toString()
    private val release = "a".repeat(64)
    private val time = 1_800_000_000_000L
    private val service = "torBox"
    private val store = FakeCredentialStore()
    private val vault = NativeProviderVault(store)
    private val record = vault.load(owner).also {
        it.edit(mapOf(service to "private-fixture-value"))
        vault.commit(owner, it)
    }
    private fun take(v: NativeProviderVault = vault, now: Long = time, key: String = release,
                     selected: String = profile, value: NativeProviderCredentials = record) =
        v.reserveSubmission(owner, value, service, selected, key, now)

    @Test fun receiptSurvivesColdReopenWithoutJoiningTheSyncDocumentOrContainingPrivateFields() {
        val before = record.encoded()
        assertTrue(take())
        val slot = store.lastSnapshotKeys.single()
        val proof = checkNotNull(store.string(slot))
        assertFalse(listOf(profile, owner.id, "private-fixture-value", release).any { it in proof || it in slot })
        val cold = NativeProviderVault(store.reopen())
        val current = cold.load(owner)
        assertEquals(before, current.encoded())
        repeat(10) { assertFalse(take(cold, time + it, value = current)) }
        assertFalse(take(cold, time - 1, key = "b".repeat(64), value = current))
        assertTrue(take(cold, time + 300_000, value = current))
    }

    @Test fun reservationSeparatesProfileFileAndCredentialEventsIncludingSameValueABA() {
        assertTrue(take())
        assertTrue(take(selected = UUID.randomUUID().toString()))
        assertTrue(take(key = "e".repeat(64)))
        assertFalse(take())
        record.edit(mapOf(service to "private-fixture-value"))
        vault.commit(owner, record)
        assertTrue(take())
        assertFalse(take(selected = ""))
    }

    @Test fun unavailableCorruptFullOrUnconfirmedStorageNeverAuthorizesASubmission() {
        store.persistentAvailable = false
        assertFalse(take())
        store.persistentAvailable = true
        store.rejectWrites = true
        assertFalse(take())
        store.rejectWrites = false
        assertTrue(take())
        val slot = store.lastSnapshotKeys.single()
        store.set(slot, "corrupt")
        assertFalse(take())
        store.clear(slot)
        repeat(128) { assertTrue(take(key = it.toString(16).padStart(64, '0'))) }
        assertFalse(take())
        assertTrue(take(now = time + 300_000))
        val liar = object : CredentialStoreAccess by store {
            override fun replaceConfirmed(expected: Map<String, String?>, updates: Map<String, String?>) = true
        }
        assertFalse(take(NativeProviderVault(liar), now = time + 600_000))
    }

    @Test fun twoCompetingCallersCanReserveOnlyOnce() {
        val start = CountDownLatch(1)
        val results = BooleanArray(4)
        val threads = results.indices.map { i -> thread {
            start.await()
            results[i] = take(NativeProviderVault(store))
        } }
        start.countDown()
        threads.forEach { it.join() }
        assertEquals(1, results.count { it })
    }
}
