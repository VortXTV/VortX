package com.vortx.android.engine

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.model.*
import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHit
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.nzb.*
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.LinkedBlockingQueue
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.last
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Production aggregator/repository with synthetic configuration, bindings and resource replies only. */
class NativeNzbSourcesTest {
    private val account = "00000000-0000-0000-0000-000000000001"
    private val scope = VortxAccountScope("account.$account", "owner")
    private val peerUrl = "https://peer1.invalid/manifest.json"
    private fun config(id: String, enabled: Boolean = true) = NzbIndexerConfig(id, id, "https://$id.invalid/api", enabled)
    private fun release(name: String = "Fixture S01E02") = NzbRelease(name, "https://fixture.invalid/nzb", 1024L)
    private class ConfigSource(val account: String) {
        var owner = DebridOwnerToken(DebridOwnerScope.Account(account), 1)
        var profile: String? = "owner"
        var revision = 1L
        var configs = emptyList<NzbIndexerConfig>()
        var beforeRead: (() -> Unit)? = null
        var beforeKey: (() -> Unit)? = null
        val calls = AtomicInteger()
        var search: suspend (NzbIndexerConfig, String, NzbSearch) -> Result<List<NzbRelease>> = { _, _, _ -> Result.success(emptyList()) }
        fun scope() = profile?.let { NzbIndexerStore.Scope(owner, it) }
        fun aggregator(client: NzbIndexerClient? = null) = NzbSourceAggregator(
            captureScope = ::scope,
            readScope = { captured ->
                beforeRead?.invoke()
                if (captured == scope()) NzbIndexerStore.Read.Ready(NzbIndexerStore.Document(revision, configs)) else NzbIndexerStore.Read.Stale
            },
            keyFor = { _, captured, _ -> beforeKey?.invoke(); "synthetic-key".takeIf { captured == scope() } },
            scopeCurrent = { it == scope() },
            searchReleases = { config, key, search, current ->
                calls.incrementAndGet()
                client?.searchReport(config, key, search, current) ?: NzbSearchReport(this.search(config, key, search))
            },
        )
    }
    @Test fun replacedHostBetweenSnapshotAndKeyLookupCannotReceiveTheNewKey() = runBlocking {
        val source = ConfigSource(account)
        val first = config("one")
        source.configs = listOf(first)
        source.beforeKey = {
            source.configs = listOf(first.copy(endpoint = "https://replacement.invalid/api"))
            source.revision++
        }
        source.aggregator().aggregate(NzbSearch("Movie"))
        assertEquals(0, source.calls.get())
    }

    @Test fun everySearchLegRequiresTheSameOwnerProfileAndSavedRevision() = runBlocking {
        for (mode in listOf(NzbSearchMode.AUTO, NzbSearchMode.BOTH)) {
            for (change in listOf("host", "port", "path", "key", "mode", "removed", "owner", "profile")) {
                val source = ConfigSource(account)
                val initial = config("one").copy(searchPlan = NzbSearchPlan(mode, NzbSearchSupport(title = true, movieId = true)))
                source.configs = listOf(initial)
                var requests = 0
                val client = NzbIndexerClient { _, _ ->
                    requests++
                    when (change) {
                        "owner" -> source.owner = DebridOwnerToken(DebridOwnerScope.Account(account), 2)
                        "profile" -> source.profile = "guest"
                        "host" -> source.configs = listOf(initial.copy(endpoint = "https://replacement.invalid/api"))
                        "port" -> source.configs = listOf(initial.copy(endpoint = "https://one.invalid:8443/api"))
                        "path" -> source.configs = listOf(initial.copy(endpoint = "https://one.invalid/other"))
                        "mode" -> source.configs = listOf(initial.copy(searchPlan = null))
                        "removed" -> source.configs = emptyList()
                    }
                    if (change !in setOf("owner", "profile")) source.revision++
                    val xml = if (mode == NzbSearchMode.AUTO) """<error code="203"/>""" else "<rss><channel/></rss>"
                    NzbHttpResponse(200, xml.toByteArray())
                }
                val result = source.aggregator(client).aggregate(NzbSearch("Movie", movieImdbId = "tt123"))
                assertEquals("$mode $change", 1, requests)
                assertTrue(result.groups.isEmpty())
            }
        }
    }

    private class Store : VortxCheckpointStore {
        var snapshot: String? = null
        override fun read(scope: VortxAccountScope) = snapshot
        override fun commit(scope: VortxAccountScope, snapshot: String) { this.snapshot = snapshot }
    }
    private class Runtime(private val kids: Boolean = false, var blockedMeta: Boolean = false,
        private val addonCount: Int = 1) : VortxRuntimeBindings {
        private var sequence = 0L
        private val states = mutableMapOf<Long, JSONObject>()
        private fun profile(id: String, owner: Boolean) = JSONObject().put("id", id).put("name", id).put("owner", owner).put("deleted", false)
            .put("account", JSONObject().put("kind", "local_only"))
            .put("addons", "share_primary").put("parental", JSONObject().put("kids", kids)).put("settings", JSONObject().put("disabledAddons", JSONArray()))
        private fun library() = JSONObject().put("items", JSONArray()).put("history", JSONArray()).put("resume", JSONObject()).put("watched", JSONObject()).put("cwBoard", JSONArray())
        override fun create(ownerId: String, ownerName: String) = hydrate(JSONObject().put("roster", JSONObject().put("profiles", JSONObject()
            .put(ownerId, profile(ownerId, true)).put("guest", profile("guest", false)))).put("activeProfileId", ownerId)
            .put("libraries", JSONObject().put(ownerId, library()).put("guest", library())).toString())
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
                "merge_native_sync" -> state.put("nativeSync", input.getJSONObject("document"))
                "get_state" -> Unit
                else -> return "{\"ok\":false}"
            }
            return "{\"ok\":true}"
        }
        override fun resolve(handle: Long, request: String): String {
            val input = JSONObject(request)
            return when (input.getString("kind")) {
                "installed_addons" -> JSONObject().put("kind", "installed_addons").put("profileId", input.getString("profileId"))
                    .put("addons", JSONArray().also { addons -> repeat(addonCount) { index ->
                        val host = if (index == 0) "addon" else "peer$index"
                        addons.put(JSONObject().put("transportUrl", "https://$host.invalid/manifest.json").put("manifest", JSONObject()
                            .put("id", host).put("name", host).put("catalogs", JSONArray()).put("resources", JSONArray(listOf("meta", "stream")))))
                    } }).toString()
                "resume_point" -> JSONObject().put("kind", "resume_point").put("resume", JSONObject.NULL).toString()
                "meta" -> JSONObject().put("kind", "meta").put("meta", if (blockedMeta || input.getJSONObject("meta").optString("name") == "Blocked") JSONObject.NULL else input.get("meta")).toString()
                else -> "{\"kind\":\"error\"}"
            }
        }
    }
    private class Transport : VortxResourceTransport {
        var failStreams = false
        var fails: (String) -> Boolean = { false }
        var beforeLoad: (JSONObject) -> Unit = {}
        var contentOverride: (JSONObject, String) -> JSONObject? = { _, _ -> null }
        val streamCalls = AtomicInteger()
        val cancelCalls = AtomicInteger()
        override fun makeCancellation() = object : VortxResourceCancellation {
            override fun cancel() { cancelCalls.incrementAndGet() }
            override fun close() {}
        }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson); val request = input.getJSONObject("request")
            beforeLoad(input)
            val addon = input.getJSONArray("addons").getJSONObject(0)
            // Route synthetic replies by the configured URL and echo the opaque wire ID unchanged.
            val addonId = addon.getString("id")
            val stream = request.getString("resource") == "stream"
            if (stream) streamCalls.incrementAndGet()
            val content = contentOverride(request, addon.getString("transportUrl")) ?: if (stream) JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://addon.invalid/video").put("name", "Addon source")))
            else JSONObject().put("meta", JSONObject().put("id", request.getString("id")).put("type", request.getString("type")).put("name", "Fixture")
                .put("releaseInfo", "2024").put("videos", JSONArray().put(JSONObject().put("id", "tt123456:1:2").put("season", 1).put("episode", 2).put("title", "Second"))))
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId")).put("generation", input.getLong("generation"))
                .put("request", request).put("cancelled", false).put("groups", JSONArray().put(JSONObject().put("addonId", addonId)
                    .put("status", if (stream && (failStreams || fails(addon.getString("transportUrl")))) "error" else "ready").put("content", content))).toString()
        }
    }
    private fun open(transport: Transport = Transport(), kids: Boolean = false, blockedMeta: Boolean = false, addonCount: Int = 1) =
        VortxNativeSession.open(scope, "Owner", Runtime(kids, blockedMeta, addonCount), Store(), transport, true)
    private fun repository(source: ConfigSource, session: () -> VortxNativeSession) = NativeCatalogRepository(
        playbackResolver = NativePlaybackResolver { stream, _ -> Playable(stream.nzbUrl ?: stream.url!!, "Fixture") },
        nzbSourceAggregator = source.aggregator(), sessionProvider = session,
    )

    @Test fun liveRewindRequiresTheExactPublishedStreamAndClock() = runBlocking {
        val transport = Transport()
        var fraction = ".000"
        transport.contentOverride = { request, _ ->
            if (request.getString("resource") != "meta") null else JSONObject().put("meta",
                JSONObject().put("id", "fixture").put("name", "Local news").put("type", "tv").put("videos", JSONArray()
                    .put(JSONObject().put("id", "news").put("released", "2027-01-15T08:00:00" + fraction + "Z"))
                    .put(JSONObject().put("id", "sport").put("released", "2027-01-15T09:00:00Z"))))
        }
        open(transport).use { session ->
            val repo = NativeCatalogRepository(sessionProvider = { session },
                playbackResolver = NativePlaybackResolver { source, _ ->
                    Playable(checkNotNull(source.url), "Live", headers = source.requestHeaders)
                })
            suspend fun direct() = repo.streams(MediaType.TV, "fixture", null, forceRefresh = true)
                .getOrThrow().single().streams.single()
            val row = direct()
            assertNotNull(repo.resolve(row, null).getOrThrow().liveProgramme)
            for (other in listOf(row.copy(url = "https://other.invalid/live.m3u8"),
                row.copy(sourceInstallation = SourceInstallation()), row.copy(requestHeaders = mapOf("Referer" to "different")))) {
                assertNull(repo.resolve(other, null).getOrThrow().liveProgramme)
            }
            fraction = ".0001"
            assertNull(repo.resolve(direct(), null).getOrThrow().liveProgramme)
        }
    }

    @Test fun serverResumeRequiresAnAcceptedReportFromTheExactForegroundMount() = runBlocking {
        val base = Runtime()
        var stamp = 4L
        var position = 12000L // Existing title progress belongs to an unknown version.
        var editionQueries = 0
        var reject = false
        var enabled = true
        val runtime = object : VortxRuntimeBindings by base {
            override fun dispatch(handle: Long, action: String): String {
                val value = JSONObject(action)
                if (value.getString("type") != "report_progress") return base.dispatch(handle, action)
                assertFalse(action.contains("edition", ignoreCase = true))
                if (reject) return """{"ok":false}"""
                position = value.getLong("positionMs")
                stamp++
                return """{"ok":true}"""
            }
            override fun resolve(handle: Long, request: String): String {
                val input = JSONObject(request)
                return when (input.getString("kind")) {
                    "profile_playback" -> """{"kind":"profile_playback","profileId":"owner","history":[]}"""
                    "resume_point" -> JSONObject().put("kind", "resume_point")
                        .put("resume", if (position >= 90000L) JSONObject.NULL else JSONObject()
                            .put("offsetMs", position).put("durationMs", 100000).put("updatedAt", stamp)).toString()
                    "edition_resume" -> {
                        editionQueries++
                        assertEquals("tt123456", input.getString("id"))
                        assertEquals(stamp, input.getLong("updatedAt"))
                        assertEquals(position, input.getLong("offsetMs"))
                        JSONObject().put("kind", "edition_resume").put("version", 1).put("offsetMs", position).toString()
                    }
                    else -> base.resolve(handle, request)
                }
            }
        }
        VortxNativeSession.open(scope, "Owner", runtime, Store(), Transport(), true).use { session ->
            val fixture = EditionFixture()
            val repo = NativeCatalogRepository(editionResume = fixture.gate { enabled }) { session }
            suspend fun mount(expected: Long): com.vortx.android.data.PlaybackSessionToken {
                val playable = fixture.play(repo)
                try {
                    assertEquals(expected, playable.startPositionMs)
                    return repo.beginPlaybackSession(playable.playbackContext, repo.continueWatchingOwner()).getOrThrow()
                } finally { playable.playbackLease?.close() }
            }
            val ordinary = fixture.selection(hit = fixture.hit.copy(itemId = "one", mediaSourceCount = 1,
                streamUrl = "https://server.invalid/Videos/one/stream?static=true&mediaSourceId=one", hasAlternateCuts = false))
            val defaultOff = fixture.play(NativeCatalogRepository { session }, ordinary)
            try { assertEquals(0L, defaultOff.startPositionMs) } finally { defaultOff.playbackLease?.close() }
            val first = mount(0)
            repo.reportProgress(first, 20001, 100000).getOrThrow()
            val next = mount(20001)
            repo.reportProgress(first, 40000, 100000).getOrThrow()
            repo.endPlaybackSession(next, 21002, 100000).getOrThrow()
            val completing = mount(21002)
            repo.endPlaybackSession(completing, 95000, 100000).getOrThrow()
            val rejected = mount(0)
            reject = true
            assertTrue(repo.reportProgress(rejected, 21002, 100000).isFailure)
            reject = false
            val switched = mount(0)
            repo.reportProgress(switched, 25347, 100000).getOrThrow()
            val alternative = fixture.selection(hit = fixture.hit.copy(itemVersion = "rev-2"))
            val other = fixture.play(repo, alternative)
            try { assertEquals(0L, other.startPositionMs) } finally { other.playbackLease?.close() }
            repo.endPlaybackSession(switched, 30800, 100000).getOrThrow()
            // Resolving another revision without starting it must not retire the playing edition.
            val picker = mount(30800)
            repo.endPlaybackSession(picker, 31000, 100000).getOrThrow()
            fixture.access = Any() // Reconfirmed the same viewer, native profile and revision.
            val disabled = mount(0)
            repo.reportProgress(disabled, 32000, 100000).getOrThrow()
            enabled = false
            assertEquals(3, editionQueries)
            mount(0)
            assertEquals(3, editionQueries)
        }
    }

    @Test fun addonRouteAuthorityIsBoundToTheExactPublishedInstallationAndRawNzb() = runBlocking {
        val hash = "a".repeat(40)
        val nzbHash = "b".repeat(32)
        val transport = Transport().apply {
            contentOverride = { request, _ ->
                if (request.getString("resource") != "stream") null
                else JSONObject().put("streams", JSONArray()
                    .put(JSONObject().put("name", "Same").put("infoHash", hash)
                        .put("sources", JSONArray().put("usenethash:" + nzbHash))
                        .put("nzbUrl", "https://index.invalid/episode.nzb"))
                    .put(JSONObject().put("name", "Torrent").put("infoHash", hash)))
            }
        }
        open(transport, addonCount = 2).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val management = repo.addonManagementSnapshot().getOrThrow()
            val slots = management.addons.map { repo.usenetRouteSlot(management, it) }
            assertEquals(2, slots.filterNotNull().distinct().size)
            val groups = repo.streams(MediaType.MOVIE, "tt123456", null).getOrThrow()
            val sources = groups.flatMap { it.streams }.filter { it.isUsenet }
            assertEquals(2, sources.size)
            // The torrent cache probe and decorator only see the torrent hash on the actual torrent.
            assertTrue(sources.all { it.infoHash == null && it.usenetKnownHash == nzbHash })
            val torrents = groups.flatMap { it.streams }.filter { it.isTorrent }
            assertEquals(listOf(hash, hash), torrents.map { it.infoHash })
            assertEquals(slots.toSet(), sources.map { it.sourceInstallation?.usenetRouteSlot }.toSet())
            val row = sources.first()
            assertTrue(repo.resolve(row, null).isSuccess)
            assertTrue(repo.resolve(row.copy(sourceInstallation = null), null).isFailure)
            assertTrue(repo.resolve(row.copy(sourceInstallation = sources.last().sourceInstallation), null).isFailure)
            assertTrue(repo.resolve(row.copy(usenetServers = listOf("nntps://other.invalid:563/4")), null).isFailure)
            assertTrue(repo.resolve(row.copy(nzbUrl = "https://other.invalid/file"), null).isFailure)
        }
    }

    @Test fun downloadPreparationIsIsolatedCannotBeAdoptedAndRetiresOnOwnerABA() = runBlocking {
        for (type in listOf(MediaType.MOVIE, MediaType.SERIES)) {
            val episode = if (type == MediaType.SERIES) Episode("tt123456:1:2", "Second", 1, 2) else null
            val name = if (episode != null) "Fixture.S01E02.mkv" else "Fixture.2024.mkv"
            val transport = Transport().apply {
                contentOverride = { request, _ ->
                    if (request.getString("resource") == "stream") JSONObject().put("streams",
                        JSONArray().put(JSONObject().put("url", "https://media.invalid/$name").put("name", "Fixture")))
                    else null
                }
            }
            open(transport).use { session ->
                val resolves = AtomicInteger()
                val indexers = ConfigSource(account)
                val repo = NativeCatalogRepository(playbackResolver = NativePlaybackResolver { source, _ ->
                    resolves.incrementAndGet()
                    requireNotNull(nativeDirectPlayable(source))
                }, nzbSourceAggregator = indexers.aggregator(), sessionProvider = { session })
                val previous = repo.streams(type, "tt123456", episode?.id).getOrThrow().first().streams.first()
                indexers.configs = listOf(config("one"))
                val prepared = requireNotNull(repo.openDownloadPreparation(type, "tt123456", episode))
                prepared.updates().collect {}
                assertEquals(0, indexers.calls.get())
                val source = prepared.groups.single().streams.single()
                assertNull(prepared.adopt())
                assertTrue(prepared.resolve(source.copy()).isFailure)
                assertTrue(prepared.resolve(previous).isFailure)
                assertEquals(0, resolves.get())
                val result = prepared.resolve(source).getOrThrow()
                assertEquals(episode?.id ?: "tt123456", result.playbackContext?.videoId)
                assertEquals(episode?.episode, result.playbackContext?.episode)
                val failed = DownloadRecord(contentId = "tt123456", videoId = episode?.id ?: "tt123456",
                    type = type.id, name = "Fixture", season = episode?.season, episode = episode?.episode,
                    remoteURL = "https://old.invalid/failed", localFilename = "old.mp4", state = DownloadState.FAILED)
                assertNotNull(com.vortx.android.downloads.DownloadReplacement.confirmed(failed, source, result, prepared.owner))
                assertTrue(repo.resolve(previous).isSuccess)
                assertTrue(repo.resolve(source).isFailure)
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), session.read().owner)
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")), session.read().owner)
                assertFalse(prepared.isCurrent())
                assertTrue(prepared.resolve(source).isFailure)
                prepared.close()
            }
        }
    }

    @Test fun downloadPreparationRequiresOneFreshApprovedEpisodeAndMatchingCoordinates() = runBlocking {
        val episode = Episode("tt123456:1:2", "Second", 1, 2)
        for (conflict in listOf("id", "number", "duplicate", "blocked", "missing")) {
            val transport = Transport().apply {
                contentOverride = { request, _ ->
                    if (request.getString("resource") == "meta") {
                        fun row(id: String, number: Int) = JSONObject().put("id", id).put("title", "Second")
                            .put("season", 1).put("episode", number)
                        val rows = JSONArray().put(row(episode.id, 2))
                        when (conflict) {
                            "id" -> rows.put(row(episode.id, 3))
                            "number" -> rows.put(row("other", 2))
                            "duplicate" -> rows.put(row(episode.id, 2))
                            "missing" -> rows.remove(0)
                        }
                        JSONObject().put("meta", JSONObject().put("id", "tt123456").put("name", "Fixture")
                            .put("type", "series").put("videos", rows))
                    } else null
                }
            }
            open(transport, kids = conflict == "blocked", blockedMeta = conflict == "blocked").use { session ->
                val repo = repository(ConfigSource(account)) { session }
                assertNull(repo.openDownloadPreparation(MediaType.SERIES, "tt123456", null))
                assertNull(repo.openDownloadPreparation(MediaType.MOVIE, "tt123456", episode))
                assertNull(repo.openDownloadPreparation(MediaType.TV, "tt123456", null))
                val prepared = requireNotNull(repo.openDownloadPreparation(MediaType.SERIES, "tt123456", episode))
                val result = runCatching { prepared.updates().collect {} }
                assertTrue(conflict, result.isFailure)
                assertTrue(conflict, prepared.groups.isEmpty())
                prepared.close()
            }
        }
    }

    @Test fun downloadPreparationRechecksRestrictedMetadataEvenWithoutAnOwnerChange() = runBlocking {
        val runtime = Runtime(kids = true)
        val transport = Transport().apply {
            contentOverride = { request, _ ->
                if (request.getString("resource") == "stream") JSONObject().put("streams",
                    JSONArray().put(JSONObject().put("url", "https://media.invalid/Fixture.S01E02.mkv").put("name", "Fixture")))
                else null
            }
        }
        VortxNativeSession.open(scope, "Owner", runtime, Store(), transport, true).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val episode = Episode("tt123456:1:2", "Second", 1, 2)
            repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow()
            val prep = requireNotNull(repo.openDownloadPreparation(MediaType.SERIES, "tt123456", episode))
            prep.updates().collect {}
            val selected = prep.groups.single().streams.single()
            val target = requireNotNull(prep.resolve(selected).getOrThrow().playbackContext)
            assertTrue(repo.admitDownloadReplacement(prep, target) { true })
            runtime.blockedMeta = true
            assertTrue(repo.streams(MediaType.SERIES, "tt123456", episode.id).isFailure)
            assertEquals(prep.owner, repo.continueWatchingOwner())
            assertFalse(repo.admitDownloadReplacement(prep, target) { error("Retired approval reached commit") })
            prep.close()
        }
    }

    @Test fun downloadPreparationRejectsMovieEpisodeClaimsMismatchedPeerTitlesAndDifferentYears() = runBlocking {
        for (conflict in listOf("coordinates", "live", "scheduled", "future", "duplicate", "title", "year", "edition",
            "series", "null-type", "movie", "absent-type")) {
            val transport = Transport().apply {
                contentOverride = { request, base ->
                    val file = if (conflict == "edition") "Fixture.2023.mkv" else "Fixture.2024.mkv"
                    val files = JSONArray().put(JSONObject().put("url", "https://media.invalid/$file").put("name", "Fixture"))
                    if (request.getString("resource") == "stream") JSONObject().put("streams", files)
                    else {
                        val peer = base == peerUrl
                        val video = JSONObject().put("id", "tt123456").put("streams", files)
                        val videos = JSONArray().put(video)
                        if (peer) when (conflict) {
                            "series" -> video.put("type", "series")
                            "null-type" -> video.put("type", JSONObject.NULL)
                            "movie" -> video.put("type", "movie")
                            "coordinates" -> video.put("season", 1).put("episode", 2)
                            "live" -> video.put("isLive", true)
                            "scheduled" -> video.put("behaviorHints", JSONObject().put("hasScheduledVideos", true))
                            "future" -> video.put("released", "2999-12-31")
                            "duplicate" -> videos.put(video)
                        }
                        JSONObject().put("meta", JSONObject().put("id", "tt123456").put("type", "movie")
                            .put("name", if (peer && conflict == "title") "Fixture 2" else "Fixture")
                            .put("releaseInfo", if (peer && conflict == "year") "1995" else "2024")
                            .put("videos", videos))
                    }
                }
            }
            open(transport, addonCount = 2).use { session ->
                val repo = repository(ConfigSource(account)) { session }
                val prep = requireNotNull(repo.openDownloadPreparation(MediaType.MOVIE, "tt123456", null))
                val result = runCatching { prep.updates().collect {} }
                if (conflict == "movie" || conflict == "absent-type") {
                    assertTrue(conflict, result.isSuccess)
                    assertTrue(conflict, prep.groups.any { it.streams.isNotEmpty() })
                } else {
                    if (conflict != "edition") assertTrue(conflict, result.isFailure)
                    assertTrue(conflict, prep.groups.none { it.streams.isNotEmpty() })
                }
                prep.close()
            }
        }
    }

    private class QueuedDispatcher : CoroutineDispatcher() {
        private val queue = LinkedBlockingQueue<Runnable>()
        override fun dispatch(context: CoroutineContext, block: Runnable) { queue.put(block) }
        fun next(): Runnable = checkNotNull(queue.poll(3, TimeUnit.SECONDS)) { "Expected queued continuation" }
    }

    @Test fun cancellationAtIOReturnDiscardsUndeliveredLeaseButNeverDeliveredOrAdoptedLease() = runBlocking {
        for (path in listOf("prepared", "source", "direct", "magnet")) for (cancelAtReturn in listOf(true, false)) {
            open().use { session ->
                val produced = AtomicInteger(); val closes = AtomicInteger()
                // A fast IO result can complete inline before withContext suspends the caller.
                // Hold the fake until the first caller turn ends, forcing a separate return turn.
                val allowReturn = CompletableDeferred<Unit>()
                val repo = NativeCatalogRepository(playbackResolver = NativePlaybackResolver { _, _ ->
                    allowReturn.await()
                    produced.incrementAndGet()
                    Playable("https://fixture.invalid/prepared", "Prepared", playbackLease = AutoCloseable { closes.incrementAndGet() })
                }, sessionProvider = { session })
                val episode = Episode("tt123456:1:2", "Second", 1, 2)
                val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
                prepared.updates().collect {}
                val foreground = repo.streams(MediaType.SERIES, "tt123456", episode.id).getOrThrow().first().streams.first()
                val dispatcher = QueuedDispatcher(); val parent = Job()
                var delivered: Playable? = null
                val pending = CoroutineScope(parent + dispatcher).launch {
                    delivered = when (path) {
                        "prepared" -> prepared.resolve(prepared.groups.first().streams.first())
                        "source" -> repo.resolve(foreground, episode)
                        "direct" -> repo.resolveDirectLink("https://fixture.invalid/direct", "Direct")
                        else -> repo.resolveMagnet("a".repeat(40), "Magnet")
                    }.getOrThrow()
                }
                dispatcher.next().run()
                allowReturn.complete(Unit)
                val returning = dispatcher.next()
                assertEquals(1, produced.get())
                if (cancelAtReturn) pending.cancel()
                returning.run()
                assertTrue(pending.isCompleted)
                if (cancelAtReturn) {
                    assertTrue(pending.isCancelled); assertNull(delivered)
                    prepared.close(); prepared.close()
                    assertEquals("$path undelivered return must release once", 1, closes.get())
                } else {
                    assertNotNull(delivered)
                    if (path == "prepared") assertNotNull(prepared.adopt())
                    prepared.close(); pending.cancel()
                    assertEquals("$path delivered lease belongs to its caller/player", 0, closes.get())
                    delivered!!.playbackLease!!.close()
                    assertEquals(1, closes.get())
                }
                parent.cancel()
            }
        }
    }

    @Test fun cancellationBeforeResolverReturnsClosesLateLeaseOnceAcrossBothCleanupBoundaries() = runBlocking {
        open().use { session ->
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            val closes = AtomicInteger()
            val repo = NativeCatalogRepository(playbackResolver = NativePlaybackResolver { _, _ ->
                withContext(NonCancellable) { entered.complete(Unit); release.await() }
                Playable("https://fixture.invalid/prepared", "Prepared", playbackLease = AutoCloseable { closes.incrementAndGet() })
            }, sessionProvider = { session })
            val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", Episode("tt123456:1:2", "Second", 1, 2)))
            prepared.updates().collect {}
            val pending = launch { prepared.resolve(prepared.groups.first().streams.first()) }
            withTimeout(2_000) { entered.await() }
            pending.cancel(); release.complete(Unit); withTimeout(2_000) { pending.join() }
            prepared.close()
            assertEquals(1, closes.get())
        }
    }

    @Test fun preparedEpisodeKeepsCurrentParentalAdmissionAcrossPresentationSync() = runBlocking {
        val transport = Transport()
        val runtime = Runtime(kids = true)
        VortxNativeSession.open(scope, "Owner", runtime, Store(), transport, true).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val viewer = repo.continueWatchingOwner()
            val next = Episode("tt123456:1:2", "Second", 1, 2)
            fun receive(avatar: String) {
                val before = session.read()
                val action = JSONObject().put("type", "merge_native_sync").put("document", before.state.getJSONObject("nativeSync"))
                val host = JSONObject().put("owner", JSONObject().put("avatar", avatar))
                session.dispatch(listOf(action), before.owner, host, notifyMutation = false)
                assertTrue(session.retainsPlaybackOwner(before.owner))
                assertFalse(session.accepts(before.owner))
            }
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", next))
            receive("one")
            preparation.updates().collect {}
            val warmed = preparation.groups.first().streams.first()
            val playable = preparation.resolve(warmed).getOrThrow()
            receive("two")
            requireNotNull(preparation.adopt())
            preparation.close()
            repo.beginPlaybackSession(playable.playbackContext, viewer).getOrThrow()
            // A new denial still evicts the earlier admission for this viewer.
            runtime.blockedMeta = true
            val denied = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", next))
            runCatching { denied.updates().collect {} }
            assertTrue(denied.groups.flatMap { it.streams }.isEmpty())
            denied.close()
            assertTrue(repo.beginPlaybackSession(playable.playbackContext, viewer).isFailure)
        }
    }

    @Test fun preparedSourcesDoNotRevokeForegroundAndAdoptWithoutProviderRefetch() = runBlocking {
        val transport = Transport()
        open(transport).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val first = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:1").getOrThrow().first().streams.first()
            val episode = Episode("tt123456:1:2", "Second", 1, 2)
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            preparation.updates().collect {}
            val warmed = preparation.groups.first().streams.first()
            val playable = preparation.resolve(warmed).getOrThrow()
            assertEquals(episode.id, playable.playbackContext!!.videoId)
            assertTrue(repo.resolve(first, Episode("tt123456:1:1", "First", 1, 1)).isSuccess)
            assertTrue("Warm rows are private until adopted", repo.resolve(warmed, episode).isFailure)
            val calls = transport.streamCalls.get()
            val adopted = requireNotNull(preparation.adopt())
            preparation.close()
            assertEquals(preparation.groups, adopted.groups)
            assertTrue("Adopted source menu resolves using retained bindings", repo.resolve(warmed, episode).isSuccess)
            assertTrue(repo.resolve(first).isFailure)
            assertEquals("Adoption and source menu do not refetch providers", calls, transport.streamCalls.get())
            assertNull("Preparation is consumed once", preparation.adopt())
        }
    }

    @Test fun gatedForegroundAndPreparedProviderLoadsAndResolversRemainIndependent() = runBlocking {
        val providerEntered = CountDownLatch(1); val providerRelease = CountDownLatch(1)
        val transport = Transport().also { it.beforeLoad = { input ->
            val request = input.getJSONObject("request")
            if (request.getString("resource") == "stream" && request.getString("id").endsWith(":1:1")) {
                providerEntered.countDown(); check(providerRelease.await(3, TimeUnit.SECONDS))
            }
        } }
        open(transport).use { session ->
            val resolveEntered = Channel<String>(Channel.UNLIMITED)
            val resolveRelease = CompletableDeferred<Unit>()
            val repo = NativeCatalogRepository(playbackResolver = NativePlaybackResolver { _, episode ->
                resolveEntered.send(episode!!.id); resolveRelease.await()
                Playable("https://fixture.invalid/${episode.id}", "Fixture")
            }, sessionProvider = { session })
            val pendingForeground = async(Dispatchers.Default) { repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:1") }
            try {
                assertTrue(providerEntered.await(2, TimeUnit.SECONDS))
                val episode = Episode("tt123456:1:2", "Second", 1, 2)
                val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
                withTimeout(2_000) { prepared.updates().collect {} }
                providerRelease.countDown()
                val outgoing = withTimeout(2_000) { pendingForeground.await().getOrThrow() }.first().streams.first()
                val foregroundResolve = async { repo.resolve(outgoing, Episode("tt123456:1:1", "First", 1, 1)) }
                val warmResolve = async { prepared.resolve(prepared.groups.first().streams.first()) }
                val entered = withTimeout(2_000) { setOf(resolveEntered.receive(), resolveEntered.receive()) }
                assertEquals(setOf("tt123456:1:1", "tt123456:1:2"), entered)
                resolveRelease.complete(Unit)
                assertTrue(foregroundResolve.await().isSuccess)
                assertTrue(warmResolve.await().isSuccess)
                prepared.close()
            } finally {
                providerRelease.countDown(); resolveRelease.complete(Unit); pendingForeground.cancelAndJoin(); resolveEntered.close()
            }
        }
    }

    @Test fun exactTicketRetirementCannotRevokeReplacementAndPreparedSlotsDoNotAccumulate() = runBlocking {
        open().use { session ->
            val owner = session.read().owner
            lateinit var oldTicket: java.util.UUID
            lateinit var currentTicket: java.util.UUID
            var pages = emptyList<VortxResourceSnapshot>()
            session.loadProviders("fixture-slot", owner, emptyList()) { update, ticket -> oldTicket = ticket; pages = update.pages }
            session.loadProviders("fixture-slot", owner, emptyList()) { update, ticket -> currentTicket = ticket; pages = update.pages }
            session.retireResourceSlot("fixture-slot", oldTicket)
            assertTrue(session.publish("fixture-slot", owner, pages, currentTicket) { true })
            session.retireResourceSlot("fixture-slot", currentTicket)
            assertTrue(runCatching { session.publish("fixture-slot", owner, pages, currentTicket) {} }.isFailure)
            val repo = repository(ConfigSource(account)) { session }
            repeat(5) {
                val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", Episode("tt123456:1:2", "Second", 1, 2)))
                prepared.updates().collect {}
                prepared.close()
            }
            val slots = VortxNativeSession::class.java.getDeclaredField("slots").also { it.isAccessible = true }
            assertEquals("Completed unique preparation slots must be retired", 0, (slots.get(session) as Map<*, *>).size)
        }
    }

    @Test fun preparedTargetRequiresFreshApprovedMetadataAndExactEpisodeCoordinates() = runBlocking {
        open().use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val prepared = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", Episode("tt123456:1:2", "Wrong coordinates", 9, 9)))
            assertTrue(runCatching { prepared.updates().collect {} }.isFailure)
            assertTrue(prepared.groups.isEmpty())
            assertNull(prepared.adopt())
            prepared.close()
        }
    }

    @Test fun rejectedPreparationRestoresOnlyItsExactForegroundAndNeverNewerState() = runBlocking {
        open().use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val first = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:1").getOrThrow().first().streams.first()
            val episode = Episode("tt123456:1:2", "Second", 1, 2)
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            preparation.updates().collect {}
            val warm = preparation.groups.first().streams.first()
            val adoption = requireNotNull(preparation.adopt())
            adoption.rollback(); adoption.rollback(); preparation.close()
            assertTrue(repo.resolve(first).isSuccess)
            assertTrue(repo.resolve(warm).isFailure)

            val another = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", episode))
            another.updates().collect {}
            val retired = requireNotNull(another.adopt())
            val newest = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:3").getOrThrow().first().streams.first()
            retired.rollback(); another.close()
            assertTrue(repo.resolve(newest).isSuccess)
            assertTrue(repo.resolve(first).isFailure)
        }
    }

    @Test fun preparationCloseAndOwnerABARejectLateNonCooperativeLeaseExactlyOnce() = runBlocking {
        for (changeOwner in listOf(false, true)) {
            open().use { session ->
                val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
                val closes = AtomicInteger()
                val repo = NativeCatalogRepository(playbackResolver = NativePlaybackResolver { _, _ ->
                    withContext(NonCancellable) { entered.complete(Unit); release.await() }
                    Playable("https://fixture.invalid/prepared", "Prepared", playbackLease = AutoCloseable { closes.incrementAndGet() })
                }, sessionProvider = { session })
                val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", Episode("tt123456:1:2", "Second", 1, 2)))
                preparation.updates().collect {}
                val pending = async { preparation.resolve(preparation.groups.first().streams.first()) }
                try {
                    withTimeout(2_000) { entered.await() }
                    if (changeOwner) {
                        session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), session.read().owner)
                        session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")), session.read().owner)
                    } else preparation.close()
                } finally {
                    // A failed switch must not strand the non-cancellable resolver inside runBlocking.
                    release.complete(Unit)
                }
                assertTrue(withTimeout(2_000) { pending.await() }.isFailure)
                assertFalse(preparation.isCurrent())
                assertNull(preparation.adopt())
                preparation.close(); preparation.close()
                assertEquals(1, closes.get())
            }
        }
    }

    @Test fun firstApprovedMetadataPublishesIndexerBeforeUnrelatedAddonLegsSettle() = runBlocking {
        val gate = CountDownLatch(1)
        val observed = CopyOnWriteArrayList<String>()
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, search ->
            assertEquals(1, search.season); assertEquals(2, search.episode)
            Result.success(listOf(release()))
        }
        val transport = Transport().also { it.beforeLoad = { input ->
            val resource = input.getJSONObject("request").getString("resource")
            val addon = input.getJSONArray("addons").getJSONObject(0).getString("transportUrl")
            if (resource == "stream" || addon == peerUrl) {
                check(gate.await(3, TimeUnit.SECONDS)) { "Synthetic provider gate expired" }
            }
        } }
        // Two metadata permits: one must remain available for the approved provider. Holding
        // both permits would test queue admission order instead of early indexer publication.
        open(transport, addonCount = 2).use { session ->
            val repo = repository(source) { session }
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) {
                repo.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect {
                    observed += "${it.loaded}/${it.total}:${it.groups.map(StreamGroup::addon)}"
                    updates.send(it)
                }
            }
            try {
                val early = try { withTimeout(1_000) {
                    var update = updates.receive()
                    while (update.groups.none { it.addon == "direct" }) update = updates.receive()
                    update
                } } catch (timeout: kotlinx.coroutines.TimeoutCancellationException) {
                    throw AssertionError("No early indexer; calls=${source.calls.get()}, updates=$observed", timeout)
                }
                assertFalse("Indexer completion must not terminalize pending add-ons", early.terminal)
                assertTrue(early.loaded < early.total)
                assertEquals(1, source.calls.get())
                val direct = early.groups.single().streams.single()
                assertNotNull(direct.nativePlaybackToken)
                assertEquals("tt123456:1:2", repo.resolve(direct, Episode("tt123456:1:2", "Second", 1, 2))
                    .getOrThrow().playbackContext!!.videoId)
                gate.countDown()
                withTimeout(2_000) { pending.await() }
                val final = generateSequence { updates.tryReceive().getOrNull() }.last()
                assertTrue(final.terminal)
                assertEquals(listOf("addon.invalid", "peer1.invalid", "direct"), final.groups.map(StreamGroup::addon))
                assertEquals(direct.nativePlaybackToken, final.groups.last().streams.single().nativePlaybackToken)
            } finally {
                gate.countDown(); pending.cancelAndJoin(); updates.close()
            }
        }
    }

    @Test fun indexerFailureSettlesOnceWithoutDroppingSuccessfulProviders() = runBlocking {
        val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
        val indexerStarted = CountDownLatch(1)
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> entered.complete(Unit); indexerStarted.countDown(); release.await(); throw IllegalStateException("Synthetic indexer failure") }
        val transport = Transport().also { it.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "stream") {
            check(indexerStarted.await(2, TimeUnit.SECONDS))
        } } }
        open(transport).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
            }
            try {
                withTimeout(1_000) { entered.await() }
                val partial = withTimeout(1_000) {
                    var update = updates.receive()
                    while (update.groups.isEmpty()) update = updates.receive()
                    update
                }
                assertFalse(partial.terminal); assertFalse(partial.selectionReady)
                release.complete(Unit); withTimeout(2_000) { pending.await() }
                val remaining = generateSequence { updates.tryReceive().getOrNull() }.toList()
                assertEquals(1, remaining.count { it.terminal })
                assertEquals(listOf("addon.invalid"), remaining.last().groups.map(StreamGroup::addon))
                assertEquals(1, source.calls.get())
            } finally { release.complete(Unit); pending.cancelAndJoin(); updates.close() }
        }
    }

    @Test fun configuredIndexerCannotBeSkippedByStreamsArrivingBeforeMetadata() = runBlocking {
        val metaGate = CountDownLatch(1)
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> Result.success(listOf(release())) }
        val transport = Transport().also { it.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "meta") {
            check(metaGate.await(3, TimeUnit.SECONDS))
        } } }
        open(transport).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
            }
            try {
                val preMetadata = withTimeout(1_000) { updates.receive() }
                assertEquals(listOf("addon.invalid"), preMetadata.groups.map(StreamGroup::addon))
                assertFalse("Configured contributor is pending even before its metadata admission", preMetadata.selectionReady)
                assertFalse(preMetadata.terminal); assertEquals(0, source.calls.get())
                metaGate.countDown(); withTimeout(2_000) { pending.await() }
                val remaining = generateSequence { updates.tryReceive().getOrNull() }.toList()
                assertEquals(1, remaining.count { it.terminal })
                assertEquals(listOf("addon.invalid", "direct"), remaining.last().groups.map(StreamGroup::addon))
                assertEquals(1, source.calls.get())
            } finally { metaGate.countDown(); pending.cancelAndJoin(); updates.close() }
        }
    }

    @Test fun emptyAndDisabledConfigurationsKeepFastPathAndLateEnableNeedsFreshRequest() = runBlocking {
        for (initial in listOf(emptyList(), listOf(config("disabled", enabled = false)))) {
            val metaGate = CountDownLatch(1)
            val source = ConfigSource(account).also { it.configs = initial }
            source.search = { _, _, _ -> Result.success(listOf(release())) }
            val transport = Transport().also { it.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "meta") {
                check(metaGate.await(3, TimeUnit.SECONDS))
            } } }
            open(transport).use { session ->
                val repo = repository(source) { session }
                val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
                val pending = async(Dispatchers.Default) {
                    repo.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
                }
                try {
                    val early = withTimeout(1_000) { updates.receive() }
                    assertTrue("No configured participant must retain stream-settled fast selection", early.selectionReady)
                    assertFalse(early.terminal); assertEquals(listOf("addon.invalid"), early.groups.map(StreamGroup::addon))
                    source.configs = listOf(config("direct")); source.revision++
                    metaGate.countDown(); withTimeout(2_000) { pending.await() }
                    assertEquals(0, source.calls.get())
                    assertTrue(generateSequence { updates.tryReceive().getOrNull() }.all { update -> update.groups.none { it.addon == "direct" } })
                    val fresh = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow()
                    assertEquals(listOf("addon.invalid", "direct"), fresh.map(StreamGroup::addon)); assertEquals(1, source.calls.get())
                } finally { metaGate.countDown(); pending.cancelAndJoin(); updates.close() }
            }
        }
    }

    @Test fun blockedCurrentMetadataCannotLaunchFromSameOwnerWarmCache() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> Result.success(listOf(release())) }
        val runtime = Runtime(kids = true)
        val transport = Transport()
        VortxNativeSession.open(scope, "Owner", runtime, Store(), transport, true).use { session ->
            val repo = repository(source) { session }
            repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow()
            assertEquals(1, source.calls.get()); source.calls.set(0)
            runtime.blockedMeta = true
            val gate = CountDownLatch(1)
            transport.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "meta") {
                check(gate.await(3, TimeUnit.SECONDS))
            } }
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) { runCatching {
                repo.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
            } }
            try {
                withTimeout(1_000) { updates.receive() }
                assertEquals("Pending parental metadata must not authorize from cache", 0, source.calls.get())
                gate.countDown()
                assertTrue(withTimeout(2_000) { pending.await() }.isFailure)
                assertEquals(0, source.calls.get())
                assertTrue(generateSequence { updates.tryReceive().getOrNull() }.all { update -> update.groups.none { it.addon == "direct" } })
            } finally { gate.countDown(); pending.cancelAndJoin(); updates.close() }
        }
    }

    @Test fun capturedNullScopeNeverRetargetsWhenProfileBecomesAvailableDuringMetadata() = runBlocking {
        val source = ConfigSource(account).also { it.profile = null; it.configs = listOf(config("direct")) }
        val transport = Transport().also { it.beforeLoad = { source.profile = "owner" } }
        open(transport).use { session ->
            assertEquals(listOf("addon.invalid"), repository(source) { session }.streams(MediaType.SERIES, "tt123456", "tt123456:1:2")
                .getOrThrow().map(StreamGroup::addon))
            assertEquals(0, source.calls.get())
        }
    }

    @Test fun callerCancellationRetiresIndexerAndPendingNativeBridgesWithoutTerminal() = runBlocking {
        val entered = CompletableDeferred<Unit>(); val retired = CompletableDeferred<Unit>()
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> entered.complete(Unit); try { awaitCancellation() } finally { retired.complete(Unit) } }
        val gate = CountDownLatch(1)
        val transport = Transport().also { it.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "stream") {
            check(gate.await(3, TimeUnit.SECONDS))
        } } }
        open(transport).use { session ->
            val terminals = AtomicInteger()
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect {
                    if (it.terminal) terminals.incrementAndGet()
                }
            }
            try {
                withTimeout(1_000) { entered.await() }
                val cancellations = transport.cancelCalls.get()
                withTimeout(1_000) { pending.cancelAndJoin(); retired.await() }
                assertTrue(pending.isCancelled); assertEquals(0, terminals.get())
                assertTrue("Pending provider bridge must be cancelled", transport.cancelCalls.get() > cancellations)
            } finally { gate.countDown(); pending.cancelAndJoin() }
        }
    }

    @Test fun independentIndexerCancellationTerminatesInsteadOfStrandingCoordinator() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> throw CancellationException("Synthetic contributor cancellation") }
        open().use { session ->
            val terminals = AtomicInteger()
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect {
                    if (it.terminal) terminals.incrementAndGet()
                }
            }
            try {
                try { withTimeout(1_000) { pending.await() }; fail("Contributor cancellation must propagate") }
                catch (cancelled: CancellationException) {
                    assertFalse("Cancellation must not be an unreported contributor timeout", cancelled is kotlinx.coroutines.TimeoutCancellationException)
                }
                assertTrue(pending.isCancelled); assertEquals(0, terminals.get()); assertEquals(1, source.calls.get())
            } finally { pending.cancelAndJoin() }
        }
    }

    @Test fun ownerProfileAndAccountABARetireOldIndexerBeforePublishingReplacementBindings() = runBlocking {
        for (transition in listOf("profile", "account")) {
            val entered = CompletableDeferred<Unit>(); val unblock = CompletableDeferred<Unit>()
            val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
            source.search = { _, _, _ ->
                if (source.calls.get() == 1) { entered.complete(Unit); withContext(NonCancellable) { unblock.await() } }
                Result.success(listOf(release()))
            }
            open().use { first -> open().use { second -> open().use { replacement ->
                var mounted = first
                val repo = repository(source) { mounted }
                val stale = async(Dispatchers.Default) { repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2") }
                try {
                    withTimeout(1_000) { entered.await() }
                    if (transition == "profile") {
                        first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                        source.profile = "guest"
                        first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")))
                        source.profile = "owner"
                    } else {
                        mounted = second; source.owner = DebridOwnerToken(DebridOwnerScope.Account("other"), 2)
                        mounted = replacement; source.owner = DebridOwnerToken(DebridOwnerScope.Account(account), 3)
                        first.close()
                    }
                    unblock.complete(Unit)
                    assertTrue("Old $transition A→B→A request must fail", withTimeout(2_000) { stale.await() }.isFailure)
                    val fresh = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().last().streams.single()
                    assertTrue(repo.resolve(fresh).isSuccess)
                } finally { unblock.complete(Unit); stale.cancelAndJoin() }
            } } }
        }
    }

    @Test fun restoredConfigurationWithNewRevisionCannotAdmitOldIndexerResult() = runBlocking {
        val entered = CompletableDeferred<Unit>(); val unblock = CompletableDeferred<Unit>()
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> entered.complete(Unit); unblock.await(); Result.success(listOf(release())) }
        open().use { session ->
            val pending = async(Dispatchers.Default) { repository(source) { session }.streams(MediaType.SERIES, "tt123456", "tt123456:1:2") }
            try {
                withTimeout(1_000) { entered.await() }
                val original = source.configs
                source.configs = listOf(config("other")); source.revision++
                source.configs = original; source.revision++
                unblock.complete(Unit)
                assertEquals(listOf("addon.invalid"), withTimeout(2_000) { pending.await() }.getOrThrow().map(StreamGroup::addon))
                assertEquals(1, source.calls.get())
            } finally { unblock.complete(Unit); pending.cancelAndJoin() }
        }
    }

    @Test fun blockedFirstMetadataWaitsForLaterApprovedExactEpisode() = runBlocking {
        val metaGate = CountDownLatch(1); val streamGate = CountDownLatch(1)
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, query ->
            assertEquals("Fixture", query.title); assertEquals(1, query.season); assertEquals(2, query.episode)
            Result.success(listOf(release()))
        }
        val transport = Transport().also {
            it.beforeLoad = { input ->
                val resource = input.getJSONObject("request").getString("resource")
                val addon = input.getJSONArray("addons").getJSONObject(0).getString("transportUrl")
                if (resource == "stream") check(streamGate.await(3, TimeUnit.SECONDS))
                else if (addon == peerUrl) check(metaGate.await(3, TimeUnit.SECONDS))
            }
            it.contentOverride = { request, addon ->
                if (request.getString("resource") == "meta" && addon != peerUrl) JSONObject().put("meta", JSONObject()
                    .put("id", request.getString("id")).put("type", request.getString("type")).put("name", "Blocked")) else null
            }
        }
        open(transport, kids = true, addonCount = 2).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
            }
            try {
                val blocked = withTimeout(1_000) { updates.receive() }
                assertTrue(blocked.groups.isEmpty()); assertEquals(0, source.calls.get())
                metaGate.countDown()
                val approved = withTimeout(1_000) {
                    var update = updates.receive()
                    while (update.groups.none { it.addon == "direct" }) update = updates.receive()
                    update
                }
                assertFalse(approved.terminal); assertEquals(1, source.calls.get())
                streamGate.countDown(); withTimeout(2_000) { pending.await() }
                assertEquals(1, generateSequence { updates.tryReceive().getOrNull() }.count { it.terminal })
            } finally { metaGate.countDown(); streamGate.countDown(); pending.cancelAndJoin(); updates.close() }
        }
    }

    @Test fun malformedMetadataPeerCannotDiscardFastIndexerOrFinalRegistryOrder() = runBlocking {
        val gate = CountDownLatch(1)
        val malformedReplies = AtomicInteger()
        val source = ConfigSource(account).also { it.configs = listOf(config("first"), config("failed"), config("last")) }
        source.search = { config, _, _ ->
            if (config.id == "failed") Result.failure(IllegalStateException("Synthetic failed indexer"))
            else Result.success(listOf(release(config.name)))
        }
        val transport = Transport().also {
            it.beforeLoad = { input -> if (input.getJSONObject("request").getString("resource") == "stream") {
                check(gate.await(3, TimeUnit.SECONDS))
            } }
            it.contentOverride = { request, addon ->
                if (request.getString("resource") == "meta" && addon == peerUrl) {
                    malformedReplies.incrementAndGet()
                    JSONObject().put("meta", JSONObject().put("id", "wrong-title").put("type", "series").put("name", "Malformed"))
                } else null
            }
        }
        open(transport, addonCount = 2).use { session ->
            val updates = Channel<com.vortx.android.data.StreamLoadUpdate>(Channel.UNLIMITED)
            val pending = async(Dispatchers.Default) {
                repository(source) { session }.streamUpdates(MediaType.SERIES, "tt123456", "tt123456:1:2").collect { updates.send(it) }
            }
            try {
                val early = withTimeout(1_000) {
                    var update = updates.receive()
                    while (update.groups.none { it.addon == "last" }) update = updates.receive()
                    update
                }
                assertEquals(listOf("first", "last"), early.groups.map(StreamGroup::addon)); assertFalse(early.terminal)
                gate.countDown(); withTimeout(2_000) { pending.await() }
                val final = generateSequence { updates.tryReceive().getOrNull() }.last()
                assertTrue(final.terminal)
                assertEquals(1, malformedReplies.get())
                assertEquals(listOf("addon.invalid", "peer1.invalid", "first", "last"), final.groups.map(StreamGroup::addon))
                assertEquals(3, source.calls.get())
            } finally { gate.countDown(); pending.cancelAndJoin(); updates.close() }
        }
    }

    @Test fun auxiliaryPublicationDefersOnlyEvolvingReceiptNotReplacedSlot() = runBlocking {
        open(addonCount = 2).use { session ->
            val owner = session.read().owner
            val request = VortxResourceRequest(VortxResourceRequest.Resource.META, "series", "tt123456")
            val legs = listOf("addon", "peer1").map { name -> NativeProviderLeg(request,
                VortxResourceAddon("https://$name.invalid/manifest.json", "https://$name.invalid/manifest.json")) }
            val receipts = mutableListOf<Pair<NativeProviderUpdate, java.util.UUID>>()
            session.loadProviders("streams", owner, legs) { update, ticket -> receipts += update to ticket }
            val (older, ticket) = receipts.first(); val latest = receipts.last().first
            assertNull(session.publishIfLatestReceipt("streams", owner, older.pages, ticket) { "outdated" })
            assertEquals("latest", session.publishIfLatestReceipt("streams", owner, latest.pages, ticket) { "latest" })
            // A first-result collector can finish before the coordinator checks the final receipt.
            session.retireResourceSlot("streams", ticket)
            var cancelled: Throwable? = null
            launch(start = CoroutineStart.UNDISPATCHED) {
                cancel()
                cancelled = runCatching {
                    session.publishIfLatestReceipt("streams", owner, latest.pages, ticket) { "retired" }
                }.exceptionOrNull()
            }.join()
            assertTrue("Expected collector cancellation, got $cancelled", cancelled is CancellationException)
            session.loadProviders("streams", owner, emptyList()) { _, _ -> }
            val replaced = runCatching {
                session.publishIfLatestReceipt("streams", owner, latest.pages, ticket) { "replaced" }
            }.exceptionOrNull()
            assertTrue(replaced is IllegalStateException && replaced !is CancellationException)
        }
    }

    @Test fun productionNativeFactoryInjectsCapturedSecureIndexerStore() {
        // The runtime cases below prove repository behavior; this separate source contract makes
        // the real application factory mandatory, rather than passing only injected test instances.
        val relative = "android/app/src/main/kotlin/com/vortx/android/VortXApplication.kt"
        val application = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { File(it, relative) }.firstOrNull(File::isFile)
            ?: error("Actual application factory source is unavailable")
        val factory = application.readText().substringAfter("private val nativeRepository: NativeCatalogRepository by lazy", "")
            .substringBefore("override fun onCreate()").filterNot(Char::isWhitespace)
            .replace(Regex(",(?=[)}])"), "") // Kotlin trailing commas do not change the wiring contract.
        assertTrue("Native factory must inject the production aggregator", factory.contains("nzbSourceAggregator=run{valkeys=DebridKeys(this)"))
        assertTrue("Secure indexer origin/profile/lifecycle must match settings", factory.contains(
            "NzbIndexerStore(this,keys::ownerToken,{ProfileStore.sharedOrNull()?.active?.id},keys::mutateCurrentOwner)"))
        assertTrue(factory.contains("NzbSourceAggregator("))
        assertFalse("Unavailable profile must not retarget to owner", factory.contains("UserProfile.OWNER_ID"))
        assertFalse("Fallback profile helper must not authorize indexers", factory.contains("ProfileStore.sharedOrNull()?.activeProfileId"))
        val injection = factory.indexOf("nzbSourceAggregator=")
        val trailingSession = factory.indexOf("}){nativeAccounts.session()}}")
        assertTrue("Captured store injection must precede the native session closure", injection >= 0 && trailingSession > injection)
        val context = File(application.parentFile, "engine/NativeCatalogRepository.kt").readText()
            .substringAfter("private fun sourceContext(", "").substringBefore("override fun openSourcePreparation(")
            .filterNot(Char::isWhitespace)
        assertTrue("Capture the indexer scope inside the session's atomic read",
            context.contains("valsession=session()returnsession.withCurrentRead{read->check(sessionProvider()===session)") &&
                context.contains("SourceContext(session,read,type,id,episodeId,episode,") &&
                context.contains(".also{check(sessionProvider()===session)"))
        val session = File(application.parentFile, "engine/VortxNativeSession.kt").readText()
            .filterNot(Char::isWhitespace)
        assertTrue("The session must hold ownership and reject retired state throughout capture",
            session.contains("@Synchronizedinternalfun<T>withCurrentRead(action:(VortxNativeRead)->T):T{" +
                "check(!closed&&!requiresRecovery())") && session.substringAfter("fun<T>withCurrentRead(", "")
                .substringBefore("@Synchronized").contains("returnaction(read())"))
    }

    @Test fun emptyDisabledAndExplicitNullScopeNeverSearchOrRetarget() = runBlocking {
        val source = ConfigSource(account); val aggregator = source.aggregator(); val search = NzbSearch("Fixture")
        assertTrue(aggregator.aggregate(search).groups.isEmpty())
        source.configs = listOf(config("disabled", false))
        assertTrue(aggregator.aggregate(search).groups.isEmpty())
        source.configs = listOf(config("enabled")); source.search = { _, _, _ -> Result.success(listOf(release())) }
        assertTrue(aggregator.aggregate(search, null).groups.isEmpty())
        assertEquals(0, source.calls.get())
        val owner = VortxNativeOwner(scope, "owner", 0)
        assertNotNull(aggregator.captureNativeScope(owner))
        source.profile = null
        assertNull("Unknown/unprojected roster has no indexer scope", aggregator.captureNativeScope(owner))
        assertTrue(aggregator.aggregate(search).groups.isEmpty())
        assertEquals(0, source.calls.get())
        source.profile = "guest"; assertNull(aggregator.captureNativeScope(owner))
        source.profile = "owner"; source.owner = DebridOwnerToken(DebridOwnerScope.Account("other"), 2)
        assertNull(aggregator.captureNativeScope(owner))
    }

    @Test fun actualAggregatorRetainsConfiguredOrderAndIsolatesFailedIndexer() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("first"), config("failed"), config("last")) }
        source.search = { config, _, _ -> if (config.id == "failed") throw IllegalStateException("synthetic failure") else Result.success(listOf(release(config.id))) }
        val result = source.aggregator().aggregate(NzbSearch("Fixture"))
        assertEquals(listOf("first", "last"), result.groups.map(StreamGroup::addon))
        assertTrue(result.groups.all { it.streams.single().url == null && it.streams.single().nzbUrl != null })
    }

    @Test fun queryRequiresExactMetadataAndEpisode() {
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(Episode("tt123456:1:2", "Second", 1, 2)))
        val search = nativeNzbSearch(detail, MediaType.SERIES, detail.id, "tt123456:1:2")!!
        assertEquals(1, search.season); assertEquals(2, search.episode)
        assertNull(nativeNzbSearch(detail, MediaType.SERIES, "other", "tt123456:1:2"))
        assertNull(nativeNzbSearch(detail, MediaType.SERIES, detail.id, "missing"))
        assertNull(nativeNzbSearch(detail.copy(videos = detail.videos + detail.videos), MediaType.SERIES, detail.id, "tt123456:1:2"))
        assertEquals(2024, nativeNzbSearch(MetaDetail("tt123456", MediaType.MOVIE, "Fixture", releaseInfo = "2024"), MediaType.MOVIE, "tt123456", null)!!.year)
    }

    @Test fun serverEpisodeRequiresAnUnambiguousSlotAndAnAgreeingExplicitIdentity() {
        val ep = Episode("tt123456:1:2", "Second", 1, 2)
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(ep))
        assertEquals(ep, detail.serverEpisode(ep.id))
        val opaque = ep.copy(id = "opaque-video")
        assertEquals(opaque, detail.copy(videos = listOf(opaque)).serverEpisode(opaque.id))
        val tmdb = ep.copy(id = "tmdb:9876:1:2")
        assertEquals(tmdb, detail.copy(id = "tmdb:9876", videos = listOf(tmdb)).serverEpisode(tmdb.id))
        for (target in listOf("", " ", detail.id, "tt123456:1:3", "tt123456:2:2", "tt999999:1:2",
            "tt123456:1:bad", "tt123456:1:2:3", "tt123456:1:2 ", "tt123456:1:999999999999999")) {
            assertNull(detail.copy(videos = listOf(ep.copy(id = target))).serverEpisode(target))
        }
        assertNull(detail.copy(videos = listOf(ep, opaque)).serverEpisode(ep.id))
        assertNull(detail.copy(videos = listOf(ep, ep.copy(episode = 3))).serverEpisode(ep.id))
    }

    @Test fun onlyAnExplicitUnambiguousSeasonZeroCanReachTheServerResolver() = runBlocking {
        val special = Episode("tt123456:0:2", "Special", 0, 2)
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(special))
        val tmdb = special.copy(id = "tmdb:9876:0:2")
        assertEquals(tmdb, detail.copy(id = "tmdb:9876", videos = listOf(tmdb)).serverEpisode(tmdb.id))
        for (invalid in listOf(special.copy(id = "opaque"), special.copy(id = "tt123456:00:2"),
            special.copy(id = "tt123456:0:02"), special.copy(id = "tt123456:1:2"),
            special.copy(id = "tt999999:0:2"), special.copy(hasExplicitSeason = false),
            special.copy(hasExplicitEpisode = false), special.copy(id = "tt123456:0:0", episode = 0))) {
            assertNull(detail.copy(videos = listOf(invalid)).serverEpisode(invalid.id))
        }
        assertNull(detail.copy(videos = listOf(special, special.copy(id = "other"))).serverEpisode(special.id))
        open().use { session ->
            val repo = repository(ConfigSource(account)) { session }
            var requested = 0
            repo.mediaServerStreams(detail, special.id) { id, season, episode, _, _ ->
                assertEquals("tt123456", id)
                assertEquals(0, season)
                assertEquals(2, episode)
                requested++
                emptyList()
            }.collect {}
            assertEquals(1, requested)
            val absent = detail.copy(videos = listOf(special.copy(hasExplicitSeason = false)))
            var groups = emptyList<StreamGroup>()
            repo.mediaServerStreams(absent, special.id) { _, _, _, _, _ -> error("Missing season") }
                .collect { groups = it.groups }
            assertTrue(groups.flatMap { it.streams }.any { !it.isMediaServer })
        }
    }

    @Test fun contradictoryEpisodeSkipsPrivateLookupButKeepsOrdinarySources() = runBlocking {
        val ep = Episode("tt123456:1:2", "Third", 1, 3)
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(ep))
        open().use { session ->
            val repo = repository(ConfigSource(account)) { session }
            var groups = emptyList<StreamGroup>()
            repo.mediaServerStreams(detail, ep.id) { _, _, _, _, _ -> error("Contradictory lookup") }
                .collect { groups = it.groups }
            assertTrue(groups.flatMap { it.streams }.any { !it.isMediaServer })
            assertTrue(groups.all { group -> group.streams.none(StreamSource::isMediaServer) })
        }
    }

    @Test fun serverRowsRequireActualForegroundBindingOwnerEpisodeAndUnchangedIdentity() = runBlocking {
        val ep = Episode("tt123456:1:2", "Second", 1, 2)
        val detail = MetaDetail("tt123456", MediaType.SERIES, "Fixture", videos = listOf(ep))
        val config = MediaServerConfig(MediaServerKind.JELLYFIN, "https://server.invalid", "fixture-secret", "me",
            java.util.UUID.randomUUID(), "Server", emptyList())
        val hit = MediaServerHit(config.kind, "file", "Episode", "episode", null, 720,
            "https://server.invalid/Videos/file/stream?static=true", config.id, config.displayName, null, null)
        var current = true
        val selection = MediaServerSelection(config, hit, { current }, {})
        open().use { session ->
            val repo = repository(ConfigSource(account)) { session }
            var groups = emptyList<StreamGroup>()
            repo.mediaServerStreams(detail, ep.id) { id, season, episode, _, _ ->
                assertEquals("tt123456", id)
                assertEquals(1, season)
                assertEquals(2, episode)
                listOf(selection)
            }.collect { groups = it.groups }
            val rows = groups.flatMap { it.streams }
            val server = rows.single { it.isMediaServer }
            val addon = rows.first { !it.isMediaServer }
            assertNotNull(server.nativePlaybackToken)
            val candidates = listOf(addon, selection.row, server.copy(id = "other"),
                server.copy(nativePlaybackToken = addon.nativePlaybackToken),
                addon.copy(nativePlaybackToken = server.nativePlaybackToken), server)
            val copies = repo.currentServerCopies(detail.id, ep, candidates)
            assertTrue(copies.single() === server)
            assertTrue(repo.currentServerCopies("other", ep, candidates).isEmpty())
            assertTrue(repo.currentServerCopies(detail.id, null, candidates).isEmpty())
            assertTrue(repo.currentServerCopies(detail.id, ep.copy(id = "other"), candidates).isEmpty())
            assertTrue(repo.currentServerCopies(detail.id, ep.copy(season = 9), candidates).isEmpty())
            assertTrue(repo.currentServerCopies(detail.id, ep.copy(episode = 9), candidates).isEmpty())
            assertTrue(repo.resolve(selection.row, ep).isFailure)
            assertTrue(repo.resolve(server.copy(id = "other"), ep).isFailure)
            assertTrue(repo.resolve(server.copy(nativePlaybackToken = addon.nativePlaybackToken), ep).isFailure)
            assertTrue(repo.resolve(addon.copy(nativePlaybackToken = server.nativePlaybackToken), ep).isFailure)
            assertTrue(repo.resolve(server, ep.copy(id = "other")).isFailure)
            assertTrue(repo.resolve(server, null).isFailure)
            assertTrue(repo.resolve(server, ep.copy(season = 9)).isFailure)
            assertTrue(repo.resolve(server, ep.copy(episode = 9)).isFailure)
            assertTrue(repo.resolveForDownload(server, ep).isFailure)
            val playable = repo.resolveExplicitPick(server, ep).getOrThrow()
            assertEquals(ep.id, playable.playbackContext!!.videoId)
            assertTrue(playable.playbackLease is MediaServerPlayback)
            assertTrue(playable.providerIsCurrent())
            assertFalse(playable.url.contains(config.apiKey))
            assertNull(repo.resolve(addon, ep).getOrThrow().playbackLease)
            current = false
            assertTrue(repo.currentServerCopies(detail.id, ep, candidates).isEmpty())
            assertFalse(playable.providerIsCurrent())
            assertTrue(repo.resolve(server, ep).isFailure)
            playable.playbackLease!!.close()
            current = true
            repo.streams(detail.type, detail.id, ep.id).getOrThrow()
            assertTrue(repo.currentServerCopies(detail.id, ep, candidates).isEmpty())
            assertTrue(repo.resolve(server, ep).isFailure)
        }
        open(kids = true).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            repo.mediaServerStreams(detail, ep.id) { _, _, _, _, _ -> error("Kids lookup forbidden") }
                .collect { assertTrue(it.groups.all { group -> group.streams.none(StreamSource::isMediaServer) }) }
        }
    }

    @Test fun retryFailedAddonAndIndexerKeepsOriginalRowsAndOnlyRepeatsTheChosenSearch() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("one"), config("two")) }
        val queries = CopyOnWriteArrayList<Pair<String, NzbSearch>>()
        var broken = true
        source.search = { config, _, search ->
            queries += config.id to search
            if (broken && config.id == "one") Result.failure(NzbFailure.Transport)
            else Result.success(listOf(release().copy(enclosureUrl = "https://fixture.invalid/${config.id}")))
        }
        val transport = Transport()
        val requests = CopyOnWriteArrayList<String>()
        transport.beforeLoad = { input ->
            requests += input.getJSONObject("request").getString("resource") + input.getJSONArray("addons")
                .getJSONObject(0).getString("transportUrl")
        }
        transport.fails = { broken && it != peerUrl }
        open(transport, addonCount = 2).use { session ->
            val repo = repository(source) { session }
            val episode = Episode("tt123456:1:2", "Second", 1, 2)
            val original = repo.streamUpdates(MediaType.SERIES, "tt123456", episode.id).last()
            val publication = requireNotNull(original.sourcePublicationId)
            val notices = repo.sourceFailures(publication)
            assertEquals(2, notices.size)
            assertEquals(listOf("peer1.invalid", "two"), original.groups.map { it.addon })
            val peer = original.groups.first().streams.single()
            val other = original.groups.last().streams.single()
            assertTrue(other.measurement is SourceMeasurement.Nzb)
            assertEquals(4, requests.size)
            assertEquals(2, queries.size)
            val addon = notices.single { !it.indexer }
            val indexer = notices.single { it.indexer }
            assertNull(repo.retrySource(publication, addon) { false })
            assertNull(repo.retrySource(publication, indexer) { false })
            assertEquals(4, requests.size)
            assertEquals(2, queries.size)
            broken = false
            val first = requireNotNull(repo.retrySource(publication, indexer) { true })
            assertEquals(4, requests.size)
            assertEquals(3, queries.size)
            assertEquals(queries.first { it.first == "one" }, queries.last())
            assertEquals(listOf("peer1.invalid", "one", "two"), first.groups.map { it.addon })
            assertEquals(listOf(addon), repo.sourceFailures(publication))
            assertNull(repo.retrySource(publication, indexer) { true })
            val final = requireNotNull(repo.retrySource(publication, addon) { true })
            assertEquals(3, queries.size)
            assertEquals(5, requests.size)
            assertEquals("streamhttps://addon.invalid/manifest.json", requests.last())
            assertEquals(listOf("addon.invalid", "peer1.invalid", "one", "two"), final.groups.map { it.addon })
            assertSame(peer, final.groups[1].streams.single())
            assertSame(other, final.groups[3].streams.single())
            for (group in final.groups) {
                val row = group.streams.single()
                val playback = repo.resolve(row, episode).getOrThrow().playbackContext!!
                assertEquals(episode.id, playback.videoId)
                assertEquals("tt123456", playback.contentId)
            }
            assertTrue(repo.sourceFailures(publication).isEmpty())
        }
    }

    @Test fun allFailedRetainsErrorAndRecoversWithoutReloadingMetadata() = runBlocking {
        val transport = Transport().also { it.failStreams = true }
        open(transport).use { session ->
            val repo = repository(ConfigSource(account)) { session }
            val error = repo.streams(MediaType.MOVIE, "tt123456").exceptionOrNull() as SourceLookupFailed
            val notice = repo.sourceFailures(error.publication).single()
            assertNull(repo.retrySource(error.publication, notice) { true })
            assertEquals(listOf(notice), repo.sourceFailures(error.publication))
            transport.failStreams = false
            val result = requireNotNull(repo.retrySource(error.publication, notice) { true })
            assertEquals(3, transport.streamCalls.get())
            assertTrue(repo.resolve(result.groups.single().streams.single()).isSuccess)
            assertTrue(repo.sourceFailures(error.publication).isEmpty())
        }
    }

    @Test fun lateCancellationOrChangedViewerAtDeliveryCannotLoseOrStealTheOriginalSlot() = runBlocking {
        for (change in listOf("cancel", "offline", "revision", "owner", "profile", "account-return")) {
            val source = ConfigSource(account).also { it.configs = listOf(config("one")) }
            source.search = { _, _, _ -> Result.failure(NzbFailure.Transport) }
            open().use { session ->
                val repo = repository(source) { session }
                val original = repo.streamUpdates(MediaType.MOVIE, "tt123456").last()
                val publication = requireNotNull(original.sourcePublicationId)
                val notice = repo.sourceFailures(publication).single()
                val peer = original.groups.single().streams.single()
                val finish = CompletableDeferred<Unit>()
                source.search = { _, _, _ -> finish.await(); Result.success(listOf(release())) }
                val dispatcher = QueuedDispatcher()
                var online = true
                var accepted: NativeCatalogRepository.SourceRetryResult? = null
                val pending = launch(dispatcher) {
                    accepted = repo.retrySource(publication, notice) { online }
                }
                dispatcher.next().run()
                finish.complete(Unit)
                val returning = dispatcher.next()
                when (change) {
                    "cancel" -> pending.cancel()
                    "offline" -> online = false
                    "revision" -> source.revision++
                    "owner" -> source.owner = source.owner.copy(generation = 2)
                    "profile" -> source.profile = "guest"
                    "account-return" -> com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
                }
                returning.run()
                assertTrue(pending.isCompleted)
                assertNull(change, accepted)
                if (change == "cancel" || change == "offline") {
                    assertEquals(listOf(notice), repo.sourceFailures(publication))
                    assertTrue(repo.resolve(peer).isSuccess)
                    val retried = requireNotNull(repo.retrySource(publication, notice) { true })
                    assertEquals(3, source.calls.get())
                    assertSame(peer, retried.groups.first().streams.single())
                    assertNotNull(retried.groups.last().streams.single().sourceInstallation)
                    assertEquals(1, retried.added)
                    assertTrue(repo.sourceFailures(publication).isEmpty())
                } else {
                    assertNull(repo.retrySource(publication, notice) { true })
                    assertEquals(2, source.calls.get())
                }
            }
        }
    }

    @Test fun onePendingRetryCannotDuplicatePublishAcrossRefreshOrUseAChangedIndexer() = runBlocking {
        for (change in listOf("refresh", "profile", "owner", "revision", "offline", "cancel")) {
            val source = ConfigSource(account).also { it.configs = listOf(config("one")) }
            source.search = { _, _, _ -> Result.failure(NzbFailure.Transport) }
            open().use { session ->
                val repo = repository(source) { session }
                val original = repo.streamUpdates(MediaType.MOVIE, "tt123456").last()
                val publication = requireNotNull(original.sourcePublicationId)
                val notice = repo.sourceFailures(publication).single()
                val started = CompletableDeferred<Unit>()
                val finish = CompletableDeferred<Unit>()
                var online = true
                source.search = { _, _, _ ->
                    started.complete(Unit)
                    withContext(NonCancellable) { finish.await() }
                    Result.success(listOf(release()))
                }
                val retry = async { repo.retrySource(publication, notice) { online } }
                try {
                    withTimeout(3_000) { started.await() }
                    assertNull(withTimeout(1_000) { repo.retrySource(publication, notice) { true } })
                    assertEquals(2, source.calls.get())
                    when (change) {
                        "refresh" -> {
                            source.search = { _, _, _ -> Result.success(emptyList()) }
                            repo.streams(MediaType.MOVIE, "tt123456", forceRefresh = true).getOrThrow()
                        }
                        "profile" -> source.profile = "guest"
                        "owner" -> source.owner = source.owner.copy(generation = 2)
                        "revision" -> source.revision++
                        "offline" -> online = false
                        "cancel" -> retry.cancel()
                    }
                } finally { finish.complete(Unit) }
                if (change == "cancel") retry.join() else assertNull(change, withTimeout(3_000) { retry.await() })
                if (change in listOf("profile", "owner", "revision", "refresh")) {
                    val count = source.calls.get()
                    assertNull(repo.retrySource(publication, notice) { true })
                    assertEquals(count, source.calls.get())
                }
            }
        }
    }

    @Test fun onlyRetryableFailuresExposeLabelsAndKeepTheObservedRequestAndBudget() {
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tt123456")
        val stream = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val labels = listOf("Shared", "Shared", "https://private.invalid/key", "private.invalid", "held")
        val addons = labels.mapIndexed { index, name ->
            VortxResourceAddon.fromTransportUrl("https://fixture.invalid/$index", JSONObject().put("name", name).toString())
        }
        val batch = VortxResourceProjection.SourceBatch(meta, stream, addons)
        fun page(index: Int, status: String, code: String? = null, content: String? = null): VortxResourceSnapshot {
            val addon = addons[index]
            return VortxResourceSnapshot("viewer", "request", 1L, stream,
                listOf(VortxResourceGroup(addon.id, status, content, code)), mapOf(addon.id to addon.transportUrl))
        }
        val viewer = requireNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
        fun capture(pages: List<VortxResourceSnapshot>) = SourceRecovery.capture(viewer, null, null,
            NzbSourceAggregation.empty(), addons, pages, setOf(addons.last().id), batch) { SourceInstallation() }
        val failures = requireNotNull(capture(listOf(page(0, "timeout"), page(1, "error", "network"),
            page(2, "error", "http"), page(3, "error", "malformed"))))
        assertEquals(listOf("Shared", "Shared", null, null), failures.targets.keys.map { it.name })
        assertEquals(listOf(1, 2, 3, 4), failures.targets.keys.map { it.number })
        for ((index, target) in failures.targets.values.withIndex()) {
            val leg = (target as SourceRecovery.Target.Addon).leg
            assertEquals(stream, leg.request)
            assertEquals(addons[index], leg.addon)
        }
        val ready = """{"streams":[]}"""
        val excluded = listOf(page(0, "ready", content = ready), page(1, "cancelled"),
            page(2, "error", "unsupported_resource"), page(3, "error", "response_budget_exceeded"))
        assertNull(capture(excluded))
        val absent = requireNotNull(capture(excluded.dropLast(1)))
        assertEquals(4, absent.targets.keys.single().number)
        assertEquals(NATIVE_RESOURCE_RESULT_BYTES - ready.toByteArray().size, absent.remainingBytes)
    }

    @Test fun retryLabelsRejectShortLabelledCredentialsFromIndexersAndAddons() {
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tt123456")
        val stream = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val viewer = requireNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
        for (name in listOf("Bearer abc", "API key abc", "api-key abc", "AuthToken xyz", "Cookie xyz", "secret xyz", "Password q")) {
            val addon = VortxResourceAddon.fromTransportUrl("https://fixture.invalid", JSONObject().put("name", name).toString())
            val direct = NzbSourceAggregation(emptyList(), null, listOf(NzbSearchFailure("one", name)), listOf("nzbindexer:one"))
            val retry = requireNotNull(SourceRecovery.capture(viewer, null, NzbSearch("Title"), direct, listOf(addon),
                emptyList(), emptySet(), VortxResourceProjection.SourceBatch(meta, stream, listOf(addon))) { SourceInstallation() })
            assertEquals(2, retry.targets.size)
            assertTrue(retry.targets.keys.all { it.name == null })
        }
    }

    @Test fun lateCacheCheckCannotWithdrawRecoveredSourcesOrReplaceTheirPlaybackBindings() {
        val origin = StreamSource("one", "A", "First", nativePlaybackToken = "original")
        val fresh = StreamSource("two", "B", "Second", nativePlaybackToken = "new")
        val first = StreamGroup("A", listOf(origin), "first")
        val second = StreamGroup("B", listOf(fresh), "second")
        val recovered = recoveredGroups(listOf(first), second, mapOf("first" to 0, "second" to 1))
        val decorated = origin.copy(accountConfirmedCacheRevision = 4)
        val visible = keepSourceDecorations(recovered, listOf(first.copy(streams = listOf(decorated))))
        assertEquals(2, visible.size)
        assertSame(decorated, visible.first().streams.single())
        assertSame(fresh, visible.last().streams.single())
    }

    @Test fun successfulEmptyUnsupportedAndRestrictedSourceLookupsDoNotOfferRetry() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        val transport = Transport().also {
            it.contentOverride = { request, _ -> if (request.optString("resource") == "stream")
                JSONObject().put("streams", JSONArray()) else null }
        }
        open(transport).use { session ->
            val repo = repository(source) { session }
            val update = repo.streamUpdates(MediaType.MOVIE, "tt123456").last()
            assertTrue(repo.sourceFailures(update.sourcePublicationId).isEmpty())
        }
        source.search = { _, _, _ -> Result.failure(NzbFailure.Transport) }
        open(kids = true).use { session ->
            val repo = repository(source) { session }
            val update = repo.streamUpdates(MediaType.MOVIE, "tt123456").last()
            assertTrue(repo.sourceFailures(update.sourcePublicationId).isEmpty())
        }
    }

    @Test fun repositoryAppendsDirectSourcesWithNativeTokenAndExactPlaybackContext() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, search -> assertEquals(2, search.episode); Result.success(listOf(release())) }
        open().use { session ->
            val repo = repository(source) { session }
            val groups = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow()
            assertEquals(listOf("addon.invalid", "direct"), groups.map(StreamGroup::addon))
            val direct = groups.last().streams.single(); assertNotNull(direct.nativePlaybackToken)
            val context = repo.resolve(direct, Episode("tt123456:1:2", "Second", 1, 2)).getOrThrow().playbackContext!!
            assertEquals("owner", context.owner.profileId); assertEquals("tt123456", context.contentId)
            assertEquals("tt123456:1:2", context.videoId); assertEquals(1, context.season); assertEquals(2, context.episode)
        }
    }

    @Test fun indexerOnlySuccessAndIndexerFailurePreserveIndependentAddonSettlement() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> Result.success(listOf(release())) }
        val transport = Transport().also { it.failStreams = true }
        open(transport).use { session ->
            val repo = repository(source) { session }
            assertEquals("direct", repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().single().addon)
            transport.failStreams = false; source.search = { _, _, _ -> Result.failure(IllegalStateException("synthetic failure")) }
            assertEquals("addon.invalid", repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().single().addon)
            transport.failStreams = true
            assertTrue(repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").isFailure)
        }
    }

    @Test fun parentalApprovalAndSourceFiltersAlsoCoverDirectIndexers() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")); it.search = { _, _, _ -> Result.success(listOf(release("XXX S01E02"))) } }
        open(kids = true, blockedMeta = true).use { session ->
            assertTrue(repository(source) { session }.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").isFailure)
            assertEquals(0, source.calls.get())
        }
        open(kids = true).use { session ->
            val groups = repository(source) { session }.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow()
            assertEquals(listOf("addon.invalid"), groups.filter { it.streams.isNotEmpty() }.map(StreamGroup::addon))
            assertTrue(groups.first { it.addon == "direct" }.streams.isEmpty())
        }
    }

    @Test fun forceRefreshSearchesAgainAndRetiresPriorSourceBindings() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")); it.search = { _, _, _ -> Result.success(listOf(release())) } }
        val transport = Transport()
        open(transport).use { session ->
            val repo = repository(source) { session }
            val old = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().last().streams.single()
            val fresh = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow().last().streams.single()
            assertEquals(2, source.calls.get()); assertEquals(2, transport.streamCalls.get())
            assertNotEquals(old.nativePlaybackToken, fresh.nativePlaybackToken)
            assertTrue(repo.resolve(old).isFailure); assertTrue(repo.resolve(fresh).isSuccess)
        }
    }

    @Test fun directEpisodesKeepOnlyTheSameIndexersIdentityWhileViewerAndSettingsMatch() = runBlocking {
        val source = ConfigSource(account).also {
            it.configs = listOf(config("first"), config("second"))
            it.search = { _, _, _ -> Result.success(listOf(release())) }
        }
        open().use { session ->
            val repo = repository(source) { session }
            suspend fun direct() = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true)
                .getOrThrow().takeLast(2).map { it.streams.single() }
            val first = direct()
            val next = direct()
            val installation = requireNotNull(first[0].sourceInstallation)
            assertSame(installation, next[0].sourceInstallation)
            assertTrue(installation !== next[1].sourceInstallation)
            assertNotEquals(first[0].nativePlaybackToken, next[0].nativePlaybackToken)
            assertTrue(repo.resolve(first[0]).isFailure)
            source.revision++
            val revised = requireNotNull(direct()[0].sourceInstallation)
            assertTrue(installation !== revised)
            com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
            assertTrue(revised !== requireNotNull(direct()[0].sourceInstallation))
        }
    }

    @Test fun changedConfigIsRecheckedInsidePublicationBeforeBindings() = runBlocking {
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")); it.search = { _, _, _ -> Result.success(listOf(release())) } }
        var reads = 0
        source.beforeRead = { if (++reads == 3) source.revision++ }
        open().use { session ->
            val groups = repository(source) { session }.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow()
            assertEquals(listOf("addon.invalid"), groups.map(StreamGroup::addon))
        }
    }

    @Test fun newerStreamsWinsAndOldResultCannotClearItsSourceBindings() = runBlocking {
        val entered = CompletableDeferred<Unit>(); val unblock = CompletableDeferred<Unit>()
        val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
        source.search = { _, _, _ -> if (source.calls.get() == 1) { entered.complete(Unit); unblock.await() }; Result.success(listOf(release())) }
        open().use { session ->
            val repo = repository(source) { session }
            val stale = async(Dispatchers.Default) { repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2") }
            entered.await()
            val fresh = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow().last().streams.single()
            unblock.complete(Unit); assertTrue(stale.await().isFailure)
            assertTrue(repo.resolve(fresh).isSuccess)
        }
    }

    @Test fun profileAndMountedAccountChangesRejectLateDirectResults() = runBlocking {
        for (profileChange in listOf(true, false)) {
            val entered = CompletableDeferred<Unit>(); val unblock = CompletableDeferred<Unit>()
            val source = ConfigSource(account).also { it.configs = listOf(config("direct")) }
            source.search = { _, _, _ -> entered.complete(Unit); unblock.await(); Result.success(listOf(release())) }
            open().use { first -> open().use { second ->
                var mounted = first; val repo = repository(source) { mounted }
                val stale = async(Dispatchers.Default) { repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2") }
                entered.await()
                if (profileChange) {
                    first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                    source.profile = "guest"
                } else {
                    mounted = second; source.owner = DebridOwnerToken(DebridOwnerScope.Account("other"), 2)
                }
                unblock.complete(Unit); assertTrue(stale.await().isFailure)
            } }
        }
    }

    @Test fun downloadAndPlaybackDoNotSupersedeEachOtherButBothRetireWithTheirSource() = runBlocking {
        for (retire in listOf(false, true)) {
            val entered = Channel<() -> Boolean>(Channel.UNLIMITED)
            val release = CompletableDeferred<Unit>()
            val closed = AtomicInteger()
            val resolver = object : NativePlaybackResolver {
                override suspend fun resolve(source: StreamSource, episode: Episode?): Playable = error("missing admission")
                override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
                    playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable {
                    assertFalse(permitsUsenetFallbackCreate)
                    entered.send(isCurrent)
                    release.await()
                    return Playable(source.url!!, source.title, playbackLease = AutoCloseable { closed.incrementAndGet() })
                }
            }
            open().use { session ->
                val repo = NativeCatalogRepository(playbackResolver = resolver, sessionProvider = { session })
                val source = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().single().streams.single()
                withTimeout(5_000) {
                    val play = async { repo.resolve(source) }
                    val playing = entered.receive()
                    val file = async { repo.resolveForDownload(source) }
                    val saving = entered.receive()
                    assertTrue(playing() && saving())
                    val nextPlay = async { repo.resolve(source) }
                    val replacement = entered.receive()
                    assertFalse(playing())
                    assertTrue(saving() && replacement())
                    if (retire) repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow()
                    assertEquals(!retire, saving())
                    assertEquals(!retire, replacement())
                    release.complete(Unit)
                    assertTrue(play.await().isFailure)
                    for (result in listOf(file.await(), nextPlay.await())) {
                        assertEquals(!retire, result.isSuccess)
                        result.getOrNull()?.playbackLease?.close()
                    }
                    assertEquals(3, closed.get())
                }
            }
        }
    }

    @Test fun preparationProbeRetiresForProfileAccountSourceAndNewerResolveBeforeAwaitCompletes() = runBlocking {
        for (retirement in listOf("profile", "account", "source", "resolve")) {
            val entered = CompletableDeferred<() -> Boolean>(); val unblock = CompletableDeferred<Unit>()
            val resolveCalls = AtomicInteger(); val disposed = AtomicInteger()
            val resolver = object : NativePlaybackResolver {
                override suspend fun resolve(source: StreamSource, episode: Episode?): Playable = error("Captured retirement probe required")
                override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean): Playable {
                    if (resolveCalls.incrementAndGet() == 1) {
                        entered.complete(isCurrent)
                        unblock.await()
                    }
                    // Deliberately ignore retirement here: final host admission must still close
                    // a prepared lease, even when a resolver returns after its probe went false.
                    return Playable(source.url!!, source.title, playbackLease = AutoCloseable { disposed.incrementAndGet() })
                }
            }
            open().use { first -> open().use { second ->
                var mounted = first
                val repo = NativeCatalogRepository(playbackResolver = resolver, sessionProvider = { mounted })
                val source = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().single().streams.single()
                val stale = async(Dispatchers.Default) { repo.resolve(source) }
                val isCurrent = entered.await()
                assertTrue("Initial $retirement admission", isCurrent())
                when (retirement) {
                    "profile" -> first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                    "account" -> mounted = second
                    "source" -> repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow()
                    "resolve" -> repo.resolve(source).getOrThrow().playbackLease?.close()
                }
                assertFalse("Retirement must precede await completion for $retirement", isCurrent())
                unblock.complete(Unit)
                assertTrue("Final admission must also reject $retirement", stale.await().isFailure)
                assertEquals(if (retirement == "resolve") 2 else 1, disposed.get())
            } }
        }
    }

    @Test fun genuineResolverAndCallerJobCancellationRemainTerminal() = runBlocking {
        open().use { session ->
            val cancelledResolver = NativeCatalogRepository(
                playbackResolver = NativePlaybackResolver { _, _ -> throw CancellationException("Synthetic current resolver cancellation") },
                sessionProvider = { session },
            )
            try {
                cancelledResolver.resolveDirectLink("https://fixture.invalid/video", "Fixture")
                fail("A still-current resolver cancellation must propagate")
            } catch (_: CancellationException) { /* Expected: not Result.failure. */ }

            val entered = CompletableDeferred<Unit>(); val left = CompletableDeferred<Unit>()
            val waitingResolver = NativeCatalogRepository(
                playbackResolver = NativePlaybackResolver { _, _ ->
                    entered.complete(Unit)
                    try { awaitCancellation() } finally { left.complete(Unit) }
                },
                sessionProvider = { session },
            )
            val pending = async(Dispatchers.Default) { waitingResolver.resolveDirectLink("https://fixture.invalid/video", "Fixture") }
            entered.await(); pending.cancel(CancellationException("Synthetic caller cancellation"))
            try { pending.await(); fail("A cancelled caller must propagate cancellation") }
            catch (_: CancellationException) { /* Expected: terminal caller cancellation. */ }
            left.await(); assertTrue(pending.isCancelled)
        }
    }

    @Test fun onlyATappedSourceCarriesTheUsenetFallbackPermissionToTheResolver() = runBlocking {
        val permissions = CopyOnWriteArrayList<Boolean>()
        val resolver = object : NativePlaybackResolver {
            override suspend fun resolve(source: StreamSource, episode: Episode?): Playable = error("Captured authority required")
            override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
                playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable {
                permissions += permitsUsenetFallbackCreate
                return Playable(source.url!!, source.title)
            }
        }
        open().use { session ->
            val repo = NativeCatalogRepository(playbackResolver = resolver, sessionProvider = { session })
            val first = Episode("tt123456:1:1", "First", 1, 1)
            val source = repo.streams(MediaType.SERIES, "tt123456", first.id).getOrThrow().first().streams.first()
            // Automatic picks, in-player switches and downloads resolve through the plain entry.
            repo.resolve(source, first).getOrThrow()
            // The viewer tapped this source in the list.
            repo.resolveExplicitPick(source, first).getOrThrow()
            // Next-episode preparation is never a tap.
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt123456", Episode("tt123456:1:2", "Second", 1, 2)))
            preparation.updates().collect {}
            preparation.resolve(preparation.groups.first().streams.first()).getOrThrow()
            preparation.close()
            assertEquals(listOf(false, true, false), permissions.toList())
        }
        // A resolver without a cloud leg needs no change: the permission overload falls back to the plain resolve.
        val plain = NativePlaybackResolver { stream, _ -> Playable(stream.url!!, "Fixture") }
        val direct = StreamSource(id = "fixture", addon = "Fixture", title = "Fixture", url = "https://fixture.invalid/video")
        assertEquals("https://fixture.invalid/video", plain.resolve(direct, null, { true }, { true }, true).url)
    }

    @Test fun handedOffPlaybackAuthorityOutlivesResolveJobSourceRefreshAndPrewarmButNotItsOwner() = runBlocking {
        for (profileChange in listOf(true, false)) {
            val captured = CompletableDeferred<Pair<() -> Boolean, () -> Boolean>>()
            val resolver = object : NativePlaybackResolver {
                override suspend fun resolve(source: StreamSource, episode: Episode?): Playable = error("Separate lifetime authority required")
                override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
                    playbackIsCurrent: () -> Boolean): Playable {
                    captured.complete(isCurrent to playbackIsCurrent)
                    return Playable(source.url!!, source.title, playbackLease = AutoCloseable {})
                }
            }
            open().use { first -> open().use { second ->
                var mounted = first
                val repo = NativeCatalogRepository(playbackResolver = resolver, sessionProvider = { mounted })
                val source = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2").getOrThrow().single().streams.single()
                val resolving = async(Dispatchers.Default) { repo.resolve(source).getOrThrow() }
                val playable = resolving.await()
                val (pendingCurrent, playbackCurrent) = captured.await()
                assertTrue(resolving.isCompleted)
                assertFalse("A completed resolve Job is no longer pending", pendingCurrent())
                assertTrue("Playback outlives the resolve Job", playbackCurrent())
                val fresh = repo.streams(MediaType.SERIES, "tt123456", "tt123456:1:2", forceRefresh = true).getOrThrow().single().streams.single()
                assertTrue("Source refresh must not retire handed-off playback", playbackCurrent())
                repo.resolve(fresh).getOrThrow().playbackLease?.close()
                assertTrue("A newer prewarm resolve must not retire playback", playbackCurrent())
                if (profileChange) first.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                else mounted = second
                assertFalse("Captured profile/mount retirement ends playback authority", playbackCurrent())
                // The real transport's lease watcher owns automatic disposal. This synthetic test
                // verifies only the callback's exact pending-versus-lifetime contract.
                playable.playbackLease?.close()
            } }
        }
    }
}
