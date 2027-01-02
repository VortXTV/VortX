package com.vortx.android.trailer

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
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
        private val readSize: Int = 2,
        private val onRead: (Int) -> Unit = {},
    ) : HttpURLConnection(URL("https://synthetic.invalid")) {
        var reads = 0
        fun audioMs() = reads * 1000L / 48_000
        var eofChecked = false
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
                super.read(b, off, minOf(len, readSize)).also {
                    if (it > 0) {
                        reads += it
                        onRead(reads)
                    }
                }
            override fun read(): Int = super.read().also { if (it >= 0) reads++ else eofChecked = true }
        }
    }

    private fun TrailerWindowReader.read(
        track: String, start: Long, stop: Long, length: Long, open: (Long) -> HttpURLConnection,
    ): ByteArray? {
        val out = ByteArrayOutputStream()
        val next = transfer(track, start, stop, length, out, open)?.next
        if (next == null) {
            assertEquals(0, out.size())
            return null
        }
        assertEquals(start + out.size(), next)
        return out.toByteArray()
    }

    @Test fun slowAudioFlowsWithoutSplittingOrTimingOutTheUpstreamRequest() {
        val data = ByteArray(TrailerWindowReader.WINDOW_SIZE) { (it % 233).toByte() }
        val response = Response(200, data, readSize = 1231)
        val flushTimes = mutableListOf<Long>()
        val out = object : ByteArrayOutputStream() {
            override fun flush() {
                flushTimes += response.audioMs()
                assertEquals(response.reads, size())
            }
        }
        val reader = TrailerWindowReader(nowMs = response::audioMs) { fail("no retry for a flowing track") }
        val length = data.size.toLong()
        assertEquals(length, reader.transfer("audio", 0, length - 1, length, out) { response }?.next)
        assertTrue(flushTimes.first() in 1L..500L)
        assertTrue(response.audioMs() > 20_000L && response.closed)
        assertArrayEquals(data, out.toByteArray())
    }

    @Test fun slowUnframedAudioKeepsItsIdleBudgetAndDrainsInBlocksOnlyAfterExactEof() {
        val data = ByteArray(TrailerWindowReader.WINDOW_SIZE) { (it % 239).toByte() }
        val response = Response(200, data, declared = null, readSize = 1231)
        val out = object : ByteArrayOutputStream() {
            override fun write(b: ByteArray, off: Int, len: Int) {
                assertTrue(response.eofChecked)
                assertTrue(len in 1..16_384)
                super.write(b, off, len)
            }
        }
        val reader = TrailerWindowReader(nowMs = response::audioMs) { fail("no retry for a flowing track") }
        val length = data.size.toLong()
        assertEquals(length, reader.transfer("audio", 0, length - 1, length, out) { response }?.next)
        assertTrue(response.audioMs() > 20_000L && response.closed)
        assertArrayEquals(data, out.toByteArray())
    }

    @Test fun cancellationStopsDrainingTheValidatedUnframedBody() {
        val response = Response(200, ByteArray(55_000), declared = null, readSize = 1711)
        val reader = TrailerWindowReader { fail("do not retry a cancelled transfer") }
        val out = object : ByteArrayOutputStream() {
            override fun flush() = Thread.currentThread().interrupt()
        }
        try {
            assertNull(reader.transfer("audio", 0, 54_999, 55_000, out) { response })
            assertTrue(response.eofChecked && response.closed)
            assertEquals(16_384, out.size())
        } finally {
            Thread.interrupted()
        }
    }

    @Test fun audioWindowsFitTheWatchdogAndOnlyUnframedAudioKeepsTheSmallerLimit() {
        for (framed in listOf(false, true)) {
            val reader = TrailerWindowReader { fail("a successful response cannot retry") }
            val out = ByteArrayOutputStream()
            val length = TrailerWindowReader.WINDOW_SIZE.toLong()
            var previous: TrailerWindowReader.Window? = null
            var pos = 0L
            var requests = 0
            while (pos < length) {
                assertEquals(1_048_576, TrailerWindowReader.requestSize(false, previous))
                val limit = TrailerWindowReader.requestSize(true, previous)
                val count = minOf(limit, (length - pos).toInt())
                if (!framed || pos == 0L) assertTrue(count * 1000L / 48_000 < 6_000)
                previous = reader.transfer("audio", pos, pos + count - 1, length, out) { offset ->
                    requests++
                    assertEquals(pos, offset)
                    Response(200, ByteArray(count), declared = if (framed) count.toLong() else null, readSize = 1133)
                } ?: error("incomplete response")
                pos = previous.next
            }
            assertEquals(if (framed) 2 else 6, requests)
            assertEquals(length, out.size().toLong())
        }
    }

    @Test fun aBrokenUpstreamRetriesOnlyTheUncommittedSuffix() {
        val data = ByteArray(78_901) { (it % 233).toByte() }
        val start = 91L
        val length = start + data.size
        val out = ByteArrayOutputStream()
        val offsets = mutableListOf<Long>()
        val reader = TrailerWindowReader { }
        val result = reader.transfer("track", start, length - 1, length, out) { offset ->
            offsets.add(offset)
            val from = (offset - start).toInt()
            assertEquals(out.size(), from)
            val range = "bytes $offset-${length - 1}/$length"
            when (offsets.size) {
                1 -> Response(206, data.copyOf(20_000), range, data.size.toLong(), readSize = 711)
                2 -> Response(206, data.copyOfRange(from, data.size), range, readSize = 509) {
                    if (it > 20_000) throw IOException("connection dropped")
                }
                else -> Response(206, data.copyOfRange(from, data.size), range, readSize = 877)
            }
        }
        assertEquals(listOf(start, start + 16_384, start + 32_768), offsets)
        assertEquals(length, result?.next)
        assertArrayEquals(data, out.toByteArray())
    }

    @Test fun progressDoesNotReplenishAttemptsAndADenialStillStopsTheTrack() {
        for (refused in listOf(false, true)) {
            val out = ByteArrayOutputStream()
            val offsets = mutableListOf<Long>()
            val reader = TrailerWindowReader { }
            assertNull(reader.transfer("track", 0, 99_999, 100_000, out) { offset ->
                offsets.add(offset)
                if (refused && offset > 0) Response(403)
                else Response(200, ByteArray(16_390), declared = 100_000 - offset, readSize = 1024)
            })
            val count = if (refused) 1 else 4
            assertEquals(count * 16_384, out.size())
            assertEquals(if (refused) 2 else 4, offsets.size)
            assertEquals(if (refused) 403 else null, reader.denial("track"))
        }
    }

    @Test fun failedWritesAndFlushesNeverReopenEvenAfterPartialDelivery() {
        for (failFlush in listOf(false, true)) {
            val reader = TrailerWindowReader { fail("downstream failure cannot retry") }
            val response = Response(200, ByteArray(65_536), readSize = 307)
            val out = object : ByteArrayOutputStream() {
                override fun write(b: ByteArray, off: Int, len: Int) {
                    if (size() > 0 && !failFlush) {
                        super.write(b, off, 3)
                        throw IOException("partial write")
                    }
                    super.write(b, off, len)
                }
                override fun flush() { if (failFlush) throw IOException("flush interrupted") }
            }
            assertNull(reader.transfer("track", 0, 65_535, 65_536, out) { response })
            assertEquals(if (failFlush) 16_384 else 16_387, out.size())
            assertEquals(if (failFlush) 16_384 else 32_768, response.reads)
            assertTrue(response.closed)
        }
    }

    @Test fun interruptionAndStalledOrExcessiveTransfersStopBeforeAnotherWrite() {
        for (step in listOf(0L, 20_001L, 10_000L)) {
            var now = 0L
            val reader = TrailerWindowReader(nowMs = { now }) { fail("no retry after cancellation") }
            val out = ByteArrayOutputStream()
            val response = Response(200, ByteArray(327_680), readSize = 16_384) {
                if (step == 0L && it > 16_384) Thread.currentThread().interrupt()
                now += step
            }
            try {
                assertNull(reader.transfer("track", 0, 327_679, 327_680, out) { response })
                assertEquals(when (step) { 0L -> 16_384; 20_001L -> 0; else -> 8 * 16_384 }, out.size())
                assertEquals(step == 0L, Thread.currentThread().isInterrupted)
                assertTrue(response.closed)
            } finally {
                Thread.interrupted()
            }
        }
    }

    @Test fun overrunWithholdsTheLastBlockAndUnframedResponsesUntilValidated() {
        for (declared in listOf(20_000L, null)) {
            val reader = TrailerWindowReader { fail("no retry on wrong length") }
            val out = ByteArrayOutputStream()
            val response = Response(200, ByteArray(50_000), declared = declared, readSize = 1507)
            assertNull(reader.transfer("track", 0, 19_999, 20_000, out) { response })
            assertEquals(if (declared == null) 0 else 16_384, out.size())
            assertEquals(20_001, response.reads)
            assertTrue(response.closed)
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
