package com.vortx.android.downloads

import com.vortx.android.config.RemoteConfig
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.ui.components.ReadRevision
import com.vortx.android.ui.components.ReadWindowHistory
import com.vortx.android.ui.components.TransferSample
import com.vortx.android.ui.components.display
import com.vortx.android.ui.components.waitReason
import java.io.File
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TransferFactsTest {
    @Test fun qualityRowsUseOnlyTheirSelectedSourceAndLabelUnverifiedSizes() {
        val sources = listOf(
            StreamSource("a", "addon", "1080p HDR 7 GB"),
            StreamSource("b", "addon", "1080p WEB 1.8 GiB"),
            StreamSource("c", "addon", "1080p 50 MB/s"),
            StreamSource("d", "addon", "1080p Remux", videoSize = 50_000_000),
        )
        val groups = listOf(StreamGroup("addon", sources))
        val options = StreamRanking.variantOptions(groups, "1080p")
        assertEquals(4, options.size)
        val labels = options.associate { it.second.id to it.first }
        assertTrue(labels.getValue("a").contains("Est. 7 GB"))
        assertTrue(labels.getValue("b").contains("Est. 1.8 GiB"))
        assertTrue(labels.getValue("c").contains("Size unknown"))
        assertTrue(labels.getValue("d").contains("Est. 50 MB"))
    }

    @Test fun sizeHintsRejectAmbiguousMalformedAndMissingSizes() {
        fun hint(title: String) = StreamRanking.downloadSizeHint(StreamSource("row", "addon", title))
        for (title in listOf("1080p", "12 GB 4 GB", "1.5.5 GB", "-7 MB", "0 GB", "20 MB / s",
            "12Gbps", "3,200 MB", "10000000000000000 GB")) assertEquals(title, "Size unknown", hint(title))
        assertEquals("Est. 400 MiB", hint("1080p 400 MiB"))
        assertEquals("Est. 5 GB", hint("5GB · Dolby Vision"))
    }

    @Test fun anAdvertisedRangeDoesNotChooseOneOfItsEndpoints() {
        for (range in listOf("5 GB / 8 GB", "5 GB-8 GB", "5-8 GB", "5 to 8 GB", "5–8 GB",
            "5 GB – 8 GB", "5.25 — 8.5 GiB", "240–300 MiB", "200 MB or 5 GB")) {
            val selected = StreamSource("id", "addon", "1080p WEB $range")
            val label = StreamRanking.variantOptions(listOf(StreamGroup("addon", listOf(selected))), "1080p").single()
            assertSame(selected, label.second)
            assertTrue(range, label.first.endsWith("Size unknown"))
        }
    }

    @Test fun directPlaylistRejectionUsesTheActualTransferRuleBeforeAnySizeHint() {
        val leaf = StreamSource("id", "addon", "1080p 2 GB", videoSize = 5_000_000)
        for (url in listOf("https://demo.invalid/a.m3u8", "https://demo.invalid/file.M3U8#fragment",
            "https://demo.invalid/media?playlist=x.m3u8", "https://demo.invalid/a.m3u8/index")) {
            assertTrue(DownloadManager.isHLSPlaylistURL(url))
            assertEquals("Size unknown", StreamRanking.downloadSizeHint(leaf.copy(url = url)))
        }
        val file = "https://demo.invalid/file.mp4?quality=1080"
        assertFalse(DownloadManager.isHLSPlaylistURL(file))
        assertEquals("Est. 5 MB", StreamRanking.downloadSizeHint(leaf.copy(url = file)))
    }

    private val hash = "a".repeat(40)
    private val base = "http://127.0.0.1:41235"
    private val media = "$base/$hash/1"
    private fun body(fields: String) = """{"infoHash":"$hash",$fields}"""
    private fun decode(fields: String) = TorrentTransferFacts.decode(body(fields).toByteArray(), hash)
    private val v1 = """"transferVersion":1,"""

    @Test fun readWindowIsScopedToTheSelectedFileAndExpiresIndependentlyOfItsPrefix() {
        val fields = """"transferVersion":2,"peers":1,"downloaded":9000000,"fileIdx":1,"fileLength":6000000,"fileDownloaded":4000000,"contiguous":0"""
        val window = """{"version":1,"generation":9007199254740991,"offset":5000000,"length":2048,"contiguous":512,"ageMs":9800,"missingCurrentPiece":false}"""
        fun read(value: String, index: Int = 1) = TorrentTransferFacts.decode(
            body(fields + ""","readWindow":$value""").toByteArray(), hash, index)
        val prefix = checkNotNull(TorrentTransferFacts.decode(body(fields).toByteArray(), hash, 1))
        val facts = checkNotNull(read(window))
        val label = facts.display { "$it B" }
        assertTrue(label, label.contains("0 B from start\nCurrent read · 512 B of 2048 B cached"))
        assertFalse(label.contains("5000000"))
        assertEquals(prefix.waitReason(), facts.waitReason())
        assertNull(read(window, 2))
        val sample = TransferSample(facts, 10_000L)
        assertEquals(facts, sample.fresh(10_199L))
        assertEquals(prefix, sample.fresh(10_200L))
        val missing = window.replace(":512", ":0").replace("false", "true")
        assertTrue(checkNotNull(read(missing)).display { "$it B" }.contains("Current read · Waiting for a piece"))
        val next = checkNotNull(read(missing.replace("9007199254740991", "1").replace("9800", "0")))
        val initial = ReadRevision(3L, 7L)
        for (changed in listOf(ReadRevision(4L, 7L), ReadRevision(3L, 8L))) {
            val history = ReadWindowHistory()
            val first = checkNotNull(history.accept(facts, 100L, initial, initial))
            assertEquals(facts, first.fresh(101L, initial))
            assertEquals(prefix, first.fresh(101L, null))
            assertEquals(prefix, first.fresh(101L, changed))
            assertEquals(prefix, history.accept(next, 102L, initial, changed)?.fresh(102L))
            assertEquals(prefix, history.accept(facts, 103L, changed, changed)?.fresh(103L))
            assertEquals(next, history.accept(next, 104L, changed, changed)?.fresh(104L))
            assertEquals(prefix, history.accept(prefix, 105L, changed, changed)?.fresh(105L))
            assertNull(history.accept(null, 106L, changed, changed))
            assertEquals(prefix, history.accept(next, 107L, null, null)?.fresh(107L))
        }
        for (bad in listOf("null", "true", "[]", "{}", """{"generation":1}""") + listOf(
            """"version":1""" to """"version":2""", "9007199254740991" to "9007199254740992",
            "9007199254740991" to "0", "9007199254740991" to "1.0", "5000000" to "-0",
            "5000000" to "6000000", "5000000" to "5999999", "2048" to "0", "512" to "2049",
            "512" to "0", "512" to "\"512\"", "9800" to "10000", "9800" to "1e0",
            "false" to "true", "false" to "0", "false" to "\"false\"",
            """"version":1""" to """"version":1,"fileIdx":2""",
        ).map { (old, new) -> window.replace(old, new) }) {
            assertEquals(bad, prefix, read(bad))
        }
    }

    @Test fun readWindowHistorySurvivesBufferingDismissalAndFencesTheFirstPostSeekPoll() {
        val file = TorrentTransferFacts.SelectedFile(80_000L, 15_000L, 120L)
        val prefix = TorrentTransferFacts(1L, 0L, 15_000L, 1.0, file)
        fun sample(generation: Long, age: Long) = prefix.copy(selectedFile = file.copy(
            readWindow = TorrentTransferFacts.ReadWindow(generation, 4096L, 1024L, age)))
        val before = ReadRevision(0L, 1L)
        for (after in listOf(ReadRevision(1L, 1L), ReadRevision(0L, 2L))) {
            for (firstStall in listOf(false, true)) {
                val history = ReadWindowHistory()
                val first = if (firstStall) sample(7L, 50L) else null
                assertEquals(first, history.accept(first, 10_000L, before, before)?.fresh(10_000L))
                // No visible poll during playback. The viewer seeks with the overlay gone.
                assertNull(history.accept(null, 11_000L, after, after))
                fun remount(generation: Long, age: Long) =
                    history.accept(sample(generation, age), 11_100L, after, after)?.fresh(11_100L)
                assertEquals("A previously unseen old range must also be hidden", prefix, remount(8L, 8500L))
                if (firstStall) assertEquals("The old generation is retired", prefix, remount(7L, 10L))
                assertEquals(sample(8L, 20L), remount(8L, 20L))
            }
        }
        val root = File("src/main/kotlin/com/vortx/android")
        val screen = root.resolve("player/PlayerScreen.kt").readText()
        val beforeBuffering = screen.substringBefore("torrentStatus = if (")
        assertTrue(beforeBuffering.contains("remember(engine, currentPlayable.torrentObservation)"))
        assertTrue(beforeBuffering.contains("readWindowHistory.observe("))
        assertTrue(screen.substringAfter("torrentStatus = if (").substringBefore("} else null")
            .contains("torrentWaitLine(currentPlayable, readWindowHistory,"))
        val component = root.resolve("ui/components/TransferStatus.kt").readText()
        val live = component.substringAfter("private fun liveFacts(").substringBefore("internal fun TorrentTransferFacts.display")
        assertFalse("Visible polling must reuse the mounted reader's history", live.contains("ReadWindowHistory()"))
        assertTrue(live.contains("history.accept(") && live.contains("grant.sample("))
    }

    @Test fun onlyTheAdmittedFileCanExplainProgressWhenEpisodeStatsAreEnabled() = runBlocking {
        val snapshot = RemoteConfig::class.java.getDeclaredField("snapshot").apply { isAccessible = true }
        val validate = RemoteConfig::class.java.getDeclaredMethod("validate", JSONObject::class.java).apply { isAccessible = true }
        val original = RemoteConfig.current()
        fun enabled(value: Boolean) {
            val config = JSONObject().put("features", JSONObject().put("torrentSession", value))
            snapshot.set(RemoteConfig, validate.invoke(RemoteConfig, config))
        }
        val owner = PlaybackOwnerToken()
        val grant = checkNotNull(LocalTorrentObservation.bind(base, hash, 1, owner, Mutex(), sourceIndex = 1) { true })
        val stats = "$base/$hash/stats.json?view=transfer"
        var expected = "$stats&fileIdx=1"
        var delivery: () -> Unit = {}
        var reply = ""
        val fixture = OkHttpClient.Builder()
            .dns(object : okhttp3.Dns { override fun lookup(hostname: String) = error("No network") })
            .addInterceptor { chain ->
                val request = chain.request()
                assertEquals(expected, request.url.toString())
                delivery()
                Response.Builder().request(request).code(200).protocol(Protocol.HTTP_1_1).message("synthetic")
                    .body(reply.toResponseBody()).build()
            }.build()
        suspend fun sample(fields: String): String? {
            reply = body(fields)
            return grant.sample(media, { true }, fixture)?.display { "$it B" }
        }
        suspend fun status(fields: String): String {
            reply = body(fields)
            return grant.sample(media, { true }, fixture).waitReason()
        }
        val metadata = """"transferVersion":2,"peers":1,"connecting":0,"downloaded":9000000,"downloadSpeed":0,"""
        val cold = metadata + """"fileIdx":1,"fileLength":7000000,"fileDownloaded":0,"contiguous":0"""
        try {
            snapshot.set(RemoteConfig, validate.invoke(RemoteConfig, JSONObject()))
            assertTrue("Selected stats must be offered without a remote override", TorrentTransferFacts.selectedEnabled())
            assertEquals("1 peer · 0 B/s · 0 B in selected file · 0 B from start", sample(cold))
            enabled(true)
            val warm = metadata + """"fileIdx":1,"fileLength":7000000,"fileDownloaded":4000000,"contiguous":3000001"""
            assertEquals("1 peer · 0 B/s · 4000000 B in selected file · 3000001 B from start", sample(warm))
            assertEquals("Start of selected file cached", status(warm))
            assertEquals("Waiting for torrent data", status(warm.replace("3000001", "3000000")))
            val short = metadata + """"fileIdx":1,"fileLength":365,"fileDownloaded":364,"contiguous":364"""
            assertEquals("Waiting for torrent data", status(short))
            assertEquals("Selected file cached", status(short.replace("364", "365")))
            assertEquals("Selected file cached", status(metadata +
                """"fileIdx":1,"fileLength":9000000,"fileDownloaded":9000000,"contiguous":8388608"""))
            for (invalid in listOf(cold.replace("Idx\":1", "Idx\":0"), cold + ""","fileIdx":1""",
                    cold.replace("7000000", "0"), warm.replace("3000001", "4000001"),
                    warm.replace("4000000", "8000000"), warm.replace("3000001", "3.0"),
                    warm.replace("3000001", "true"), warm.replace("3000001", "null"),
                    warm.replace("9000000", "null"), warm.replace("Idx\":1", "Idx\":1.0"),
                    short.replace("365", "364").replace("contiguous\":364", "contiguous\":363"),
                    metadata + """"fileIdx":1,"fileLength":9000000,"fileDownloaded":9000000,"contiguous":8388609""",
                    warm.replace("9000000", "3999999"))) assertNull(sample(invalid))
            assertTrue(sample(v1 + """"downloaded":9000000""")!!.contains("in torrent cache"))
            reply = body(warm)
            val live = TransferSample(checkNotNull(grant.sample(media, { true }, fixture)), 20L)
            assertNotNull(live.fresh(20L))
            delivery = { enabled(false) }
            assertNull(sample(warm))
            assertNull(live.fresh(21L))
            val guarded = checkNotNull(LocalTorrentObservation.bind(base, hash, 1, owner, Mutex(), 1,
                protectedRead = { fail("An inactive listener must not recheck the account"); false }) { true })
            delivery = { fail("A disabled protected route must not request stats") }
            assertTrue(guarded.permitsPreparedRead(media, base))
            assertFalse(guarded.admits(media))
            assertNull(guarded.sample(media, { true }, fixture))
            delivery = {}
            expected = stats
            assertNull(sample(warm))
            assertTrue(sample(v1 + """"downloaded":9000000""")!!.contains("in torrent cache"))
        } finally {
            snapshot.set(RemoteConfig, original)
        }
    }

    @Test fun absentSelectedStatsFallBackOnTheNextTickWithoutExtraRequests() = runBlocking {
        val owner = PlaybackOwnerToken()
        val grant = checkNotNull(LocalTorrentObservation.bind(base, hash, 1, owner, Mutex(), sourceIndex = 1) { true })
        val requests = mutableListOf<String>()
        var code = 200
        val fixture = OkHttpClient.Builder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("No network")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests.add(request.url.encodedQuery!!)
            val data = if (requests.size == 1) "null" else body(v1 + """"downloaded":6000000""")
            Response.Builder().request(request).code(code).protocol(Protocol.HTTP_1_1).message("synthetic")
                .body(data.toResponseBody()).build()
        }.build()
        assertNull(grant.sample(media, { true }, fixture))
        assertEquals(1, requests.size)
        assertNull(grant.sample(media, { false }, fixture))
        val older = checkNotNull(grant.sample(media, { true }, fixture))
        assertEquals(6000000L, older.residentBytes)
        assertNull(older.selectedFile)
        assertEquals("Waiting for torrent data", older.waitReason())
        assertEquals(listOf("view=transfer&fileIdx=1", "view=transfer"), requests)
        for (unsupported in listOf(400, 404, 405, 501)) {
            code = unsupported
            assertNull(grant.sample(media, { true }, fixture))
            code = 200
            assertEquals(older, grant.sample(media, { true }, fixture))
            assertEquals(listOf("view=transfer&fileIdx=1", "view=transfer"), requests.takeLast(2))
        }
        val implicit = checkNotNull(LocalTorrentObservation.bind(base, hash, 0, owner, Mutex()) { true })
        assertEquals(older, implicit.sample("$base/$hash/0", { true }, fixture))
        assertEquals("unconfirmed movie index", "view=transfer", requests.last())
        for (index in listOf(null, 1, 0)) {
            val movie = checkNotNull(LocalTorrentObservation.bind(base, hash, 0, owner, Mutex(), index) { true })
            val facts = checkNotNull(movie.sample("$base/$hash/0", { true }, fixture))
            assertNull(facts.selectedFile)
            assertEquals(if (index == 0) "view=transfer&fileIdx=0" else "view=transfer", requests.last())
        }
    }

    @Test fun zeroIsDifferentFromAnUnavailableSamplerAndOldConnectionsIncludePeers() {
        val waiting = decode(v1 + """"peers":0,"connecting":0,"downloadSpeed":0.0,"downloaded":0""")!!
        assertEquals("Waiting for peers", waiting.waitReason())
        assertEquals("0 peers · 0 B/s · 0 B in torrent cache", waiting.display { "$it B" })
        val connecting = decode(v1 + """"peers":0,"connecting":4,"downloaded":null""")!!
        assertEquals("Connecting to peers", connecting.waitReason())
        assertNull(connecting.residentBytes)
        val old = decode(""""peerSearchRunning":true,"peers":2,"swarmConnections":5,"downloadSpeed":0.2,"downloaded":111""")!!
        assertEquals(TorrentTransferFacts(2, 3, 111, 0.2), old)
        assertEquals("Receiving torrent data", old.waitReason())
        assertTrue(old.display { "$it B" }.contains("<1 B/s"))
        assertNull(decode(""""peerSearchRunning":false,"peers":0,"swarmConnections":0,"downloadSpeed":0,"downloaded":0"""))
        assertNull(decode(""""peers":0,"downloadSpeed":0"""))
        assertNull(decode(v1 + """"peers":null,"connecting":null,"downloadSpeed":null,"downloaded":null"""))
        assertEquals(0L, decode(""""peerSearchRunning":true,"peers":0""")?.peers)
        assertTrue((null as TorrentTransferFacts?).waitReason().contains("unavailable"))
    }

    @Test fun malformedRepliesNeverCreateMeasurementsOrForwardPrivateFields() {
        for (literal in listOf("null", "true", "\"1\"", "-1", "1.5", "1e999", "9223372036854775808")) {
            assertNull(decode(v1 + """"peers":$literal"""))
        }
        for (literal in listOf("null", "true", "\"1\"", "-1", "1e999", "1e-999", "1e32")) {
            assertNull(decode(v1 + """"downloadSpeed":$literal"""))
        }
        assertNull(decode(""""transferVersion":2,"peers":1"""))
        assertNull(decode(""""transferVersion":1.0,"peers":1"""))
        assertNull(decode(v1 + """"peers":1,"peers":2"""))
        assertNull(TorrentTransferFacts.decode("""{"infoHash":"other","peers":2}""".toByteArray(), hash))
        assertNull(TorrentTransferFacts.decode(ByteArray(TorrentTransferFacts.LIMIT + 1), hash))
        val sample = decode(v1 + """"name":"fixture-private","files":[{}],"peers":3,"connecting":false""")!!
        assertNull(sample.connecting)
        assertFalse(sample.toString().contains("fixture-private"))
        assertFalse(sample.toString().contains(hash))
        assertEquals(sample, TransferSample(sample, 500L).fresh(3500))
        assertNull(TransferSample(sample, 500L).fresh(3501))
        assertNull(TransferSample(sample, 500L).fresh(499))
    }

    @Test fun onlyTheExactLiveLocalFileIsObservedWithBoundedReadAndNoRedirect() = runBlocking {
        val owner = PlaybackOwnerToken()
        val io = Mutex()
        var current = true
        var visible = true
        fun bind(origin: String) = LocalTorrentObservation.bind(origin, hash, 1, owner, io, sourceIndex = 1) { current }
        for (bad in listOf("http://localhost:41235", "http://127.0.0.2:41235", "$base/", "$base?x", "$base@outside.invalid",
            "http://127.0.0.1:0", "http://127.0.0.1:65536", "https://outside.invalid")) assertNull(bind(bad))
        val grant = checkNotNull(bind(base))
        assertFalse(grant.admits("$media?key"))
        assertFalse(grant.admits("$base/$hash/0"))
        var requests = 0
        var response = body(v1 + """"peers":8""")
        var code = 200
        var delivery: () -> Unit = {}
        val fixture = OkHttpClient.Builder().followRedirects(false)
            .dns(object : okhttp3.Dns { override fun lookup(hostname: String) = error("DNS forbidden") })
            .addInterceptor { chain ->
                requests++
                val request = chain.request()
                assertEquals("GET", request.method)
                assertEquals("$base/$hash/stats.json?view=transfer&fileIdx=1", request.url.toString())
                assertEquals(setOf("Accept-Encoding"), request.headers.names())
                delivery()
                Response.Builder().request(request).code(code).protocol(Protocol.HTTP_1_1).message("synthetic")
                    .header("Location", "https://invalid.invalid/never").body(response.toResponseBody()).build()
            }.build()
        suspend fun sample(url: String = media) = grant.sample(url, { visible }, fixture)
        assertNull(sample(media + "1"))
        assertEquals(0, requests)
        assertEquals(8L, sample()?.peers)
        code = 302
        assertNull(sample())
        code = 200
        response = " ".repeat(TorrentTransferFacts.LIMIT) + response
        assertNull(sample())
        response = body(v1 + """"peers":8""")
        delivery = { visible = false }
        assertNull(sample())
        assertNull(sample())
        visible = true
        delivery = { current = false }
        assertNull(sample())
        assertNull(sample())
        assertNull(bind(base))
        current = true
        delivery = { owner.retire() }
        assertNull(sample())
        assertNull(sample())
        assertEquals(6, requests)
    }

    @Test fun workerEventsAreAttemptSpecificAndDoNotTurnMissingTotalsIntoZero() {
        val row = DownloadRecord(id = "r", contentId = "id", videoId = "id", name = "row", type = "movie",
            remoteURL = media, localFilename = "file", state = DownloadState.DOWNLOADING, transferGeneration = "g")
        val owner = PlaybackOwnerToken()
        assertNull(DownloadActivity.find(row))
        val first = checkNotNull(DownloadActivity.begin("r", "g", owner))
        assertSame(first, DownloadActivity.find(row))
        assertNull(DownloadActivity.find(row.copy(transferGeneration = "other")))
        assertNull(DownloadActivity.find(row.copy(state = DownloadState.PAUSED)))
        assertEquals("Starting", first.status(0))
        first.connecting()
        assertEquals("Connecting", first.status(5000))
        first.waiting(6000)
        assertEquals("Waiting for file data", first.status(21000))
        first.received(23000)
        assertEquals("Receiving", first.status(23000))
        assertTrue(first.status(38000).contains("Stalled"))
        first.received(41000)
        assertEquals("Receiving", first.status(41000))
        val later = checkNotNull(DownloadActivity.begin("r", "g", owner))
        first.retire()
        val stale = checkNotNull(DownloadActivity.begin("r", "superseded", owner))
        assertSame(later, DownloadActivity.find(row))
        stale.retire()
        assertSame(later, DownloadActivity.find(row))
        assertFalse(first.current(row))
        owner.retire()
        assertNull(DownloadActivity.find(row))
        later.retire()
        assertNull(DownloadActivity.begin("r", "g", owner))
        fun progress(done: Long, total: Long) = DownloadActivity.progress(row.copy(bytesDone = done, bytesTotal = total)) { "$it B" }
        assertEquals("Total unknown", progress(0, 0))
        assertEquals("12 B · Total unknown", progress(12, 0))
        assertEquals("0 B of 20 B · 0%", progress(0, 20))
        assertEquals("12 B of 20 B · 60%", progress(12, 20))
        assertEquals("Progress unavailable", progress(21, 20))
    }

    @Test fun realScreensConsumeActiveFactsWithoutNewTransferActions() {
        fun read(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("ui/screens/DownloadsScreen", "ui/screens/DownloadQueueScreen", "ui/tv/TvDownloadsScreen")) {
            assertTrue(path, read(path).contains("activeDownloadLine(record)"))
        }
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvSourceList")) {
            val body = read(path)
            assertTrue(path, body.contains("downloadSizeHint(source)") && body.contains("onDownload(source)"))
        }
        assertTrue(read("player/PlayerScreen").contains("torrentWaitLine("))
        assertTrue(read("player/PlayerChrome").contains("torrentStatus"))
        val server = read("engine/VortxServer").substringAfter("internal fun transferObservation(")
            .substringBefore("/// Unpublish synchronously")
        for (guard in listOf("protectedTrial", "protectedRuntime == null", "generation == lifecycleGeneration",
            "baseUrlOrNull() == origin")) assertTrue(guard, server.contains(guard))
        assertFalse(server.contains("awaitStartIfNeeded"))
        val resolver = read("engine/NativePlaybackResolver")
        assertTrue(resolver.contains("VortxServer.transferObservation(base, hash, fallbackFileIdx, epoch, target.fileIdx)"))
        assertTrue("Protected playback must carry the selected source index",
            resolver.contains("transferObservation(hash, fallbackFileIdx, target.fileIdx)"))
        assertTrue(server.contains("LocalTorrentObservation.bind(origin, hash, file, owner, legacy, sourceIndex)"))
        assertFalse(read("engine/StreamingServerSelection").contains("transferObservation("))
        for (path in listOf("downloads/DownloadStore", "downloads/DownloadManager", "model/DownloadModels")) {
            assertFalse(read(path).contains("torrentObservation"))
        }
        val download = read("ui/viewmodel/DetailViewModel").substringAfter("fun download(source: StreamSource)")
            .substringBefore("private fun downloadNoticeFor(")
        assertTrue(download.contains("resolveForOwner(source, episode, actionOwner, download = true)"))
        assertTrue(read("ui/viewmodel/DetailViewModel").contains("if (download) repo.resolveForDownload(source, episode)"))
        assertTrue(read("engine/NativeCatalogRepository").contains(
            "resolveForeground(source, episode, permitsUsenetFallbackCreate = false, download = true)"))
        assertFalse(download.contains("withProviderPlay") || download.contains("resolvePlaybackChoice"))
        val line = read("ui/components/TransferStatus").substringAfter("fun activeDownloadLine(")
        assertTrue(line.contains("Peer stats unavailable"))
        assertFalse(line.contains("liveFacts(") || line.contains("remoteURL"))
    }
}
