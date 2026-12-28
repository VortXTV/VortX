package com.vortx.android.player.mpv

import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import org.junit.Assert.*
import org.junit.Test

class MpvMeterTest {
    private val state = PlayerState(metadata = PlaybackMetadata(1920, 1080, audioSelected = true,
        audioChannels = 2, audioCodec = "aac", audioTrackId = 4),
        audioTracks = listOf(PlayerTrack(4, "", "en", selected = true, channels = 2)))
    private val props = mutableMapOf(
        "vid" to "5", "video-params/w" to "1920", "video-params/h" to "1080", "aid" to "4",
        "audio-codec-name" to "aac", "audio-params/channel-count" to "2", "audio-params/format" to "floatp",
        "demuxer-cache-duration" to "3.2", "demuxer-cache-time" to "5.5", "time-pos" to "2.0",
        "demuxer-cache-state" to """{"raw-input-rate":800000,"private":"sensitive"}""",
        "frame-drop-count" to "12", "decoder-frame-drop-count" to "2", "mistimed-frame-count" to "4",
        "avsync" to "-0.012", "video-bitrate" to "6500000", "container-fps" to "30",
    )
    private fun sample(input: PlayerState = state, active: () -> Boolean = { true }, tick: () -> Unit = {}) =
        readMpvMeter(input, active, { props[it] }, { props[it]?.toIntOrNull() },
            { if (it == "demuxer-cache-duration") tick(); props[it]?.toDoubleOrNull() })

    @Test fun demuxerAndOutputCountersStaySeparateFromSourceClaims() {
        val read = checkNotNull(sample())
        assertEquals(3.2, read.aheadS)
        assertEquals(5.5, read.endS)
        assertEquals(2.0, read.positionS)
        assertEquals(800_000.0, read.bytesPerSecond)
        assertEquals(12, read.dropped)
        assertEquals(2, read.decoderDrops)
        assertEquals(4, read.mistimed)
        assertEquals(-12.0, read.avSyncMs)
        assertNull(read.pacing)
        assertFalse(read.toString().contains("sensitive"))
        for (raw in listOf("""{"raw-input-rate":"800000"}""", "bad", "[]", "{}", """{"raw-input-rate":-1}""")) {
            props["demuxer-cache-state"] = raw
            assertNull(checkNotNull(sample()).bytesPerSecond)
        }
        props["demuxer-cache-state"] = """{"raw-input-rate":0}"""
        assertEquals(0.0, checkNotNull(sample()).bytesPerSecond)
    }

    @Test fun onlyTheCacheIntervalContainingTheActualPlayheadIsShown() {
        fun ranges(vararg spans: String) {
            props["demuxer-cache-state"] = """{"raw-input-rate":3,"seekable-ranges":[${spans.joinToString()}]}"""
        }
        val near = """{"start":0.75,"end":4.25}"""
        val far = """{"start":80,"end":120}"""
        ranges(far, near)
        val range = checkNotNull(sample()?.cacheRange)
        assertEquals(0.75, range.start, 0.0)
        assertEquals(4.25, range.endInclusive, 0.0)
        ranges(far)
        assertNull(sample()?.cacheRange)
        ranges(near, """{"start":1,"end":4.5}""")
        assertNull(sample()?.cacheRange)
        ranges("""{"start":"0","end":4.5}""")
        assertNull(sample()?.cacheRange)
        assertEquals(3.0, sample()?.bytesPerSecond)
        ranges("""{"start":3,"end":1}""")
        assertNull(sample()?.cacheRange)
    }

    @Test fun activeEntryAndSelectorsAreCheckedAroundEveryReading() {
        var allowed = true
        assertNull(sample(active = { allowed }) { allowed = false })
        assertNull(sample { props["vid"] = "9" })
        assertNull(sample { props["aid"] = "3" })
        assertNull(sample())
        assertNull(sample(PlayerState()))
        val audioOnly = state.copy(metadata = state.metadata.copy(width = 0, height = 0))
        props["aid"] = "4"
        val read = checkNotNull(sample(audioOnly))
        assertNull(read.dropped)
        assertNull(read.mistimed)
        assertNull(read.avSyncMs)
        assertEquals(3.2, read.aheadS)
    }
}
