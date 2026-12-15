package com.vortx.android.downloads

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerToken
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
        fun bind(origin: String) = LocalTorrentObservation.bind(origin, hash, 1, owner, io) { current }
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
                assertEquals("$base/$hash/stats.json?view=transfer", request.url.toString())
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
        assertTrue(read("engine/NativePlaybackResolver").contains("VortxServer.transferObservation("))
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
