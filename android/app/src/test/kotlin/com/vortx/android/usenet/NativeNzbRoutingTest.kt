package com.vortx.android.usenet

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.engine.usenetPlaybackFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean

class NativeNzbRoutingTest {
    private val mirrors = listOf("https://one.invalid/api?nzb=token", "https://two.invalid/mirror")
    private val addon = listOf("nntps://addon:secret@one.invalid:563/5", "nntp://two.invalid:119/2")
    private val saved = listOf("nntps://saved:secret@three.invalid:563/6", "nntps://four.invalid:563/3")

    @Test fun `an exhausted blocked route explains the next action without exposing a login`() = runBlocking {
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 1)
        val row = UsenetProviderServer("old", "Old", "plain.example", 119, "login", "password", 2, false)
        val blocked = UsenetProviderRead.Available(owner, UsenetProviderServerList(servers = listOf(row)), 1)
        val unreadable = UsenetProviderRead.UnavailableOrCorrupt(owner, 1)
        for (read in listOf(null, blocked, unreadable)) {
            val supplied = if (read == null) listOf("nntp://login:password@plain.example:119/2") else emptyList()
            for (cached in listOf(null, emptySet(), setOf(mirrors.first()))) for (cloud in listOf(false, true)) {
                val failure = runCatching {
                    NativeNzbRouting.resolve(mirrors, supplied, emptyList(), cached, cloud,
                        savedLoginBlock = NativeNzbInputs.savedLoginBlock(read), isCurrent = { true },
                        local = { _, _ -> error("no eligible servers") },
                        torBox = { _, allowCreate -> assertFalse(allowCreate); null })
                }.exceptionOrNull()
                assertTrue(failure is NativeNzbTransport.Unavailable)
                val type = (failure as NativeNzbTransport.Unavailable).reason
                val message = usenetPlaybackFailure(failure).message.orEmpty()
                if (read == unreadable) {
                    assertEquals("provider_store_unavailable", type)
                    assertTrue(message.contains("could not be read") && message.contains("try again"))
                } else {
                    assertEquals("secure_login_required", type)
                    assertTrue(message.contains("TLS") && message.contains("Settings"))
                }
                assertFalse(message.contains("password") || message.contains("plain.example") || message.contains("token"))
                assertFalse(message.contains("TorBox"))
            }
        }
    }

    @Test fun `partial coverage preserves a real indexer refusal over missing or unknown results`() = runBlocking {
        val blocked = "nntp://u:p@old.invalid:119/4"
        for (first in listOf("nzb_indexer_http_403", "provider_timeout", NativeNzbTransport.MISSING_ON_EVERY_PROVIDER)) {
            val error = runCatching {
                NativeNzbRouting.resolve(mirrors, addon + blocked, saved, null, true, isCurrent = { true },
                    local = { _, providers ->
                        throw NativeNzbTransport.Unavailable(if (providers == addon) first else "missing_on_every_provider")
                    }, torBox = { _, allowCreate -> assertFalse(allowCreate); null })
            }.exceptionOrNull() as NativeNzbTransport.Unavailable
            assertEquals(if (first == NativeNzbTransport.MISSING_ON_EVERY_PROVIDER) "secure_login_required" else first,
                error.reason)
            val text = usenetPlaybackFailure(error).message.orEmpty()
            assertFalse(text.contains("any of your usenet providers"))
            if (first == "nzb_indexer_http_403") assertTrue(text.contains("indexer") && !text.contains("TorBox"))
        }
    }

    @Test fun `a blocked login never grants a cloud write or a global missing verdict across 100 transitions`() = runBlocking {
        val blocked = "nntp://u:secret@old.invalid:119/8"
        val combinations = listOf(
            listOf(blocked) to emptyList(),
            emptyList<String>() to listOf(blocked),
            (listOf(blocked) + addon) to saved,
            addon to (saved + blocked),
            (addon + blocked) to (listOf(blocked) + saved),
        )
        var transitions = 0
        for ((rawAddon, rawSaved) in combinations) {
            val expected = listOf(rawAddon, rawSaved).map { it - blocked }.filter { it.isNotEmpty() }
            for (reason in listOf("provider_timeout", "unsupported_archive", "article_missing", "nzb_indexer_http_403",
                NativeNzbTransport.MISSING_ON_EVERY_PROVIDER)) {
                for (cached in listOf(false, true)) for (reuse in listOf(false, true)) {
                    val calls = mutableListOf<List<String>>()
                    var cloud = 0
                    val result = try {
                        NativeNzbRouting.resolve(mirrors, rawAddon, rawSaved, if (cached) setOf(mirrors[1]) else null,
                            true, isCurrent = { true }, local = { _, providers ->
                                calls += providers
                                throw NativeNzbTransport.Unavailable(reason)
                            }, torBox = { url, allowCreate ->
                                cloud++
                                assertEquals(if (cached) mirrors[1] else mirrors[0], url)
                                assertFalse("a cache hint or failed subset is not consent to create", allowCreate)
                                if (reuse) "https://cloud.invalid/existing" else null
                            }, claimFallbackCreate = { error("no claim for a blocked login") })
                    } catch (failure: NativeNzbTransport.Unavailable) {
                        assertNotEquals(UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER, UsenetLocalFailure.of(failure.reason))
                        null
                    }
                    assertEquals(if (cached && reuse) emptyList() else expected, calls)
                    assertEquals(1, cloud)
                    assertEquals(reuse, result != null)
                    transitions++
                }
            }
        }
        assertEquals(100, transitions)
    }

    @Test fun `cached miss still uses eligible ordered providers and no plaintext login`() = runBlocking {
        for (identity in listOf("u:SECRET", "u", "%75%3ASECRET", ":SECRET", "")) {
            val blocked = "NnTp://$identity@old.invalid:119/8"
            val result = NativeNzbRouting.resolve(mirrors, listOf(blocked) + addon, saved, setOf(mirrors[0]), true,
                isCurrent = { true }, local = { _, providers ->
                    assertEquals(addon, providers)
                    NativeNzbPlayback("http://127.0.0.1:1/stream", AutoCloseable {})
                }, torBox = { _, allowCreate -> assertFalse(allowCreate); null })
            assertTrue(requireNotNull(result).isLocal)
        }
    }

    @Test fun `filtering a stored login or losing the store never creates cloud authority`() = runBlocking {
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 3)
        val secure = UsenetProviderServer("secure", "Example", "secure.invalid", 563, "u", "p", 4, true)
        val plain = secure.copy(id = "old", port = 119, useSSL = false)
        fun savedRead(vararg servers: UsenetProviderServer) = UsenetProviderRead.Available(
            owner, UsenetProviderServerList(servers = servers.toList()), 1)
        val unavailable = UsenetProviderRead.UnavailableOrCorrupt(owner, 1)
        assertNull(NativeNzbInputs.savedLoginBlock(UsenetProviderRead.Missing(owner, 1)))
        assertNull(NativeNzbInputs.savedLoginBlock(savedRead(plain.copy(enabled = false), secure)))
        for (read in listOf(unavailable, savedRead(plain), savedRead(plain, secure))) {
            val available = (read as? UsenetProviderRead.Available)?.servers?.servers.orEmpty()
            val usable = NativeNzbInputs.saved(available)
            assertEquals(if (secure in available) NativeNzbInputs.saved(listOf(secure)) else emptyList(), usable)
            for (cache in listOf(null, setOf(mirrors.first()))) {
                var checks = 0
                val result = NativeNzbRouting.resolve(mirrors, emptyList(), usable, cache, true,
                    savedLoginBlock = NativeNzbInputs.savedLoginBlock(read), isCurrent = { true },
                    local = { _, providers ->
                        assertEquals(usable, providers)
                        throw NativeNzbTransport.Unavailable("provider_timeout")
                    }, torBox = { _, allowCreate ->
                        checks++
                        assertFalse(allowCreate)
                        "https://cloud.invalid/existing"
                    }, claimFallbackCreate = { error("incomplete saved set") })
                assertEquals(1, checks)
                assertEquals("https://cloud.invalid/existing", result?.url)
            }
        }
    }

    @Test fun `legacy local fallback skips disabled or non TLS logins before its first attempt`() = runBlocking {
        val good = UsenetProviderServer(id = "secure", name = "Fixture", host = "example.invalid", port = 563,
            username = "u", password = "p", maxConnections = 3, useSSL = true)
        val providers = listOf(good.copy(id = "old", useSSL = false), good.copy(id = "off", enabled = false), good)
        assertEquals("secure", UsenetProviderFallbackPolicy.firstReady(providers, stillCurrent = { true }) { it.id })
    }

    @Test fun `addon then saved are complete ordered arrays and cloud is last`() = runBlocking {
        val calls = mutableListOf<List<String>>()
        val result = NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
            local = { urls, providers -> assertEquals(mirrors, urls); calls += providers; throw NativeNzbTransport.Unavailable() },
            torBox = { url, allowCreate ->
                assertEquals(mirrors.first(), url)
                assertFalse("own providers saved: cloud may only reuse an existing job", allowCreate)
                calls += listOf("cloud"); "https://cloud.invalid/media"
            })
        assertEquals(listOf(addon, saved, listOf("cloud")), calls)
        assertEquals("https://cloud.invalid/media", result?.url)
    }

    @Test fun `successful addon route never tries saved or cloud and transfers lease`() = runBlocking {
        var closed = 0
        val result = NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
            local = { _, providers -> assertEquals(addon, providers); NativeNzbPlayback("http://127.0.0.1:1/stream", AutoCloseable { closed++ }) },
            torBox = { _, _ -> fail("Unexpected cloud"); null })
        assertEquals(0, closed)
        requireNotNull(result).lease.close()
        assertEquals(1, closed)
    }

    @Test fun `positively cached TorBox mirror is selected without any local route`() = runBlocking {
        val result = NativeNzbRouting.resolve(mirrors, addon, saved, setOf(mirrors[1]), true, isCurrent = { true },
            local = { _, _ -> error("Cached cloud selection must not open native NNTP") },
            torBox = { url, allowCreate -> assertEquals(mirrors[1], url); assertTrue(allowCreate); "https://cloud.invalid/cached" })
        assertEquals("https://cloud.invalid/cached", result?.url)
    }

    @Test fun `uncached gate permits local but never cloud add`() = runBlocking {
        assertNull(NativeNzbRouting.resolve(mirrors, emptyList(), emptyList(), emptySet(), true,
            isCurrent = { true }, local = { _, _ -> error("No providers") }, torBox = { _, _ -> error("Not cache confirmed") }))
    }

    @Test fun `without saved providers the cloud fallback may start a download`() = runBlocking {
        var allowed: Boolean? = null
        NativeNzbRouting.resolve(mirrors, addon, emptyList(), null, true, isCurrent = { true },
            local = { _, _ -> throw NativeNzbTransport.Unavailable() },
            torBox = { _, allowCreate -> allowed = allowCreate; "https://cloud.invalid/media" })
        assertEquals(true, allowed)
    }

    @Test fun `own providers timing out let TorBox download this NZB once`() = runBlocking {
        val claimed = mutableSetOf<String>()
        val allowed = mutableListOf<Boolean>()
        repeat(2) {
            NativeNzbRouting.resolve(mirrors, emptyList(), saved, null, true, isCurrent = { true },
                claimFallbackCreate = { claimed.add(it) },
                local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
                torBox = { _, allowCreate -> allowed += allowCreate; "https://cloud.invalid/media" })
        }
        assertEquals("one TorBox download per NZB, never a second", listOf(true, false), allowed)
    }

    @Test fun `a play nobody tapped reuses a TorBox job but never starts a download`() = runBlocking {
        // Automatic picks and next-episode preparation pass no claim: the default refuses the one download.
        val allowed = mutableListOf<Boolean>()
        val result = NativeNzbRouting.resolve(mirrors, emptyList(), saved, null, true, isCurrent = { true },
            local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
            torBox = { _, allowCreate -> allowed += allowCreate; "https://cloud.invalid/existing-job" })
        assertEquals(listOf(false), allowed)
        assertEquals("https://cloud.invalid/existing-job", result?.url)
    }

    @Test fun `an indexer refusal never starts a TorBox download and says the indexer refused`() = runBlocking {
        var allowed: Boolean? = null
        val error = try {
            NativeNzbRouting.resolve(mirrors, emptyList(), saved, null, true, isCurrent = { true },
                claimFallbackCreate = { fail("An indexer refusal must not claim a TorBox download"); true },
                local = { _, _ -> throw NativeNzbTransport.Unavailable("nzb_indexer_error_code_501") },
                torBox = { _, allowCreate -> allowed = allowCreate; null })
            null
        } catch (error: NativeNzbTransport.Unavailable) { error }
        assertEquals(false, allowed)
        assertEquals("nzb_indexer_error_code_501", error?.reason)
        assertFalse("TorBox would fetch the same refused link", error?.torBoxNotTried ?: true)
        assertTrue(UsenetFailureMessages.forLocalReason(error!!.reason)!!.contains("download limit"))
    }

    @Test fun `a withheld TorBox leg without a job explains the local reason and that TorBox wasn't tried`() = runBlocking {
        val error = try {
            NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                claimFallbackCreate = { false },
                local = { _, _ -> throw NativeNzbTransport.Unavailable("nzb_segment_gap") },
                torBox = { _, allowCreate -> assertFalse(allowCreate); null })
            null
        } catch (error: NativeNzbTransport.Unavailable) { error }
        assertEquals("nzb_segment_gap", error?.reason)
        assertEquals(true, error?.torBoxNotTried)
        assertEquals(UsenetFailureMessages.forLocalReason("nzb_segment_gap") + " " + UsenetFailureMessages.TORBOX_NOT_TRIED,
            UsenetFailureMessages.forFailure(error!!))
    }

    @Test fun `failure classes and messages follow the engine's fixed codes`() {
        for (reason in listOf("provider_timeout", "timeout_35s", "nzb_segment_gap", "yenc_crc", "article_missing", "unsupported_archive"))
            assertTrue(reason, UsenetLocalFailure.cloudCanRecover(reason))
        for (reason in listOf("nzb_indexer_error", "nzb_indexer_http_429", "nzb_unreadable", "provider_unavailable", "unknown", null))
            assertFalse("$reason", UsenetLocalFailure.cloudCanRecover(reason))
        assertTrue(UsenetFailureMessages.forLocalReason("nzb_indexer_error_code_100")!!.contains("API key"))
        assertTrue(UsenetFailureMessages.forLocalReason("nzb_indexer_error_code_300")!!.contains("removed"))
        assertTrue(UsenetFailureMessages.forLocalReason("nzb_indexer_http_429")!!.contains("download limit"))
        assertTrue(UsenetFailureMessages.forLocalReason("nzb_claim_mismatch")!!.contains("incomplete or damaged"))
        assertTrue(UsenetFailureMessages.forLocalReason("provider_timeout")!!.contains("in time"))
        assertNull(UsenetFailureMessages.forLocalReason("unknown"))
        assertNull(UsenetFailureMessages.forFailure(NativeNzbTransport.Unavailable()))
    }

    @Test fun `add-on pattern alone is the second selection only when the add-on gave one`() {
        val strict = NativeNzbTransport.Selection(3, "/Naruto - 088/i", 2, 53)
        assertEquals(NativeNzbTransport.Selection(fileMustInclude = "/Naruto - 088/i"), strict.addonPatternOnly)
        assertNull(NativeNzbTransport.Selection(3, null, 2, 53).addonPatternOnly)
        assertNull(NativeNzbTransport.Selection(fileMustInclude = "/x/").addonPatternOnly)
    }

    @Test fun `file patterns accept bare and JavaScript forms`() {
        assertTrue(UsenetFilePattern.compile("/naruto - 088/i")!!.containsMatchIn("Naruto - 088.mkv"))
        assertFalse(UsenetFilePattern.compile("naruto")!!.containsMatchIn("Naruto.mkv"))
        assertTrue(UsenetFilePattern.compile("/a\\/b/")!!.containsMatchIn("x a/b y"))
        assertNull(UsenetFilePattern.compile("/x/q"))
        assertNull(UsenetFilePattern.compile("/x/ii"))
        assertNull(UsenetFilePattern.compile(""))
        assertNull(UsenetFilePattern.compile("/(/"))
    }

    @Test fun `owner change cancels pending resolve and never proceeds to saved or cloud`() = runBlocking {
        val active = AtomicBoolean(true)
        val entered = CompletableDeferred<Unit>()
        val released = CompletableDeferred<Unit>()
        val task = async {
            try {
                NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = active::get,
                    local = { _, providers ->
                        assertEquals(addon, providers); entered.complete(Unit)
                        try { awaitCancellation() } finally { released.complete(Unit) }
                    }, torBox = { _, _ -> error("Retired cloud request") })
            } catch (_: CancellationException) { null }
        }
        entered.await(); active.set(false)
        withTimeout(2_000) { released.await(); task.await() }
        Unit
    }

    @Test fun `late local result is closed when admission retires`() = runBlocking {
        var active = true
        var closed = 0
        try {
            NativeNzbRouting.resolve(mirrors, addon, saved, null, false, isCurrent = { active },
                local = { _, _ -> active = false; NativeNzbPlayback("local", AutoCloseable { closed++ }) },
                torBox = { _, _ -> error("No cloud") })
            fail("Retired result accepted")
        } catch (_: CancellationException) { }
        assertEquals(1, closed)
    }

    @Test fun `caller cancellation is terminal and never swallowed as provider fallback`() = runBlocking {
        var attempted = 0
        try {
            NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                local = { _, _ -> attempted++; throw CancellationException("fixture") },
                torBox = { _, _ -> error("Cancellation must not start cloud") })
            fail("Cancellation swallowed")
        } catch (_: CancellationException) { }
        assertEquals(1, attempted)
    }
}
