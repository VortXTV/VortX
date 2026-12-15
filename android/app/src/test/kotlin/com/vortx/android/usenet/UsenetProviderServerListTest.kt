package com.vortx.android.usenet

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class UsenetProviderServerListTest {
    private fun documentWithUsage(value: Any, enabled: Boolean = true): UsenetProviderServerList? {
        val document = UsenetProviderServerList(servers = listOf(server("first", enabled = enabled), server("second"))).toJson()
        document.getJSONArray("servers").getJSONObject(0).put("automaticUse", value)
        if (value == "backup") {
            document.put("version", 3)
            document.getJSONArray("servers").getJSONObject(1).put("automaticUse", "unmetered")
        }
        return UsenetProviderServerList.decode(document.toString())
    }

    @Test fun restrictedMembershipNeverBecomesAnUnprotectedOrLookupRequest() = runTest {
        for (mode in listOf("blocked", "metered", "backup")) {
            val list = requireNotNull(documentWithUsage(mode))
            val read = UsenetProviderRead.Available(DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1), list, 2)
            assertEquals(2, list.enabledServers.size)
            assertFalse(NativeNzbInputs.cloudOnly(read, emptyList()))
            assertTrue(NativeNzbInputs.saved(list.servers).isEmpty())
            assertTrue(NativeNzbInputs.lookupServers(list.servers).isEmpty())
            assertEquals(null, list.firstEnabledCredentials)
            assertTrue(NativeNzbInputs.savedLoginBlock(read)?.message?.contains("Settings") == true)
            var attempts = 0
            val error = runCatching { UsenetProviderFallbackPolicy.firstReady(list.servers, { true }) { attempts++ } }.exceptionOrNull()
            assertTrue(error is UsenetProviderFallbackPolicy.NoEnabledProviders)
            assertEquals(0, attempts)
            val off = requireNotNull(documentWithUsage(mode, enabled = false))
            assertEquals("second.example", off.firstEnabledCredentials?.host)
            assertEquals(1, NativeNzbInputs.lookupServers(off.servers).size)
        }
    }

    @Test fun aBackupCannotBeReadFromAnEnvelopeThatMayIgnoreItsPolicy() {
        for (enabled in listOf(true, false)) {
            val list = requireNotNull(documentWithUsage("backup", enabled))
            val document = list.toJson()
            assertEquals(3, document.getInt("version"))
            assertEquals(list, UsenetProviderServerList.decode(document.toString()))
            assertEquals(null, UsenetProviderServerList.decode(document.put("version", 2).toString()))
        }
        val legacy = credentials("news.example").toJson().put("automaticUse", "backup")
        assertEquals(null, UsenetProviderServerList.decode(legacy.toString()))
    }

    @Test fun anEnabledBackupNeedsAPermittedPrimaryForPlaybackButNeverBlocksDisablingOrDeletingOne() {
        val list = requireNotNull(documentWithUsage("backup"))
        val (backup, primary) = list.servers
        assertFalse(NativeNzbInputs.needsBackupPrimary(list.servers))
        assertEquals(listOf("backup", "unmetered"),
            NativeNzbInputs.RestrictedSaved.from(list.servers)?.usage?.map { it.wire })
        for (rows in listOf(listOf(backup), listOf(backup, primary.copy(enabled = false)),
            listOf(backup, primary.copy(automaticUse = UsenetAutomaticUse.METERED)),
            listOf(backup, primary.copy(automaticUse = UsenetAutomaticUse.BLOCKED)),
            listOf(backup, primary.copy(host = "localhost")), listOf(backup, primary.copy(password = "x".repeat(1025))))) {
            val changed = list.copy(servers = rows)
            assertTrue(changed.canSaveOver(list.servers))
            assertEquals(changed, UsenetProviderServerList.decode(changed.toJson().toString()))
            assertTrue(NativeNzbInputs.needsBackupPrimary(rows))
            assertEquals(null, NativeNzbInputs.RestrictedSaved.from(rows))
            assertTrue(NativeNzbInputs.saved(rows).isEmpty())
        }
        val off = listOf(backup.copy(enabled = false))
        assertFalse(NativeNzbInputs.needsBackupPrimary(off))
        assertEquals(3, list.copy(servers = off).toJson().getInt("version"))
        assertEquals(null, NativeNzbInputs.RestrictedSaved.from(off + primary))
        assertEquals(NativeNzbInputs.saved(listOf(primary)), NativeNzbInputs.saved(off + primary))
    }

    @Test fun invalidSavedUsageCannotSilentlyEnableAnAccount() {
        for (bad in listOf(org.json.JSONObject.NULL, "", "METERED", "Backup", "backup ", "unknown", false, 1, org.json.JSONArray()))
            assertEquals(null, documentWithUsage(bad))
    }

    @Test fun encryptedUsageFollowsTheAccountThroughEditingAndReordering() {
        for (mode in listOf("blocked", "metered", "backup")) {
            val list = requireNotNull(documentWithUsage(mode))
            val row = list.servers.first()
            val edited = row.editedForTls("Updated", row.host, row.port, "", "", row.maxConnections)
            val saved = list.copy(servers = listOf(list.servers.last(), edited))
            val json = saved.toJson()
            val rows = json.getJSONArray("servers")
            assertEquals(3, json.getInt("version"))
            assertEquals("unmetered", rows.getJSONObject(0).get("automaticUse"))
            assertEquals(mode, rows.getJSONObject(1).opt("automaticUse"))
            assertEquals(saved, UsenetProviderServerList.decode(json.toString()))
        }
    }

    @Test fun onlyAnExplicitRemovalOfTheLastRestrictionReturnsToTheOlderReadableFormat() {
        for (mode in listOf(UsenetAutomaticUse.METERED, UsenetAutomaticUse.BLOCKED, UsenetAutomaticUse.BACKUP)) {
            val first = server("first").copy(automaticUse = mode)
            val second = server("second", enabled = false).copy(automaticUse = mode)
            val document = UsenetProviderServerList(servers = listOf(first, second))
            val restricted = document.toJson()
            assertEquals(3, restricted.getInt("version"))
            val saved = requireNotNull(UsenetProviderServerList.decode(restricted.toString()))
            assertEquals(document, saved)
            val unmetered = first.copy(automaticUse = UsenetAutomaticUse.UNMETERED)
            val disabledOnly = saved.copy(servers = listOf(unmetered, second))
            assertTrue(disabledOnly.canSaveOver(saved.servers))
            val disabled = disabledOnly.toJson()
            assertEquals(3, disabled.getInt("version"))
            assertEquals(mode.wire, disabled.getJSONArray("servers").getJSONObject(1).get("automaticUse"))
            val restored = requireNotNull(UsenetProviderServerList.decode(disabled.toString()))
            val ordinary = restored.copy(servers = listOf(unmetered, second.copy(automaticUse = UsenetAutomaticUse.UNMETERED)))
            assertTrue(ordinary.canSaveOver(restored.servers))
            val compatible = ordinary.toJson()
            assertEquals(2, compatible.getInt("version"))
            assertFalse(compatible.toString().contains("automaticUse"))
            assertEquals(ordinary, UsenetProviderServerList.decode(compatible.toString()))
        }
    }

    @Test fun aVersionThreeDocumentRequiresAnExactPolicyForEveryRow() {
        fun fixture() = UsenetProviderServerList(servers = listOf(server("sibling"),
            server("off", enabled = false).copy(automaticUse = UsenetAutomaticUse.METERED))).toJson().apply {
            put("version", 3)
            getJSONArray("servers").getJSONObject(0).put("automaticUse", "unmetered")
        }
        assertTrue(UsenetProviderServerList.decode(fixture().toString()) != null)
        for (index in 0..1) for (bad in listOf(null, org.json.JSONObject.NULL, "default", "METERED", "", 0, true,
            org.json.JSONArray(), org.json.JSONObject())) {
            val document = fixture()
            val row = document.getJSONArray("servers").getJSONObject(index)
            if (bad == null) row.remove("automaticUse") else row.put("automaticUse", bad)
            assertTrue(UsenetProviderServerList.decode(document.toString()) == null)
        }
        val exact = fixture().toString()
        assertTrue(UsenetProviderServerList.decode(exact.replace("\"version\":3", "\"version\":3.00000000000001")) == null)
        assertTrue(UsenetProviderServerList.decode(exact.replace("\"metered\"", "\"metered\",\"automaticUse\":\"unmetered\"")) == null)
    }

    @Test fun aPolicyDocumentCannotImplyTheLastRestrictionWasRemoved() {
        val original = UsenetProviderServerList(servers = listOf(server("one").copy(automaticUse = UsenetAutomaticUse.BLOCKED)))
        val document = original.toJson()
        document.getJSONArray("servers").getJSONObject(0).put("automaticUse", "unmetered")
        assertTrue(UsenetProviderServerList.decode(document.toString()) == null)
        document.put("servers", org.json.JSONArray())
        assertTrue(UsenetProviderServerList.decode(document.toString()) == null)
    }

    @Test fun repairablePlainRowsPreserveOrderWithoutHidingTheFirstEligibleLogin() {
        val blocked = server("old").copy(port = 119, useSSL = false)
        val off = server("off", enabled = false)
        val secure = server("secure")
        val original = UsenetProviderServerList(servers = listOf(blocked, off, secure))
        val decoded = requireNotNull(UsenetProviderServerList.decode(original.toJson().toString()))
        assertEquals(original, decoded)
        assertEquals(listOf("old", "secure"), decoded.enabledServers.map { it.id })
        assertEquals(secure.credentials, decoded.firstEnabledCredentials)
        assertFalse(decoded.enabledServers.first().isValid)
        assertFalse(UsenetProviderServerList.isValid(decoded))
        assertEquals(null, UsenetProviderServerList.decode(original.copy(servers = listOf(blocked, blocked)).toJson().toString()))
        for (bad in listOf(blocked.copy(username = ""), blocked.copy(password = ""), blocked.copy(host = "bad/path"),
            blocked.copy(port = 65536), blocked.copy(maxConnections = 101), blocked.copy(name = ""), blocked.copy(id = ""))) {
            val invalid = original.copy(servers = listOf(bad.copy(enabled = false), secure))
            assertEquals(null, UsenetProviderServerList.decode(invalid.toJson().toString()))
        }
    }

    @Test fun `owner transaction serializes concurrent snapshot and save without lock inversion`() {
        val credentialOwnerLock = Any()
        val documentLock = Any()
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, generation = 7)
        val start = CountDownLatch(2)
        val complete = CountDownLatch(2)
        val mutate: (DebridOwnerToken, () -> Boolean) -> Boolean = { _, mutation ->
            synchronized(credentialOwnerLock) { mutation() }
        }
        val operation = { label: String ->
            Thread {
                start.countDown()
                start.await()
                assertEquals(
                    label,
                    UsenetProviderOwnerTransaction.run(
                        owner = owner,
                        mutateCurrentOwner = mutate,
                        storeLock = documentLock,
                        rejected = { "rejected" },
                        operation = { label },
                    ),
                )
                complete.countDown()
            }.apply { isDaemon = true; start() }
        }

        operation("snapshot")
        operation("save")
        assertTrue("owner-then-document operations deadlocked", complete.await(2, TimeUnit.SECONDS))
    }

    @Test fun `legacy single credential migrates into stable server list`() {
        val legacy = credentials("one.example").toJson().toString()
        val decoded = requireNotNull(UsenetProviderServerList.decode(legacy))
        assertEquals(UsenetProviderServerList.CURRENT_VERSION, decoded.version)
        assertEquals(listOf(UsenetProviderServer.LEGACY_ID), decoded.servers.map { it.id })
        assertEquals("one.example", decoded.firstEnabledCredentials?.host)
    }

    @Test fun `versioned document preserves priority ids enabled state and secrets on round trip`() {
        val original = UsenetProviderServerList(servers = listOf(server("first"), server("second", enabled = false)))
        val decoded = requireNotNull(UsenetProviderServerList.decode(original.toJson().toString()))
        assertEquals(original, decoded)
        assertEquals(listOf("first"), decoded.enabledServers.map { it.id })
        assertFalse(decoded.toJson().toString().contains("<redacted>"))
    }

    @Test fun `edit keeps stable identity and adjacent fallbacks`() {
        val first = server("first")
        val second = server("second")
        val saved = UsenetProviderServerList(servers = listOf(first, second))
        val edited = saved.copy(servers = saved.servers.map { server ->
            if (server.id == first.id) server.editedForTls("Renamed", server.host, server.port, "", "", server.maxConnections)
            else server
        })
        assertEquals(listOf("first", "second"), edited.servers.map { it.id })
        assertEquals("secret-first", edited.servers.first().password)
        assertEquals(second, edited.servers.last())
        val changed = first.editedForTls("Renamed", "renamed.example", first.port, first.username, "", first.maxConnections)
        assertFalse(changed.isValid)
        assertTrue(changed.password.isEmpty())
        val confirmed = first.editedForTls("Renamed", "renamed.example", first.port, first.username, "replacement", first.maxConnections)
        assertTrue(confirmed.isValid)
        assertEquals(first.id, confirmed.id)
        assertEquals("replacement", confirmed.password)
    }

    @Test fun legacySaveTargetsTheSameEligibleRowAsLoadBeforeRepairingABlockedOnlyList() {
        val disabled = server("disabled", enabled = false)
        val plain = server("old").copy(useSSL = false, port = 119)
        val active = server("active")
        val other = server("other")
        val mixed = UsenetProviderServerList(servers = listOf(disabled, plain, active, other))
        assertEquals(active.credentials, mixed.firstEnabledCredentials)
        assertEquals(active, mixed.legacySaveTarget)
        val blockedOnly = mixed.copy(servers = listOf(disabled, plain))
        assertEquals(null, blockedOnly.firstEnabledCredentials)
        assertEquals(plain, blockedOnly.legacySaveTarget)
        assertEquals(disabled, mixed.copy(servers = listOf(disabled)).legacySaveTarget)
        assertEquals(null, mixed.copy(servers = emptyList()).legacySaveTarget)
    }

    @Test fun `nonempty corrupt or unsupported version never decodes as empty`() {
        assertEquals(null, UsenetProviderServerList.decode("not json"))
        assertEquals(null, UsenetProviderServerList.decode("""{"version":99,"servers":[]}"""))
        assertEquals(null, UsenetProviderServerList.decode("""{"version":2,"servers":[{"id":"x"}]}"""))
        assertEquals(null, UsenetProviderServerList.decode("{}"))
    }

    @Test fun `strict document rejects duplicate ids and invalid disabled records`() {
        val duplicate = UsenetProviderServerList(servers = listOf(server("same"), server("same", host = "two.example")))
        assertFalse(UsenetProviderServerList.isValid(duplicate))
        val invalidDisabled = server("off", enabled = false).copy(host = "https://not-a-host")
        assertFalse(UsenetProviderServerList.isValid(UsenetProviderServerList(servers = listOf(invalidDisabled))))
    }

    @Test fun `fallback tries enabled priority then second server and leaves cloud to caller`() = runTest {
        val attempts = mutableListOf<String>()
        val result = UsenetProviderFallbackPolicy.firstReady(
            servers = listOf(server("first"), server("disabled", enabled = false), server("second")),
            stillCurrent = { true },
        ) { candidate ->
            attempts += candidate.id
            if (candidate.id == "first") error("first unavailable")
            "native-prefix"
        }
        assertEquals("native-prefix", result)
        assertEquals(listOf("first", "second"), attempts)
    }

    @Test fun `owner or config switch cancels instead of accepting stale server result`() = runTest {
        var current = true
        val failure = assertThrows(CancellationException::class.java) {
            kotlinx.coroutines.runBlocking {
                UsenetProviderFallbackPolicy.firstReady(listOf(server("only")), { current }) {
                    current = false
                    "late-result"
                }
            }
        }
        assertTrue(failure.message.orEmpty().contains("changed"))
    }

    @Test fun `post attempt owner switch discards the newly ready value before cancellation`() = runTest {
        var current = true
        var discarded: String? = null
        val failure = assertThrows(CancellationException::class.java) {
            kotlinx.coroutines.runBlocking {
                UsenetProviderFallbackPolicy.firstReady(
                    servers = listOf(server("only")),
                    stillCurrent = { current },
                    discard = { value: String -> discarded = value; Unit },
                ) {
                    current = false
                    "registered-loopback"
                }
            }
        }
        assertEquals("registered-loopback", discarded)
        assertTrue(failure.message.orEmpty().contains("changed"))
    }

    @Test fun `all disabled has meaningful typed readiness failure`() = runTest {
        assertThrows(UsenetProviderFallbackPolicy.NoEnabledProviders::class.java) {
            kotlinx.coroutines.runBlocking {
                UsenetProviderFallbackPolicy.firstReady(listOf(server("off", enabled = false)), { true }) { "never" }
            }
        }
    }

    private fun credentials(host: String) = UsenetProviderCredentials(host, 563, "user", "secret", 4, true)
    private fun server(id: String, host: String = "$id.example", enabled: Boolean = true) = UsenetProviderServer(
        id = id, name = id, host = host, port = 563, username = "user-$id", password = "secret-$id",
        maxConnections = 4, useSSL = true, enabled = enabled,
    )
}
