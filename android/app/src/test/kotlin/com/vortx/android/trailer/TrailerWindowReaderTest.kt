package com.vortx.android.trailer

import java.io.ByteArrayInputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import org.junit.Assert.*
import org.junit.Test

class TrailerWindowReaderTest {
    private class Response(
        private val status: Int,
        private val data: ByteArray = byteArrayOf(0, 1, 2, 3),
        private val range: String? = null,
        private val declared: Long? = data.size.toLong(),
    ) : HttpURLConnection(URL("https://synthetic.invalid")) {
        var reads = 0
        var closed = false
        override fun connect() = Unit
        override fun usingProxy() = false
        override fun disconnect() { closed = true }
        override fun getResponseCode() = status
        override fun getHeaderField(name: String?) = when (name) {
            "Content-Range" -> range
            "Content-Length" -> declared?.toString()
            else -> null
        }
        override fun getInputStream() = object : ByteArrayInputStream(data) {
            override fun read(b: ByteArray, off: Int, len: Int): Int =
                super.read(b, off, minOf(len, 2)).also { if (it > 0) reads += it }
            override fun read(): Int = super.read().also { if (it >= 0) reads++ }
        }
    }

    @Test fun anAccessRefusalIsTerminalEvenWhenTheDecoderReconnects() {
        val reader = TrailerWindowReader { fail("no delay on refusal") }
        for (code in listOf(401, 403, 407, 410, 429, 451)) {
            val denied = Response(code)
            assertNull(reader.read("track-$code", 4, 7, 12) { denied })
            assertTrue(denied.closed)
            assertEquals(0, denied.reads)
            assertEquals(code, reader.denial("track-$code"))
            assertNull(reader.read("track-$code", 8, 11, 12) { error("reopened denied track") })
        }
        assertNotNull(reader.read("different-track", 0, 3, 12) { Response(200) })
    }

    @Test fun retriesAreLimitedToTransientFailures() {
        var opens = 0
        val delays = mutableListOf<Long>()
        val reader = TrailerWindowReader { delays.add(it) }
        val data = reader.read("track", 0, 3, 12) {
            when (++opens) {
                1 -> throw IOException("timeout")
                2 -> Response(503)
                else -> Response(200)
            }
        }
        assertArrayEquals(byteArrayOf(0, 1, 2, 3), data)
        assertEquals(listOf(300L, 600L), delays)
        opens = 0
        assertNull(reader.read("track", 4, 7, 12) { opens++; Response(502) })
        assertEquals(4, opens)
        opens = 0
        assertNull(reader.read("track", 4, 7, 12) { opens++; Response(404) })
        assertEquals(1, opens)
    }

    @Test fun prematureEofRetriesWithoutReturningAPartialBody() {
        val reader = TrailerWindowReader { }
        val short = Response(200, byteArrayOf(6, 5), declared = 4)
        var opens = 0
        val result = reader.read("track", 0, 3, 12) {
            if (++opens == 1) short else Response(200)
        }
        assertTrue(short.closed)
        assertEquals(2, opens)
        assertArrayEquals(byteArrayOf(0, 1, 2, 3), result)
    }

    @Test fun correctPartialResponsesAndArbitrarilySplitReadsKeepTheirBytePositions() {
        val reader = TrailerWindowReader { fail("valid response should not retry") }
        val first = Response(206, range = "bytes 4-7/12")
        assertArrayEquals(byteArrayOf(0, 1, 2, 3), reader.read("track", 4, 7, 12) { first })
        assertEquals(4, first.reads)
        assertTrue(first.closed)
        val tail = Response(206, byteArrayOf(4, 5), range = "bytes 8-9/12")
        assertArrayEquals(byteArrayOf(4, 5), reader.read("track", 8, 11, 12) { tail })
        assertArrayEquals(byteArrayOf(6, 7), reader.read("track", 10, 11, 12) {
            Response(200, byteArrayOf(6, 7), declared = null)
        })
    }

    @Test fun malformedWindowsNeverLeakTheWrongOffsetOrReadAnUnboundedBody() {
        val reader = TrailerWindowReader { fail("invalid response should not retry") }
        for (response in listOf(
            Response(206), Response(206, range = "bytes 0-3/12"),
            Response(206, range = "bytes 4-7/20"), Response(206, range = "bytes 4-10/12"),
            Response(206, range = "bytes 4-6/12"), Response(200, declared = 10_000_000L),
            Response(200, ByteArray(10_000), declared = null),
        )) {
            assertNull(reader.read("track", 4, 7, 12) { response })
            assertTrue(response.reads <= 5 && response.closed)
        }
        assertNull(reader.read("track", 2, 1, 12) { error("invalid bounds") })
        assertNull(reader.read("track", 0, 1_048_576, 2_000_000) { error("oversized window") })
    }
}
