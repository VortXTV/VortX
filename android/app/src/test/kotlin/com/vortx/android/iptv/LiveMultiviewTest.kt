package com.vortx.android.iptv

import com.vortx.android.assertDiagnosticOmits
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.ui.UiState
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveMultiviewTest {
    private val base = "https://tv.example.invalid/private/manifest.json"
    private val rows = listOf(Catalog("$base|tv|guide", "Coast", (1..5).map {
        MetaItem("channel-$it", MediaType.TV, "Station $it")
    }, type = "tv"))
    private val manifest = """{"catalogs":[{"id":"guide","type":"tv"}],"resources":["meta","stream"],"types":["tv"]}"""
    private fun installed(manifest: String) = InstalledAddon(base, "Provider", hasCatalogs = true,
        providesMeta = true, providesStreams = true, rawDescriptorJson = """{"transportUrl":"$base","manifest":$manifest}""")
    private val board = LiveStationBoard(rows)
    private val stations = multiviewStations(rows, board, listOf(installed(manifest)))
    private val url = "https://live.example.invalid/one/index.m3u8?token=opaque"

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun admissionRevokesOnBoardProfileOwnerOrInstallationRetirementIncludingDuringAnExplicitRead() = runTest {
        val viewer = ContinueWatchingOwner("viewer", "slot", "principal", true, 6)
        val updates = MutableStateFlow(HomeUpdate(rows, profileId = viewer.profileId, owner = viewer))
        var owner = viewer
        var visible = true
        var enabled = true
        var profileAllowed = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = owner
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (visible && owner == expectedOwner) rows else emptyList())
            override suspend fun addonManagementSnapshot() =
                Result.success(AddonManagementSnapshot(listOf(installed(manifest))) { action ->
                    if (enabled) action()
                    enabled
                })
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val published = vm.state.value as UiState.Success
        suspend fun open() = wallPublication(repo, vm, published, board, viewer) { profileAllowed }
        var reads = 0
        val session = requireNotNull(open())
        val station = session.choices.first()
        assertEquals(0, reads)
        assertNull(session.read(stations.first()) { reads++; WallDelivery(url, 1) })
        assertEquals(0, reads)
        visible = false
        assertNull(session.read(station) { reads++; WallDelivery(url, 1) })
        assertNull(open())
        assertEquals(0, reads)
        visible = true
        assertNull(session.read(station) { reads++; owner = viewer.copy(revision = 7); WallDelivery(url, 1) })
        assertEquals(1, reads)
        owner = viewer
        val next = requireNotNull(open())
        assertNull(next.read(next.choices.first()) { reads++; profileAllowed = false; WallDelivery(url, 1) })
        assertEquals(2, reads)
        assertNull(open())
        profileAllowed = true
        val last = requireNotNull(open())
        assertEquals(url, last.read(last.choices.first()) { reads++; WallDelivery(url, 1) }?.url)
        assertEquals(3, reads)
        enabled = false
        assertFalse(last.current())
        assertNull(last.read(last.choices.first()) { reads++; WallDelivery(url, 1) })
        assertNull(open())
        assertEquals(3, reads)
        enabled = true
        val beforeRefresh = requireNotNull(open())
        updates.value = HomeUpdate(rows.map { it.copy(title = "New") }, profileId = owner.profileId, owner = owner, sequence = 2)
        runCurrent()
        assertFalse(beforeRefresh.current())
        assertNull(beforeRefresh.read(beforeRefresh.choices.first()) { reads++; WallDelivery(url, 1) })
        assertEquals(3, reads)
    }

    @Test fun rawDeliveryRejectsTrailingOrDuplicateClaimsAndTightensNestedProviderLimits() {
        val channel = stations.first().choice.listing.channel
        val direct = """{"streams":[{"url":"$url"}]}"""
        assertNull(wallDelivery(direct + " trailing", channel) { true })
        assertNull(wallDelivery("""{"streams":[{"url":"$url","URL":"$url"}]}""", channel) { true })
        assertNull(wallDelivery("""{"streams":[{"url":"$url","url":"$url"}]}""", channel) { true })
        val nested = JSONObject(manifest).put("user_info", JSONObject().put("max_connections", "3")
            .put("active_cons", "2")).toString()
        assertEquals(1, multiviewStations(rows, board, listOf(installed(nested))).first().limit)
    }

    @Test fun multiviewChecksAllRegionalAndProtectionFlagsInCataloguesAndResponses() {
        for ((fields, deny) in listOf(LiveAccessFlags.grants to false, LiveAccessFlags.restrictions to true)) {
            for (name in fields) {
                val raw = JSONObject(manifest)
                val catalog = raw.getJSONArray("catalogs").getJSONObject(0)
                catalog.put(name, deny)
                assertTrue(name, multiviewStations(rows, board, listOf(installed(raw.toString()))).isEmpty())
                assertFalse(name, okhttp3.Headers.Builder().add("X-$name", deny.toString()).build().permitsWall())
                catalog.put(name, !deny)
                assertEquals(name, stations.size, multiviewStations(rows, board, listOf(installed(raw.toString()))).size)
                assertTrue(name, okhttp3.Headers.Builder().add("X-$name", (!deny).toString()).build().permitsWall())
            }
        }
    }

    @Test fun exactVisibleMembershipAndProviderLimitsAreRequiredBeforePlay() {
        val hidden = LiveChannelLayout().toggleChannel(stations.first().key)
        val filtered = LiveStationBoard(rows, mapOf(checkNotNull(board.rows.first().source) to hidden))
        val descriptor = JSONObject(manifest).put("maxConnections", 3)
            .put("behaviorHints", JSONObject().put("maxConcurrentStreams", "2")).toString()
        val available = multiviewStations(rows, filtered, listOf(installed(descriptor)))
        assertEquals(stations.drop(1).map { it.key }, available.map { it.key })
        assertEquals(2, available.first().limit)
        assertTrue(multiviewStations(rows, board, listOf(installed(manifest).copy(isDisabled = true))).isEmpty())
        assertTrue(multiviewStations(rows, board, listOf(installed(manifest), installed(manifest))).isEmpty())
        for (limit in listOf("0", "bad", "-1", "2.5")) {
            val blocked = JSONObject(manifest).put("max_connections", limit).toString()
            assertTrue(multiviewStations(rows, board, listOf(installed(blocked))).isEmpty())
        }
        val wall = MultiviewSession(4) { true }
        assertTrue(wall.confirm(4))
        assertNotNull(wall.play(0, available[0]))
        assertNotNull(wall.play(1, available[1]))
        wall.layout(4)
        assertNull(wall.play(2, available[2]))
        assertEquals(WallIssue.PROVIDER, wall.state.value.issue)
    }

    @Test fun thePublishedCatalogueCanLimitAProviderBeforeAnyChannelRequest() {
        val restricted = JSONObject(manifest)
        restricted.getJSONArray("catalogs").getJSONObject(0).put("maxConcurrentStreams", 1)
        val limits = multiviewStations(rows, board, listOf(installed(restricted.toString())))
        assertEquals(1, limits.first().limit)
        val wall = MultiviewSession(4) { true }
        wall.confirm(4)
        assertNotNull(wall.play(0, limits[0]))
        assertNull(wall.play(1, limits[1]))
        assertEquals(WallIssue.PROVIDER, wall.state.value.issue)
    }

    @Test fun limitsAndActivityAreJoinedBeforeComputingAvailability() {
        val descriptor = JSONObject(installed(manifest).rawDescriptorJson).put("max_connections", 2)
        descriptor.getJSONObject("manifest").put("user_info", JSONObject().put("active_cons", 1))
        val candidates = multiviewStations(rows, board, listOf(installed(manifest).copy(rawDescriptorJson = descriptor.toString())))
        assertEquals(1, candidates.first().limit)
        val channel = stations.first().choice.listing.channel
        val mixed = """{"max_connections":2,"streams":[{"url":"$url","user_info":{"active_cons":1}}]}"""
        assertEquals(1, wallDelivery(mixed, channel) { true }?.limit)
        val other = """{"streams":[{"url":"$url","active_cons":1}]}"""
        val stationLimited = multiviewStations(rows, board, listOf(installed(JSONObject(manifest).put("max_connections", 2).toString())))
        val wall = MultiviewSession(4) { true }
        wall.confirm(4)
        val first = requireNotNull(wall.play(0, stationLimited[0]))
        assertTrue(wall.admit(first, requireNotNull(wallDelivery(other, channel) { true })))
        assertNull(wall.play(1, stationLimited[1]))
    }

    @Test fun aZeroOrExhaustedAccountRetiresEveryReservationForThatProvider() {
        for (budget in listOf(""""max_connections":0""", """"max_connections":2,"user_info":{"active_cons":2}""")) {
            val wall = MultiviewSession(4) { true }
            wall.confirm(4)
            val first = requireNotNull(wall.play(0, stations[0]))
            val player = Decoder("first", mutableListOf())
            assertTrue(wall.attach(first, "one", player))
            wall.ready(first)
            val second = requireNotNull(wall.play(1, stations[1]))
            val body = """{$budget,"streams":[]}"""
            val reply = wallDelivery(body, stations[1].choice.listing.channel) { true }
            if (reply != null) assertFalse(wall.admit(second, reply)) else wall.failed(second)
            assertTrue(first.retired && second.retired)
            assertEquals(1, player.releases)
            assertNull(wall.play(0, stations[0]))
            assertEquals(WallIssue.PROVIDER, wall.state.value.issue)
        }
    }

    @Test fun accountLimitSurvivesRootAndRowRefusals() {
        val direct = """{"url":"$url"}"""
        for (body in listOf(
            """{"error":"unavailable","max_connections":0,"streams":[]}""",
            """{"drm":true,"max_connections":0,"streams":[$direct]}""",
            """{"allowMultiview":false,"max_connections":0,"streams":[$direct]}""",
            """{"max_connections":0}""",
            """{"streams":[{"drm":true,"max_connections":0,"url":"$url"}]}""",
            """{"streams":[$direct,{"permissions":{"max_connections":0}}]}""",
        )) {
            val wall = MultiviewSession(4) { true }
            wall.confirm(4)
            val first = requireNotNull(wall.play(0, stations[0]))
            val player = Decoder("first", mutableListOf())
            assertTrue(wall.attach(first, "one", player))
            wall.ready(first)
            val second = requireNotNull(wall.play(1, stations[1]))
            val channel = stations[1].choice.listing.channel
            var calls = 0
            assertNull(wallDelivery(body, channel) { ++calls == 1 })
            val reply = requireNotNull(wallDelivery(body, channel) { true })
            assertNull(reply.url)
            assertEquals(0, reply.limit)
            assertFalse(wall.admit(second, reply))
            assertTrue(first.retired && second.retired)
            assertEquals(1, player.releases)
        }
        for (name in listOf("X-Protected", "X-DRM", "X-Hidden", "X-Encrypted", "X-Blocked", "X-Copy-Protected")) {
            assertFalse(okhttp3.Headers.Builder().add(name, "true").build().permitsWall())
        }
        for (name in listOf("X-Allow-Playback", "X-Allow-Multiview", "X-Can-Play")) {
            assertFalse(okhttp3.Headers.Builder().add(name, "false").build().permitsWall())
        }
        assertTrue(okhttp3.Headers.Builder().add("X-Allow-Recording", "false").build().permitsWall())
    }

    @Test fun anUnplayableReplyStillNarrowsTheCurrentProviderBudget() {
        val channel = stations[2].choice.listing.channel
        val denied = """{"url":"$url","drm":true}"""
        val ambiguous = """{"url":"$url"},{"url":"$url"}"""
        val invalid = """{"url":"file:///archive.ts"}"""
        for (row in listOf(denied, ambiguous, invalid)) for (cap in 0..1) {
            val wall = MultiviewSession(4) { true }
            wall.layout(4)
            wall.confirm(3)
            val mounted = stations.take(2).mapIndexed { index, station ->
                val attempt = requireNotNull(wall.play(index, station))
                val player = Decoder(index.toString(), mutableListOf())
                assertTrue(wall.attach(attempt, "station-$index", player))
                wall.ready(attempt)
                player
            }
            val request = requireNotNull(wall.play(2, stations[2]))
            val body = """{"max_connections":$cap,"streams":[$row]}"""
            var checks = 0
            assertNull(wallDelivery(body, channel) { ++checks == 1 })
            val reply = wallDelivery(body, channel) { true }
            assertNull(reply?.url)
            if (reply == null) wall.failed(request) else assertFalse(wall.admit(request, reply))
            assertEquals(cap, wall.state.value.active)
            assertEquals(2 - cap, mounted.sumOf { it.releases })
            assertTrue(request.retired)
            assertNull(wall.play(2, stations[3]))
            assertEquals(WallIssue.PROVIDER, wall.state.value.issue)
            wall.close()
        }
    }

    @Test fun catalogueRestrictionsRefusePlaybackBeforeAnyLookup() {
        for ((key, value) in listOf("drm" to true, "protected" to true, "allowMultiView" to false, "canPlay" to false)) {
            val restricted = JSONObject(manifest)
            restricted.getJSONArray("catalogs").getJSONObject(0).put(key, value)
            assertTrue(key, multiviewStations(rows, board, listOf(installed(restricted.toString()))).isEmpty())
        }
    }

    @Test fun stationRequestsPinAnEligibleManifestAndOneExactEncodedStation() {
        val channel = stations.first().choice.listing.channel
        assertEquals("https://tv.example.invalid/private/stream/tv/channel-1.json", wallStreamRequest(channel))
        for (bad in listOf(channel.copy(id = "../other"), channel.copy(id = "%2Fcommand"), channel.copy(type = "movie"),
            channel.copy(addonBase = "http://tv.example.invalid/manifest.json"),
            channel.copy(addonBase = "https://192.168.0.1/manifest.json"), channel.copy(addonBase = "$base?query"),
            channel.copy(addonBase = "https://debrid.invalid/manifest.json"))) assertNull(wallStreamRequest(bad))
    }

    @Test fun aStationReplyMustBeCurrentCompleteUnambiguousAndDirect() {
        val channel = stations.first().choice.listing.channel
        fun pick(row: JSONObject, active: Boolean = true) =
            wallDelivery(JSONObject().put("streams", org.json.JSONArray().put(row)).toString(), channel) { active }
        fun direct() = JSONObject().put("url", url)
        assertEquals(url, pick(direct())?.url)
        assertNull(pick(direct(), active = false))
        assertDiagnosticOmits(pick(direct()), "opaque")
        for (hybrid in listOf("infoHash", "fileIdx", "ytId", "externalUrl", "nzbUrl", "nzbUrls",
                "servers", "fileMustInclude", "vortxProvider", "archive", "drm", "licenseUrl", "headers",
                "command", "download", "proxyHeaders", "requestHeaders", "torrent", "file", "debrid")) {
            assertNull(hybrid, pick(direct().put(hybrid, JSONObject.NULL)))
            assertNull(hybrid, pick(direct().put("behaviorHints", JSONObject().put(hybrid, "opaque"))))
        }
        assertNull(pick(direct().put("isLive", false)))
        assertNull(pick(direct().put("behaviorHints", JSONObject().put("isLive", false))))
        assertNull(pick(direct().put("type", "movie")))
        assertNull(pick(direct().put("id", "different")))
        val duplicate = JSONObject().put("streams", org.json.JSONArray().put(direct()).put(direct()))
        assertNull(wallDelivery(duplicate.toString(), channel) { true })
        val limited = JSONObject().put("streams", org.json.JSONArray().put(direct()
            .put("maxConnections", 3))).put("behaviorHints", JSONObject().put("maxStreams", 2))
        assertEquals(2, wallDelivery(limited.toString(), channel) { true }?.limit)
        assertNull(wallDelivery(limited.put("max_connections", 0).toString(), channel) { true }?.url)
        listOf("https://live.example.invalid/movie.mp4", "file:///local/index.m3u8",
            "http://live.example.invalid/index.m3u8", "https://127.0.0.1/live.m3u8",
            "https://localhost/live.m3u8", "https://user@live.example.invalid/index.m3u8",
            "https://host.invalid/resolve/main.m3u8", "https://debrid.invalid/play.m3u8",
            "https://host.invalid/play.m3u8?cmd=start", "https://host.invalid/%63ommand/play.m3u8",
            "https://host.invalid/play.m3u8#clip").forEach { assertNull(it, pick(direct().put("url", it))) }
    }

    @Test fun matchingPathsWithRotatedCredentialsCannotOccupyAnotherPane() {
        val wall = MultiviewSession(4) { true }
        wall.confirm(3)
        val first = requireNotNull(wall.play(0, stations.first()))
        assertTrue(wall.attach(first, url, Decoder("first", mutableListOf())))
        val second = requireNotNull(wall.play(1, stations[1]))
        val signed = "https://LIVE.example.invalid:443/one/index.m3u8?sig=changed"
        assertFalse(wall.admit(second, WallDelivery(signed, 4)))
        assertEquals(WallIssue.DUPLICATE, wall.state.value.issue)
        assertTrue(second.retired)
        assertFalse(first.retired)
    }

    @Test fun archivedDeliveryIsRefusedBeforeAPlaylistOrSegmentRead() {
        for (tag in listOf("movie", "vod", "timeshift", "catchup", "catch-up", "archive", "series", "replay")) {
            assertFalse(tag, wallMediaUrl("https://example.invalid/$tag/index.m3u8", true))
            assertFalse(tag, wallMediaUrl("https://example.invalid/$tag/part.ts", false))
        }
    }

    @Test fun aVisibilityChangeDuringASelectionRejectsTheReply() = runTest {
        val viewer = ContinueWatchingOwner("viewer", "slot", "principal", true, 6)
        var visible = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = MutableStateFlow(HomeUpdate(rows, profileId = viewer.profileId, owner = viewer))
            override fun continueWatchingOwner() = viewer
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (visible) rows else emptyList())
            override suspend fun addonManagementSnapshot() =
                Result.success(AddonManagementSnapshot(listOf(installed(manifest))) { action -> action(); true })
        }
        val vm = LiveViewModel(repo, backgroundScope)
        @OptIn(ExperimentalCoroutinesApi::class)
        runCurrent()
        val publication = requireNotNull(wallPublication(repo, vm, vm.state.value as UiState.Success, board, viewer) { true })
        assertNull(publication.read(publication.choices.first()) { visible = false; WallDelivery(url, 1) })
    }

    @Test fun aProviderHeaderAlsoAppliesOnTheVeryFirstStationRead() {
        for (header in listOf("X-Max-Connections", "X-Max-Streams", "X-Max-Concurrent-Streams", "X-Stream-Limit")) {
            val client = OkHttpClient.Builder().addInterceptor(Interceptor { chain ->
                Response.Builder().protocol(Protocol.HTTP_1_1).code(200).message("test").request(chain.request())
                    .addHeader(header, "2").addHeader(header, "3")
                    .body("""{"active_cons":1,"streams":[{"url":"$url"}]}""".toResponseBody()).build()
            }).build()
            val reads = WallReads(client) { true }
            assertEquals(header, 1, reads.station(stations[0].choice.listing.channel)?.limit)
        }
    }

    @Test fun aPlaylistOrSegmentResponseCanImmediatelyLowerTheBudget() {
        val wall = MultiviewSession(4) { true }
        wall.confirm(2)
        val first = requireNotNull(wall.play(0, stations[0]))
        val second = requireNotNull(wall.play(1, stations[1]))
        assertTrue(wall.attach(first, "first", Decoder("one", mutableListOf())))
        assertTrue(wall.attach(second, "second", Decoder("two", mutableListOf())))
        var limit = "1"
        val client = OkHttpClient.Builder().addInterceptor(Interceptor { chain ->
            val playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\npart.ts\n"
            Response.Builder().protocol(Protocol.HTTP_1_1).code(200).message("test").request(chain.request())
                .addHeader("X-Max-Streams", limit).body(playlist.toResponseBody()).build()
        }).build()
        val queued = mutableListOf<() -> Unit>()
        fun reads(attempt: WallAttempt) = WallReads(client, onLimit = { budget ->
            wall.observe(attempt, budget) { queued.add(it) }
        }) { wall.permitted(attempt) }
        val older = reads(first)
        val newer = reads(second)
        assertTrue(older.media(url, true).isNotEmpty())
        assertFalse(wall.permitted(second))
        assertThrows(java.io.IOException::class.java) { newer.media(url, true) }
        queued.removeAt(0)()
        assertTrue(second.retired)
        assertFalse(first.retired)
        assertFalse(wall.observe(second, WallAllowance(0)) { queued.add(it) })
        assertTrue(queued.isEmpty())
        assertTrue(wall.permitted(first))
        limit = "0"
        assertThrows(java.io.IOException::class.java) { older.media("https://cdn.example.invalid/part.ts", false) }
        queued.removeAt(0)()
        assertTrue(first.retired)
        assertEquals(0, wall.state.value.active)
        assertNull(wall.play(1, stations[2]))
    }

    @Test fun responseBudgetIsRecheckedAndRetainedBeforeDecoderCreation() {
        val wall = MultiviewSession(4) { true }
        wall.confirm(4)
        val first = requireNotNull(wall.play(0, stations[0]))
        val second = requireNotNull(wall.play(1, stations[1]))
        assertTrue(wall.admit(first, WallDelivery(url, 4)))
        assertFalse(wall.admit(second, WallDelivery(url.replace("one", "two"), 1)))
        assertTrue(second.retired)
        assertNull(wall.play(1, stations[2]))
        assertEquals(WallIssue.PROVIDER, wall.state.value.issue)
        wall.remove(0)
        assertNotNull(wall.play(1, stations[2]))
    }

    @Test fun stricterReplyRetiresExcessReservationsAndDoesNotRetuneAnEarlierPane() {
        val wall = MultiviewSession(4) { true }
        wall.layout(4)
        wall.confirm(4)
        val attempts = stations.take(3).mapIndexed { i, station -> requireNotNull(wall.play(i, station)) }
        assertFalse(wall.admit(attempts[2], WallDelivery(url, 1)))
        assertEquals(1, wall.state.value.active)
        assertFalse(attempts[0].retired)
        assertTrue(attempts[1].retired)
        assertTrue(attempts[2].retired)
        assertEquals(2, wall.state.value.selected)
    }

    @Test fun mediaCannotBeRelabelledByAnEmbeddedTargetOrDoubleEncoding() {
        for (address in listOf("https://host.invalid/m3.m3u8?url=https%3A%2F%2Flocal.invalid",
                "https://host.invalid/m3.m3u8?target=other", "https://host.invalid/%2563md/m3.m3u8",
                "https://host.invalid/m3.m3u8?stream=magnet%3Afeed")) assertFalse(address, wallMediaUrl(address, true))
    }

    @Test fun protectedClaimsAndDeniedCatalogueRightsAreNotCleanDelivery() {
        val channel = stations.first().choice.listing.channel
        for (claim in listOf("[RD+] live", "Torrent", "DRM protected", "Widevine", "[AD+]", "magnet:stream", "Usenet")) {
            val body = """{"streams":[{"url":"$url","description":"$claim"}]}"""
            assertNull(claim, wallDelivery(body, channel) { true })
        }
        for (restriction in listOf("""{"allowed":false}""", """{"multiview":false}""", """{"canStream":false}""")) {
            val restricted = JSONObject(manifest).put("rights", JSONObject(restriction))
            assertTrue(restriction, multiviewStations(rows, board, listOf(installed(restricted.toString()))).isEmpty())
        }
    }

    @Test fun playlistRecordsRequirePositiveDeclaredDurationsAndExactlyOneLocationEach() {
        val header = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n"
        for (bad in listOf("#EXTINF:0,\npart.ts", "#EXTINF:6,\npart.ts\nextra.ts", "part.ts\n#EXTINF:6,",
                "#EXTINF:6,\n#EXTINF:6,\npart.ts", "#EXTINF:NaN,\npart.ts", "#EXTINF:6,\npart.ts\n#EXTINF:6,",
                "#EXTINF:6,\npart.mp4", "#EXTINF:6,\nhttps://localhost/mystery.ts")) {
            assertFalse(bad, clearLivePlaylist(header + bad))
        }
        assertFalse(clearLivePlaylist("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=0\nvariant.m3u8"))
        assertFalse(clearLivePlaylist("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12\nvariant.m3u8\nother.m3u8"))
    }

    @Test fun actualMediaPlaylistsMustProveLiveClearSegmentsAndRejectCommands() {
        val header = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:115\n"
        val media = "$header#EXTINF:6.0,\nchunk.ts\n"
        assertTrue(clearLivePlaylist(media))
        assertTrue(clearLivePlaylist("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nvariant.m3u8\n"))
        for (bad in listOf(header, "not a playlist", media + "#EXT-X-ENDLIST\n", media + "#EXT-X-PLAYLIST-TYPE:VOD\n",
            media + "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n", media + "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES\n",
            media + "#EXT-X-CONTENT-STEERING:SERVER-URI=\"https://example.invalid\"\n")) {
            assertFalse(bad, clearLivePlaylist(bad))
        }
        assertFalse(wallMediaUrl("https://host.invalid/command?action=play", false))
        assertFalse(wallMediaUrl("https://host.invalid/movie.torrent", false))
        assertFalse(wallMediaUrl("https://192.168.1.44/file.ts", false))
        assertTrue(wallMediaUrl("https://cdn.example.invalid/fragment.ts", false))
        assertFalse(wallMediaUrl("https://cdn.example.invalid/movie.mp4", false))
    }

    @Test fun aRedactedNameOrGroupCannotBeRecoveredByFiltering() {
        val named = rows.single().items.first().copy(name = "https://example.invalid/private")
        val blocked = LiveStationBoard(listOf(rows.single().copy(items = listOf(named))))
        val choice = LiveBackupChoice(blocked.rows.first().items.first(), 1, 1, "League 4-2")
        val station = WallStation(choice, "provider", 4)
        assertTrue(station.matches(" "))
        assertFalse(station.matches("private"))
        assertFalse(station.matches("League"))
        assertTrue(stations.first().matches(" station "))
    }

    @Test fun oneAttemptTerminatesEveryPlayerEvenIfOneDecoderFailsToRelease() {
        val wall = MultiviewSession(2) { true }
        wall.confirm(2)
        val first = requireNotNull(wall.play(0, stations.first()))
        val bad = object : WallPlayer {
            override fun audio(enabled: Boolean) {}
            override fun close() { error("Device already disconnected") }
        }
        val good = Decoder("good", mutableListOf())
        assertTrue(wall.attach(first, "first", bad))
        val second = requireNotNull(wall.play(1, stations[1]))
        assertTrue(wall.attach(second, "second", good))
        wall.ready(second)
        assertTrue(good.audible)
        wall.close()
        assertFalse(good.audible)
        assertEquals(1, good.releases)
        assertTrue(first.retired && second.retired)
    }

    private fun segment() = ByteArray(188 * 8).also {
        for (index in it.indices step 188) {
            it[index] = 0x47
            it[index + 3] = 0x10
        }
    }

    @Test fun directReadNeverFollowsAnAlternateRouteOrAdoptsAnotherViewer() {
        val channel = stations.first().choice.listing.channel
        val route = requireNotNull(wallStreamRequest(channel))
        val playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nchunk.ts\n"
        var owner = true
        var requests = 0
        var status = 200
        var retire = false
        var media = segment()
        // An application interceptor returns every byte locally and cannot call proceed.
        val client = OkHttpClient.Builder().addInterceptor(Interceptor { chain ->
            val request = chain.request()
            requests++
            assertEquals("GET", request.method)
            assertNull(request.header("Cookie"))
            assertNull(request.header("Authorization"))
            val data = when (request.url.toString()) {
                route -> """{"streams":[{"url":"$url"}]}""".toByteArray()
                url -> playlist.toByteArray()
                "https://live.example.invalid/one/chunk.ts" -> media
                else -> fail("Unexpected request").let { byteArrayOf() }
            }
            if (retire) owner = false
            Response.Builder().protocol(Protocol.HTTP_1_1).code(status).message("test").request(request)
                .body(data.toResponseBody()).build()
        }).build()
        val reads = WallReads(client) { owner }
        assertEquals(url, reads.station(channel)?.url)
        assertEquals(playlist, reads.media(url, true).decodeToString())
        val chunk = "https://live.example.invalid/one/chunk.ts"
        assertArrayEquals(media, reads.media(chunk, false))
        assertEquals(3, requests)
        media[188 * 5 + 3] = 0xD0.toByte()
        assertThrows(java.io.IOException::class.java) { reads.media(chunk, false) }
        media = "HTTP 200 with an error".toByteArray()
        assertThrows(java.io.IOException::class.java) { reads.media(chunk, false) }
        status = 302
        assertThrows(java.io.IOException::class.java) { reads.station(channel) }
        status = 200
        retire = true
        assertThrows(java.io.IOException::class.java) { reads.station(channel) }
        assertThrows(java.io.IOException::class.java) { reads.media(url, true) }
        assertEquals(7, requests)
        reads.close()
        owner = true
        assertThrows(java.io.IOException::class.java) { reads.media(url, true) }
        assertEquals(7, requests)
    }

    @Test fun decoderLimitsAccountForPhysicalMemoryAndUnknownHardware() {
        assertEquals(0, wallDecoderLimit(0, 1000, false))
        assertEquals(1, wallDecoderLimit(-1, 2000, false))
        assertEquals(1, wallDecoderLimit(8, 2000, true))
        assertEquals(1, wallDecoderLimit(8, 250, false))
        assertEquals(2, wallDecoderLimit(4, 500, false))
        assertEquals(3, wallDecoderLimit(3, 1600, false))
        assertEquals(4, wallDecoderLimit(16, 1600, false))
    }

    private class Decoder(private val label: String, private val trace: MutableList<String>) : WallPlayer {
        var audible = false
        var releases = 0
        override fun audio(enabled: Boolean) { audible = enabled; trace.add("$label $enabled") }
        override fun close() { releases++ }
    }

    @Test fun onlyExplicitPlayReservesSlotsAndHardwareAndUserBudgetsCountPendingWork() {
        val wall = MultiviewSession(2) { true }
        assertEquals(1, wall.state.value.limit)
        wall.layout(4)
        wall.select(1)
        assertTrue(wall.state.value.panes.all { it == null })
        val first = requireNotNull(wall.play(0, stations[0]))
        assertNull(wall.play(1, stations[1]))
        assertEquals(WallIssue.LIMIT, wall.state.value.issue)
        assertFalse(wall.confirm(3))
        assertTrue(wall.confirm(2))
        assertNull(wall.play(1, stations[0]))
        assertEquals(WallIssue.DUPLICATE, wall.state.value.issue)
        val second = requireNotNull(wall.play(1, stations[1]))
        assertFalse(wall.confirm(1))
        assertNull(wall.play(2, stations[2]))
        wall.failed(second)
        assertTrue(second.retired)
        val third = requireNotNull(wall.play(2, stations[2]))
        assertFalse(wall.layout(2))
        assertFalse(third.retired)
        assertFalse(first.retired)
        wall.remove(2)
        assertTrue(third.retired)
        assertTrue(wall.layout(2))
        assertEquals(2, wall.state.value.panes.size)
    }

    @Test fun aStationPickerMutesUntilCancelOrSuccessfulReplacementIncludingLateEvents() {
        val wall = MultiviewSession(2) { true }
        val first = requireNotNull(wall.play(0, stations.first()))
        val speaker = Decoder("first", mutableListOf())
        wall.attach(first, "first", speaker)
        wall.ready(first)
        assertTrue(speaker.audible)
        wall.picker(true)
        assertFalse(speaker.audible)
        wall.buffering(first)
        wall.ready(first)
        assertFalse(speaker.audible)
        wall.picker(false)
        assertTrue(speaker.audible)
        wall.picker(true)
        val next = requireNotNull(wall.play(0, stations[1]))
        wall.picker(false)
        wall.ready(first)
        assertFalse(speaker.audible)
        assertTrue(first.retired)
        assertFalse(next.retired)
    }

    @Test fun switchingSilencesEveryoneFirstAndLateCallbacksCannotMoveAudioOrRevivePanes() {
        var admitted = true
        val trace = mutableListOf<String>()
        val wall = MultiviewSession(4) { admitted }
        wall.confirm(2)
        val first = requireNotNull(wall.play(0, stations[0]))
        val a = Decoder("a", trace)
        assertTrue(wall.attach(first, "one", a))
        wall.ready(first)
        assertTrue(a.audible)
        val second = requireNotNull(wall.play(1, stations[1]))
        val b = Decoder("b", trace)
        assertFalse(a.audible)
        assertTrue(wall.attach(second, "two", b))
        wall.select(0)
        wall.ready(second)
        assertTrue(a.audible)
        assertFalse(b.audible)
        trace.clear()
        wall.select(1)
        assertEquals(listOf("a false", "b false", "b true"), trace)
        wall.fullscreen()
        assertTrue(wall.state.value.fullscreen)
        wall.fullscreen()
        wall.swapFirst()
        assertSame(second, wall.state.value.panes.first()?.attempt)
        assertTrue(b.audible)
        wall.buffering(second)
        assertFalse(b.audible)
        wall.ready(second)
        wall.mute(true)
        assertFalse(b.audible)
        wall.mute(false)
        assertTrue(b.audible)
        val replacement = requireNotNull(wall.play(0, stations[2]))
        assertEquals(1, b.releases)
        val late = Decoder("late", trace)
        assertFalse(wall.attach(second, "late", late))
        assertEquals(1, late.releases)
        wall.failed(second)
        wall.ready(second)
        assertSame(replacement, wall.state.value.panes.first()?.attempt)
        assertFalse(a.audible || b.audible || late.audible)
        val duplicate = Decoder("duplicate", trace)
        assertFalse(wall.attach(replacement, "one", duplicate))
        assertEquals(1, duplicate.releases)
        val retry = requireNotNull(wall.play(0, stations[2]))
        val c = Decoder("c", trace)
        assertTrue(wall.attach(retry, "three", c))
        wall.ready(retry)
        assertTrue(c.audible)
        admitted = false
        wall.ready(first)
        assertFalse(c.audible)
        assertEquals(1, a.releases)
        assertEquals(1, c.releases)
        assertTrue(wall.state.value.panes.all { it == null })
        admitted = true
        assertNull(wall.play(0, stations[0]))
        wall.close()
        assertEquals(1, c.releases)
    }

    @Test fun removalCancelsInflightWorkBeforeAnotherAttemptCanOwnTheSlot() {
        val wall = MultiviewSession(1) { true }
        val first = requireNotNull(wall.play(0, stations[0]))
        var cancelled = 0
        first.cancel = { cancelled++ }
        wall.remove(0)
        assertEquals(1, cancelled)
        val replacement = requireNotNull(wall.play(0, stations[1]))
        wall.ready(first)
        assertSame(replacement, wall.state.value.panes.first()?.attempt)
        assertEquals(WallPhase.TUNING, wall.state.value.panes.first()?.phase)
        wall.close()
        assertTrue(replacement.retired)
        assertEquals(1, cancelled)
    }
}
