package com.vortx.android.engine

import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.mediaserver.MediaServerLookup
import com.vortx.android.mediaserver.MediaServerProviderException
import com.vortx.android.model.*
import com.vortx.android.singularity.SourceIndexAuthorization
import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.singularity.SourceIndexLifecycle
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.ui.viewmodel.DetailAutoPickIntent
import com.vortx.android.ui.viewmodel.SourceIndexPublicationBridge
import java.io.File
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.ThreadContextElement
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/**
 * Real repository, source participant, native-session ownership and
 * resource envelopes; only runtime bindings, provider replies, authorization facts and resolver are fake.
 * These fixtures neither open a URL nor construct JNI, the legacy engine or a platform player.
 */
class NativeSourceIndexRepositoryTest {
    private val account = VortxAccountScope("account.00000000-0000-0000-0000-000000000001", "owner")
    private val episode = Episode("tt123456:1:2", "Second", 1, 2)
    private val defaultAddons = listOf("https://addon.invalid/manifest.json")
    private fun hash(index: Int) = (index + 1).toString(16).padStart(40, '0')
    private fun pooled(index: Int = 0) = SourceIndexClient.PooledSource("torrent", hash(index), "1080p", 1024L, 4, 3)
    private fun List<StreamGroup>.pool() = single { it.base == SourceIndexClient.GROUP_ID }.streams
    private fun List<StreamGroup>.ordinary() = filter { it.base != SourceIndexClient.GROUP_ID }.flatMap { it.streams }

    private class Store : VortxCheckpointStore {
        private var snapshot: String? = null
        override fun read(scope: VortxAccountScope) = snapshot
        override fun commit(scope: VortxAccountScope, snapshot: String) { this.snapshot = snapshot }
    }

    // Same fake full-checkpoint contract as NativeNzbSourcesTest, including real session owner changes.
    private class Runtime(
        private val addons: List<String>,
        private val kids: Boolean = false,
        private val manifestName: String = "Fixture",
    ) : VortxRuntimeBindings {
        @Volatile var blockedMeta = false
        var resume: Pair<String, Long>? = null
        var resumeQueries = 0
        private var sequence = 0L
        private val states = mutableMapOf<Long, JSONObject>()
        private fun profile(id: String, owner: Boolean) = JSONObject().put("id", id).put("name", id)
            .put("owner", owner).put("deleted", false).put("addons", "share_primary")
            .put("account", JSONObject().put("kind", "local_only"))
            .put("parental", JSONObject().put("kids", kids)).put("settings", JSONObject().put("disabledAddons", JSONArray()))
        private fun library() = JSONObject().put("items", JSONArray()).put("history", JSONArray())
            .put("resume", JSONObject()).put("watched", JSONObject()).put("cwBoard", JSONArray())
        override fun create(ownerId: String, ownerName: String) = hydrate(JSONObject()
            .put("roster", JSONObject().put("profiles", JSONObject().put(ownerId, profile(ownerId, true)).put("guest", profile("guest", false))))
            .put("activeProfileId", ownerId).put("libraries", JSONObject().put(ownerId, library()).put("guest", library())).toString())
        override fun hydrate(snapshot: String) = (++sequence).also { states[it] = JSONObject(snapshot) }
        override fun state(handle: Long) = states[handle]?.toString()
        override fun delta(handle: Long): String = error("Full checkpoint required")
        override fun free(handle: Long) { states.remove(handle) }
        override fun dispatch(handle: Long, action: String): String {
            val state = states.getValue(handle); val input = JSONObject(action)
            when (input.getString("type")) {
                "bind_sync_scope" -> state.put("nativeSync", JSONObject().put("schemaVersion", 1).put("scope", input.getString("scope"))
                    .put("ownerProfileId", "owner").put("profiles", JSONObject()).put("addons", JSONObject()).put("libraries", JSONObject()).put("watches", JSONObject()))
                "switch_profile" -> state.put("activeProfileId", input.getString("id"))
                "get_state" -> Unit
                else -> return "{\"ok\":false}"
            }
            return "{\"ok\":true}"
        }
        override fun resolve(handle: Long, request: String): String {
            val input = JSONObject(request)
            return when (input.getString("kind")) {
                "installed_addons" -> JSONObject().put("kind", "installed_addons").put("profileId", input.getString("profileId"))
                    .put("addons", JSONArray().also { array -> addons.forEach { url -> array.put(JSONObject()
                        .put("transportUrl", url).put("manifest", JSONObject().put("id", "same-manifest-id").put("name", manifestName)
                            .put("catalogs", JSONArray()).put("resources", JSONArray(listOf("meta", "stream"))))) } }).toString()
                "resume_point" -> {
                    resumeQueries++
                    val saved = resume?.takeIf { it.first == input.getString("id") }
                    JSONObject().put("kind", "resume_point").put("resume",
                        saved?.let { JSONObject().put("offsetMs", it.second) } ?: JSONObject.NULL).toString()
                }
                "meta" -> JSONObject().put("kind", "meta").put("meta", if (blockedMeta) JSONObject.NULL else input.get("meta")).toString()
                else -> "{\"kind\":\"error\"}"
            }
        }
    }

    private class Transport : VortxResourceTransport {
        @Volatile var beforeLoad: (JSONObject) -> Unit = {}
        @Volatile var contentOverride: (JSONObject, String) -> JSONObject? = { _, _ -> null }
        val streamCalls = AtomicInteger()
        val streamReturns = AtomicInteger()
        val cancelCalls = AtomicInteger()
        override fun makeCancellation() = object : VortxResourceCancellation {
            override fun cancel() { cancelCalls.incrementAndGet() }
            override fun close() {}
        }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson); val request = input.getJSONObject("request")
            val stream = request.getString("resource") == "stream"
            if (stream) streamCalls.incrementAndGet()
            beforeLoad(input)
            val descriptor = input.getJSONArray("addons").getJSONObject(0)
            val addon = descriptor.getString("id")
            val transportUrl = descriptor.getString("transportUrl")
            check(addon == VortxResourceAddon.fromTransportUrl(transportUrl).id)
            val content = contentOverride(request, transportUrl) ?: if (stream) JSONObject().put("streams", JSONArray().put(JSONObject()
                .put("url", "https://video.invalid/${addon.hashCode()}.mp4").put("name", "Ordinary source")))
            else JSONObject().put("meta", JSONObject().put("id", request.getString("id")).put("type", request.getString("type"))
                .put("name", "Fixture").put("videos", JSONArray().put(JSONObject().put("id", "tt123456:1:2")
                    .put("season", 1).put("episode", 2).put("title", "Second"))))
            if (stream) streamReturns.incrementAndGet()
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId"))
                .put("generation", input.getLong("generation")).put("request", request).put("cancelled", false)
                .put("groups", JSONArray().put(JSONObject().put("addonId", addon).put("status", "ready").put("content", content))).toString()
        }
    }

    private fun open(transport: Transport = Transport(), runtime: Runtime = Runtime(defaultAddons)) =
        VortxNativeSession.open(account, "Owner", runtime, Store(), transport, true)

    @Test fun linkedServerWaitDoesNotBlankOrdinarySourcesOrStartAutomaticPlayback() = runBlocking {
        val slow = CompletableDeferred<Unit>()
        val waiting = CompletableDeferred<Unit>()
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(episode))
        val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
        open().use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session })
            val job = async(Dispatchers.Default) {
                repo.mediaServerStreams(detail, episode.id) { _, _, _, _, _ ->
                    waiting.complete(Unit)
                    slow.await()
                    emptyList()
                }.collect { updates.send(it) }
            }
            try {
                withTimeout(2_000) { waiting.await() }
                val before = kotlinx.coroutines.withTimeoutOrNull(500) {
                    updates.until { it.groups.any { group -> group.streams.isNotEmpty() } }
                }
                assertNotNull("a slow server suppressed an already available add-on source", before)
                assertFalse(before!!.terminal || before.selectionReady)
                slow.complete(Unit)
                assertTrue(updates.until { it.terminal }.selectionReady)
                withTimeout(2_000) { job.await() }
            } finally { slow.complete(Unit); job.cancelAndJoin() }
        }
    }

    @Test fun earlyLinkedRowsAreExplicitStableAndKeepProviderOrderAcrossAStall() = runBlocking {
        val timings = mutableListOf<Long>()
        repeat(20) { iteration ->
            val gate = CountDownLatch(1)
            val transport = Transport().apply { beforeLoad = { check(gate.await(10, TimeUnit.SECONDS)) } }
            open(transport).use { session ->
                val repo = NativeCatalogRepository(sessionProvider = { session })
                val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
                val first = EditionFixture()
                val second = EditionFixture()
                val pending = CompletableDeferred<Unit>()
                val blocked = CompletableDeferred<Unit>()
                val ready = second.selection(hit = second.hit.copy(hasAlternateCuts = false, mediaSourceCount = 1))
                val linked = MediaServerLookup(listOf(
                    MediaServerLookup.Target("Slow") {
                        blocked.complete(Unit)
                        pending.await()
                        listOf(first.selection())
                    },
                    MediaServerLookup.Target("First reply") {
                        blocked.await()
                        kotlinx.coroutines.delay(100)
                        listOf(ready)
                    },
                ))
                val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
                val start = System.nanoTime()
                val job = async(Dispatchers.Default) {
                    repo.mediaServerStreams(detail, null, linked = linked).collect { updates.send(it) }
                }
                try {
                    val before = withTimeout(2_000) { updates.receive() }
                    timings += (System.nanoTime() - start) / 1_000_000
                    assertEquals(0, before.loaded)
                    assertFalse(before.terminal || before.selectionReady)
                    val tapped = before.groups.single().streams.single()
                    assertEquals(second.config.id.toString(), tapped.vortxProvider)
                    assertTrue(ready.requiresEditionResume)
                    assertNull(repo.preferredServerCopy(tapped, null, listOf(tapped)))
                    assertTrue(repo.resolve(tapped, null).isFailure)
                    val play = repo.resolveExplicitPick(tapped, null).getOrThrow()
                    assertTrue(play.providerIsCurrent())
                    if (iteration == 0) kotlinx.coroutines.delay(5_000)
                    pending.complete(Unit)
                    val ordered = updates.until { it.groups.size == 2 }
                    assertFalse(ordered.terminal || ordered.selectionReady)
                    assertEquals(first.config.id.toString(), ordered.groups.first().streams.single().vortxProvider)
                    assertEquals(tapped, ordered.groups.last().streams.single())
                    gate.countDown()
                    val complete = updates.until { it.terminal }
                    assertTrue(complete.selectionReady)
                    assertTrue(complete.groups.any { tapped in it.streams })
                    assertTrue(play.providerIsCurrent())
                    play.playbackLease?.close()
                    withTimeout(2_000) { job.await() }
                } finally { gate.countDown(); pending.complete(Unit); job.cancelAndJoin() }
            }
        }
        val p95 = timings.sorted()[18]
        println("First explicitly playable server file p95 ${p95}ms (20 runs, 100ms response, 5s sibling and provider stall)")
        assertTrue(p95 < 1000)
    }

    @Test fun retryOnlyTheFailedServerOnceUnderItsOriginalReceipt() = runBlocking {
        val transport = Transport()
        val slow = AtomicInteger()
        val healthy = AtomicInteger()
        val denied = AtomicInteger()
        val previouslyShown = EditionFixture()
        val replacement = EditionFixture()
        val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
        val release = CompletableDeferred<Unit>()
        val begun = CompletableDeferred<Unit>()
        val linked = MediaServerLookup(listOf(
            MediaServerLookup.Target("Slow") {
                if (slow.incrementAndGet() == 1) throw java.io.IOException("sensitive")
                begun.complete(Unit)
                release.await()
                listOf(replacement.selection())
            },
            MediaServerLookup.Target("Available") { healthy.incrementAndGet(); listOf(previouslyShown.selection()) },
            MediaServerLookup.Target("Denied", refuse = denied::set) { throw MediaServerProviderException.Denied },
        ))
        open(transport).use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session })
            var terminal: StreamLoadUpdate? = null
            repo.mediaServerStreams(detail, null, linked = linked).collect { if (it.terminal) terminal = it }
            val publication = terminal!!.sourcePublicationId!!
            val before = repo.serverProgress(publication)!!
            assertEquals(listOf(MediaServerLookup.Stage.UNAVAILABLE, MediaServerLookup.Stage.DENIED),
                before.notices.map { it.stage })
            assertTrue(before.canRetry)
            val failed = before.notices.first()
            assertTrue(failed.canRetry)
            assertEquals(403, denied.get())
            val original = before.groups.single().streams.single()
            assertNull(repo.retryServer(publication, before.notices.last()))
            assertNull(repo.retryServer("old", failed))
            val retry = async { repo.retryServer(publication, failed) }
            try {
                withTimeout(2_000) { begun.await() }
                assertTrue(repo.serverProgress(publication)!!.pending)
                assertNull(repo.retryServer(publication, failed))
                assertTrue(original in repo.currentServerCopies(detail.id, null, listOf(original)))
            } finally { release.complete(Unit) }
            val after = withTimeout(2_000) { retry.await() }!!
            assertFalse(after.pending)
            assertEquals(original, after.groups.last().streams.single())
            assertEquals(replacement.config.id.toString(), after.groups.first().streams.single().vortxProvider)
            assertNull(repo.retryServer(publication, failed))
            assertEquals(2, slow.get())
            assertEquals(1, healthy.get())
            assertEquals(1, transport.streamCalls.get())
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            assertNull(repo.serverProgress(publication))
            assertTrue(repo.currentServerCopies(detail.id, null, listOf(original)).isEmpty())
        }
    }

    @Test fun lateAuthAndRetriesCannotCrossTheOriginalViewerOrRequest() = runBlocking {
        for (change in listOf("profile", "page", "cancel", "retired")) {
            val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
            val called = AtomicInteger()
            val refused = AtomicInteger()
            val blocked = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val request = MediaServerLookup(listOf(MediaServerLookup.Target("Server", refuse = refused::set) {
                if (called.incrementAndGet() == 1) throw MediaServerProviderException.Malformed
                blocked.complete(Unit)
                try { release.await() } catch (_: kotlinx.coroutines.CancellationException) { /* noncooperative provider */ }
                throw MediaServerProviderException.AuthFailed
            }))
            open().use { session ->
                val repo = NativeCatalogRepository(sessionProvider = { session })
                var publication = ""
                repo.mediaServerStreams(detail, null, linked = request).collect { if (it.terminal) publication = it.sourcePublicationId!! }
                val notice = repo.serverProgress(publication)!!.notices.single()
                assertEquals(MediaServerLookup.Stage.MALFORMED, notice.stage)
                val eligible = AtomicBoolean(true)
                val job = async { repo.retryServer(publication, notice, eligible::get) }
                try {
                    withTimeout(2_000) { blocked.await() }
                    when (change) {
                        "profile" -> session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                        "page" -> repo.mediaServerStreams(detail, null) { _, _, _, _, _ -> emptyList() }.collect()
                        "cancel" -> job.cancelAndJoin()
                        "retired" -> eligible.set(false)
                    }
                    release.complete(Unit)
                    if (change != "cancel") assertNull(withTimeout(2_000) { job.await() })
                    assertNull(repo.retryServer(publication, notice))
                    assertEquals(0, refused.get())
                    assertEquals(2, called.get())
                } finally { release.complete(Unit); job.cancelAndJoin() }
            }
        }
    }

    @Test fun eachProviderReportsASeparateOutcomeWithoutLeakingErrorsOrMistakingCancellationForLogout() = runBlocking {
        val denied = mutableListOf<Int>()
        val failures = listOf(
            MediaServerProviderException.AuthFailed to MediaServerLookup.Stage.RECONNECT,
            MediaServerProviderException.Denied to MediaServerLookup.Stage.DENIED,
            MediaServerProviderException.Malformed to MediaServerLookup.Stage.MALFORMED,
            MediaServerProviderException.Unsupported to MediaServerLookup.Stage.UNSUPPORTED,
            java.io.IOException("private") to MediaServerLookup.Stage.UNAVAILABLE,
            kotlinx.coroutines.CancellationException("private") to MediaServerLookup.Stage.CANCELLED,
        )
        val lookup = MediaServerLookup(failures.map { (error, _) ->
            MediaServerLookup.Target("Media", refuse = denied::add) { throw error }
        } + MediaServerLookup.Target("Empty") { emptyList() })
        withTimeout(2_000) { lookup.collect(admitted = { true }) { assertTrue(it.rows.isEmpty()) } }
        val terminal = lookup.snapshot()
        assertTrue(terminal.finished)
        assertEquals(failures.map { it.second } + MediaServerLookup.Stage.EMPTY, terminal.notices.map { it.stage })
        assertEquals(listOf(401, 403), denied.sorted())
        assertTrue(terminal.notices.none { it.toString().contains("private") })
    }

    @Test fun failedAddonsDoNotEraseServerRecoveryWhenNoFileWasReady() = runBlocking {
        val transport = Transport().apply { beforeLoad = {
            if (it.getJSONObject("request").getString("resource") == "stream") throw java.io.IOException("offline")
        } }
        val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
        var attempts = 0
        val lookup = MediaServerLookup(listOf(MediaServerLookup.Target("Server") {
            if (++attempts == 1) throw java.io.IOException("offline")
            listOf(EditionFixture().selection())
        }))
        open(transport).use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session })
            val updates = mutableListOf<StreamLoadUpdate>()
            repo.mediaServerStreams(detail, null, linked = lookup).collect { updates += it }
            val terminal = updates.single()
            assertTrue(terminal.terminal && terminal.groups.isEmpty())
            val publication = terminal.sourcePublicationId!!
            val failure = repo.serverProgress(publication)!!
            assertTrue(failure.addonsUnavailable)
            assertTrue(failure.canRetry && failure.notices.single().canRetry)
            val result = repo.retryServer(publication, failure.notices.single())!!
            val row = result.groups.single().streams.single()
            assertTrue(result.notices.isEmpty())
            assertEquals(1, transport.streamCalls.get())
            assertEquals(2, attempts)
            repo.resolveExplicitPick(row, null).getOrThrow().playbackLease?.close()
            assertTrue(repo.streams(detail.type, detail.id, null).isFailure)
        }
    }

    @Test fun soleEarlyCopyIsManualUntilTheRequiredAddonDecision() = runBlocking {
        val gate = CountDownLatch(1)
        val transport = Transport().apply { beforeLoad = { check(gate.await(10, TimeUnit.SECONDS)) } }
        val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
        val fixture = EditionFixture()
        val selection = fixture.selection(hit = fixture.hit.copy(hasAlternateCuts = false, mediaSourceCount = 1))
        val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
        open(transport).use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session })
            val job = async(Dispatchers.Default) {
                repo.mediaServerStreams(detail, null) { _, _, _, _, _ -> listOf(selection) }.collect { updates.send(it) }
            }
            try {
                val initial = withTimeout(2_000) { updates.receive() }
                val row = initial.groups.single().streams.single()
                assertFalse(initial.selectionReady)
                assertNull("automatic server copy escaped before the required add-on decisions",
                    repo.preferredServerCopy(row, null, listOf(row)))
                assertTrue(repo.resolve(row, null).isFailure)
                repo.resolveExplicitPick(row, null).getOrThrow().playbackLease?.close()
                gate.countDown()
                assertTrue(updates.until { it.terminal }.selectionReady)
                assertEquals(row, repo.preferredServerCopy(row, null, listOf(row)))
            } finally { gate.countDown(); job.cancelAndJoin() }
        }
    }

    private class PoolFixture(
        mounted: () -> VortxNativeSession,
        private val fetch: suspend (String, SourceIndexAuthorization) -> List<SourceIndexClient.PooledSource>,
        private val moat: String? = "synthetic-moat",
        contribute: suspend (String, List<SourceIndexClient.Descriptor>, SourceIndexAuthorization) -> Unit = { _, _, _ -> },
        scopeContext: CoroutineContext = EmptyCoroutineContext,
        onAuthorization: (SourceIndexAuthorization) -> Unit = {},
    ) : AutoCloseable {
        private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default + scopeContext)
        val authorizations = CopyOnWriteArrayList<SourceIndexAuthorization>()
        @Volatile private var optedIn = true
        val queries = CopyOnWriteArrayList<String>()
        val source = NativeSourceIndexSource(scope, captureAuthorization = { session, owner ->
            SourceIndexLifecycle.issue(
                isCurrent = { optedIn && mounted() === session && session.accepts(owner) },
                moatProvider = { moat },
            )?.also { authorization ->
                authorizations += authorization
                onAuthorization(authorization)
            }
        }, fetch = { id, authorization -> queries += id; fetch(id, authorization) }, contribute = contribute)

        fun optOut() { optedIn = false; SourceIndexLifecycle.invalidate() }
        override fun close() { authorizations.forEach(SourceIndexAuthorization::close); scope.cancel() }
    }

    /** The first fake contribute and the subsequent empty-pending loop never suspend. Restoring that
     * exact worker's thread context therefore observes its body exit, even while an attached child keeps
     * the Job active. It avoids a timing delay or parsing private coroutine state for the trailing race. */
    private class WorkerBodyExitProbe : ThreadContextElement<Unit>, AbstractCoroutineContextElement(Key) {
        companion object Key : CoroutineContext.Key<WorkerBodyExitProbe>
        val worker = AtomicReference<Job?>(null)
        val contributeReturned = AtomicBoolean(false)
        val bodyExited = CompletableDeferred<Unit>()
        override fun updateThreadContext(context: CoroutineContext) = Unit
        override fun restoreThreadContext(context: CoroutineContext, oldState: Unit) {
            if (context[Job] === worker.get() && contributeReturned.get()) bodyExited.complete(Unit)
        }
    }

    private fun repository(pool: PoolFixture?, mounted: () -> VortxNativeSession,
        resolved: MutableList<StreamSource> = CopyOnWriteArrayList()) = NativeCatalogRepository(
        playbackResolver = NativePlaybackResolver { source, _ ->
            resolved += source
            Playable(source.url ?: "https://resolved.invalid/${requireNotNull(source.infoHash)}", "Fixture")
        }, sourceIndexSource = pool?.source, sessionProvider = mounted,
    )

    private suspend fun Channel<StreamLoadUpdate>.until(predicate: (StreamLoadUpdate) -> Boolean): StreamLoadUpdate = withTimeout(2_000) {
        var update = receive()
        while (!predicate(update)) update = receive()
        update
    }

    @Test fun partyHintsUseAnIsolatedMetadataCheckedBatchWithoutReplacingForegroundSources() = runBlocking {
        val transport = Transport()
        val resolved = CopyOnWriteArrayList<StreamSource>()
        val token = checkNotNull(com.vortx.android.party.WatchPartyWire.titleToken(episode.id))
        val target = com.vortx.android.party.PartyTarget(MediaType.SERIES, "tt123456", token, episode)
        val expected = com.vortx.android.party.WatchPartySourceMatch.token(token, "0123456789abcdef",
            100_000_000L, null, null, null)
        open(transport).use { session ->
            val repo = repository(null, { session }, resolved)
            val active = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().ordinary().single()
            transport.contentOverride = { request, _ ->
                if (request.getString("resource") == "stream") JSONObject().put("streams", JSONArray().put(
                    JSONObject().put("url", "https://video.invalid/another.mp4").put("name", "Same release")
                        .put("behaviorHints", JSONObject().put("videoHash", "0123456789abcdef")
                            .put("videoSize", 100_000_000L)))) else null
            }
            assertEquals(mapOf(checkNotNull(expected) to 1), repo.partySourceHints(target) { true })
            assertTrue(resolved.isEmpty())
            val calls = transport.streamCalls.get()
            assertTrue(runCatching { repo.partySourceHints(target) { false } }.isFailure)
            assertEquals(calls, transport.streamCalls.get())
            assertTrue(runCatching { repo.partySourceHints(target.copy(episode = episode.copy(episode = 4))) { true } }.isFailure)
            assertTrue(repo.resolve(active, episode).isSuccess)
            assertEquals(1, resolved.size)
        }
        open(transport, Runtime(defaultAddons, kids = true)).use { session ->
            val before = transport.streamCalls.get()
            assertTrue(runCatching { repository(null, { session }).partySourceHints(target) { true } }.isFailure)
            assertEquals(before, transport.streamCalls.get())
        }
    }

    @Test fun externalPoolRowsWithoutPrivateRepositoryBindingCannotResolve() = runBlocking {
        open().use { session ->
            val resolved = CopyOnWriteArrayList<StreamSource>()
            val repo = repository(null, { session }, resolved)
            repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow()
            val external = SourceIndexClient.streams(listOf(pooled())).single()
            assertNull(external.nativePlaybackToken)
            assertTrue(repo.resolve(external, episode).isFailure)
            assertTrue(repo.resolve(external.copy(nativePlaybackToken = UUID.randomUUID().toString()), episode).isFailure)
            assertTrue(resolved.isEmpty())
        }
    }

    private fun detailViewModelSource() = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
    }.first(File::isFile).readText()

    @Test fun smartSourceAndExplicitSwitchPassThePreferenceWithoutReprobingOnTimeout() {
        val source = detailViewModelSource()
        val load = source.substringAfter("private suspend fun loadSources(").substringBefore("private fun buildContext(")
        assertTrue("pendingAutoPick && titleActionsAllowed -> sourceSticky.preference(id)?.addon" in load)
        assertTrue("forceRefresh ||" in load && "wantedAddon = wantedAddon" in load.substringAfter("else repo.streamUpdates("))
        val choice = source.indexOf("val selection = if (automatic || advance) automaticChoiceForAdvance(target.id, observedEnglish = observedEnglish)")
        val lookup = source.indexOf("startSourceLoad(target.id, switchAddon = if (selection != null) null else bingePreference()?.addon, advance = selection)")
        assertTrue("Both Next paths require an admitted selection before the source lookup", choice in 0 until lookup)
        val admission = source.substring(choice, lookup).substringBefore("val budget = episodeBudget()")
        assertTrue(admission.contains("if (!automatic && episodeAdvance != null && switchIsCurrent != null)"))
        assertTrue(admission.contains("automaticChoiceForAdvance(target.id, deliberate = true) else null)"))
        assertTrue(admission.substringAfter("deliberate = true) else null)").trimStart().startsWith("?: return Result.failure"))
        assertTrue(admission.trimEnd().endsWith("else null"))
        assertTrue("selection?.eligible(groups) ?: groups" in source)
        val check = load.substringAfter("if (update.selectionOnly) {").substringBefore("} else {")
        assertTrue("sourcePublicationBridge.publicationId(request)" in check && "sourcePublicationBridge.currentGroups(request)" in check)
        val repaint = load.substringAfter("if (!update.selectionOnly) {").substringBefore("if (update.selectionReady)")
        assertTrue("sourceModel.setRawGroups(raw)" in repaint && "runCacheCheck(" in repaint)
    }

    @Test fun acceptingAnEarlyManualRowRetiresBothWaitingAndConsumedSmartPicks() {
        val source = detailViewModelSource()
        val play = source.substringAfter("private fun play(").substringBefore("val stickyWrite =")
        val best = source.substringAfter("private fun playBest(").substringBefore("_playback.value = Playback.Resolving")
        val release = source.substringAfter("private fun retireAutomaticSourcePick() {", "").substringBefore("}")
        assertTrue("pendingAutoPick = false" in release && "pendingAdvanceHint = null" in release)
        assertTrue("episodeBudgetJob?.cancel()" in release && "automaticEpisodeBudget = null" in release)
        assertTrue(play.indexOf("if (manualPick) retireAutomaticSourcePick()") > play.indexOf("sourceRequestFence.accepts(request,"))
        assertTrue(best.indexOf("if (userPlay) retireAutomaticSourcePick()") > best.indexOf("val best = bestSource() ?: return"))
        for (consumed in listOf(false, true)) {
            val intent = DetailAutoPickIntent().apply { setArmed(true) }
            val waiting = intent.consume(consumed)
            intent.setArmed(false)
            if (waiting != null) assertFalse(intent.accepts(waiting))
            assertNull(intent.consume(true))
        }
    }

    @Test fun aLatePreferredPoolKeepsTheOneShotSelectionWithoutDelayingOrdinaryRows() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val transport = Transport()
        val release = CompletableDeferred<Unit>()
        val addons = List(8) { "https://fixture$it.invalid/manifest.json" }
        open(transport, Runtime(addons)).use { session -> PoolFixture({ session }, { _, _ ->
            release.await()
            listOf(pooled())
        }).use { pool ->
            val repo = repository(pool, { session })
            val intent = DetailAutoPickIntent().apply { setArmed(true) }
            val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val job = async(Dispatchers.Default) {
                repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id, "1080p", SourceIndexClient.GROUP_ADDON)
                    .collect { updates.send(it) }
            }
            try {
                val all = updates.until {
                    if (it.loaded < 16) assertFalse(it.selectionReady)
                    it.loaded == 16
                }
                assertEquals(8, all.groups.ordinary().size)
                assertFalse(all.terminal)
                assertNull("Do not spend the one-shot intent before the selected pool returns",
                    intent.consume(all.selectionReady))
                release.complete(Unit)
                val selected = updates.until { it.selectionReady }
                assertEquals(hash(0), selected.groups.pool().single().infoHash)
                assertNotNull(intent.consume(selected.selectionReady))
                withTimeout(2_000) { job.await() }
                assertNull(intent.consume(true))
                assertEquals(8, transport.streamCalls.get())
                assertEquals(listOf("tt123456:1:2"), pool.queries)
            } finally { release.complete(Unit); job.cancelAndJoin() }
        } }
    }

    @Test fun thePreferenceClockStartsWithTheFirstPlayableRowAndNeverShortensRequiredWork() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val gate = CountDownLatch(1)
        val slow = "https://slow.invalid/manifest.json"
        val transport = Transport().also { it.beforeLoad = { input ->
            if (input.getJSONObject("request").getString("resource") == "stream" &&
                input.getJSONArray("addons").getJSONObject(0).getString("transportUrl") == slow) check(gate.await(4, TimeUnit.SECONDS))
        } }
        open(transport, Runtime(defaultAddons + slow)).use { session -> PoolFixture({ session }, { _, _ ->
            awaitCancellation()
        }).use { pool ->
            val started = CompletableDeferred<Unit>()
            val repo = NativeCatalogRepository(sourceIndexSource = pool.source, awaitPreferredPoolDeadline = {
                check(started.complete(Unit))
            }, sessionProvider = { session })
            val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val job = async(Dispatchers.Default) {
                repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id, wantedAddon = SourceIndexClient.GROUP_ADDON)
                    .collect { updates.send(it) }
            }
            try {
                val first = updates.until { it.groups.ordinary().isNotEmpty() }
                assertFalse(first.selectionReady)
                withTimeout(2_000) { started.await() }
                gate.countDown()
                val ready = updates.until { it.selectionReady }
                assertEquals(2, ready.groups.ordinary().size)
                assertEquals(2, transport.streamCalls.get())
            } finally { gate.countDown(); job.cancelAndJoin() }
        } }
    }

    @Test fun deadlineReleasesExistingRowsOnceAndStillShowsALatePoolWithMediaServersConfigured() = runBlocking {
        checkPoolDeadline(serverFirst = true)
    }

    @Test fun deadlineDoesNotSelectWhileTheMediaServerIsStillLoading() = runBlocking {
        checkPoolDeadline(serverFirst = false)
    }

    private suspend fun checkPoolDeadline(serverFirst: Boolean) = kotlinx.coroutines.coroutineScope {
        SourceIndexLifecycle.invalidate()
        val fixture = EditionFixture()
        val transport = Transport()
        val elapsed = CompletableDeferred<Unit>()
        val deadlineSent = CompletableDeferred<Unit>()
        val server = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        open(transport).use { session -> PoolFixture({ session }, { _, _ ->
            release.await()
            listOf(pooled())
        }).use { pool ->
            val repo = NativeCatalogRepository(sourceIndexSource = pool.source, awaitPreferredPoolDeadline = {
                requireNotNull(currentCoroutineContext()[Job]).invokeOnCompletion { deadlineSent.complete(Unit) }
                elapsed.await()
            }, sessionProvider = { session })
            val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(episode))
            val lookups = AtomicInteger()
            val intent = DetailAutoPickIntent().apply { setArmed(true) }
            val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val job = async(Dispatchers.Default) {
                repo.mediaServerStreams(detail, episode.id, wantedAddon = SourceIndexClient.GROUP_ADDON) { _, _, _, _, _ ->
                    lookups.incrementAndGet()
                    server.await()
                    if (serverFirst) listOf(fixture.selection()) else emptyList()
                }.collect { updates.send(it) }
            }
            try {
                // The loaded count covers add-on legs only. A linked server can finish on
                // either side of the deadline. Force both orders without any timing sleeps.
                val partial = updates.until { it.loaded == 2 }
                assertFalse(partial.selectionReady)
                val early = if (serverFirst) {
                    server.complete(Unit)
                    updates.until { row -> row.groups.ordinary().any { it.vortxProvider == fixture.config.id.toString() } }
                } else partial
                assertFalse(early.selectionReady)
                elapsed.complete(Unit)
                withTimeout(2_000) { deadlineSent.await() }
                if (!serverFirst) server.complete(Unit)
                val due = updates.until { it.selectionReady || it.selectionOnly }
                assertEquals(serverFirst, due.selectionOnly)
                assertTrue(due.selectionReady)
                assertFalse(due.terminal)
                assertEquals(early.sourcePublicationId, due.sourcePublicationId)
                assertEquals(early.groups, due.groups)
                assertNotNull(intent.consume(due.selectionReady))
                release.complete(Unit)
                val terminal = updates.until { it.terminal }
                assertEquals(hash(0), terminal.groups.pool().single().infoHash)
                assertNull(intent.consume(terminal.selectionReady))
                withTimeout(2_000) { job.await() }
                assertEquals(1, lookups.get())
                assertEquals(1, transport.streamCalls.get())
                assertEquals(1, pool.queries.size)
            } finally { server.complete(Unit); release.complete(Unit); job.cancelAndJoin() }
        } }
    }

    @Test fun aMatchingInstalledNameCannotTurnOnTheExtraPoolWait() = runBlocking {
        for ((host, manifestName) in listOf("sInGuLaRiTy" to "Fixture", "ordinary.invalid" to "SINGULARITY")) {
            SourceIndexLifecycle.invalidate()
            val transport = Transport()
            val runtime = Runtime(listOf("https://$host/manifest.json"), manifestName = manifestName)
            open(transport, runtime).use { session -> PoolFixture({ session }, { _, _ -> awaitCancellation() }).use { pool ->
                val repo = NativeCatalogRepository(sourceIndexSource = pool.source,
                    awaitPreferredPoolDeadline = { error("Ambiguous installed name started a pool timer") },
                    sessionProvider = { session })
                val ready = withTimeout(2_000) {
                    repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id, wantedAddon = SourceIndexClient.GROUP_ADDON)
                        .first { it.selectionReady }
                }
                val ordinary = ready.groups.ordinary().single()
                assertTrue(ordinary.addon.equals(host, ignoreCase = true))
                assertNotNull(ordinary.sourceInstallation)
                assertFalse(ready.selectionOnly)
                assertEquals(1, transport.streamCalls.get())
            } }
        }
    }

    @Test fun qualityOnlyOtherProviderAndRefreshNeverWaitForAnOptionalPool() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val transport = Transport()
        open(transport).use { session -> PoolFixture({ session }, { _, _ -> awaitCancellation() }).use { pool ->
            val repo = NativeCatalogRepository(sourceIndexSource = pool.source, awaitPreferredPoolDeadline = {
                error("Optional source started a preference timer")
            }, sessionProvider = { session })
            val cases = listOf(null to false, "Ordinary" to false, SourceIndexClient.GROUP_ADDON to true)
            for ((addon, refresh) in cases) {
                val ready = withTimeout(2_000) {
                    repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id, "1080p", addon, refresh)
                        .first { it.selectionReady }
                }
                assertFalse(ready.terminal)
                assertFalse(ready.selectionOnly)
                assertEquals(1, ready.groups.ordinary().size)
            }
            assertEquals(cases.size, transport.streamCalls.get())
        } }
    }

    @Test fun withdrawnConsentFailureAndTerminalEmptyReleasePreferredSelectionWithoutASecondLookup() = runBlocking {
        for (outcome in listOf("withdrawn", "failure", "empty")) {
            SourceIndexLifecycle.invalidate()
            val transport = Transport()
            if (outcome == "empty") transport.contentOverride = { request, _ ->
                if (request.getString("resource") == "stream") JSONObject().put("streams", JSONArray()) else null
            }
            val started = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            open(transport).use { session -> PoolFixture({ session }, { _, _ ->
                started.complete(Unit)
                release.await()
                if (outcome == "failure") error("Simulated pool failure")
                emptyList()
            }).use { pool ->
                val repo = repository(pool, { session })
                val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
                val job = async(Dispatchers.Default) {
                    repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id, wantedAddon = SourceIndexClient.GROUP_ADDON)
                        .collect { updates.send(it) }
                }
                try {
                    withTimeout(2_000) { started.await() }
                    assertFalse(updates.until { it.loaded == 2 }.selectionReady)
                    if (outcome == "withdrawn") pool.optOut() else release.complete(Unit)
                    val final = updates.until { it.terminal }
                    assertTrue(final.selectionReady)
                    assertFalse(final.selectionOnly)
                    assertEquals(if (outcome == "empty") 0 else 1, final.groups.ordinary().size)
                    withTimeout(2_000) { job.await() }
                    assertEquals(1, pool.queries.size)
                    assertEquals(1, transport.streamCalls.get())
                } finally { release.complete(Unit); job.cancelAndJoin() }
            } }
        }
    }

    @Test fun retiringAViewerOrCancellingTheRequestCannotSpendItsHeldSelection() = runBlocking {
        for (switchProfile in listOf(true, false)) {
            SourceIndexLifecycle.invalidate()
            val started = CompletableDeferred<Unit>()
            val stopped = CompletableDeferred<Unit>()
            open().use { session -> PoolFixture({ session }, { _, _ ->
                started.complete(Unit)
                try { awaitCancellation() } finally { stopped.complete(Unit) }
            }).use { pool ->
                val updates = CopyOnWriteArrayList<StreamLoadUpdate>()
                val held = CompletableDeferred<Unit>()
                val job = async(Dispatchers.Default) {
                    runCatching {
                        repository(pool, { session }).streamUpdates(MediaType.SERIES, "tt123456", episode.id,
                            wantedAddon = SourceIndexClient.GROUP_ADDON).collect {
                            updates += it
                            if (it.loaded == 2) held.complete(Unit)
                        }
                    }
                }
                try {
                    withTimeout(2_000) { started.await(); held.await() }
                    if (switchProfile) {
                        session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                        assertTrue(withTimeout(2_000) { job.await() }.isFailure)
                    } else job.cancelAndJoin()
                    withTimeout(2_000) { stopped.await() }
                    assertFalse(updates.any { it.selectionReady || it.selectionOnly })
                    assertEquals(1, pool.queries.size)
                } finally { job.cancelAndJoin() }
            } }
        }
    }

    @Test fun authorizedParticipantPublishesBoundPoolBeforeOrdinaryProviderSettles() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val gate = CountDownLatch(1)
        val poolEntered = CompletableDeferred<Unit>(); val poolRelease = CompletableDeferred<Unit>()
        val lateAddon = "https://late.invalid/manifest.json"
        val transport = Transport().also { it.beforeLoad = { input ->
            if (input.getJSONObject("request").getString("resource") == "stream" &&
                input.getJSONArray("addons").getJSONObject(0).getString("transportUrl") == lateAddon) check(gate.await(3, TimeUnit.SECONDS))
        } }
        open(transport, Runtime(defaultAddons + lateAddon)).use { session -> PoolFixture({ session }, { _, _ ->
            poolEntered.complete(Unit); poolRelease.await(); listOf(pooled())
        }).use { pool ->
            val resolved = CopyOnWriteArrayList<StreamSource>(); val repo = repository(pool, { session }, resolved)
            val bridge = SourceIndexPublicationBridge(repo::isSourcePoolPublicationCurrent)
            val request = SourceRequestFence("owner").begin("owner", episode.id)
            val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) { repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect { updates.send(it) } }
            try {
                val ordinary = updates.until { it.groups.ordinary().isNotEmpty() && it.groups.none { group -> group.base == SourceIndexClient.GROUP_ID } }
                withTimeout(2_000) { poolEntered.await() }
                val publication = requireNotNull(ordinary.sourcePublicationId)
                assertFalse(poolRelease.isCompleted)
                assertTrue(repo.isSourcePoolPublicationCurrent(publication))
                assertEquals(ordinary.groups, bridge.accept(request, publication, ordinary.groups))
                assertFalse(bridge.isRevoked(request))
                poolRelease.complete(Unit)
                val early = updates.until { it.groups.any { group -> group.base == SourceIndexClient.GROUP_ID } }
                assertFalse(early.terminal); assertTrue(early.loaded < early.total)
                assertEquals(publication, early.sourcePublicationId)
                val visible = bridge.accept(request, early.sourcePublicationId, early.groups)
                assertEquals(early.groups.pool().single().nativePlaybackToken, visible.pool().single().nativePlaybackToken)
                assertFalse(bridge.isRevoked(request))
                assertEquals(listOf("tt123456:1:2"), pool.queries)
                val source = early.groups.pool().single(); assertNotNull(source.nativePlaybackToken)
                UUID.fromString(source.nativePlaybackToken)
                val playable = repo.resolve(source, episode).getOrThrow()
                assertEquals(hash(0), resolved.single().infoHash)
                assertEquals("https://resolved.invalid/${hash(0)}", playable.url)
                val playbackContext = requireNotNull(playable.playbackContext)
                assertEquals("tt123456", playbackContext.contentId)
                assertEquals(episode.id, playbackContext.videoId)
                assertEquals(1, playbackContext.season); assertEquals(2, playbackContext.episode)
                gate.countDown(); withTimeout(2_000) { pending.await() }
                val terminal = updates.until { it.terminal }
                assertEquals(source.nativePlaybackToken, terminal.groups.pool().single().nativePlaybackToken)
                bridge.accept(request, terminal.sourcePublicationId, terminal.groups)
                pool.optOut()
                assertFalse(repo.isSourcePoolPublicationCurrent(publication))
                assertFalse(requireNotNull(bridge.currentGroups(request)).any { it.base == SourceIndexClient.GROUP_ID })
                assertTrue(repo.resolve(source, episode).isFailure)
            } finally { poolRelease.complete(Unit); gate.countDown(); pending.cancelAndJoin(); updates.close() }
        } }
    }

    @Test fun all257CanonicalRowsGetPrivateBindingsAndCopiedHashCannotReuseOne() = runBlocking {
        SourceIndexLifecycle.invalidate()
        open().use { session -> PoolFixture({ session }, { _, _ -> (0 until 257).map(::pooled) }).use { pool ->
            val resolved = CopyOnWriteArrayList<StreamSource>(); val repo = repository(pool, { session }, resolved)
            val sources = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().pool()
            assertEquals(257, sources.size)
            assertEquals((0 until 257).map(::hash), sources.map { it.infoHash })
            assertEquals(257, sources.mapNotNull { it.nativePlaybackToken }.toSet().size)
            for (source in sources) assertTrue(repo.resolve(source, episode).isSuccess)
            assertEquals((0 until 257).map(::hash), resolved.map { it.infoHash })
            val admitted = sources.first()
            for (copy in listOf(admitted.copy(infoHash = hash(999)), admitted.copy(fileIdx = 3),
                admitted.copy(url = "https://forged.invalid/video"), admitted.copy(nzbUrl = "https://forged.invalid/nzb"),
                admitted.copy(addon = "Another provider"))) {
                assertTrue(repo.resolve(copy, episode).isFailure)
            }
            assertEquals(257, resolved.size)
            assertTrue(repo.resolve(admitted.copy(title = "UI title", description = "UI description", quality = "4K",
                accountConfirmedCacheRevision = 123L), episode).isSuccess)
            assertEquals(hash(0), resolved.last().infoHash)
        } }
    }

    @Test fun optOutStripsPoolBindingWithoutCancelingBlockedOrdinaryProvider() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val gate = CountDownLatch(1); val streamEntered = CountDownLatch(1)
        val blockedAddon = "https://peer.invalid/manifest.json"
        val transport = Transport().also { it.beforeLoad = { input ->
            if (input.getJSONObject("request").getString("resource") == "stream" &&
                input.getJSONArray("addons").getJSONObject(0).getString("transportUrl") == blockedAddon) {
                streamEntered.countDown(); check(gate.await(3, TimeUnit.SECONDS))
            }
        } }
        open(transport, Runtime(defaultAddons + blockedAddon)).use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session }); val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) { repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect { updates.send(it) } }
            try {
                val early = updates.until { it.groups.any { group -> group.base == SourceIndexClient.GROUP_ID } && it.groups.ordinary().isNotEmpty() }
                assertTrue(streamEntered.await(2, TimeUnit.SECONDS))
                val oldPool = early.groups.pool().single(); val ordinary = early.groups.ordinary().single()
                val cancels = transport.cancelCalls.get()
                pool.optOut()
                assertEquals(early.sourcePublicationId, withTimeout(2_000) { repo.sourceInvalidations().first() })
                assertTrue(repo.resolve(oldPool, episode).isFailure)
                assertTrue(repo.resolve(ordinary, episode).isSuccess)
                assertTrue(pending.isActive); assertEquals(1, transport.streamReturns.get())
                assertEquals(cancels, transport.cancelCalls.get())
                gate.countDown(); withTimeout(2_000) { pending.await() }
                val terminal = updates.until { it.terminal }
                assertFalse(terminal.groups.any { it.base == SourceIndexClient.GROUP_ID })
                assertEquals(2, terminal.groups.ordinary().size)
                assertTrue(terminal.groups.ordinary().any { it.nativePlaybackToken == ordinary.nativePlaybackToken })
                terminal.groups.ordinary().forEach { assertTrue(repo.resolve(it, episode).isSuccess) }
            } finally { gate.countDown(); pending.cancelAndJoin(); updates.close() }
        } }
    }

    @Test fun terminalContextRetainsOpaqueInvalidationReplayAndOrdinaryToken() = runBlocking {
        SourceIndexLifecycle.invalidate()
        open().use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session }); val updates = mutableListOf<StreamLoadUpdate>()
            repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect { updates += it }
            val terminal = updates.last(); assertTrue(terminal.terminal)
            val pooled = terminal.groups.pool().single(); val ordinary = terminal.groups.ordinary().single()
            val publication = requireNotNull(terminal.sourcePublicationId)
            UUID.fromString(publication); assertNotEquals(pooled.nativePlaybackToken, publication)
            pool.optOut()
            assertEquals(publication, withTimeout(2_000) { repo.sourceInvalidations().first() })
            // Subscribe again after the first callback has completed: finite loading has no collector now.
            assertEquals(publication, withTimeout(2_000) { repo.sourceInvalidations().first() })
            assertTrue(repo.resolve(pooled, episode).isFailure)
            assertTrue(repo.resolve(ordinary, episode).isSuccess)
        } }
    }

    @Test fun revokingSuspendedAuthorizedQueryCancelsOnlyPoolParticipant() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val gate = CountDownLatch(1); val streamEntered = CountDownLatch(1)
        val entered = CompletableDeferred<Unit>(); val stopped = CompletableDeferred<Unit>()
        val transport = Transport().also { it.beforeLoad = { input ->
            if (input.getJSONObject("request").getString("resource") == "stream") {
                streamEntered.countDown(); check(gate.await(3, TimeUnit.SECONDS))
            }
        } }
        open(transport).use { session -> PoolFixture({ session }, { id, authorization ->
            SourceIndexClient.fetchPooledAuthorizedUsing(id, authorization, nowNanos = { 0L }, page = { _, _, _, _ ->
                entered.complete(Unit)
                try { awaitCancellation() } finally { stopped.complete(Unit) }
            })
        }).use { pool ->
            val repo = repository(pool, { session }); val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) { repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect { updates.send(it) } }
            try {
                withTimeout(2_000) { entered.await() }; assertTrue(streamEntered.await(2, TimeUnit.SECONDS))
                val cancels = transport.cancelCalls.get()
                pool.optOut(); withTimeout(2_000) { stopped.await() }
                withTimeout(2_000) { repo.sourceInvalidations().first() }
                assertTrue(pending.isActive); assertEquals(cancels, transport.cancelCalls.get())
                gate.countDown(); withTimeout(2_000) { pending.await() }
                val terminal = updates.until { it.terminal }
                assertEquals(1, pool.queries.size)
                assertFalse(terminal.groups.any { it.base == SourceIndexClient.GROUP_ID })
                assertTrue(repo.resolve(terminal.groups.ordinary().single(), episode).isSuccess)
            } finally { gate.countDown(); pending.cancelAndJoin(); updates.close() }
        } }
    }

    @Test fun poolAwaiterCancellationRunsOutsideRepositoryAndSessionMonitors() = runBlocking {
        for (retireDuringPublication in listOf(false, true)) {
            SourceIndexLifecycle.invalidate()
            val metadataGate = CountDownLatch(1); val streamGate = CountDownLatch(1)
            val streamEntered = CountDownLatch(1)
            val queryEntered = CompletableDeferred<Unit>()
            val monitors = Channel<Pair<Boolean, Boolean>>(Channel.UNLIMITED)
            val primary = defaultAddons.single(); val peer = "https://peer.invalid/manifest.json"
            val transport = Transport().also {
                it.beforeLoad = { input ->
                    val resource = input.getJSONObject("request").getString("resource")
                    val addon = input.getJSONArray("addons").getJSONObject(0).getString("transportUrl")
                    if (resource == "meta" && addon == primary) check(metadataGate.await(3, TimeUnit.SECONDS))
                    if (resource == "stream" && addon == peer) {
                        streamEntered.countDown(); check(streamGate.await(3, TimeUnit.SECONDS))
                    }
                }
                it.contentOverride = { request, addon ->
                    if (request.getString("resource") != "meta" || addon != primary) null
                    else JSONObject().put("meta", JSONObject().put("id", "tt123456").put("type", "series").put("name", "Changed primary metadata")
                        .put("videos", JSONArray().put(JSONObject().put("id", episode.id).put("season", 9).put("episode", 9).put("title", "Changed coordinates"))))
                }
            }
            open(transport, Runtime(listOf(primary, peer))).use { session ->
                lateinit var repo: NativeCatalogRepository
                PoolFixture({ session }, { _, _ ->
                    suspendCancellableCoroutine<List<SourceIndexClient.PooledSource>> { continuation ->
                        continuation.invokeOnCancellation {
                            monitors.trySend(Thread.holdsLock(repo) to Thread.holdsLock(session))
                        }
                        queryEntered.complete(Unit)
                    }
                }).use { pool ->
                    repo = repository(pool, { session })
                    val original = async(Dispatchers.Default) { runCatching {
                        repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect {}
                    } }
                    try {
                        withTimeout(2_000) { queryEntered.await() }
                        assertTrue(streamEntered.await(2, TimeUnit.SECONDS))
                        assertEquals(listOf("tt123456:1:2"), pool.queries)
                        // Peer metadata admitted the original query. The later primary metadata
                        // changes its target inside real Session publication, without replacing a
                        // provider slot or canceling the shared coordinator through another path.
                        if (retireDuringPublication) metadataGate.countDown() else pool.optOut()
                        val held = withTimeout(2_000) { monitors.receive() }
                        assertFalse("Pool cancellation callback held repository monitor", held.first)
                        assertFalse("Pool cancellation callback held Session monitor", held.second)
                        assertTrue(original.isActive)
                        pool.optOut(); metadataGate.countDown(); streamGate.countDown()
                        withTimeout(2_000) { original.await() }
                    } finally {
                        pool.optOut(); metadataGate.countDown(); streamGate.countDown()
                        original.cancelAndJoin(); monitors.close()
                    }
                }
            }
        }
    }

    @Test fun lateOrdinaryTorrentPartialStartsNewHoardWorkerAfterPriorBodyExited() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val gate = CountDownLatch(1); val lateEntered = CountDownLatch(1)
        val lateAddon = "https://late.invalid/manifest.json"
        val probe = WorkerBodyExitProbe()
        val heldChild = AtomicReference<CompletableJob?>(null)
        val contributions = Channel<List<String>>(Channel.UNLIMITED)
        val calls = AtomicInteger()
        val transport = Transport().also {
            it.beforeLoad = { input ->
                if (input.getJSONObject("request").getString("resource") == "stream" &&
                    input.getJSONArray("addons").getJSONObject(0).getString("transportUrl") == lateAddon) {
                    lateEntered.countDown(); check(gate.await(3, TimeUnit.SECONDS))
                }
            }
            it.contentOverride = { request, addon ->
                if (request.getString("resource") != "stream") null else JSONObject().put("streams", JSONArray().put(JSONObject()
                    .put("infoHash", hash(if (addon == lateAddon) 1 else 0)).put("name", "Ordinary torrent")))
            }
        }
        open(transport, Runtime(defaultAddons + lateAddon)).use { session ->
            PoolFixture({ session }, { _, _ -> emptyList() }, contribute = { id, descriptors, _ ->
                assertEquals("tt123456:1:2", id)
                if (calls.incrementAndGet() == 1) {
                    val worker = requireNotNull(currentCoroutineContext()[Job])
                    probe.worker.set(worker)
                    heldChild.set(Job(worker))
                }
                contributions.trySend(descriptors.map { it.id })
                // No suspension follows in this fake. The context probe signals after the real
                // worker consumes its empty pending slot and exits its coroutine body.
                probe.contributeReturned.set(true)
            }, scopeContext = probe).use { pool ->
                val repo = repository(pool, { session })
                val pending = async(Dispatchers.Default) {
                    repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect {}
                }
                try {
                    assertTrue(lateEntered.await(2, TimeUnit.SECONDS))
                    withTimeout(2_000) { probe.bodyExited.await() }
                    val firstWorker = requireNotNull(probe.worker.get())
                    assertTrue(firstWorker.isActive); assertFalse(firstWorker.isCompleted)
                    assertTrue(requireNotNull(heldChild.get()).isActive)
                    assertEquals(listOf(hash(0)), withTimeout(2_000) { contributions.receive() })
                    gate.countDown()
                    val late = withTimeout(2_000) {
                        var emitted = contributions.receive()
                        while (hash(1) !in emitted) emitted = contributions.receive()
                        emitted
                    }
                    assertTrue(hash(0) in late); assertTrue(hash(1) in late)
                    // The original worker is still alive solely because of its unfinished child.
                    // The late hash therefore needed a replacement worker, not its completed loop.
                    assertTrue(firstWorker.isActive); assertFalse(firstWorker.isCompleted)
                    withTimeout(2_000) { pending.await() }
                } finally {
                    gate.countDown(); heldChild.get()?.complete()
                    pending.cancelAndJoin(); contributions.close()
                }
            }
        }
    }

    @Test fun missingMoatMakesNoPageRequestAndDoesNotBlockOrdinarySources() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val pages = AtomicInteger()
        open().use { session -> PoolFixture({ session }, { id, authorization ->
            SourceIndexClient.fetchPooledAuthorizedUsing(id, authorization, nowNanos = { 0L }, page = { _, _, _, _ ->
                pages.incrementAndGet(); error("Missing moat must prevent a page attempt")
            })
        }, moat = null).use { pool ->
            val repo = repository(pool, { session })
            val groups = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow()
            assertEquals(0, pages.get()); assertFalse(groups.any { it.base == SourceIndexClient.GROUP_ID })
            assertTrue(repo.resolve(groups.ordinary().single(), episode).isSuccess)
        } }
    }

    @Test fun newRequestCannotAuthorizePoolFromSameOwnerCachedMetadata() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val runtime = Runtime(defaultAddons, kids = true); val transport = Transport(); val gate = CountDownLatch(1)
        open(transport, runtime).use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session })
            repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow(); assertEquals(1, pool.queries.size)
            pool.queries.clear(); runtime.blockedMeta = true
            transport.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "meta") check(gate.await(3, TimeUnit.SECONDS)) }
            val updates = Channel<StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) { runCatching {
                repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).collect { updates.send(it) }
            } }
            try {
                withTimeout(2_000) { updates.receive() }; assertTrue(pool.queries.isEmpty())
                gate.countDown(); withTimeout(2_000) { pending.await() }
                assertTrue(pool.queries.isEmpty())
                assertTrue(generateSequence { updates.tryReceive().getOrNull() }.all { update -> update.groups.none { it.base == SourceIndexClient.GROUP_ID } })
            } finally { gate.countDown(); pending.cancelAndJoin(); updates.close() }
        } }
    }

    @Test fun preparedEpisodeRefreshesOnlyItsCurrentOwnersExactSavedSpotWithoutAnotherFetch() = runBlocking {
        val transport = Transport()
        val runtime = Runtime(defaultAddons).apply { resume = episode.id to 36_000L }
        open(transport, runtime).use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session })
            val prep = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            try {
                prep.updates().collect {}
                val row = prep.groups.ordinary().single()
                val video = prep.resolve(row).getOrThrow()
                assertEquals(36_000L, video.startPositionMs)
                val fetches = transport.streamCalls.get()
                runtime.resume = episode.id to 83_000L
                assertEquals(83_000L, repo.preparedEpisodePositionMs(prep, row, video, episode))
                runtime.resume = "other" to 400_000L
                assertEquals(0L, repo.preparedEpisodePositionMs(prep, row, video, episode))
                val reads = runtime.resumeQueries
                assertNull(repo.preparedEpisodePositionMs(prep, row, video, episode.copy(id = "other")))
                assertNull(repo.preparedEpisodePositionMs(prep, row, video, episode.copy(season = 8)))
                assertNull(repo.preparedEpisodePositionMs(prep, row, video, episode.copy(episode = 4)))
                val identity = requireNotNull(video.playbackContext)
                assertNull(repo.preparedEpisodePositionMs(prep, row,
                    video.copy(playbackContext = identity.copy(nativeSessionRevision = -1)), episode))
                assertNull(repo.preparedEpisodePositionMs(prep, row.copy(nativePlaybackToken = null), video, episode))
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                assertNull(repo.preparedEpisodePositionMs(prep, row, video, episode))
                assertEquals(reads, runtime.resumeQueries)
                assertEquals(fetches, transport.streamCalls.get())
            } finally { prep.close() }
        }
    }

    @Test fun preparedPoolUsesFreshExactEpisodeAndRejectsMismatchedCoordinates() = runBlocking {
        SourceIndexLifecycle.invalidate()
        open().use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session })
            repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow(); pool.queries.clear()
            val wrong = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode.copy(season = 9, episode = 9)))
            try {
                assertTrue(runCatching { wrong.updates().collect {} }.isFailure)
                assertTrue(wrong.groups.isEmpty()); assertTrue(pool.queries.isEmpty()); assertNull(wrong.adopt())
            } finally { wrong.close() }
            val exact = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            try {
                exact.updates().collect {}
                assertEquals(listOf("tt123456:1:2"), pool.queries)
                val source = exact.groups.pool().single()
                assertTrue(exact.resolve(source.copy(infoHash = hash(999))).isFailure)
                val context = exact.resolve(source).getOrThrow().playbackContext!!
                assertEquals(episode.id, context.videoId); assertEquals(1, context.season); assertEquals(2, context.episode)
            } finally { exact.close() }
        } }
    }

    @Test fun retiredPreparedPoolIsHiddenBeforeCallbacksAndOnlySelectedPoolRetiresAdoption() = runBlocking {
        for (selectPooled in listOf(false, true)) {
            SourceIndexLifecycle.invalidate()
            val callbackEntered = CountDownLatch(1); val callbackRelease = CountDownLatch(1)
            val callbackFinished = CountDownLatch(1)
            open().use { session ->
                PoolFixture({ session }, { _, _ -> listOf(pooled()) }, onAuthorization = { authorization ->
                    // Registered before capture returns, hence before the real SourceContext observer.
                    authorization.onRevoked {
                        callbackEntered.countDown()
                        try { check(callbackRelease.await(5, TimeUnit.SECONDS)) }
                        finally { callbackFinished.countDown() }
                    }
                }).use { pool ->
                    val repo = repository(pool, { session })
                    val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
                    try {
                        prepared.updates().collect {}
                        val pooledSource = prepared.groups.pool().single()
                        val ordinary = prepared.groups.ordinary().single()
                        assertTrue(prepared.resolve(if (selectPooled) pooledSource else ordinary).isSuccess)
                        val authorization = pool.authorizations.single()
                        authorization.closeDeferred()
                        assertTrue(callbackEntered.await(2, TimeUnit.SECONDS))
                        assertTrue(authorization.isRetired())
                        assertEquals(1L, callbackFinished.count)
                        // No invalidation collector or cleanup callback has run. Scalar retirement
                        // must filter the synchronous getter without revoking ordinary bindings.
                        assertFalse(prepared.groups.any { it.base == SourceIndexClient.GROUP_ID })
                        assertEquals(ordinary.nativePlaybackToken, prepared.groups.ordinary().single().nativePlaybackToken)
                        assertTrue(prepared.resolve(pooledSource).isFailure)
                        if (selectPooled) {
                            assertFalse(prepared.isCurrent())
                            assertNull(prepared.adopt())
                        } else {
                            assertTrue(prepared.isCurrent())
                            assertTrue(prepared.resolve(ordinary).isSuccess)
                            val adoption = requireNotNull(prepared.adopt())
                            try {
                                assertFalse(adoption.groups.any { it.base == SourceIndexClient.GROUP_ID })
                                assertEquals(ordinary.nativePlaybackToken, adoption.groups.ordinary().single().nativePlaybackToken)
                                assertTrue(repo.resolve(ordinary, episode).isSuccess)
                                assertEquals(1L, callbackFinished.count)
                            } finally { adoption.rollback() }
                        }
                    } finally {
                        callbackRelease.countDown(); prepared.close()
                        if (callbackEntered.count == 0L) assertTrue(callbackFinished.await(2, TimeUnit.SECONDS))
                    }
                }
            }
        }
    }

    @Test fun preparedAdoptionRetiresOnlyPreviousPoolAfterPublishedCommitAndPreservesRollback() = runBlocking {
        SourceIndexLifecycle.invalidate()
        open().use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session })
            val foreground = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().pool().single()
            val foregroundLease = pool.authorizations.single()
            val rejected = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            try {
                rejected.updates().collect {}
                val rejectedLease = pool.authorizations[1]
                val source = rejected.groups.pool().single()
                assertTrue(rejected.resolve(source).isSuccess)
                val adoption = requireNotNull(rejected.adopt())
                assertTrue(foregroundLease.isCurrent()); assertTrue(rejectedLease.isCurrent())
                adoption.rollback()
                assertTrue(foregroundLease.isCurrent()); assertTrue(rejectedLease.isRetired())
                assertTrue(repo.resolve(foreground, episode).isSuccess)
            } finally { rejected.close() }

            val approved = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            try {
                approved.updates().collect {}
                val incomingLease = pool.authorizations[2]
                val incoming = approved.groups.pool().single()
                assertTrue(approved.resolve(incoming).isSuccess)
                val adoption = requireNotNull(approved.adopt())
                // Adoption remains reversible until the host acknowledges publication.
                assertTrue(foregroundLease.isCurrent()); assertTrue(incomingLease.isCurrent())
                adoption.commitPublished()
                assertTrue(foregroundLease.isRetired()); assertTrue(incomingLease.isCurrent())
                assertTrue(repo.resolve(incoming, episode).isSuccess)
                adoption.commitPublished()
                assertTrue(foregroundLease.isRetired()); assertTrue(incomingLease.isCurrent())
                assertTrue(repo.resolve(incoming, episode).isSuccess)
                assertTrue(adoption.groups.any { it.base == SourceIndexClient.GROUP_ID })
                adoption.rollback()
                assertTrue(incomingLease.isCurrent())
                assertTrue(repo.resolve(incoming, episode).isSuccess)
            } finally { approved.close() }
        } }
    }

    @Test fun profileSwitchAndMountedSessionReplacementRejectCapturedPoolBindings() = runBlocking {
        for (switchProfile in listOf(true, false)) {
            SourceIndexLifecycle.invalidate()
            open().use { first -> open().use { second ->
                var mounted = first
                PoolFixture({ mounted }, { _, _ -> listOf(pooled()) }).use { pool ->
                    val repo = repository(pool, { mounted })
                    val original = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().pool().single()
                    if (switchProfile) first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest"))) else mounted = second
                    assertTrue(repo.resolve(original, episode).isFailure)
                    val replacement = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().pool().single()
                    assertNotEquals(original.nativePlaybackToken, replacement.nativePlaybackToken)
                    assertEquals(if (switchProfile) "guest" else "owner", repo.resolve(replacement, episode).getOrThrow().playbackContext!!.owner.profileId)
                    assertTrue(repo.resolve(original, episode).isFailure)
                }
            } }
        }
    }

    @Test fun sameHostIndependentAddonConfigurationsRetainTheirBindingsAfterPoolOptOut() = runBlocking {
        SourceIndexLifecycle.invalidate()
        val addons = listOf("https://addon.invalid/config-one/manifest.json", "https://addon.invalid/config-two/manifest.json")
        open(runtime = Runtime(addons)).use { session -> PoolFixture({ session }, { _, _ -> listOf(pooled()) }).use { pool ->
            val repo = repository(pool, { session })
            val groups = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow()
            val ordinaryGroups = groups.filter { it.base != SourceIndexClient.GROUP_ID }
            assertEquals(listOf("addon.invalid", "addon.invalid"), ordinaryGroups.map { it.addon })
            assertEquals(addons, ordinaryGroups.map { it.base })
            assertEquals(2, ordinaryGroups.map { it.sourceInstanceId }.toSet().size)
            val ordinary = ordinaryGroups.flatMap { it.streams }
            assertEquals(2, ordinary.mapNotNull { it.nativePlaybackToken }.toSet().size)
            pool.optOut(); withTimeout(2_000) { repo.sourceInvalidations().first() }
            assertTrue(repo.resolve(groups.pool().single(), episode).isFailure)
            ordinary.forEach { assertTrue(repo.resolve(it, episode).isSuccess) }
        } }
    }
}
