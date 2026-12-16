package com.vortx.android.player.warm

import com.sun.net.httpserver.HttpServer
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.model.Playable
import com.vortx.android.player.warm.PreparedTransportPolicy.Rejection as R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress

/** The binge final transport on Android: what a warm may capture, when the advance may open it, and the probe. */
class PreparedTransportTest {
    private val source = "https://addon.example/resolve/episode-2"
    private val final = "https://cdn.example/media/file.mkv?token=secret"

    private fun receipt(
        hops: List<TransportReceipt.Hop> = listOf(TransportReceipt.Hop(302, "addon.example", "cdn.example")),
        finalUrl: String? = final,
        status: Int? = 206,
        type: String? = "video/x-matroska",
        total: Long? = 4_000L,
    ) = TransportReceipt(status, hops, finalUrl, type, total, ttfbMs = 40, totalMs = 120, byteCount = 1_024,
        outcome = "ok")

    private fun capture(r: TransportReceipt, headers: Map<String, String> = emptyMap(), size: Long? = null) =
        PreparedTransportPolicy.capture(source, headers, size, r, "ep2", nowMs = 1_000L)

    @Test
    fun `a redirected https video answer is captured for that episode and link`() {
        val captured = capture(receipt())
        assertNull(captured.rejection)
        val transport = requireNotNull(captured.transport)
        assertEquals(final, transport.url)
        assertEquals("ep2", transport.episodeId)
        assertEquals(source, transport.sourceUrl)
        assertEquals(1_000L, transport.resolvedAtMs)
        assertEquals("transport host=cdn.example", transport.toString())
        assertFalse(transport.toString().contains("token"))
    }

    @Test
    fun `every capture rule rejects what it names`() {
        assertEquals(R.NO_REDIRECT, capture(receipt(hops = emptyList())).rejection)
        assertEquals(R.NO_REDIRECT, capture(receipt(hops = listOf(TransportReceipt.Hop(302, "a.example", "A.EXAMPLE")))).rejection)
        assertEquals(R.NO_REDIRECT, capture(receipt(hops = listOf(TransportReceipt.Hop(200, "addon.example", "cdn.example")))).rejection)
        assertEquals(R.NO_REDIRECT, capture(receipt(finalUrl = null)).rejection)
        assertEquals(R.INSECURE, capture(receipt(finalUrl = "http://cdn.example/media")).rejection)
        assertEquals(R.CREDENTIALS, capture(receipt(finalUrl = "https://user:pw@cdn.example/media")).rejection)
        assertEquals(R.LOCAL, capture(receipt(finalUrl = "https://192.168.1.9/media")).rejection)
        assertEquals(R.LOCAL, capture(receipt(finalUrl = "https://127.0.0.1/media")).rejection)
        assertEquals(R.STATUS, capture(receipt(status = 200, total = null)).rejection)
        assertEquals(R.STATUS, capture(receipt(status = 403)).rejection)
        assertNull(capture(receipt(status = 200, total = 4_000L)).rejection)
        assertEquals(R.TYPE, capture(receipt(type = "text/html; charset=utf-8")).rejection)
        assertEquals(R.TYPE, capture(receipt(type = null)).rejection)
        assertEquals(R.TYPE, capture(receipt(type = "videos/mp4")).rejection)
        assertNull(capture(receipt(type = "Application/Octet-Stream")).rejection)
        assertNull(capture(receipt(type = "video/mp4; codecs=\"avc1\"")).rejection)
        assertEquals(R.SIZE, capture(receipt(), size = 5_000L).rejection)
        assertEquals(R.SIZE, capture(receipt(total = null), size = 4_000L).rejection)
        assertNull(capture(receipt(), size = 4_000L).rejection)
        assertEquals(R.HEADERS, capture(receipt(), headers = mapOf("Referer" to "https://x.example")).rejection)
    }

    @Test
    fun `capture boundaries match the Apple policy`() {
        assertEquals("a token in the user name alone is a credential",
            R.CREDENTIALS, capture(receipt(finalUrl = "https://secret@cdn.example/media")).rejection)
        assertEquals(R.CREDENTIALS, capture(receipt(finalUrl = "https://:secret@cdn.example/media")).rejection)
        assertEquals("a longer body than the size hint is another file",
            R.SIZE, capture(receipt(total = 4_001L), size = 4_000L).rejection)
        for (status in listOf(301, 303, 307, 308)) {
            assertNull("$status", capture(receipt(hops = listOf(TransportReceipt.Hop(status, "addon.example", "cdn.example")))).rejection)
        }
        assertEquals("a 304 is not a redirect", R.NO_REDIRECT,
            capture(receipt(hops = listOf(TransportReceipt.Hop(304, "addon.example", "cdn.example")))).rejection)
    }

    @Test
    fun `one age rule for adoption and for the frozen prefetch URL`() {
        assertTrue(PreparedTransportPolicy.isFresh(resolvedAtMs = 1_000L, nowMs = 1_000L))
        assertTrue(PreparedTransportPolicy.isFresh(resolvedAtMs = 1_000L, nowMs = 1_000L + 599_999L))
        assertFalse(PreparedTransportPolicy.isFresh(resolvedAtMs = 1_000L, nowMs = 1_000L + 600_000L))
        assertFalse("a clock that moved backwards", PreparedTransportPolicy.isFresh(resolvedAtMs = 1_000L, nowMs = 999L))
    }

    @Test
    fun `the advance adopts only a fresh capture of the consumed episode and link while the switch is on`() {
        val transport = requireNotNull(capture(receipt()).transport)
        fun adopted(t: PreparedTransport? = transport, ep: String = "ep2", src: String = source,
                    enabled: Boolean = true, now: Long = 1_000L + 599_999L) =
            PreparedTransportPolicy.adoptedUrl(t, ep, src, enabled, now)
        assertEquals(final, adopted())
        assertNull(adopted(now = 1_000L + 600_000L))
        assertNull(adopted(now = 999L))
        assertNull(adopted(enabled = false))
        assertNull(adopted(ep = "ep3"))
        assertNull(adopted(src = "https://addon.example/resolve/other"))
        assertNull(adopted(t = null))
    }

    @Test
    fun `the remote switch has the shared key and ships on`() {
        assertEquals("bingeFinalTransport", PreparedTransportPolicy.REMOTE_CONFIG_KEY)
        assertTrue(RemoteConfigDefaults.FEATURE_BINGE_FINAL_TRANSPORT)
        assertEquals(600_000L, PreparedTransportPolicy.MAX_AGE_MS)
    }

    @Test
    fun `only a remote headerless http link without a bound user agent is probed`() {
        val plain = Playable(url = source, title = "E2")
        assertTrue(PreparedTransportPolicy.probes(plain))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(headers = mapOf("Referer" to "x"))))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(userAgent = "Bound")))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(isTorrent = true)))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(viaStreamingServer = true)))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(url = "http://127.0.0.1:11470/hash/0")))
        assertFalse(PreparedTransportPolicy.probes(plain.copy(url = "file:///sdcard/e2.mkv")))
    }

    @Test
    fun `the final url never reaches a printed playable`() {
        val playable = Playable(url = source, title = "E2", transportUrl = final)
        assertFalse(playable.toString().contains("cdn.example"))
        assertFalse(playable.toString().contains("token"))
    }

    @Test
    fun `the issued line names the opened final url while the add-on link keeps the marks`() {
        val ledger = com.vortx.android.player.PlayerLoadTimingLedger { 0L }
        ledger.begin(3L, source, 0L, openedUrl = final)
        val line = requireNotNull(ledger.issued(9L))
        assertTrue(line, line.contains("kind=final host=cdn.example"))
        assertFalse(line, line.contains("secret"))
        assertEquals(source, ledger.currentOwner(3L)?.url)
        ledger.begin(4L, source, 0L)
        assertTrue(requireNotNull(ledger.issued(10L)).contains("kind=addon host=addon.example"))
    }

    @Test
    fun `one fallback for the armed load before its first frame`() {
        val fallback = PreparedTransportFallback<Long>()
        assertFalse(fallback.takeFallback(1L, hasStartedPlaying = false))
        fallback.arm(1L)
        assertFalse(fallback.takeFallback(2L, hasStartedPlaying = false))
        assertTrue(fallback.takeFallback(1L, hasStartedPlaying = false))
        assertFalse(fallback.takeFallback(1L, hasStartedPlaying = false))
        fallback.arm(3L)
        assertFalse(fallback.takeFallback(3L, hasStartedPlaying = true))
        assertFalse(fallback.takeFallback(3L, hasStartedPlaying = false))
        fallback.arm(4L)
        fallback.clear()
        assertFalse(fallback.takeFallback(4L, hasStartedPlaying = false))
    }

    @Test
    fun `only this load's own error end of the final URL spends the fallback`() {
        val fallback = PreparedTransportFallback<Long>()
        fun take(error: Boolean = true, opensFinal: Boolean = true, started: Boolean = true, played: Boolean = false) =
            fallback.takeFallback(5L, hasStartedPlaying = played, errorEnd = error, opensFinal = opensFinal, fileStarted = started)
        fallback.arm(5L)
        assertFalse("the previous file's END_FILE, queued before this START_FILE, never spends it", take(started = false))
        assertFalse("an end of file is not a failed open", take(error = false))
        assertFalse("an add-on link load has nothing to fall back from", take(opensFinal = false))
        assertTrue("none of those spent the arm", take())
        assertFalse(take())
        fallback.arm(6L)
        assertFalse(fallback.takeFallback(6L, hasStartedPlaying = true, errorEnd = true, opensFinal = true, fileStarted = true))
    }

    @Test
    fun `a direct partial response is bounded and its query stays out of diagnostics`() {
        val ranges = mutableListOf<String?>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/direct") { exchange ->
            synchronized(ranges) { ranges.add(exchange.requestHeaders.getFirst("Range")) }
            exchange.responseHeaders.add("Content-Type", "video/x-matroska")
            // Send more than requested to verify the read cap independently of the Range header.
            exchange.responseHeaders.add("Content-Range", "bytes 0-7/4096")
            exchange.sendResponseHeaders(206, 8)
            exchange.responseBody.use { it.write(ByteArray(8)) }
        }
        server.start()
        try {
            val url = "http://127.0.0.1:${server.address.port}/direct?token=fixture-private"
            val receipt = PreparedTransportProbe.probe(url, userAgent = "PlayerIdentity", limitBytes = 4, timeoutMs = 5_000)
            assertEquals("bytes=0-3", synchronized(ranges) { ranges.single() })
            assertEquals(206, receipt.statusCode)
            assertTrue(receipt.hops.isEmpty())
            assertEquals(url, receipt.finalUrl)
            assertEquals("video/x-matroska", receipt.contentType)
            assertEquals(4_096L, receipt.totalLength)
            assertEquals(4L, receipt.byteCount)
            assertEquals("ok", receipt.outcome)
            val fields = receipt.logFields()
            assertTrue(fields, fields.startsWith("status=206 hops=0 host=127.0.0.1 ttfbMs="))
            assertTrue(fields, fields.endsWith("bytes=4 total=4096 type=video/x-matroska outcome=ok"))
            assertFalse(fields.contains("/direct"))
            assertFalse(fields.contains("token"))
            assertFalse(fields.contains("fixture-private"))
            assertEquals(fields, receipt.toString())
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `a prepared probe refuses the first redirect without contacting its target`() {
        val loopback = InetAddress.getLoopbackAddress()
        val seen = mutableListOf<Map<String, String>>()
        val target = HttpServer.create(InetSocketAddress(loopback, 0), 0)
        target.createContext("/media") { exchange ->
            synchronized(seen) {
                seen += exchange.requestHeaders.mapKeys { it.key.lowercase() }.mapValues { it.value.joinToString(",") }
            }
            exchange.responseHeaders.add("Content-Type", "video/x-matroska")
            exchange.responseHeaders.add("Content-Range", "bytes 0-3/4")
            exchange.sendResponseHeaders(206, 4)
            exchange.responseBody.use { it.write(byteArrayOf(1, 2, 3, 4)) }
        }
        target.start()
        val origin = HttpServer.create(InetSocketAddress(loopback, 0), 0)
        origin.createContext("/src") { exchange ->
            synchronized(seen) {
                seen += exchange.requestHeaders.mapKeys { it.key.lowercase() }.mapValues { it.value.joinToString(",") }
            }
            exchange.responseHeaders.add("Location", "http://localhost:${target.address.port}/media?token=secret")
            exchange.sendResponseHeaders(302, -1)
            exchange.close()
        }
        origin.start()
        try {
            val receipt = PreparedTransportProbe.probe(
                "http://127.0.0.1:${origin.address.port}/src", userAgent = "Mozilla/5.0 PlayerIdentity",
                limitBytes = 1 shl 20, timeoutMs = 5_000)
            assertEquals(302, receipt.statusCode)
            assertTrue(receipt.hops.isEmpty())
            assertEquals("redirect", receipt.outcome)
            assertEquals(0L, receipt.byteCount)
            assertFalse(receipt.logFields().contains("token"))
            val request = synchronized(seen) { seen.single() }
            assertEquals("Mozilla/5.0 PlayerIdentity", request["user-agent"])
            assertEquals("bytes=0-1048575", request["range"])
            assertFalse(request.containsKey("referer"))
            assertFalse(request.containsKey("cookie"))
        } finally {
            origin.stop(0)
            target.stop(0)
        }
    }

    @Test
    fun `a whole-file answer is recorded and refused without reading the body`() {
        val loopback = InetAddress.getLoopbackAddress()
        val server = HttpServer.create(InetSocketAddress(loopback, 0), 0)
        server.createContext("/whole") { exchange ->
            exchange.responseHeaders.add("Content-Type", "application/octet-stream")
            exchange.sendResponseHeaders(200, 1_000)
            exchange.responseBody.use { it.write(ByteArray(1_000)) }
        }
        server.start()
        try {
            val receipt = PreparedTransportProbe.probe("http://127.0.0.1:${server.address.port}/whole",
                userAgent = "UA", limitBytes = 1 shl 20, timeoutMs = 5_000)
            assertEquals(200, receipt.statusCode)
            assertEquals(1_000L, receipt.totalLength)
            assertEquals("refused", receipt.outcome)
            assertEquals(0L, receipt.byteCount)
            assertTrue(receipt.hops.isEmpty())
        } finally {
            server.stop(0)
        }
    }
}
