package com.vortx.android.engine

import com.vortx.android.data.DurableWatchReclaimCoordinator
import com.vortx.android.data.DurableWatchedPlaybackReceipt
import com.vortx.android.data.PlayerResourceReleaseGate
import com.vortx.android.downloads.WatchedDownloadReclaimRequest
import com.vortx.android.downloads.DownloadAutoDeleteWatchedAdmission
import com.vortx.android.mediaserver.JellyfinProvider
import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHit
import com.vortx.android.mediaserver.MediaServerHttp
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.player.JellyfinProgressChoice
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.viewmodel.PlayerSwitchChoice
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.collect
import okhttp3.ResponseBody.Companion.toResponseBody
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

/** Counts cleanup callbacks only: never constructs a player or deletes a download. */
class NativeDurableWatchReceiptJniTest {
    private val scope = VortxAccountScope("account.receipt-fixture", "owner")
    private class Store : VortxCheckpointStore {
        var value: String? = null
        var failWrite = false
        var reads = 0
        var failReadAt = Int.MAX_VALUE
        override fun read(scope: VortxAccountScope): String? { reads++; check(reads < failReadAt); return value }
        override fun commit(scope: VortxAccountScope, snapshot: String) { check(!failWrite); value = snapshot }
    }
    private fun bindings(): VortxRuntimeBindings {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue("Reviewed JNI required", System.getenv("VORTX_JNI_SYNC") == "1" && !path.isNullOrBlank())
        System.load(requireNotNull(path))
        return object : VortxRuntimeBindings {
            override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
            override fun hydrate(snapshot: String) = VortxCore.nativeInitFromStateJson(snapshot)
            override fun dispatch(handle: Long, action: String) = VortxCore.nativeDispatchJson(handle, action)
            override fun resolve(handle: Long, request: String) = VortxCore.nativeResolveJson(handle, request)
            override fun state(handle: Long) = VortxCore.nativeGetStateJson(handle)
            override fun delta(handle: Long) = VortxCore.nativeGetStateDeltaJson(handle)
            override fun free(handle: Long) = VortxCore.nativeEngineFree(handle)
        }
    }
    private fun noNetwork() = object : VortxResourceTransport {
            override fun makeCancellation(): VortxResourceCancellation = error("No resources allowed")
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("No network allowed")
    }
    private fun open(store: VortxCheckpointStore) = VortxNativeSession.open(scope, "Owner", bindings(), store, noNetwork(), true)

    @Test fun movieChoiceAndExplicitFileRetireOnNativeMountReplacement() = runBlocking {
        open(Store()).use { first -> open(Store()).use { replacement ->
            var mounted = first
            val owner = NativePlaybackLifetime({ mounted }, first, first.read().owner)
            val hash = "a".repeat(40)
            val movie = StreamSource("movie", "test", "Movie", infoHash = hash, isTorrent = true)
            val chooser = MovieFileChooser()
            fun files(firstName: String) =
                """{"infoHash":"$hash","files":[{"name":"$firstName","length":10},{"name":"Movie.mkv","length":200}]}""".toByteArray()
            assertNull(nativeTorrentFallbackFileIndex(movie.fileIdx, false))
            val verified = resolveMovieFile(movie, hash, chooser, owner::retained, owner) { files("Sample.mkv") }
            assertEquals(1, nativeTorrentFallbackFileIndex(movie.fileIdx, false, verified))
            assertEquals(0, nativeTorrentFallbackFileIndex(0, false, verified))
            val server = ChosenStreamingServer("https://media.example.test")
            var requests = 0
            suspend fun explicit() = resolveSelectedStreamingServerTorrent(server, hash, 0, "Movie",
                owner, owner::retained) { _, _, index ->
                requests++
                assertEquals(0, index)
                StreamingServerPreparedFile("Movie.mkv")
            }
            val file = explicit()
            val route = requireNotNull(file.streamingServerRoute)
            assertTrue(route.permits(file.url))
            assertFalse(route.permits(file.url.dropLast(1) + "1"))
            val pending = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                resolveMovieFile(movie, hash, chooser, owner::retained, owner) { files("Other.mkv") }
            }
            val question = requireNotNull(chooser.shown.value)
            mounted = replacement
            chooser.answer(question, question.files.last())
            pending.join()
            assertTrue(pending.isCancelled)
            assertNull(chooser.shown.value)
            assertFalse(route.permits(file.url))
            assertTrue(runCatching { explicit() }.exceptionOrNull() is kotlinx.coroutines.CancellationException)
            assertEquals(1, requests)
        } }
    }

    private fun repository(session: () -> VortxNativeSession) = NativeCatalogRepository(
        captureReclaimAdmission = { _, _ -> { action -> action() } }, sessionProvider = session)
    private fun context(video: String = "movie", series: Boolean = false) = PlaybackContext(
        PlaybackContext.Owner("owner", true), if (series) "series" else video, video, if (series) "series" else "movie",
        if (series) 1 else null, if (series) 2 else null, "Local fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
    /** Real resolution and native persistence with a single synthetic file, never a live request. */
    private class CheckedFile(val episode: Episode?) {
        val duration = 7200000L
        private val title = "tt123456"
        private val item = "3".repeat(32)
        private val series = "4".repeat(32)
        val user = "1".repeat(32)
        private val config = MediaServerConfig(MediaServerKind.JELLYFIN, "https://server.invalid", "fixture", user,
            java.util.UUID.randomUUID(), "Server", emptyList())
        var reads = 0
        var played = true
        var current = true
        var responseUser = user
        var automatic = false
        var permission = true
        var writeStatus = 200
        val edits = mutableListOf<String>()
        var onItems = {}
        lateinit var context: PlaybackContext
        private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("No DNS for fixture")
        }).addInterceptor { chain ->
            val request = chain.request()
            if (automatic && request.url.encodedPath != "/Items") {
                fun reply(status: Int, body: String) = okhttp3.Response.Builder().request(request)
                    .protocol(okhttp3.Protocol.HTTP_1_1).code(status).message("fixture").body(body.toResponseBody()).build()
                assertNotNull(request.header("Authorization"))
                assertFalse(request.url.toString().contains(config.apiKey))
                if (request.url.encodedPath == "/Users/Me") {
                    assertEquals("GET", request.method)
                    return@addInterceptor reply(200, JSONObject().put("Id", responseUser).put("Policy",
                        JSONObject().put("IsDisabled", false).put("EnableAllDevices", true)
                            .put("EnableMediaPlayback", permission)).toString())
                }
                assertEquals("/UserPlayedItems/$item", request.url.encodedPath)
                assertEquals(user, request.url.queryParameter("UserId"))
                assertTrue(request.method in setOf("POST", "DELETE"))
                edits += request.method
                if (writeStatus == 200) played = request.method == "POST"
                return@addInterceptor reply(writeStatus, "{}")
            }
            onItems()
            assertEquals("GET", request.method)
            assertNull(request.body)
            assertEquals("/Items", request.url.encodedPath)
            assertEquals(user, request.url.queryParameter("UserId"))
            assertEquals(item, request.url.queryParameter("Ids"))
            reads++
            val data = JSONObject().put("Played", played).put("ItemId", item).put("UserId", responseUser)
                .put("PlaybackPositionTicks", 0)
            val source = JSONObject().put("Id", item).put("Size", 5000000).put("RunTimeTicks", duration * 10000)
            val row = JSONObject().put("Id", item).put("Type", if (episode == null) "Movie" else "Episode")
                .put("PlayAccess", "Full").put("Etag", "v1").put("UserData", data)
                .put("MediaSources", JSONArray().put(source))
            if (episode == null) row.put("ProviderIds", JSONObject().put("Imdb", title))
            else row.put("SeriesId", series).put("ParentIndexNumber", 1).put("IndexNumber", 2)
            val body = JSONObject().put("TotalRecordCount", 1).put("Items", JSONArray().put(row))
            okhttp3.Response.Builder().request(request).protocol(okhttp3.Protocol.HTTP_1_1)
                .code(200).message("fixture").body(body.toString().toResponseBody()).build()
        }.build()

        suspend fun play(repo: NativeCatalogRepository): MediaServerPlayback {
            val file = MediaServerHit(config.kind, item, "Film", if (episode == null) "movie" else "episode",
                null, 1080, requireNotNull(JellyfinProvider(config).streamUrl(item, item, null)), config.id,
                config.displayName, 5000000L, null, mediaSourceId = item, editionId = item, partId = item,
                mediaSourceCount = 1, durationMs = duration, itemVersion = "v1", progressTitle = title,
                progressSeries = episode?.let { series }, progressSeason = episode?.season, progressEpisode = episode?.episode)
            val selection = MediaServerSelection(config, file, { current }, { error("No playback refusal") }, calls)
            val detail = MetaDetail(title, if (episode == null) MediaType.MOVIE else MediaType.SERIES,
                "Film", videos = listOfNotNull(episode))
            var rows = emptyList<StreamSource>()
            repo.mediaServerStreams(detail, episode?.id) { _, _, _, _, _ -> listOf(selection) }
                .collect { rows = it.groups.flatMap { group -> group.streams } }
            val playable = repo.resolveExplicitPick(rows.single { it.isMediaServer }, episode).getOrThrow()
            context = requireNotNull(playable.playbackContext)
            return playable.playbackLease as MediaServerPlayback
        }
    }

    @Test fun linkedWatchSyncRequiresPermissionAndAnExactLivePlaybackAndReadsBackBothDirections() = runBlocking {
        for (episode in listOf(null, Episode("tt123456:1:2", "Two", 1, 2))) {
            val store = Store()
            open(store).use { session ->
                val repo = NativeCatalogRepository(editionResume = EditionFixture().gate { false }) { session }
                for (wrongAccount in listOf(false, true)) {
                    val denied = CheckedFile(episode).apply {
                        automatic = true
                        permission = wrongAccount
                        if (wrongAccount) responseUser = "2".repeat(32)
                    }
                    denied.play(repo).use { refused ->
                        repo.beginPlaybackSession(denied.context, repo.continueWatchingOwner()).getOrThrow()
                        assertNull(repo.syncJellyfinWatch(refused, denied.context, denied.duration, null) { true })
                        assertNull(refused.watchServerId)
                        assertEquals(0, denied.reads)
                    }
                }
                val server = CheckedFile(episode).apply { automatic = true }
                server.play(repo).use { lease ->
                    val context = server.context
                    val token = repo.beginPlaybackSession(context, repo.continueWatchingOwner()).getOrThrow()
                    var enabled = false
                    suspend fun sync(previous: Boolean?) = repo.syncJellyfinWatch(lease, context, server.duration, previous) { enabled }
                    suspend fun local() = checkNotNull(repo.reviewJellyfinWatch(lease, context, server.duration) { true }).watched
                    assertNull(sync(null))
                    assertEquals(0, server.reads)
                    enabled = true
                    server.onItems = { enabled = false }
                    assertNull(sync(null))
                    assertFalse(local())
                    server.onItems = {}
                    enabled = true
                    assertEquals(true, sync(null))
                    assertTrue(local())
                    assertEquals(true, sync(true))
                    assertTrue(server.edits.isEmpty())
                    server.played = false
                    assertEquals(false, sync(true))
                    assertFalse(local())
                    repo.reportProgress(token, server.duration * 98 / 100, server.duration).getOrThrow()
                    assertTrue(local())
                    assertEquals(true, sync(false))
                    assertTrue(server.played)
                    assertEquals(true, sync(true))
                    assertEquals(listOf("POST"), server.edits)
                    server.played = false
                    server.writeStatus = 403
                    assertNull(sync(false))
                    assertFalse(server.played)
                    assertNull(lease.watchServerId)
                    server.writeStatus = 200
                    assertNull(sync(false))
                    assertEquals(listOf("POST", "POST"), server.edits)
                    server.current = false
                    assertNull(sync(true))
                }
            }
        }
    }

    @Test fun onlyConfirmedFreshJellyfinImportsChangeHistoryAndNeverIssueReclaim() = runBlocking {
        for (episode in listOf(null, Episode("tt123456:1:2", "Two", 1, 2))) {
            val store = Store()
            open(store).use { session ->
                val repo = NativeCatalogRepository(editionResume = EditionFixture().gate { false }) { session }
                val server = CheckedFile(episode)
                server.play(repo).use { lease ->
                    val context = server.context
                    val token = repo.beginPlaybackSession(context, repo.continueWatchingOwner()).getOrThrow()
                    repo.reportProgress(token, 600000, server.duration).getOrThrow()
                    val state = PlayerState(positionMs = 600000, durationMs = server.duration,
                        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
                    val menu = JellyfinProgressChoice(lease, { state }, { { true } }, { error("No seek") }, context, repo)
                    suspend fun read() = coroutineScope {
                        menu.dismiss()
                        assertTrue(menu.check(this))
                    }
                    suspend fun confirm() = coroutineScope {
                        val preview = checkNotNull(menu.preview())
                        menu.reviewImport(preview)
                        repeat(2) { menu.confirmImport(this, preview) }
                    }
                    val prior = checkNotNull(store.value)
                    read()
                    val offer = checkNotNull(menu.preview())
                    assertTrue(offer.exactTitle)
                    val local = checkNotNull(menu.localReview(offer))
                    assertEquals(600000L, local.positionMs)
                    assertFalse(local.watched)
                    menu.confirmImport(this, offer)
                    assertEquals(JellyfinProgressChoice.Import.OFFER, menu.importState)
                    assertEquals(1, server.reads)
                    assertEquals(prior, store.value)
                    server.played = false
                    confirm()
                    assertEquals(JellyfinProgressChoice.Import.UNCONFIRMED, menu.importState)
                    assertEquals(2, server.reads)
                    assertEquals(prior, store.value)
                    server.played = true
                    read()
                    server.responseUser = "2".repeat(32)
                    confirm()
                    assertEquals(JellyfinProgressChoice.Import.UNCONFIRMED, menu.importState)
                    assertEquals(prior, store.value)
                    server.responseUser = server.user
                    read()
                    repo.reportProgress(token, 655000, server.duration).getOrThrow()
                    val changed = checkNotNull(store.value)
                    confirm()
                    assertEquals(JellyfinProgressChoice.Import.UNCONFIRMED, menu.importState)
                    assertEquals(changed, store.value)
                    read()
                    val calls = server.reads
                    confirm()
                    assertEquals(calls + 1, server.reads)
                    assertEquals(JellyfinProgressChoice.Import.SAVED, menu.importState)
                    val committed = checkNotNull(store.value)
                    assertNotEquals(changed, committed)
                    val after = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "owner"))
                    assertEquals(1, after.getJSONArray("history").length())
                    val resume = after.getJSONObject("resumeById")
                    assertTrue(resume.has(context.videoId) && resume.isNull(context.videoId))
                    val continuing = after.getJSONArray("continueWatching")
                    if (episode == null) {
                        assertEquals(0, continuing.length())
                        assertEquals(1, after.getJSONObject("watchedTitles").getInt(context.contentId))
                    } else {
                        // A completed episode keeps the series in Up Next, without resuming the finished file.
                        assertEquals(1, continuing.length())
                        val anchor = continuing.getJSONObject(0)
                        assertEquals(context.contentId, anchor.getString("metaId"))
                        assertEquals(episode.id, anchor.getString("videoId"))
                        assertEquals("series", anchor.getString("type"))
                        assertTrue(anchor.getBoolean("watched"))
                        assertEquals(0L, anchor.getLong("offsetMs"))
                        assertTrue(nativeContinueWatchingItem(anchor, emptyList()).preferredEpisode?.upNext == true)
                        assertFalse(after.getJSONObject("watchedTitles").has(context.contentId))
                        val watched = after.getJSONObject("watchedVideoIdsByTitle").getJSONArray(context.contentId)
                        assertEquals(1, watched.length())
                        assertEquals(episode.id, watched.getString(0))
                    }
                    read()
                    assertTrue(checkNotNull(menu.localReview(checkNotNull(menu.preview()))).watched)
                    val count = server.reads
                    confirm()
                    assertEquals(count, server.reads)
                    assertEquals(JellyfinProgressChoice.Import.OFFER, menu.importState)
                    repo.reportProgress(token, 700000, server.duration).getOrThrow()
                    assertNull(repo.endPlaybackSessionWithDurableWatchReceipt(token, 710000, server.duration).getOrThrow())
                    assertEquals(committed, store.value)
                    val next = repo.beginPlaybackSession(context, repo.continueWatchingOwner()).getOrThrow()
                    repo.reportProgress(next, 900000, server.duration).getOrThrow()
                    assertNotEquals(committed, store.value)
                    val proof = requireNotNull(repo.reviewJellyfinWatch(lease, context, server.duration) { true })
                    assertNotEquals(token, proof.token)
                    assertNull(repo.reviewJellyfinWatch(lease, context.copy(), server.duration) { true })
                    server.current = false
                    assertNull(repo.reviewJellyfinWatch(lease, context, server.duration) { true })
                }
            }
        }
    }

    private suspend fun finish(repository: NativeCatalogRepository, context: PlaybackContext = context(), position: Long = 95_000): DurableWatchedPlaybackReceipt? {
        val token = repository.beginPlaybackSession(context, repository.continueWatchingOwner()).getOrThrow()
        return repository.endPlaybackSessionWithDurableWatchReceipt(token, position, 100_000).getOrThrow()
    }

    @Test fun `encrypted native finish receipt waits for actual decoder and lease release`() = runBlocking {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-durable-receipt-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        try { open(store).use { session ->
            val repository = repository { session }; val captured = context()
            val receipt = requireNotNull(finish(repository, captured))
            var callbacks = 0
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt.copy()) { callbacks++; true })
            val coordinator = DurableWatchReclaimCoordinator(WatchedDownloadReclaimRequest.from(captured, "file:///fixture-never-opened"), receipt.owner) { proof, _ ->
                repository.reclaimAfterDurableWatchedPlaybackReceipt(proof) { callbacks++; true }
            }
            val gate = PlayerResourceReleaseGate()
            gate.registerReleaseCallback("fixture") { coordinator.onResourcesReleased() }
            gate.decoderBound(); gate.leaseBound(); coordinator.onDurableWatch(receipt)
            gate.sessionDisposed(); gate.decoderReleased(); assertEquals(0, callbacks)
            gate.leaseReleased(); assertEquals(1, callbacks)
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            assertEquals(1, callbacks)
        } } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun archiveReplayUsesTheReviewedLocalEngineWithoutServerTraffic() = runBlocking {
        val expected = System.getenv("VORTX_EXPECT_ARCHIVE_REPLAY") ?: "0"
        require(expected == "0" || expected == "1")
        open(Store()).use { session ->
            val repo = repository { session }
            assertNull(repo.captureArchiveReplay("foreign", "owner"))
            assertNull(repo.captureArchiveReplay("receipt-fixture", "foreign"))
            val policy = requireNotNull(repo.captureArchiveReplay("receipt-fixture", "owner"))
            val action = policy.Selection(1_000_000, 4_000_000)
            assertFalse(action.approve(1_000_000, 4_000_000, 5_000_000, 0, false, true))
            assertFalse(action.approve(1_000_000, 4_000_000, 5_000_000, 0, true, false))
            assertEquals(expected == "1", action.approve(1_000_000, 4_000_000, 5_000_000, 0, true, true))
            val replay = com.vortx.android.mediaserver.RecordingReplayTest().replayWith(policy)
            try {
                assertEquals(expected == "1", replay != null)
                if (replay != null) assertTrue(replay.url.startsWith("vortx-server://media/"))
            } finally { replay?.playbackLease?.close() }
        }
    }

    @Test fun durableEditionReopensWithTheExactVisibleRowAndEnginePoint() = runBlocking {
        val expected = System.getenv("VORTX_EXPECT_EDITION_RESUME") == "1"
        val directory = Files.createTempDirectory(File("build").toPath(), "edition-").toFile()
        val store = Store()
        val fixture = EditionFixture()
        fun repository(session: VortxNativeSession): NativeCatalogRepository {
            val history = ServerEditionHistory(directory)
            return NativeCatalogRepository(editionResume = ServerEditionResume({ null }, { true }) { history }) { session }
        }
        try {
            assertTrue(ServerEditionHistory(directory).change(scope.accountID, "owner", null, true))
            open(store).use { session ->
                val repo = repository(session)
                val first = fixture.play(repo)
                try {
                    assertEquals(0L, first.startPositionMs)
                    val token = repo.beginPlaybackSession(first.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                    repo.endPlaybackSession(token, 20001, 100000).getOrThrow()
                } finally { first.playbackLease?.close() }
            }
            open(store).use { session ->
                val repo = repository(session)
                val other = fixture.selection(hit = fixture.hit.copy(editionId = "two", partId = "two",
                    mediaSourceId = "two", streamUrl = fixture.hit.streamUrl.replace("=one", "=two")))
                val original = fixture.selection()
                var rows = emptyList<StreamSource>()
                repo.mediaServerStreams(MetaDetail("tt123456", MediaType.MOVIE, "Fixture"), null) { _, _, _, _, _ ->
                    listOf(other, original)
                }.collect { update -> rows = update.groups.flatMap { it.streams }.filter { it.isMediaServer } }
                val selected = rows.single { it.id == original.row.id }
                val alternative = rows.single { it.id == other.row.id }
                assertEquals(selected, repo.preferredServerCopy(alternative, null, rows))
                assertNull(repo.preferredServerCopy(alternative, null, listOf(alternative)))
                assertNull(repo.preferredServerCopy(selected, null, listOf(selected, selected)))
                assertTrue(repo.resolve(alternative, null).isFailure)
                val resolution = repo.resolve(selected, null)
                if (!expected) {
                    assertTrue("An unsupported engine cannot verify a saved position", resolution.isFailure)
                    return@use
                }
                val again = resolution.getOrThrow()
                try {
                    assertEquals(20001L, again.startPositionMs)
                    val owner = repo.continueWatchingOwner()
                    val old = repo.beginPlaybackSession(again.playbackContext, owner).getOrThrow()
                    val switch = repo.resolveExplicitPick(alternative, null).getOrThrow()
                    try {
                        assertEquals(0L, switch.startPositionMs)
                        // The shell resolves first, then serializes the old final report before beginning the new cut.
                        repo.endPlaybackSession(old, 32000, 100000).getOrThrow()
                        val next = repo.beginPlaybackSession(switch.playbackContext, owner).getOrThrow()
                        repo.reportProgress(old, 87000, 100000).getOrThrow()
                        repo.endPlaybackSession(next, 21234, 100000).getOrThrow()
                        assertEquals(alternative, repo.preferredServerCopy(selected, null, rows))
                        val reopened = repo.resolve(alternative, null).getOrThrow()
                        try { assertEquals(21234L, reopened.startPositionMs) }
                        finally { reopened.playbackLease?.close() }
                    } finally { switch.playbackLease?.close() }
                } finally { again.playbackLease?.close() }
                fixture.current = false
                assertNull(repo.preferredServerCopy(selected, null, rows))
            }
        } finally { directory.deleteRecursively() }
    }

    @Test fun automaticEditionCannotOutliveConsentDuringTheNativeLookup() = runBlocking {
        checkEditionLaunch(revokeDuringLookup = true)
        checkEditionLaunch(revokeDuringLookup = true, explicit = true)
    }

    @Test fun failedEditionCheckReleasesTheAttemptAndRetriesTheExactVisibleRow() = runBlocking {
        checkEditionLaunch(failFirst = true)
        checkEditionLaunch(failFirst = true, explicit = true)
    }

    @Test fun explicitEditionStartsKeepPendingProgressAndDoNotDependOnAnUnusedCheckpoint() = runBlocking {
        val native = bindings()
        var queries = 0
        var available = false
        val observed = object : VortxRuntimeBindings by native {
            override fun resolve(handle: Long, request: String): String? {
                if (JSONObject(request).optString("kind") == "edition_resume") {
                    queries++
                    if (!available) return """{"kind":"error","code":"checkpoint_uncertain"}"""
                }
                return native.resolve(handle, request)
            }
        }
        val fixture = EditionFixture()
        VortxNativeSession.open(scope, "Owner", observed, Store(), noNetwork(), true).use { session ->
            val repo = NativeCatalogRepository(editionResume = fixture.gate { true }) { session }
            val selection = fixture.selection(hit = fixture.hit.copy(mediaSourceCount = 1, hasAlternateCuts = false))
            val first = fixture.play(repo, selection)
            try {
                val token = repo.beginPlaybackSession(first.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                repo.endPlaybackSession(token, 20001, 100000).getOrThrow()
            } finally { first.playbackLease?.close() }
            var rows = emptyList<StreamSource>()
            repo.mediaServerStreams(MetaDetail("tt123456", MediaType.MOVIE, "Fixture"), null) { _, _, _, _, _ ->
                listOf(selection)
            }.collect { update -> rows = update.groups.flatMap { it.streams }.filter { it.isMediaServer } }
            val row = rows.single()
            assertTrue(repo.resolveExplicitPick(row, null).exceptionOrNull() is ServerPositionUnavailable)
            val restart = repo.resolveServerAt(row, null, 0L, explicit = false).getOrThrow()
            try { assertEquals(0L, restart.startPositionMs) } finally { restart.playbackLease?.close() }
            val link = repo.resolveServerAt(row, null, 45000L, explicit = true).getOrThrow()
            try {
                assertEquals(45000L, link.startPositionMs)
                assertEquals(1, queries)
                available = true
                val prior = repo.resolveExplicitPick(row, null).getOrThrow()
                try { assertEquals(20001L, prior.startPositionMs) } finally { prior.playbackLease?.close() }
                val token = repo.beginPlaybackSession(link.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                repo.endPlaybackSession(token, 46000, 100000).getOrThrow()
                val updated = repo.resolveExplicitPick(row, null).getOrThrow()
                try { assertEquals(46000L, updated.startPositionMs) } finally { updated.playbackLease?.close() }
            } finally { link.playbackLease?.close() }
            fixture.current = false
            assertTrue(repo.resolveServerAt(row, null, 0L, explicit = false).isFailure)
            assertTrue(repo.resolveServerAt(row, null, 45000L, explicit = true).isFailure)
        }
    }

    @Test fun automaticEditionIsStillCheckedWhileReadyAwaitsHandoff() = runBlocking {
        checkEditionLaunch()
    }

    @Test fun consentIsForAutomaticChoiceAndDoesNotRevokeAnExplicitPickOrMountedFile() = runBlocking {
        checkEditionLaunch(explicit = true)
        checkEditionLaunch(start = true)
    }

    @Test fun abandonedSecondResolveCannotReplaceTheFirstReadyPlayersConsent() = runBlocking {
        checkEditionLaunch(start = true, overlap = true)
    }

    @Test fun overlappingResolveCannotRemoveTheFirstReadyPlayersBeginFence() = runBlocking {
        checkEditionLaunch(overlap = true)
    }

    private suspend fun checkEditionLaunch(revokeDuringLookup: Boolean = false, failFirst: Boolean = false,
                                           explicit: Boolean = false, start: Boolean = false, overlap: Boolean = false) {
        val native = bindings()
        val directory = Files.createTempDirectory(File("build").toPath(), "edition-launch-").toFile()
        val history = ServerEditionHistory(directory)
        val fixture = EditionFixture()
        var lookups = 0
        fun revoke() {
            val grant = requireNotNull(history.grant(scope.accountID, "owner"))
            assertTrue(history.change(scope.accountID, "owner", grant, false))
            assertTrue(history.change(scope.accountID, "owner", null, true))
        }
        val observed = object : VortxRuntimeBindings by native {
            override fun resolve(handle: Long, request: String): String? {
                if (JSONObject(request).optString("kind") == "edition_resume") {
                    lookups++
                    if (revokeDuringLookup) revoke()
                    if (failFirst && lookups == 1) return """{"kind":"error","code":"checkpoint_uncertain"}"""
                }
                return native.resolve(handle, request)
            }
        }
        try {
            assertTrue(history.change(scope.accountID, "owner", null, true))
            VortxNativeSession.open(scope, "Owner", observed, Store(), noNetwork(), true).use { session ->
                val repo = NativeCatalogRepository(editionResume = ServerEditionResume({ null }, { true }) { history }) { session }
                val first = fixture.play(repo)
                try {
                    val token = repo.beginPlaybackSession(first.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                    repo.endPlaybackSession(token, 20001, 100000).getOrThrow()
                } finally { first.playbackLease?.close() }
                var rows = emptyList<StreamSource>()
                repo.mediaServerStreams(MetaDetail("tt123456", MediaType.MOVIE, "Fixture"), null) { _, _, _, _, _ ->
                    listOf(fixture.selection())
                }.collect { update -> rows = update.groups.flatMap { it.streams }.filter { it.isMediaServer } }
                val row = rows.single()
                assertEquals(row, repo.preferredServerCopy(row, null, rows))
                if (failFirst) {
                    val failed = if (explicit) repo.resolveExplicitPick(row, null) else repo.resolve(row, null)
                    try {
                        assertTrue("Uncertain position must never launch", failed.isFailure)
                        assertTrue(failed.exceptionOrNull() is ServerPositionUnavailable)
                        assertTrue(failed.exceptionOrNull()?.message?.contains("retry") == true)
                        assertEquals(row, repo.preferredServerCopy(row, null, rows))
                    } finally { failed.getOrNull()?.playbackLease?.close() }
                }
                val result = if (explicit) repo.resolveExplicitPick(row, null) else repo.resolve(row, null)
                try {
                    assertEquals(if (failFirst) 2 else 1, lookups)
                    if (revokeDuringLookup) {
                        assertTrue("A stale position check must not launch at zero", result.isFailure)
                    } else {
                        val ready = result.getOrThrow()
                        if (failFirst) assertEquals(20001L, ready.startPositionMs)
                        assertTrue(ready.providerIsCurrent())
                        if (overlap) repo.resolveExplicitPick(row, null).getOrThrow().playbackLease?.close()
                        if (start) {
                            val token = repo.beginPlaybackSession(ready.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                            repo.reportProgress(token, 26000, 100000).getOrThrow()
                        }
                        revoke()
                        assertEquals("A pending handoff still needs the original consent", explicit || start, ready.providerIsCurrent())
                        if (!explicit && !start) {
                            assertTrue(repo.beginPlaybackSession(ready.playbackContext, repo.continueWatchingOwner()).isFailure)
                        }
                    }
                    assertNull(repo.preferredServerCopy(row, null, rows))
                    val manual = repo.resolveExplicitPick(row, null).getOrThrow()
                    try { assertEquals(0L, manual.startPositionMs) } finally { manual.playbackLease?.close() }
                } finally { result.getOrNull()?.playbackLease?.close() }
            }
        } finally { directory.deleteRecursively() }
    }

    @Test fun playerMayExplicitlySwitchToAnotherServerEditionWithRememberingOff() = runBlocking {
        open(Store()).use { session ->
            val repo = NativeCatalogRepository(editionResume = ServerEditionResume({ null }, { true }) { null }) { session }
            val fixture = EditionFixture()
            val other = fixture.selection(hit = fixture.hit.copy(editionId = "two", partId = "two",
                mediaSourceId = "two", streamUrl = fixture.hit.streamUrl.replace("=one", "=two")))
            var rows = emptyList<StreamSource>()
            repo.mediaServerStreams(MetaDetail("tt123456", MediaType.MOVIE, "Fixture"), null) { _, _, _, _, _ ->
                listOf(fixture.selection(), other)
            }.collect { update -> rows = update.groups.flatMap { it.streams }.filter { it.isMediaServer } }
            val row = rows.single { it.id == other.row.id }
            assertNull(repo.preferredServerCopy(row, null, rows))
            val outgoing = repo.resolveExplicitPick(rows.single { it != row }, null).getOrThrow()
            try {
                var current = true
                val manual = PlayerSwitchChoice(row, false) { current }
                val automatic = PlayerSwitchChoice(row, true) { true }
                suspend fun select(choice: PlayerSwitchChoice) = choice.resolve(null) { explicit ->
                    if (explicit) repo.resolveExplicitPick(row, null) else repo.resolve(row, null)
                }
                assertTrue(select(automatic).isFailure)
                val incoming = select(manual).getOrThrow()
                try {
                    assertEquals(0L, incoming.startPositionMs)
                    assertEquals(other.editionDigest, (incoming.playbackLease as MediaServerPlayback).editionHandle)
                    assertTrue(outgoing.providerIsCurrent())
                    current = false
                    assertFalse(manual.current())
                    assertTrue(manual.resolve(null) { error("Retired gesture dispatched") }.isFailure)
                } finally { incoming.playbackLease?.close() }
            } finally { outgoing.playbackLease?.close() }
        }
    }

    @Test fun playerSwitchDoesNotGiveExplicitPickToFallbacksOrUnconfirmedServerTaps() = runBlocking {
        val row = EditionFixture().selection().row
        for (gesture in listOf(null, { false })) {
            val expired = PlayerSwitchChoice(row, false, gesture)
            assertFalse(expired.current())
            assertTrue(expired.resolve(null) { error("No live tap") }.isFailure)
        }
        val ordinary = PlayerSwitchChoice(row.copy(isMediaServer = false), false) { true }
        val automatic = PlayerSwitchChoice(row, true, null)
        for (choice in listOf(ordinary, automatic)) {
            var explicit: Boolean? = null
            choice.resolve(null) { explicit = it; Result.failure(IllegalStateException()) }
            assertEquals(false, explicit)
        }
    }

    @Test fun editionResumeUsesTheReviewedLocalEngineWithoutServerTraffic() = runBlocking {
        val expected = System.getenv("VORTX_EXPECT_EDITION_RESUME") ?: "0"
        require(expected == "0" || expected == "1") { "Expected edition capability must be 0 or 1" }
        val native = bindings()
        val queries = mutableListOf<JSONObject>()
        val observed = object : VortxRuntimeBindings by native {
            override fun resolve(handle: Long, request: String): String? {
                val input = JSONObject(request)
                if (input.optString("kind") == "edition_resume") queries.add(input)
                return native.resolve(handle, request)
            }
        }
        VortxNativeSession.open(scope, "Owner", observed, Store(), noNetwork(), true).use { session ->
            val fixture = EditionFixture()
            val repo = NativeCatalogRepository(editionResume = fixture.gate { true }) { session }
            val first = fixture.play(repo)
            try {
                assertEquals(0L, first.startPositionMs)
                val token = repo.beginPlaybackSession(first.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                repo.endPlaybackSession(token, 20001, 100000).getOrThrow()
            } finally { first.playbackLease?.close() }
            val resume = session.resolve(JSONObject().put("kind", "resume_point").put("id", "tt123456"))
                .getJSONObject("resume")
            assertEquals(20001L, resume.getLong("offsetMs"))
            assertEquals(100000L, resume.getLong("durationMs"))
            assertTrue(resume.getLong("updatedAt") > 0L)
            val again = runCatching { fixture.play(repo) }
            try {
                if (expected == "1") assertEquals(20001L, again.getOrThrow().startPositionMs)
                else assertTrue("An unsupported engine cannot verify a saved position", again.isFailure)
            } finally { again.getOrNull()?.playbackLease?.close() }
            val query = queries.single()
            assertEquals(20001L, query.getLong("offsetMs"))
            assertEquals(resume.getLong("updatedAt"), query.getLong("updatedAt"))
            assertEquals(query.getString("selectedEdition"), query.getString("recordedEdition"))
            val different = fixture.play(repo, fixture.selection(hit = fixture.hit.copy(sizeBytes = 17000001)))
            try { assertEquals(0L, different.startPositionMs) } finally { different.playbackLease?.close() }
            assertEquals(1, queries.size)
        }
    }

    @Test fun `partial or zero playback cannot issue receipt from an earlier watched record`() = runBlocking {
        open(Store()).use { session ->
            val repository = repository { session }
            assertNull(finish(repository, position = 20_000))
            assertNotNull(finish(repository))
            assertNull(finish(repository, position = 20_000))
            val token = repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).getOrThrow()
            assertNull(repository.endPlaybackSessionWithDurableWatchReceipt(token, 0, 0).getOrThrow())
        }
    }

    @Test fun `ending without an admitted sample preserves history and retires playback token`() = runBlocking {
        val store = Store()
        open(store).use { session ->
            val repository = repository { session }
            assertNull(finish(repository, position = 20_000))
            val previous = requireNotNull(store.value)
            val token = repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).getOrThrow()
            assertNull(repository.endPlaybackSessionWithDurableWatchReceipt(token, 0, 0).getOrThrow())
            assertEquals(previous, store.value)
            repository.reportProgress(token, 95_000, 100_000).getOrThrow()
            assertEquals(previous, store.value)
        }
    }

    @Test fun `failed checkpoint or fresh readback never authorizes cleanup`() = runBlocking {
        val store = Store()
        var durableBeforeFailure: String? = null
        open(store).use { session ->
            val repository = repository { session }
            val token = repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).getOrThrow()
            val before = store.value; durableBeforeFailure = before
            val owner = session.read().owner; store.failWrite = true
            assertTrue(repository.endPlaybackSessionWithDurableWatchReceipt(token, 95_000, 100_000).isFailure)
            assertEquals(before, store.value)
            assertTrue(session.requiresRecovery()); assertFalse(session.accepts(owner))
            store.failWrite = false
            assertTrue(repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).isFailure)
            assertEquals(before, store.value)
        }
        open(store).use { session ->
            assertEquals(durableBeforeFailure, store.value)
            assertFalse(session.requiresRecovery())
            val repository = repository { session }
            val token = repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).getOrThrow()
            // The dispatch commit/readback succeeds; the independent committed-query read fails.
            store.failReadAt = store.reads + 2
            assertTrue(repository.endPlaybackSessionWithDurableWatchReceipt(token, 95_000, 100_000).isFailure)
            assertFalse(session.requiresRecovery())
            store.failReadAt = Int.MAX_VALUE
            val receipt = requireNotNull(finish(repository))
            store.value = "{}"
            var callbacks = 0
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            assertEquals(0, callbacks)
        }
    }

    @Test fun `exact episode unwatch and later rewatch invalidate the original receipt`() = runBlocking {
        open(Store()).use { session ->
            val repository = repository { session }; val episode = context("opaque-episode", true)
            val receipt = requireNotNull(finish(repository, episode))
            var callbacks = 0
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt.copy(context = episode.copy(videoId = "foreign"))) { callbacks++; true })
            session.dispatch(listOf(JSONObject("""{"type":"reset_watched","metaId":"series","videoId":"opaque-episode"}""")))
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            assertNotNull(finish(repository, episode))
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            assertEquals(0, callbacks)
        }
    }

    @Test fun `local profile edits keep a watched receipt until the viewer permission changes`() = runBlocking {
        open(Store()).use { session ->
            val repo = repository { session }
            val profiles = NativeProfileAccess { session }
            val sparse = profiles.read().profiles.single().encode()
                .put("playback", JSONObject().put("subColor", "yellow"))
            session.dispatch(emptyList(), hostProfiles = JSONObject().put(session.read().owner.profileID, sparse))
            val receipt = requireNotNull(finish(repo))
            val initial = session.read().owner
            val viewer = profiles.read().profiles.single()
            val playback = requireNotNull(viewer.playback)
            assertEquals("", playback.audioLang)
            val renamed = viewer.copy(name = "Same viewer", avatar = "star", oled = !viewer.oled)
            profiles.save(renamed, adding = false)
            assertFalse(session.accepts(initial))
            assertTrue(session.acceptsSelectionOwner(initial))
            assertTrue(repo.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { true })

            val next = requireNotNull(finish(repo, context("another")))
            val beforeLanguage = session.read().owner
            val changed = renamed.copy(playback = playback.copy(audioLang = "fr"))
            profiles.save(changed, adding = false)
            assertFalse(session.acceptsSelectionOwner(beforeLanguage))
            assertTrue(session.retainsPlaybackOwner(beforeLanguage))

            val current = session.read().owner
            profiles.save(changed.copy(isKids = true), adding = false)
            assertFalse(session.retainsPlaybackOwner(current))
            assertFalse(repo.reclaimAfterDurableWatchedPlaybackReceipt(next) { true })
        }
    }

    @Test fun `watched receipt survives presentation sync only for the original viewer and committed event`() = runBlocking {
        open(Store()).use { session ->
            val repo = repository { session }
            val receipt = requireNotNull(finish(repo))
            val initial = session.read()
            val preferences = initial.state.getJSONObject("hostProfilePreferences")
            preferences.put(initial.owner.profileID, JSONObject().put("avatar", "new"))
            session.dispatch(listOf(JSONObject().put("type", "merge_native_sync")
                .put("document", initial.state.getJSONObject("nativeSync"))), initial.owner, preferences, notifyMutation = false)
            assertFalse(session.accepts(initial.owner))
            var count = 0
            assertTrue(repo.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { count++; true })
            assertFalse(repo.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { count++; true })
            assertEquals(1, count)
        }
    }

    @Test fun `superseded terminal tokens and same account cold reopen cannot reclaim`() = runBlocking {
        val store = Store(); var mounted: VortxNativeSession? = open(store)
        val repository = repository { requireNotNull(mounted) }
        try {
            val old = repository.beginPlaybackSession(context("old"), repository.continueWatchingOwner()).getOrThrow()
            val current = repository.beginPlaybackSession(context("current"), repository.continueWatchingOwner()).getOrThrow()
            val before = store.value
            assertNull(repository.endPlaybackSessionWithDurableWatchReceipt(old, 99_000, 100_000).getOrThrow())
            assertEquals(before, store.value)
            val receipt = requireNotNull(repository.endPlaybackSessionWithDurableWatchReceipt(current, 95_000, 100_000).getOrThrow())
            mounted!!.close(); mounted = open(store)
            var callbacks = 0
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            val fresh = requireNotNull(finish(repository))
            mounted.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""), JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(fresh) { callbacks++; true })
            assertEquals(0, callbacks)
        } finally { mounted?.close() }
    }

    @Test fun `finishing an earlier episode never erases or seeks to the later episode's exact resume`() = runBlocking {
        val title = "tt123456"
        fun episode(number: Int) = context("$title:2:$number", series = true).copy(contentId = title, season = 2, episode = number)
        for (order in listOf(listOf(5, 2), listOf(2, 5))) {
            open(Store()).use { session ->
                val repo = repository { session }
                fun resume(number: Int) = session.resolve(JSONObject().put("kind", "resume_point").put("id", episode(number).videoId))
                    .optJSONObject("resume")?.getLong("offsetMs")
                for (number in order) finish(repo, episode(number), if (number == 5) 50_000L else 96_000L)
                assertEquals(50_000L, resume(5))
                assertNull(resume(2))
                val watched = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "owner"))
                    .getJSONObject("watchedVideoIdsByTitle").getJSONArray(title)
                assertEquals(1, watched.length())
                assertEquals(episode(2).videoId, watched.getString(0))
                val start = com.vortx.android.ui.viewmodel.selectedPlaybackStartPosition(
                    nativeEnabled = true, resolved = resume(2) ?: 0, cached = requireNotNull(resume(5)))
                assertEquals(0L, start)
                finish(repo, episode(5), 0L)
                assertEquals(0L, resume(5))
                finish(repo, episode(5), 96_000L)
                assertNull(resume(5))
            }
        }
    }

    @Test fun `ordinary progress completion followed by terminal completion issues a fresh receipt`() = runBlocking {
        open(Store()).use { session ->
            val repository = repository { session }
            val token = repository.beginPlaybackSession(context(), repository.continueWatchingOwner()).getOrThrow()
            repository.reportProgress(token, 92_000, 100_000).getOrThrow()
            val receipt = requireNotNull(repository.endPlaybackSessionWithDurableWatchReceipt(token, 95_000, 100_000).getOrThrow())
            assertTrue(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { true })
        }
    }

    private class Auth {
        val lock = Any()
        var owner = SessionOwnerSnapshot.Account("00000000-0000-0000-0000-000000000456", 1)
        var beforeAdmission: (() -> Unit)? = null
        fun current(): SessionOwnerSnapshot.Account = synchronized(lock) { owner }
        fun capture(): ((() -> Boolean) -> Boolean) {
            val captured = current()
            return { action ->
                beforeAdmission?.also { beforeAdmission = null }?.invoke()
                synchronized(lock) { owner == captured && action() }
            }
        }
    }
    private suspend fun mounted(auth: Auth, dispose: MutableList<() -> Unit>): NativeAccountCoordinator {
        val coordinator = NativeAccountCoordinator(bindings(), Store(), ::noNetwork, { auth.current() == it }, { dispose.add(it) }, {})
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "🍿", isOwner = true)
        val doc = JSONObject().put("vortx", JSONObject().put("roster", JSONArray().put(owner.encode()))
            .put("rosterModified", 1).put("library", JSONArray()).put("addons", JSONArray()))
        val account = auth.current()
        assertTrue(coordinator.applyDocument(account, doc) { auth.current() == account })
        return coordinator
    }
    private fun repository(coordinator: NativeAccountCoordinator, auth: Auth,
                           outerAdmission: ((() -> Boolean) -> Boolean) = { it() }) = NativeCatalogRepository(
        captureReclaimAdmission = { session, owner -> captureNativeReclaimAdmission(coordinator, session, owner, auth::current, auth::capture) },
        withReclaimLifecycle = outerAdmission,
        sessionProvider = coordinator::session)

    @Test fun `retirement after preliminary owner check but before atomic admission suppresses callback`() = runBlocking {
        val auth = Auth(); val closes = mutableListOf<() -> Unit>(); val coordinator = mounted(auth, closes)
        try {
            val repository = repository(coordinator, auth)
            val context = context().copy(owner = PlaybackContext.Owner(UserProfile.OWNER_ID, true))
            val receipt = requireNotNull(finish(repository, context)); var callbacks = 0
            auth.beforeAdmission = { synchronized(auth.lock) {
                // Same-account logout/rebind epoch, while the old native close is deliberately queued.
                auth.owner = auth.owner.copy(generation = 2); coordinator.retire()
            } }
            assertFalse(repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) { callbacks++; true })
            assertEquals(0, callbacks); assertEquals(1, closes.size)
        } finally { coordinator.retire(); closes.forEach { it() } }
    }

    @Test fun `already admitted callback linearizes before concurrent account retirement`() = runBlocking {
        val auth = Auth(); val closes = mutableListOf<() -> Unit>(); val coordinator = mounted(auth, closes)
        val downloadLock = Any()
        val entered = CountDownLatch(1); val release = CountDownLatch(1); val attempted = CountDownLatch(1)
        val order = java.util.Collections.synchronizedList(mutableListOf<String>())
        try {
            val repository = repository(coordinator, auth) { action ->
                DownloadAutoDeleteWatchedAdmission.admit(downloadLock, { true }, { false }, action)
            }
            val receipt = requireNotNull(finish(repository, context().copy(owner = PlaybackContext.Owner(UserProfile.OWNER_ID, true))))
            val reclaim = async(Dispatchers.IO) { repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) {
                assertTrue(Thread.holdsLock(downloadLock)); assertTrue(Thread.holdsLock(auth.lock))
                order += "callback"; entered.countDown(); check(release.await(10, TimeUnit.SECONDS)); order += "finished"; true
            } }
            assertTrue(entered.await(10, TimeUnit.SECONDS))
            val retired = async(Dispatchers.IO) {
                attempted.countDown()
                synchronized(auth.lock) { auth.owner = auth.owner.copy(generation = 2); coordinator.retire(); order += "retired" }
            }
            assertTrue(attempted.await(10, TimeUnit.SECONDS)); assertFalse(retired.isCompleted)
            release.countDown(); assertTrue(reclaim.await()); retired.await()
            assertEquals(listOf("callback", "finished", "retired"), order)
        } finally { release.countDown(); coordinator.retire(); closes.forEach { it() } }
    }

    @Test fun `download bookkeeping can finish its auth check before reclaim acquires native fences`() = runBlocking {
        val auth = Auth(); val closes = mutableListOf<() -> Unit>(); val coordinator = mounted(auth, closes)
        val downloadLock = Any(); val queued = CountDownLatch(1); val attempting = CountDownLatch(1)
        val allowAuthCheck = CountDownLatch(1)
        val order = java.util.Collections.synchronizedList(mutableListOf<String>())
        try {
            val repository = repository(coordinator, auth) { action ->
                attempting.countDown()
                DownloadAutoDeleteWatchedAdmission.admit(downloadLock, { true }, { false }, action)
            }
            val receipt = requireNotNull(finish(repository, context().copy(owner = PlaybackContext.Owner(UserProfile.OWNER_ID, true))))
            val bookkeeping = async(Dispatchers.IO) { synchronized(downloadLock) {
                queued.countDown(); check(allowAuthCheck.await(10, TimeUnit.SECONDS))
                auth.current(); order += "queue-owner-check"
            } }
            assertTrue(queued.await(10, TimeUnit.SECONDS))
            val reclaim = async(Dispatchers.IO) { repository.reclaimAfterDurableWatchedPlaybackReceipt(receipt) {
                // Production DownloadManager re-enters this monitor. It must already be held,
                // not acquired for the first time underneath native/authentication monitors.
                assertTrue(Thread.holdsLock(downloadLock)); assertTrue(Thread.holdsLock(auth.lock))
                order += "reclaim"; true
            } }
            assertTrue(attempting.await(10, TimeUnit.SECONDS)); allowAuthCheck.countDown()
            bookkeeping.await(); assertTrue(reclaim.await())
            assertEquals(listOf("queue-owner-check", "reclaim"), order)
        } finally { allowAuthCheck.countDown(); coordinator.retire(); closes.forEach { it() } }
    }
}
