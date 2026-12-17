package com.vortx.android.usenet

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.claimProviderPlay
import com.vortx.android.debrid.withProviderPlay
import com.vortx.android.engine.usenetPlaybackFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean

class NativeNzbRoutingTest {
    private val mirrors = listOf("https://one.invalid/api?nzb=token", "https://two.invalid/mirror")
    private val addon = listOf("nntps://addon:secret@one.invalid:563/5", "nntp://two.invalid:119/2")
    private val saved = listOf("nntps://saved:secret@three.invalid:563/6", "nntps://four.invalid:563/3")

    private fun withExplicitPlay(action: suspend () -> Unit) = runBlocking { withProviderPlay({ true }, action) }

    @Test fun selectionAndPatternRetrySpendOneMonotonicBudgetAndOnlyTheTerminalReplyCounts() = runBlocking {
        var nanos = Long.MAX_VALUE - 10_000_000L
        val budget = NativeNzbRouting.LocalBudget { nanos }
        val strict = NativeNzbTransport.Selection(3, "episode", 1, 2)
        val attempts = mutableListOf<Pair<NativeNzbTransport.Selection, Long>>()
        val heard = mutableListOf<NativeNzbTransport.ReleaseReport>()
        val report = NativeNzbTransport.releaseReport(502, """{"error":"missing_on_every_provider","postHash":"${"a".repeat(64)}"}""")
        val result = budget.select(strict, protectedLocal = false, report = { heard += it }) { selection, remaining, release ->
            attempts += selection to remaining
            if (selection == strict) {
                nanos += 21_555_000_001L
                release(report)
                throw NativeNzbTransport.SelectionUnmatched()
            }
            NativeNzbPlayback("ok", AutoCloseable {}, selectedFileIdx = selection.fileIdx)
        }
        assertEquals("ok", result.url)
        assertEquals(null, result.selectedFileIdx)
        assertTrue(heard.isEmpty())
        assertEquals(listOf(strict to 35_000L, strict.addonPatternOnly to 13_444L), attempts)
        assertEquals(35_000L, NativeNzbRouting.LocalBudget { nanos }.remainingMs())
        assertEquals(7L, NativeNzbRouting.LocalBudget(7L) { nanos }.remainingMs())
        assertEquals(35_000L, NativeNzbRouting.LocalBudget(Long.MAX_VALUE) { nanos }.remainingMs())
        nanos -= 22_000_000_000L
        assertEquals(0L, budget.remainingMs())
    }

    @Test fun onlyACorrelatedInTimeMissingReplyCanContributeNegativeEvidence() = runBlocking {
        val missing = NativeNzbTransport.ReleaseReport("a".repeat(64), missingOnEveryProvider = true, opened = false)
        for (failure in listOf(engineFailure(), engineFailure(hash = "b".repeat(64)), engineFailure(admitted = false),
            NativeNzbTransport.Unavailable("provider_timeout"))) {
            val heard = mutableListOf<NativeNzbTransport.ReleaseReport>()
            val actual = runCatching {
                NativeNzbRouting.LocalBudget().select(NativeNzbTransport.Selection(), true, { heard += it }) { _, _, release ->
                    release(missing)
                    throw failure
                }
            }.exceptionOrNull()
            assertSame(failure, actual)
            assertEquals(if (failure.coveredPost == missing.postHash) listOf(missing) else emptyList(), heard)
        }
    }

    @Test fun shorterOuterDeadlineCancelsEvenWhenTheLocalClockHasTimeLeft() = kotlinx.coroutines.test.runTest {
        var submissions = 0
        val result = kotlinx.coroutines.withTimeoutOrNull(50L) {
            NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                local = { _, _ ->
                    NativeNzbRouting.LocalBudget { 0L }.select(NativeNzbTransport.Selection(1, "episode"), true,
                        { fail("Canceled release evidence") }) { _, _, _ ->
                        submissions++
                        awaitCancellation()
                    }
                },
                torBox = { _, _ -> fail("Caller deadline cannot start a cloud fallback"); null })
        }
        assertNull(result)
        assertEquals(1, submissions)
    }

    @Test fun aLateSelectionCannotRetryPublishOrAuthorizePaidRecovery() = withExplicitPlay {
        val strict = NativeNzbTransport.Selection(1, "episode")
        for (outcome in listOf("retry", "missing", "opened", "cancel")) {
            var now = 0L
            var calls = 0
            var closes = 0
            val budget = NativeNzbRouting.LocalBudget { now }
            val failure = runCatching {
                NativeNzbRouting.resolve(mirrors, emptyList(), saved, null, true, isCurrent = { true },
                    local = { _, _ ->
                        budget.select(strict, false, { fail("Late release evidence") }) { _, _, release ->
                            calls++
                            now = 34_999_999_999L
                            release(NativeNzbTransport.releaseReport(502,
                                """{"error":"missing_on_every_provider","postHash":"${"a".repeat(64)}"}"""))
                            when (outcome) {
                                "retry" -> throw NativeNzbTransport.SelectionUnmatched()
                                "missing" -> throw engineFailure()
                                "cancel" -> throw CancellationException("caller")
                                else -> NativeNzbPlayback("late", AutoCloseable { closes++ })
                            }
                        }
                    },
                    claimFallbackCreate = { fail("No coverage"); true },
                    torBox = { _, create -> assertFalse(create); null })
            }.exceptionOrNull()
            if (outcome == "cancel") assertTrue(failure is CancellationException)
            else {
                assertTrue(failure is NativeNzbTransport.Unavailable)
                assertNull((failure as NativeNzbTransport.Unavailable).coveredPost)
                assertNotEquals(NativeNzbTransport.MISSING_ON_EVERY_PROVIDER, failure.reason)
            }
            assertEquals(1, calls)
            assertEquals(if (outcome == "opened") 1 else 0, closes)
        }
    }

    @Test fun restrictedAccountsNeverProveAbsenceOrConsentToAPaidFallback() = withExplicitPlay {
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 1)
        val normal = UsenetProviderServer("one", "One", "news.example", 563, "name", "pass", 4, true)
        for (mode in listOf(UsenetAutomaticUse.METERED, UsenetAutomaticUse.BLOCKED, UsenetAutomaticUse.BACKUP)) {
            val withheld = normal.copy(id = "two", automaticUse = mode)
            for (rows in listOf(listOf(withheld), listOf(normal, withheld), listOf(withheld, normal.copy(useSSL = false)),
                listOf(normal.copy(password = "x".repeat(1025)), withheld))) {
                val read = UsenetProviderRead.Available(owner, UsenetProviderServerList(servers = rows), 1)
                val restricted = NativeNzbInputs.RestrictedSaved.from(rows)
                assertEquals(normal in rows, restricted != null)
                for (cached in listOf(null, setOf(mirrors.first()))) for (reuse in listOf(false, true)) {
                    val result = runCatching {
                        NativeNzbRouting.resolve(mirrors, addon, restricted?.servers.orEmpty(), cached, true,
                            isCurrent = { true }, savedLoginBlock = NativeNzbInputs.savedLoginBlock(read), protectedLocal = true,
                            local = { _, _ -> throw engineFailure() },
                            claimFallbackCreate = { fail("A restricted account leaves coverage incomplete"); true },
                            torBox = { _, create -> assertFalse(create); "existing".takeIf { reuse } })
                    }
                    if (reuse) assertEquals("existing", result.getOrThrow()?.url)
                    else {
                        val failure = result.exceptionOrNull() as NativeNzbTransport.Unavailable
                        assertNull(failure.coveredPost)
                        assertTrue(UsenetFailureMessages.forFailure(failure)?.contains("Settings") == true)
                    }
                }
            }
        }
    }

    @Test fun `an exhausted blocked route explains the next action without exposing a login`() = withExplicitPlay {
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

    @Test fun `partial coverage preserves a real indexer refusal over missing or unknown results`() = withExplicitPlay {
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

    @Test fun `a blocked login never grants a cloud write or a global missing verdict across 100 transitions`() = withExplicitPlay {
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

    @Test fun `cached miss still uses eligible ordered providers and no plaintext login`() = withExplicitPlay {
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

    @Test fun `filtering a stored login or losing the store never creates cloud authority`() = withExplicitPlay {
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

    @Test fun `a saved login the transport cannot represent preserves backups and reuse but never coverage`() = withExplicitPlay {
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 3)
        val good = UsenetProviderServer("good", "Good", "news.invalid", 563, "login", "password", 2, true)
        for (bad in listOf(good.copy(id = "large", password = "x".repeat(1025)),
            good.copy(id = "multi", password = "é".repeat(520)),
            good.copy(id = "control", username = "invalid\nuser"),
            good.copy(id = "denied", host = "127.0.0.1"))) {
            val configured = listOf(bad, good)
            val read = UsenetProviderRead.Available(owner, UsenetProviderServerList(servers = configured), 1)
            val ordered = NativeNzbInputs.saved(configured)
            assertEquals(NativeNzbInputs.saved(listOf(good)), ordered)
            assertTrue(NativeNzbInputs.lookupServers(configured).isEmpty())
            assertEquals("good", UsenetProviderFallbackPolicy.firstReady(configured, stillCurrent = { true }) { it.id })
            val result = NativeNzbRouting.resolve(mirrors, emptyList(), ordered, null, true,
                savedLoginBlock = NativeNzbInputs.savedLoginBlock(read), isCurrent = { true },
                local = { _, providers -> assertEquals(ordered, providers); throw engineFailure() },
                claimFallbackCreate = { fail("incomplete saved list"); true },
                torBox = { _, allow -> assertFalse(allow); "https://cloud.invalid/reuse" })
            assertEquals("https://cloud.invalid/reuse", result?.url)
            val disabled = read.copy(servers = UsenetProviderServerList(servers = listOf(bad.copy(enabled = false), good)))
            assertNull(NativeNzbInputs.savedLoginBlock(disabled))
            assertEquals(ordered, NativeNzbInputs.lookupServers(disabled.servers.servers))
        }
    }

    @Test fun omittedConfiguredRouteNeverTurnsACacheMissOrCoveredFailureIntoPaidAuthority() = withExplicitPlay {
        for (cached in listOf(null, setOf(mirrors.first()))) for (remaining in listOf(emptyList(), saved)) {
            var cloudCalls = 0
            val result = NativeNzbRouting.resolve(mirrors, emptyList(), remaining, cached, true, isCurrent = { true },
                allLocalRoutes = false,
                local = { _, providers ->
                    assertEquals(saved, providers)
                    throw engineFailure()
                },
                torBox = { _, allowCreate ->
                    cloudCalls++
                    assertFalse(allowCreate)
                    "https://cloud.invalid/existing"
                },
                claimFallbackCreate = { error("a partial plan cannot claim a creation") })
            assertEquals(1, cloudCalls)
            assertEquals("https://cloud.invalid/existing", result?.url)
        }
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

    @Test fun `positively cached TorBox mirror is reused without any local route or create`() = withExplicitPlay {
        val result = NativeNzbRouting.resolve(mirrors, addon, saved, setOf(mirrors[1]), true, isCurrent = { true },
            local = { _, _ -> error("Cached cloud selection must not open native NNTP") },
            torBox = { url, allowCreate -> assertEquals(mirrors[1], url); assertFalse(allowCreate); "https://cloud.invalid/cached" })
        assertEquals("https://cloud.invalid/cached", result?.url)
    }

    @Test fun `uncached gate permits local but never cloud add`() = runBlocking {
        assertNull(NativeNzbRouting.resolve(mirrors, emptyList(), emptyList(), emptySet(), true,
            isCurrent = { true }, local = { _, _ -> error("No providers") }, torBox = { _, _ -> error("Not cache confirmed") }))
    }

    @Test fun `an unknown add-on failure never authorises a download`() = withExplicitPlay {
        var allowed: Boolean? = null
        NativeNzbRouting.resolve(mirrors, addon, emptyList(), null, true, isCurrent = { true },
            local = { _, _ -> throw NativeNzbTransport.Unavailable() },
            torBox = { _, allowCreate -> allowed = allowCreate; "https://cloud.invalid/media" })
        assertEquals(false, allowed)
    }

    @Test fun `only a cloud-only route can create from a cache badge and a reuse miss retries the original arrays`() = withExplicitPlay {
        for (protected in listOf(false, true)) for (cached in listOf(null, setOf(mirrors[1]))) {
            val result = NativeNzbRouting.resolve(mirrors, emptyList(), emptyList(), cached, true,
                protectedLocal = protected, isCurrent = { true }, local = { _, _ -> error("no providers") },
                torBox = { _, create -> assertTrue(create); "https://cloud.invalid/explicit" })
            assertEquals("https://cloud.invalid/explicit", result?.url)
        }
        for (protected in listOf(false, true)) for (own in listOf(emptyList(), saved)) {
            val seen = mutableListOf<List<String>>()
            val original = addon + addon.first()
            val result = NativeNzbRouting.resolve(mirrors, original, own, setOf(mirrors[1]), true,
                isCurrent = { true }, protectedLocal = protected,
                torBox = { _, create -> assertFalse(create); seen += listOf("reuse"); null },
                local = { _, servers ->
                    seen += servers
                    if (servers == original && own.isNotEmpty()) throw NativeNzbTransport.Unavailable("invalid_request")
                    NativeNzbPlayback("http://127.0.0.1:1/stream", AutoCloseable {})
                })
            assertEquals(listOf(listOf("reuse"), original, own).filter { it.isNotEmpty() }, seen)
            assertTrue(requireNotNull(result).isLocal)
            result.lease.close()
        }
    }

    @Test fun `an earlier denial or unverifiable attempt survives a later missing answer`() = withExplicitPlay {
        for (protected in listOf(false, true)) for (first in listOf(null, "unknown", "provider_unavailable",
            "invalid_request", "nzb_indexer_http_403", "timeout_35s", "provider_timeout", "article_missing_extra")) {
            var checks = 0
            val failure = runCatching {
                NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                    protectedLocal = protected, local = { _, servers ->
                        throw NativeNzbTransport.Unavailable(if (servers == addon) first else "missing_on_every_provider")
                    }, torBox = { _, allow -> checks++; assertFalse(allow); null },
                    claimFallbackCreate = { fail("no claim for $first"); true })
            }.exceptionOrNull()
            assertTrue("$first: $failure", failure is NativeNzbTransport.Unavailable)
            val reason = (failure as NativeNzbTransport.Unavailable).reason
            assertNotEquals(UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER, UsenetLocalFailure.of(reason))
            if (first == "nzb_indexer_http_403") assertEquals(first, reason)
            assertEquals(1, checks)
        }
    }

    @Test fun `a refused host cannot become coverage or erase an eligible duplicate backup`() = withExplicitPlay {
        val secure = addon.first()
        val accepted = listOf(secure, secure)
        for (host in listOf("127.0.0.1", "localhost", "10.1.2.3", "[::1]")) {
            val configured = accepted + "nntps://$host:563/3"
            val attempted = mutableListOf<List<String>>()
            val reply = NativeNzbRouting.resolve(mirrors, configured, saved, null, true,
                isCurrent = { true }, local = { _, servers ->
                    attempted += servers
                    throw NativeNzbTransport.Unavailable("missing_on_every_provider")
                }, claimFallbackCreate = { fail("the original set was not admitted"); true },
                torBox = { _, allow -> assertFalse(allow); "https://cloud.invalid/owned" })
            assertEquals(listOf(accepted, saved), attempted)
            assertEquals("https://cloud.invalid/owned", reply?.url)
            assertTrue(NativeNzbTransport.outcomeLookup(mirrors, emptyList(), configured).servers.isEmpty())
        }
    }

    private fun engineFailure(status: Int = 502, code: String = "missing_on_every_provider",
        hash: String? = "a".repeat(64), admitted: Boolean = true) = NativeNzbTransport.engineFailure(
        status, JSONObject().put("error", code).put("postHash", hash), admitted)

    @Test fun `a provider edit during the existing job read revokes every kind of cloud write`() = runBlocking {
        for (protected in listOf(false, true)) for (own in listOf(emptyList(), saved)) {
            for (cached in if (own.isEmpty()) listOf(null, setOf(mirrors.first())) else listOf(null)) {
                var current = true
                var reads = 0
                var writes = 0
                val failure = runCatching {
                    withProviderPlay({ true }) {
                        NativeNzbRouting.resolve(mirrors, emptyList(), own, cached, true,
                            protectedLocal = protected, isCurrent = { current }, local = { _, _ -> throw engineFailure() },
                            claimFallbackCreate = { true }, torBox = { _, allow ->
                                assertTrue(allow)
                                reads++
                                current = false
                                if (claimProviderPlay()) writes++
                                null
                            })
                    }
                }.exceptionOrNull()
                assertTrue(failure is CancellationException)
                assertEquals(1, reads)
                assertEquals(0, writes)
            }
        }
    }

    @Test fun `cloud checks never mint a gesture or revive a spent one`() = runBlocking {
        suspend fun request() = NativeNzbRouting.cloud(true, { true }) { allow ->
            val claimed = claimProviderPlay()
            assertEquals(allow, claimed)
            claimed
        }
        assertFalse(request())
        withProviderPlay({ true }) {
            assertTrue(request())
            assertFalse(request())
        }
        withProviderPlay({ true }) {
            var current = true
            val granted = NativeNzbRouting.cloud(true, { current }) { allow ->
                assertTrue(allow)
                current = false
                claimProviderPlay()
            }
            assertFalse(granted)
        }
    }

    @Test fun `only every authorised route reporting the same recoverable post can claim once`() = withExplicitPlay {
        val claimed = mutableSetOf<String>()
        val allowed = mutableListOf<Boolean>()
        repeat(2) {
            NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                claimFallbackCreate = { claimed.add(it) },
                local = { _, _ -> throw engineFailure() },
                torBox = { _, allowCreate -> allowed += allowCreate; "https://cloud.invalid/media" })
        }
        assertEquals("one TorBox download per NZB, never a second", listOf(true, false), allowed)
    }

    @Test fun `bare timeouts refused unknown partial and contradictory replies never become coverage`() = withExplicitPlay {
        for (uncertain in listOf(engineFailure(504, "provider_timeout"), engineFailure(400, "invalid_request"),
            engineFailure(code = "unknown"), engineFailure(code = "provider_unavailable"),
            engineFailure(code = "article_missing_extra"), engineFailure(status = 403), engineFailure(hash = null),
            engineFailure(hash = "bad"), engineFailure(admitted = false), engineFailure(hash = "b".repeat(64)),
            NativeNzbTransport.Unavailable("timeout_35s"))) {
            for (first in listOf(false, true)) {
                var reuse = 0
                val result = runCatching {
                    NativeNzbRouting.resolve(mirrors, addon, saved, null, true, isCurrent = { true },
                        claimFallbackCreate = { fail("unverified attempt"); true },
                        local = { _, servers -> throw if ((servers == addon) == first) uncertain else engineFailure() },
                        torBox = { _, allow -> assertFalse(allow); reuse++; null })
                }
                val error = result.exceptionOrNull()
                assertTrue(error is NativeNzbTransport.Unavailable)
                assertNotEquals("missing_on_every_provider", (error as NativeNzbTransport.Unavailable).reason)
                assertEquals(1, reuse)
            }
        }
    }

    @Test fun `a disabled server is not active membership and a blocked or unreadable one never means cloud only`() {
        val owner = DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 3)
        val row = UsenetProviderServer("old", "Old", "plain.example", 119, "login", "password", 2, false)
        fun read(item: UsenetProviderServer) = UsenetProviderRead.Available(owner,
            UsenetProviderServerList(servers = listOf(item)), 1)
        assertTrue(NativeNzbInputs.cloudOnly(read(row.copy(enabled = false)), emptyList()))
        assertTrue(NativeNzbInputs.cloudOnly(UsenetProviderRead.Missing(owner, 1), emptyList()))
        assertFalse(NativeNzbInputs.cloudOnly(read(row), emptyList()))
        assertFalse(NativeNzbInputs.cloudOnly(read(row.copy(useSSL = true)), emptyList()))
        assertFalse(NativeNzbInputs.cloudOnly(UsenetProviderRead.UnavailableOrCorrupt(owner, 1), emptyList()))
        assertFalse(NativeNzbInputs.cloudOnly(null, addon))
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

    @Test fun `an indexer refusal never starts a TorBox download and says the indexer refused`() = withExplicitPlay {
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

    @Test fun `a withheld TorBox leg without a job explains the local reason and that TorBox wasn't tried`() = withExplicitPlay {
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
