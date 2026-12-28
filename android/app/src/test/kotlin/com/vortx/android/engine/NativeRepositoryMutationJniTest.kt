package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

/** Real immutable JNI with synthetic resources and, for mirror transport, loopback only. */
class NativeRepositoryMutationJniTest {
    private val scope = VortxAccountScope("account.mutation-fixture", "owner")
    private val fixtureMirrorAccount = com.vortx.android.sync.SessionOwnerSnapshot.Account("fixture-account", 1)
    private class Store : VortxCheckpointStore {
        var value: String? = null
        var commits = 0
        var fail = false
        override fun read(scope: VortxAccountScope) = value
        override fun commit(scope: VortxAccountScope, snapshot: String) { check(!fail) { "Fixture commit rejected" }; value = snapshot; commits++ }
    }
    private fun bindings() = object : VortxRuntimeBindings {
        override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
        override fun hydrate(snapshot: String) = VortxCore.nativeInitFromStateJson(snapshot)
        override fun dispatch(handle: Long, action: String) = VortxCore.nativeDispatchJson(handle, action)
        override fun resolve(handle: Long, request: String) = VortxCore.nativeResolveJson(handle, request)
        override fun state(handle: Long) = VortxCore.nativeGetStateJson(handle)
        override fun delta(handle: Long) = VortxCore.nativeGetStateDeltaJson(handle)
        override fun free(handle: Long) = VortxCore.nativeEngineFree(handle)
    }
    private fun manifest(name: String = "Fixture") = JSONObject().put("id", "fixture").put("name", name).put("version", "1.0.0")
        .put("types", JSONArray(listOf("movie", "series"))).put("resources", JSONArray(listOf("meta"))).put("catalogs", JSONArray())
    private fun metadata(id: String) = JSONObject().put("meta", JSONObject().put("id", id).put("type", "series").put("name", "Exact inventory")
        .put("videos", JSONArray().put(JSONObject().put("id", "opaque-one").put("season", 1).put("episode", 2))
            .put(JSONObject().put("id", "opaque-two").put("season", 1).put("episode", 8))
            .put(JSONObject().put("id", "opaque-three").put("season", 3).put("episode", 1))))
    private inner class Transport : VortxResourceTransport {
        var payload: (JSONObject) -> JSONObject = { request -> if (request.getString("resource") == "manifest") manifest("Replacement") else metadata(request.getString("id")) }
        var entered: CountDownLatch? = null
        var release: CountDownLatch? = null
        var delayedId: String? = null
        var calls = 0
        private val requestedAddonUrls = mutableMapOf<String, MutableSet<String>>()
        fun addonUrlsFor(id: String): Set<String> = synchronized(this) { requestedAddonUrls[id]?.toSet().orEmpty() }
        override fun makeCancellation() = object : VortxResourceCancellation { override fun cancel() {}; override fun close() {} }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson); val request = input.getJSONObject("request")
            calls++
            if (request.getString("id") == delayedId) { entered!!.countDown(); check(release!!.await(10, TimeUnit.SECONDS)) }
            val content = payload(request)
            val addons = input.getJSONArray("addons")
            synchronized(this) {
                requestedAddonUrls.getOrPut(request.getString("id")) { linkedSetOf() }
                    .addAll((0 until addons.length()).map { addons.getJSONObject(it).getString("transportUrl") })
            }
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId")).put("generation", input.getLong("generation"))
                .put("request", request).put("cancelled", false).put("groups", JSONArray((0 until addons.length()).map {
                    JSONObject().put("addonId", addons.getJSONObject(it).getString("id")).put("status", "ready").put("content", content)
                })).toString()
        }
    }
    private fun open(store: Store, transport: Transport, runtime: VortxRuntimeBindings = bindings(),
        onMutation: () -> Unit = {}): VortxNativeSession {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue("Reviewed JNI fixture required", System.getenv("VORTX_JNI_SYNC") == "1" && !path.isNullOrBlank())
        System.load(requireNotNull(path))
        return VortxNativeSession.open(scope, "Owner", runtime, store, transport, true, onMutation = onMutation)
    }
    private fun install(session: VortxNativeSession, url: String = "https://old.invalid/manifest.json", protected: Boolean = false) {
        session.dispatch(listOf(JSONObject().put("type", "install_addon").put("profileId", "owner").put("addon", JSONObject().put("transportUrl", url)
            .put("manifest", manifest()).put("flags", JSONObject().put("official", false).put("protected", protected)))))
    }
    private fun watched(session: VortxNativeSession): Set<String> = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "owner"))
        .getJSONObject("watchedVideoIdsByTitle").optJSONArray("series")?.let { values -> (0 until values.length()).map(values::getString).toSet() }.orEmpty()

    @Test fun portableHistoryCannotMakeAValidGenericAccountTooLargeToSync() {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue("Reviewed JNI fixture required", System.getenv("VORTX_JNI_SYNC") == "1" && !path.isNullOrBlank())
        System.load(requireNotNull(path))
        val directory = java.nio.file.Files.createTempDirectory(java.io.File("build").toPath(), "history-").toFile()
        val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val disk = VortxEncryptedCheckpointStore(directory) { key }
        val transport = Transport()
        try {
            VortxNativeSession.open(scope, "Owner", bindings(), disk, transport, true).use { session ->
                fun native() = session.read().state.getJSONObject("nativeSync").toString().toByteArray()
                val original = native()
                val base = OHJson.Obj().set("nativeSync", original).set("nativeHostPreferences", session.rawHostPreferences())
                // A valid account close to the envelope limit, with unowned fields outside JNI.
                val raw = base.set("futureRoot", OHJson.quote("x".repeat(5_500_000 - base.encoded().size))).encoded()
                fun compose() = NativePlaylistAccountComposer.compose(raw, original, native(), session.rawHostPreferences(), JSONObject())
                compose() // The original complete account fits.
                val file = buildString {
                    append("type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n")
                    repeat(20) { index ->
                        append("movie,tt8$index,tt8$index,").append("a".repeat(400))
                        append(",2020-12-01T02:03:04Z,true,0,1800000,1\r\n")
                    }
                }
                val accounts = historyFixtureAccount(session, disk, raw)
                val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(accounts::saveWatchHistory)
                val preview = transfer.prepareImport(file.byteInputStream())
                assertEquals(20, preview.count)
                val before = disk.captureCheckpoint(scope).plaintext
                val attempt = runCatching { transfer.commit(preview) { true } }
                val after = disk.captureCheckpoint(scope).plaintext
                val syncError = runCatching { compose() }.exceptionOrNull()
                assertNull("History commit changed checkpoint = " + (before != after) +
                    ", complete-account export failed = " + syncError?.message, syncError)
                assertEquals("Complete account exceeds encrypted budget", attempt.exceptionOrNull()?.message)
                assertEquals(before, after)
                assertFalse(session.requiresRecovery())
                val smaller = file.lineSequence().take(2).joinToString("\r\n", postfix = "\r\n")
                transfer.commit(transfer.prepareImport(smaller.byteInputStream())) { true }
                assertNotEquals(before, disk.captureCheckpoint(scope).plaintext)
                assertEquals(1, transfer.prepareExport(WatchHistoryFile.Format.JSON).count)
                compose()
                assertEquals(0, transport.calls)
            }
        } finally { directory.deleteRecursively() }
    }

    // The in-memory Store fixtures exercise local dispatch failures and lifecycle guards alone.
    // The encrypted-store fixture above exercises the production account writer on real JNI.
    private fun saveToTestStore(change: NativeHistoryTransfer.Write) {
        change.session.dispatch(listOf(change.action), change.owner,
            verifyCandidate = change.verifyCandidate, beforeCommit = change.beforeCommit)
    }

    @Test fun offlineTraktPreviewRechecksOwnerAndDoesNotReplayHistory() {
        val store = Store()
        val transport = Transport()
        val fixture = listOf(".", "..", "../..").map { java.io.File(it, "tests/fixtures/portable-history/trakt-v1.json") }
            .first { it.isFile }.readBytes()
        open(store, transport).use { session ->
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
            val before = store.commits
            fun review() = transfer.prepareImport(fixture.inputStream(), trakt = true)
            val batch = review()
            assertEquals(3, batch.count)
            assertEquals(2, batch.duplicates)
            assertEquals(6, batch.unavailable)
            assertEquals(0, batch.unchanged)
            assertEquals(before, store.commits)
            assertTrue(runCatching { transfer.commit(batch) { false } }.isFailure)
            assertEquals(before, store.commits)
            transfer.commit(batch) { true }
            assertEquals(before + 1, store.commits)
            assertEquals(0, review().count)
            assertEquals(3, review().unchanged)
            val output = transfer.prepareExport(WatchHistoryFile.Format.JSON)
            assertEquals(3, WatchHistoryFile.read(output.bytes.inputStream()).entries.single { it.type == "movie" }.timesWatched)
            assertEquals(0, transport.calls)
            session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            assertTrue(runCatching { transfer.commit(batch) { true } }.isFailure)
        }
    }

    @Test fun portableHistoryUsesOneVerifiedCheckpointAndRejectsStalePreviews() {
        val store = Store()
        val transport = Transport()
        val input = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
            "series,tt0903747,tt0903747:1:2,Breaking Bad,2020-12-01T02:03:04Z,true,0,2600000,2\r\n" +
            "movie,tt004,tt004,Film,2020-12-01T02:04:00Z,false,1933,150000,0\r\n"
        open(store, transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val transfer = repo.watchHistoryTransfer(::saveToTestStore)
            val saved = store.commits
            val preview = transfer.prepareImport(input.byteInputStream())
            assertEquals(2, preview.count)
            assertEquals(saved, store.commits)
            assertTrue(runCatching { transfer.commit(preview) { false } }.isFailure)
            assertEquals(saved, store.commits)
            store.fail = true
            assertTrue(runCatching { transfer.commit(preview) { true } }.isFailure)
            assertEquals(saved, store.commits)
            assertTrue(session.requiresRecovery())
        }
        store.fail = false
        open(store, transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val transfer = repo.watchHistoryTransfer(::saveToTestStore)
            val saved = store.commits
            val preview = transfer.prepareImport(input.byteInputStream())
            transfer.commit(preview) { true }
            assertEquals(saved + 1, store.commits)
            assertEquals(0, transfer.prepareImport(input.byteInputStream()).count)
            val conflict = input.replace("2020-", "2021-")
            val retired = transfer.prepareImport(conflict.byteInputStream())
            val staged = transfer.prepareExport(WatchHistoryFile.Format.CSV)
            session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            val after = store.commits
            val sink = java.io.ByteArrayOutputStream()
            assertTrue(runCatching { staged.writeTo(sink) { true } }.isFailure)
            assertEquals(0, sink.size())
            assertTrue(runCatching { transfer.commit(retired) { true } }.isFailure)
            assertEquals(0, repo.watchHistoryTransfer(::saveToTestStore).prepareExport(WatchHistoryFile.Format.CSV).count)
            assertEquals(after, store.commits)
            session.dispatch(listOf(JSONObject("""{"type":"patch_profile","id":"guest","edits":[{"field":"kids","value":true}]}""")))
            assertTrue(runCatching { repo.watchHistoryTransfer(::saveToTestStore) }.isFailure)
            session.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"owner"}""")))
            assertTrue(runCatching { transfer.commit(retired) { true } }.isFailure)
        }
        open(store, transport).use { restored ->
            val repo = NativeCatalogRepository { restored }
            val transfer = repo.watchHistoryTransfer(::saveToTestStore)
            val exported = transfer.prepareExport(WatchHistoryFile.Format.JSON)
            val entries = WatchHistoryFile.read(exported.bytes.inputStream()).entries.associateBy { it.videoId }
            assertEquals(2, entries.size)
            val sink = java.io.ByteArrayOutputStream()
            assertTrue(runCatching { exported.writeTo(sink) { false } }.isFailure)
            assertEquals(0, sink.size())
            exported.writeTo(sink) { true }
            assertArrayEquals(exported.bytes, sink.toByteArray())
            assertEquals(2, entries.getValue("tt0903747:1:2").timesWatched)
            assertEquals(1933L, entries.getValue("tt004").offsetMs)
            assertEquals(0, transfer.prepareImport(input.replace("2020-", "2019-").byteInputStream()).count)
            assertEquals(0, transport.calls)
        }
    }

    @Test fun portableHistoryRejectsCrossKeyTypeConflictsBeforeWritingAnyRows() {
        val header = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n"
        val movie = "movie,tt1,tt1,Film,2020-12-01T02:04:00Z,true,0,90000,1\r\n"
        val series = "series,tt1,tt1:1:1,Show,2020-12-01T02:04:00Z,true,0,40000,1\r\n"
        val unrelated = movie.replace("tt1", "tt5")
        for ((local, conflict) in listOf(movie to series, series to movie)) {
            val store = Store()
            open(store, Transport()).use { session ->
                val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
                transfer.commit(transfer.prepareImport((header + local).byteInputStream())) { true }
                val before = store.value
                val count = store.commits
                val file = header + unrelated + conflict.replace("2020-", "2021-")
                assertThrows(IllegalArgumentException::class.java) { transfer.prepareImport(file.byteInputStream()) }
                assertEquals(count, store.commits)
                assertEquals(before, store.value)
                assertEquals(1, transfer.prepareExport(WatchHistoryFile.Format.JSON).count)
                if (local == series) {
                    val compatible = header + series.replace("tt1:1:1", "tt1:1:2")
                    transfer.commit(transfer.prepareImport(compatible.byteInputStream())) { true }
                    assertEquals(2, transfer.prepareExport(WatchHistoryFile.Format.CSV).count)
                }
            }
        }
    }

    @Test fun portableHistoryChecksUnsavedContextsEvenAfterDismissal() {
        val store = Store()
        open(store, Transport()).use { session ->
            session.dispatch(listOf(JSONObject("""{"type":"merge_watch_document","profileId":"owner",
                "log":{"tt9:1:1":{"resume_ms":120,"resume_at":1500000000,"removed_at":1500000010}},
                "contexts":{"tt9:1:1":{"metaId":"tt9","videoId":"tt9:1:1","type":"series",
                "durationMs":120000,"updatedAt":1500000000}}}""")))
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
            assertEquals(0, transfer.prepareExport(WatchHistoryFile.Format.CSV).count)
            val file = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
                "movie,tt9,tt9,Film,2020-12-01T02:04:00Z,true,0,90000,1\r\n"
            val before = store.commits
            assertThrows(IllegalArgumentException::class.java) { transfer.prepareImport(file.byteInputStream()) }
            assertEquals(before, store.commits)
        }
    }

    @Test fun portableHistoryPreservesLocalArtworkAndKnownDurationWithoutExportingThePoster() {
        open(Store(), Transport()).use { session ->
            val poster = "https://art.invalid/synthetic.png"
            session.dispatch(listOf(JSONObject("""{"type":"merge_watch_document","profileId":"owner",
                "log":{"tt007":{"resume_ms":120,"resume_at":1500000000}},
                "contexts":{"tt007":{"metaId":"tt007","name":"Film","poster":"$poster",
                "type":"movie","durationMs":120000,"updatedAt":1500000000}}}""")))
            val file = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
                "movie,tt007,tt007,tt007,2020-12-01T02:04:00Z,false,1933,0,0\r\n"
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
            transfer.commit(transfer.prepareImport(file.byteInputStream())) { true }
            val context = session.read().state.getJSONObject("libraries").getJSONObject("owner")
                .getJSONObject("watchContexts").getJSONObject("tt007")
            assertEquals(poster, context.optString("poster"))
            assertEquals("Film", context.getString("name"))
            assertEquals(120000L, context.getLong("durationMs"))
            val exported = transfer.prepareExport(WatchHistoryFile.Format.JSON)
            assertFalse(exported.bytes.decodeToString().contains("art.invalid"))
            assertEquals(1933L, WatchHistoryFile.read(exported.bytes.inputStream()).entries.single().offsetMs)
        }
    }

    @Test fun portableHistorySharedExamplesSurviveNativeCommitAndReopen() {
        val directory = listOf(".", "..", "../..").map { java.io.File(it, "tests/fixtures/portable-history") }
            .first { it.isDirectory }
        val expected = java.io.File(directory, "shared-expected.json").inputStream().use {
            WatchHistoryFile.read(it).entries.associateBy { entry -> entry.videoId }
        }
        val store = Store()
        open(store, Transport()).use { session ->
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
            val preview = java.io.File(directory, "shared-valid.csv").inputStream().use { transfer.prepareImport(it) }
            assertEquals(5, preview.count)
            assertEquals(1, preview.skipped)
            transfer.commit(preview) { true }
        }
        open(store, Transport()).use { session ->
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer(::saveToTestStore)
            val result = transfer.prepareExport(WatchHistoryFile.Format.JSON)
            assertEquals(0, result.skipped)
            val restored = WatchHistoryFile.read(result.bytes.inputStream()).entries.associateBy { it.videoId }
            assertEquals(expected.keys, restored.keys)
            expected.forEach { (id, entry) -> assertEquals(id, entry, restored[id]) }
        }
    }

    @Test fun portableHistoryRoundTripsOlderPartialEpisodesOutsideTheContinueWatchingRail() {
        val file = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
            "series,tt20,tt20:1:1,Space,2020-12-01T02:03:04Z,false,1299,1200000,0\r\n" +
            "series,tt20,tt20:1:2,Space,2020-12-01T02:04:04Z,false,2701,1500000,0\r\n"
        val original = WatchHistoryFile.read(file.byteInputStream()).entries.associateBy { it.videoId }
        open(Store(), Transport()).use { session ->
            val repo = NativeCatalogRepository { session }
            val from = repo.watchHistoryTransfer(::saveToTestStore)
            from.commit(from.prepareImport(file.byteInputStream())) { true }
            val playback = session.resolve(JSONObject("""{"kind":"profile_playback","profileId":"owner"}"""))
            assertEquals(1, playback.getJSONArray("continueWatching").length())
            assertEquals(1299L, playback.getJSONObject("resumeById").getJSONObject("tt20:1:1").getLong("offsetMs"))
            val exported = from.prepareExport(WatchHistoryFile.Format.JSON)
            assertEquals(2, exported.count)
            assertEquals(0, exported.skipped)
            assertEquals(original, WatchHistoryFile.read(exported.bytes.inputStream()).entries.associateBy { it.videoId })

            session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            val to = repo.watchHistoryTransfer(::saveToTestStore)
            assertEquals(0, to.prepareExport(WatchHistoryFile.Format.JSON).count)
            val preview = to.prepareImport(exported.bytes.inputStream())
            assertEquals(2, preview.count)
            assertEquals(0, preview.completed)
            to.commit(preview) { true }
            val csv = to.prepareExport(WatchHistoryFile.Format.CSV)
            assertEquals(0, csv.skipped)
            assertEquals(original, WatchHistoryFile.read(csv.bytes.inputStream()).entries.associateBy { it.videoId })
            assertEquals(0, to.prepareImport(file.byteInputStream()).count)
        }
    }

    @Test fun portableHistoryRechecksTheMountAndLocalPlaybackImmediatelyBeforeWrite() {
        val store = Store()
        val input = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
            "movie,tt006,tt006,Film,2020-12-01T02:04:00Z,false,1933,150000,0\r\n"
        open(store, Transport()).use { session ->
            var mounted = true
            val transfer = NativeCatalogRepository { check(mounted); session }.watchHistoryTransfer(::saveToTestStore)
            val preview = transfer.prepareImport(input.byteInputStream())
            val saved = store.commits
            var validations = 0
            assertTrue(runCatching { transfer.commit(preview) { ++validations < 3 } }.isFailure)
            assertEquals(3, validations)
            assertEquals(saved, store.commits)
            mounted = false
            assertTrue(runCatching { transfer.commit(preview) { true } }.isFailure)
            assertTrue(runCatching { transfer.prepareExport(WatchHistoryFile.Format.JSON) }.isFailure)
            mounted = true
            session.dispatch(listOf(JSONObject("""{"type":"report_progress","metaId":"tt006","name":"Film","positionMs":32000,"durationMs":150000}""")))
            val afterPlay = store.commits
            assertTrue(runCatching { transfer.commit(preview) { true } }.isFailure)
            assertEquals(0, transfer.prepareImport(input.byteInputStream()).count)
            assertEquals(afterPlay, store.commits)
            val exported = transfer.prepareExport(WatchHistoryFile.Format.JSON)
            val row = WatchHistoryFile.read(exported.bytes.inputStream()).entries.single()
            assertEquals(32000L, row.offsetMs)
            assertFalse(row.watched)
        }
    }

    @Test fun `saved poster keys follow live typed membership and retire on profile or parental change`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            val repository = NativeCatalogRepository { session }
            val movie = MetaItem("same", MediaType.MOVIE, "Movie")
            val series = MetaItem("same", MediaType.SERIES, "Series")
            val keys = repository.savedPosterUpdates(session, "owner").produceIn(this)
            try {
                suspend fun next() = withTimeout(5000) { keys.receive() }
                assertTrue(next().isEmpty())
                repository.setCatalogWatched(movie, true).getOrThrow()
                repository.addToLibrary(series).getOrThrow()
                assertEquals(setOf("series" to "same"), next())
                assertTrue(repository.savedPosterUpdates(Any(), "owner").first().isEmpty())
                assertTrue(repository.savedPosterUpdates(session, "guest").first().isEmpty())
                repository.removeFromLibrary(series.id).getOrThrow()
                assertTrue(next().isEmpty())
                repository.addToLibrary(movie).getOrThrow()
                assertEquals(setOf("movie" to "same"), next())
                session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                    JSONObject("""{"type":"switch_profile","id":"guest"}""")))
                assertTrue(next().isEmpty())
                repository.addToLibrary(series).getOrThrow()
                assertEquals(setOf("series" to "same"), repository.savedPosterUpdates(session, "guest").first())
                session.dispatch(listOf(JSONObject("""{"type":"patch_profile","id":"guest","edits":[{"field":"kids","value":true}]}""")))
                assertTrue(repository.savedPosterUpdates(session, "guest").first().isEmpty())
                assertEquals(0, transport.calls)
            } finally { keys.cancel() }
        }
    }

    @Test fun `TV series preview preserves a dismissed pause and existing watches with one exact undo`() = runBlocking {
        val store = Store()
        val transport = Transport()
        open(store, transport).use { session ->
            install(session)
            val repository = NativeCatalogRepository { session }
            transport.payload = { metadata("series").apply {
                val videos = getJSONObject("meta").getJSONArray("videos")
                repeat(videos.length()) { videos.getJSONObject(it).put("released", "2021-02-03T00:00:00Z") }
            } }
            session.dispatch(listOf(
                JSONObject("""{"type":"mark_watched","metaId":"series","videoId":"opaque-one"}"""),
                JSONObject("""{"type":"report_progress","metaId":"series","videoId":"opaque-two","name":"Series","positionMs":15000,"durationMs":120000}"""),
                JSONObject("""{"type":"remove_from_continue_watching","metaId":"series"}"""),
            ))
            val detail = repository.meta(MediaType.SERIES, "series").getOrThrow()
            val before = store.commits
            val plan = repository.inspectTvSeries(detail, session, "owner") { true }.getOrThrow()
            assertEquals(listOf("opaque-three"), plan.ids)
            assertTrue(repository.inspectTvSeries(detail, Any(), "owner") { true }.isFailure)
            assertTrue(repository.inspectTvSeries(detail, session, "other") { true }.isFailure)
            assertTrue(repository.applyTvSeries(plan) { false }.isFailure)
            val stale = repository.continueWatchingOwner().copy(revision = -1)
            val card = MetaItem("series", MediaType.SERIES, "Series")
            assertTrue(repository.markLibraryCard(card, true, stale) { true }.isFailure)
            assertTrue(repository.removeLibraryCard(card.id, stale, card.type) { true }.isFailure)
            var validations = 0
            assertTrue(repository.applyTvSeries(plan) { ++validations < 3 }.isFailure)
            assertEquals(3, validations)
            assertEquals(before, store.commits)
            val (_, undo) = repository.applyTvSeries(plan) { true }.getOrThrow()
            assertEquals(before + 1, store.commits)
            assertEquals(setOf("opaque-one", "opaque-three"), watched(session))
            assertTrue(repository.applyTvSeries(plan) { true }.isFailure)
            repository.applyTvSeries(undo) { true }.getOrThrow()
            assertEquals(before + 2, store.commits)
            assertEquals(setOf("opaque-one"), watched(session))
            assertTrue(repository.applyTvSeries(undo) { true }.isFailure)
            val proof = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "owner"))
            assertEquals(15000L, proof.getJSONObject("resumeById").getJSONObject("opaque-two").getLong("offsetMs"))
        }
    }

    @Test fun `TV series cannot claim a standalone completed film with the same video key`() = runBlocking {
        val store = Store()
        val transport = Transport()
        open(store, transport).use { session ->
            install(session)
            val repository = NativeCatalogRepository { session }
            transport.payload = { metadata("series").apply {
                getJSONObject("meta").getJSONArray("videos").getJSONObject(2).put("released", "2021-02-03T00:00:00Z")
            } }
            val detail = repository.meta(MediaType.SERIES, "series").getOrThrow()
            val plan = repository.inspectTvSeries(detail, session, "owner") { true }.getOrThrow()
            assertEquals(listOf("opaque-three"), plan.ids)
            repository.setCatalogWatched(MetaItem("opaque-three", MediaType.MOVIE, "Movie"), true).getOrThrow()
            val playback = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "owner"))
            assertTrue(playback.getJSONObject("watchedTitles").getInt("opaque-three") > 0)
            val saved = store.value
            assertTrue(repository.inspectTvSeries(detail, session, "owner") { true }.isFailure)
            assertTrue(repository.applyTvSeries(plan) { true }.isFailure)
            assertEquals(saved, store.value)
        }
    }

    @Test fun `whole series and season use exact isolated inventory and one durable commit`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session); val repository = NativeCatalogRepository { session }
            transport.delayedId = "navigation"; transport.entered = CountDownLatch(1); transport.release = CountDownLatch(1)
            val navigation = async(Dispatchers.IO) { repository.meta(MediaType.SERIES, "navigation") }
            assertTrue(transport.entered!!.await(10, TimeUnit.SECONDS))
            try {
                val before = store.commits
                repository.setCatalogWatched(MetaItem("series", MediaType.SERIES, "Card"), true).getOrThrow()
                assertEquals(before + 1, store.commits)
                assertEquals(setOf("opaque-one", "opaque-two", "opaque-three"), watched(session))
                val detail = repository.setSeasonWatched(MediaType.SERIES, "series", 1, false).getOrThrow()
                assertEquals(setOf("opaque-three"), detail.watchedVideoIds)
                assertEquals(setOf("opaque-three"), watched(session))
                assertNull(repository.peekMeta(MediaType.SERIES, "series"))
            } finally { transport.release!!.countDown() }
            assertEquals("navigation", navigation.await().getOrThrow().id)
            assertEquals("navigation", repository.peekMeta(MediaType.SERIES, "navigation")!!.id)
        }
        open(store, transport).use { assertEquals(setOf("opaque-three"), watched(it)) }
    }

    @Test fun `foreign video malformed inventory and failed bulk commit never mutate playback`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session); val repository = NativeCatalogRepository { session }; val before = store.value
            assertTrue(repository.setVideoWatched(MediaType.SERIES, "series", "foreign", 1, 2, true).isFailure)
            assertTrue(repository.setVideoWatched(MediaType.SERIES, "series", "opaque-one", 3, 2, true).isFailure)
            assertEquals(before, store.value)
            transport.payload = { metadata("series").also { it.getJSONObject("meta").getJSONArray("videos").put(JSONObject().put("id", "opaque-one").put("season", 9).put("episode", 1)) } }
            assertTrue(repository.setWatched(MediaType.SERIES, "series", true).isFailure)
            assertEquals(before, store.value)
            transport.payload = { metadata("series") }; val owner = session.read().owner; store.fail = true
            assertTrue(repository.setWatched(MediaType.SERIES, "series", true).isFailure)
            assertEquals(before, store.value)
            assertTrue(session.requiresRecovery()); assertFalse(session.accepts(owner))
            assertTrue(runCatching { watched(session) }.isFailure)
            store.fail = false
            assertTrue(repository.setVideoWatched(MediaType.SERIES, "series", "opaque-two", 1, 8, true).isFailure)
            assertEquals(before, store.value)
        }
        // Restoring storage alone cannot revive uncertain ownership; recover from the same disk state.
        open(store, transport).use { session ->
            assertTrue(watched(session).isEmpty())
            val repository = NativeCatalogRepository { session }
            repository.setVideoWatched(MediaType.SERIES, "series", "opaque-two", 1, 8, true).getOrThrow()
            assertEquals(setOf("opaque-two"), watched(session))
        }
    }

    @Test fun `profile switch during inventory lookup cannot mark either profile`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session); session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}""")))
            val repository = NativeCatalogRepository { session }
            transport.delayedId = "series"; transport.entered = CountDownLatch(1); transport.release = CountDownLatch(1)
            val pending = async(Dispatchers.IO) { repository.setWatched(MediaType.SERIES, "series", true) }
            assertTrue(transport.entered!!.await(10, TimeUnit.SECONDS))
            session.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            val before = store.value; transport.release!!.countDown()
            assertTrue(pending.await().isFailure); assertEquals(before, store.value); assertTrue(watched(session).isEmpty())
        }
    }

    @Test fun `action acknowledgments without a matching watched projection cannot commit`() = runBlocking {
        val store = Store(); val transport = Transport(); val native = bindings()
        var hideReceipt = false
        val intercepted = object : VortxRuntimeBindings by native {
            override fun resolve(handle: Long, request: String): String? {
                val value = native.resolve(handle, request)
                return if (hideReceipt && JSONObject(request).getString("kind") == "profile_playback") JSONObject(requireNotNull(value))
                    .put("watchedVideoIdsByTitle", JSONObject()).toString() else value
            }
        }
        open(store, transport, intercepted).use { session ->
            install(session); val before = store.value; val commits = store.commits
            hideReceipt = true
            assertTrue(NativeCatalogRepository { session }.setWatched(MediaType.SERIES, "series", true).isFailure)
            assertEquals(before, store.value); assertEquals(commits, store.commits)
            hideReceipt = false; assertTrue(watched(session).isEmpty())
        }
    }

    @Test fun `validated addon replacement keeps order disabled intent and unchanged peers atomically`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session, "https://first.invalid/manifest.json"); install(session); install(session, "https://last.invalid/manifest.json")
            val repository = NativeCatalogRepository { session }
            repository.applyAddonOrder(listOf("https://first.invalid/manifest.json", "https://old.invalid/manifest.json", "https://last.invalid/manifest.json")).getOrThrow()
            repository.setAddonDisabled("https://old.invalid/manifest.json", true).getOrThrow()
            val old = repository.installedAddons().getOrThrow().single { it.transportUrl.contains("old.invalid") }
            val before = store.commits
            repository.changeAddonUrl(old, "https://new.invalid/Config%2Fsecret").getOrThrow()
            assertEquals(before + 1, store.commits)
            val installed = repository.installedAddons().getOrThrow()
            assertEquals(listOf("https://first.invalid/manifest.json", "https://new.invalid/Config%2Fsecret/manifest.json", "https://last.invalid/manifest.json"), installed.map { it.transportUrl })
            assertTrue(installed[1].isDisabled); assertEquals("Replacement", installed[1].name)
            assertFalse(installed[1].isOfficial); assertFalse(installed[1].isProtected)
            repository.changeAddonUrl(installed[1], installed[1].transportUrl).getOrThrow()
            assertEquals(installed.map { it.transportUrl }, repository.installedAddons().getOrThrow().map { it.transportUrl })
            assertEquals(installed.map { it.isDisabled }, repository.installedAddons().getOrThrow().map { it.isDisabled })
        }
        open(store, transport).use { session -> assertTrue(NativeCatalogRepository { session }.installedAddons().getOrThrow()[1].isDisabled) }
    }

    @Test fun `direct removal honours the exact reviewed installation and keeps configured peers`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            val repository = NativeCatalogRepository { session }
            val first = "https://same.invalid/Case/manifest.json"
            val second = "https://same.invalid/case/manifest.json"
            install(session, first)
            install(session, second)
            val row = repository.installedAddons().getOrThrow().single { it.transportUrl == first }
            val previous = JSONObject(row.rawDescriptorJson).apply {
                getJSONObject("manifest").put("futureField", "other")
            }
            val before = store.value
            assertTrue(repository.removeAddon(row.copy(rawDescriptorJson = previous.toString())).isFailure)
            assertTrue(repository.removeAddon(row.copy(rawDescriptorJson = "bad")).isFailure)
            assertTrue(repository.removeAddon(row.copy(isProtected = true)).isFailure)
            assertEquals(before, store.value)
            repository.removeAddon(row).getOrThrow()
            val committed = store.value
            assertTrue(repository.removeAddon(row).isFailure)
            assertEquals(committed, store.value)
            assertEquals(second, repository.installedAddons().getOrThrow().single().transportUrl)
            assertEquals(0, transport.calls)
        }
    }

    @Test fun `invalid failed protected and stale addon replacements preserve original state`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session); val repository = NativeCatalogRepository { session }
            val old = repository.installedAddons().getOrThrow().single(); val before = store.value
            transport.payload = { JSONObject().put("name", "Invalid") }
            assertTrue(repository.changeAddonUrl(old, "https://new.invalid").isFailure); assertEquals(before, store.value)
            transport.payload = { manifest("Replacement") }; val owner = session.read().owner; store.fail = true
            assertTrue(repository.changeAddonUrl(old, "https://new.invalid").isFailure); assertEquals(before, store.value)
            assertTrue(session.requiresRecovery()); assertFalse(session.accepts(owner))
            store.fail = false
            assertTrue(runCatching { install(session, "https://protected.invalid/manifest.json", true) }.isFailure)
            assertEquals(before, store.value)
        }
        open(store, transport).use { session ->
            val repository = NativeCatalogRepository { session }
            val old = repository.installedAddons().getOrThrow().single()
            assertEquals("https://old.invalid/manifest.json", old.transportUrl)
            install(session, "https://protected.invalid/manifest.json", true)
            val protected = repository.installedAddons().getOrThrow().single { it.isProtected }; val protectedState = store.value; val calls = transport.calls
            assertTrue(repository.changeAddonUrl(protected, "https://new.invalid").isFailure)
            assertEquals(calls, transport.calls); assertEquals(protectedState, store.value)
            transport.delayedId = ""; transport.entered = CountDownLatch(1); transport.release = CountDownLatch(1)
            val pending = async(Dispatchers.IO) { repository.changeAddonUrl(old, "https://new.invalid") }
            assertTrue(transport.entered!!.await(10, TimeUnit.SECONDS))
            repository.removeAddon(old).getOrThrow(); val removedState = store.value
            transport.release!!.countDown()
            assertTrue(pending.await().isFailure); assertEquals(removedState, store.value)
            assertTrue(repository.installedAddons().getOrThrow().none { it.transportUrl.contains("new.invalid") })
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `queued visibility action rejects switched and ABA profile before any mutation`() = runBlocking {
        for (returnToOriginal in listOf(false, true)) {
            val store = Store(); val transport = Transport()
            open(store, transport).use { session ->
                install(session)
                session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}""")))
                val scheduler = TestCoroutineScheduler()
                val repository = NativeCatalogRepository(addonVisibilityDispatcher = StandardTestDispatcher(scheduler)) { session }
                val original = repository.addonManagementSnapshot().getOrThrow()
                val row = original.addons.single()
                // UNDISPATCHED reaches the actual repository's dispatcher hop, then leaves the native
                // action queued. A fake repository cannot prove the original-owner check below.
                val pending = async(start = CoroutineStart.UNDISPATCHED) { repository.setAddonVisibility(original, row, true) }
                assertFalse(pending.isCompleted)
                session.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"guest"}""")))
                if (returnToOriginal) session.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"owner"}""")))
                val before = store.value; val commits = store.commits
                scheduler.runCurrent()
                assertTrue(pending.await().isFailure)
                assertEquals(before, store.value); assertEquals(commits, store.commits)
                assertFalse(original.publishIfCurrent { fail("Old profile publication accepted") })
                val profiles = session.read().state.getJSONObject("roster").getJSONObject("profiles")
                for (id in listOf("owner", "guest")) assertEquals(0, profiles.getJSONObject(id).getJSONObject("settings").getJSONArray("disabledAddons").length())
            }
        }
    }

    @Test fun `reorder needs the displayed revision and a complete permutation of installed rows`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session, "https://first.invalid/manifest.json"); install(session)
            val repository = NativeCatalogRepository { session }
            val original = repository.addonManagementSnapshot().getOrThrow()
            val urls = original.addons.map { it.transportUrl }
            val before = store.commits
            assertTrue(repository.reorderInstalledAddons(original, urls.drop(1)).isFailure)
            assertTrue(repository.reorderInstalledAddons(original, List(urls.size) { urls.first() }).isFailure)
            assertTrue(repository.reorderInstalledAddons(original, urls.dropLast(1) + "https://other.invalid").isFailure)
            assertTrue(NativeCatalogRepository { session }.reorderInstalledAddons(original, urls.reversed()).isFailure)
            assertEquals(before, store.commits)
            repository.reorderInstalledAddons(original, urls.reversed()).getOrThrow()
            assertEquals(urls.reversed(), repository.addonManagementSnapshot().getOrThrow().addons.map { it.transportUrl })
            assertTrue(repository.reorderInstalledAddons(original, urls).isFailure)
            repository.reorderInstalledAddons(repository.addonManagementSnapshot().getOrThrow(), urls).getOrThrow()
            session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            val shared = repository.addonManagementSnapshot().getOrThrow()
            assertEquals(urls, shared.addons.map { it.transportUrl })
            repository.reorderInstalledAddons(shared, urls.reversed()).getOrThrow()
            val next = repository.addonManagementSnapshot().getOrThrow()
            assertEquals(urls.reversed(), next.addons.map { it.transportUrl })
            repository.reorderInstalledAddons(next, urls).getOrThrow()
            assertEquals(urls, repository.addonManagementSnapshot().getOrThrow().addons.map { it.transportUrl })
            session.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"owner"}""")))
            val current = repository.addonManagementSnapshot().getOrThrow()
            install(session, "https://new.invalid/manifest.json")
            val after = store.commits
            assertTrue(repository.reorderInstalledAddons(current, urls).isFailure)
            assertEquals(after, store.commits)
            assertEquals(urls.size + 1, repository.addonManagementSnapshot().getOrThrow().addons.size)
        }
    }

    @Test fun `visibility acknowledges full installed list and retained row can turn back on`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session, "https://first.invalid/manifest.json"); install(session); install(session, "https://last.invalid/manifest.json")
            val repository = NativeCatalogRepository { session }
            val original = repository.addonManagementSnapshot().getOrThrow()
            val row = original.addons.single { it.transportUrl.contains("old.invalid") }
            val commits = store.commits
            val hidden = repository.setAddonVisibility(original, row, true).getOrThrow()
            assertEquals(commits + 1, store.commits)
            assertEquals(original.addons.map { it.transportUrl }, hidden.addons.map { it.transportUrl })
            assertEquals(original.addons.map { it.rawDescriptorJson }, hidden.addons.map { it.rawDescriptorJson })
            assertTrue(hidden.addons.single { it.transportUrl == row.transportUrl }.isDisabled)
            assertEquals(original.addons.filterNot { it.transportUrl == row.transportUrl }, hidden.addons.filterNot { it.transportUrl == row.transportUrl })
            assertFalse(original.publishIfCurrent { fail("Pre-mutation list accepted") })
            assertTrue(hidden.publishIfCurrent {})
            // Empty ready metadata cannot win meta().first() and cancel unobserved peers. Wait for
            // terminal failure so every eligible real provider leg is recorded, including batches >2.
            transport.payload = { JSONObject().put("meta", JSONObject.NULL) }
            assertTrue(repository.meta(MediaType.SERIES, "visibility-disabled").isFailure)
            assertEquals(original.addons.filterNot { it.transportUrl == row.transportUrl }.map { it.transportUrl }.toSet(), transport.addonUrlsFor("visibility-disabled"))
            val before = store.value
            assertTrue(repository.setAddonVisibility(original, row, false).isFailure)
            assertEquals(before, store.value)
            val restored = repository.setAddonVisibility(hidden, hidden.addons.single { it.transportUrl == row.transportUrl }, false).getOrThrow()
            assertEquals(original.addons, restored.addons)
            assertTrue(restored.publishIfCurrent {})
            assertTrue(repository.meta(MediaType.SERIES, "visibility-restored").isFailure)
            assertEquals(original.addons.map { it.transportUrl }.toSet(), transport.addonUrlsFor("visibility-restored"))
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `queued visibility cannot use a replaced same-scope session or a copied stale row`() = runBlocking {
        val firstStore = Store(); val firstTransport = Transport()
        open(firstStore, firstTransport).use { originalSession ->
            install(originalSession)
            val secondStore = Store().also { it.value = firstStore.value }; val secondTransport = Transport()
            open(secondStore, secondTransport).use { replacement ->
                var mounted = originalSession
                val scheduler = TestCoroutineScheduler()
                val repository = NativeCatalogRepository(addonVisibilityDispatcher = StandardTestDispatcher(scheduler)) { mounted }
                val snapshot = repository.addonManagementSnapshot().getOrThrow(); val row = snapshot.addons.single()
                val pending = async(start = CoroutineStart.UNDISPATCHED) { repository.setAddonVisibility(snapshot, row, true) }
                mounted = replacement
                val beforeFirst = firstStore.value; val beforeSecond = secondStore.value
                scheduler.runCurrent()
                assertTrue(pending.await().isFailure)
                assertEquals(beforeFirst, firstStore.value); assertEquals(beforeSecond, secondStore.value)
                assertFalse(snapshot.publishIfCurrent { fail("Replaced Session publication accepted") })
                val fresh = repository.addonManagementSnapshot().getOrThrow()
                val invalid = async(start = CoroutineStart.UNDISPATCHED) {
                    repository.setAddonVisibility(fresh, fresh.addons.single().copy(rawDescriptorJson = "{}"), true)
                }
                scheduler.runCurrent()
                assertTrue(invalid.await().isFailure)
                assertEquals(beforeSecond, secondStore.value)
            }
        }
    }

    @Test fun `mount retirement after provider lookup but before admission never writes either checkpoint`() = runBlocking {
        val originalStore = Store(); val originalTransport = Transport()
        open(originalStore, originalTransport).use { original ->
            install(original)
            val replacementStore = Store().also { it.value = originalStore.value }
            open(replacementStore, Transport()).use { replacement ->
                val mountLock = Any()
                var mounted = original
                var retireAfterLookup = false
                var initialLookupPassed = false
                var retiredAdmissionRejected = false
                val repository = NativeCatalogRepository(captureAddonPublication = { captured, stamp ->
                    { action -> synchronized(mountLock) {
                        if (mounted === captured && captured.updates.value == stamp) { action(); true }
                        else { retiredAdmissionRejected = true; false }
                    } }
                }) {
                    synchronized(mountLock) {
                        val result = mounted
                        if (retireAfterLookup) {
                            retireAfterLookup = false; initialLookupPassed = true; mounted = replacement
                        }
                        result
                    }
                }
                val snapshot = repository.addonManagementSnapshot().getOrThrow(); val row = snapshot.addons.single()
                val first = originalStore.value; val second = replacementStore.value
                val commits = originalStore.commits to replacementStore.commits
                retireAfterLookup = true
                assertTrue(repository.setAddonVisibility(snapshot, row, true).isFailure)
                assertTrue(initialLookupPassed); assertTrue(retiredAdmissionRejected)
                assertEquals(first, originalStore.value); assertEquals(second, replacementStore.value)
                assertEquals(commits, originalStore.commits to replacementStore.commits)
            }
        }
    }

    @Test fun `successful native checkpoint cannot mirror through a replacement same-scope mount`() = runBlocking {
        val originalStore = Store()
        var mounted: VortxNativeSession? = null
        var switchAfterCommit: VortxNativeSession? = null
        open(originalStore, Transport(), onMutation = { switchAfterCommit?.let { mounted = it } }).use { original ->
            val replacementStore = Store().also { it.value = originalStore.value }
            open(replacementStore, Transport()).use { replacement ->
                mounted = original
                val baseline = originalStore.commits
                val replacementBaseline = replacementStore.commits to replacementStore.value
                var captures = 0
                val repository = NativeCatalogRepository(captureLibraryMirrorOrigin = { captured, owner ->
                    assertSame(original, captured)
                    assertSame(original, mounted)
                    assertEquals(baseline, originalStore.commits)
                    captures++
                    NativeLibraryMirrorOrigin(captured, owner, fixtureMirrorAccount, { it() },
                        { action -> mounted === captured && action() })
                }, mirrorLibrary = { _, _, _, _ -> fail("The retired mount handed off a provider mirror") }) {
                    checkNotNull(mounted)
                }
                switchAfterCommit = replacement
                repository.saveToLibrary(MetaItem("tt0000004", MediaType.MOVIE, "Original save")).getOrThrow()
                assertEquals(1, captures)
                assertEquals(baseline + 1, originalStore.commits)
                assertTrue(checkNotNull(originalStore.value).contains("tt0000004"))
                assertSame(replacement, mounted)
                assertEquals(replacementBaseline, replacementStore.commits to replacementStore.value)
            }
        }
    }

    @Test fun `optional mirror exceptions preserve durable save and removal success`() = runBlocking {
        val store = Store()
        open(store, Transport()).use { session ->
            val baseline = store.commits
            var handoffs = 0
            val repository = NativeCatalogRepository(captureLibraryMirrorOrigin = { original, owner ->
                NativeLibraryMirrorOrigin(original, owner, fixtureMirrorAccount, { it() }, { it() })
            }, mirrorLibrary = { _, added, _, _ ->
                handoffs++
                assertEquals(baseline + handoffs, store.commits)
                if (added) error("Synthetic optional scheduler failure")
                throw CancellationException("Synthetic optional child cancellation")
            }) { session }
            repository.saveToLibrary(MetaItem("tt0000005", MediaType.MOVIE, "Saved")).getOrThrow()
            assertTrue(checkNotNull(store.value).contains("tt0000005"))
            repository.removeFromLibrary("tt0000005").getOrThrow()
            assertEquals(2, handoffs)
            assertEquals(baseline + 2, store.commits)
            assertTrue(repository.libraryPortableItems("fixture").getOrThrow().isEmpty())
        }
    }

    @Test fun `actual caller cancellation after checkpoint remains cancellation`() = runBlocking {
        for (duringAdmission in listOf(false, true)) {
            val store = Store()
            open(store, Transport()).use { session ->
                val baseline = store.commits
                var cancelCaller: () -> Unit = { error("Fixture caller was not installed") }
                var handoffs = 0
                val repository = NativeCatalogRepository(captureLibraryMirrorOrigin = { original, owner ->
                    NativeLibraryMirrorOrigin(original, owner, fixtureMirrorAccount, { it() }, { action ->
                        if (duringAdmission) cancelCaller()
                        action()
                    })
                }, mirrorLibrary = { _, _, _, _ ->
                    handoffs++
                    assertEquals(baseline + 1, store.commits)
                    cancelCaller()
                    throw CancellationException("Synthetic optional failure during caller cancellation")
                }) { session }
                var returned = false
                val caller = async(Dispatchers.IO, start = CoroutineStart.LAZY) {
                    repository.saveToLibrary(MetaItem("tt0000006", MediaType.MOVIE, "Committed before cancellation"))
                    returned = true
                }
                cancelCaller = { caller.cancel(CancellationException("Synthetic original caller cancellation")) }
                assertTrue(runCatching { caller.await() }.exceptionOrNull() is CancellationException)
                assertFalse(returned)
                assertEquals(if (duringAdmission) 0 else 1, handoffs)
                assertEquals(baseline + 1, store.commits)
                assertTrue(checkNotNull(store.value).contains("tt0000006"))
            }
        }
    }

    @Test fun `fresh provider refusal at actual interceptor opens no socket`() = runBlocking {
        open(Store(), Transport()).use { ProviderMirrorTransportJniFixture.refusedAtInterceptor(it) }
    }

    @Test fun `claimed provider call cancels on original manager or credential retirement`() = runBlocking {
        open(Store(), Transport()).use { ProviderMirrorTransportJniFixture.cancelsAfterStart(it) }
    }

    @Test fun `fresh provider redirects and retry-after stay on one prepared call`() = runBlocking {
        open(Store(), Transport()).use { ProviderMirrorTransportJniFixture.onePreparedCall(it) }
    }

    @Test fun `canceled provider callback holds the writer until actual drain`() = runBlocking {
        open(Store(), Transport()).use { ProviderMirrorTransportJniFixture.holdsWriterThroughCallback() }
    }

    @Test fun `deliberate saves and removals mirror to watchlists after the commit while plain adds never do`() = runBlocking {
        val store = Store(); val transport = Transport()
        open(store, transport).use { session ->
            install(session)
            val mirrored = mutableListOf<String>()
            val repository = NativeCatalogRepository(captureLibraryMirrorOrigin = { original, owner ->
                assertSame(session, original)
                NativeLibraryMirrorOrigin(original, owner, fixtureMirrorAccount, { it() }, { it() })
            }, mirrorLibrary = { _, added, type, id ->
                mirrored += "${if (added) "add" else "remove"}:${type.id}:$id"
            }) { session }
            repository.addToLibrary(MetaItem("tt0000001", MediaType.MOVIE, "Auto-added")).getOrThrow()
            assertEquals(emptyList<String>(), mirrored)
            repository.saveToLibrary(MetaItem("tt0000002", MediaType.MOVIE, "Saved from a menu")).getOrThrow()
            assertEquals(listOf("add:movie:tt0000002"), mirrored)
            repository.removeFromLibrary("tt0000002").getOrThrow()
            assertEquals(listOf("add:movie:tt0000002", "remove:movie:tt0000002"), mirrored)
            val committed = store.commits
            store.fail = true
            assertTrue(repository.saveToLibrary(MetaItem("tt0000003", MediaType.MOVIE, "Rejected")).isFailure)
            assertEquals(committed, store.commits)
            assertEquals(2, mirrored.size)
        }
    }
}
