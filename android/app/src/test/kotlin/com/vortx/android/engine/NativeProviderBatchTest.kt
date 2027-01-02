package com.vortx.android.engine

import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.model.Episode
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.ui.viewmodel.PreparedEpisodeSlot
import com.vortx.android.ui.viewmodel.preparedEpisodeHandoff
import com.vortx.android.usenet.AddonUsenetStore
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.last
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class NativeProviderBatchTest {
    @Test fun `community contributor finish cannot admit a stale coalescer epoch or earlier target`() {
        val state = SourceListState(requestGeneration = 3, streamId = "opaque", torboxEpoch = 4, singularityEpoch = 5, communityJsEpoch = 6)
        val done = SourceContributorSettlement(3, true)
        fun accepted(current: SourceListState = state, jsEpoch: Int = 6, jsDone: Boolean = true) =
            sourceAssemblySettledForTarget(current, 3, "opaque", done, done, 4, 5, jsEpoch, jsDone)
        assertTrue(accepted()); assertFalse(accepted(jsEpoch = 7)); assertFalse(accepted(jsDone = false))
        assertFalse(accepted(state.copy(requestGeneration = 2))); assertFalse(accepted(state.copy(streamId = "other")))
        assertFalse(accepted(state.copy(torboxEpoch = 3))); assertFalse(accepted(state.copy(singularityEpoch = 4)))
        assertTrue(accepted(state.copy(communityJsEpoch = 7), jsEpoch = 7))
        assertFalse(sourceAssemblySettledForTarget(state, 3, "opaque", done, done, 4, 5, 6, true, rawGroupsHash = 1))
        assertFalse(sourceAssemblySettledForTarget(state, 3, "opaque", done, done, 4, 5, 6, true, mediaServerGroupsHash = 1))
    }
    private val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "series", "title")
    private val stream = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "series", "title:1:2")
    private fun addon(index: Int) = VortxResourceAddon("p$index", "https://p$index.invalid/manifest.json", "{}")
    private fun registryId(index: Int) = VortxResourceAddon.fromTransportUrl(addon(index).transportUrl).id
    private fun legs(count: Int, metadata: Boolean = false) = List(count) { NativeProviderLeg(if (metadata) meta else stream, addon(it)) }
    private fun page(leg: NativeProviderLeg, body: String = "{\"streams\":[]}") = VortxResourceSnapshot("owner", leg.addon.id, 1, leg.request,
        listOf(VortxResourceGroup(leg.addon.id, "ready", body, null)), mapOf(leg.addon.id to leg.addon.transportUrl))

    @Test fun `one session bounds overlapping batches until each cancelled worker exits`() = runBlocking {
        val transport = Transport(slow = (0..7).map { "p$it" }.toSet(), enteredCount = 10)
        open(transport).use { session ->
            val owner = session.read().owner
            val blocked = launch(start = CoroutineStart.UNDISPATCHED) {
                session.loadProviders("background", owner, legs(8) + legs(2, true)) { _, _ -> }
            }
            try {
                assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
                val waiting = launch(start = CoroutineStart.UNDISPATCHED) {
                    session.loadProviders("waiting", owner, legs(1) + legs(1, true)) { _, _ -> fail("Cancelled waiter published") }
                }
                assertEquals(10, transport.created.get())
                waiting.cancelAndJoin()
                blocked.cancelAndJoin()
                assertEquals(10, transport.cancelled.get())
                // Cancellation is visible to the transport, which is deliberately still blocked.
                val play = async(start = CoroutineStart.UNDISPATCHED) {
                    session.loadProviders("play", owner, legs(1) + legs(1, true)) { _, _ -> }
                }
                assertEquals(10, transport.created.get())
                transport.release.countDown()
                withTimeout(3000) { play.await() }
                assertEquals(12, transport.calls.get())
                assertEquals(12, transport.created.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `metadata waiting on its last slot cannot delay a stream or another session`() = runBlocking {
        val transport = Transport(slow = setOf("p0", "p1"), enteredCount = 2)
        open(transport).use { session ->
            val owner = session.read().owner
            val slow = launch(start = CoroutineStart.UNDISPATCHED) {
                session.loadProviders("catalogue", owner, legs(2, true)) { _, _ -> }
            }
            try {
                assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
                val waiting = launch(start = CoroutineStart.UNDISPATCHED) {
                    session.loadProviders("detail", owner, legs(1, true)) { _, _ -> }
                }
                assertEquals(2, transport.created.get())
                withTimeout(3000) {
                    session.loadProviders("play", owner, listOf(NativeProviderLeg(stream, addon(9)))) { _, _ -> }
                    open(Transport(emptySet(), 0)).use { other ->
                        other.loadProviders("detail", other.read().owner, legs(2, true)) { _, _ -> }
                    }
                }
                assertEquals(3, transport.created.get())
                transport.release.countDown()
                withTimeout(3000) { joinAll(slow, waiting) }
                assertEquals(4, transport.calls.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `retiring a queued provider list is independent of a blocked sibling`() = runBlocking {
        val transport = Transport(slow = setOf("p0", "p1"), enteredCount = 2)
        open(transport).use { session ->
            val owner = session.read().owner
            val blocked = launch(start = CoroutineStart.UNDISPATCHED) {
                session.loadProviders("catalogue", owner, legs(2, true)) { _, _ -> }
            }
            try {
                assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
                for (replace in listOf(false, true)) {
                    var pending: java.util.UUID? = null
                    val waiting = async(start = CoroutineStart.UNDISPATCHED) {
                        runCatching {
                            session.loadProviders("detail", owner, legs(2, true), issueInitialReceipt = true) { update, ticket ->
                                assertEquals(0, update.settled)
                                pending = ticket
                            }
                        }
                    }
                    if (replace) session.loadProviders("detail", owner, emptyList()) { _, _ -> }
                    else session.retireResourceSlot("detail", requireNotNull(pending))
                    assertTrue(withTimeout(1200) { waiting.await().isFailure })
                    assertEquals(2, transport.created.get())
                    assertTrue(blocked.isActive)
                }
            } finally { transport.release.countDown() }
            blocked.join()
        }
    }

    @Test fun `the grace period can listen to a running peer but cannot start a queued one`() = runBlocking {
        val transport = Transport(slow = setOf("p9"), enteredCount = 1)
        open(transport).use { session ->
            val owner = session.read().owner
            val sibling = launch(start = CoroutineStart.UNDISPATCHED) {
                session.loadProviders("other", owner, listOf(NativeProviderLeg(meta, addon(9)))) { _, _ -> }
            }
            try {
                assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
                var answered = false
                transport.delayFirstClose.set(true)
                // p9 has already entered. Keep the next worker's slot occupied until the
                // first usable answer reaches its consumer, when only active peers may finish.
                withTimeout(3000) {
                    session.loadProviders("detail", owner, legs(2, true), remainingPeerMs = { if (answered) 450L else null }) { update, _ ->
                        if (update.pages.isNotEmpty()) {
                            answered = true
                            transport.finishFirst.countDown()
                            yield()
                        }
                    }
                }
                assertTrue(answered)
                assertEquals(2, transport.created.get())
            } finally { transport.finishFirst.countDown(); transport.release.countDown() }
            sibling.join()
        }
    }

    @Test fun `preparation keeps one stream and metadata place open for Play`() = runBlocking {
        val transport = Transport(slow = (0..7).map { "p$it" }.toSet(), enteredCount = 8)
        open(transport).use { session ->
            val owner = session.read().owner
            val preparing = launch(start = CoroutineStart.UNDISPATCHED) {
                session.loadProviders("next", owner, legs(8) + legs(2, true), background = true) { _, _ -> }
            }
            try {
                assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
                assertEquals(8, transport.created.get())
                withTimeout(1500) {
                    val requested = listOf(NativeProviderLeg(stream, addon(9)), NativeProviderLeg(meta, addon(9)))
                    session.loadProviders("play", owner, requested) { _, _ -> }
                }
                assertEquals(10, transport.created.get())
                assertTrue(preparing.isActive)
            } finally { transport.release.countDown() }
            preparing.join()
            assertEquals(12, transport.calls.get())
        }
    }

    @Test fun `twenty two providers settle once in registry order with fast partial and malformed peer retained as failure`() = runBlocking {
        val gates = List(22) { CompletableDeferred<Unit>() }
        val entered = Channel<Int>(Channel.UNLIMITED)
        val updates = Channel<NativeProviderUpdate>(Channel.UNLIMITED)
        val job = launch { collectNativeProviderBatch(legs(22), load = { leg ->
            val index = leg.addon.id.drop(1).toInt(); entered.send(index); gates[index].await()
            if (index == 2) error("Malformed provider")
            page(leg)
        }, onUpdate = { updates.send(it) }) }
        repeat(8) { assertTrue(withTimeout(2000) { entered.receive() } < 8) }
        assertNull(entered.tryReceive().getOrNull())
        gates[3].complete(Unit)
        val first = withTimeout(2000) { updates.receive() }
        assertEquals(listOf("p3"), first.pages.map { it.groups.single().addonId }); assertTrue(first.pending)
        gates.forEach { it.complete(Unit) }; job.join()
        var last = first
        while (true) { last = updates.tryReceive().getOrNull() ?: break }
        assertEquals(22, last.settled); assertFalse(last.pending)
        assertFalse(first.resourceSettled(VortxResourceRequest.Resource.STREAM, 22))
        assertTrue(last.resourceSettled(VortxResourceRequest.Resource.STREAM, 22)) // includes the failed peer
        assertEquals((0 until 22).filter { it != 2 }.map { "p$it" }, last.pages.map { it.groups.single().addonId })
    }

    @Test fun `admission follows registry order on a multi threaded dispatcher`() = runBlocking {
        // Before ordered admission, every provider raced for a slot, so a fast later provider could be
        // queried ahead of the user's earlier ones. Repeat to make that race show up reliably.
        repeat(25) {
            val release = CompletableDeferred<Unit>()
            val admitted = java.util.Collections.synchronizedList(mutableListOf<String>())
            val slowEntered = Channel<Unit>(Channel.UNLIMITED)
            val batch = async(Dispatchers.Default) { collectNativeProviderBatch(legs(22), load = { leg ->
                admitted += leg.addon.id
                if (leg.addon.id in (0..7).map { "p$it" }) { slowEntered.send(Unit); release.await() }
                page(leg)
            }) {} }
            repeat(8) { withTimeout(2000) { slowEntered.receive() } }
            assertEquals((0..7).map { "p$it" }, admitted.toList())
            release.complete(Unit); batch.await()
            assertEquals(22, admitted.size)
        }
    }

    @Test fun `metadata two and streams eight are independent admission queues`() = runBlocking {
        val currentMeta = AtomicInteger(); val currentStream = AtomicInteger()
        val peakMeta = AtomicInteger(); val peakStream = AtomicInteger()
        val release = CompletableDeferred<Unit>(); val entered = Channel<Unit>(Channel.UNLIMITED)
        val job = launch { collectNativeProviderBatch(legs(22, true) + legs(22), load = { leg ->
            val isMeta = leg.request == meta
            val active = if (isMeta) currentMeta else currentStream
            val peak = if (isMeta) peakMeta else peakStream
            val activeCount = active.incrementAndGet()
            peak.updateAndGet { maxOf(it, activeCount) }
            try { entered.send(Unit); release.await(); page(leg, if (isMeta) "{\"meta\":null}" else "{\"streams\":[]}") }
            finally { active.decrementAndGet() }
        }) {} }
        repeat(10) { withTimeout(2000) { entered.receive() } }; assertNull(entered.tryReceive().getOrNull())
        assertEquals(2, currentMeta.get()); assertEquals(8, currentStream.get())
        release.complete(Unit); job.join(); assertEquals(2, peakMeta.get()); assertEquals(8, peakStream.get())
    }

    @Test fun `result budget matches UTF8 through accents pairs and invalid UTF16 at exact limits`() {
        val leg = legs(1).single()
        for (suffix in listOf("ascii", "é", "字幕", "🎧", "\u0000", "\uD800", "\uDC00", "\uD800x\uDC00", "é🎧\n")) {
            val content = """{"streams":[],"extra":"$suffix"}"""
            val expected = content.toByteArray(Charsets.UTF_8).size.toLong()
            val page = page(leg, content)
            val budget = NativeProviderResultBudget(expected)
            assertEquals("response_budget_exceeded", NativeProviderResultBudget(expected - 1).admit(page).groups.single().errorCode)
            assertSame(content, budget.admit(page).groups.single().contentJson)
            assertEquals("response_budget_exceeded", budget.admit(page).groups.single().errorCode)
        }
    }

    @Test fun `charging a large reply does not allocate another copy of its contents`() {
        // Host JVM only. Unsupported VMs still run the byte boundary checks above.
        val meter = java.lang.management.ManagementFactory.getThreadMXBean() as? com.sun.management.ThreadMXBean ?: return
        if (!meter.isThreadAllocatedMemorySupported || !meter.isThreadAllocatedMemoryEnabled) return
        val leg = legs(1).single()
        val page = page(leg, "字幕🎧" + "x".repeat(2_097_152))
        val budget = NativeProviderResultBudget()
        repeat(3) { budget.admit(page) }
        val thread = Thread.currentThread().id
        val before = meter.getThreadAllocatedBytes(thread)
        // Include the first size lookup on a fresh group as well as aggregate admission.
        val admitted = budget.admit(page.copy(groups = listOf(page.groups.single().copy())))
        val allocated = meter.getThreadAllocatedBytes(thread) - before
        assertEquals("ready", admitted.groups.single().status)
        assertTrue("Counting one 2 MiB reply allocated $allocated bytes", allocated in 0 until 524_288L)
    }

    @Test fun `each provider keeps eight MiB body and each resource keeps thirty two MiB aggregate`() {
        val budget = NativeProviderResultBudget()
        val body = "{\"streams\":[],\"extension\":\"${"x".repeat(2_097_024)}\"}"
        repeat(16) { assertEquals("ready", budget.admit(page(legs(1).single(), body)).groups.single().status) }
        assertEquals("response_budget_exceeded", budget.admit(page(legs(1).single(), body)).groups.single().errorCode)
        assertEquals("ready", budget.admit(page(legs(1, true).single(), body)).groups.single().status)
        val overBody = "x".repeat(8_388_609)
        assertEquals("error", NativeProviderResultBudget().admit(page(legs(1).single(), overBody)).groups.single().status)
    }

    @Test fun `cancellation cancels active and queued jobs without terminal publication`() = runBlocking {
        val entered = Channel<Unit>(Channel.UNLIMITED); val stopped = AtomicInteger(); var published = false
        val job = launch { collectNativeProviderBatch(legs(22, true) + legs(22), load = { leg ->
            try { entered.send(Unit); awaitCancellation() } finally { stopped.incrementAndGet() }
        }) { published = true } }
        repeat(10) { withTimeout(2000) { entered.receive() } }; job.cancelAndJoin()
        assertEquals(10, stopped.get()); assertFalse(published)
    }

    @Test fun `native series progress requires exact video target and never title fallback`() {
        val context = PlaybackContext(PlaybackContext.Owner("owner", true), "series-title", "opaque-video", "series",
            2, 4, "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
        assertTrue(nativePlaybackIdentityCanRecord(context))
        assertFalse(nativePlaybackIdentityCanRecord(context.copy(videoId = "")))
        assertFalse(nativePlaybackIdentityCanRecord(context.copy(videoId = context.contentId)))
        assertFalse(nativePlaybackIdentityCanRecord(context.copy(contentId = "")))
        assertTrue(nativePlaybackIdentityCanRecord(context.copy(type = "movie", videoId = context.contentId, season = null, episode = null)))
    }

    @Test fun `ninth dispatched native request gets fresh full stream budget and single addon body allowance`() = runBlocking {
        val transport = Transport(slow = (0..7).map { "p$it" }.toSet(), enteredCount = 8)
        open(transport).use { session ->
            val pending = async(Dispatchers.Default) { session.loadProviders("streams", session.read().owner, legs(22)) { _, _ -> } }
            assertTrue(transport.entered.await(3, TimeUnit.SECONDS)); assertEquals(8, transport.calls.get())
            transport.virtualClock.set(39_000); transport.release.countDown(); pending.await()
            assertEquals(22, transport.calls.get()); assertTrue(transport.dispatched.any { it.first == "p8" && it.second == 39_000 })
            assertTrue(transport.wires.all { it.getLong("budgetMs") == 40_000L && it.getLong("maxResponseBytes") == 8_388_608L && it.getJSONArray("addons").length() == 1 })
        }
    }

    @Test fun onlyTheWatchedStreamGetsFiftySecondsAndRetriesAServiceOutage() = runBlocking {
        for (type in listOf("movie", "series")) {
            val transport = Transport(slow = emptySet(), enteredCount = 0)
            var calls = 0
            val outage = object : VortxResourceTransport by transport {
                override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                    val reply = JSONObject(transport.load(requestJson, cancellation))
                    val group = reply.getJSONArray("groups").getJSONObject(0)
                    if (reply.getJSONObject("request").getString("resource") == "stream" &&
                        group.getString("addonId") == "p1" && ++calls == 1) {
                        group.put("status", "error").put("error", JSONObject().put("code", "http").put("status", 503))
                        group.remove("content")
                    }
                    return reply.toString()
                }
            }
            open(outage).use { session ->
                val chosen = NativeProviderLeg(stream.copy(type = type), addon(1), watchedEpisode = true)
                val all = listOf(legs(1, true).single(), legs(1).single(), chosen)
                var last: NativeProviderUpdate? = null
                session.loadProviders("resume", session.read().owner, all, advanceStream = chosen.addon) { update, _ ->
                    last = update
                }
                assertEquals(2, calls)
                assertEquals(listOf(20_000L, 40_000L, 50_000L, 50_000L), transport.wires.map { it.getLong("budgetMs") }.sorted())
                val receipt = requireNotNull(last)
                assertEquals(3, receipt.settled)
                assertFalse(receipt.waitingForWatchedEpisode)
                assertEquals(listOf("ready", "ready", "ready"), receipt.pages.map { it.groups.single().status })
            }
        }
    }

    @Test fun `actual native wires retain metadata deadline while stream aggregation gets forty seconds`() = runBlocking {
        val transport = Transport(slow = emptySet(), enteredCount = 0)
        open(transport).use { session ->
            session.loadProviders("mixed-deadlines", session.read().owner, legs(2, true) + legs(4)) { _, _ -> }
            assertEquals(6, transport.wires.size)
            assertEquals(2, transport.wires.count { it.getJSONObject("request").getString("resource") == "meta" })
            assertEquals(4, transport.wires.count { it.getJSONObject("request").getString("resource") == "stream" })
            assertTrue(transport.wires.all { wire ->
                val streamLeg = wire.getJSONObject("request").getString("resource") == "stream"
                wire.getLong("budgetMs") == (if (streamLeg) 40_000L else 20_000L) &&
                    wire.getLong("maxResponseBytes") == 8_388_608L && wire.getJSONArray("addons").length() == 1
            })
        }
    }

    @Test fun `owner invalidation cancels all current bridges and rejects A B A late receipts`() = runBlocking {
        val transport = Transport(slow = (0..5).map { "p$it" }.toSet(), enteredCount = 6)
        open(transport).use { session ->
            val owner = session.read().owner; var published = false
            val pending = async(Dispatchers.Default) { runCatching { session.loadProviders("streams", owner, legs(4) + legs(2, true)) { _, _ -> published = true } } }
            assertTrue(transport.entered.await(3, TimeUnit.SECONDS))
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")))
            assertFalse(session.accepts(owner)); assertEquals(6, transport.cancelled.get())
            transport.release.countDown(); assertTrue(pending.await().isFailure); assertFalse(published)
        }
    }

    @Test fun `native repository paints fast sources and preserves source tokens across partials and malformed peer`() = runBlocking {
        // Repository requests carry a bounded wire ID, not the configured URL or manifest ID.
        val transport = Transport(slow = setOf(registryId(0)), enteredCount = 2, malformed = registryId(2))
        val store = NativeSearchBatchTest.Store(); val runtime = NativeSearchBatchTest.Runtime()
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, transport, true).close()
        val state = JSONObject(store.value!!); val records = JSONObject()
        repeat(22) { index ->
            val endpoint = addon(index).transportUrl
            val value = JSONObject().put("transportUrl", endpoint).put("flags", JSONObject()).put("manifest", JSONObject()
                .put("id", "p$index").put("name", "Provider $index").put("resources", JSONArray(listOf("meta", "stream"))).put("catalogs", JSONArray()))
            records.put(endpoint, JSONObject().put("addedAt", index + 1).put("removedAt", 0).put("valueAt", index + 1).put("value", value))
        }
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject().put("records", records).put("order", JSONObject().put("ids", JSONArray())))
        store.value = state.toString()
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, transport).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = launch { NativeCatalogRepository { session }.streamUpdates(MediaType.SERIES, "title", "title:1:2", null, null, false).collect { updates.send(it) } }
            var first = withTimeout(4000) { updates.receive() }
            while (first.groups.isEmpty()) {
                assertFalse(first.terminal); assertFalse(first.selectionReady)
                first = withTimeout(4000) { updates.receive() }
            }
            assertFalse(first.terminal); assertFalse(first.selectionReady)
            val firstSource = first.groups.first().streams.first(); assertNotNull(firstSource.nativePlaybackToken)
            assertTrue(transport.entered.await(2, TimeUnit.SECONDS)) // both p0 resource legs are still pending
            transport.release.countDown(); pending.join()
            var last = first
            while (true) { last = updates.tryReceive().getOrNull() ?: break }
            assertTrue(last.terminal); assertTrue(last.selectionReady); assertEquals(44, last.loaded); assertEquals(21, last.groups.flatMap { it.streams }.size)
            assertEquals(firstSource.nativePlaybackToken, last.groups.flatMap { it.streams }.single { it.id == firstSource.id }.nativePlaybackToken)
            assertEquals((0 until 22).filter { it != 2 }.map { addon(it).transportUrl }.toSet(), last.groups.map { it.base }.toSet())
            assertEquals(44, transport.calls.get())
        }
    }

    @Test fun `adult sources publish before metadata and first valid metadata does not await all peers`() = runBlocking {
        val endpoint = addon(0).transportUrl
        val transport = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "meta")
        val store = NativeSearchBatchTest.Store(); val runtime = NativeSearchBatchTest.Runtime()
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, transport, true).close()
        val state = JSONObject(store.value!!); val records = JSONObject()
        val value = JSONObject().put("transportUrl", endpoint).put("flags", JSONObject()).put("manifest", JSONObject()
            .put("id", "p0").put("name", "Provider").put("resources", JSONArray(listOf("meta", "stream"))).put("catalogs", JSONArray()))
        records.put(endpoint, JSONObject().put("addedAt", 1).put("removedAt", 0).put("valueAt", 1).put("value", value))
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject().put("records", records).put("order", JSONObject().put("ids", JSONArray())))
        store.value = state.toString()
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = launch { repo.streamUpdates(MediaType.SERIES, "title", "title:1:2", null, null, false).collect { updates.send(it) } }
            val first = withTimeout(2000) { updates.receive() }
            assertEquals(1, first.loaded); assertEquals(2, first.total)
            assertFalse(first.terminal); assertEquals(1, first.groups.flatMap { it.streams }.size)
            assertTrue(first.selectionReady) // the stream resource settled; do not await metadata peers
            assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
            transport.release.countDown(); pending.join()
            val original = first.groups.first().streams.first()
            val playable = repo.resolve(original, Episode("title:1:2", "Two", 1, 2)).getOrThrow()
            assertEquals("title:1:2", playable.playbackContext?.videoId)
            assertEquals(1, playable.playbackContext?.season); assertEquals(2, playable.playbackContext?.episode)
            assertEquals("Fixture", playable.playbackContext?.title) // stable token enriched after metadata
        }
        // Reverse the order. A metadata-only progress update cannot trigger automatic selection.
        val heldStream = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "stream")
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, heldStream).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = launch { NativeCatalogRepository { session }.streamUpdates(MediaType.SERIES, "title", "title:1:2", null, null, false).collect { updates.send(it) } }
            val first = withTimeout(2000) { updates.receive() }
            assertEquals(1, first.loaded); assertEquals(2, first.total)
            assertTrue(first.groups.isEmpty()); assertFalse(first.terminal); assertFalse(first.selectionReady)
            assertTrue(heldStream.entered.await(1, TimeUnit.SECONDS))
            heldStream.release.countDown(); pending.join()
            var last = first
            while (true) { last = updates.tryReceive().getOrNull() ?: break }
            assertEquals(2, last.loaded); assertTrue(last.terminal); assertTrue(last.selectionReady)
            assertNotNull(last.groups.single().streams.single().nativePlaybackToken)
        }
        // JSON object iteration does not determine which peer gets the first metadata slot.
        val metaTransport = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "meta")
        repeat(21) { index ->
            val provider = addon(index + 1).transportUrl
            val peer = JSONObject(value.toString()).put("transportUrl", provider)
            peer.getJSONObject("manifest").put("id", "p${index + 1}")
            records.put(provider, JSONObject().put("addedAt", index + 2).put("removedAt", 0).put("valueAt", index + 2).put("value", peer))
        }
        store.value = state.toString()
        VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner", runtime, store, metaTransport).use { session ->
            val detail = withTimeout(2000) { NativeCatalogRepository { session }.meta(MediaType.SERIES, "title").getOrThrow() }
            assertEquals("title", detail.id); assertEquals("title:1:2", detail.videos.single().id)
            try {
                assertTrue(metaTransport.entered.await(1, TimeUnit.SECONDS))
                assertTrue("The held metadata peer must be cancelled", metaTransport.heldCancelled.await(1, TimeUnit.SECONDS))
                assertTrue(metaTransport.cancelled.get() > 0)
            } finally {
                metaTransport.release.countDown()
            }
        }
    }

    /** Independent transport latches exercise the real session, policy, publication ticket and cache. */
    private class Details(
        val first: JSONObject,
        val peer: JSONObject?,
        val count: Int = 2,
        val kids: Boolean = true,
    ) : AutoCloseable, VortxResourceTransport {
        val admittedFirst = CountDownLatch(1)
        val held = CountDownLatch(1)
        val release = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        val calls = AtomicInteger()
        @Volatile var replacement: JSONObject? = null
        @Volatile var otherReplacement: JSONObject? = null
        private val delegate = NativeSearchBatchTest.Runtime()
        private val runtime = object : VortxRuntimeBindings by delegate {
            override fun resolve(handle: Long, request: String): String {
                val query = JSONObject(request)
                return when (query.getString("kind")) {
                    "installed_addons" -> JSONObject().put("kind", "installed_addons").put("profileId", "owner")
                        .put("addons", JSONArray(List(count) { index ->
                            JSONObject().put("transportUrl", "https://p$index.invalid/manifest.json")
                                .put("manifest", JSONObject().put("id", "$index").put("name", "Fixture")
                                    .put("resources", JSONArray(listOf("meta", "stream"))).put("catalogs", JSONArray()))
                        })).toString()
                    "meta" -> {
                        val candidate = query.getJSONObject("meta")
                        if (candidate.optString("description") == "Original") admittedFirst.countDown()
                        JSONObject().put("kind", "meta").put("meta",
                            if (candidate.optBoolean("blocked")) JSONObject.NULL else candidate).toString()
                    }
                    else -> delegate.resolve(handle, request)
                }
            }
        }
        private class Cancellation : VortxResourceCancellation {
            @Volatile var onCancel: () -> Unit = {}
            override fun cancel() = onCancel()
            override fun close() {}
        }
        override fun makeCancellation(): VortxResourceCancellation = Cancellation()
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson)
            val addon = input.getJSONArray("addons").getJSONObject(0)
            val index = addon.getJSONObject("manifest").getInt("id")
            calls.incrementAndGet()
            val item = otherReplacement?.takeIf { index == 1 } ?: replacement ?: if (count > 1 && index == 0) {
                (cancellation as Cancellation).onCancel = { cancelled.countDown() }
                held.countDown()
                check(release.await(5, TimeUnit.SECONDS))
                peer
            } else {
                if (count > 1) check(held.await(2, TimeUnit.SECONDS))
                first
            }
            val content = if (input.getJSONObject("request").getString("resource") == "stream")
                JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://p$index.invalid/direct")))
            else JSONObject().put("meta", item ?: JSONObject.NULL)
            return JSONObject().put("kind", "resource_result").put("requestId", input.get("requestId"))
                .put("generation", input.get("generation")).put("request", input.get("request")).put("cancelled", false)
                .put("groups", JSONArray().put(JSONObject().put("addonId", addon.getString("id"))
                    .put("status", "ready").put("content", content))).toString()
        }
        val session: VortxNativeSession
        val repo: NativeCatalogRepository
        init {
            val scope = VortxAccountScope("series-details", "owner")
            val store = NativeSearchBatchTest.Store()
            val transport = object : VortxResourceTransport by this {}
            VortxNativeSession.open(scope, "Owner", runtime, store, transport, true).close()
            val state = JSONObject(store.value!!)
            state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner")
                .getJSONObject("parental").put("kids", kids)
            store.value = state.toString()
            session = VortxNativeSession.open(scope, "Owner", runtime, store, transport)
            repo = NativeCatalogRepository {
                // Adult receipts skip the parental projection. Observe the publication guard
                // after the two held transports have started to keep their order deterministic.
                if (!kids && calls.get() >= 2) admittedFirst.countDown()
                session
            }
        }
        suspend fun load() = repo.meta(MediaType.SERIES, "tt1234567")
        suspend fun cached() = repo.peekMeta(MediaType.SERIES, "tt1234567")
        fun awaitFirst() {
            assertTrue(held.await(2, TimeUnit.SECONDS))
            assertTrue(admittedFirst.await(2, TimeUnit.SECONDS))
        }
        override fun close() { release.countDown(); session.close() }
    }

    private fun detail() = JSONObject().put("id", "tt1234567").put("type", "series").put("name", "First")
        .put("description", "Original").put("releaseInfo", "2022–").put("poster", "first-poster")
    private fun row(id: String = "tt1234567:1:2", season: Any = 1, number: Any = 2) =
        JSONObject().put("id", id).put("season", season).put("episode", number).put("title", "Two")
    private fun episodes(vararg videos: JSONObject) = detail().put("description", "Other").put("poster", "other-poster")
        .put("videos", JSONArray(videos.toList()))

    @Test fun selectedProviderAloneSuppliesTheCastRolesAndWriter() = runBlocking {
        val cast = JSONArray().put(JSONObject().put("name", " Ada ").put("character", "Captain")
            .put("url", "https://hidden.invalid").put("id", 42)).put("Ben").put(JSONObject.NULL).put(7)
            .put(JSONObject("""{"name":"Cy","roles":[{"character":"Pilot"}]}"""))
            .put("https://hidden.invalid").put("x".repeat(161))
        val primary = detail().put("cast", cast).put("writer", JSONArray().put(JSONObject().put("name", "Author")))
            .put("director", "Director")
            .put("links", JSONArray("""[{"category":"Actor","name":"Dana","role":"Doctor"},{"category":"Writer","name":"Author"}]"""))
        val donor = episodes(row()).put("cast", JSONArray().put("Replacement")).put("writers", JSONArray().put("Other"))
        for (peer in listOf(donor, null)) {
            Details(primary, peer).use { fixture ->
                val pending = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val shown = withTimeout(2_000) { pending.await() }.getOrThrow()
                assertEquals(listOf("Ada", "Ben", "Cy", "Dana"), shown.cast)
                assertEquals(listOf("Author"), shown.writers)
                assertEquals(listOf("Director"), shown.directors)
                assertEquals(listOf("Captain", "Pilot", "Doctor"), shown.castCredits.mapNotNull { it.character })
                assertTrue(shown.castCredits.all { !it.isTappable && it.profileUrl == null })
                val foreign = com.vortx.android.person.CastMember(1, "Replacement", "Wrong", null)
                assertEquals(shown.castCredits, shown.displayCast(listOf(foreign)))
                assertTrue(shown.videos.isEmpty())
                assertEquals(if (peer == null) 0 else 1, shown.supplementalEpisodes.size)
                assertEquals(shown.castCredits, fixture.cached()!!.castCredits)
            }
        }
    }

    @Test fun settledCreditRowsUseAppliedOrderAndBoundOldFlatNames() {
        fun entry(index: Int, item: JSONObject) = JSONObject().put("request", JSONObject().put("base", addon(index).transportUrl))
            .put("content", JSONObject().put("type", "Ready").put("content", item))
        val first = entry(0, detail().put("cast", JSONArray(List(200) { "Actor $it" })).put("writer", "Author"))
        val second = entry(1, episodes(row()).put("writer", "Other"))
        for (pages in listOf(listOf(first, second), listOf(second, first))) {
            val shown = requireNotNull(EngineState.parseMetaDetail(JSONObject().put("metaItems", JSONArray(pages)).toString(),
                listOf(addon(0).transportUrl, addon(1).transportUrl)))
            assertEquals(64, shown.cast.size)
            assertEquals("Actor 0", shown.cast.first())
            assertEquals(listOf("Author"), shown.writers)
            assertTrue(shown.videos.isEmpty())
        }
    }

    @Test fun delayedApprovedPeerSuppliesOnlyEpisodesToFirstDescription() = runBlocking {
        val streams = JSONArray().put(JSONObject().put("url", "https://other.invalid/not-authority"))
        val donor = episodes(row().put("streams", streams).put("thumbnail", "https://other.invalid/untrusted"),
            row("opaque-three", 1, 3)).put("streams", streams).put("trailerStreams", JSONArray().put(JSONObject().put("ytId", "not-a-route")))
        Details(detail(), donor, count = 5).use { fixture ->
            val result = async(Dispatchers.IO) { fixture.load() }
            fixture.awaitFirst()
            assertNull("a provisional detail must not reach the cache", fixture.cached())
            fixture.release.countDown()
            val actual = withTimeout(2_000) { result.await() }.getOrThrow()
            assertEquals("Original", actual.description)
            assertEquals("first-poster", actual.poster)
            assertNull(actual.trailerYouTubeId)
            assertTrue(actual.videos.isEmpty())
            assertEquals(listOf("tt1234567:1:2", "opaque-three"), actual.supplementalEpisodes.map { it.id })
            assertEquals(Episode("tt1234567:1:2", "Two", 1, 2), actual.supplementalEpisodes.first())
            assertTrue(actual.orderedEpisodes.isEmpty())
            assertTrue(fixture.cached()!!.supplementalEpisodes.isEmpty())
            assertTrue(actual.copy().supplementalEpisodes.isEmpty())
            assertEquals("no new provider may start to fill a gap", 2, fixture.calls.get())
            fixture.replacement = episodes(row("replacement"))
            fixture.load().getOrThrow()
            assertTrue("an older request no longer owns its list", actual.supplementalEpisodes.isEmpty())
        }
    }

    @Test fun invalidPeersNeverReplaceFirstOrInventAnEpisodeIdentity() = runBlocking {
        for (donor in listOf(null, episodes(), episodes(row()).put("type", "movie"),
            episodes(row()).put("id", "tt8888888"), episodes(row()).put("releaseInfo", "2010"),
            episodes(row(), row()), episodes(row(), row("other")), episodes(row("tt1234567")),
            episodes(row("tt9999999:1:2")), episodes(row("tt1234567:1:3")), episodes(row("https://other.invalid/video")),
            episodes(row(".")), episodes(row("..")),
            episodes(row(season = -1)), episodes(row(number = 2.5)), episodes(row(number = "2")), episodes(row().put("id", 2)))) {
            Details(detail(), donor).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val actual = withTimeout(2_000) { result.await() }.getOrThrow()
                assertEquals("Original", actual.description)
                assertTrue(actual.videos.isEmpty())
                assertTrue(actual.supplementalEpisodes.isEmpty())
                assertEquals(actual, fixture.cached())
            }
        }
    }

    @Test fun noLiveScheduledOrUncertainYearPeerCanSupplyAnEpisodeRoute() = runBlocking {
        val scheduled = JSONObject().put("hasScheduledVideos", true)
        for ((first, peer) in listOf(
            detail().put("behaviorHints", scheduled) to episodes(row()),
            detail() to episodes(row()).put("behaviorHints", scheduled),
            detail() to episodes(row().put("type", "SPORTS")),
            detail() to episodes(row().put("isLive", true)),
            detail() to episodes(row().put("released", "2999-04-01T07:00:00Z")),
            detail() to episodes(row().put("released", "2999-04-01")),
            detail() to episodes(row()).put("releaseInfo", "Unknown"),
            detail() to episodes(row()).put("releaseInfo", " 2017–"),
            detail() to episodes(row()).put("releaseInfo", "0000"),
        )) {
            Details(first, peer).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val actual = result.await().getOrThrow()
                assertTrue(actual.supplementalEpisodes.isEmpty())
                assertEquals("Original", actual.description)
            }
        }
    }

    @Test fun supplementalDatesCannotBeCoercedToUndatedEpisodes() = runBlocking {
        for (date in listOf(JSONObject.NULL, false, 1234, JSONObject().put("date", "2022-01-11"),
                JSONArray().put("2022-01-11"))) {
            Details(detail(), episodes(row().put("released", date))).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val rows = result.await().getOrThrow().supplementalEpisodes
                if (date === JSONObject.NULL) assertNull(rows.single().released)
                else assertTrue(rows.isEmpty())
            }
        }
    }

    @Test fun exactMatchingSeriesCanUseALocalisedTitleWithoutYearEvidence() = runBlocking {
        val peer = episodes(row().put("released", "2022-01-11")).put("name", "Other language")
            .also { it.remove("releaseInfo") }
        Details(detail(), peer).use { fixture ->
            val result = async(Dispatchers.IO) { fixture.load() }
            fixture.awaitFirst()
            fixture.release.countDown()
            val actual = result.await().getOrThrow()
            assertEquals("First", actual.name)
            assertEquals("tt1234567:1:2", actual.supplementalEpisodes.single().id)
        }
    }

    @Test fun seriesGraceExpiresWithoutPublishingLatePeerOrStartingQueuedWork() = runBlocking {
        Details(detail(), episodes(row()), count = 6).use { fixture ->
            val result = async(Dispatchers.IO) { fixture.load() }
            fixture.awaitFirst()
            val actual = withTimeout(1_500) { result.await() }.getOrThrow()
            assertTrue(actual.videos.isEmpty())
            assertTrue(actual.supplementalEpisodes.isEmpty())
            assertTrue(fixture.cancelled.await(1, TimeUnit.SECONDS))
            fixture.release.countDown()
            assertEquals(actual, fixture.cached())
            assertEquals(2, fixture.calls.get())
        }
    }

    @Test fun revokedKidsEvidenceAndOwnerChangeCannotPublishDelayedEpisodes() = runBlocking {
        for (switchOwner in listOf(false, true)) {
            Details(detail(), episodes(row()).put("blocked", !switchOwner)).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                if (switchOwner) {
                    for (profile in listOf("guest", "owner")) {
                        fixture.session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", profile)))
                    }
                }
                fixture.release.countDown()
                assertTrue(withTimeout(2_000) { result.await() }.isFailure)
                assertNull(fixture.cached())
            }
        }
    }

    @Test fun cancelledOrSupersededGraceCannotResurrectStaleDetails() = runBlocking {
        for (replace in listOf(false, true)) {
            Details(detail(), episodes(row())).use { fixture ->
                val original = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                if (replace) {
                    fixture.replacement = episodes(row("fresh", 2, 3))
                    assertEquals("fresh", fixture.load().getOrThrow().videos.single().id)
                    assertTrue(withTimeout(2_000) { original.await() }.isFailure)
                } else original.cancelAndJoin()
                assertTrue(fixture.cancelled.await(1, TimeUnit.SECONDS))
                fixture.release.countDown()
                if (replace) assertEquals("fresh", fixture.cached()!!.videos.single().id)
                else assertNull(fixture.cached())
            }
        }
    }

    @Test fun lateFirstReceiptCannotSpendTheDetailWatchdogOnAnEpisodePeer() {
        assertEquals(450L, episodePeerWaitMs(1_000, 0))
        assertEquals(20L, episodePeerWaitMs(10_980, 0))
        assertEquals(10L, episodePeerWaitMs(2_000, 440))
        assertEquals(0L, episodePeerWaitMs(11_100, 0))
        assertEquals(0L, episodePeerWaitMs(2_000, 500))
    }

    @Test fun pendingEpisodeMetadataUsesTheLatestLocalPolicyAcrossSameViewerSync() = runBlocking {
        for (kids in listOf(false, true)) for (changeSource in listOf(false, true)) {
            Details(detail(), episodes(row()), kids = kids).use { fixture ->
                val original = fixture.session.read()
                val previous = original.state.getJSONObject("hostProfilePreferences")
                val pending = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                val prefs = JSONObject(previous.toString()).put("owner",
                    JSONObject().put("playback", if (changeSource) JSONObject().put("hdrOnly", true)
                        else JSONObject().put("subSize", "large")))
                fixture.session.dispatch(emptyList(), original.owner, hostProfiles = prefs, notifyMutation = false,
                    baselineHostProfiles = previous)
                fixture.release.countDown()
                val reply = withTimeout(2_000) { pending.await() }
                assertFalse(fixture.session.accepts(original.owner))
                assertTrue(fixture.session.acceptsMediaOwner(original.owner))
                if (changeSource) {
                    assertFalse(fixture.session.acceptsSelectionOwner(original.owner))
                    assertTrue(reply.isFailure)
                    assertNull(fixture.cached())
                } else {
                    assertTrue(fixture.session.acceptsSelectionOwner(original.owner))
                    assertEquals(1, reply.getOrThrow().supplementalEpisodes.size)
                    assertNotNull(fixture.cached())
                    val current = fixture.session.read()
                    fixture.session.dispatch(emptyList(), current.owner, hostProfiles = JSONObject(prefs.toString()).also {
                        it.getJSONObject("owner").put("avatar", "changed")
                    }, notifyMutation = false, baselineHostProfiles = prefs)
                    assertNotNull(fixture.cached())
                }
            }
        }
    }

    @Test fun ownerRevocationRemovesAlreadyReturnedEpisodeChoices() = runBlocking {
        Details(detail(), episodes(row())).use { fixture ->
            val result = async(Dispatchers.IO) { fixture.load() }
            fixture.awaitFirst()
            fixture.release.countDown()
            val detail = result.await().getOrThrow()
            assertEquals(1, detail.supplementalEpisodes.size)
            for (profile in listOf("guest", "owner")) {
                fixture.session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", profile)))
            }
            assertTrue(detail.supplementalEpisodes.isEmpty())
            assertNull(fixture.cached())
        }
    }

    @Test fun retiredMountCannotKeepOfferingItsRowsWhileItsSessionAwaitsDisposal() = runBlocking {
        Details(detail(), episodes(row())).use { fixture ->
            val result = async(Dispatchers.IO) { fixture.load() }
            fixture.awaitFirst()
            fixture.release.countDown()
            val shown = result.await().getOrThrow()
            assertEquals(1, shown.supplementalEpisodes.size)
            com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
            assertTrue(shown.supplementalEpisodes.isEmpty())
        }
    }

    @Test fun moviesCompleteSeriesAndLastEmptyResponseHaveNoGraceWait() = runBlocking {
        val film = detail().put("type", "movie")
        for ((first, type, count) in listOf(Triple(film, MediaType.MOVIE, 2),
            Triple(episodes(row()), MediaType.SERIES, 2), Triple(detail(), MediaType.SERIES, 1))) {
            Details(first, null, count, kids = false).use { fixture ->
                val actual = withTimeout(350) { fixture.repo.meta(type, "tt1234567") }.getOrThrow()
                assertEquals(type, actual.type)
                assertEquals(if (first.has("videos")) 1 else 0, actual.videos.size)
            }
        }
    }

    @Test fun explicitLookupRejectsAConflictingFreshPeerBeforePublishingAnySource() = runBlocking {
        val embedded = JSONArray().put(JSONObject().put("url", "https://other.invalid/conflict"))
        val conflict = episodes(row(number = 3).put("streams", embedded))
        for (fresh in listOf(conflict, episodes(row()).put("releaseInfo", "2010"), episodes(row("other")))) {
            Details(detail(), episodes(row())).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val shown = result.await().getOrThrow()
                val selected = shown.supplementalEpisodes.single()
                fixture.replacement = episodes(row())
                fixture.otherReplacement = fresh
                var published = false
                val failure = runCatching {
                    fixture.repo.manualEpisodeStreams(shown, selected).collect { update ->
                        if (update.groups.any { it.streams.isNotEmpty() }) published = true
                    }
                }.exceptionOrNull()
                assertFalse("even an early direct row must wait for the identity checks", published)
                assertTrue(failure is IllegalStateException)
            }
        }
    }

    @Test fun onlyAnExplicitFreshSelectionCanResolveAndKidsStillRequireIndependentEvidence() = runBlocking {
        for (kids in listOf(false, true)) {
            Details(detail(), episodes(row()), kids = kids).use { fixture ->
                val result = async(Dispatchers.IO) { fixture.load() }
                fixture.awaitFirst()
                fixture.release.countDown()
                val shown = result.await().getOrThrow()
                val selected = shown.supplementalEpisodes.single()
                fixture.replacement = detail()
                var pick: com.vortx.android.model.StreamSource? = null
                val loaded = runCatching {
                    fixture.repo.manualEpisodeStreams(shown, selected).collect { update ->
                        update.groups.flatMap { it.streams }.firstOrNull()?.let { pick = it }
                    }
                }
                if (kids) {
                    assertTrue(loaded.isFailure)
                    assertNull(pick)
                } else {
                    loaded.getOrThrow()
                    val source = requireNotNull(pick)
                    assertTrue(fixture.repo.resolveExplicitPick(source, selected.copy(episode = 3)).isFailure)
                    val chosen = fixture.repo.resolveExplicitPick(source, selected).getOrThrow()
                    assertEquals(selected.id, chosen.playbackContext?.videoId)
                    assertNull(chosen.playbackContext?.episode)
                }
            }
        }
    }

    private fun rowTransport(adjust: (JSONObject, JSONObject) -> Unit): VortxResourceTransport {
        val base = Transport(emptySet(), 0)
        return object : VortxResourceTransport by base {
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                val output = JSONObject(base.load(requestJson, cancellation))
                adjust(JSONObject(requestJson), output)
                return output.toString()
            }
        }
    }

    private fun rowEntry(slot: Int, status: String, count: Int, ordinals: List<Int>) =
        JSONObject().put("slot", slot).put("status", status).put("count", count)
            .put("ordinals", JSONArray().also { array -> ordinals.forEach { array.put(it) } })

    @Test fun `optional data never pushes a multibyte request above the native byte ceiling`() = runBlocking {
        val base = Transport(emptySet(), 0)
        val sizes = mutableListOf<Int>()
        val reports = mutableListOf<Boolean>()
        val transport = object : VortxResourceTransport by base {
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                sizes += requestJson.toByteArray().size
                reports += JSONObject(requestJson).has("streamRows")
                return base.load(requestJson, cancellation)
            }
        }
        VortxResourceBridge(transport).use { bridge ->
            suspend fun padded(len: Int) {
                val manifest = JSONObject().put("name", "é" + "x".repeat(len)).toString()
                val page = bridge.load("test", stream, listOf(addon(0).copy(manifestJson = manifest)), observeStreamRows = true)
                assertEquals("ready", page.groups.single().status)
            }
            padded(0)
            val limit = 2 * 1024 * 1024
            val remaining = limit - sizes.first()
            padded(remaining)
            padded(remaining + 1)
            assertEquals(listOf(true, true, false), reports)
            assertEquals(limit, sizes[1])
            assertTrue(sizes[2] < limit)
        }
    }

    @Test fun `only direct opted in stream requests carry fresh nonce and missing or replayed reports never retry`() = runBlocking {
        val calls = AtomicInteger()
        val seen = mutableListOf<String>()
        val transport = rowTransport { input, output ->
            calls.incrementAndGet()
            val option = input.optJSONObject("streamRows") ?: return@rowTransport
            assertEquals(1, option.getInt("version"))
            assertEquals(2, option.length())
            val nonce = option.getString("nonce")
            assertTrue(nonce.matches(Regex("[0-9a-f]{32}")) && nonce.any { it != '0' })
            seen += nonce
            if (seen.size > 1) output.put("streamRows", option.put("nonce", seen[0])
                .put("groups", JSONArray().put(rowEntry(0, "complete", 1, listOf(0)))))
        }
        val one = listOf(addon(0))
        VortxResourceBridge(transport).use { bridge ->
            bridge.load("test", stream, one)
            bridge.load("test", meta, one, observeStreamRows = true)
            bridge.load("test", stream, List(33, ::addon), observeStreamRows = true)
        }
        assertTrue(seen.isEmpty())
        repeat(2) {
            VortxResourceBridge(transport).use { bridge ->
                val page = bridge.load("test", stream, one, observeStreamRows = true)
                assertEquals(1L, page.generation)
                assertNull(page.rowCounts)
                assertEquals("ready", page.groups.single().status)
            }
        }
        assertEquals(5, calls.get())
        assertEquals(2, seen.distinct().size)
    }

    @Test fun `malformed legacy group is counted by original slot and never delivers recovered rows`() = runBlocking {
        val transport = rowTransport { input, output ->
            output.getJSONArray("groups").put(JSONObject().put("addonId", "p2").put("status", "error")
                .put("error", JSONObject().put("code", "malformed")))
            output.put("streamRows", input.getJSONObject("streamRows").put("groups", JSONArray()
                .put(rowEntry(0, "complete", 1, listOf(0)))
                .put(rowEntry(2, "partial", 100, (0..99).filter { it != 37 }))))
        }
        VortxResourceBridge(transport).use { bridge ->
            val page = bridge.load("test", stream, List(3, ::addon), observeStreamRows = true)
            assertTrue(page.groups.last().items(stream.resource).isEmpty())
            assertEquals(NativeStreamRows.Counts(101, 100, mapOf("complete" to 1, "partial" to 1), 1), page.rowCounts)
            assertEquals(page.rowCounts, NativeProviderResultBudget().admit(page).rowCounts)
            assertNull(NativeProviderResultBudget(0).admit(page).rowCounts)
            assertNull(page.copy(ownerId = "other").rowCounts)
            assertNull(page.copy(requestId = "other").rowCounts)
            assertNull(page.copy(generation = page.generation + 1).rowCounts)
        }
    }

    @Test fun `invalid ordinal evidence cannot alter the accepted batch or count a stale target`() {
        val addons = List(3, ::addon)
        val nonce = "a".repeat(32)
        val bad = VortxResourceGroup("p2", "error", null, "malformed")
        fun read(entry: JSONObject, group: VortxResourceGroup = bad) = NativeStreamRows.read(
            JSONObject().put("nonce", nonce).put("version", 1).put("groups", JSONArray().put(entry)),
            nonce, addons, listOf(group), intArrayOf(0))
        for (entry in listOf(
            rowEntry(1, "partial", 3, listOf(0)), rowEntry(2, "partial", 3, listOf(1, 0)),
            rowEntry(2, "partial", 3, listOf(1, 1)), rowEntry(2, "partial", 3, listOf(3)),
            rowEntry(2, "complete", 2, listOf(0)), rowEntry(2, "partial", 257, listOf(0)),
            rowEntry(2, "invalid", 1, listOf(0)), rowEntry(2, "partial", 2, listOf(0)).put("count", "2"),
            rowEntry(2, "unknown", 0, emptyList()), rowEntry(2, "empty", 0, emptyList()).put("extra", 1),
        )) assertNull(read(entry))
        val empty = rowEntry(2, "empty", 0, emptyList())
        assertNull(NativeStreamRows.read(JSONObject().put("version", 1).put("nonce", nonce)
            .put("groups", JSONArray()), nonce, addons, emptyList(), IntArray(0)))
        assertNull(read(empty))
        assertNull(read(empty, bad.copy(status = "timeout", errorCode = "timeout")))
        assertNull(read(empty, bad.copy(errorCode = "body_too_large")))
        assertEquals(1, read(rowEntry(2, "invalid", 4, emptyList()))?.statuses?.get("invalid"))
        assertEquals(1, read(rowEntry(2, "malformed", 0, emptyList()))?.statuses?.get("malformed"))
        val pages = legs(5).map { leg -> page(leg).also {
            it.rowCounts = NativeStreamRows.Counts(256, 256, mapOf("complete" to 1), 0)
        } }
        assertEquals(1024, NativeStreamRows.total(pages.take(4), stream, List(4, ::addon))?.rows)
        assertNull(NativeStreamRows.total(pages, stream, List(5, ::addon)))
        assertNull(NativeStreamRows.total(pages.take(3).reversed(), stream, addons))
        assertNull(NativeStreamRows.total(pages.take(3), stream.copy(id = "other"), addons))
        assertNull(NativeStreamRows.total(pages.take(2), stream, addons))
    }

    private fun movieSession(transport: VortxResourceTransport, kids: Boolean = false,
                             runtime: VortxRuntimeBindings = NativeSearchBatchTest.Runtime(),
                             onlyIMDbStreams: Boolean = false, secondProvider: Boolean = false,
                             providerCount: Int = if (secondProvider) 2 else 1): VortxNativeSession {
        val store = NativeSearchBatchTest.Store()
        val scope = VortxAccountScope("movie-fixture", "owner")
        VortxNativeSession.open(scope, "Owner", runtime, store, transport, true).close()
        val state = JSONObject(store.value!!)
        state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner")
            .getJSONObject("parental").put("kids", kids)
        val endpoint = addon(0).transportUrl
        val manifest = JSONObject().put("id", "p0").put("name", "Provider")
            .put("resources", JSONArray(listOf("meta", "stream"))).put("catalogs", JSONArray())
            .put("types", JSONArray(listOf("movie")))
        if (onlyIMDbStreams) manifest.put("resources", JSONArray().put("meta").put(JSONObject()
            .put("name", "stream").put("types", JSONArray().put("movie")).put("idPrefixes", JSONArray().put("tt"))))
        val value = JSONObject().put("transportUrl", endpoint).put("flags", JSONObject()).put("manifest", manifest)
        val records = JSONObject().put(endpoint, JSONObject().put("addedAt", 1).put("removedAt", 0)
            .put("valueAt", 1).put("value", value))
        for (index in 1 until providerCount) {
            val other = addon(index).transportUrl
            val record = JSONObject(records.getJSONObject(endpoint).toString()).put("addedAt", index + 1)
            record.getJSONObject("value").put("transportUrl", other).getJSONObject("manifest")
                .put("id", "p$index").put("name", "Other")
            records.put(other, record)
        }
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject()
            .put("records", records).put("order", JSONObject().put("ids", JSONArray())))
        store.value = state.toString()
        return VortxNativeSession.open(scope, "Owner", runtime, store, transport)
    }

    @Test fun onlyTheBoundInstallationCanTakeAnEarlySlotForNext() = runBlocking {
        val episode = Episode("title:1:2", "Two", 1, 2)
        for (mode in listOf("next", "preparation", "retry", "linked", "label", "lookalike", "profile", "revoked")) {
            val transport = Transport(emptySet(), 0)
            val entered = Channel<String>(Channel.UNLIMITED)
            val release = CountDownLatch(1)
            val watched = AtomicReference<String>()
            val replies = object : VortxResourceTransport by transport {
                override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                    val wire = JSONObject(requestJson)
                    val request = wire.getJSONObject("request")
                    if (request.getString("resource") == "stream" && request.getString("id") == episode.id) {
                        val id = wire.getJSONArray("addons").getJSONObject(0).getString("id")
                        entered.trySend(id)
                        if (id != watched.get()) check(release.await(5, TimeUnit.SECONDS))
                    }
                    return transport.load(requestJson, cancellation)
                }
            }
            movieSession(replies, providerCount = 9).use { session ->
                val saved = mutableMapOf<String, String>()
                val routes = AddonUsenetStore(saved::get) { key, value -> saved[key] = value; true }
                val repo = NativeCatalogRepository(addonRoutes = routes) { session }
                val original = repo.streamUpdates(MediaType.SERIES, "title", "title:1:1").last().groups
                val chosen = original.single { it.addonSlot == 8 }.streams.single()
                val exact = requireNotNull(chosen.sourceInstallation)
                val installed = original.sortedBy { it.addonSlot }.map { VortxResourceAddon.fromTransportUrl(it.base).id }
                watched.set(installed.last())
                if (mode == "profile") for (id in listOf("guest", "owner")) {
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", id)))
                }
                if (mode == "revoked") {
                    val prior = requireNotNull(exact.serviceRoutes)
                    assertTrue(routes.save(prior, prior.routes.copy(addon = false)))
                    assertFalse(prior.current())
                }
                val hint = when (mode) {
                    "label" -> null
                    "lookalike" -> SourceInstallation(exact.usenetRouteSlot, exact.serviceRoutes)
                    else -> exact
                }
                val prepared = if (mode == "preparation")
                    requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "title", episode, advanceInstallation = hint))
                else null
                val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
                val worker = launch(Dispatchers.Default) {
                    val flow = if (mode == "linked") {
                        val detail = MetaDetail("title", MediaType.SERIES, "Fixture", videos = listOf(episode))
                        repo.mediaServerStreams(detail, episode.id, advanceInstallation = hint) { _, _, _, _, _ -> emptyList() }
                    } else prepared?.updates() ?: repo.streamUpdates(MediaType.SERIES, "title", episode.id,
                        wantedAddon = chosen.addon, forceRefresh = mode == "retry", advanceInstallation = hint)
                    flow.collect { updates.send(it) }
                }
                try {
                    withTimeout(3_000) {
                        val count = if (prepared == null) 8 else 7
                        val admitted = List(count) { entered.receive() }.toSet()
                        if (hint !== exact || mode == "profile" || mode == "revoked") {
                            assertEquals(mode, installed.take(count).toSet(), admitted)
                        } else {
                            assertTrue("$mode omitted the watched installation", watched.get() in admitted)
                            var next = updates.receive()
                            while (next.groups.isEmpty() || mode != "linked" && next.settledEpisodeSources[exact] == null) {
                                assertFalse(next.terminal)
                                next = updates.receive()
                            }
                            if (mode == "linked") assertTrue(next.settledEpisodeSources.isEmpty())
                            assertFalse(next.selectionReady)
                            val first = next.groups.single().streams.single()
                            assertSame(exact, first.sourceInstallation)
                            assertEquals(8, next.groups.single().addonSlot)
                            release.countDown()
                            while (!next.terminal) next = updates.receive()
                            assertEquals(original.map { it.base }, next.groups.map { it.base })
                            assertEquals(first.nativePlaybackToken, next.groups.last().streams.single().nativePlaybackToken)
                            val alternative = next.groups.first().streams.single()
                            val resolved = prepared?.resolve(alternative) ?: repo.resolve(alternative, episode)
                            assertEquals(alternative.url, resolved.getOrThrow().url)
                        }
                        release.countDown()
                        worker.join()
                        assertEquals(36, transport.calls.get())
                    }
                } finally {
                    release.countDown()
                    worker.cancelAndJoin()
                    prepared?.close()
                }
            }
        }
    }

    @Test fun partialEpisodeReadinessIsScopedToOneCompleteInstallationAndNeverOpensOrdinarySelection() = runBlocking {
        val episode = Episode("title:1:2", "Two", 1, 2)
        for (prepared in listOf(false, true)) {
            val transport = Transport(emptySet(), 1, holdFirstResource = "stream")
            movieSession(transport, secondProvider = true).use { session ->
                val repo = NativeCatalogRepository { session }
                val preparation = if (prepared) requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "title", episode)) else null
                val replies = preparation?.updates() ?: repo.streamUpdates(MediaType.SERIES, "title", episode.id)
                var finished: SourceInstallation? = null
                try {
                    withTimeout(3_000) {
                        replies.collect { update ->
                            if (update.loaded < 3) assertTrue(update.settledEpisodeSources.isEmpty())
                            if (update.loaded == 3) {
                                assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
                                assertFalse(update.selectionReady)
                                assertFalse(update.terminal)
                                val row = update.groups.single().streams.single()
                                val installation = requireNotNull(row.sourceInstallation)
                                assertEquals(setOf(installation), update.settledEpisodeSources.keys)
                                assertEquals(episode.id, update.settledEpisodeSources[installation]?.id)
                                finished = installation
                                transport.release.countDown()
                            }
                            if (update.terminal) {
                                assertTrue(update.selectionReady)
                                assertEquals(2, update.groups.size)
                                assertEquals(1, update.groups.count { it.streams.single().sourceInstallation === finished })
                            }
                        }
                    }
                    assertNotNull(finished)
                    assertEquals(4, transport.calls.get())
                } finally {
                    transport.release.countDown()
                    preparation?.close()
                }
            }
        }
    }

    @Test fun acceptedEarlyPreparationKeepsOneLookupAndBindsTheLateAlternative() = runBlocking {
        val episode = Episode("title:1:2", "Two", 1, 2)
        val transport = Transport(emptySet(), 1, holdFirstResource = "stream")
        movieSession(transport, secondProvider = true).use { session ->
            val repo = NativeCatalogRepository { session }
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "title", episode))
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val ticket = slot.begin(1)
            try {
                val advance = PreparedEpisodeSlot.Advance(this) { it.settledEpisodeSources.isNotEmpty() }
                assertTrue(slot.prepare(ticket, episode.id, preparation, { it.single().streams.single() },
                    timeoutMs = 3_000, advance = advance))
                assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
                val prepared = requireNotNull(slot.claim(episode.id)).episode
                assertTrue(prepared.hasPendingSources)
                assertEquals(prepared.source.url, prepared.playable.url)
                assertEquals(episode.id, prepared.playable.playbackContext?.videoId)
                var picker = emptyList<StreamGroup>()
                val resolution = preparedEpisodeHandoff(prepared, commitGate = PlayerSourceSwitchCommitGate(),
                    isCurrent = { slot.accepts(ticket) }, install = { picker = it }, rollback = {})
                assertTrue(resolution.commitIfCurrent { true })
                assertEquals(prepared.source, picker.single().streams.single())
                assertEquals(1L, transport.heldCancelled.count)
                slot.invalidate()
                transport.release.countDown()
                var terminal = false
                withTimeout(3_000) {
                    prepared.followSources({ true }) { update ->
                        picker = preparation.groups
                        terminal = update.terminal && update.selectionReady
                    }
                }
                assertTrue(terminal)
                assertEquals(2, picker.size)
                val rows = picker.flatMap { it.streams }
                assertTrue(prepared.source in rows)
                val alternate = rows.single { it.sourceInstallation !== prepared.source.sourceInstallation }
                assertEquals(alternate.url, repo.resolve(alternate, episode).getOrThrow().url)
                assertEquals(4, transport.calls.get())
                assertEquals(4, transport.wires.map {
                    it.getJSONObject("request").getString("resource") to it.getJSONArray("addons").getJSONObject(0).getString("id")
                }.distinct().size)
            } finally {
                transport.release.countDown()
                preparation.close()
            }
        }
    }

    @Test fun `compatible movie provider receives one preferred video request and retains the original title on refresh`() = runBlocking {
        val transport = Transport(slow = emptySet(), enteredCount = 0)
        val catalog = "tmdb:123"
        val video = "tt700001"
        val replies = object : VortxResourceTransport by transport {
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                val result = JSONObject(transport.load(requestJson, cancellation))
                val request = result.getJSONObject("request")
                val content = result.getJSONArray("groups").getJSONObject(0).getJSONObject("content")
                if (request.getString("resource") == "meta") {
                    content.getJSONObject("meta").put("videos", JSONArray()).put("streams", JSONArray())
                        .put("behaviorHints", JSONObject().put("defaultVideoId", video))
                } else if (request.getString("id") != video) {
                    content.put("streams", JSONArray())
                }
                return result.toString()
            }
        }
        movieSession(replies).use { session ->
            val repo = NativeCatalogRepository { session }
            assertEquals(catalog, repo.meta(MediaType.MOVIE, catalog).getOrThrow().id)
            for (refresh in listOf(false, true)) {
                transport.wires.clear()
                val updates = mutableListOf<com.vortx.android.data.StreamLoadUpdate>()
                repo.streamUpdates(MediaType.MOVIE, catalog, null, null, null, refresh).collect { updates += it }
                val requests = transport.wires.map { it.getJSONObject("request") }
                assertEquals(listOf(video), requests.filter { it.getString("resource") == "stream" }.map { it.getString("id") })
                assertEquals(listOf(catalog), requests.filter { it.getString("resource") == "meta" }.map { it.getString("id") })
                val last = updates.last()
                assertTrue(last.terminal && last.selectionReady)
                val chosen = last.groups.flatMap { it.streams }.single()
                assertEquals(catalog, repo.resolve(chosen, null).getOrThrow().playbackContext?.contentId)
            }
        }
    }

    @Test fun `cancelling a movie fallback retires both requests without publishing an empty first result`() = runBlocking {
        val first = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "movie", "tt700001")
        val original = first.copy(id = "tmdb:123")
        val provider = addon(0)
        val leg = NativeProviderLeg(first, provider, original)
        val retry = CompletableDeferred<Unit>()
        val events = mutableListOf<String>()
        val job = launch {
            collectNativeProviderBatch(listOf(leg), load = { attempt ->
                events += attempt.request.id
                if (attempt.request == original) {
                    retry.complete(Unit)
                    awaitCancellation()
                }
                VortxResourceSnapshot("owner", "preferred", 1, first,
                    listOf(VortxResourceGroup(provider.id, "ready", """{"streams":[]}""", null)),
                    mapOf(provider.id to provider.transportUrl), singleEmptyStream = true)
            }) { events += "published" }
        }
        try { withTimeout(2_000) { retry.await() } } finally { job.cancelAndJoin() }
        assertEquals(listOf(first.id, original.id), events)
        assertEquals(first, leg.servedRequest)
    }

    @Test fun `only a valid empty movie result retries on the catalog ID without losing its playback identity`() = runBlocking {
        val catalog = "tmdb:123"
        val preferred = "tt700001"
        for (mode in listOf("recover", "both-empty", "failed", "invalid", "only-tt")) {
            val transport = Transport(slow = emptySet(), enteredCount = 0)
            val replies = object : VortxResourceTransport by transport {
                override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                    val result = JSONObject(transport.load(requestJson, cancellation))
                    val request = result.getJSONObject("request")
                    val group = result.getJSONArray("groups").getJSONObject(0)
                    val content = group.getJSONObject("content")
                    if (request.getString("resource") == "meta") {
                        content.getJSONObject("meta").put("videos", JSONArray())
                            .put("behaviorHints", JSONObject().put("defaultVideoId", preferred))
                    } else if (mode == "failed") {
                        group.put("status", "timeout").remove("content")
                    } else if (mode == "invalid") {
                        content.put("streams", "invalid")
                    } else if (request.getString("id") == preferred || mode == "both-empty") {
                        content.put("streams", JSONArray())
                    }
                    return result.toString()
                }
            }
            movieSession(replies, onlyIMDbStreams = mode == "only-tt").use { session ->
                val repo = NativeCatalogRepository { session }
                repo.meta(MediaType.MOVIE, catalog).getOrThrow()
                val updates = mutableListOf<com.vortx.android.data.StreamLoadUpdate>()
                val collected = runCatching {
                    repo.streamUpdates(MediaType.MOVIE, catalog, null, null, null, false).collect { updates += it }
                }
                val ids = transport.wires.map { it.getJSONObject("request") }
                    .filter { it.getString("resource") == "stream" }.map { it.getString("id") }
                val retry = mode == "recover" || mode == "both-empty"
                assertEquals(mode, if (retry) listOf(preferred, catalog) else listOf(preferred), ids)
                if (mode == "failed" || mode == "invalid") {
                    assertTrue(collected.isFailure)
                } else {
                    collected.getOrThrow()
                    assertTrue(updates.last().terminal)
                    val rows = updates.last().groups.flatMap { it.streams }
                    if (mode == "recover") {
                        assertEquals(catalog, repo.resolve(rows.single(), null).getOrThrow().playbackContext?.contentId)
                    } else assertTrue(rows.isEmpty())
                }
            }
        }
    }

    @Test fun `a movie starts both requests before either returns and reuses the sole approved description`() = runBlocking {
        val transport = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "meta")
        movieSession(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening("tt1234567", "owner"))
            val ready = CompletableDeferred<String>()
            val received = mutableListOf<com.vortx.android.data.StreamLoadUpdate>()
            val job = launch {
                assertTrue(opening.collect(4_000L) { detail, updates ->
                    ready.complete(checkNotNull(detail).name)
                    updates.collect { received += it }
                })
            }
            try {
                withTimeout(2_000L) { while (transport.calls.get() < 2) yield() }
                assertFalse(ready.isCompleted)
                assertEquals(setOf("meta", "stream"), transport.wires.map { it.getJSONObject("request").getString("resource") }.toSet())
            } finally { transport.release.countDown() }
            withTimeout(2_000L) { job.join() }
            assertEquals("Fixture", ready.await())
            assertEquals("Fixture", repo.peekMeta(MediaType.MOVIE, "tt1234567")?.name)
            assertEquals(2, transport.calls.get())
            val last = received.last()
            assertTrue(last.terminal && last.selectionReady)
            val chosen = last.groups.flatMap { it.streams }.single()
            val playback = repo.resolve(chosen, null).getOrThrow()
            assertEquals("tt1234567", playback.playbackContext?.contentId)
            assertEquals("Fixture", playback.playbackContext?.title)
        }
    }

    @Test fun `movie details display before a slow stream and cancelling retires the lookup`() = runBlocking {
        val transport = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "stream")
        movieSession(transport).use { session ->
            val opening = checkNotNull(NativeCatalogRepository { session }.movieOpening("tt1234567", "owner"))
            val ready = CompletableDeferred<String>()
            val job = launch {
                opening.collect(4_000L) { detail, updates ->
                    ready.complete(checkNotNull(detail).name)
                    updates.collect { assertTrue(it.groups.isEmpty()) }
                }
            }
            try {
                assertEquals("Fixture", withTimeout(2_000L) { ready.await() })
                assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
                job.cancelAndJoin()
                assertTrue(transport.heldCancelled.await(1, TimeUnit.SECONDS))
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `changing language while ranking excludes English only sources from Quality`() {
        val request = com.vortx.android.sources.SourceRequestFence("p").begin("p", null)
        val bridge = com.vortx.android.ui.viewmodel.SourceIndexPublicationBridge()
        val english = com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT.copy(
            preferredAudioOnly = true, audioLanguages = listOf("en"))
        val french = english.copy(audioLanguages = listOf("fr"))
        val old = com.vortx.android.model.StreamSource("1", "A", "2160p WEB-DL English", url = "https://example.invalid/1")
        val both = old.copy(id = "2", title = "1080p WEB-DL English French", url = "https://example.invalid/2")
        val rows = bridge.accept(request, "batch", listOf(com.vortx.android.model.StreamGroup("A", listOf(old, both))))
        val state = SourceListState(rows, old, SourceListState.QualityPrefs(english), request.generation)
        assertEquals(setOf("1", "2"), checkNotNull(bridge.playerQualityOptions(request, state, rows, english))
            .value.map { it.second.id }.toSet())
        assertEquals(listOf("2"), checkNotNull(bridge.playerQualityOptions(request, state, rows, french))
            .value.map { it.second.id })
    }

    @Test fun `coalesced releases distinguish a new audio choice even on the original request`() {
        val defaults = com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT
        val french = defaults.copy(audioLanguages = listOf("fr", "ja"))
        val state = SourceListState(requestGeneration = 7L, qualityPrefs = SourceListState.QualityPrefs(french))
        assertTrue(state.rankedForAudio(french.copy()))
        assertFalse(state.rankedForAudio(french.copy(audioLanguages = listOf("ja", "fr"))))
        assertFalse(state.rankedForAudio(defaults))
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `a replacement or expired viewer cannot release an earlier manual preview at the movie deadline`() = runTest {
        val replies = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
        val shown = mutableListOf<StreamLoadUpdate>()
        var current = true
        val work = launch {
            replies.receiveAsFlow().untilMovieChoice({ 12_000L - testScheduler.currentTime }, { current })
                .collect { shown += it }
        }
        val link = StreamSource("one", "Provider", "Fixture", url = "https://cdn.invalid/one.mkv",
            nativePlaybackToken = "bound", sourceInstallation = SourceInstallation())
        val partial = StreamLoadUpdate(listOf(StreamGroup("Provider", listOf(link))), 1, 4, false,
            selectionReady = false, manualMovieRowsOnly = true)
        replies.send(partial)
        testScheduler.advanceTimeBy(8_000L)
        val mixed = listOf(link, link.copy(sourceInstallation = null), link.copy(nativePlaybackToken = null),
            link.copy(isMediaServer = true), link.copy(communityJsTransport = true), link.copy(url = null, nzbUrl = "nzb"),
            link.copy(isTorrent = true), link.copy(externalUrl = "https://other.invalid/"))
        val newer = partial.copy(loaded = 2, groups = listOf(StreamGroup("Provider", mixed)))
        replies.send(newer)
        testScheduler.advanceTimeBy(3_999L)
        assertEquals(listOf(partial, partial.copy(loaded = 2)), shown)
        testScheduler.advanceTimeBy(1L)
        testScheduler.runCurrent()
        // Unblocking Watch is distinct from claiming all stream providers settled.
        assertEquals(newer.copy(manualMovieRowsOnly = false), shown.last())
        assertEquals(3, shown.size)
        replies.close()
        work.join()

        for (settled in listOf(true, false)) {
            val events = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val observed = mutableListOf<StreamLoadUpdate>()
            current = true
            val collector = launch {
                events.receiveAsFlow().untilMovieChoice({ 12_000L }, { current }).collect { observed += it }
            }
            events.send(partial)
            testScheduler.runCurrent()
            val winner = newer.copy(manualMovieRowsOnly = false, selectionReady = true)
            if (settled) events.send(winner) else current = false
            events.close()
            collector.join()
            assertEquals(if (settled) listOf(partial, winner) else listOf(partial), observed)
        }
    }

    @Test fun `a manual direct movie row can play while both descriptions and the preferred stream are held`() = runBlocking {
        val transport = Transport(setOf(registryId(0)), 3, holdFirstResource = "meta")
        movieSession(transport, secondProvider = true).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening("tt1234567", "owner"))
            val preview = NativeCatalogRepository.MoviePreview("Catalogue", { true }) { assertTrue(it.manualRows) }
            var tapped: String? = null
            var settled = false
            try {
                withTimeout(3_000L) {
                    assertTrue(opening.collect(8_000L, preview) { detail, updates ->
                        assertEquals("Catalogue", detail?.name)
                        updates.collect { update ->
                            val rows = update.groups.flatMap { it.streams }
                            if (tapped == null) {
                                assertTrue(transport.entered.await(2, TimeUnit.SECONDS))
                                assertTrue(update.manualMovieRowsOnly)
                                assertFalse(update.selectionReady)
                                assertFalse(update.terminal)
                                val row = rows.single()
                                tapped = checkNotNull(row.nativePlaybackToken)
                                assertEquals("https://cdn.invalid/${registryId(1)}.mkv", repo.resolve(row, null).getOrThrow().url)
                                transport.release.countDown()
                            }
                            if (update.selectionReady) {
                                assertFalse(update.manualMovieRowsOnly)
                                assertEquals(listOf(registryId(0), registryId(1)), rows.map { it.title })
                                assertEquals(tapped, rows.last().nativePlaybackToken)
                                settled = true
                            }
                        }
                    })
                }
                assertTrue(settled)
                assertEquals(4, transport.calls.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `declining partial rows preserves the original settled preview with both descriptions still held`() = runBlocking {
        val transport = Transport(setOf(registryId(0)), 1)
        val descriptions = CountDownLatch(1)
        val gated = object : VortxResourceTransport by transport {
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                if (JSONObject(requestJson).getJSONObject("request").getString("resource") == "meta")
                    check(descriptions.await(5, TimeUnit.SECONDS))
                return transport.load(requestJson, cancellation)
            }
        }
        movieSession(gated, secondProvider = true).use { session ->
            val opening = checkNotNull(NativeCatalogRepository { session }.movieOpening("tt1234567", "owner"))
            var declined = false
            val preview = NativeCatalogRepository.MoviePreview("Catalogue", { true }, allowPartial = {
                declined = true
                transport.release.countDown()
                false
            }) { assertFalse(it.manualRows) }
            try {
                withTimeout(3_000L) {
                    assertTrue(opening.collect(8_000L, preview) { detail, updates ->
                        assertTrue(declined)
                        assertEquals("Catalogue", detail?.name)
                        updates.collect { update ->
                            assertTrue(update.selectionReady)
                            assertFalse(update.manualMovieRowsOnly)
                            assertEquals(2, update.groups.size)
                            descriptions.countDown()
                        }
                    })
                }
                assertEquals(4, transport.calls.get())
            } finally {
                transport.release.countDown()
                descriptions.countDown()
            }
        }
    }

    @Test fun `settled movie sources can play before metadata and keep one owner resume and title`() = runBlocking {
        val transport = Transport(emptySet(), 1, holdFirstResource = "meta")
        val delegate = NativeSearchBatchTest.Runtime()
        val title = "tt1234567"
        val reads = AtomicInteger()
        val runtime = object : VortxRuntimeBindings by delegate {
            override fun resolve(handle: Long, request: String): String {
                if (JSONObject(request).getString("kind") == "resume_point") {
                    return JSONObject().put("kind", "resume_point").put("resume", JSONObject().put("offsetMs", 125_000)).toString()
                }
                val raw = delegate.resolve(handle, request)
                if (JSONObject(request).getString("kind") != "profile_playback") return raw
                reads.incrementAndGet()
                return JSONObject(raw).put("continueWatching", JSONArray().put(JSONObject().put("metaId", title)
                    .put("videoId", title).put("name", "Recorded title").put("poster", "https://example.invalid/poster")
                    .put("offsetMs", 123_000).put("durationMs", 500_000))).toString()
            }
        }
        movieSession(transport, runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening(title, "owner"))
            var shows = 0
            var replacements = 0
            var token: String? = null
            var card: NativeCatalogRepository.MovieCard? = null
            var mounted: PlaybackContext? = null
            val preview = NativeCatalogRepository.MoviePreview("Catalogue", { true }) { card = it }
            try {
                withTimeout(3_000L) {
                    assertTrue(opening.collect(8_000L, preview) { detail, updates ->
                        shows++
                        assertEquals("Recorded title", detail?.name)
                        assertEquals(123_000L, detail?.libraryItem?.timeOffsetMs)
                        assertNull(repo.peekMeta(MediaType.MOVIE, title))
                        updates.collect updates@{ update ->
                            card?.update?.invoke(update)?.let { fresh ->
                                replacements++
                                assertEquals("Fixture", fresh.name)
                                assertEquals(123_000L, fresh.libraryItem?.timeOffsetMs)
                                card = null
                            }
                            val row = update.groups.flatMap { it.streams }.singleOrNull() ?: return@updates
                            if (token == null) {
                                token = checkNotNull(row.nativePlaybackToken)
                                assertTrue(update.selectionReady)
                                assertFalse(update.terminal)
                                val playable = repo.resolve(row, null).getOrThrow()
                                assertEquals(125_000L, playable.startPositionMs)
                                val opened = playable.playbackContext
                                mounted = opened
                                assertEquals(title, opened?.contentId)
                                assertEquals("Recorded title", opened?.title)
                                assertEquals("https://example.invalid/poster", opened?.poster)
                                transport.release.countDown()
                            } else assertEquals(token, row.nativePlaybackToken)
                            if (update.terminal) {
                                val late = repo.resolve(row, null).getOrThrow()
                                assertEquals(125_000L, late.startPositionMs)
                                assertEquals("Fixture", late.playbackContext?.title)
                                assertEquals("Recorded title", mounted?.title)
                                assertEquals("https://example.invalid/poster", mounted?.poster)
                            }
                        }
                    })
                }
                assertNotNull(token)
                assertEquals(1, shows)
                assertEquals(1, replacements)
                assertEquals(1, reads.get())
                assertEquals(2, transport.calls.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `title matching or a failed status read keeps early movie rows behind the approved description`() = runBlocking {
        for (match in listOf(true, false)) {
            val transport = Transport(emptySet(), 1, holdFirstResource = "meta")
            val delegate = NativeSearchBatchTest.Runtime()
            val reads = AtomicInteger()
            val reached = CompletableDeferred<Unit>()
            val runtime = object : VortxRuntimeBindings by delegate {
                override fun resolve(handle: Long, request: String): String {
                    if (JSONObject(request).getString("kind") == "profile_playback" && reads.incrementAndGet() == 1 && !match) {
                        reached.complete(Unit)
                        return JSONObject().put("kind", "error").toString()
                    }
                    return delegate.resolve(handle, request)
                }
            }
            movieSession(transport, runtime = runtime).use { session ->
                val opening = checkNotNull(NativeCatalogRepository { session }.movieOpening("tt1234567", "owner"))
                var shows = 0
                val preview = NativeCatalogRepository.MoviePreview("Catalogue", {
                    if (match) reached.complete(Unit)
                    !match
                }) {
                    fail("No provisional card was displayed")
                }
                val job = launch {
                    assertTrue(opening.collect(5_000L, preview) { detail, updates ->
                        shows++
                        assertEquals("Fixture", detail?.name)
                        updates.collect { }
                    })
                }
                try {
                    withTimeout(2_000L) { reached.await() }
                    assertEquals(0, shows)
                } finally { transport.release.countDown() }
                withTimeout(2_000L) { job.join() }
                assertEquals(1, shows)
                assertEquals(2, transport.calls.get())
            }
        }
    }

    @Test fun `leaving the early movie closes held metadata and cannot enrich a replacement`() = runBlocking {
        val transport = Transport(emptySet(), 1, holdFirstResource = "meta")
        movieSession(transport).use { session ->
            val opening = checkNotNull(NativeCatalogRepository { session }.movieOpening("tt1234567", "owner"))
            val first = CompletableDeferred<Unit>()
            var card: NativeCatalogRepository.MovieCard? = null
            val preview = NativeCatalogRepository.MoviePreview("Catalogue", { true }) { card = it }
            val job = launch {
                opening.collect(6_000L, preview) { detail, updates ->
                    assertEquals("Catalogue", detail?.name)
                    updates.collect { update ->
                        assertNull(checkNotNull(card).update(update))
                        if (update.groups.isNotEmpty()) first.complete(Unit)
                    }
                }
            }
            try {
                withTimeout(2_000L) { first.await() }
                assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
                job.cancelAndJoin()
                assertTrue(transport.heldCancelled.await(1, TimeUnit.SECONDS))
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `re-find can finish the same provisional title but a retired batch and profile cannot`() = runBlocking {
        val transport = Transport(emptySet(), 1, holdFirstResource = "meta")
        movieSession(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val title = "tt1234567"
            val opening = checkNotNull(repo.movieOpening(title, "owner"))
            val first = CompletableDeferred<com.vortx.android.data.StreamLoadUpdate>()
            lateinit var card: NativeCatalogRepository.MovieCard
            val preview = NativeCatalogRepository.MoviePreview("Catalogue", { true }) { card = it }
            val job = launch {
                opening.collect(6_000L, preview) { _, updates ->
                    updates.collect { if (it.groups.isNotEmpty()) first.complete(it) }
                }
            }
            try {
                val old = withTimeout(2_000L) { first.await() }
                assertTrue(transport.entered.await(1, TimeUnit.SECONDS))
                assertNull(card.update(old))
                job.cancel()
                val replacement = withTimeout(2_000L) {
                    repo.streamUpdates(MediaType.MOVIE, title, forceRefresh = true).last()
                }
                assertNotEquals(old.sourcePublicationId, replacement.sourcePublicationId)
                assertEquals("Fixture", card.update(replacement)?.name)
                assertNull(card.update(old))
                transport.release.countDown()
                job.join()
                assertNull(card.update(old))
                assertEquals("Fixture", card.update(replacement)?.name)
                for (target in listOf("guest", "owner")) {
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
                    assertNull(card.update(replacement))
                }
                val other = repo.streamUpdates(MediaType.MOVIE, title, forceRefresh = true).last()
                assertNull(card.update(other))
                assertEquals(6, transport.calls.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `movie opening watchdog keeps early streams and late enrichment never reopens the hero`() = runBlocking {
        val transport = Transport(slow = emptySet(), enteredCount = 1, holdFirstResource = "meta")
        movieSession(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening("tt1234567", "owner"))
            var shown = 0
            var received = false
            try {
                assertTrue(opening.collect(100L) { detail, updates ->
                    shown++
                    assertNull(detail)
                    withTimeout(2_000L) {
                        updates.collect {
                            if (it.groups.isNotEmpty()) {
                                received = true
                                transport.release.countDown()
                            }
                        }
                    }
                })
                assertTrue(received)
                assertEquals(1, shown)
                // A verified late description can still enrich the retained playback binding.
                assertEquals("Fixture", repo.peekMeta(MediaType.MOVIE, "tt1234567")?.name)
                assertEquals(2, transport.calls.get())
            } finally { transport.release.countDown() }
        }
    }

    @Test fun `unavailable movie watch status falls back to a placeholder without dropping a valid source`() = runBlocking {
        val transport = Transport(emptySet(), 0)
        val delegate = NativeSearchBatchTest.Runtime()
        val statusReads = AtomicInteger()
        val runtime = object : VortxRuntimeBindings by delegate {
            override fun resolve(handle: Long, request: String): String {
                if (JSONObject(request).getString("kind") == "profile_playback") {
                    statusReads.incrementAndGet()
                    return JSONObject().put("kind", "error").toString()
                }
                return delegate.resolve(handle, request)
            }
        }
        movieSession(transport, runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening("tt1234567", "owner"))
            var played = false
            assertTrue(opening.collect(2_000L) { detail, updates ->
                assertNull(detail)
                updates.collect { update ->
                    if (update.terminal) {
                        val chosen = update.groups.flatMap { it.streams }.single()
                        assertEquals("tt1234567", repo.resolve(chosen, null).getOrThrow().playbackContext?.contentId)
                        played = true
                    }
                }
            })
            assertEquals(1, statusReads.get())
            assertTrue(played)
            assertEquals(2, transport.calls.get())
        }
    }

    @Test fun `a movie opening is bound to its original owner across a profile round trip`() = runBlocking {
        val transport = Transport(emptySet(), 0)
        movieSession(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val opening = checkNotNull(repo.movieOpening("tt1234567", "owner"))
            for (target in listOf("guest", "owner")) {
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
            }
            assertFalse(opening.collect(2_000L) { _, _ -> fail("retired movie") })
            assertEquals(0, transport.calls.get())
        }
    }

    @Test fun `combined movie requests exclude recovery and restricted or mismatched profiles`() = runBlocking {
        val transport = Transport(emptySet(), 0)
        for (kids in listOf(false, true)) movieSession(transport, kids).use { session ->
            val repo = NativeCatalogRepository { session }
            assertNull(repo.movieOpening("tmdb:123", "owner"))
            assertNull(repo.movieOpening("tt1234567:1:2", "owner"))
            assertNull(repo.movieOpening("tt1234567", "guest"))
            if (kids) assertNull(repo.movieOpening("tt1234567", "owner"))
            assertEquals(0, transport.calls.get())
        }
    }

    private fun open(transport: VortxResourceTransport) = VortxNativeSession.open(VortxAccountScope("source-fixture", "owner"), "Owner",
        NativeSearchBatchTest.Runtime(), NativeSearchBatchTest.Store(), transport, true)
    private class Transport(private val slow: Set<String>, enteredCount: Int, private val malformed: String? = null,
                            private val holdFirstResource: String? = null) : VortxResourceTransport {
        private val held = AtomicReference<VortxResourceCancellation?>()
        val heldCancelled = CountDownLatch(1)
        val entered = CountDownLatch(enteredCount); val release = CountDownLatch(1); val cancelled = AtomicInteger(); val calls = AtomicInteger()
        val virtualClock = AtomicInteger(); val dispatched = java.util.Collections.synchronizedList(mutableListOf<Pair<String, Int>>())
        val wires = java.util.Collections.synchronizedList(mutableListOf<JSONObject>())
        val created = AtomicInteger()
        val finishFirst = CountDownLatch(1)
        val delayFirstClose = java.util.concurrent.atomic.AtomicBoolean()
        override fun makeCancellation() = object : VortxResourceCancellation {
            init { created.incrementAndGet() }
            private var once = false
            @Synchronized override fun cancel() {
                if (once) return
                once = true
                cancelled.incrementAndGet()
                if (held.get() === this) heldCancelled.countDown()
            }
            override fun close() {
                if (delayFirstClose.compareAndSet(true, false)) check(finishFirst.await(3, TimeUnit.SECONDS))
            }
        }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson); val request = input.getJSONObject("request"); val addon = input.getJSONArray("addons").getJSONObject(0).getString("id")
            wires += input; calls.incrementAndGet(); dispatched += addon to virtualClock.get()
            if (addon in slow || (request.getString("resource") == holdFirstResource && held.compareAndSet(null, cancellation))) {
                entered.countDown(); check(release.await(5, TimeUnit.SECONDS))
            }
            val content = if (request.getString("resource") == "meta") JSONObject().put("meta", JSONObject()
                .put("id", request.getString("id")).put("type", request.getString("type")).put("name", "Fixture")
                .put("videos", JSONArray().put(JSONObject().put("id", "title:1:2").put("title", "Two").put("season", 1).put("episode", 2))))
            else JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://cdn.invalid/$addon.mkv").put("title", addon)))
            return JSONObject().put("kind", "resource_result").put("requestId", if (addon == malformed) "foreign-request" else input.getString("requestId"))
                .put("generation", input.getLong("generation")).put("request", request).put("cancelled", false)
                .put("groups", JSONArray().put(JSONObject().put("addonId", addon).put("status", "ready").put("content", content))).toString()
        }
    }
}
