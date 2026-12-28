package com.vortx.android.player

import android.net.Uri
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class PlaybackMeterTest {
    @Test fun intervalsUseScheduledReleaseTimesAndNeverInventSamplesAcrossGaps() {
        val frames = FrameReleaseTimes()
        assertNull(frames.take())
        frames.record(-1L)
        var at = 1_000_000_000L
        frames.record(at)
        for (ms in listOf(40, 41, 40, 20, 62)) {
            at += ms * 1_000_000L
            frames.record(at)
        }
        assertEquals(FramePacing(40.0, 62.0, 5), frames.take())
        assertNull(frames.take())
        frames.record(at)
        frames.record(at + 6_000_000_000L)
        assertNull(frames.take())
        repeat(2000) { frames.record(at + 7_000_000_000L + it * 10_000_000L) }
        val measured = checkNotNull(frames.take())
        assertEquals(10.0, measured.p95Ms, 0.0)
        assertTrue(measured.count in 2..512)
        frames.reset()
        frames.record(at + 27_000_000_000L)
        assertNull(frames.take())
    }

    @Test fun historyShowsActualElapsedFlowAndContiguousBoundsOnly() = runBlocking {
        var at = 0L
        var reading = MeterReading(positionS = 2.25, endS = 6.25, bytes = 720L, dropped = 6)
        val meter = MeterSampler({ PlaybackMeter(read = { reading }) }) { at }
        val first = checkNotNull(meter.sample { true }).single()
        assertEquals(4.0, first.aheadS)
        assertEquals(2.25, first.positionS)
        assertEquals(6.25, first.endS)
        assertNull(first.inputMbps)
        reading = reading.copy(positionS = 8.0, endS = 7.5, bytes = 1_500_720)
        at += 1500
        val next = checkNotNull(meter.sample { true }).last()
        assertEquals(8.0, next.inputMbps)
        assertNull(next.aheadS)
        assertNull(next.endS)
        reading = reading.copy(positionS = -1.0, endS = Double.NaN, aheadS = 5.5,
            bytes = null, bytesPerSecond = 125_000.0, dropped = -1, decoderDrops = -3,
            mistimed = -1, avSyncMs = Double.POSITIVE_INFINITY)
        at += 1000
        val native = checkNotNull(meter.sample { true }).last()
        assertNull(native.positionS)
        assertNull(native.endS)
        assertEquals(5.5, native.aheadS)
        assertEquals(1.0, native.inputMbps)
        assertNull(native.dropped)
        assertNull(native.decoderDrops)
        assertNull(native.mistimed)
        assertNull(native.avSyncMs)
        reading = reading.copy(aheadS = Double.NaN, bytesPerSecond = -1.0)
        at += 1000
        val missing = checkNotNull(meter.sample { true }).last()
        assertNull(missing.aheadS)
        assertNull(missing.inputMbps)
        meter.close()
    }

    @Test fun samplesAreBoundedByTimeAndCountAndRetireOnReplacementOrClockChange() = runBlocking {
        var at = 0L
        var reading: MeterReading? = MeterReading(aheadS = 0.0, bytes = 40)
        var closed = 0
        val meter = MeterSampler({ PlaybackMeter(read = { reading }, close = { closed++ }) }) { at }
        var latest = emptyList<MeterPoint>()
        repeat(90) {
            at += 1100
            latest = checkNotNull(meter.sample { true })
        }
        assertTrue(latest.size in 26..29)
        assertTrue(at - latest.first().atMs <= 30_000)
        assertEquals(0.0, latest.last().inputMbps)
        repeat(60) {
            at++
            latest = checkNotNull(meter.sample { true })
        }
        assertTrue(latest.size <= 31)
        at = 100L
        assertNull(checkNotNull(meter.sample { true }).single().inputMbps)
        at += 6000
        assertNull(checkNotNull(meter.sample { true }).single().inputMbps)
        reading = null
        assertNull(meter.sample { true })
        assertEquals(1, closed)
        reading = MeterReading(bytes = 4_000_000L)
        assertNull(checkNotNull(meter.sample { true }).single().inputMbps)
        meter.close()
        meter.close()
        assertEquals(2, closed)
    }

    @Test fun anExpiredOwnerOrCancelledNativeReadNeverPublishesAndAlwaysDetaches() = runBlocking {
        var active = false
        var opened = 0
        var closed = 0
        var read: suspend () -> MeterReading? = { active = false; MeterReading(dropped = 2) }
        val sampler = MeterSampler({
            opened++
            PlaybackMeter(read = { read() }, close = { closed++ })
        }) { 5000L }
        assertNull(sampler.sample { active })
        assertEquals(0, opened)
        active = true
        assertNull(sampler.sample { active })
        assertEquals(1, closed)
        active = true
        read = { throw IllegalStateException("closed") }
        assertNull(sampler.sample { active })
        read = { throw UnsatisfiedLinkError() }
        assertNull(sampler.sample { active })
        read = { throw CancellationException("gone") }
        try {
            sampler.sample { active }
            fail("Cancellation must escape")
        } catch (_: CancellationException) {
            assertEquals(4, opened)
            assertEquals(opened, closed)
        }
    }

    @UnstableApi
    @Test fun primaryByteCountIsPassiveAndNeverCrossesAnInflightDemandChange() {
        val input = MeterInput()
        var count = 3
        var calls = 0
        var hook = {}
        val headers = mapOf("Content-Range" to listOf("bytes 48-63/64"))
        val source = object : DataSource {
            override fun getUri(): Uri? = null
            override fun getResponseHeaders() = headers
            override fun addTransferListener(transferListener: TransferListener) = error("no permanent listener")
            override fun open(dataSpec: DataSpec): Long = error("unexpected open")
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                calls++
                hook()
                if (count == -2) throw IOException("synthetic")
                return count
            }
            override fun close() = Unit
        }
        val reader = input.metered { source }.createDataSource()
        assertSame("Metering must leave response range evidence intact", headers, reader.responseHeaders)
        fun read() = reader.read(ByteArray(8), 0, 8)
        assertEquals(3, read())
        val first = input.start()
        assertEquals(0L, first.get())
        assertEquals(3, read())
        count = -1
        assertEquals(-1, read())
        count = -2
        assertThrows(IOException::class.java) { read() }
        assertEquals(3L, first.get())
        assertSame(headers, reader.responseHeaders)
        count = 7
        var current = first
        hook = { current = input.start() }
        assertEquals(7, read())
        assertEquals(0L, current.get())
        assertFalse(input.current(first))
        assertTrue(input.current(current))
        hook = {}
        input.stop(first)
        assertEquals(7, read())
        assertEquals(7L, current.get())
        input.stop(current)
        assertFalse(input.current(current))
        assertEquals(7, read())
        assertEquals(7L, current.get())
        assertEquals(7, calls)
    }
}
