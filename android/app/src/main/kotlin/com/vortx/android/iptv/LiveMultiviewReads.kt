package com.vortx.android.iptv

import com.vortx.android.engine.buildAddonManifestClient
import com.vortx.android.net.VortXEdgeAuth
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.Call
import okhttp3.Interceptor
import okhttp3.Request

private fun refused(): Nothing = throw IOException("Live channel unavailable")

/** A selected station owns its requests, including variant playlists, window refreshes and segments.
 * No discovery, redirects, cookies, alternate methods, persistent cache or resolver fallbacks. */
internal class WallReads(
    private val client: Call.Factory = publicClient,
    private val onLimit: (WallAllowance) -> Boolean = { it.remaining > 0 },
    private val current: () -> Boolean,
) : AutoCloseable {
    private class Transfer(val owner: WallReads) {
        val sent = AtomicBoolean()
    }

    private val calls = mutableSetOf<Call>()
    @Volatile private var closed = false

    private fun checkOwner() {
        if (closed || !current()) refused()
    }

    fun station(channel: LiveGuideChannel): WallDelivery? {
        val endpoint = wallStreamRequest(channel) ?: return null
        var budget = WallAllowance()
        val body = read(endpoint, 256 * 1024) { budget = it }.decodeToString(throwOnInvalidSequence = true)
        val delivery = wallDelivery(body, channel) { !closed && current() } ?: return null
        val combined = budget.intersect(delivery.allowance)
        return WallDelivery(delivery.url?.takeIf { combined.remaining > 0 }, combined)
    }

    fun media(url: String, playlist: Boolean): ByteArray {
        if (!wallMediaUrl(url, playlist)) refused()
        val bytes = read(url, if (playlist) 512 * 1024 else 8 * 1024 * 1024)
        if (playlist) {
            if (!clearLivePlaylist(bytes.decodeToString(throwOnInvalidSequence = true))) refused()
        } else {
            // Only whole, unscrambled MPEG-TS packets. Do not hand an HTML error, key or file to a decoder.
            if (bytes.size < 3 * 188 || bytes.size % 188 != 0) refused()
            for (i in bytes.indices step 188) {
                val flags = bytes[i + 3].toInt()
                if (bytes[i] != 0x47.toByte() || (bytes[i + 1].toInt() and 0x80) != 0 ||
                    (flags and 0xc0) != 0 || (flags and 0x30) == 0) refused()
            }
        }
        checkOwner()
        return bytes
    }

    private fun read(url: String, limit: Int, headers: (WallAllowance) -> Unit = {}): ByteArray {
        checkOwner()
        val builder = Request.Builder().url(url).header("Accept-Encoding", "identity").tag(Transfer::class.java, Transfer(this))
        VortXEdgeAuth.signingHeaders("GET", builder.build().url.toUrl())?.let { signed ->
            builder.header("X-VX-Ts", signed.ts).header("X-VX-Kid", signed.kid).header("X-VX-Sig", signed.sig)
        }
        val request = builder.build()
        val call = client.newCall(request)
        synchronized(calls) {
            if (closed) refused()
            calls.add(call)
        }
        return try {
            checkOwner()
            call.execute().use { response ->
                checkOwner()
                if (response.priorResponse != null || response.request.url != request.url) refused()
                response.headers.wallAllowance()?.let {
                    headers(it)
                    if (!onLimit(it)) refused()
                }
                if (response.code != 200 || !response.headers.permitsWall() || response.header("Content-Disposition")?.contains("attachment", true) == true)
                    refused()
                val source = response.body.source()
                if (source.request(limit + 1L)) refused()
                source.readByteArray().also { checkOwner() }
            }
        } finally {
            synchronized(calls) { calls.remove(call) }
        }
    }

    override fun close() {
        synchronized(calls) { closed = true; calls.toList() }.forEach(Call::cancel)
    }

    private companion object {
        // This factory uses public-only DNS at connection time and disables both forms of redirect.
        val publicClient by lazy {
            buildAddonManifestClient(12_000).newBuilder().retryOnConnectionFailure(false)
                .addNetworkInterceptor(Interceptor { chain ->
                    val request = chain.request()
                    val transfer = request.tag(Transfer::class.java) ?: refused()
                    if (!transfer.sent.compareAndSet(false, true)) refused()
                    transfer.owner.checkOwner()
                    chain.proceed(request)
                }).build()
        }
    }
}

/** Unknown decoder instance counts permit only the first preview. No decoder means no requests. */
internal fun wallDecoderLimit(instances: Int, memoryMb: Int, lowRam: Boolean): Int {
    if (instances == 0) return 0
    val memory = when {
        lowRam || memoryMb <= 250 -> 1
        memoryMb <= 500 -> 2
        else -> 4
    }
    return instances.coerceIn(1, memory)
}
