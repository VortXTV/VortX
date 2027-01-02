package com.vortx.android.player.warm

import com.vortx.android.engine.DeadlinePublicDns
import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.model.PlaybackContext
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.io.OutputStream
import java.net.Proxy
import java.time.LocalDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.ResolverStyle
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

private fun refused(): Nothing = throw IOException("Next video unavailable")
private const val MAX_URL_BYTES = 32 * 1024

private fun String.requireBoundedURL(): String {
    if (length > MAX_URL_BYTES || toByteArray().size > MAX_URL_BYTES) refused()
    return this
}

/** One cancellable set of reads for one selected video. No cookies, ambient proxy, disk cache or auth. */
internal class NextVideoRequests(
    private val userAgent: String,
    private val client: Call.Factory = videoClient,
    private val current: () -> Boolean,
) : AutoCloseable {
    private class Send(val checkOwner: () -> Unit) {
        val sent = AtomicBoolean()
    }

    private val calls = mutableSetOf<Call>()
    @Volatile private var closed = false
    @Volatile var pendingAccess: (() -> Boolean)? = null

    private fun admitRequest() {
        checkCurrent()
        if (pendingAccess?.invoke() == false) refused()
    }

    fun reader(available: () -> Boolean) = NextVideoRequests(userAgent, client) { !closed && available() && current() }

    fun checkCurrent() {
        if (closed || !current()) refused()
    }

    override fun close() {
        val running = synchronized(calls) { closed = true; calls.toList() }
        running.forEach { it.cancel() }
    }

    fun <T> fetch(url: HttpUrl, low: Long, end: Long, condition: String?, deadline: Long?,
                  playback: NextVideoBuffer? = null,
                  receive: (Response) -> T): T {
        checkCurrent()
        url.toString().requireBoundedURL()
        val host = url.host.trimEnd('.')
        if (!url.isHttps || url.username.isNotEmpty() || url.password.isNotEmpty() || url.fragment != null ||
            host.isEmpty() || host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local") ||
            host.split('.').any { it.startsWith("0x") && it.drop(2).all { c -> c.digitToIntOrNull(16) != null } } ||
            url.pathSegments.last().substringAfterLast('.').lowercase() in listOf("m3u8", "mpd")) refused()
        PublicAddressPolicy.requireLiteralPublicOrHostname(host)
        val request = Request.Builder().url(url).header("User-Agent", userAgent)
            .header("Range", "bytes=$low-${end - 1}").header("Accept-Encoding", "identity")
            .tag(Send::class.java, Send(::admitRequest))
        if (condition != null) request.header("If-Range", condition)
        val selected = request.build()
        val call = client.newCall(selected)
        if (deadline != null) {
            if (deadline - System.nanoTime() <= 0) refused()
            call.timeout().deadlineNanoTime(deadline)
        }
        synchronized(calls) {
            if (closed) refused()
            calls.add(call)
        }
        val transfer = Transfer(call, playback)
        try {
            checkCurrent()
            reserve(transfer)
            admitRequest()
            return call.execute().use { response ->
                if (call.isCanceled()) refused()
                admitRequest()
                val actual = response.request
                if (actual.url != selected.url || actual.method != "GET" || response.priorResponse != null ||
                    actual.header("Cookie") != null || actual.header("Authorization") != null ||
                    actual.headers("Range") != selected.headers("Range") ||
                    actual.headers("If-Range") != selected.headers("If-Range") ||
                    actual.headers("Accept-Encoding") != selected.headers("Accept-Encoding")) refused()
                receive(response).also { if (call.isCanceled()) refused() }
            }
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            refused()
        } finally {
            synchronized(active) { active.remove(transfer) }
            transfer.finished.countDown()
            synchronized(calls) { calls.remove(call) }
        }
    }

    companion object {
        private class Transfer(val call: Call, val playback: NextVideoBuffer?) {
            val finished = CountDownLatch(1)
            var retiring = false
        }
        private val active = linkedSetOf<Transfer>()

        // Count actual upstream reads, including pending openings across mounts. Never
        // let preparation displace playback, or an urgent seek cut off another player.
        private fun reserve(next: Transfer) {
            val victim = synchronized(active) {
                if (next.call.isCanceled()) refused()
                if (active.size < 4) {
                    active.add(next)
                    return
                }
                val file = next.playback ?: refused()
                val previous = active.firstOrNull { !it.retiring && it.playback == null }
                    ?: active.firstOrNull { !it.retiring && it.playback === file } ?: refused()
                previous.retiring = true
                previous
            }
            victim.call.cancel()
            // The range worker waits for socket cleanup outside both owner and budget locks.
            if (!victim.finished.await(1, TimeUnit.SECONDS)) refused()
            synchronized(active) {
                if (active.size >= 4 || next.call.isCanceled()) refused()
                active.add(next)
            }
        }

        // Network interceptors run after DNS and TLS. Recheck the same viewer at the wire, and
        // never replay a resolver with account side effects, including a 503 with Retry-After: 0.
        internal val beforeSend = Interceptor { chain ->
            val request = chain.request()
            val send = request.tag(Send::class.java) ?: refused()
            if (!send.sent.compareAndSet(false, true)) refused()
            send.checkOwner()
            chain.proceed(request)
        }

        private val videoClient = OkHttpClient.Builder().proxy(Proxy.NO_PROXY).dns(DeadlinePublicDns(8_000))
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .protocols(listOf(Protocol.HTTP_1_1))
            .connectTimeout(10, TimeUnit.SECONDS).readTimeout(25, TimeUnit.SECONDS)
            .addNetworkInterceptor(beforeSend).build()
    }
}

/** A progressive file's opening and seek index. The middle streams on demand after the player takes ownership. */
internal class NextVideoBuffer private constructor(
    private val requests: NextVideoRequests,
    private val delivery: HttpUrl,
    private val file: Entity,
    private val prefix: ByteArray,
    private val suffix: ByteArray,
) {
    override fun toString(): String = "NextVideoBuffer(<redacted>)"

    val length get() = file.length
    val byteCount get() = prefix.size + suffix.size
    val mediaType = if (prefix[0] == 0x1a.toByte()) "video/x-matroska" else "video/mp4"
    private val expiry = expiresAt(delivery)
    private val suffixStart get() = length - suffix.size
    @Volatile var unavailable = false
        private set

    fun deliveryLifetime(nowMs: Long): Long? =
        expiry?.takeIf { byteCount.toLong() != length }?.minus(nowMs)

    fun canContinue(nowMs: Long): Boolean =
        deliveryLifetime(nowMs)?.let { it > CONTINUATION_MARGIN_MS } ?: true

    fun sameOpening(other: NextVideoBuffer): Boolean =
        file == other.file && prefix.contentEquals(other.prefix) && suffix.contentEquals(other.suffix)

    fun reader() = requests.reader { !unavailable }

    fun write(low: Long, end: Long, out: OutputStream, reader: NextVideoRequests = reader()) {
        if (unavailable || low < 0 || end <= low || end > length) refused()
        reader.checkCurrent()
        val start = minOf(prefix.size.toLong(), end)
        if (low < start) writeMemory(reader, prefix, low.toInt(), start.toInt(), out)
        val gap = maxOf(start, low)
        val limit = minOf(end, suffixStart)
        if (gap < limit) {
            reader.fetch(delivery, gap, limit, file.validator, null, playback = this) { response ->
                // A cancelled seek or transient network error may be retried. A different entity,
                // ignored If-Range or expired delivery must never restart on a stale cached opening.
                try {
                    if (entity(response, gap, limit) != file || unavailable) refused()
                } catch (failure: IOException) {
                    if (response.code in 200..399 || response.code in listOf(401, 403, 404, 410, 416)) {
                        unavailable = true
                    }
                    throw failure
                }
                reader.copy(response, limit - gap, out)
            }
        }
        if (suffixStart < end) {
            writeMemory(reader, suffix, maxOf(0, low - suffixStart).toInt(), (end - suffixStart).toInt(), out)
        }
    }

    private fun writeMemory(reader: NextVideoRequests, data: ByteArray, from: Int, end: Int, out: OutputStream) {
        var offset = from
        while (offset < end) {
            reader.checkCurrent()
            val size = minOf(end - offset, CHUNK)
            out.write(data, offset, size)
            offset += size
        }
    }

    private data class Entity(val length: Long, val validator: String?)

    companion object {
        // Allow for uncached reads and initial seeks after the switch.
        const val CONTINUATION_MARGIN_MS = 120_000L

        private const val CHUNK = 64 * 1024
        private const val HEAD = 8 shl 20
        private const val TAIL = 1 shl 20
        private val tag = Regex("\"[!#-~]{1,510}\"")
        private val httpDate = DateTimeFormatter.ofPattern("EEE, dd MMM uuuu HH:mm:ss 'GMT'", Locale.US)
            .withResolverStyle(ResolverStyle.STRICT)
        private val signedDate = DateTimeFormatter.ofPattern("uuuuMMdd'T'HHmmss'Z'", Locale.US)
            .withResolverStyle(ResolverStyle.STRICT)

        private fun epoch(value: String?, format: DateTimeFormatter): Long? = value?.let {
            runCatching { LocalDateTime.parse(it, format).toInstant(ZoneOffset.UTC).toEpochMilli() }.getOrNull()
        }

        internal fun expiresAt(url: HttpUrl): Long? {
            if (url.querySize == 0) return null
            if (url.episodeQuery() == EpisodeLinkQuery.Invalid) return 0L
            val fields = (0 until url.querySize).map { url.queryParameterName(it).lowercase() to url.queryParameterValue(it) }
            return fields.mapNotNull { (key, value) ->
                when (key) {
                    "expires", "expire", "expiry", "exp", "e" -> {
                        if (key == "e" && !EpisodeLinkQuery.isEpoch(value)) return@mapNotNull null
                        val raw = value?.toLongOrNull()?.takeIf { it > 0 } ?: return 0L
                        if (raw > 10_000_000_000L) raw else raw * 1000
                    }
                    "x-amz-expires", "x-goog-expires" -> {
                        val startKey = key.removeSuffix("expires") + "date"
                        val start = epoch(fields.singleOrNull { it.first == startKey }?.second, signedDate) ?: return 0L
                        val seconds = value?.toIntOrNull()?.takeIf { it in 1..604800 } ?: return 0L
                        start + seconds * 1000L
                    }
                    else -> null
                }
            }.minOrNull()
        }

        private fun Response.field(key: String): String? {
            val fields = headers.values(key)
            if (fields.size > 1) refused()
            return fields.singleOrNull()
        }

        private fun entity(response: Response, low: Long, end: Long): Entity = with(response) {
            val media = field("Content-Type")?.toMediaTypeOrNull() ?: refused()
            if (code != 206 || !(field("Content-Encoding") ?: "identity").equals("identity", true) ||
                !(media.type == "video" || (media.type == "application" && media.subtype == "octet-stream")) ||
                field("Transfer-Encoding") != null) refused()
            val range = field("Content-Range") ?: refused()
            val length = range.substringAfterLast('/').toLongOrNull()?.takeIf { it > low } ?: refused()
            val upper = minOf(length, end)
            if (range != "bytes $low-${upper - 1}/$length" || field("Content-Length") != (upper - low).toString()) refused()
            // A strong If-Range validator is necessary whenever two requests would supply one file.
            val etag = field("ETag")
            val validator = if (etag != null) etag.takeIf(tag::matches) else {
                val last = field("Last-Modified")
                val modified = epoch(last, httpDate)
                val served = epoch(field("Date"), httpDate)
                last?.takeIf { modified != null && served != null && served - modified >= 60_000L }
            }
            if (validator == null && !(low == 0L && upper == length)) refused()
            return Entity(length, validator)
        }

        private fun NextVideoRequests.copy(response: Response, length: Long, out: OutputStream? = null): ByteArray {
            val input = response.body.byteStream()
            val data = ByteArray(if (out == null) length.toInt() else CHUNK)
            var read = 0L
            while (read < length) {
                checkCurrent()
                val offset = if (out == null) read.toInt() else 0
                val count = input.read(data, offset, minOf(CHUNK.toLong(), length - read).toInt())
                if (count <= 0) refused()
                checkCurrent()
                out?.write(data, offset, count)
                read += count
            }
            if (input.read() != -1) refused()
            return data
        }

        fun load(requests: NextVideoRequests, source: String, expectedSize: Long?,
                 headBytes: Int = HEAD, tailBytes: Int = TAIL, context: PlaybackContext? = null,
                 watchedSeries: String? = null, onEpisodeConflict: () -> Unit = {},
                 mayRead: (HttpUrl) -> Boolean = { true }): NextVideoBuffer {
            if (headBytes !in 16..HEAD || tailBytes !in 1..TAIL) refused()
            fun checkEpisode(link: HttpUrl): HttpUrl {
                if (!link.episodeLinkAgrees(context, watchedSeries) || context != null &&
                    !episodeLabelAgrees(link.episodePathLabels().joinToString("/"), context.season, context.episode)) {
                    // Mark the original link before closing the response. Next may cancel a slow close.
                    onEpisodeConflict()
                    refused()
                }
                // Unsupported destinations wait for play. Only an actual episode contradiction
                // invalidates the original source. No redirect can bypass the initial read policy.
                if (!mayRead(link)) refused()
                return link
            }
            var url = checkEpisode(source.requireBoundedURL().toHttpUrlOrNull() ?: refused())
            fun Response.redirect(): HttpUrl? {
                if (code !in listOf(301, 302, 303, 307, 308)) return null
                val location = field("Location")?.requireBoundedURL() ?: refused()
                // Decline folded Location fields without rewriting signed commas.
                if (", " in location || ",\t" in location) refused()
                return checkEpisode(url.resolve(location) ?: refused())
            }
            val seen = mutableSetOf<HttpUrl>()
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(30)
            while (seen.size <= 3 && seen.add(url)) {
                val opening = requests.fetch(url, 0, headBytes.toLong(), null, deadline) { response ->
                    response.redirect()?.let {
                        url = it
                        return@fetch null
                    }
                    val file = entity(response, 0, headBytes.toLong())
                    if (expectedSize != null && expectedSize > 0 && file.length != expectedSize) refused()
                    file to requests.copy(response, minOf(file.length, headBytes.toLong()))
                } ?: continue
                val (file, start) = opening
                if (start.size < 12 || !(start.copyOfRange(0, 4).contentEquals(byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte())) ||
                        start.copyOfRange(4, 8).contentEquals("ftyp".toByteArray()))) refused()
                val from = maxOf(start.size.toLong(), file.length - tailBytes)
                val tail = if (from < file.length) {
                    requests.fetch(url, from, file.length, file.validator, deadline) { response ->
                        if (response.redirect() != null || entity(response, from, file.length) != file) refused()
                        requests.copy(response, file.length - from)
                    }
                } else ByteArray(0)
                return NextVideoBuffer(requests, url, file, start, tail)
            }
            refused()
        }
    }
}
