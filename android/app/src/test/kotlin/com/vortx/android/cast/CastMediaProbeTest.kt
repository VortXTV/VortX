package com.vortx.android.cast

import com.vortx.android.cast.CastMediaProbe.Headers
import com.vortx.android.model.Playable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.test.runTest
import okhttp3.Request
import org.junit.Assert.*
import org.junit.Test

class CastMediaProbeTest {
    private val source = Playable(url = "https://media.example/stream", title = "Current")

    @Test fun sourceTimeoutIsDistinctFromAnUnsupportedFormatOrCancellation() = runTest {
        var timeouts = 0
        val expired: () -> Unit = { timeouts++ }
        assertNull(CastMediaProbe.resolve(source, { true }, onTimeout = expired) { awaitCancellation() })
        assertEquals(1, timeouts)
        assertNull(CastMediaProbe.resolve(source, { true }, onTimeout = expired) { throw java.net.SocketTimeoutException() })
        assertEquals(2, timeouts)
        assertNull(CastMediaProbe.resolve(source, { true }, onTimeout = expired) { Headers(200, "audio/aac") })
        var current = true
        assertNull(CastMediaProbe.resolve(source, { current }, onTimeout = expired) {
            current = false
            throw java.io.InterruptedIOException()
        })
        kotlinx.coroutines.withTimeoutOrNull(200L) {
            CastMediaProbe.resolve(source, { true }, onTimeout = expired) { awaitCancellation() }
        }
        assertEquals(2, timeouts)
    }

    @Test fun `supported evidence identifies extensionless playback with or without HEAD`() = runTest {
        val types = mapOf(
            "video/mp4" to "video/mp4", "video/webm" to "video/webm",
            "application/vnd.apple.mpegurl" to "application/x-mpegURL",
            "application/x-mpegURL" to "application/x-mpegURL",
            "application/dash+xml" to "application/dash+xml",
        )
        for ((mime, expected) in types) {
            for (initial in listOf(null, Headers(405), Headers(501), Headers(200), Headers(200, "application/octet-stream"))) {
                val calls = mutableListOf<Request>()
                val result = CastMediaProbe.resolve(source, { true }) { request ->
                    calls += request
                    if (calls.size == 1 && initial != null) initial else Headers(206, "$mime; charset=UTF-8")
                }
                assertEquals(source.url, result?.url)
                assertEquals(expected, result?.contentType)
                assertEquals(if (initial == null) listOf("HEAD") else listOf("HEAD", "GET"), calls.map { it.method })
                calls.forEach {
                    assertNull(it.header("Cookie"))
                    assertNull(it.header("Authorization"))
                    assertEquals(if (it.method == "GET") "bytes=0-0" else null, it.header("Range"))
                }
            }
        }
    }

    @Test fun `normalise compatible video aliases without accepting audio as an MP4`() = runTest {
        for ((type, expected) in listOf("video/x-m4v" to "video/mp4", "Video/M4V; codecs=avc1" to "video/mp4",
            "application/mpegurl" to "application/x-mpegURL", "audio/mp4" to null, "audio/x-m4a" to null)) {
            var requests = 0
            val result = CastMediaProbe.resolve(source, { true }) { requests++; Headers(200, type) }
            assertEquals(type, expected, result?.contentType)
            assertEquals(1, requests)
        }
    }

    @Test fun legacyHlsMimeRequiresAnObservedVideoAndAnEligiblePlaylist() = runTest {
        for (mime in listOf("audio/x-mpegurl", "Audio/MPEGURL; charset=utf-8")) {
            for (video in listOf(true, false)) {
                val methods = mutableListOf<String>()
                val result = CastMediaProbe.resolve(source, { true }, observedVideo = video) {
                    methods += it.method
                    Headers(200, mime)
                }
                assertEquals(if (video) "application/x-mpegURL" else null, result?.contentType)
                assertEquals(listOf("HEAD"), methods)
            }
            var calls = 0
            val redirected = CastMediaProbe.resolve(source, { true }, observedVideo = true) {
                if (++calls == 1) Headers(302, location = "/video.M3U8") else Headers(200, mime)
            }
            assertEquals("application/x-mpegURL", redirected?.contentType)
            var ranges = 0
            val ranged = CastMediaProbe.resolve(source, { true }, observedVideo = true) {
                if (++ranges == 1) Headers(405) else Headers(206, mime)
            }
            assertEquals("application/x-mpegURL", ranged?.contentType)
            assertEquals(2, ranges)
            var conflicts = 0
            assertNull(CastMediaProbe.resolve(source, { true }, observedVideo = true) {
                if (++conflicts == 1) Headers(302, location = "/movie.mp4") else Headers(200, mime)
            })
        }
        assertNull(CastMediaProbe.resolve(source, { true }, observedVideo = true) { Headers(200, "audio/aac") })
        assertNull(CastMediaProbe.resolve(source.copy(headers = mapOf("Cookie" to "fixture")), { true },
            observedVideo = true) { error("private transport") })
    }

    @Test fun `no speculative reads of known or ineligible transports`() = runTest {
        val direct = source.copy(url = "https://media.example/a.m3u8?key=example")
        assertEquals("application/x-mpegURL", CastMediaProbe.resolve(direct, { true }) { error("probe") }?.contentType)
        for (item in listOf(source.copy(url = "https://media.example/stream?key=example"),
            source.copy(url = "https://id@media.example/stream"), source.copy(communityJsTransport = true),
            source.copy(headers = mapOf("Cookie" to "example")), source.copy(isTorrent = true),
            source.copy(playbackLease = AutoCloseable { }), source.copy(url = "http://localhost/stream"))) {
            assertNull(CastMediaProbe.resolve(item, { true }) { error("probe") })
        }
        assertNull(CastMediaProbe.resolve(source, { false }) { error("retired owner") })
    }

    @Test fun `typed failures and unknown range responses leave the local player alone`() = runTest {
        for (status in listOf(401, 403, 404, 429, 500, 503)) {
            var calls = 0
            assertNull(CastMediaProbe.resolve(source, { true }) { calls++; Headers(status, "video/mp4") })
            assertEquals(1, calls)
        }
        for (type in listOf("text/html", "application/json", "video/x-msvideo", "text/plain", "audio/mp4",
            "application/xml", "video/unknown", "video/mpeg", "image/png", "video/mp4, video/webm")) {
            var calls = 0
            assertNull(CastMediaProbe.resolve(source, { true }) { calls++; Headers(200, type) })
            assertEquals(1, calls)
        }
        var reads = 0
        assertNull(CastMediaProbe.resolve(source, { true }) { reads++; Headers(200) })
        assertEquals(2, reads)
    }

    @Test fun `only validated redirects are reused and retain the range limit`() = runTest {
        for (target in listOf("http://media.example/file", "https://localhost/file", "https://other.example/file",
            "/file?token=sample", "/stream", "//id@media.example/file", "/file#sample")) {
            var count = 0
            assertNull(CastMediaProbe.resolve(source, { true }) { count++; Headers(302, location = target) })
            assertEquals(1, count)
        }
        val hops = mutableListOf<String>()
        val result = CastMediaProbe.resolve(source, { true }) {
            hops += it.method
            when (hops.size) {
                1 -> Headers(405)
                2 -> Headers(302, location = "/file")
                else -> {
                    assertEquals("bytes=0-0", it.header("Range"))
                    Headers(206, "video/mp4")
                }
            }
        }
        assertEquals(listOf("HEAD", "GET", "GET"), hops)
        assertEquals("https://media.example/file", result?.url)
        var count = 0
        assertNull(CastMediaProbe.resolve(source, { true }) { Headers(302, location = "/hop${++count}") })
        assertEquals(4, count)
    }

    @Test fun `stale owners deadline and cancellation cannot dispatch`() = runTest {
        for (first in listOf(Headers(405), Headers(200, "video/mp4"), Headers(302, location = "/file"))) {
            var current = true
            var count = 0
            assertNull(CastMediaProbe.resolve(source, { current }) { count++; current = false; first })
            assertEquals(1, count)
        }
        var stopped = false
        assertNull(CastMediaProbe.resolve(source, { true }) { try { awaitCancellation() } finally { stopped = true } })
        assertTrue(stopped)
        val request = async { CastMediaProbe.resolve(source, { true }) { throw CancellationException("retired") } }
        try {
            request.await()
            fail("Owner cancellation was swallowed")
        } catch (_: CancellationException) { }
    }
}
