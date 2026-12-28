package com.vortx.android.iptv

import com.vortx.android.communityjs.CommunityJsHttpPolicy
import com.vortx.android.model.Playable
import java.time.OffsetDateTime

internal fun Playable.isLiveRecordTransport(): Boolean =
    isLive && !isTrailer && !isTorrent && !viaStreamingServer && !communityJsTransport &&
        privateSession == null && playbackLease == null && downloadedPlaybackAdmission == null &&
        providerRenewal == null && streamingServerRoute == null && transportUrl == null &&
        headers.isEmpty() && userAgent == null && audioUrl == null &&
        externalSubtitles.isEmpty() && externalSubtitleTracks.isEmpty() && LiveRecordPlaylist.acceptsRoot(url)

internal fun liveRecordSeek(duration: Long, edge: Long, position: Long, delta: Long?): Long? {
    if (duration <= 0L || edge !in 0L until duration) return null
    if (delta == null) return edge
    val here = position.coerceIn(0L, duration)
    return (here + delta).coerceIn(0L, maxOf(here, edge))
}

/** Only a direct, anonymous media playlist, never a variant chooser or a credential-bearing route. */
internal class LiveRecordPlaylist private constructor(val targetSeconds: Int, val entries: List<Entry>) {
    data class Entry(val sequence: Long, val url: String, val durationMs: Long, val broadcastMs: Long? = null) {
        override fun toString() = "Live segment $sequence"
    }

    /** The exact previous segment must still be in the window. A reset or missed update ends this run. */
    fun after(last: Entry): List<Entry>? {
        val index = entries.indexOf(last)
        return if (index < 0) null else entries.drop(index + 1)
    }

    companion object {
        const val MAX_PLAYLIST = 256 * 1024
        private val slug = Regex("[a-zA-Z0-9_-]{1,16}")
        private val reserved = setOf("token", "user", "pass", "password", "auth", "secret", "login", "key", "api")
        private val local = listOf(".localhost", ".local", ".internal", ".lan", ".home.arpa")
        private val file = Regex("[a-zA-Z0-9_-]{1,48}\\.ts")
        private val duration = Regex("#EXTINF:([0-9]{1,2})(?:\\.([0-9]{1,6}))?,")
        private val sequence = Regex("#EXT-X-MEDIA-SEQUENCE:[0-9]{1,16}")
        private val target = Regex("#EXT-X-TARGETDURATION:[0-9]{1,2}")
        private val version = Regex("#EXT-X-VERSION:[1-7]")

        fun acceptsRoot(url: String): Boolean {
            val admitted = CommunityJsHttpPolicy.admit(url) ?: return false
            if (admitted.toString() != url || !admitted.isHttps || admitted.port != 443 ||
                admitted.query != null || admitted.fragment != null || '.' !in admitted.host ||
                !admitted.host.last().isLetter() || local.any(admitted.host::endsWith)) return false
            val path = admitted.pathSegments
            if (path.size !in 1..3 || !path.last().endsWith(".m3u8") || '%' in url) return false
            val parts = path.dropLast(1) + path.last().removeSuffix(".m3u8")
            if (parts.any { !slug.matches(it) || it.lowercase() in reserved }) return false
            // A route of arbitrary username/password/stream components cannot prove anonymity.
            val standard = path.first() in setOf("live", "hls", "tv", "channels")
            val index = path.last() in setOf("index.m3u8", "playlist.m3u8", "media.m3u8", "stream.m3u8")
            return when (path.size) {
                1 -> true
                2 -> standard || index
                else -> standard && index
            }
        }

        fun segmentUrl(root: String, raw: String): String? {
            val base = root.substringBeforeLast('/') + "/"
            val name = raw.removePrefix(base)
            return if (file.matches(name)) base + name else null
        }

        fun parse(root: String, text: String): LiveRecordPlaylist? {
            if (text.length > MAX_PLAYLIST || !acceptsRoot(root)) return null
            val lines = text.lineSequence().iterator()
            if (!lines.hasNext() || lines.next() != "#EXTM3U") return null
            var seconds: Int? = null
            var first: Long? = null
            var pending: Long? = null
            var broadcastMs: Long? = null
            var dated = false
            var hasVersion = false
            val children = mutableSetOf<String>()
            val rows = mutableListOf<Entry>()
            for (line in lines) {
                when {
                    line.isEmpty() -> continue
                    version.matches(line) && !hasVersion -> hasVersion = true
                    target.matches(line) && seconds == null -> seconds = line.substringAfter(':').toInt().takeIf { it in 1..30 } ?: return null
                    sequence.matches(line) && first == null -> first = line.substringAfter(':').toLong()
                    line == "#EXT-X-INDEPENDENT-SEGMENTS" -> Unit
                    line.startsWith("#EXT-X-PROGRAM-DATE-TIME:") && !dated -> {
                        val declared = runCatching {
                            OffsetDateTime.parse(line.substringAfter(':')).toInstant().toEpochMilli()
                        }.getOrNull()?.takeIf { it in 1..Long.MAX_VALUE - 86_400_000 } ?: return null
                        if (broadcastMs != null && kotlin.math.abs(declared - broadcastMs) > 1) return null
                        broadcastMs = declared
                        dated = true
                    }
                    line.startsWith("#EXTINF:") && pending == null -> {
                        val parts = duration.matchEntire(line)?.groupValues ?: return null
                        val ms = parts[1].toLong() * 1000 + parts[2].take(3).padEnd(3, '0').toLong()
                        if (ms !in 250L..(seconds ?: return null) * 1000L + 499L) return null
                        pending = ms
                    }
                    // Unsupported tags include keys (even METHOD=NONE), parts, maps, gaps and end markers.
                    line.startsWith('#') -> return null
                    else -> {
                        val child = segmentUrl(root, line) ?: return null
                        if (rows.size >= 2048 || !children.add(child)) return null
                        val length = pending ?: return null
                        rows += Entry((first ?: return null) + rows.size, child, length, broadcastMs)
                        broadcastMs = broadcastMs?.plus(length)
                        dated = false
                        pending = null
                    }
                }
            }
            if (pending != null || dated || rows.isEmpty()) return null
            return LiveRecordPlaylist(seconds ?: return null, rows)
        }
    }
}

/** A deliberately narrow MPEG-TS reader. Reject protected, opaque or incomplete input before writing. */
internal object LiveRecordMedia {
    const val MAX_SEGMENT = 16 * 1024 * 1024
    private const val PACKET = 188
    private val supported = setOf(0x01, 0x02, 0x03, 0x04, 0x0f, 0x11, 0x15, 0x1b, 0x24, 0x81, 0x87)

    fun accepts(bytes: ByteArray): Boolean {
        if (bytes.size !in (3 * PACKET)..MAX_SEGMENT || bytes.size % PACKET != 0) return false
        fun byte(i: Int) = bytes[i].toInt() and 255
        fun field(i: Int, mask: Int) = ((byte(i) and mask) shl 8) or byte(i + 1)
        fun descriptors(start: Int, end: Int): Boolean {
            var pos = start
            while (pos < end) {
                if (pos + 2 > end || byte(pos) == 0x09) return false // Conditional access
                pos += 2 + byte(pos + 1)
            }
            return pos == end
        }
        fun validSection(start: Int, end: Int): Boolean {
            var crc = -1
            for (i in start until end) {
                crc = crc xor (byte(i) shl 24)
                repeat(8) { crc = (crc shl 1) xor if (crc < 0) 0x04c11db7 else 0 }
            }
            return crc == 0
        }
        var map = -1
        var program = -1
        var media = emptyMap<Int, Int>()
        var hasPayload = false
        for (at in bytes.indices step PACKET) {
            val end = at + PACKET
            val flags = byte(at + 3)
            if (byte(at) != 0x47 || (byte(at + 1) and 0x80) != 0 || (flags and 0xc0) != 0 || (flags and 0x30) == 0) return false
            val pid = field(at + 1, 0x1f)
            if (pid == 1) return false // CAT
            var pos = at + 4
            if ((flags and 0x20) != 0) pos += 1 + byte(pos)
            if ((flags and 0x10) == 0) {
                if (pos != end) return false
                continue
            }
            if (pos >= end) return false
            val begins = (byte(at + 1) and 0x40) != 0
            if (pid == 0 || pid == map) {
                if (!begins || byte(pos) != 0) return false
                pos++
                if (pos + 12 > end || byte(pos + 6) != 0 || byte(pos + 7) != 0) return false
                val stop = pos + 3 + field(pos + 1, 0x0f) - 4
                if (stop > end - 4 || pos + 12 > stop || (byte(pos + 1) and 0xf0) != 0xb0 ||
                    (byte(pos + 5) and 0xc1) != 0xc1 || !validSection(pos, stop + 4)) return false
                if (pid == 0) {
                    if (byte(pos) != 0 || stop != pos + 12) return false
                    val next = field(pos + 10, 0x1f)
                    val number = field(pos + 8, 255)
                    if (number == 0 || next !in 0x20..0x1ffe || map >= 0 && (map != next || program != number)) return false
                    map = next
                    program = number
                } else {
                    if (byte(pos) != 2 || field(pos + 3, 255) != program) return false
                    val streams = mutableMapOf<Int, Int>()
                    var stream = pos + 12 + field(pos + 10, 0x0f)
                    if (stream >= stop || !descriptors(pos + 12, stream)) return false
                    while (stream < stop) {
                        if (stream + 5 > stop || byte(stream) !in supported) return false
                        val next = stream + 5 + field(stream + 3, 0x0f)
                        if (next > stop || !descriptors(stream + 5, next)) return false
                        val id = field(stream + 1, 0x1f)
                        if (id !in 0x20..0x1ffe || id == map || streams.put(id, byte(stream)) != null) return false
                        stream = next
                    }
                    if (field(pos + 8, 0x1f) !in streams || media.isNotEmpty() && media != streams) return false
                    media = streams
                }
            } else if (pid in media && begins) {
                if (pos + 9 > end || byte(pos) != 0 || byte(pos + 1) != 0 || byte(pos + 2) != 1 ||
                    (byte(pos + 6) and 0xf0) != 0x80 || pos + 9 + byte(pos + 8) > end) return false
                val flags = byte(pos + 7) and 0xc0
                if (flags == 0x40 || flags == 0x80 && byte(pos + 8) < 5 || flags == 0xc0 && byte(pos + 8) < 10) return false
                val video = when (media[pid]) { 0x01, 0x02, 0x1b, 0x24 -> true; else -> false }
                val id = byte(pos + 3)
                if (video) {
                    if (id !in 0xe0..0xef && id != 0xfd) return false
                    hasPayload = true
                } else if (id !in 0xc0..0xdf && id != 0xbd && id != 0xfd && id != 0xfc) return false
            } else if (pid !in media && pid != 0x1fff && pid !in 0x10..0x14) return false
        }
        return hasPayload
    }
}
