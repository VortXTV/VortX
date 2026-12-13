package com.vortx.android.player.warm

import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerLoadDiagnostics
import java.io.IOException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.URI
import java.net.URL
import java.util.Locale

/**
 * What one bounded probe of a prepared next episode saw (Apple `BoundedRangeWarmup.Receipt`): the redirect
 * hops, the URL that answered, its status, stated total length and type, and timing. [finalUrl] can carry a
 * token, so [logFields] and [toString] name only its host.
 */
internal data class TransportReceipt(
    val statusCode: Int?,
    val hops: List<Hop>,
    val finalUrl: String?,
    val contentType: String?,
    val totalLength: Long?,
    val ttfbMs: Long?,
    val totalMs: Long,
    val byteCount: Long,
    val outcome: String,
) {
    data class Hop(val statusCode: Int, val fromHost: String, val toHost: String)

    fun logFields(): String {
        val host = finalUrl?.let(PlayerLoadDiagnostics::hostOf) ?: "-"
        return "status=${statusCode ?: "-"} hops=${hops.size} host=$host ttfbMs=${ttfbMs ?: "-"} totalMs=$totalMs " +
            "bytes=$byteCount total=${totalLength ?: "-"} type=${mediaType(contentType) ?: "-"} outcome=$outcome"
    }

    override fun toString(): String = logFields()

    companion object {
        private const val MEDIA_TYPE_CHARACTERS = "abcdefghijklmnopqrstuvwxyz0123456789/.+-"
        private const val MAX_MEDIA_TYPE_LENGTH = 64

        /** The bare lowercased media type of a `Content-Type`, limited to token characters (Apple `mediaType`). */
        fun mediaType(raw: String?): String? {
            val bare = raw?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT) ?: return null
            return bare.filter { it in MEDIA_TYPE_CHARACTERS }.take(MAX_MEDIA_TYPE_LENGTH).takeIf { it.isNotEmpty() }
        }
    }
}

/**
 * The final media URL a prepared next episode's probe captured, bound to that episode and the add-on link it
 * came from. Held in memory only: never persisted, synced or logged, and [toString] names only the host.
 */
internal data class PreparedTransport(
    val url: String,
    val episodeId: String,
    val sourceUrl: String,
    val resolvedAtMs: Long,
) {
    val host: String? get() = PlayerLoadDiagnostics.hostOf(url)
    override fun toString(): String = "transport host=${host ?: "-"}"
}

/** When a prepared episode may open the final URL instead of its add-on link (Apple `PreparedTransportPolicy`). */
internal object PreparedTransportPolicy {
    /** The remote switch, the same key on every platform. Baked default: [com.vortx.android.config.RemoteConfigDefaults.FEATURE_BINGE_FINAL_TRANSPORT]. */
    const val REMOTE_CONFIG_KEY = "bingeFinalTransport"
    /** A captured link older than this is not opened. */
    const val MAX_AGE_MS = 600_000L
    private val REDIRECT_STATUSES = setOf(301, 302, 303, 307, 308)

    enum class Rejection(val wire: String) {
        NO_REDIRECT("no-redirect"), INSECURE("insecure"), STATUS("status"), TYPE("type"), SIZE("size"),
        HEADERS("headers"), LOCAL("local"), CREDENTIALS("credentials"),
    }

    data class Capture(val transport: PreparedTransport?, val rejection: Rejection?)

    /**
     * Keep the probe's final URL only when it is a real redirect to another host, over https, with no user info,
     * not local, a 206 (or a 200 with a length), a video or octet-stream type, and the add-on's size hint matches.
     */
    fun capture(
        sourceUrl: String,
        requestHeaders: Map<String, String>,
        videoSize: Long?,
        receipt: TransportReceipt,
        episodeId: String,
        nowMs: Long,
    ): Capture {
        fun reject(reason: Rejection) = Capture(null, reason)
        if (requestHeaders.isNotEmpty()) return reject(Rejection.HEADERS)
        if (!isRemoteHttp(sourceUrl)) return reject(Rejection.LOCAL)
        val redirected = receipt.hops.any {
            it.statusCode in REDIRECT_STATUSES && !it.toHost.equals(it.fromHost, ignoreCase = true)
        }
        val final = receipt.finalUrl
        if (!redirected || final == null) return reject(Rejection.NO_REDIRECT)
        val uri = runCatching { URI(final) }.getOrNull() ?: return reject(Rejection.NO_REDIRECT)
        if (!uri.scheme.equals("https", ignoreCase = true)) return reject(Rejection.INSECURE)
        if (uri.rawUserInfo != null) return reject(Rejection.CREDENTIALS)
        if (!isRemoteHttp(final)) return reject(Rejection.LOCAL)
        when (receipt.statusCode) {
            206 -> Unit
            200 -> if ((receipt.totalLength ?: 0L) <= 0L) return reject(Rejection.STATUS)
            else -> return reject(Rejection.STATUS)
        }
        if (!acceptsContentType(receipt.contentType)) return reject(Rejection.TYPE)
        if (videoSize != null && videoSize > 0L && receipt.totalLength != videoSize) return reject(Rejection.SIZE)
        return Capture(PreparedTransport(final, episodeId, sourceUrl, nowMs), null)
    }

    /** The URL to open for the consumed prepared value, or null to open its add-on link. */
    fun adoptedUrl(transport: PreparedTransport?, episodeId: String, sourceUrl: String, enabled: Boolean,
                   nowMs: Long): String? {
        if (!enabled || transport == null || transport.episodeId != episodeId || transport.sourceUrl != sourceUrl) {
            return null
        }
        return transport.url.takeIf { isFresh(transport.resolvedAtMs, nowMs) }
    }

    /**
     * A capture younger than [MAX_AGE_MS] on a clock that did not move backwards. The same rule holds for a capture
     * adopted at the advance and for one frozen by a prefetch arm ([com.vortx.android.player.BingePrefetchArmRecord]).
     */
    fun isFresh(resolvedAtMs: Long, nowMs: Long): Boolean = nowMs - resolvedAtMs in 0 until MAX_AGE_MS

    /** Only a remote headerless http link, with no bound user agent, outside the streaming server, is probed. */
    fun probes(playable: Playable): Boolean =
        !playable.isTorrent && !playable.viaStreamingServer && playable.headers.isEmpty() &&
            playable.userAgent == null && isRemoteHttp(playable.url)

    fun acceptsContentType(raw: String?): Boolean {
        val type = TransportReceipt.mediaType(raw) ?: return false
        return type == "application/octet-stream" || (type.startsWith("video/") && type.length > "video/".length)
    }

    private fun isRemoteHttp(url: String): Boolean {
        val uri = runCatching { URI(url) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        if (scheme != "https" && scheme != "http") return false
        val host = PlayerLoadDiagnostics.hostOf(url) ?: return false
        return !isLocalHost(host)
    }

    /** Loopback, private, link-local, carrier-grade and unique-local literals (Apple `isLocalPlaybackHost`). */
    internal fun isLocalHost(host: String): Boolean {
        if (host == "localhost" || host.endsWith(".localhost")) return true
        val literal = host.matches(IPV4_LITERAL) || host.contains(':')
        if (!literal) return false
        // A literal never reaches DNS: getByName only parses it.
        val address = runCatching { InetAddress.getByName(host) }.getOrNull() ?: return true
        val bytes = address.address
        if (address.isLoopbackAddress || address.isAnyLocalAddress || address.isLinkLocalAddress ||
            address.isSiteLocalAddress || address.isMulticastAddress) return true
        if (bytes.size == 4) {
            val first = bytes[0].toInt() and 0xff
            val second = bytes[1].toInt() and 0xff
            return first == 0 || (first == 100 && second in 64..127)
        }
        return (bytes[0].toInt() and 0xfe) == 0xfc
    }

    private val IPV4_LITERAL = Regex("^\\d{1,3}(\\.\\d{1,3}){3}$")
}

/** One reopen of the add-on link when an armed final-URL load fails before its first frame. */
internal class PreparedTransportFallback<Owner : Any> {
    private var armed: Owner? = null

    @Synchronized fun arm(owner: Owner) { armed = owner }

    @Synchronized fun clear() { armed = null }

    /** Spends the arm for [failedOwner]; true only when it was armed for that load and nothing played yet. */
    @Synchronized fun takeFallback(failedOwner: Owner, hasStartedPlaying: Boolean): Boolean {
        if (armed != failedOwner) return false
        armed = null
        return !hasStartedPlaying
    }

    /**
     * A terminal callback of [failedOwner]'s load: only its own error end ([fileStarted]: this load's START_FILE
     * was seen, so the previous file's END_FILE queued before it never spends the arm) of a load that opened the
     * final URL ([opensFinal]) spends it.
     */
    @Synchronized fun takeFallback(failedOwner: Owner, hasStartedPlaying: Boolean, errorEnd: Boolean,
                                   opensFinal: Boolean, fileStarted: Boolean): Boolean =
        errorEnd && opensFinal && fileStarted && takeFallback(failedOwner, hasStartedPlaying)
}

/**
 * One bounded ranged GET of a prepared link with the player's own identity: the engine's user agent and a
 * Range, no cookies, no referrer, no caches. Redirects are followed by hand so every hop carries exactly that
 * identity and is recorded, and the answering URL is what the player itself would reach.
 */
internal object PreparedTransportProbe {
    private const val MAX_REDIRECTS = 8
    private const val READ_BUFFER_BYTES = 64 * 1024

    fun probe(url: String, userAgent: String, limitBytes: Int, timeoutMs: Int): TransportReceipt {
        val started = System.nanoTime()
        fun elapsed() = (System.nanoTime() - started) / 1_000_000L
        val hops = mutableListOf<TransportReceipt.Hop>()
        var current = url
        var ttfb: Long? = null
        fun receipt(status: Int?, type: String?, total: Long?, bytes: Long, outcome: String, finalUrl: String?) =
            TransportReceipt(status, hops.toList(), finalUrl, type, total, ttfb, elapsed(), bytes, outcome)
        repeat(MAX_REDIRECTS + 1) {
            if (elapsed() > timeoutMs) return receipt(null, null, null, 0L, "timeout", current)
            val connection = try {
                (URL(current).openConnection() as? HttpURLConnection)
                    ?: return receipt(null, null, null, 0L, "scheme", null)
            } catch (_: IOException) {
                return receipt(null, null, null, 0L, "error", null)
            } catch (_: IllegalArgumentException) {
                return receipt(null, null, null, 0L, "error", null)
            }
            try {
                connection.instanceFollowRedirects = false
                connection.useCaches = false
                connection.connectTimeout = timeoutMs
                connection.readTimeout = timeoutMs
                connection.setRequestProperty("User-Agent", userAgent)
                connection.setRequestProperty("Range", "bytes=0-${limitBytes - 1}")
                connection.setRequestProperty("Accept-Encoding", "identity")
                val status = connection.responseCode
                val fromHost = PlayerLoadDiagnostics.hostOf(current) ?: "-"
                if (status in 300..399) {
                    val location = connection.getHeaderField("Location")
                        ?: return receipt(status, null, null, 0L, "redirect", current)
                    val next = runCatching { URL(URL(current), location).toString() }.getOrNull()
                        ?.takeIf { it.startsWith("https://", true) || it.startsWith("http://", true) }
                        ?: return receipt(status, null, null, 0L, "redirect", current)
                    hops += TransportReceipt.Hop(status, fromHost, PlayerLoadDiagnostics.hostOf(next) ?: "-")
                    current = next
                    return@repeat
                }
                ttfb = elapsed()
                val type = connection.contentType
                val total = when (status) {
                    206 -> connection.getHeaderField("Content-Range")?.substringAfterLast('/')?.trim()?.toLongOrNull()
                    200 -> connection.contentLengthLong.takeIf { it > 0L }
                    else -> null
                }
                if (status != 206) {
                    return receipt(status, type, total, 0L, if (status == 200) "refused" else "status", current)
                }
                var read = 0L
                val buffer = ByteArray(READ_BUFFER_BYTES)
                connection.inputStream.use { input ->
                    while (read < limitBytes && elapsed() <= timeoutMs) {
                        val count = input.read(buffer, 0, minOf(buffer.size.toLong(), limitBytes - read).toInt())
                        if (count < 0) break
                        read += count
                    }
                }
                return receipt(status, type, total, read, "ok", current)
            } catch (_: IOException) {
                return receipt(null, null, null, 0L, "error", current)
            } finally {
                connection.disconnect()
            }
        }
        return receipt(null, null, null, 0L, "redirects", current)
    }
}
