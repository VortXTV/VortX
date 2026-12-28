package com.vortx.android.iptv

import com.vortx.android.assertDiagnosticOmits
import org.junit.Assert.*
import org.junit.Test

internal const val recordRoot = "https://watch.example/live/news/index.m3u8"

internal fun recordList(first: Int = 51) = """#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:$first
#EXTINF:6.000,
$first.ts
#EXTINF:5.125,
${first + 1}.ts
"""

/** Single-program PAT, AVC PMT, then a video PES. No actual recording. */
internal fun recordPackets(): ByteArray {
    fun packet(pid: Int, vararg data: Int): ByteArray = ByteArray(188) { 0xff.toByte() }.apply {
        this[0] = 0x47
        this[1] = (0x40 or (pid shr 8)).toByte()
        this[2] = pid.toByte()
        this[3] = 0x10
        data.forEachIndexed { index, value -> this[4 + index] = value.toByte() }
    }
    val pat = packet(0, 0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0, 0xe8, 0xf9, 0x5e, 0x7d)
    val pmt = packet(256, 0, 2, 0xb0, 18, 0, 1, 0xc1, 0, 0, 0xe1, 1, 0xf0, 0, 0x1b, 0xe1, 1, 0xf0, 0, 0x4f, 0xc4, 0x3d, 0x1b)
    val video = packet(257, 0, 0, 1, 0xe0, 0, 0, 0x80, 0, 0, 0, 0, 1, 0x65)
    return pat + pmt + video
}

class LiveRecordSourceTest {
    @Test fun clearMediaListHasStableIdentityAndNeverLogsUrls() {
        val first = requireNotNull(LiveRecordPlaylist.parse(recordRoot, recordList()))
        assertEquals(6, first.targetSeconds)
        assertEquals(listOf(51L, 52L), first.entries.map { it.sequence })
        assertEquals(5125L, first.entries.last().durationMs)
        assertEquals("https://watch.example/live/news/52.ts", first.entries.last().url)
        assertDiagnosticOmits(first, "example")
        assertFalse(first.entries.last().toString().contains("example"))
        assertTrue(first.after(first.entries.last())!!.isEmpty())
        val next = LiveRecordPlaylist.parse(recordRoot, recordList(52).replace("6.000", "5.125"))!!
        assertEquals(listOf(53L), next.after(first.entries.last())!!.map { it.sequence })
        for (bad in listOf(recordList(52), recordList(55), recordList(48), recordList().replace("52.ts", "54.ts"))) {
            assertNull(LiveRecordPlaylist.parse(recordRoot, bad)!!.after(first.entries.last()))
        }
    }

    @Test fun untrustedPathsAndUnclearFormatsHaveNoCapturePlan() {
        for (root in listOf("http://watch.example/index.m3u8", "https://127.0.0.1/live.m3u8",
            "https://name:password@watch.example/news.m3u8", "$recordRoot?token=secret", "$recordRoot#other",
            "https://watch.example/live/person/pass/1.m3u8", "https://watch.example/secret%20path/index.m3u8",
            "https://watch.example/live/../index.m3u8", "https://watch.example/video.mp4")) {
            assertNull(root, LiveRecordPlaylist.parse(root, recordList()))
        }
        for (url in listOf("https://another.example/51.ts", "../51.ts", "51.ts?signature=1", "//other.example/51.ts",
            "/elsewhere/51.ts", "51.m4s", "file:///51.ts", "52.ts", "51%2ets")) {
            assertNull(url, LiveRecordPlaylist.parse(recordRoot, recordList().replace("51.ts", url)))
        }
        val tags = listOf("KEY:METHOD=NONE", "KEY:METHOD=AES-128,URI=k", "SESSION-KEY:METHOD=SAMPLE-AES",
            "MAP:URI=init.mp4", "PART:URI=part.ts", "STREAM-INF:BANDWIDTH=1", "ENDLIST", "DISCONTINUITY",
            "GAP", "BYTERANGE:56@0", "MEDIA-SEQUENCE:53", "TARGETDURATION:8", "DEFINE:NAME=abc", "CUSTOM:1")
        for (tag in tags) assertNull(tag, LiveRecordPlaylist.parse(recordRoot, recordList() + "#EXT-X-$tag\n"))
        for (line in listOf("#EXTM3U", "#EXT-X-MEDIA-SEQUENCE:51", "#EXT-X-TARGETDURATION:6", "#EXTINF:5.125,")) {
            assertNull(line, LiveRecordPlaylist.parse(recordRoot, recordList().replace(line, "")))
        }
        assertNull(LiveRecordPlaylist.parse(recordRoot, recordList().replace("5.125", "0.000")))
        assertNull(LiveRecordPlaylist.parse(recordRoot, recordList().replace("5.125", "NaN")))
        assertNull(LiveRecordPlaylist.parse(recordRoot, recordList().replace("5.125", "99.125")))
    }

    @Test fun publicOriginStillRejectsOpaqueCredentialOrPrivateNetworkPaths() {
        for (url in listOf("https://tv.localhost/hls.m3u8", "https://tv.lan/hls.m3u8", "https://service.home.arpa/hls.m3u8",
            "https://watch.example/token/index.m3u8", "https://watch.example/12345/67890.m3u8",
            "https://watch.example/live/32453234/87651.m3u8", "https://watch.example/hls/B391af217baf82456BB2/index.m3u8")) {
            assertFalse(url, LiveRecordPlaylist.acceptsRoot(url))
        }
    }

    @Test fun checksBothPsiChecksumsAndTheProgrammeAndClockReferences() {
        val media = recordPackets()
        assertTrue(LiveRecordMedia.accepts(media))
        for ((index, value, crc) in listOf(
            Triple(4, 2, 0x72e9daa3), Triple(9, 4, 0x7e238f4e), Triple(14, 0, 0x4e1c919c), Triple(12, 0xdb, 0x449a38f9))) {
            val mutated = media.clone()
            mutated[188 + 5 + index] = value.toByte()
            repeat(4) { mutated[188 + 22 + it] = (crc ushr (8 * (3 - it))).toByte() }
            assertFalse("PMT field $index", LiveRecordMedia.accepts(mutated))
        }
        for (index in listOf(17, 188 + 22)) {
            assertFalse("CRC at $index", LiveRecordMedia.accepts(media.clone().apply { this[index] = 0 }))
        }
    }

    @Test fun rejectsMalformedPesHeadersAndLengths() {
        for ((index, value) in listOf(7 to 0xc0, 10 to 0, 11 to 0x40, 12 to 0xff)) {
            assertFalse("PES field $index", LiveRecordMedia.accepts(recordPackets().apply { this[376 + index] = value.toByte() }))
        }
    }

    @Test fun rejectScrambledDamagedOrOpaqueMediaBeforeStorage() {
        val media = recordPackets()
        assertTrue(LiveRecordMedia.accepts(media))
        for ((index, value) in listOf(188 to 0, 1 to 0x80, 379 to 0xd0, 379 to 0,
            379 to 0x30, 188 + 17 to 0xdb, 382 to 0, 386 to 0xb0)) {
            assertFalse("offset $index", LiveRecordMedia.accepts(media.clone().apply { this[index] = value.toByte() }))
        }
        assertFalse(LiveRecordMedia.accepts(media.copyOf(media.size - 1)))
        assertFalse(LiveRecordMedia.accepts(ByteArray(188 * 8) { if (it % 188 == 0) 0x47 else 0 }))
        assertFalse(LiveRecordMedia.accepts("<html>error</html>".toByteArray()))
    }
}
