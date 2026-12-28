package com.vortx.android.iptv

import com.vortx.android.net.VortXEdgeAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/// Minimal suspend HTTP helper for the hosted IPTV converter, mirroring [com.vortx.android.skip.SkipHttp]
/// and [com.vortx.android.integrations.IntegrationsHttp]: `java.net.HttpURLConnection` (no new networking
/// dependency, the register / revoke payloads are tiny JSON documents) run on [Dispatchers.IO], with each
/// initial request signed by [VortXEdgeAuth] right before send.
///
/// `iptv.vortx.tv` is in the signer's gated-host set, so [VortXEdgeAuth.sign] stamps the `X-VX-*` HMAC
/// headers on every call here. Signing is a safe no-op that stays observe-safe until the edge secret is
/// provisioned and tightens later with no client change (the SAME split the skip stack uses, and the SAME
/// behaviour the Apple `IPTVConverterClient` gets from `VortXEdgeAuth.sign(&req)`).
///
/// Fail-soft: a transport failure (offline / DNS / TLS / timeout) surfaces as status 0 + empty body, never a
/// thrown exception, so the caller stays fail-soft exactly like the Apple `try? URLSession.shared.data(for:)`.
internal object IPTVHttp {

    /// Apple sets `timeoutInterval = 20` on register and `12` on revoke (IPTVConverterClient.swift). Match.
    const val REGISTER_TIMEOUT_MS = 20_000
    const val REVOKE_TIMEOUT_MS = 12_000

    /// Status 0 is reserved for a transport failure (no HTTP response reached). A real HTTP status passes
    /// through untouched so the caller can branch on 2xx vs the worker's error codes exactly as Apple does.
    data class Response(val status: Int, val body: String, val redirected: Boolean = false, val recordingDenied: Boolean = false) {
        override fun toString(): String = "Response(status=$status)"
        val isSuccess: Boolean get() = status in 200..299
        val confirmedRevocation: Boolean get() = status == 200 || status == 204
    }

    /// Perform an HTTP request with an optional JSON [body]. [headers] are set verbatim. Returns the status +
    /// response body (reading the error stream on a non-2xx so an error JSON stays available). Runs on
    /// [Dispatchers.IO]; signs the gated VortX host via [VortXEdgeAuth].
    suspend fun request(
        method: String,
        urlString: String,
        headers: Map<String, String> = emptyMap(),
        body: String? = null,
        timeoutMs: Int = REGISTER_TIMEOUT_MS,
        open: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    ): Response = withContext(Dispatchers.IO) {
        val guideGet = method.equals("GET", ignoreCase = true) && headers.isEmpty() && body == null
        fun connectionTo(url: URL) = open(url).apply {
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            useCaches = false
        }
        var connection: HttpURLConnection? = null
        try {
            connection = connectionTo(URL(urlString)).apply {
                requestMethod = method.uppercase()
                // See the first guide redirect even when the chain ends at our original URL.
                // Registration and revocation POSTs never follow a redirect.
                if (requestMethod == "POST" || guideGet) instanceFollowRedirects = false
                headers.forEach { (name, value) -> setRequestProperty(name, value) }
                if (body != null) {
                    doOutput = true
                    if (!headers.containsKey("Content-Type")) setRequestProperty("Content-Type", "application/json")
                }
            }
            // Stamp X-VX-* for the gated VortX host, AFTER method + URL are set and BEFORE the body is
            // written / the response is read, per the signer's contract.
            VortXEdgeAuth.sign(connection)
            if (body != null) connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            var status = connection.responseCode
            val redirect = if (guideGet && HttpURLConnection.getFollowRedirects() &&
                (status in 300..303 || status == 307 || status == 308))
                connection.getHeaderField("Location")?.takeIf { it.isNotBlank() } else null
            if (redirect != null) {
                val target = URL(connection.url, redirect)
                if (target.protocol != "http" && target.protocol != "https") return@withContext Response(status, "")
                connection.disconnect()
                // A clean GET carries no original signature. The platform bounds any further redirects.
                connection = connectionTo(target)
                status = connection.responseCode
            }
            val stream = if (status in 200..399) connection.inputStream else connection.errorStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
            // Retain only the recording decision. Raw provider headers never enter the guide or its cache.
            val recordingDenied = guideGet && connection.headerFields.any { (name, values) ->
                name != null && !LiveRecordRights.response(name, values.orEmpty())
            }
            Response(status, text, redirected = redirect != null || connection.url.toExternalForm() != urlString,
                recordingDenied = recordingDenied)
        } catch (_: IOException) {
            // Offline / DNS / TLS / timeout: report a transport failure (status 0) rather than throwing, so a
            // network outage never crashes the add-playlist flow.
            Response(0, "")
        } finally {
            connection?.disconnect()
        }
    }
}
