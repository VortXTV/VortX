package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.player.PlaybackOwnerEpoch
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TestTimeSource
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.last
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FocusedMovieLookupTest {
    private val id = "tt1234567"
    private val publicUrl = "https://v3-cinemeta.strem.io/manifest.json"
    private val peer = "https://streams.invalid/manifest.json"

    private class Fixture(val held: Boolean = false, val unsafe: String? = null) : VortxResourceTransport {
        val calls = CopyOnWriteArrayList<Pair<String, String>>()
        val budgets = CopyOnWriteArrayList<Long>()
        val release = CountDownLatch(if (held) 1 else 0)
        val entered = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        val stream = CountDownLatch(1)
        val first = AtomicBoolean(true)
        private inner class Token : VortxResourceCancellation {
            var observing = false
            override fun cancel() { if (observing) cancelled.countDown() }
            override fun close() {}
        }
        override fun makeCancellation(): VortxResourceCancellation = Token()
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson)
            val request = input.getJSONObject("request")
            val addon = input.getJSONArray("addons").getJSONObject(0)
            val resource = request.getString("resource")
            val url = addon.getString("transportUrl")
            val public = !url.contains("streams.invalid")
            val probe = public && resource == "meta" && first.getAndSet(false)
            calls.add(url to resource)
            if (probe) {
                budgets += input.getLong("maxResponseBytes")
                (cancellation as Token).observing = true
                entered.countDown()
                check(release.await(4, TimeUnit.SECONDS))
            }
            val groups = JSONArray()
            if (public && resource == "meta" || !public && resource == "stream") {
                val content = JSONObject()
                if (public) {
                    val meta = JSONObject().put("id", request.getString("id")).put("type", "movie").put("name", "Fixture")
                    if (probe && unsafe != null) {
                        val locator = "https://fixture.invalid/movie?token=fixture"
                        when (unsafe) {
                            "video" -> meta.put("videos", JSONArray().put(JSONObject().put("url", locator)))
                            "episode" -> meta.put("videos", JSONArray().put(JSONObject().put("season", 1).put("episode", 1)))
                            "trailer" -> meta.put("trailerStreams", JSONArray().put(JSONObject().put("url", locator)))
                            "externalUrl", "poster" -> meta.put(unsafe, locator)
                            "ordinary" -> meta.put("poster", "https://art.invalid/fixture.jpg")
                                .put("trailerStreams", JSONArray().put(JSONObject().put("ytId", "example")))
                                .put("background", "https://images.metahub.space/background/big/tt1234567/img")
                                .put("logo", "https://images.metahub.space/logo/medium/tt1234567/img")
                                .put("links", JSONArray().put(JSONObject().put("url", "https://www.imdb.com/title/tt1234567/")))
                            "oversize" -> meta.put("name", "x".repeat(260 * 1024))
                            else -> meta.put(unsafe, if (unsafe == "streams") JSONArray() else true)
                        }
                    }
                    content.put("meta", meta)
                } else {
                    stream.countDown()
                    content.put("streams", JSONArray().put(JSONObject().put("url", "https://fixture.invalid/one.mkv").put("title", "Movie 1080p")))
                }
                groups.put(JSONObject().put("addonId", addon.getString("id")).put("status", "ready").put("content", content))
            }
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId"))
                .put("generation", input.getLong("generation")).put("request", request)
                .put("cancelled", false).put("groups", groups).toString()
        }
    }

    private fun session(transport: Fixture, mode: String = ""): VortxNativeSession {
        val scope = VortxAccountScope("movie-fixture", "owner")
        val store = NativeSearchBatchTest.Store()
        val runtime = NativeSearchBatchTest.Runtime()
        VortxNativeSession.open(scope, "Owner", runtime, store, transport, true).close()
        val state = JSONObject(requireNotNull(store.value))
        val profile = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner")
        if (mode == "kids") profile.getJSONObject("parental").put("kids", true)
        if (mode == "disabled") profile.getJSONObject("settings").getJSONArray("disabledAddons").put(publicUrl)
        fun record(url: String, manifestId: String, vararg resources: String): JSONObject {
            val manifest = JSONObject().put("id", manifestId).put("name", "Provider").put("catalogs", JSONArray())
                .put("resources", JSONArray(resources.toList())).put("types", JSONArray(listOf("movie")))
            if (mode == "wrong-prefix") manifest.put("idPrefixes", JSONArray(listOf("other")))
            if (mode == "wrong-type") manifest.put("resources", JSONArray().put(
                JSONObject().put("name", "meta").put("types", JSONArray(listOf("series")))))
            if (mode == "requires-config") manifest.put("behaviorHints", JSONObject().put("configurationRequired", true))
            val value = JSONObject().put("transportUrl", url).put("flags", JSONObject()).put("manifest", manifest)
            return JSONObject().put("addedAt", 1).put("removedAt", 0).put("valueAt", 1).put("value", value)
        }
        val url = if (mode == "configured") "$publicUrl?value=fixture" else publicUrl
        val records = JSONObject().put(url, record(url, "com.linvo.cinemeta", "catalog", "meta"))
            .put(peer, if (mode == "competitor") record(peer, "peer", "meta", "stream") else record(peer, "peer", "stream"))
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject().put("records", records)
            .put("order", JSONObject().put("ids", JSONArray())))
        store.value = state.toString()
        return VortxNativeSession.open(scope, "Owner", runtime, store, transport)
    }

    private suspend fun open(repo: NativeCatalogRepository, target: String = id) {
        val opening = checkNotNull(repo.movieOpening(target, "owner"))
        assertTrue(opening.collect(2_000L) { detail, updates ->
            assertEquals("Fixture", detail?.name)
            val terminal = updates.last()
            assertTrue(terminal.terminal && terminal.selectionReady)
            val selected = terminal.groups.single().streams.single()
            assertEquals(target, repo.resolve(selected, null).getOrThrow().playbackContext?.contentId)
        })
    }

    @Test fun oneSafeMetadataReadAndNoSourcesUntilTheExactMovieIsOpened() = runBlocking {
        val transport = Fixture(unsafe = "ordinary")
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            assertTrue(focus.ready())
            assertEquals(listOf(publicUrl to "meta"), transport.calls)
            assertTrue(transport.budgets.single() <= 256L * 1024)
            assertNull(repo.peekMeta(MediaType.MOVIE, id))
            focus.open(); focus.close()
            open(repo)
            assertEquals(1, transport.calls.count { it == publicUrl to "meta" })
            assertEquals(4, transport.calls.size)
            open(repo)
            assertEquals(8, transport.calls.size)
        }
    }

    @Test fun aClaimedSlowReadSurvivesFocusDisposalWithoutDelayingStreams() = runBlocking {
        val transport = Fixture(held = true)
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            try {
                assertTrue(transport.entered.await(2, TimeUnit.SECONDS))
                focus.open(); focus.close()
                val detail = async(Dispatchers.IO) { open(repo) }
                assertTrue(transport.stream.await(2, TimeUnit.SECONDS))
                assertEquals(1L, transport.cancelled.count)
                transport.release.countDown()
                withTimeout(3_000) { detail.await() }
                assertEquals(4, transport.calls.size)
            } finally { transport.release.countDown(); focus.close() }
        }
    }

    @Test fun leavingTheTileCancelsEvenWhenTheTransportIgnoresIt() = runBlocking {
        val transport = Fixture(held = true)
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            try {
                assertTrue(transport.entered.await(2, TimeUnit.SECONDS))
                focus.close()
                assertTrue(transport.cancelled.await(2, TimeUnit.SECONDS))
            } finally { transport.release.countDown() }
            open(repo)
            assertEquals(5, transport.calls.size)
        }
    }

    @Test fun explicitRefreshOrStaleAccessNeverReusesAnEarlierReceipt() = runBlocking {
        for (case in listOf("refresh", "owner", "epoch", "expiry", "rewind", "denied", "other", "no tap")) {
            val transport = Fixture()
            val clock = TestTimeSource()
            session(transport).use { session ->
                val repo = NativeCatalogRepository { session }
                var permitted = true
                val focus = repo.focusMovie(id, repo.continueWatchingOwner(), clock) { permitted }
                assertTrue(case, focus.ready())
                if (case != "no tap") focus.open()
                focus.close()
                when (case) {
                    "owner" -> for (target in listOf("guest", "owner"))
                        session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
                    "epoch" -> PlaybackOwnerEpoch.invalidate()
                    "expiry" -> clock += 21.seconds
                    "rewind" -> clock += (-1).seconds
                    "denied" -> permitted = false
                    "refresh" -> repo.streamUpdates(MediaType.MOVIE, id, forceRefresh = true).last()
                }
                open(repo, if (case == "other") "tt7654321" else id)
                assertEquals(case, if (case == "refresh") 9 else 5, transport.calls.size)
            }
        }
    }

    @Test fun unsafeOrUnusableResponsesFallBackToTheNormalRequest() = runBlocking {
        for (key in listOf("streams", "private", "isDraft", "isLive", "accessToken", "video", "episode",
            "trailer", "externalUrl", "poster", "oversize")) {
            val transport = Fixture(unsafe = key)
            session(transport).use { session ->
                val repo = NativeCatalogRepository { session }
                val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
                assertFalse(key, focus.ready())
                focus.open(); focus.close()
                open(repo)
                assertEquals(key, 5, transport.calls.size)
            }
        }
    }

    @Test fun noProbeWithoutTheExactPublicInstallationAndCurrentOwner() = runBlocking {
        for (mode in listOf("kids", "disabled", "configured", "competitor", "wrong-prefix", "wrong-type", "requires-config", "off", "foreign", "bad id")) {
            val transport = Fixture()
            session(transport, mode).use { session ->
                val repo = NativeCatalogRepository { session }
                val owner = repo.continueWatchingOwner()
                val focus = repo.focusMovie(if (mode == "bad id") "tt1234567:1:1" else id,
                    if (mode == "foreign") owner.copy(accountSlot = "other") else owner) { mode != "off" }
                assertFalse(mode, focus.ready())
                focus.close()
                assertTrue(mode, transport.calls.isEmpty())
            }
        }
    }

    @Test fun optingOutOfPublicMetadataStillPreparesOnlyTheLocalInstallationProjection() = runBlocking {
        val transport = Fixture()
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner(), allowDescription = false) { true }
            assertFalse(focus.ready())
            assertTrue(transport.calls.isEmpty())
            val read = session.read()
            val rows = session.installedAddons(read.owner, "owner").getJSONArray("addons")
            val descriptors = List(rows.length(), rows::getJSONObject)
            assertNull(focus.restore(session, read, id, descriptors))
            focus.open(); focus.close()
            val plan = checkNotNull(focus.restore(session, read, id, descriptors))
            assertEquals(descriptors.map { it.getString("transportUrl") }, plan.addons.map { it.transportUrl })
            assertEquals(2, plan.pins.size)
            open(repo)
            assertEquals(4, transport.calls.size)
            assertNull(focus.restore(session, read, id, descriptors))
        }
    }

    @Test fun aTapBeforeWorkerAdmissionCannotStartASecondProviderRequest() = runBlocking {
        val transport = Fixture()
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val first = AtomicBoolean(true)
            val gate = CountDownLatch(1)
            val started = CountDownLatch(1)
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) {
                if (first.getAndSet(false)) {
                    started.countDown()
                    check(gate.await(3, TimeUnit.SECONDS))
                }
                true
            }
            try {
                assertTrue(started.await(2, TimeUnit.SECONDS))
                focus.open(); focus.close()
            } finally { gate.countDown() }
            assertFalse(focus.ready())
            open(repo)
            assertEquals(4, transport.calls.size)
        }
    }

    @Test fun switchingOwnerWhileTheTransportIgnoresCancellationRetiresTheOriginalRead() = runBlocking {
        val transport = Fixture(held = true)
        session(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            try {
                assertTrue(transport.entered.await(2, TimeUnit.SECONDS))
                focus.open(); focus.close()
                for (target in listOf("guest", "owner"))
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
                assertTrue(transport.cancelled.await(2, TimeUnit.SECONDS))
            } finally { transport.release.countDown() }
            assertFalse(focus.ready())
            open(repo)
            assertEquals(5, transport.calls.size)
        }
    }

    @Test fun aSecondAdultGetsTheirLocalPlanWithoutSendingAProviderRequest() = runBlocking {
        val transport = Fixture()
        session(transport).use { session ->
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            val repo = NativeCatalogRepository { session }
            val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            assertFalse(focus.ready())
            focus.open()
            val read = session.read()
            val rows = session.installedAddons(read.owner, "owner").getJSONArray("addons")
            val descriptors = List(rows.length(), rows::getJSONObject)
            val projection = checkNotNull(focus.restore(session, read, id, descriptors))
            assertEquals(2, projection.pins.size)
            assertTrue(projection.pins.values.all { it.token("guest") != null && it.token("owner") == null })
            assertTrue(transport.calls.isEmpty())
            focus.retire()
        }
    }

    @Test fun unknownParticipationWaitsForAnOrdinaryOpenAndFocusNeverInspectsTheIndexer() = runBlocking {
        val transport = Fixture()
        session(transport).use { session ->
            var probes = 0
            val participant = NzbSourceAggregator(
                captureScope = { probes++; null }, readScope = { error("No configuration access") },
                keyFor = { _, _, _ -> error("No credential access") }, scopeCurrent = { false },
                searchReleases = { _, _, _, _ -> error("No indexer request") })
            val repo = NativeCatalogRepository(nzbSourceAggregator = participant) { session }
            val initial = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            assertFalse(initial.ready())
            assertEquals(0, probes)
            assertTrue(transport.calls.isEmpty())
            initial.open(); initial.close()
            open(repo)
            assertEquals(1, probes)
            assertEquals(4, transport.calls.size)
            val second = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            assertTrue(second.ready())
            assertEquals(1, probes)
            assertEquals(5, transport.calls.size)
            second.close()
            for (target in listOf("guest", "owner"))
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
            val afterSwitch = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
            assertFalse(afterSwitch.ready())
            assertEquals(1, probes)
            assertEquals(5, transport.calls.size)
            afterSwitch.close()
        }
    }

    @Test fun aParticipatingPoolAlwaysUsesFreshMetadataAndIsNeverContactedByFocus() = runBlocking {
        val transport = Fixture()
        session(transport).use { session ->
            var captures = 0
            val queries = CopyOnWriteArrayList<String>()
            val pool = NativeSourceIndexSource(this@runBlocking,
                captureAuthorization = { original, owner ->
                    captures++
                    com.vortx.android.singularity.SourceIndexLifecycle.issue(
                        { original === session && original.acceptsSourceOwner(owner) }, { null })
                },
                fetch = { target, _ -> queries.add(target); emptyList() },
                contribute = { _, _, _ -> })
            val repo = NativeCatalogRepository(sourceIndexSource = pool) { session }
            repeat(2) { index ->
                val focus = repo.focusMovie(id, repo.continueWatchingOwner()) { true }
                assertFalse(focus.ready())
                assertEquals(index, captures)
                assertEquals(index, queries.size)
                assertEquals(4 * index, transport.calls.size)
                focus.open(); focus.close()
                open(repo)
                assertEquals(4 * (index + 1), transport.calls.size)
                withTimeout(2_000) { focus.awaitRetirement() }
            }
            assertEquals(listOf(id, id), queries.toList())
        }
    }
}
