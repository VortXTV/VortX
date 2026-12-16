package com.vortx.android.skip

import com.vortx.android.net.VortXEdgeAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/// Minimal suspend HTTP helper shared by the skip stack ([SkipTimestampService], [SkipDBClient],
/// [AniSkipService]). Uses `java.net.HttpURLConnection` like [com.vortx.android.person.TMDBPersonClient] /
/// [com.vortx.android.integrations.IntegrationsHttp] rather than pulling in a new networking dependency:
/// the payloads here are tiny skip-timestamp JSON documents, so the platform HTTP stack is enough.
///
/// Reads and primary submissions run through [VortXEdgeAuth.sign] right before send. That call is a NO-OP for hosts
/// not in the signer's gated set, so a VortX leg (skip.vortx.tv) gets the `X-VX-*` HMAC headers while a
/// third-party leg (theintrodb.org / skipdb.tv / aniskip.com / kitsu.io / a user's custom mirror) passes
/// through unsigned automatically. This mirrors the Apple split where only the `*.vortx.tv` calls run
/// `VortXEdgeAuth.sign(&request)` and the third-party calls deliberately do not.
///
/// Fail-soft: a transport failure (offline / DNS / TLS / timeout) surfaces as [Result] with status 0 and
/// an empty body (never a thrown network exception), so every caller stays fail-soft exactly like the
/// Apple `try?`-wrapped `URLSession.shared.data(for:)`.
internal object SkipHttp {

    /// Apple sets `timeoutInterval = 5` on the skip READ requests and `10` on the SUBMIT requests. Match.
    const val READ_TIMEOUT_MS = 5_000
    const val SUBMIT_TIMEOUT_MS = 10_000
    const val SUBMISSION_URL = "https://skip.vortx.tv/skip/contribute"
    const val CANCELLED = -1

    /// Status 0 is reserved for a transport failure (no HTTP response reached). A real HTTP status is
    /// passed through untouched so callers can branch on 200 / 404 / 429 / 400 exactly as the Apple code.
    data class Result(val status: Int, val body: String) {
        val isSuccess: Boolean get() = status in 200..299
    }

    /// Reads can be abandoned on return to the caller. POSTs must settle the receipt first.
    suspend fun request(
        method: String,
        urlString: String,
        headers: Map<String, String> = emptyMap(),
    ): Result = withContext(Dispatchers.IO) { requestOnIO(method, urlString, headers) }

    /// Run on the caller's IO dispatcher. A nested withContext could discard a completed
    /// submission when the editor closes between reading the response and invalidating the cache.
    suspend fun requestOnIO(
        method: String,
        urlString: String,
        headers: Map<String, String> = emptyMap(),
        body: String? = null,
        timeoutMs: Int = READ_TIMEOUT_MS,
        submissionAllowed: (() -> Boolean)? = null,
        open: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    ): Result {
        var connection: HttpURLConnection? = null
        return try {
            connection = open(URL(urlString)).apply {
                requestMethod = method.uppercase()
                if (submissionAllowed != null) {
                    instanceFollowRedirects = false
                    // Streaming also prevents automatic retries that replay a POST after a failed read.
                    if (body != null) setFixedLengthStreamingMode(body.toByteArray(Charsets.UTF_8).size)
                }
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                useCaches = false
                headers.forEach { (name, value) -> setRequestProperty(name, value) }
                if (body != null) {
                    doOutput = true
                    if (!headers.containsKey("Content-Type")) setRequestProperty("Content-Type", "application/json")
                }
            }
            // Stamp X-VX-* for the gated VortX hosts (no-op for third-party hosts), AFTER method + URL are
            // set and BEFORE the body is written / the response is read, per the signer's contract.
            if (submissionAllowed == null || urlString == SUBMISSION_URL) VortXEdgeAuth.sign(connection)
            if (submissionAllowed != null) {
                currentCoroutineContext().ensureActive()
                if (!submissionAllowed()) return Result(CANCELLED, "")
            }
            if (body != null) {
                val stream = connection.outputStream
                // Connecting can block. Recheck before the first body byte. A denied fixed-length
                // stream is disconnected by finally, without closing it as a completed submission.
                if (submissionAllowed != null) {
                    currentCoroutineContext().ensureActive()
                    if (!submissionAllowed()) return Result(CANCELLED, "")
                }
                stream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            }
            val status = connection.responseCode
            if (submissionAllowed != null && status in 300..399) return Result(status, "")
            val stream = if (status in 200..399) connection.inputStream else connection.errorStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
            Result(status, text)
        } catch (_: IOException) {
            // Offline / DNS / TLS / timeout: report a transport failure (status 0) rather than throwing,
            // so a network outage never blocks playback or the skip button.
            Result(0, "")
        } finally {
            connection?.disconnect()
        }
    }
}
