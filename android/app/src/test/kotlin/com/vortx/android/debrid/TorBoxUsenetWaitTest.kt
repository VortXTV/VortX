package com.vortx.android.debrid

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import com.vortx.android.usenet.NativeNzbRouting
import com.vortx.android.usenet.NativeNzbTransport
import com.vortx.android.usenet.UsenetFallbackCreates
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * The TorBox usenet wait: an explicit play follows an uncached NZB's TorBox job with live progress instead of giving
 * up after the bounded half-minute check. Every request goes to a 127.0.0.1 fixture; nothing reaches TorBox.
 */
class TorBoxUsenetWaitTest {
    private val fixture = TorBoxFixture()

    @After
    fun closeFixture() = fixture.close()

    // ---- progress ----

    @Test
    fun progressReadsTorBoxStatePercentAndTimeLeft() {
        val downloading = TorBoxUsenetProgress.observe("Downloading", 0.256, 125.0, ready = false)
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, downloading.stage)
        assertEquals(25, downloading.percent)
        assertEquals(125, downloading.secondsRemaining)
        for (state in listOf("queued", "fetching", "paused")) {
            assertEquals(state, TorBoxUsenetProgress.Stage.QUEUED, TorBoxUsenetProgress.observe(state, null, null, false).stage)
        }
        for (state in listOf("verifying", "repairing", "extracting", "processing", "completed")) {
            assertEquals(state, TorBoxUsenetProgress.Stage.FINISHING, TorBoxUsenetProgress.observe(state, 1.0, null, false).stage)
        }
        val ready = TorBoxUsenetProgress.observe("cached", 0.2, 40.0, ready = true)
        assertEquals(TorBoxUsenetProgress.Stage.READY, ready.stage)
        assertEquals(100, ready.percent)
        assertNull(ready.secondsRemaining)
    }

    @Test
    fun everyTorBoxFailureStateEndsTheWait() {
        for (state in listOf("failed", "failed (encrypted)", "failed (uploading)", "missing", "reported missing", "error", "cancelled")) {
            assertTrue(state, TorBoxUsenetProgress.isTerminalFailure(state))
            assertEquals(state, TorBoxUsenetProgress.Stage.FAILED, TorBoxUsenetProgress.observe(state, 0.5, 30.0, false).stage)
        }
        assertFalse(TorBoxUsenetProgress.isTerminalFailure("downloading"))
        assertFalse(TorBoxUsenetProgress.isTerminalFailure(null))
    }

    @Test
    fun odditiesAreClampedOrLeftOut() {
        assertEquals(100, TorBoxUsenetProgress.observe("downloading", 1.7, null, false).percent)
        assertEquals(0, TorBoxUsenetProgress.observe("downloading", -0.2, null, false).percent)
        assertNull(TorBoxUsenetProgress.observe("downloading", Double.NaN, null, false).fraction)
        for (eta in listOf(0.0, -4.0, 9_000_000.0)) {
            assertNull("eta $eta", TorBoxUsenetProgress.observe("downloading", 0.1, eta, false).secondsRemaining)
        }
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, TorBoxUsenetProgress.observe("something new", 0.3, null, false).stage)
        assertEquals(TorBoxUsenetProgress.Stage.QUEUED, TorBoxUsenetProgress.observe(null, null, null, false).stage)
    }

    // ---- board ----

    @Test
    fun boardShowsProgressThenReadyAndIgnoresStaleWaits() {
        val board = TorBoxUsenetWaitBoard()
        val key = TorBoxUsenetWait.key("https://indexer.invalid/get/1", "Fixture-Hash")
        assertEquals("fixture-hash", key)
        val md5 = java.security.MessageDigest.getInstance("MD5").digest("https://indexer.invalid/get/1".toByteArray())
            .joinToString("") { "%02x".format(it) }
        assertEquals("keyed like TorBox's own usenet hash", md5, TorBoxUsenetWait.key("https://indexer.invalid/get/1", null))
        val first = board.begin(key)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key))
        val progress = TorBoxUsenetProgress.observe("downloading", 0.4, 60.0, false)
        first.onUpdate(TorBoxUsenetWait.Update.Progress(progress))
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(progress), board.statuses.value[key])
        assertTrue(board.isWaiting(key))
        first.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertEquals(TorBoxUsenetWaitBoard.Status.Ready, board.status(key))
        first.onUpdate(TorBoxUsenetWait.Update.Progress(progress))
        assertEquals("a late progress line never takes the offer away", TorBoxUsenetWaitBoard.Status.Ready, board.status(key))

        val second = board.begin(key)
        assertTrue("a new wait for the same release replaces the old one", first.token.isStopped)
        first.onUpdate(TorBoxUsenetWait.Update.Failed)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key))
        board.stop(key)
        assertTrue(second.token.isStopped)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key))
        second.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertEquals("a stopped wait cannot publish", TorBoxUsenetWaitBoard.Status.Stopped, board.status(key))
        board.begin(key)
        board.clear(key)
        assertNull(board.status(key))
        assertFalse(board.isWaiting(key))
    }

    // ---- resolver ----

    @Test
    fun waitOutlastsTheBoundedPollPublishesProgressAndCallsReadyOnce() = runBlocking {
        fixture.readyAt = 15
        fixture.progress = 0.25
        fixture.eta = 120
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val url = fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait(updates))
        assertEquals("https://cdn.fixture.invalid/video.mkv", url)
        assertEquals(15, fixture.looks.get())
        assertEquals(1, fixture.creates.get())
        val first = updates.filterIsInstance<TorBoxUsenetWait.Update.Progress>().first().progress
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, first.stage)
        assertEquals(25, first.percent)
        assertEquals(120, first.secondsRemaining)
        assertEquals(1, updates.count { it == TorBoxUsenetWait.Update.Ready })
        assertEquals(TorBoxUsenetWait.Update.Ready, updates.last())
    }

    @Test
    fun textAndDecimalNumbersAreRead() = runBlocking {
        fixture.readyAt = 2
        fixture.progress = "0.5"
        fixture.eta = 12.6
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait(updates))
        val first = updates.filterIsInstance<TorBoxUsenetWait.Update.Progress>().first().progress
        assertEquals(50, first.percent)
        assertEquals(13, first.secondsRemaining)
    }

    @Test
    fun backStopsTheWaitAtOnceAndKeepsTheTorBoxJob() = runBlocking {
        fixture.progress = 0.1
        val token = TorBoxUsenetWaitToken()
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val resolver = fixture.resolver()
        val waiting = async {
            runCatching {
                resolver.resolveUsenet(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(token, schedule = TorBoxUsenetWait.Schedule(30_000, 10, 30_000)) { updates += it })
            }
        }
        withTimeout(5_000) { while (fixture.looks.get() == 0) delay(1) }
        val stoppedAt = System.nanoTime()
        token.stop()
        val outcome = withTimeout(5_000) { waiting.await() }
        assertTrue((System.nanoTime() - stoppedAt) < 5_000_000_000L)
        assertTrue(outcome.exceptionOrNull() === DebridResolver.DebridException.WaitStopped)
        assertEquals("Back sends nothing more", 1, fixture.looks.get())
        assertFalse("Back never removes the TorBox job", fixture.paths.any { it.contains("control") })
        assertFalse(updates.contains(TorBoxUsenetWait.Update.Ready))
        // The next play continues the same TorBox job.
        fixture.readyAt = 0
        resolver.resolveUsenet(fixture.nzb, fixture.hash)
        assertTrue(fixture.paths.last().contains("usenet_id=42"))

        val early = TorBoxUsenetWaitToken().apply { stop() }
        val before = fixture.paths.size
        val result = runCatching { resolver.resolveUsenet(fixture.nzb, fixture.hash, wait = TorBoxUsenetWait(early) {}) }
        assertTrue("Back before the wait reached TorBox claims nothing about a TorBox job",
            result.exceptionOrNull() === DebridResolver.DebridException.WaitStoppedBeforeJob)
        assertEquals("a wait stopped before it starts sends nothing", before, fixture.paths.size)
    }

    @Test
    fun theLimitSaysStillPreparingAndKeepsTheJob() = runBlocking {
        fixture.progress = 0.5
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val started = System.nanoTime()
        val result = runCatching {
            fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash,
                wait = TorBoxUsenetWait(limitMs = 60, schedule = TorBoxUsenetWait.Schedule(5, 10, 5)) { updates += it })
        }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.NotReady)
        assertTrue((System.nanoTime() - started) < 5_000_000_000L)
        val last = updates.last() as TorBoxUsenetWait.Update.StillPreparing
        assertEquals(50, last.last?.percent)
        assertEquals(1, fixture.creates.get())
        assertEquals("the owner's wait is ten minutes", 600_000L, TorBoxUsenetWait.STANDARD_LIMIT_MS)
    }

    @Test
    fun failureStatesEndTheWaitAndTheBoundedCheckAtOnce() = runBlocking {
        for (state in listOf("failed (encrypted)", "missing", "reported missing")) {
            fixture.reset()
            fixture.jobState = state
            val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
            val waited = runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait(updates)) }
            assertEquals(state, "provider error: TorBox Usenet job failed", waited.exceptionOrNull()?.message)
            assertEquals(state, 1, fixture.looks.get())
            assertEquals(state, TorBoxUsenetWait.Update.Failed, updates.last())
            fixture.reset()
            fixture.jobState = state
            val bounded = runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash) }
            assertEquals(state, "provider error: TorBox Usenet job failed", bounded.exceptionOrNull()?.message)
            assertEquals("$state ends an unattended check too", 1, fixture.looks.get())
        }
    }

    @Test
    fun aRefusedCreateIsAnErrorNotAPendingJob() = runBlocking {
        fixture.createSuccess = false
        val result = runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait()) }
        assertEquals("provider error: TorBox rejected the Usenet create request", result.exceptionOrNull()?.message)
        assertEquals("a refused create is never polled", 0, fixture.looks.get())
    }

    @Test
    fun aWaitRidesOutBriefBlipsButNotARunOrARefusedKey() = runBlocking {
        fixture.readyAt = 6
        fixture.blips = setOf(2, 3)
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait(updates))
        assertEquals(TorBoxUsenetWait.Update.Ready, updates.last())

        fixture.reset()
        fixture.blips = setOf(2, 3, 4)
        val outage = runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait()) }
        assertEquals("provider error: HTTP 503", outage.exceptionOrNull()?.message)
        assertEquals(4, fixture.looks.get())

        fixture.reset()
        fixture.blips = setOf(2)
        fixture.blipStatus = 401
        val refusedUpdates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val refused = runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, wait = quickWait(refusedUpdates)) }
        assertTrue(refused.exceptionOrNull() === DebridResolver.DebridException.InvalidKey)
        assertEquals(2, fixture.looks.get())
        assertEquals(TorBoxUsenetWait.Update.Failed, refusedUpdates.last())
    }

    @Test
    fun aJobStillPreparingOrAStoppedWaitNeverOpensTheBreaker() = runBlocking {
        fixture.progress = 0.2
        val resolver = fixture.resolver()
        repeat(ProviderCircuitBreaker.CONSECUTIVE_FAILURE_THRESHOLD + 1) { round ->
            val result = runCatching {
                resolver.resolveUsenet(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(limitMs = 20, schedule = TorBoxUsenetWait.Schedule(5, 10, 5)) {})
            }
            assertTrue("round $round is still preparing", result.exceptionOrNull() === DebridResolver.DebridException.NotReady)
        }
        val token = TorBoxUsenetWaitToken()
        val looked = fixture.looks.get()
        val waiting = async {
            runCatching {
                resolver.resolveUsenet(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(token, schedule = TorBoxUsenetWait.Schedule(30_000, 10, 30_000)) {})
            }
        }
        withTimeout(5_000) { while (fixture.looks.get() == looked) delay(1) }
        token.stop()
        assertTrue(withTimeout(5_000) { waiting.await() }.exceptionOrNull() === DebridResolver.DebridException.WaitStopped)
        assertTrue("preparing and Back are healthy TorBox work",
            ProviderCircuitBreaker.shared.shouldAttempt(DebridService.TOR_BOX.id, fixture.hash))
        fixture.readyAt = 0
        val sent = fixture.paths.size
        assertEquals("https://cdn.fixture.invalid/video.mkv", resolver.resolveUsenet(fixture.nzb, fixture.hash))
        assertTrue("the next play reaches TorBox", fixture.paths.size > sent)
    }

    @Test
    fun aWaitTorBoxWasNeverAskedAboutReportsNoTorBoxFailure() = runBlocking {
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val result = runCatching {
            fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, allowCreate = false, wait = quickWait(updates))
        }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.NotCached)
        assertTrue(updates.isEmpty())
        assertEquals(0, fixture.creates.get())
    }

    @Test
    fun aWaitFollowsAJobTorBoxAlreadyHoldsWhenNoNewDownloadMayStart() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 4
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val url = fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, allowCreate = false, wait = quickWait(updates))
        assertEquals("https://cdn.fixture.invalid/video.mkv", url)
        assertEquals("no new download is started", 0, fixture.creates.get())
        assertEquals(TorBoxUsenetWait.Update.Ready, updates.last())
    }

    @Test
    fun anAcknowledgedCreateIsReported() = runBlocking {
        fixture.readyAt = 1
        var acknowledged = 0
        fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, onCreateAcknowledged = { acknowledged++ })
        assertEquals(1, acknowledged)
        fixture.reset()
        fixture.createSuccess = false
        var refusedAcknowledged = 0
        runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, onCreateAcknowledged = { refusedAcknowledged++ }) }
        assertEquals(0, refusedAcknowledged)
    }

    // ---- the one fallback download ----

    @Test
    fun onlyAnAcknowledgedCreateSpendsTheOneFallbackDownload() {
        val scope = "owner-${UUID.randomUUID()}"
        assertTrue(UsenetFallbackCreates.claim(scope, "key-a", "nzb-a"))
        assertFalse("a pending claim still blocks a second", UsenetFallbackCreates.claim(scope, "key-a", "nzb-a"))
        UsenetFallbackCreates.release(scope, "key-a", "nzb-a")
        assertTrue("a released claim may be made again", UsenetFallbackCreates.claim(scope, "key-a", "nzb-a"))
        UsenetFallbackCreates.spend(scope, "key-a", "nzb-a")
        UsenetFallbackCreates.release(scope, "key-a", "nzb-a")
        assertFalse("a spent claim stays spent", UsenetFallbackCreates.claim(scope, "key-a", "nzb-a"))
        UsenetFallbackCreates.spend(scope, "key-a", "nzb-b")
        assertTrue("spending without a claim changes nothing", UsenetFallbackCreates.claim(scope, "key-a", "nzb-b"))
    }

    @Test
    fun aViewersWaitWidensTheRouteBudgetByItsOwnLimit() {
        assertEquals(NativeNzbRouting.DEFAULT_TIMEOUT_MS, usenetRouteTimeoutMs(null))
        assertEquals(
            "own providers keep their budget and TorBox gets its full ten minutes on top",
            NativeNzbRouting.DEFAULT_TIMEOUT_MS + 600_000L,
            usenetRouteTimeoutMs(TorBoxUsenetWait {}),
        )
    }

    @Test
    fun routingGivesTheClaimBackWhenTheTorBoxLegFails() = runBlocking {
        val released = CopyOnWriteArrayList<String>()
        val result = runCatching {
            NativeNzbRouting.resolve(
                mirrors = listOf("https://indexer.invalid/get/1"), addonServers = emptyList(),
                savedServers = listOf("nntps://news.invalid:563/4"), confirmedCached = null, torBoxConfigured = true,
                isCurrent = { true },
                local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
                torBox = { _, allowCreate ->
                    assertTrue(allowCreate)
                    throw DebridResolver.DebridException.Provider("TorBox rejected the Usenet create request")
                },
                claimFallbackCreate = { true },
                releaseFallbackCreate = { url -> released += url },
            )
        }
        assertTrue(result.isFailure)
        assertEquals(listOf("https://indexer.invalid/get/1"), released)

        released.clear()
        NativeNzbRouting.resolve(
            mirrors = listOf("https://indexer.invalid/get/2"), addonServers = emptyList(),
            savedServers = listOf("nntps://news.invalid:563/4"), confirmedCached = null, torBoxConfigured = true,
            isCurrent = { true },
            local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
            torBox = { _, _ -> "https://cdn.fixture.invalid/video.mkv" },
            claimFallbackCreate = { false },
            releaseFallbackCreate = { url -> released += url },
        )
        assertTrue("nothing to give back without a claim", released.isEmpty())
    }

    private fun quickWait(updates: MutableList<TorBoxUsenetWait.Update> = CopyOnWriteArrayList()) =
        TorBoxUsenetWait(schedule = TorBoxUsenetWait.Schedule(0, 10, 0)) { updates += it }

    /** A 127.0.0.1 TorBox usenet API: one job, id 42, ready from look [readyAt] on. */
    private class TorBoxFixture : AutoCloseable {
        private val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        // A fresh release per test and per reset, so the shared provider breaker (three failures in a row open it)
        // never carries one case's failures into another.
        @Volatile var hash = freshHash()
        val nzb: String get() = "https://indexer.invalid/get/$hash"
        @Volatile var readyAt = Int.MAX_VALUE
        @Volatile var jobState: String? = null
        @Volatile var progress: Any? = null
        @Volatile var eta: Any? = null
        @Volatile var createSuccess = true
        @Volatile var listed = false
        @Volatile var blips: Set<Int> = emptySet()
        @Volatile var blipStatus = 503
        val looks = AtomicInteger()
        val creates = AtomicInteger()
        val paths = CopyOnWriteArrayList<String>()
        private val keys = DebridKeys(InMemoryStore(), DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("account-a", generation = 1) }
        }).also { check(it.setKey(DebridService.TOR_BOX, "fixture-key")) }

        init {
            server.executor = Executors.newCachedThreadPool()
            server.createContext("/") { exchange -> exchange.use { handle(it) } }
            server.start()
        }

        fun resolver() = DebridResolver(keys, usenetBase = "http://127.0.0.1:${server.address.port}/v1/api/usenet")

        private fun freshHash() = UUID.randomUUID().toString().replace("-", "")

        fun reset() {
            hash = freshHash()
            readyAt = Int.MAX_VALUE; jobState = null; progress = null; eta = null; createSuccess = true
            listed = false; blips = emptySet(); blipStatus = 503
            looks.set(0); creates.set(0); paths.clear()
        }

        override fun close() {
            server.stop(0)
            (server.executor as java.util.concurrent.ExecutorService).shutdownNow()
        }

        private fun handle(exchange: HttpExchange) {
            val path = exchange.requestURI.path.substringAfterLast("/")
            val query = exchange.requestURI.rawQuery.orEmpty()
            paths += "$path?$query"
            when (path) {
                "createusenetdownload" -> {
                    exchange.requestBody.readBytes()
                    if (!createSuccess) {
                        reply(exchange, 200, JSONObject().put("success", false).put("error", "fixture refusal").put("data", JSONObject.NULL))
                    } else {
                        creates.incrementAndGet()
                        reply(exchange, 200, JSONObject().put("success", true).put("data", JSONObject().put("usenetdownload_id", 42)))
                    }
                }
                "mylist" -> {
                    if (!query.contains("id=")) {
                        val list = if (listed || creates.get() > 0) JSONArray().put(item(looks.incrementAndGet())) else JSONArray()
                        reply(exchange, 200, JSONObject().put("success", true).put("data", list))
                        return
                    }
                    val look = looks.incrementAndGet()
                    if (look in blips) { reply(exchange, blipStatus, JSONObject()); return }
                    reply(exchange, 200, JSONObject().put("success", true).put("data", item(look)))
                }
                "requestdl" -> reply(exchange, 200, JSONObject().put("success", true).put("data", "https://cdn.fixture.invalid/video.mkv"))
                else -> reply(exchange, 404, JSONObject())
            }
        }

        private fun item(look: Int): JSONObject {
            val ready = look >= readyAt
            return JSONObject()
                .put("id", 42).put("hash", hash)
                .put("download_finished", ready).put("download_present", ready)
                .put("download_state", jobState ?: if (ready) "completed" else "downloading")
                .put("progress", if (ready) 1 else progress ?: JSONObject.NULL)
                .put("eta", if (ready) 0 else eta ?: JSONObject.NULL)
                .put("files", if (!ready) JSONArray() else JSONArray().put(
                    JSONObject().put("id", 7).put("name", "Show.S02E34.mkv").put("short_name", "Show.S02E34.mkv").put("size", 1_000_000),
                ))
        }

        private fun reply(exchange: HttpExchange, status: Int, body: JSONObject) {
            val bytes = body.toString().toByteArray()
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(status, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
    }

    private class InMemoryStore : DebridKeyValueStore {
        private val values = mutableMapOf<String, String>()
        private var claim: LegacyOwnerReservation = LegacyOwnerReservation.Missing

        override fun snapshot(vararg keys: String): DebridStorageSnapshot =
            DebridStorageSnapshot(DebridStorageAvailability.AVAILABLE, keys.distinct().associateWith { values[it] })

        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (key, value) -> if (value == null) this.values.remove(key) else this.values[key] = value }
            return true
        }

        override fun legacyOwnerReservation(): LegacyOwnerReservation = claim

        override fun claimLegacyOwner(owner: String): Boolean {
            val existing = claim
            if (existing is LegacyOwnerReservation.Claimed) return existing.owner == owner
            claim = LegacyOwnerReservation.Claimed(owner)
            return true
        }
    }
}
