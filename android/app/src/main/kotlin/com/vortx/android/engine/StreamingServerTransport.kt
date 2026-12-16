package com.vortx.android.engine

import com.vortx.android.cast.CastEligibility
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.Proxy
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import com.vortx.android.model.Playable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dns
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.Response
import okio.BufferedSink
import org.json.JSONObject

/** Same /settings and /{hash}/create contract used by the Apple and in-process server clients. */
object StreamingServerTransport {
    private const val MAX_SETTINGS_BYTES = 64 * 1024
    private const val MAX_CREATE_BYTES = 1024 * 1024
    private val client = OkHttpClient.Builder()
        .proxy(Proxy.NO_PROXY).followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .connectTimeout(6, TimeUnit.SECONDS).callTimeout(6, TimeUnit.SECONDS)
        .dns(Dns { host ->
            // A user-selected LAN/Tailscale host may resolve privately, but never to a metadata,
            // loopback, link-local or ambiguous endpoint. Normal TLS verification remains enabled.
            Dns.SYSTEM.lookup(host).also { addresses ->
                if (addresses.isEmpty() || addresses.any { address ->
                        val numeric = address.hostAddress.orEmpty()
                        val rendered = if (':' in numeric) "[$numeric]" else numeric
                        !CastEligibility.isRemoteHttpUrl("http://$rendered/")
                    }) throw IOException("Streaming server address is unavailable")
            }
        }).build()

    private val createClient = client.newBuilder().readTimeout(75, TimeUnit.SECONDS).callTimeout(75, TimeUnit.SECONDS).build()

    // Never probe an add-on URL. Use the captured streaming-server route or the active native
    // loopback server. Both clients forbid redirects and enforce the same six-second total limit.
    private const val WARM_BYTES = 8 * 1024 * 1024
    private val localWarmClient by lazy { client.newBuilder().dns(Dns.SYSTEM).build() }

    internal fun readWarmHead(status: Int, range: String?, input: InputStream,
                              current: () -> Boolean, elapsedMs: () -> Long): Boolean {
        val prefix = "bytes 0-${WARM_BYTES - 1}/"
        if (status != 206 || range == null || !range.startsWith(prefix, ignoreCase = true)) return false
        val total = range.substring(prefix.length)
        if (total != "*" && (total.toLongOrNull() ?: 0L) < WARM_BYTES) return false
        val chunk = ByteArray(32 * 1024)
        var left = WARM_BYTES
        while (left > 0) {
            if (!current() || elapsedMs() > 6_000L) return false
            val count = input.read(chunk, 0, minOf(chunk.size, left))
            if (count <= 0) return false
            left -= count
        }
        return current() && elapsedMs() <= 6_000L
    }

    internal suspend fun warmPreparedTorrent(playable: Playable): Boolean =
        readPreparedTorrent(playable, VortxServer::baseUrlOrNull,
            if (playable.streamingServerRoute == null) localWarmClient else client)

    internal suspend fun readPreparedTorrent(playable: Playable, embeddedOrigin: () -> String?, server: Call.Factory): Boolean {
        // An initial range only proves the beginning of a file, never a resume offset.
        if (!playable.isTorrent || !playable.viaStreamingServer || playable.startPositionMs != 0L) return false
        val route = playable.streamingServerRoute
        val observation = playable.torrentObservation
        fun current(): Boolean {
            if (!playable.providerIsCurrent()) return false
            if (route != null) return observation == null && route.permits(playable.url)
            return observation?.permitsPreparedRead(playable.url, embeddedOrigin()) == true
        }
        if (!current()) return false
        val request = Request.Builder().url(playable.url)
            .header("Range", "bytes=0-${WARM_BYTES - 1}").header("Accept-Encoding", "identity").build()
        val startedAt = System.nanoTime()
        val warmed = suspendCancellableCoroutine<Boolean> { continuation ->
            val call = server.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            if (!continuation.isActive || !current()) {
                call.cancel()
                continuation.resume(false)
                return@suspendCancellableCoroutine
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, error: IOException) = continuation.resume(false)
                override fun onResponse(call: Call, response: Response) {
                    val ready = try {
                        response.use {
                            if (it.request.url != request.url || !current()) return@use false
                            readWarmHead(it.code, it.header("Content-Range"), it.body.byteStream(),
                                current = { continuation.isActive && !call.isCanceled() && current() },
                                elapsedMs = { (System.nanoTime() - startedAt) / 1_000_000L })
                        }
                    } catch (_: Exception) { false }
                    continuation.resume(ready)
                }
            })
        }
        return warmed && current()
    }

    suspend fun probe(raw: String): Boolean {
        val base = StreamingServerSelection.normalizedBase(raw) ?: return false
        return try {
            val response = execute(client, Request.Builder().url("$base/settings").build(), MAX_SETTINGS_BYTES)
            acceptsSettings(response.first, response.second)
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { false }
    }

    internal fun acceptsSettings(status: Int, bytes: ByteArray): Boolean = status == 200 &&
        boundedObject(bytes, MAX_SETTINGS_BYTES)?.opt("values") is JSONObject

    internal suspend fun prepare(selection: ChosenStreamingServer, infoHash: String, fileIndex: Int): StreamingServerPreparedFile {
        val (status, bytes) = create(selection, null, infoHash) { true }
        if (!selection.isCurrent()) throw CancellationException("Streaming server choice changed")
        checkListingStatus(status)
        val file = checkNotNull(preparedFile(status, bytes, infoHash, fileIndex)) {
            "Streaming server could not prepare the selected torrent file"
        }
        if (!selection.isCurrent()) throw CancellationException("Streaming server choice changed")
        return file
    }

    private val localCreate by lazy {
        localWarmClient.newBuilder().readTimeout(12, TimeUnit.SECONDS).callTimeout(12, TimeUnit.SECONDS).build()
    }

    // The same bounded request prepares the movie and supplies its positional manifest. Never re-create on a tap.
    internal suspend fun movieManifest(selection: ChosenStreamingServer?, local: LocalMovieServer?,
        hash: String, current: () -> Boolean): ByteArray {
        fun requireCurrent() {
            if (selection?.isCurrent() == false || !current()) throw CancellationException("Movie selection changed")
        }
        val (status, bytes) = try {
            if (local == null) create(checkNotNull(selection), null, hash, current)
            else local.read { create(null, local, hash, current) }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) {
            requireCurrent()
            error("Could not load the movie files. Select the source to retry.")
        }
        requireCurrent()
        return checkedManifest(status, bytes)
    }

    private fun checkListingStatus(status: Int) {
        when (status) {
            422 -> error("The server could not verify this source. Choose another source.")
            503 -> error("The server is busy. Select the source to retry.")
            504 -> error("The server took too long to find the files. Select the source to retry.")
        }
    }

    internal fun checkedManifest(status: Int, bytes: ByteArray): ByteArray {
        checkListingStatus(status)
        check(status != 404 && status != 405 && status != 501) {
            "This server cannot list movie files. Choose an indexed source."
        }
        check(status == 200 && bytes.isNotEmpty() && bytes.size <= MAX_CREATE_BYTES) {
            "Could not load the movie files. Select the source to retry."
        }
        return bytes
    }

    private suspend fun create(selection: ChosenStreamingServer?, local: LocalMovieServer?, infoHash: String,
        current: () -> Boolean): Pair<Int, ByteArray> {
        require(Regex("[a-f0-9]{40}").matches(infoHash))
        val base = selection?.base ?: checkNotNull(local).origin
        val body = JSONObject().put("torrent", JSONObject().put("infoHash", infoHash)).toString().toByteArray()
        // A 503 with Retry-After: 0 can otherwise replay this POST without a new selection.
        val request = Request.Builder().url("$base/$infoHash/create").post(object : RequestBody() {
            override fun contentType() = "application/json".toMediaType()
            override fun contentLength() = body.size.toLong()
            override fun isOneShot() = true
            override fun writeTo(sink: BufferedSink) { sink.write(body) }
        }).build()
        return try {
            if (selection?.isCurrent() == false || !current()) throw CancellationException("Streaming server choice changed")
            execute(if (selection == null) localCreate else createClient, request, MAX_CREATE_BYTES, selection)
        } catch (error: Exception) {
            if (selection?.isCurrent() == false) throw CancellationException("Streaming server choice changed")
            throw error
        }
    }

    internal fun preparedFile(status: Int, bytes: ByteArray, infoHash: String, fileIndex: Int): StreamingServerPreparedFile? {
        if (status !in 200..299 || bytes.size > MAX_CREATE_BYTES || fileIndex < 0) return null
        return try {
            val result = boundedObject(bytes, MAX_CREATE_BYTES) ?: return null
            if (!(result.opt("infoHash") as? String).equals(infoHash, ignoreCase = true)) return null
            val files = result.optJSONArray("files") ?: return null
            val file = files.optJSONObject(fileIndex) ?: return null
            val name = (file.opt("name") as? String)?.takeIf { it.isNotBlank() && it.length <= 4096 && '\u0000' !in it } ?: return null
            val length: Long = when (val value = file.opt("length")) {
                is Int -> value.toLong()
                is Long -> value
                else -> return null
            }
            if (length <= 0) return null
            StreamingServerPreparedFile(name)
        } catch (_: Exception) { null }
    }

    /** Preflight before the platform's recursive JSONObject parser; never recover from stack exhaustion. */
    private fun boundedObject(bytes: ByteArray, maxBytes: Int): JSONObject? {
        if (bytes.isEmpty() || bytes.size > maxBytes) return null
        return try {
            val text = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
            if (!boundedObjectFrame(text)) return null
            JSONObject(text)
        } catch (_: Exception) { null }
    }

    /** Iterative, string-aware JSON framing only. JSONObject still constructs and types the values. */
    private fun boundedObjectFrame(text: String): Boolean {
        val maxDepth = 32
        val maxNodes = 50_000
        // Object: first key/end, required key, colon, value, separator/end.
        // Array: first value/end, required value, separator/end.
        val objectFirst = 0; val objectKey = 1; val objectColon = 2; val objectValue = 3; val objectAfter = 4
        val arrayFirst = 5; val arrayValue = 6; val arrayAfter = 7
        val states = IntArray(maxDepth)
        var depth = 0
        var index = 0
        var nodes = 0
        fun whitespace() { while (index < text.length && text[index] in " \t\r\n") index++ }
        fun node(): Boolean { nodes++; return nodes <= maxNodes }
        fun string(): Boolean {
            if (index >= text.length || text[index++] != '"') return false
            while (index < text.length) {
                val ch = text[index++]
                if (ch == '"') return true
                if (ch < ' ') return false
                if (ch == '\\') {
                    if (index >= text.length) return false
                    when (text[index++]) {
                        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' -> Unit
                        'u' -> {
                            if (index + 4 > text.length) return false
                            repeat(4) {
                                val hex = text[index++]
                                if (hex !in '0'..'9' && hex !in 'a'..'f' && hex !in 'A'..'F') return false
                            }
                        }
                        else -> return false
                    }
                }
            }
            return false
        }
        fun value(): Boolean {
            if (index >= text.length || !node()) return false
            return when (text[index]) {
                '{', '[' -> {
                    if (depth == maxDepth) false else {
                        states[depth++] = if (text[index++] == '{') objectFirst else arrayFirst
                        true
                    }
                }
                '"' -> string()
                else -> {
                    val start = index
                    while (index < text.length && text[index] !in " \t\r\n,]}") index++
                    val count = index - start
                    if (count !in 1..128) false else {
                        val token = text.substring(start, index)
                        token == "true" || token == "false" || token == "null" || JSON_NUMBER.matches(token)
                    }
                }
            }
        }
        whitespace()
        if (index >= text.length || text[index] != '{' || !value()) return false
        while (depth > 0) {
            whitespace()
            if (index >= text.length) return false
            val top = depth - 1
            when (states[top]) {
                objectFirst, objectKey -> {
                    if (states[top] == objectFirst && text[index] == '}') { index++; depth-- }
                    else {
                        if (!node() || !string()) return false
                        states[top] = objectColon
                    }
                }
                objectColon -> {
                    if (text[index++] != ':') return false
                    states[top] = objectValue
                }
                objectValue -> {
                    states[top] = objectAfter
                    if (!value()) return false
                }
                objectAfter -> when (text[index++]) {
                    ',' -> states[top] = objectKey
                    '}' -> depth--
                    else -> return false
                }
                arrayFirst, arrayValue -> {
                    if (states[top] == arrayFirst && text[index] == ']') { index++; depth-- }
                    else {
                        states[top] = arrayAfter
                        if (!value()) return false
                    }
                }
                arrayAfter -> when (text[index++]) {
                    ',' -> states[top] = arrayValue
                    ']' -> depth--
                    else -> return false
                }
                else -> return false
            }
        }
        whitespace()
        return index == text.length
    }

    private val JSON_NUMBER = Regex("-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")

    internal fun readResponse(response: Response, maxBytes: Int): Pair<Int, ByteArray> = response.use {
        if (!it.isSuccessful) return@use it.code to ByteArray(0)
        val bytes = ByteArrayOutputStream()
        val input = it.body?.byteStream()
        if (input != null) {
            val chunk = ByteArray(8192)
            while (true) {
                val count = input.read(chunk)
                if (count < 0) break
                check(bytes.size() + count <= maxBytes) { "Streaming server response exceeds limit" }
                bytes.write(chunk, 0, count)
            }
        }
        it.code to bytes.toByteArray()
    }

    /** Cancellation cancels this exact Call, including a bounded response-body read. No retry or redirect. */
    private suspend fun execute(http: OkHttpClient, request: Request, maxBytes: Int,
        selection: ChosenStreamingServer? = null): Pair<Int, ByteArray> = suspendCancellableCoroutine { continuation ->
        val call = http.newCall(request)
        val retirement = selection?.onRetire { call.cancel() }
        continuation.invokeOnCancellation { retirement?.close(); call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, error: IOException) {
                retirement?.close()
                if (continuation.isActive)
                    continuation.resumeWithException(IOException("Streaming server request failed"))
            }
            override fun onResponse(call: Call, response: Response) {
                try {
                    val result = readResponse(response, maxBytes)
                    if (continuation.isActive) continuation.resume(result)
                } catch (_: Exception) {
                    if (continuation.isActive)
                        continuation.resumeWithException(IOException("Streaming server response failed"))
                } finally {
                    retirement?.close()
                }
            }
        })
    }
}

/** MIME follows the selected file returned by the real server, not the extensionless hash route. */
internal class StreamingServerPreparedFile(name: String) {
    internal val contentType: String? = when (name.substringAfterLast('.', "").lowercase()) {
        "mp4", "m4v" -> "video/mp4"
        "mkv" -> "video/x-matroska"
        "webm" -> "video/webm"
        "mov" -> "video/quicktime"
        "ts", "m2ts" -> "video/mp2t"
        "mpg", "mpeg" -> "video/mpeg"
        "avi" -> "video/x-msvideo"
        "wmv" -> "video/x-ms-wmv"
        else -> null
    }
    override fun toString(): String = "StreamingServerPreparedFile(<selected media>)"
}
