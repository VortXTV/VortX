package com.vortx.android.player.warm

import com.vortx.android.model.Playable
import org.junit.Assert.*
import org.junit.Test
import java.net.URI
import java.net.Socket

class NextVideoPlaybackTest {
    private val record = Playable(EpisodeOrigin.link, "Episode", mountIdentity = Any(), watchPartyVideoId = "e2")

    private class Result(val status: Int, val headers: String, val body: ByteArray)

    private fun Playable.read(
        range: String? = null, method: String = "GET", path: String? = null,
        host: String? = null, extra: String = "",
    ): Result {
        val uri = URI(requireNotNull(transportUrl))
        return Socket(uri.host, uri.port).use { socket ->
            socket.soTimeout = 3_000
            val head = "$method ${path ?: uri.rawPath} HTTP/1.1\r\nHost: ${host ?: uri.authority}\r\n" +
                (range?.let { "Range: $it\r\n" } ?: "") + "$extra\r\n"
            socket.getOutputStream().write(head.toByteArray())
            val all = socket.getInputStream().readBytes()
            val lines = String(all, Charsets.ISO_8859_1).substringBefore("\r\n\r\n")
            Result(lines.split(' ')[1].toInt(), lines, all.drop(lines.length + 4).toByteArray())
        }
    }

    private fun withPlayer(origin: EpisodeOrigin = EpisodeOrigin(), run: Playable.(EpisodeOrigin) -> Unit) {
        val reads = origin.connection()
        NextVideoPlayback(reads, origin.buffered(reads)).use { lease ->
            val player = requireNotNull(lease.attach(record, 500L))
            player.run(origin)
        }
    }

    @Test fun headAndIndexAreReusableWithNoOriginReads() = withPlayer { src ->
        val requests = src.requests.size
        val meta = read(method = "HEAD")
        assertEquals(200, meta.status)
        assertTrue(meta.headers.contains("Content-Length: 128"))
        assertTrue(meta.headers.contains("video/x-matroska"))
        assertTrue(meta.headers.contains("no-store"))
        assertEquals(0, meta.body.size)
        val first = read("bytes=0-15")
        assertEquals(206, first.status)
        assertTrue(first.headers.contains("Content-Range: bytes 0-15/128"))
        assertArrayEquals(src.data.copyOf(16), first.body)
        assertArrayEquals(src.data.copyOf(16), read("bytes=0-15").body)
        for (range in listOf("bytes=-12", "bytes=116-", "bytes=116-500")) {
            assertArrayEquals(src.data.copyOfRange(116, 128), read(range).body)
        }
        assertEquals(requests, src.requests.size)
    }

    @Test fun fullAndCrossBoundaryReadsOnlyFetchTheGap() = withPlayer { src ->
        val count = src.requests.size
        val full = read()
        assertEquals(200, full.status)
        assertArrayEquals(src.data, full.body)
        assertEquals("bytes=32-115", src.requests.last().header("Range"))
        assertArrayEquals(src.data.copyOfRange(28, 41), read("bytes=28-40").body)
        assertEquals("bytes=32-40", src.requests.last().header("Range"))
        assertEquals(count + 2, src.requests.size)
    }

    @Test fun rejectsForgedAndAmbiguousRequestsWithoutReadingMore() = withPlayer { src ->
        val count = src.requests.size
        for (range in listOf("bytes=-0", "bytes=128-", "bytes=10-5", "bytes=0-1,2-3", "bytes=1-2-3",
            "items=1-9", "bytes=9223372036854775808-", "bytes=-", "bytes=1-999999999999999999999")) {
            val result = read(range)
            assertEquals(range, 416, result.status)
            assertTrue(result.headers.contains("Content-Range: bytes */128"))
            assertEquals(0, result.body.size)
        }
        for (bad in listOf(read(host = "somewhere.example"), read(path = "/"), read(method = "POST"),
                read(extra = "Host: fake\r\n"), read("bytes=5-10", extra = "Range: bytes=40-45\r\n"),
                read(extra = "Content-Length: 80\r\n"), read(extra = "Transfer-Encoding: chunked\r\n"))) {
            assertTrue(bad.status in 400..499)
            assertEquals(0, bad.body.size)
        }
        assertEquals(count, src.requests.size)
    }

    @Test fun boundToOneMountAndNeverSerialisesTheOriginalOrTheRelayAddress() {
        val src = EpisodeOrigin()
        val reads = src.connection()
        val lease = NextVideoPlayback(reads, src.buffered(reads))
        val player = requireNotNull(lease.attach(record, 75))
        try {
            val local = requireNotNull(player.transportUrl)
            assertEquals("127.0.0.1", URI(local).host)
            assertFalse(local.contains("private"))
            assertFalse(player.toString().contains(local))
            assertFalse(lease.toString().contains(local))
            assertSame(lease, player.playbackLease)
            assertEquals(record.url, player.url)
            assertEquals(75L, player.transportResolvedAtMs)
            assertNull(lease.attach(record, 76))
            assertTrue(lease.matches(player.copy(title = "Now playing")))
            for (other in listOf(player.copy(mountIdentity = Any()), player.copy(watchPartyVideoId = "e3"),
                    player.copy(url = "https://other.example/"), player.copy(transportUrl = null),
                    player.copy(playbackLease = null), player.copy(headers = mapOf("Authorization" to "x")))) {
                assertFalse(lease.matches(other))
            }
        } finally {
            lease.close()
            lease.close()
        }
        assertFalse(lease.matches(player))
        assertTrue(runCatching { player.read() }.isFailure)
        assertTrue(runCatching { reads.checkCurrent() }.isFailure)
    }

    @Test fun accessRevocationNeverPermitsTheRawFallback() {
        var current = true
        val origin = EpisodeOrigin()
        val reads = origin.connection { current }
        NextVideoPlayback(reads, origin.buffered(reads)).use { lease ->
            val player = requireNotNull(lease.attach(record, 100L))
            val fallback = player.copy(transportUrl = null)
            assertTrue(NextVideoPlayback.permitsOpen(player))
            assertTrue(NextVideoPlayback.permitsOpen(fallback))
            assertFalse(NextVideoPlayback.permitsOpen(player.copy(mountIdentity = Any())))
            assertFalse(NextVideoPlayback.permitsOpen(player.copy(playbackLease = null)))
            assertFalse(NextVideoPlayback.permitsOpen(fallback.copy(watchPartyVideoId = "different")))
            current = false
            assertFalse(NextVideoPlayback.permitsOpen(player))
            assertFalse(NextVideoPlayback.permitsOpen(fallback))
        }
        assertTrue(NextVideoPlayback.permitsOpen(record))
    }

    @Test fun stalledSeeksCannotStarveTheNextRead() {
        val blocked = java.util.concurrent.CountDownLatch(4)
        val unblock = java.util.concurrent.CountDownLatch(1)
        val calls = java.util.concurrent.atomic.AtomicInteger()
        val cancelled = java.util.concurrent.CountDownLatch(1)
        val src = EpisodeOrigin()
        val client = okhttp3.Call.Factory { req ->
            val call = src.client.newCall(req)
            object : okhttp3.Call by call {
                override fun clone(): okhttp3.Call = call.clone()
                override fun execute(): okhttp3.Response {
                    if (req.header("Range") == "bytes=32-115") {
                        calls.incrementAndGet()
                        blocked.countDown()
                        unblock.await(6, java.util.concurrent.TimeUnit.SECONDS)
                    }
                    return call.execute()
                }
                override fun cancel() {
                    call.cancel()
                    cancelled.countDown()
                }
            }
        }
        val requests = NextVideoRequests("test", client) { true }
        val sockets = mutableListOf<Socket>()
        NextVideoPlayback(requests, src.buffered(requests)).use { lease ->
            val incoming = requireNotNull(lease.attach(record, 101))
            val uri = URI(requireNotNull(incoming.transportUrl))
            try {
                repeat(4) {
                    val socket = Socket(uri.host, uri.port)
                    sockets.add(socket)
                    socket.getOutputStream().write(("GET ${uri.rawPath} HTTP/1.1\r\n" +
                        "Host: ${uri.authority}\r\nRange: bytes=32-115\r\n\r\n").toByteArray())
                }
                assertTrue(blocked.await(3, java.util.concurrent.TimeUnit.SECONDS))
                sockets.forEach { it.close() }
                assertArrayEquals(src.data.copyOf(16), incoming.read("bytes=0-15").body)
                assertEquals(4, calls.get())
                assertTrue(cancelled.await(1, java.util.concurrent.TimeUnit.SECONDS))
            } finally {
                unblock.countDown()
                sockets.forEach { it.close() }
            }
        }
    }

    private fun open(suffix: String): Playable {
        val src = EpisodeOrigin()
        val reads = src.connection()
        val reader = NextVideoPlayback(reads, src.buffered(reads))
        return requireNotNull(reader.attach(record.copy(watchPartyVideoId = suffix, mountIdentity = Any()), 71L))
    }

    @Test fun exitingOrReplacingBeforeTheNextFrameClosesTheUnboundReader() {
        val oneSession = NextVideoPublication()
        val second = open("e2")
        val third = open("e3")
        try {
            oneSession.publish(second)
            assertEquals(200, second.read().status)
            oneSession.publish(second)
            assertTrue(NextVideoPlayback.permitsOpen(second))
            oneSession.publish(third)
            assertFalse(NextVideoPlayback.permitsOpen(second))
            assertEquals(200, third.read().status)
            oneSession.close()
            assertFalse(NextVideoPlayback.permitsOpen(third))
            val late = open("late")
            try {
                oneSession.publish(late)
                assertFalse(NextVideoPlayback.permitsOpen(late))
            } finally { late.playbackLease?.close() }
        } finally {
            second.playbackLease?.close()
            third.playbackLease?.close()
            oneSession.close()
        }
    }

    @Test fun boundMountKeepsItsReaderUntilItsOwnDisposal() {
        val second = open("e2")
        val third = open("e3")
        try {
            NextVideoPublication().use { host ->
                host.publish(second)
                host.bound(second)
                host.publish(third)
                host.bound(second)
            }
            assertFalse(NextVideoPlayback.permitsOpen(third))
            assertTrue(NextVideoPlayback.permitsOpen(second))
            assertEquals(206, second.read("bytes=0-11").status)
        } finally {
            second.playbackLease?.close()
            third.playbackLease?.close()
        }
    }

    @Test fun aRejectedContinuationCannotLoopTheOpeningOrSpliceAnotherFile() {
        for (mode in listOf("expired", "ignored", "changed")) withPlayer { src ->
            val lease = playbackLease as NextVideoPlayback
            assertArrayEquals(src.data.copyOfRange(0, 12), read("bytes=0-11").body)
            src.edit = {
                when (mode) {
                    "expired" -> code(403)
                    "ignored" -> code(200)
                    else -> header("ETag", "\"another\"")
                }
            }
            val cross = read("bytes=24-119")
            assertArrayEquals(mode, src.data.copyOfRange(24, 32), cross.body)
            val count = src.requests.size
            assertFalse(mode, lease.usable())
            assertEquals(mode, 502, read("bytes=0-11").status)
            assertEquals(mode, 502, read("bytes=42-46").status)
            assertEquals(mode, count, src.requests.size)
            assertTrue(NextVideoPlayback.permitsOpen(copy(transportUrl = null)))
        }
    }
}
