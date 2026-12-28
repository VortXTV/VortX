package com.vortx.android.player.warm

import com.vortx.android.model.Playable
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.Executors
import kotlin.concurrent.thread

/**
 * A private, single-mount range reader for Media3 and mpv. Bind on the preparation worker.
 * No reader runs until adoption. Nothing from the origin's URL, headers or credentials is exposed.
 */
internal class NextVideoPlayback(
    private val requests: NextVideoRequests,
    private val video: NextVideoBuffer,
    private val wallMs: () -> Long = System::currentTimeMillis,
) : AutoCloseable {
    private val lifetime = video.deliveryLifetime(wallMs())

    // Don't burn the one renewal of a short-lived signed CDN route several minutes too early.
    val renewWithinMs = lifetime?.let { remaining ->
        val margin = NextVideoBuffer.CONTINUATION_MARGIN_MS + 8_000L
        (remaining - margin).coerceIn(5_000L, 90_000L)
    } ?: Long.MAX_VALUE

    private val path = "/${UUID.randomUUID()}/${UUID.randomUUID()}"
    private val listener = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
    private val authority = "127.0.0.1:${listener.localPort}"
    private val address = "http://$authority$path"
    private val pool = Executors.newFixedThreadPool(6) { job ->
        Thread(job, "Next video read").apply { isDaemon = true }
    }
    // Two admission workers stay available even while four owner-authorised reads are stalled.
    private val clients = mutableSetOf<Socket>()
    private val readers = linkedMapOf<Socket, NextVideoRequests>()
    @Volatile private var attached: Playable? = null
    val bytes get() = video.byteCount
    fun confirms(replacement: NextVideoBuffer) = video.sameOpening(replacement)
    fun usable(): Boolean = !listener.isClosed && !video.unavailable && video.canContinue(wallMs())

    @Synchronized
    fun attach(incoming: Playable, timeMs: Long): Playable? {
        if (attached != null || incoming.mountIdentity == null || incoming.watchPartyVideoId.isNullOrBlank() ||
            incoming.playbackLease != null || !eligible(incoming) || !usable()) return null
        requests.checkCurrent()
        val owner = incoming.copy(transportUrl = address, transportResolvedAtMs = timeMs, playbackLease = this)
        attached = owner
        thread(name = "Next video", isDaemon = true) {
            try {
                while (!listener.isClosed) {
                    val client = listener.accept()
                    synchronized(clients) {
                        if (listener.isClosed || clients.size >= 8) {
                            client.close()
                        } else {
                            clients.add(client)
                            pool.execute {
                                try {
                                    client.use { serve(it) }
                                } catch (_: IOException) {
                                    // A seek can cancel any range. A truncated reply must stay truncated.
                                } finally {
                                    synchronized(clients) {
                                        readers.remove(client)?.close()
                                        clients.remove(client)
                                    }
                                }
                            }
                        }
                    }
                }
            } catch (_: IOException) {
                close()
            }
        }
        return owner
    }

    fun matches(playable: Playable): Boolean = playable.transportUrl == address && owns(playable)

    private fun owns(playable: Playable): Boolean {
        val owner = attached ?: return false
        return !listener.isClosed && playable.playbackLease === this &&
            owner.watchPartyVideoId == playable.watchPartyVideoId && owner.mountIdentity === playable.mountIdentity &&
            owner.url == playable.url && eligible(playable) && runCatching { requests.checkCurrent() }.isSuccess
    }

    override fun close() {
        val sockets = synchronized(clients) {
            if (listener.isClosed) return
            try { listener.close() } catch (_: IOException) {}
            readers.values.forEach { it.close() }
            readers.clear()
            clients.toList()
        }
        attached = null
        requests.close()
        sockets.forEach { try { it.close() } catch (_: IOException) {} }
        pool.shutdownNow()
    }

    private fun serve(client: Socket) {
        client.soTimeout = 4_000
        val out = client.getOutputStream()
        fun reject(status: String = "400 Bad Request", field: String = "") {
            out.write(("HTTP/1.1 $status\r\n${field}Content-Length: 0\r\nConnection: close\r\n\r\n").toByteArray())
        }
        val lines = readHeaders(client.getInputStream().buffered()) ?: return reject()
        val request = lines.first().split(' ')
        if (request.size != 3 || request[0] !in listOf("GET", "HEAD") || request[1] != path ||
            request[2] != "HTTP/1.1" || !client.inetAddress.isLoopbackAddress) return reject("404 Not Found")
        var range: String? = null
        var authorised = false
        for (line in lines.drop(1)) {
            val name = line.substringBefore(':')
            if (':' !in line || name.isEmpty() || name.any { it <= ' ' }) return reject()
            val value = line.substringAfter(':').trim()
            when (name.lowercase()) {
                "host" -> if (authorised || value != authority) return reject() else authorised = true
                "range" -> if (range != null) return reject() else range = value
                "transfer-encoding" -> return reject()
                "content-length" -> if (value != "0") return reject()
            }
        }
        if (!authorised || attached == null) return reject()
        requests.checkCurrent()
        if (video.unavailable) return reject("502 Bad Gateway")
        val total = video.length
        val span = range?.let { requestedBytes(it, total) ?: return reject("416 Range Not Satisfiable",
            "Content-Range: bytes */$total\r\n") } ?: (0L until total)
        val size = span.last + 1 - span.first
        val status = if (range == null) "200 OK" else "206 Partial Content"
        val field = if (range == null) "" else "Content-Range: bytes ${span.first}-${span.last}/$total\r\n"
        out.write(("HTTP/1.1 $status\r\nCache-Control: no-store\r\nAccept-Ranges: bytes\r\n" +
            "Content-Type: ${video.mediaType}\r\n${field}Content-Length: $size\r\nConnection: close\r\n\r\n").toByteArray())
        if (request.first() != "GET") return
        val reader = synchronized(clients) {
            if (listener.isClosed) return
            // A fast succession of seeks can abandon several requests while the CDN is stalled.
            // Only a valid new GET can retire an older one, and never the whole episode.
            if (readers.size >= 4) {
                val oldest = readers.keys.first()
                readers.remove(oldest)?.close()
                try { oldest.close() } catch (_: IOException) {}
            }
            video.reader().also { readers[client] = it }
        }
        video.write(span.first, span.last + 1, out, reader)
    }

    private fun readHeaders(input: InputStream): List<String>? {
        val data = ByteArray(8192)
        val deadline = System.nanoTime() + 4_000_000_000L
        for (index in data.indices) {
            val byte = input.read()
            if (byte < 0 || System.nanoTime() > deadline) return null
            data[index] = byte.toByte()
            if (index >= 3 && byte == 10 && data[index - 1].toInt() == 13 &&
                data[index - 2].toInt() == 10 && data[index - 3].toInt() == 13) {
                return String(data, 0, index - 3, Charsets.US_ASCII).split("\r\n")
            }
        }
        return null
    }

    companion object {
        private val bytes = Regex("bytes=([0-9]*)-([0-9]*)", RegexOption.IGNORE_CASE)

        private fun requestedBytes(value: String, size: Long): LongRange? {
            val (low, high) = bytes.matchEntire(value)?.destructured ?: return null
            if (low.isEmpty()) {
                val tail = high.toLongOrNull()?.takeIf { it > 0 } ?: return null
                return (size - tail).coerceAtLeast(0L) until size
            }
            val first = low.toLongOrNull()?.takeIf { it < size } ?: return null
            val last = if (high.isEmpty()) size - 1 else high.toLongOrNull() ?: return null
            if (last < first) return null
            return first..minOf(last, size - 1)
        }

        // A revoked viewer cannot fall through to a fresh request with an old account's link.
        fun permitsOpen(value: Playable): Boolean {
            // Each new decoder open must still own this exact server file, even after an A-B-A edit.
            value.streamingServerRoute?.let { route ->
                if (!value.isTorrent || !value.viaStreamingServer || value.transportUrl != null ||
                    !route.permits(value.url)) return false
            }
            val reader = value.playbackLease as? NextVideoPlayback ?: return permitsTransport(value)
            return reader.owns(value) && (value.transportUrl == null || value.transportUrl == reader.address)
        }

        fun permitsTransport(value: Playable): Boolean {
            val reader = value.playbackLease as? NextVideoPlayback
            if (reader != null) return reader.matches(value)
            return value.transportUrl?.startsWith("http://127.0.0.1:", ignoreCase = true) != true
        }

        fun eligible(value: Playable): Boolean =
            value.privateSession == null && value.url.startsWith("https://") && value.headers.isEmpty() && value.userAgent == null &&
                value.audioUrl == null && !value.isTrailer && !value.communityJsTransport && !value.isLive &&
                !value.viaStreamingServer && !value.isTorrent && value.downloadedPlaybackAdmission == null
    }
}

/** Main-thread bridge between the resolver's synchronous acknowledgement and the next composition.
 * An exit or replacement in that interval has no lease-bound disposal effect yet. */
internal class NextVideoPublication : AutoCloseable {
    private var closed = false
    private var pending: NextVideoPlayback? = null

    fun publish(playable: Playable) {
        val next = playable.playbackLease as? NextVideoPlayback
        if (closed) {
            next?.close()
        } else if (pending !== next) {
            pending?.close()
            pending = next
        }
    }

    fun bound(playable: Playable) {
        if (playable.playbackLease === pending) pending = null
    }

    override fun close() {
        closed = true
        pending?.close()
        pending = null
    }
}
