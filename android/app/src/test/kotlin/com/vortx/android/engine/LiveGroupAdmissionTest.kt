package com.vortx.android.engine

import com.vortx.android.iptv.LiveLockChallenge
import com.vortx.android.iptv.LiveLockStore
import com.vortx.android.iptv.LivePlaylistLocks
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.guideDigest
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.last
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveGroupAdmissionTest {
    private val base = "https://sample.invalid/manifest.json"

    private class Fixture : VortxResourceTransport {
        val calls = CopyOnWriteArrayList<String>()
        var member: String? = "incoming"
        val held = CountDownLatch(1)
        val streamReady = CountDownLatch(1)
        val release = CountDownLatch(1)
        val targets = CopyOnWriteArrayList<String>()
        override fun makeCancellation() = object : VortxResourceCancellation {
            override fun cancel() {}
            override fun close() {}
        }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson)
            val request = input.getJSONObject("request")
            val id = request.getString("id")
            val resource = request.getString("resource")
            calls.add("$resource/$id")
            val addon = input.getJSONArray("addons").getJSONObject(0)
            targets.add(addon.getString("transportUrl"))
            if (resource == "stream" && id == "indirect") streamReady.countDown()
            if (resource == "meta" && id in setOf("changing", "indirect")) {
                held.countDown()
                check(release.await(3, TimeUnit.SECONDS))
            }
            fun title(key: String) = JSONObject().put("id", key).put("type", request.getString("type")).put("name", key)
            val content = when (resource) {
                "catalog" -> JSONObject().put("metas", if (id == "private")
                    JSONArray(listOfNotNull(member?.let(::title))) else JSONArray(listOf(title("incoming"), title("ordinary"))))
                "meta" -> JSONObject().put("meta", title(id).apply {
                    if (id == "indirect") put("behaviorHints", JSONObject().put("defaultVideoId", "incoming"))
                })
                "stream" -> JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://sample.invalid/film")))
                else -> error("Unexpected request")
            }
            val groups = JSONArray().put(JSONObject().put("addonId", input.getJSONArray("addons").getJSONObject(0).getString("id"))
                .put("status", "ready").put("content", content))
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId"))
                .put("generation", input.getLong("generation")).put("request", request)
                .put("cancelled", false).put("groups", groups).toString()
        }
    }

    private fun open(transport: Fixture, other: String? = null): VortxNativeSession {
        val scope = VortxAccountScope("membership-fixture", "owner")
        val store = NativeSearchBatchTest.Store()
        val runtime = NativeSearchBatchTest.Runtime()
        VortxNativeSession.open(scope, "Owner", runtime, store, transport, true).close()
        val state = JSONObject(requireNotNull(store.value))
        val manifest = JSONObject("""{"id":"fixture","name":"Fixture","resources":["catalog","meta","stream"],
            "types":["tv","movie"],"catalogs":[{"type":"tv","id":"private"},
            {"type":"movie","id":"films","extraSupported":["search"]}]}""")
        val descriptor = JSONObject().put("transportUrl", base).put("flags", JSONObject()).put("manifest", manifest)
        val record = JSONObject().put("addedAt", 1).put("removedAt", 0).put("valueAt", 1).put("value", descriptor)
        val records = JSONObject().put(base, record)
        if (other != null) {
            val second = JSONObject(record.toString())
            second.getJSONObject("value").put("transportUrl", other)
            records.put(other, second)
        }
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject()
            .put("records", records).put("order", JSONObject().put("ids", JSONArray())))
        store.value = state.toString()
        return VortxNativeSession.open(scope, "Owner", runtime, store, transport)
    }

    @Test fun retiredSessionDoesNotPublishCachedMetadataOrThrowIntoTheDetailCollector() = runBlocking {
        open(Fixture()).use { session ->
            var retired = false
            val repo = NativeCatalogRepository { check(!retired) { "Native owner changed" }; session }
            assertTrue(repo.meta(MediaType.MOVIE, "ordinary").isSuccess)
            assertEquals("ordinary", repo.peekMeta(MediaType.MOVIE, "ordinary")?.id)
            retired = true
            assertNull(repo.peekMeta(MediaType.MOVIE, "ordinary"))
        }
    }

    @Test fun currentGroupAppliesToHomeSearchCachedDetailsAndRequestsBeforeTransport() = runBlocking {
        val directory = Files.createTempDirectory("live-membership").toFile()
        try {
            val transport = Fixture()
            open(transport).use { session ->
                val locks = LiveLockStore(directory)
                val repo = NativeCatalogRepository(liveLocks = locks) { session }
                assertTrue(repo.meta(MediaType.MOVIE, "incoming").isSuccess)
                lock(repo, locks)
                val home = repo.home().getOrThrow()
                assertEquals(listOf("ordinary"), home.flatMap { it.items }.map { it.id })
                assertEquals(listOf("ordinary"), repo.searchUpdates("query").last().first.map { it.id })
                assertNull(repo.peekMeta(MediaType.MOVIE, "incoming"))
                assertFalse(repo.generalTitleAllowed(MediaType.MOVIE, "incoming"))
                transport.calls.clear()
                assertTrue(repo.meta(MediaType.MOVIE, "incoming").isFailure)
                assertTrue(repo.streams(MediaType.MOVIE, "incoming", null).getOrNull().isNullOrEmpty())
                assertTrue(transport.calls.isEmpty())
                assertTrue(repo.meta(MediaType.MOVIE, "ordinary").isSuccess)
                transport.member = null
                assertTrue(repo.home().getOrThrow().flatMap { it.items }.isEmpty())
                assertNull(repo.peekMeta(MediaType.MOVIE, "ordinary"))
                transport.calls.clear()
                assertTrue(repo.meta(MediaType.MOVIE, "ordinary").isFailure)
                assertTrue(transport.calls.isEmpty())
                transport.member = "next"
                assertEquals(listOf("incoming", "ordinary"), repo.home().getOrThrow().flatMap { it.items }.map { it.id })
                assertFalse(repo.generalTitleAllowed(MediaType.MOVIE, "next"))
                assertFalse(repo.generalTitleAllowed(MediaType.MOVIE, "old"))
            }
        } finally { directory.deleteRecursively() }
    }

    private fun lock(repo: NativeCatalogRepository, locks: LiveLockStore) {
        val owner = repo.continueWatchingOwner()
        val route = Any()
        val source = guideDigest(base)
        val group = LiveStationBoard(listOf(Catalog("$base|tv|private", "Group",
            listOf(MetaItem("old", MediaType.TV, "Old")), type = "tv"))).rows.single()
        val grant = LiveLockChallenge(owner, source, route, { true }, { 1L }).finish(true)!!
        assertTrue(locks.save(locks.read(owner.accountSlot), owner, source, route, grant,
            playlist = LivePlaylistLocks().toggleGroup(group)))
    }

    @Test fun changedMembershipRejectsAnAlreadyRunningDetailBeforeCacheOrPublication() = runBlocking {
        val directory = Files.createTempDirectory("live-late").toFile()
        val transport = Fixture()
        try {
            open(transport).use { session ->
                val locks = LiveLockStore(directory)
                val repo = NativeCatalogRepository(liveLocks = locks) { session }
                lock(repo, locks)
                assertTrue(repo.home().isSuccess)
                val before = locks.contentChanges.value
                val detail = async(Dispatchers.IO) { repo.meta(MediaType.MOVIE, "changing") }
                assertTrue(transport.held.await(2, TimeUnit.SECONDS))
                transport.member = "changing"
                assertTrue(repo.home().isSuccess)
                transport.release.countDown()
                assertNotSame(before, locks.contentChanges.value)
                assertTrue(detail.await().isFailure)
                assertNull(repo.peekMeta(MediaType.MOVIE, "changing"))
            }
        } finally { transport.release.countDown(); directory.deleteRecursively() }
    }

    @Test fun identicalStationIdCanStillReachAnUnrelatedInstallation() = runBlocking {
        val directory = Files.createTempDirectory("live-peer").toFile()
        val transport = Fixture()
        val peer = "https://second.invalid/manifest.json"
        try {
            open(transport, peer).use { session ->
                val locks = LiveLockStore(directory)
                val repo = NativeCatalogRepository(liveLocks = locks) { session }
                lock(repo, locks)
                for (member in listOf("incoming", null)) {
                    transport.member = member
                    val rows = repo.home().getOrThrow()
                    assertEquals(1, rows.flatMap { it.items }.count { it.id == "incoming" })
                    transport.targets.clear()
                    assertTrue(repo.meta(MediaType.MOVIE, "incoming").isSuccess)
                    assertEquals(listOf(peer), transport.targets.toList())
                    assertEquals(guideDigest(peer), repo.peekMeta(MediaType.MOVIE, "incoming")?.liveSource)
                    transport.targets.clear()
                    val groups = repo.streams(MediaType.MOVIE, "incoming", null).getOrThrow()
                    assertEquals(listOf(peer), groups.map { it.base })
                    assertEquals(setOf(peer), transport.targets.toSet())
                }
            }
        } finally { directory.deleteRecursively() }
    }

    @Test fun aFastDirectRowCannotPrecedeTheSameInstallationsLockedDefaultVideo() = runBlocking {
        val directory = Files.createTempDirectory("live-indirect").toFile()
        val transport = Fixture()
        try {
            open(transport).use { session ->
                val locks = LiveLockStore(directory)
                val repo = NativeCatalogRepository(liveLocks = locks) { session }
                lock(repo, locks)
                assertTrue(repo.home().isSuccess)
                val visible = CopyOnWriteArrayList<String>()
                val first = CompletableDeferred<Unit>()
                val result = async(Dispatchers.IO) {
                    runCatching { repo.streamUpdates(MediaType.MOVIE, "indirect", null).collect { update ->
                        visible.addAll(update.groups.flatMap { it.streams }.map { it.title })
                        if (update.loaded > 0) first.complete(Unit)
                    } }
                }
                assertTrue(transport.held.await(2, TimeUnit.SECONDS))
                assertTrue(transport.streamReady.await(2, TimeUnit.SECONDS))
                withTimeout(2_000) { first.await() }
                transport.release.countDown()
                result.await().getOrThrow()
                assertTrue(visible.isEmpty())
                assertNull(repo.peekMeta(MediaType.MOVIE, "indirect"))
            }
        } finally { transport.release.countDown(); directory.deleteRecursively() }
    }
}
