package com.vortx.android.usenet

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
