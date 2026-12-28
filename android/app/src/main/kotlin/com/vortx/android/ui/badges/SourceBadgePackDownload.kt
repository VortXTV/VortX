package com.vortx.android.ui.badges

import com.vortx.android.engine.OHJson
import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.engine.buildAddonManifestClient
import java.io.IOException
import java.net.URI
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.CookieJar
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Request
import okhttp3.Response

/** Explicit, one-shot import. The connection admits only public DNS results, without proxies or redirects. */
internal object BadgePackDownload {
    private val client by lazy {
        buildAddonManifestClient(8_000).newBuilder().cookieJar(CookieJar.NO_COOKIES).retryOnConnectionFailure(false).build()
    }

    fun request(text: String): Request? {
        if (text.length !in 1..2048) return null
        val uri = runCatching { URI(text) }.getOrNull() ?: return null
        val url = text.toHttpUrlOrNull() ?: return null
        if (!url.isHttps || uri.host == null || url.port != 443 || uri.rawUserInfo != null ||
            uri.rawQuery != null || uri.rawFragment != null || url.host == "localhost" ||
            url.host.endsWith(".local") || url.host.endsWith(".localhost")) return null
        if (runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(url.host) }.isFailure) return null
        return Request.Builder().url(url).header("Accept", "application/json").build()
    }

    internal fun preview(response: Response, base: BadgePack): BadgeImport? {
        if (response.code != 200) return null
        val body = response.body
        if (body.contentLength() > BadgePack.MAX_BYTES) return null
        val source = body.source()
        if (source.request(BadgePack.MAX_BYTES + 1L)) return null
        return try {
            BadgePack.preview(OHJson.utf8(source.readByteArray()), base)
        } catch (_: java.nio.charset.CharacterCodingException) { null }
    }

    suspend fun fetch(text: String, base: BadgePack): BadgeImport? = suspendCancellableCoroutine { continuation ->
        val request = request(text) ?: return@suspendCancellableCoroutine continuation.resume(null)
        val call = client.newCall(request)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) = continuation.resume(null)

            override fun onResponse(call: Call, response: Response) {
                val result = try {
                    response.use { if (continuation.isActive) preview(it, base) else null }
                } catch (_: Exception) { null }
                continuation.resume(result)
            }
        })
    }
}
