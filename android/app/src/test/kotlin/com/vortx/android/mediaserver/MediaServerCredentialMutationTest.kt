package com.vortx.android.mediaserver

import android.content.SharedPreferences
import java.lang.reflect.Proxy
import com.vortx.android.integrations.CredentialStoreAccess
import com.vortx.android.security.PersistentCredentialAvailability
import com.vortx.android.security.PersistentCredentialSnapshot
import java.util.UUID
import com.vortx.android.sync.SessionOwnerSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MediaServerCredentialMutationTest {

    private val serverId = UUID.fromString("00000000-0000-0000-0000-000000000001")
    private val tokenKey = "server-token"
    private val backupKey = "server-add-backup"
    private val plexKey = "plex-account-token"

    @Test
    fun `rollback restart restores prior server and existing plex account tokens`() {
        val store = RecordingStore(
            initial = mapOf(
                tokenKey to "prior-server-secret",
                plexKey to "prior-account-secret",
            ),
        )
        var journals = listOf(
            MediaServerAddJournal(serverId, MediaServerAddDisposition.ROLLBACK),
        )
        val events = mutableListOf("journal:rollback")
        val preparation = prepareMediaServerAddCredentials(
            store = store,
            tokenKey = tokenKey,
            backupKey = backupKey,
            token = "replacement-server-secret",
            plexAccountTokenKey = plexKey,
            plexAccountToken = "replacement-account-secret",
        ) as MediaServerAddCredentialPreparation.Ready

        assertTrue(store.set(preparation.values).also { events += "credentials" })
        assertEquals(listOf("journal:rollback", "credentials"), events)
        assertEquals("replacement-server-secret", store.confirmedString(tokenKey))
        assertEquals("prior-account-secret", store.confirmedString(plexKey))
        assertTrue(store.confirmedString(backupKey)?.contains("prior-server-secret") == true)
        assertTrue(store.confirmedString(backupKey)?.contains("prior-account-secret") == true)
        val restarted = store.restart()

        val remaining = resumeMediaServerAddJournals(
            journals = journals,
            resolveCredentials = { journal ->
                resolveMediaServerAddCredentials(
                    store = restarted,
                    tokenKey = tokenKey,
                    backupKey = backupKey,
                    plexAccountTokenKey = plexKey,
                    disposition = journal.disposition,
                )
            },
            publishRemaining = {
                journals = it
                true
            },
        )

        assertTrue(remaining.isEmpty())
        assertTrue(journals.isEmpty())
        assertEquals("prior-server-secret", restarted.confirmedString(tokenKey))
        assertNull(restarted.confirmedString(backupKey))
        assertEquals("prior-account-secret", restarted.confirmedString(plexKey))
    }

    @Test
    fun `committed journal restart discards backup without rolling back connected token`() {
        val store = RecordingStore(initial = mapOf(tokenKey to "prior-server-secret"))
        val preparation = prepareMediaServerAddCredentials(
            store = store,
            tokenKey = tokenKey,
            backupKey = backupKey,
            token = "connected-server-secret",
            plexAccountTokenKey = plexKey,
            plexAccountToken = "account-secret",
        ) as MediaServerAddCredentialPreparation.Ready
        assertTrue(store.set(preparation.values))
        val committed = MediaServerAddJournal(serverId, MediaServerAddDisposition.COMMITTED)
        val restarted = store.restart()

        assertTrue(
            resumeMediaServerAddJournals(
                journals = listOf(committed),
                resolveCredentials = { journal ->
                    resolveMediaServerAddCredentials(
                        store = restarted,
                        tokenKey = tokenKey,
                        backupKey = backupKey,
                        plexAccountTokenKey = plexKey,
                        disposition = journal.disposition,
                    )
                },
                publishRemaining = { true },
            ).isEmpty(),
        )

        assertEquals("connected-server-secret", restarted.confirmedString(tokenKey))
        assertEquals("account-secret", restarted.confirmedString(plexKey))
        assertNull(restarted.confirmedString(backupKey))
    }

    @Test
    fun `rollback restart clears plex account token inserted by interrupted add`() {
        val store = RecordingStore()
        val preparation = prepareMediaServerAddCredentials(
            store = store,
            tokenKey = tokenKey,
            backupKey = backupKey,
            token = "new-server-secret",
            plexAccountTokenKey = plexKey,
            plexAccountToken = "new-account-secret",
        ) as MediaServerAddCredentialPreparation.Ready
        assertTrue(store.set(preparation.values))
        assertEquals("new-account-secret", store.confirmedString(plexKey))
        assertTrue(store.confirmedString(backupKey)?.contains("\"owned\":true") == true)
        val restarted = store.restart()

        assertTrue(
            resolveMediaServerAddCredentials(
                store = restarted,
                tokenKey = tokenKey,
                backupKey = backupKey,
                plexAccountTokenKey = plexKey,
                disposition = MediaServerAddDisposition.ROLLBACK,
            ),
        )

        assertNull(restarted.confirmedString(tokenKey))
        assertNull(restarted.confirmedString(plexKey))
        assertNull(restarted.confirmedString(backupKey))
    }

    @Test
    fun `rejected atomic credential mutation retains prior values for journal replay`() {
        val store = RecordingStore(initial = mapOf(tokenKey to "prior-server-secret")).apply {
            rejectWrites = true
        }
        val preparation = prepareMediaServerAddCredentials(
            store = store,
            tokenKey = tokenKey,
            backupKey = backupKey,
            token = "replacement-server-secret",
            plexAccountTokenKey = plexKey,
            plexAccountToken = null,
        ) as MediaServerAddCredentialPreparation.Ready

        assertFalse(store.set(preparation.values))
        assertEquals("prior-server-secret", store.confirmedString(tokenKey))
        assertNull(store.confirmedString(backupKey))

        store.rejectWrites = false
        assertTrue(
            resolveMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey,
                backupKey = backupKey,
                plexAccountTokenKey = plexKey,
                disposition = MediaServerAddDisposition.ROLLBACK,
            ),
        )
        assertEquals("prior-server-secret", store.confirmedString(tokenKey))
    }

    @Test
    fun `existing plex account token is never overwritten by a server add`() {
        val store = RecordingStore(initial = mapOf(plexKey to "prior-account-secret"))
        val preparation = prepareMediaServerAddCredentials(
            store = store,
            tokenKey = tokenKey,
            backupKey = backupKey,
            token = "server-secret",
            plexAccountTokenKey = plexKey,
            plexAccountToken = "replacement-account-secret",
        ) as MediaServerAddCredentialPreparation.Ready

        assertEquals(
            setOf(backupKey, tokenKey),
            preparation.values.keys,
        )
        assertTrue(store.set(preparation.values))
        assertEquals("prior-account-secret", store.confirmedString(plexKey))
    }

    @Test
    fun `legacy rollback backup leaves unrelated plex account token untouched`() {
        val store = RecordingStore(
            initial = mapOf(
                tokenKey to "interrupted-server-secret",
                backupKey to """{"present":false}""",
                plexKey to "unrelated-account-secret",
            ),
        )

        assertTrue(
            resolveMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey,
                backupKey = backupKey,
                plexAccountTokenKey = plexKey,
                disposition = MediaServerAddDisposition.ROLLBACK,
            ),
        )

        assertNull(store.confirmedString(tokenKey))
        assertNull(store.confirmedString(backupKey))
        assertEquals("unrelated-account-secret", store.confirmedString(plexKey))
    }

    @Test
    fun `unavailable credential snapshot cannot prepare a mutation`() {
        val store = RecordingStore().apply { readsAvailable = false }

        assertEquals(
            MediaServerAddCredentialPreparation.Unavailable,
            prepareMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey,
                backupKey = backupKey,
                token = "server-secret",
                plexAccountTokenKey = plexKey,
                plexAccountToken = "account-secret",
            ),
        )
        assertTrue(store.writeAttempts.isEmpty())
    }

    @Test
    fun `orphaned encrypted backup blocks overwrite until recovery resolves it`() {
        val store = RecordingStore(initial = mapOf(backupKey to """{"present":false}"""))

        assertEquals(
            MediaServerAddCredentialPreparation.RecoveryPending,
            prepareMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey,
                backupKey = backupKey,
                token = "server-secret",
                plexAccountTokenKey = plexKey,
                plexAccountToken = null,
            ),
        )
        assertTrue(store.writeAttempts.isEmpty())
    }

    @Test fun accountSwitchRestartAndRollbackCannotCrossEncryptedCredentialNamespaces() {
        val a = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val b = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 2)
        val legacy = "vortx.mediaserver.$serverId.token"
        var store = RecordingStore(mapOf(legacy to "legacy"))
        fun link(account: SessionOwnerSnapshot.Account, value: String) {
            val keys = checkNotNull(MediaServerAccountKeys.forOwner(account))
            val write = prepareMediaServerAddCredentials(store, keys.token(serverId), keys.backup(serverId),
                value, keys.plexToken, "$value-account") as MediaServerAddCredentialPreparation.Ready
            assertTrue(store.set(write.values))
        }
        fun recover(account: SessionOwnerSnapshot.Account, disposition: MediaServerAddDisposition) {
            val keys = checkNotNull(MediaServerAccountKeys.forOwner(account))
            assertTrue(resolveMediaServerAddCredentials(store, keys.token(serverId), keys.backup(serverId),
                keys.plexToken, disposition))
        }
        link(a, "first")
        recover(a, MediaServerAddDisposition.COMMITTED)
        link(a, "interrupted")
        store = store.restart()
        assertNull(MediaServerAccountKeys.forOwner(SessionOwnerSnapshot.SignedOutLocal(7)))
        val kb = checkNotNull(MediaServerAccountKeys.forOwner(b))
        assertNull(store.confirmedString(kb.token(serverId)))
        assertNull(store.confirmedString(kb.plexToken))
        link(b, "second")
        recover(b, MediaServerAddDisposition.COMMITTED)
        store = store.restart()
        val restored = a.copy(generation = 17)
        recover(restored, MediaServerAddDisposition.ROLLBACK)
        val ka = checkNotNull(MediaServerAccountKeys.forOwner(restored))
        assertEquals("first", store.confirmedString(ka.token(serverId)))
        assertEquals("first-account", store.confirmedString(ka.plexToken))
        assertEquals("second", store.confirmedString(kb.token(serverId)))
        assertEquals("second-account", store.confirmedString(kb.plexToken))
        assertTrue(store.clear(kb.token(serverId)))
        assertEquals("first", store.confirmedString(ka.token(serverId)))
        assertEquals("legacy", store.confirmedString(legacy))
    }

    @Test fun restartingUnboundStorageCleansOnlyDurableRemovalsAfterInterruptedAdds() {
        val old = "vortx.mediaserver.$serverId.token"
        val survivor = UUID.randomUUID()
        val survivorKey = "vortx.mediaserver.$survivor.token"
        val backup = "vortx.mediaserver.$serverId.addRollback.previous"
        val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val bound = checkNotNull(MediaServerAccountKeys.forOwner(owner)).token(serverId)
        val record = MediaServerRecord(survivor, "Prior", MediaServerKind.PLEX, listOf("https://example.invalid"),
            "", null, 0, false)
        val store = RecordingStore(mapOf(old to "interrupted", survivorKey to "active", bound to "bound",
            backup to """{"present":true,"value":"prior"}"""))
        val pending = MediaServerAddJournal(serverId, MediaServerAddDisposition.ROLLBACK)
        var disk = MediaServerMetadataSnapshot(listOf(record), setOf(serverId, survivor), listOf(pending))
        var commit = false
        fun restart() {
            val metadata = ConfirmedMediaServerMetadata(
                { MediaServerMetadataRead.Available(disk) },
                { next -> if (commit) disk = next; commit },
            )
            MediaServerRepository.recoverUnboundJournals(metadata, store)
        }
        store.readsAvailable = false
        restart()
        assertTrue(store.writeAttempts.isEmpty())
        store.readsAvailable = true
        store.rejectWrites = true
        restart()
        assertEquals("interrupted", store.confirmedString(old))
        assertEquals(listOf(pending), disk.pendingAdds)
        store.rejectWrites = false
        restart()
        assertEquals("prior", store.confirmedString(old))
        assertEquals(listOf(pending), disk.pendingAdds)
        commit = true
        restart()
        assertNull(store.confirmedString(old))
        assertNull(store.confirmedString(backup))
        assertEquals("active", store.confirmedString(survivorKey))
        assertEquals("bound", store.confirmedString(bound))
        assertEquals(listOf(record), disk.records)
        assertEquals(setOf(survivor), disk.pendingRemovals)
        assertTrue(disk.pendingAdds.isEmpty())
        val writes = store.writeAttempts.size
        restart()
        assertEquals(writes, store.writeAttempts.size)
    }

    @Test fun restoredCredentialsBindExactAccountServerAndOrderedEndpointsEvenForAReusedId() {
        val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val keys = checkNotNull(MediaServerAccountKeys.forOwner(owner))
        val restarted = checkNotNull(MediaServerAccountKeys.forOwner(owner.copy(generation = 5)))
        val other = checkNotNull(MediaServerAccountKeys.forOwner(owner.copy(id = UUID.randomUUID().toString())))
        val original = MediaServerRecord(serverId, "Home", MediaServerKind.JELLYFIN,
            listOf("https://home.invalid/media", "https://spare.invalid"), "viewer", "machine", 7L, false)
        val saved = keys.boundCredential(original, "first")
        val store = RecordingStore(mapOf(keys.token(serverId) to saved)).restart()
        fun read(record: MediaServerRecord) = restarted.credentialFor(record, store.confirmedString(keys.token(serverId)))
        assertEquals("first", read(original.copy(name = "Renamed")))
        for (changed in listOf(
            original.copy(id = UUID.randomUUID()), original.copy(kind = MediaServerKind.EMBY),
            original.copy(userId = "changed"), original.copy(machineId = "changed"),
            original.copy(urls = listOf("https://other.invalid/media")),
            original.copy(urls = original.urls.reversed()),
            original.copy(urls = original.urls + "https://appended.invalid"),
            original.copy(urls = listOf("https://home.invalid:444/media", original.urls.last())),
            original.copy(urls = listOf("https://home.invalid/other", original.urls.last())),
        )) assertNull(read(changed))
        assertNull(other.credentialFor(original, saved))
        assertNull(restarted.credentialFor(original, "unbound-secret"))
        assertNull(restarted.credentialFor(original, null))
        val replacement = original.copy(userId = "replacement", urls = listOf("https://replacement.invalid"))
        val recovery = prepareMediaServerAddCredentials(store, keys.token(serverId), keys.backup(serverId),
            keys.boundCredential(replacement, "second"), keys.plexToken, null) as MediaServerAddCredentialPreparation.Ready
        store.rejectWrites = true
        assertFalse(store.set(recovery.values))
        assertEquals("first", read(original))
        assertNull(read(replacement))
        store.rejectWrites = false
        assertTrue(store.set(recovery.values))
        assertTrue(resolveMediaServerAddCredentials(store, keys.token(serverId), keys.backup(serverId), keys.plexToken,
            MediaServerAddDisposition.COMMITTED))
        assertEquals("second", read(replacement))
        assertNull(read(original))
    }

    @Test fun rejectedWriteCannotReachDiskViaAnotherAccountInTheSamePreferencesFile() {
        val shared = MediaServerMetadataWrites()
        assertTrue(shared.commit { true })
        assertFalse(shared.commit { false })
        var attempted = false
        assertFalse(shared.commit { attempted = true; true })
        assertFalse(attempted)
        assertTrue(MediaServerMetadataWrites().commit { true })
    }

    @Test fun coldMetadataRoundTripIsolatesBothJournalsAndNeverRewritesUnboundRecords() {
        val disk = mutableMapOf<String, Any>("records" to "[]")
        fun open(prefix: String): MediaServerRepository.MetadataFile {
            val pending = mutableMapOf<String, Any>()
            val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) {
                proxy, method, args ->
                when (method.name) {
                    "putString", "putStringSet" -> proxy.also { pending[args[0] as String] = args[1] }
                    "commit" -> true.also { disk.putAll(pending); pending.clear() }
                    else -> error("Unexpected editor method")
                }
            }
            val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) {
                _, method, args ->
                when (method.name) {
                    "edit" -> editor
                    "getString", "getStringSet" -> disk[args[0]] ?: args[1]
                    "contains" -> disk.containsKey(args[0])
                    else -> error("Unexpected preference method")
                }
            } as SharedPreferences
            return MediaServerRepository.MetadataFile(prefs, prefix)
        }
        val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val other = owner.copy(id = UUID.randomUUID().toString(), generation = 2)
        fun file(current: SessionOwnerSnapshot.Account) = open(checkNotNull(MediaServerAccountKeys.forOwner(current)).metadata)
        fun read(current: SessionOwnerSnapshot.Account) =
            (file(current).readMetadataSnapshot() as MediaServerMetadataRead.Available).snapshot
        val record = MediaServerRecord(serverId, "A", MediaServerKind.JELLYFIN,
            listOf("https://fixture.invalid/media"), "viewer", null, 1, false)
        val first = MediaServerMetadataSnapshot(listOf(record), setOf(UUID.randomUUID()),
            listOf(MediaServerAddJournal(serverId, MediaServerAddDisposition.COMMITTED)))
        val second = MediaServerMetadataSnapshot(listOf(record.copy(name = "B")), emptySet(), emptyList())
        assertTrue(file(owner).writeMetadataSnapshot(first))
        assertTrue(read(other).records.isEmpty())
        assertTrue(file(other).writeMetadataSnapshot(second))
        assertTrue(open("").writeMetadataSnapshot(second))
        assertEquals("[]", disk["records"])
        assertEquals(first, read(owner.copy(generation = 3)))
        assertEquals(second, read(other))
        assertTrue(disk.keys.none { owner.id in it || other.id in it })
    }

    private class RecordingStore(
        initial: Map<String, String> = emptyMap(),
    ) : CredentialStoreAccess {
        private val durable = initial.toMutableMap()
        val writeAttempts = mutableListOf<Map<String, String?>>()
        var rejectWrites = false
        var readsAvailable = true

        override fun string(key: String): String? = durable[key]

        override fun confirmedSnapshot(vararg keys: String): PersistentCredentialSnapshot =
            PersistentCredentialSnapshot(
                availability = if (readsAvailable) {
                    PersistentCredentialAvailability.AVAILABLE
                } else {
                    PersistentCredentialAvailability.UNAVAILABLE
                },
                values = keys.associateWith(durable::get),
            )

        override fun set(key: String, value: String?): Boolean = set(mapOf(key to value))

        override fun set(values: Map<String, String?>): Boolean {
            writeAttempts += LinkedHashMap(values)
            if (rejectWrites) return false
            values.forEach { (key, value) ->
                if (value == null) durable.remove(key) else durable[key] = value
            }
            return true
        }

        override fun clear(vararg keys: String): Boolean = set(keys.associateWith { null })

        fun restart(): RecordingStore = RecordingStore(durable)
    }
}
