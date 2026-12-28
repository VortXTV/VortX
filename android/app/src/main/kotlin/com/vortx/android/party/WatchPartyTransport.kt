package com.vortx.android.party

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Authenticator
import okhttp3.Call
import okhttp3.Callback
import okhttp3.CookieJar
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal interface WatchPartySocket {
    val ready: Deferred<Unit>
    val frames: ReceiveChannel<String>
    fun consumed(text: String) = Unit
    /** Candidate only. The owning session must still prove the room, term, deadline and next sequence. */
    fun terminalFrame(): String? = null
    fun send(value: JSONObject)
    fun close()
    fun isActive(): Boolean
    fun isOpen(): Boolean
}
/** Only a member renewal may retry one of these. Authorization and protocol failures are terminal. */
internal class WatchPartyTransientFailure : IOException("Watch party interrupted")
internal class WatchPartyResumeRejected(val status: Int) : IOException("Watch party unavailable") {
    init { require(status == 409 || status == 410) }
}

internal interface WatchPartyServiceTransport {
    suspend fun available(): Boolean
    suspend fun post(path: String, bearer: String, body: JSONObject): JSONObject?
    fun open(roomId: String, ticket: String): WatchPartySocket
}

/** This signal grants no room authority. Never reuse it across panel openings or join attempts. */
internal object WatchPartyBeta {
    const val ROOT = "https://api.vortx.tv/v1/watch-parties-beta2"
    private val BUILD = com.vortx.android.BuildConfig.VERSION_CODE

    fun allowed(version: String, build: Int, feature: (String, Boolean) -> Boolean): Boolean =
        version == "0.5.8" && (build == 307 || build == 310 || build == 311 || build == 313) && feature("watchPartyBeta2", true)

    fun http(path: String): Request.Builder = Request.Builder().url("$ROOT$path")
        .header("X-VortX-Party-Build", BUILD.toString())

    fun request(): Request = http("/availability")
        .header("Cache-Control", "no-cache, no-store").get().build()

    // Android's JSONObject accepts some malformed JSON and coerces strings. Accept only the three
    // literal fields in this tiny envelope, in any order, with JSON whitespace between tokens.
    private val field = Regex("""[ \t\r\n]*"(enabled|build|protocol)"[ \t\r\n]*:[ \t\r\n]*(true|[0-9]+)[ \t\r\n]*""")
    private val expected = mapOf("enabled" to "true", "build" to BUILD.toString(), "protocol" to "1")

    fun accepts(response: Response): Boolean {
        if (response.code != 200 || response.priorResponse != null || response.cacheResponse != null ||
            response.request.method != "GET" || response.request.url.toString() != "$ROOT/availability" ||
            !response.cacheControl.noStore || (response.header("Age") ?: "0") != "0") return false
        val body = response.body
        val type = body.contentType() ?: return false
        if (type.type != "application" || type.subtype != "json") return false
        val source = body.source()
        if (source.request(513)) return false
        val json = source.readUtf8().trim(' ', '\n', '\r', '\t')
        if (!json.startsWith('{') || !json.endsWith('}')) return false
        val tokens = json.substring(1, json.lastIndex).split(',')
        return tokens.size == expected.size && tokens.associate { token ->
            val match = field.matchEntire(token) ?: return false
            match.groupValues[1] to match.groupValues[2]
        } == expected
    }
}

/** Dedicated transport: no shared interceptor, cookies, credential cache, retries, or redirects. */
internal class WatchPartyTransport : WatchPartyServiceTransport {
    private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .cookieJar(CookieJar.NO_COOKIES).authenticator(Authenticator.NONE).proxyAuthenticator(Authenticator.NONE)
        .retryOnConnectionFailure(false).callTimeout(8, TimeUnit.SECONDS).build()
    private val jsonType = "application/json; charset=utf-8".toMediaType()
    override suspend fun available(): Boolean =
        execute(WatchPartyBeta.request(), timeoutSeconds = 3, decode = WatchPartyBeta::accepts)

    override suspend fun post(path: String, bearer: String, body: JSONObject): JSONObject? {
        require(validPath(path) && bearer.isNotBlank() && bearer.length <= 8192 && bearer.none { it.code <= 32 || it.code >= 127 })
        val encoded = body.toString().toByteArray(Charsets.UTF_8)
        require(encoded.size <= 2048)
        val request = WatchPartyBeta.http(path)
            .header("Authorization", "Bearer $bearer").header("Cache-Control", "no-store")
            .post(encoded.toRequestBody(jsonType)).build()
        return execute(request, timeoutSeconds = 8) { response ->
            require(response.request.url == request.url && response.priorResponse == null)
            if (response.code in 500..599) throw WatchPartyTransientFailure()
            if (path == "/handoff/read" && response.code == 204) return@execute null
            if (path == "/resume" && (response.code == 409 || response.code == 410)) {
                throw WatchPartyResumeRejected(response.code)
            }
            when {
                path.isEmpty() || path == "/resume" -> require(response.code == 201)
                path.startsWith("/handoff") || path.endsWith("/invite") || path.endsWith("/leave") -> require(response.code == 200)
                else -> require(response.isSuccessful)
            }
            val source = response.body.source()
            require(!source.request(65_537))
            JSONObject(source.readUtf8())
        }
    }

    private fun transportFailure(error: Exception): IOException =
        when {
            error is WatchPartyResumeRejected -> error
            error is IOException && error !is javax.net.ssl.SSLException && error !is java.net.ProtocolException ->
                WatchPartyTransientFailure()
            else -> IOException("Watch party request rejected")
        }

    private suspend fun <T> execute(request: Request, timeoutSeconds: Long, decode: (Response) -> T): T =
        suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            call.timeout().timeout(timeoutSeconds, TimeUnit.SECONDS)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (continuation.isActive) continuation.resumeWithException(transportFailure(e))
                }
                override fun onResponse(call: Call, response: Response) {
                    try {
                        val result = response.use(decode)
                        if (continuation.isActive) continuation.resume(result)
                    } catch (failure: Exception) {
                        if (continuation.isActive) continuation.resumeWithException(transportFailure(failure))
                    }
                }
            })
        }

    override fun open(roomId: String, ticket: String): Socket {
        require(WatchPartyWire.opaque(roomId) && WatchPartyWire.opaque(ticket))
        val socket = Socket()
        val request = Request.Builder().url("${WatchPartyBeta.ROOT}/$roomId/connect")
            .header("Sec-WebSocket-Protocol", "vortx-party-v1, vortx-ticket.$ticket").build()
        val ws = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (response.code != 101 || response.header("Sec-WebSocket-Protocol") != "vortx-party-v1" ||
                    response.priorResponse != null || response.request.url != request.url) {
                    socket.close(); socket.ready.completeExceptionally(IOException("Party protocol rejected")); return
                }
                socket.ready.complete(Unit)
            }
            override fun onMessage(webSocket: WebSocket, text: String) {
                socket.receive(text)
            }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) { socket.close() }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { socket.close() }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { socket.close() }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                socket.ready.completeExceptionally(IOException("Party connection failed")); socket.close()
            }
        })
        socket.attach(ws)
        return socket
    }
    private fun validPath(path: String): Boolean = path.isEmpty() || path == "/resume" || path == "/handoff" || path == "/handoff/read" ||
        Regex("/[A-Za-z0-9_-]{22,128}/(join|ticket|snapshot|leave|renew|invite|revoke-invite)").matches(path)
    internal class Socket : WatchPartySocket {
        override val ready = CompletableDeferred<Unit>()
        // Keep socket order and all 24 original reliable slots. The service serializes kind first.
        // At most an opt-in and its cancellation can be awaiting acknowledgement simultaneously.
        override val frames = Channel<String>(24 + 8 + 2 + 8)
        @Volatile private var terminal: String? = null
        override fun terminalFrame() = terminal
        private val phones = AtomicInteger()
        private val control = AtomicInteger()
        private val messages = AtomicInteger()
        private val consent = AtomicInteger()
        private fun queue(text: String) = when {
            text.startsWith("{\"kind\":\"chat.message\",") -> messages
            text.startsWith("{\"kind\":\"chat.state\",") -> consent
            text.startsWith("{\"kind\":\"chat.phone.") -> phones
            else -> control
        }
        @Synchronized fun receive(text: String) {
            if (closed) return
            val queue = queue(text)
            if (text.length > 12_000 || text.toByteArray(Charsets.UTF_8).size > 12_000) {
                if (queue !== phones) close()
                return
            }
            // onClosing may immediately cancel the channel before the main dispatcher can consume this.
            // Retain no controls or other frames for replay after the socket closes.
            if (terminal == null && text.contains("\"room-closed\"") && runCatching {
                    val candidate = JSONObject(text)
                    !candidate.has("kind") && candidate.opt("type") == "room-closed"
                }.getOrDefault(false)) terminal = text
            val limit = when (queue) { messages, phones -> 8; consent -> 2; else -> 24 }
            if (queue.incrementAndGet() > limit) {
                queue.decrementAndGet()
                if (queue !== messages && queue !== phones) close()
            } else if (!frames.trySend(text).isSuccess) {
                queue.decrementAndGet()
                close()
            }
        }
        override fun consumed(text: String) { queue(text).decrementAndGet() }
        private var ws: WebSocket? = null
        private var closed = false
        @Synchronized fun attach(value: WebSocket) { if (closed) value.cancel() else ws = value }
        @Synchronized override fun isActive(): Boolean = !closed
        @Synchronized override fun isOpen(): Boolean = !closed && ready.isCompleted && !ready.isCancelled
        @Synchronized override fun send(value: JSONObject) {
            check(!closed && ready.isCompleted && !ready.isCancelled)
            val text = value.toString(); require(text.toByteArray(Charsets.UTF_8).size <= 12_000)
            check(ws?.send(text) == true)
        }
        @Synchronized override fun close() {
            closed = true; ws?.cancel(); ws = null; frames.cancel(CancellationException("Party connection closed"))
            if (!ready.isCompleted) ready.completeExceptionally(IOException("Party connection closed"))
        }
    }
}
