package com.vortx.android.engine

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.nzb.*
import com.vortx.android.player.PlaybackOwnerEpoch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class NzbIndexerActivityTest {
    private var now = 0L
    private var scope = NzbIndexerStore.Scope(DebridOwnerToken(DebridOwnerScope.Account("one"), 1), "a")
    private var revision = 7L
    private val history = NzbIndexerActivity { now }
    private val first = NzbIndexerConfig("a", "Same name", "https://a.invalid/api")
    private val second = first.copy(id = "b", endpoint = "https://b.invalid/api")
    private var configs = listOf(first, second)
    private val search = NzbSearch("Private title")
    private val calls = mutableListOf<String>()
    private val keys = mutableListOf<String>()
    private val good = """<rss><channel><item><title>Match</title><enclosure url="https://example.invalid/file"/></item></channel></rss>"""
    private var response: suspend () -> NzbHttpResponse = { xml(good) }
    private fun xml(text: String) = NzbHttpResponse(200, text.toByteArray())
    private val client = NzbIndexerClient { url, _ ->
        calls.add(url.host)
        if (url.host == "a.invalid") response() else xml(good)
    }
    private val aggregator = NzbSourceAggregator(
        captureScope = { scope },
        readScope = { NzbIndexerStore.Read.Ready(NzbIndexerStore.Document(revision, configs)) },
        keyFor = { id, _, _ -> keys.add(id); "secret" },
        scopeCurrent = { it == scope },
        searchReleases = client::searchReport,
        activity = history,
    )

    @Test fun confirmedRefusalPausesOnlyThatIndexerThenRestoresConfiguredOrder() = runBlocking {
        for ((http, code) in listOf(401 to 0, 403 to 0, 429 to 0, 200 to 100, 200 to 101, 200 to 102,
            200 to 500, 200 to 910)) {
            revision++
            calls.clear()
            keys.clear()
            response = { NzbHttpResponse(http, """<error code="$code" description="secret"/>""".toByteArray()) }
            assertEquals(listOf("nzbindexer:b"), aggregator.aggregate(search).groups.map { it.base })
            val blocked = requireNotNull(history.snapshot(scope, revision, "a"))
            assertTrue(blocked.paused)
            assertEquals(1L, blocked.refused)
            response = { xml(good) }
            now += 59_999
            assertEquals(listOf("nzbindexer:b"), aggregator.aggregate(search).groups.map { it.base })
            assertEquals(1, calls.count { it == "a.invalid" })
            assertEquals(1, keys.count { it == "a" })
            now++
            assertEquals(listOf("nzbindexer:a", "nzbindexer:b"), aggregator.aggregate(search).groups.map { it.base })
            val stats = requireNotNull(history.snapshot(scope, revision, "a"))
            assertFalse(stats.paused)
            assertEquals(1L, stats.completed)
            assertEquals(1L, stats.results)
            assertEquals(3L, history.snapshot(scope, revision, "b")?.completed)
            for (secret in listOf("Private title", "Same name", "a.invalid", "secret")) assertFalse(secret in stats.toString())
        }
    }

    @Test fun emptyTimeoutMalformedRefusalAndTransportNeverPenalise() = runBlocking {
        configs = listOf(first)
        val replies = listOf<suspend () -> NzbHttpResponse>(
            { throw java.net.SocketTimeoutException() }, { throw NzbFailure.Transport },
            { NzbHttpResponse(500, byteArrayOf()) }, { xml("""<rss><error code="100"/></rss>""") },
            { xml("""<error code="+100"/>""") }, { xml("""<error code="501"/>""") },
            { xml("""<error code="999"/>""") }, { xml("<rss><channel/></rss>") },
        )
        for (reply in replies) {
            response = reply
            aggregator.aggregate(search)
            assertFalse(history.snapshot(scope, revision, "a")?.paused == true)
        }
        assertEquals(replies.size, calls.size)
        val stats = requireNotNull(history.snapshot(scope, revision, "a"))
        assertEquals(1L, stats.completed)
        assertEquals(0L, stats.results)
        assertEquals(0L, stats.refused)
    }

    @Test fun mixedSearchRetainsIdResultsButCountsAndHonoursATitleRefusalOnce() = runBlocking {
        configs = listOf(first.copy(searchPlan = NzbSearchPlan(NzbSearchMode.BOTH,
            NzbSearchSupport(title = true, movieId = true))))
        val movie = search.copy(movieImdbId = "tt1234567")
        for (refusal in listOf(NzbHttpResponse(429, ByteArray(0)), xml("""<error code="100"/>"""))) {
            revision++
            calls.clear()
            response = { if (calls.size == 1) xml(good) else refusal }
            val rows = aggregator.aggregate(movie).groups.single().streams
            assertEquals("Match", rows.single().title)
            assertEquals(2, calls.size)
            val stats = requireNotNull(history.snapshot(scope, revision, "a"))
            assertEquals(NzbIndexerActivity.Snapshot(1L, 1L, 1L, true), stats)
            assertTrue(aggregator.aggregate(movie).groups.isEmpty())
            assertEquals(2, calls.size)
            assertEquals(stats, history.snapshot(scope, revision, "a"))
            now += 60_000
            response = { xml(good) }
            assertEquals(1, aggregator.aggregate(movie).groups.single().streams.size)
            assertEquals(NzbIndexerActivity.Snapshot(2L, 2L, 1L, false), history.snapshot(scope, revision, "a"))
        }
        revision++
        calls.clear()
        response = { if (calls.size == 1) xml(good) else throw java.net.SocketTimeoutException() }
        assertEquals(1, aggregator.aggregate(movie).groups.single().streams.size)
        assertEquals(NzbIndexerActivity.Snapshot(1L, 1L, 0L, false), history.snapshot(scope, revision, "a"))
        revision++
        calls.clear()
        val retired = revision
        response = {
            if (calls.size == 1) xml(good) else {
                revision++
                NzbHttpResponse(429, ByteArray(0))
            }
        }
        assertTrue(aggregator.aggregate(movie).groups.isEmpty())
        assertNull(history.snapshot(scope, retired, "a"))
        assertNull(history.snapshot(scope, revision, "a"))
    }

    @Test fun cancellationRetiredViewerAndUnsupportedIdCannotPublishOrDelaySearch() = runBlocking {
        configs = listOf(first)
        response = { throw CancellationException("test") }
        try {
            aggregator.aggregate(search)
            fail("Cancellation must propagate")
        } catch (_: CancellationException) { }
        assertNull(history.snapshot(scope, revision, "a"))
        val initial = scope
        response = { scope = scope.copy(profileId = "b"); xml("""<error code="100"/>""") }
        aggregator.aggregate(search)
        assertNull(history.snapshot(initial, revision, "a"))
        assertNull(history.snapshot(scope, revision, "a"))
        response = { xml("""<error code="100"/>""") }
        aggregator.aggregate(search)
        assertTrue(requireNotNull(history.snapshot(scope, revision, "a")).paused)
        assertNull(history.snapshot(initial, revision, "a"))
        scope = scope.copy(owner = scope.owner.copy(generation = 2))
        assertNull(history.snapshot(scope, revision, "a"))
        configs = listOf(first.copy(searchPlan = NzbSearchPlan(NzbSearchMode.ID, NzbSearchSupport(movieId = true))))
        calls.clear()
        aggregator.aggregate(search)
        assertTrue(calls.isEmpty())
        assertNull(history.snapshot(scope, revision, "a"))
    }

    @Test fun sameAccountProfileRoundTripCannotPublishOldRowsOrRefusal() = runBlocking {
        configs = listOf(first)
        val initial = scope
        val started = CompletableDeferred<Unit>()
        val reply = CompletableDeferred<NzbHttpResponse>()
        response = {
            started.complete(Unit)
            reply.await()
        }
        val pending = async { aggregator.aggregate(search) }
        withTimeout(5_000) { started.await() }
        PlaybackOwnerEpoch.transition { scope = scope.copy(profileId = "b") }
        PlaybackOwnerEpoch.transition { scope = initial }
        reply.complete(NzbHttpResponse(429, ByteArray(0)))
        assertTrue(pending.await().groups.isEmpty())
        assertNull(history.snapshot(initial, revision, first.id))
        response = { xml(good) }
        val fresh = aggregator.aggregate(search)
        assertEquals("Match", fresh.groups.single().streams.single().title)
        assertTrue(aggregator.isAdmitted(fresh))
        PlaybackOwnerEpoch.invalidate()
        assertFalse(aggregator.isAdmitted(fresh))
    }
}
