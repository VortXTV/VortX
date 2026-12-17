package com.vortx.android.mediaserver

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import java.io.IOException
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import okhttp3.Call
import okhttp3.Request

/** Only opaque player-local segment addresses leave this object. One lease owns the whole VOD session. */
internal class JellyfinVideoRoute private constructor(
    private val claim: String, private val playlist: String, private val stop: String, private val authorization: String,
    private val calls: Call.Factory, private val permitted: () -> Boolean, private val mounted: () -> Boolean,
) : AutoCloseable {
    companion object {
        // A new mount can race its predecessor's detached stop. Reserve the server's exact stop
        // identity before the first manifest request and keep it through the last cleanup response.
        private val claimed = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

        fun claim(base: String, device: String, session: String, playlist: String, authorization: String,
                  calls: Call.Factory, permitted: () -> Boolean, mounted: () -> Boolean): JellyfinVideoRoute {
            val identity = "$device/$session".replace("-", "").lowercase()
            val stop = "$base/Videos/ActiveEncodings?DeviceId=$device&PlaySessionId=$session"
            val route = JellyfinVideoRoute(identity, playlist, stop, authorization, calls, permitted, mounted)
            check(claimed.add(identity))
            return route
        }
    }

    private val root = "vortx-server://video/" + UUID.randomUUID() + "/"
    val handle = root + "main.m3u8"
    private val pending = mutableSetOf<Call>()
    private val segments = mutableMapOf<String, String>()
    private var manifest: ByteArray? = null
    @Volatile private var closed = false
    override fun toString() = "JellyfinVideoRoute(<private>)"

    /** Accept just the negotiated unencrypted, complete TS playlist. Never follow a URL from an HLS directive. */
    fun bind(text: String, ticks: Long) {
        val lines = text.trimEnd().lines()
        check(manifest == null && lines.size in 8..16_390 && lines.size % 2 == 0 &&
            lines[0] == "#EXTM3U" && lines[1] == "#EXT-X-PLAYLIST-TYPE:VOD" && lines[2] == "#EXT-X-VERSION:3" &&
            lines[3].matches(Regex("#EXT-X-TARGETDURATION:([1-9]|1[0-2])")) &&
            lines[4] == "#EXT-X-MEDIA-SEQUENCE:0" && lines.last() == "#EXT-X-ENDLIST")
        val maxTicks = lines[3].substringAfter(':').toLong() * 10_000_000L
        val base = playlist.substringBeforeLast('/')
        val query = playlist.substringAfter('?')
        val result = StringBuilder().apply { for (index in 0..4) appendLine(lines[index]) }
        val info = Regex("#EXTINF:([0-9]{1,2}[.][0-9]{6}),(?: nodesc)?")
        var position = 0L
        for (index in 5 until lines.lastIndex step 2) {
            val length = checkNotNull(info.matchEntire(lines[index])).groupValues[1]
            val segment = segments.size
            val prefix = "hls1/main/$segment.ts?$query&runtimeTicks=$position&actualSegmentLengthTicks="
            val line = lines[index + 1]
            val amount = line.removePrefix(prefix).toLongOrNull()
            check(amount != null && line == prefix + amount && amount in 10L..maxTicks &&
                kotlin.math.abs(length.replace(".", "").toLong() * 10L - amount) <= 5L)
            position += amount
            val handle = root + segment + ".ts"
            segments[handle] = "$base/$prefix$amount"
            result.appendLine("#EXTINF:$length,").appendLine(handle)
        }
        check(kotlin.math.abs(ticks - position) <= 10L)
        manifest = result.appendLine("#EXT-X-ENDLIST").toString().toByteArray()
    }

    fun active(): Boolean {
        if (!closed && !mounted()) close()
        return !closed
    }

    fun bytes(uri: String): ByteArray {
        if (!active()) throw IOException("Conversion retired")
        if (uri == handle) return manifest ?: throw IOException("No playlist")
        val url = segments[uri] ?: throw IOException("Unknown segment")
        val request = Request.Builder().url(url).header("Authorization", authorization)
            .header("Accept-Encoding", "identity").build()
        val call = calls.newCall(request)
        call.timeout().timeout(20, TimeUnit.SECONDS)
        synchronized(pending) {
            if (closed) throw IOException("Conversion retired")
            pending.add(call)
        }
        try {
            if (!active()) throw IOException("Conversion retired")
            return call.execute().use { reply ->
                // Bound even a chunked response. No alternate location, cached range or response text escapes.
                if (!active() || reply.code != 200 || reply.priorResponse != null || reply.request.url != request.url ||
                    reply.header("Content-Range") != null || reply.headers.values("Content-Encoding").any { !it.equals("identity", true) } ||
                    reply.body.source().request(12L * 1024 * 1024 + 1)) throw IOException("No segment")
                reply.body.bytes().also { bytes ->
                    if (bytes.isEmpty() || bytes.size % 188 != 0 ||
                        (bytes.indices step 188).any { bytes[it] != 0x47.toByte() } || !active())
                        throw IOException("Incomplete transport stream")
                }
            }
        } catch (_: IOException) {
            close()
            throw IOException("Compatible playback interrupted")
        } finally {
            synchronized(pending) { pending.remove(call) }
        }
    }

    override fun close() {
        val outstanding = synchronized(pending) {
            if (closed) return
            closed = true
            pending.toList().also { pending.clear() }
        }
        outstanding.forEach { it.cancel() }
        // The player scope can already have ended. Check the server login again on the IO thread.
        kotlinx.coroutines.CoroutineScope(Dispatchers.IO).launch {
            try {
                if (!permitted()) return@launch
                val request = Request.Builder().url(stop).header("Authorization", authorization).delete().build()
                val call = calls.newCall(request)
                call.timeout().timeout(5, TimeUnit.SECONDS)
                if (permitted()) call.execute().close()
            } catch (_: IOException) {
                // Only this device and session may be stopped. No retry after losing the claim.
            } finally {
                claimed.remove(claim)
            }
        }
    }
}

/** Keep HLS reads in the original no-redirect client. Never install a generic HTTP fallback. */
@UnstableApi
internal class JellyfinVideoSource(private val session: JellyfinVideoRoute) : BaseDataSource(true) {
    private var uri: Uri? = null
    private var payload: ByteArray? = null
    private var offset = 0
    private var limit = 0

    override fun getUri() = uri
    override fun open(spec: DataSpec): Long {
        transferInitializing(spec)
        if (spec.httpMethod != DataSpec.HTTP_METHOD_GET || spec.position < 0 ||
            spec.length != C.LENGTH_UNSET.toLong() && spec.length <= 0) throw IOException("Invalid segment")
        val data = session.bytes(spec.uri.toString())
        if (spec.position > data.size || spec.length > data.size - spec.position) throw IOException("Invalid segment range")
        offset = spec.position.toInt()
        limit = if (spec.length < 0) data.size else offset + spec.length.toInt()
        payload = data
        uri = spec.uri
        transferStarted(spec)
        return (limit - offset).toLong()
    }

    override fun read(buffer: ByteArray, start: Int, count: Int): Int {
        if (!session.active()) throw IOException("Conversion retired")
        if (count == 0) return 0
        val size = minOf(limit - offset, count)
        if (size == 0) return C.RESULT_END_OF_INPUT
        checkNotNull(payload).copyInto(buffer, start, offset, offset + size)
        offset += size
        bytesTransferred(size)
        return size
    }

    override fun close() {
        if (payload == null) return
        payload = null
        uri = null
        transferEnded()
    }
}
