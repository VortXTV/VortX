package com.vortx.android.cast

import com.vortx.android.model.Playable
import java.io.IOException
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dns
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

/** Only an explicit route choice can reach this sender check. Never fetch or cache the body. */
internal object CastMediaProbe {
    class Headers(val status: Int, val type: String? = null, val location: String? = null)
    class Destination(val url: String, val contentType: String)

    suspend fun resolve(
        playable: Playable,
        current: () -> Boolean,
        exchange: suspend (Request) -> Headers? = ::headers,
    ): Destination? {
        if (!current() || !CastEligibility.isCastable(playable)) return null
        val source = playable.url
        CastEligibility.receiverContentType(playable)?.let { return Destination(source, it) }
        return withTimeoutOrNull(12_000L) {
            var target = source
            var range = false
            val visited = mutableSetOf(source)
            while (current()) {
                val request = Request.Builder().url(target).apply {
                    if (range) header("Range", "bytes=0-0").header("Accept-Encoding", "identity")
                    else head()
                }.build()
                val response = exchange(request) ?: return@withTimeoutOrNull null
                if (!current()) return@withTimeoutOrNull null
                if (response.status in listOf(301, 302, 303, 307, 308)) {
                    val next = response.location?.let { request.url.resolve(it) } ?: return@withTimeoutOrNull null
                    if (next.scheme != request.url.scheme || next.host != request.url.host || next.port != request.url.port ||
                        !CastEligibility.reusableAddress(next.toString()) || visited.size >= 4 || !visited.add(next.toString()))
                        return@withTimeoutOrNull null
                    target = next.toString()
                    continue
                }
                val mime = response.type?.substringBefore(';')?.trim()?.lowercase()
                val success = response.status == 200 || response.status == 206
                if (!range && (response.status == 405 || response.status == 501 ||
                    success && (mime.isNullOrEmpty() || mime == "application/octet-stream"))) {
                    range = true
                    continue
                }
                if (!success) return@withTimeoutOrNull null
                val type = when (mime) {
                    "application/vnd.apple.mpegurl", "application/x-mpegurl" -> "application/x-mpegURL"
                    "application/dash+xml", "video/webm", "video/mp4" -> mime
                    else -> return@withTimeoutOrNull null
                }
                return@withTimeoutOrNull Destination(target, type)
            }
            null
        }
    }

    // A private client has no session cookies, credential handlers, provider headers or app cache.
    private val client by lazy {
        OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .callTimeout(6, TimeUnit.SECONDS)
            .dns(object : Dns {
                override fun lookup(hostname: String) = Dns.SYSTEM.lookup(hostname).also { addresses ->
                    if (addresses.isEmpty() || addresses.any { !CastEligibility.allowedAddress(hostname, it.hostAddress.orEmpty()) })
                        throw UnknownHostException()
                }
            })
            .build()
    }

    private suspend fun headers(request: Request): Headers? = withContext(Dispatchers.IO) {
        suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) = continuation.resume(null)
                override fun onResponse(call: Call, response: Response) {
                    val result = response.use {
                        // Cancel before close, including when an origin ignores bytes=0-0.
                        call.cancel()
                        Headers(it.code, it.header("Content-Type"), it.header("Location"))
                    }
                    continuation.resume(result)
                }
            })
        }
    }
}
