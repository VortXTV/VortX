package com.vortx.android.usenet

import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.engine.VortxServer
import com.vortx.android.engine.OHJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.Proxy
import java.net.URI
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal class NativeNzbPlayback(val url: String, val lease: AutoCloseable, val isLocal: Boolean = true,
    val selectedFileIdx: Int? = null, val localAdmission: (() -> Boolean)? = null) {
    override fun toString(): String = "NativeNzbPlayback(<local lease>)"
}

/** Full playback polling is worker-only. A renderer needs a separately retained, in-memory proof. */
internal class NzbPlaybackLifetime(worker: () -> Boolean, val retained: () -> Boolean) : () -> Boolean by worker

/** Local to one successful open. Do not attach the report to a listing, a reusable key or history. */
internal sealed class NzbMediaLease : AutoCloseable {
    private class Gap(val url: String, val parts: Int, val current: () -> Boolean)
    @Volatile private var gap: Gap? = null

    fun rememberGap(url: String, count: Int, lifetime: (() -> Boolean)?, open: () -> Boolean) {
        val retained = (lifetime as? NzbPlaybackLifetime)?.retained ?: return
        if (count > 0 && gap == null) gap = Gap(url, count) { open() && retained() && open() }
    }

    fun missingParts(url: String): Int? {
        val selected = gap?.takeIf { it.url == url } ?: return null
        return selected.parts.takeIf { runCatching(selected.current).getOrDefault(false) }
    }
}

internal fun AutoCloseable?.selectedNzbMissingParts(url: String): Int? =
    (this as? NzbMediaLease)?.missingParts(url)

/** Credential control is literal-loopback, proxy-free and redirect-free, including the capability probe. */
internal class NativeNzbTransport(
    private val serverBase: suspend () -> String?,
    client: OkHttpClient = OkHttpClient.Builder()
        .proxy(Proxy.NO_PROXY).followRedirects(false).followSslRedirects(false)
        // Just above the engine's 30 s preparation window, so its typed timeout arrives instead of a cut-off.
        .connectTimeout(4, TimeUnit.SECONDS).readTimeout(35, TimeUnit.SECONDS)
        .callTimeout(40, TimeUnit.SECONDS).build(),
    /** How much of a release the engine may download ahead to disk (null: leave the engine default). */
    private val diskAllowance: () -> Long? = { null },
    private val segmentHealthEnabled: () -> Boolean = { RemoteConfig.isFeatureOn("usenetSegmentHealth", true) },
) {
    private val client = client.newBuilder().proxy(Proxy.NO_PROXY).followRedirects(false).followSslRedirects(false).build()
    /**
     * [reason] is the engine's enumerated failure code (never a body, URL or credential), null when the failure
     * is not the engine's. [torBoxNotTried] marks a failure where TorBox is configured but was not asked to
     * download, because the viewer's own providers are saved.
     */
    class Unavailable(val reason: String? = null, val torBoxNotTried: Boolean = false, val coveredPost: String? = null) :
        IllegalStateException("Native NZB transport is unavailable")

    /** Record why the on-device route failed (an enumerated reason only), then fail it. */
    private fun unavailable(reason: String, engineReason: String? = null): Unavailable {
        DiagnosticsLog.log("usenet", "native_create result=failed reason=$reason")
        return Unavailable(engineReason)
    }
    /** The engine opened the NZB but no file matched the selection (Rust `selection_unmatched`). */
    class SelectionUnmatched : IllegalStateException("No NZB file matched the selection")

    /**
     * What an engine that advertises release outcomes says about one create: the post's hash, whether every
     * article was missing on every provider tried, and whether the release opened. Never a URL, body or
     * credential. The engine keeps the dead and played book itself ([lookUpReleaseOutcomes]).
     */
    data class ReleaseReport(
        val postHash: String?,
        val missingOnEveryProvider: Boolean,
        val opened: Boolean,
    )

    /** One lookup, already inside the engine's limits. [servers] holds provider endpoints only. */
    data class OutcomeLookup(val nzbUrls: List<String>, val postHashes: List<String>, val servers: List<String>) {
        override fun toString(): String = "OutcomeLookup(links=${nzbUrls.size}, posts=${postHashes.size}, servers=${servers.size})"
    }

    data class Selection(val fileIdx: Int? = null, val fileMustInclude: String? = null,
        val season: Int? = null, val episode: Int? = null) {
        fun appendTo(value: JSONObject): JSONObject {
            require(fileIdx == null || fileIdx >= 0) { "Invalid NZB file selection" }
            require(fileMustInclude == null || fileMustInclude.toByteArray(Charsets.UTF_8).size <= 512) { "Invalid NZB file selection" }
            require((season == null) == (episode == null) && (season == null || season in 0..9999) &&
                (episode == null || episode in 1..9999)) { "Invalid NZB episode selection" }
            fileIdx?.let { value.put("fileIdx", it) }
            fileMustInclude?.let { value.put("fileMustInclude", it) }
            season?.let { value.put("episode", JSONObject().put("season", it).put("episode", episode)) }
            return value
        }
        override fun toString(): String = "Selection(<NZB media constraints>)"

        /**
         * The second, add-on-trusting attempt after a strict selection matched nothing: only the add-on's own
         * `fileMustInclude`, without VortX's season/episode or a `fileIdx` whose order may be the add-on's.
         * Anime packs number episodes differently from the catalogue and the add-on maps them. Null when the
         * add-on gave no pattern. The engine still refuses a pattern matching more than one file.
         */
        val addonPatternOnly: Selection?
            get() = fileMustInclude?.takeIf { it.isNotBlank() && (season != null || fileIdx != null) }
                ?.let { Selection(fileMustInclude = it) }
    }

    suspend fun create(
        mirrors: List<String>, servers: List<String>, timeoutMs: Long,
        selection: Selection = Selection(),
        playbackIsCurrent: (() -> Boolean)? = null,
        /** Hears this create's release report, only from an engine that advertises release outcomes. */
        onRelease: ((ReleaseReport) -> Unit)? = null,
        isCurrent: () -> Boolean,
    ): NativeNzbPlayback {
        if (VortxServer.protectedTrial) throw NativeNzbRouting.ControlUnavailable()
        require(timeoutMs > 0) { "Invalid NZB deadline" }
        val urls = NativeNzbInputs.mirrors(null, mirrors)
        val providers = NativeNzbInputs.eligibleServers(servers)
        require(providers.size == servers.size) { "NNTP credentials require TLS" }
        require(urls.isNotEmpty() && providers.isNotEmpty()) { "NZB transport inputs are missing" }
        val payload = selection.appendTo(JSONObject().put("servers", JSONArray(providers)).put("nzbUrls", JSONArray(urls)))
        val admission = { isCurrent() && (playbackIsCurrent?.invoke() ?: true) }
        var operation: Operation? = null
        var missingParts: Int? = null
        try {
            // Keep the operation lease even if withContext discards a late return on cancellation.
            return withTimeout(timeoutMs) {
                withContext(Dispatchers.IO) {
                    checkCurrent(admission)
                    val base = localBase(serverBase() ?: throw unavailable("no_server"))
                    checkCurrent(admission)
                    val capability = request(Request.Builder().url("$base/nzb/capabilities").get().build(), 4_000)
                    if (capability.first != 200 || !acceptsCapabilities(capability.second)) {
                        throw unavailable("capabilities_${capability.first}")
                    }
                    if (advertisesDiskPreload(capability.second)) diskAllowance()?.let { postDiskAllowance(base, it) }
                    // An older engine sends none of the release fields; reading them anyway could only mislead.
                    val releaseSink = onRelease.takeIf { advertisesReleaseOutcomes(capability.second) }
                    checkCurrent(admission)
                    val owned = Operation(base, UUID.randomUUID().toString(), playbackIsCurrent ?: isCurrent).also { operation = it }
                    payload.put("operationId", owned.id)
                    val requestHealth = segmentHealthEnabled() && advertisesSegmentHealth(capability.second)
                    if (requestHealth) payload.put("segmentHealth", true)
                    val response = request(Request.Builder().url("$base/nzb/create")
                        .post(payload.toString().toRequestBody("application/json".toMediaType())).build(), timeoutMs)
                    releaseSink?.let { sink -> runCatching { sink(releaseReport(response.first, response.second)) } }
                    val engineBody = runCatching { JSONObject(response.second) }.getOrNull()
                    val engineError = engineBody?.optString("error").orEmpty()
                    if (response.first == 422 && engineError == "selection_unmatched") {
                        DiagnosticsLog.log("usenet", "native_create result=selection_unmatched servers=${providers.size}")
                        throw SelectionUnmatched()
                    }
                    // The engine's error is an enumerated code (never a body, URL or credential).
                    if (response.first !in 200..299) {
                        val failure = engineFailure(response.first, engineBody, advertisesReleaseOutcomes(capability.second))
                        DiagnosticsLog.log("usenet", "native_create result=failed reason=create_${response.first}_${failure.reason}")
                        throw failure
                    }
                    val key = try { JSONObject(response.second).opt("key") as? String } catch (_: Exception) { null }
                    // Rust keys are opaque random lowercase hex. Never accept another URL or path from the response.
                    if (key == null || !key.matches(Regex("[a-f0-9]{32}"))) throw unavailable("invalid_key")
                    DiagnosticsLog.log("usenet", "native_create result=ready servers=${providers.size} mirrors=${urls.size}")
                    if (requestHealth) missingParts = selectedMissingParts(response.second)
                    checkCurrent(admission)
                    NativeNzbPlayback("$base/nzb/stream?key=$key", owned, selectedFileIdx = selection.fileIdx)
                }
            }.also {
                // Publish only after a successful return through both cancellation boundaries.
                val count = missingParts
                if (count != null && segmentHealthEnabled() && admission() &&
                    currentCoroutineContext().isActive && operation?.isOpen == true) {
                    val lease = operation
                    lease.rememberGap(it.url, count, playbackIsCurrent) { lease.isOpen && segmentHealthEnabled() }
                    DiagnosticsLog.log("usenet", "selected_media missingParts=$count")
                }
            }
        } catch (_: TimeoutCancellationException) {
            operation?.close()
            // Our own attempt deadline is a route failure; a canceled caller/owner must stay terminal.
            currentCoroutineContext().ensureActive()
            throw unavailable("timeout_${timeoutMs / 1000}s", "timeout_${timeoutMs / 1000}s")
        } catch (cancel: CancellationException) {
            operation?.close()
            throw cancel
        } catch (unmatched: SelectionUnmatched) {
            operation?.close()
            throw unmatched
        } catch (error: Exception) {
            operation?.close()
            // No provider URL, credential JSON, response body, or underlying exception escapes diagnostics:
            // the line names only the failure's class.
            // Always a fresh, causeless Unavailable: a rethrown one can carry a recovered copy as its cause.
            if (error is Unavailable) throw Unavailable(error.reason, coveredPost = error.coveredPost)
            throw unavailable("error_${error.javaClass.simpleName}")
        }
    }

    /**
     * Asks the local engine at [base] what it remembers about [lookup]'s links and posts. Only a literal
     * loopback engine that advertises release outcomes is asked; nothing is sent to any other, and the server
     * is never started for it.
     */
    suspend fun lookUpReleaseOutcomes(base: String, lookup: OutcomeLookup): UsenetOutcomeEngine.Answer =
        withContext(Dispatchers.IO) {
            try {
                if (VortxServer.protectedTrial || lookup.servers.isEmpty()) return@withContext UsenetOutcomeEngine.Answer.Unreachable
                val origin = localBase(base)
                val capability = request(Request.Builder().url("$origin/nzb/capabilities").get().build(), 2_000)
                if (capability.first != 200) return@withContext UsenetOutcomeEngine.Answer.Unreachable
                if (!advertisesReleaseOutcomes(capability.second)) return@withContext UsenetOutcomeEngine.Answer.NotAdvertised
                val response = request(Request.Builder().url("$origin$OUTCOMES_LOOKUP_PATH")
                    .post(outcomeLookupBody(lookup).toRequestBody("application/json".toMediaType())).build(), 4_000)
                releaseOutcomes(response.first, response.second, lookup)?.let { UsenetOutcomeEngine.Answer.Answered(it) }
                    ?: UsenetOutcomeEngine.Answer.Unreachable
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                UsenetOutcomeEngine.Answer.Unreachable
            }
        }

    /** Asks the local engine at [base] to forget every release it remembers; true when it did (204). */
    suspend fun forgetReleaseOutcomes(base: String): Boolean = withContext(Dispatchers.IO) {
        try {
            if (VortxServer.protectedTrial) return@withContext false
            val origin = localBase(base)
            val capability = request(Request.Builder().url("$origin/nzb/capabilities").get().build(), 2_000)
            if (capability.first != 200 || !advertisesReleaseOutcomes(capability.second)) return@withContext false
            request(Request.Builder().url("$origin$OUTCOMES_FORGET_PATH").post(ByteArray(0).toRequestBody(null)).build(),
                4_000).first == 204
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Cancels precisely this request, including unknown/pending creates; never stops the shared server. Every
     * operation not closed yet is known to the process ([retireAllOperations]), and so is every cancel still on
     * its way to the engine ([settleOperationCancels]).
     */
    private inner class Operation(private val base: String, val id: String,
        playbackIsCurrent: () -> Boolean) : NzbMediaLease() {
        private val closed = AtomicBoolean(false)
        val isOpen: Boolean get() = !closed.get()
        private val lifetime = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        init {
            liveOperations += this
            lifetime.launch {
                while (isActive) {
                    delay(100)
                    if (!runCatching(playbackIsCurrent).getOrDefault(false)) { close(); return@launch }
                }
            }
        }
        override fun close() {
            if (!closed.compareAndSet(false, true)) return
            liveOperations -= this
            lifetime.cancel()
            // Known before the cancel is sent, so an account boundary that closed this operation waits for it.
            val taken = CompletableDeferred<Unit>()
            cancelsInFlight += taken
            taken.invokeOnCompletion { cancelsInFlight -= taken }
            cancel(attempt = 0, taken)
        }
        private fun cancel(attempt: Int, taken: CompletableDeferred<Unit>) {
            val call = client.newCall(Request.Builder().url("$base/nzb/operations/$id/cancel")
                .post(ByteArray(0).toRequestBody(null)).build())
            call.timeout().timeout(5, TimeUnit.SECONDS)
            // Idempotent UUID tombstone allows bounded retries, including response-loss after successful cancel.
            // No global server stop and no provider credentials in this request or its diagnostics.
            val sent = runCatching {
                call.enqueue(object : Callback {
                    override fun onFailure(call: Call, e: IOException) = retry(attempt, taken)
                    override fun onResponse(call: Call, response: Response) {
                        val accepted = response.use { it.code == 204 }
                        if (accepted) taken.complete(Unit) else retry(attempt, taken)
                    }
                })
            }
            if (sent.isFailure) taken.complete(Unit)
        }
        /** The third try that fails gives up: the engine's forget still keeps nothing this operation finds. */
        private fun retry(attempt: Int, taken: CompletableDeferred<Unit>) {
            if (attempt < 2) cancel(attempt + 1, taken) else taken.complete(Unit)
        }
        override fun toString(): String = "NativeNzbOperation(<local lease>)"
    }

    /** Best-effort: a failure only leaves the engine on its previous (or default) allowance. */
    private suspend fun postDiskAllowance(base: String, bytes: Long) {
        runCatching {
            request(
                Request.Builder().url("$base/settings")
                    .post(JSONObject().put("nzbDiskCacheBytes", bytes).toString().toRequestBody("application/json".toMediaType()))
                    .build(),
                2_000,
            )
        }.onSuccess { DiagnosticsLog.log("usenet", "disk_allowance mib=${bytes / (1024 * 1024)}") }
    }

    private suspend fun request(request: Request, timeoutMs: Long): Pair<Int, String> {
        val call = client.newCall(request)
        call.timeout().timeout(timeoutMs, TimeUnit.MILLISECONDS)
        return suspendCancellableCoroutine { continuation ->
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (continuation.isActive) continuation.resumeWithException(Unavailable())
                }
                override fun onResponse(call: Call, response: Response) {
                    try {
                        val result = response.use {
                            val body = it.body ?: throw Unavailable()
                            val source = body.source()
                            source.request(65_537)
                            if (source.buffer.size > 65_536) throw Unavailable()
                            it.code to source.buffer.readUtf8()
                        }
                        if (continuation.isActive) continuation.resume(result)
                    } catch (_: Exception) {
                        if (continuation.isActive) continuation.resumeWithException(Unavailable())
                    }
                }
            })
        }
    }

    companion object {
        private val engineCode = Regex("[a-z0-9_]{1,48}")

        /** Every operation of this process not closed yet, whichever transport made it. */
        private val liveOperations: MutableSet<AutoCloseable> = ConcurrentHashMap.newKeySet()
        /** Every cancel still on its way to the engine: done once the engine took it or the third try failed. */
        private val cancelsInFlight: MutableSet<CompletableDeferred<Unit>> = ConcurrentHashMap.newKeySet()
        // A ConcurrentHashMap key may disappear between size and iterator.next() in toList's singleton
        // shortcut. ArrayList uses the concurrent collection's toArray snapshot instead.
        internal fun <T> operationSnapshot(active: Set<T>): List<T> = ArrayList(active)

        /** Three tries of five seconds each, and a little more. */
        private const val CANCEL_SETTLE_MS = 16_000L

        /**
         * The account boundary: closes every operation of this process, a stream being played and a create still
         * being prepared alike, so nothing the previous owner started keeps running.
         */
        fun retireAllOperations() {
            for (operation in operationSnapshot(liveOperations)) runCatching { operation.close() }
        }

        /**
         * Returns once the engine took every cancel sent so far, or each gave up. The account boundary waits for
         * this before it asks the engine to forget.
         */
        suspend fun settleOperationCancels() {
            withTimeoutOrNull(CANCEL_SETTLE_MS) { for (taken in operationSnapshot(cancelsInFlight)) taken.await() }
        }

        /**
         * The engine's failure code from a create answer: its enumerated `error`, with the indexer's Newznab code
         * appended to an indexer refusal when the engine names one. Anything else is "unknown", so no body,
         * URL or credential can become a reason.
         */
        internal fun engineReason(body: JSONObject?): String {
            val error = body?.optString("error").orEmpty()
            if (!engineCode.matches(error)) return "unknown"
            val indexerCode = (body?.opt("indexerCode") as? Int)?.takeIf { it in 100..999 }
            return if (error == "nzb_indexer_error" && indexerCode != null) "${error}_code_$indexerCode" else error
        }

        fun localBase(raw: String): String {
            val uri = try { URI(raw) } catch (_: Exception) { throw Unavailable() }
            if (uri.scheme != "http" || uri.host != "127.0.0.1" || uri.port !in 1..65535 ||
                uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null ||
                uri.rawPath !in listOf("", "/") || uri.rawAuthority != "127.0.0.1:${uri.port}") throw Unavailable()
            return "http://127.0.0.1:${uri.port}"
        }

        /** The engine's code for a release missing on every provider asked: the only failure it records as dead. */
        const val MISSING_ON_EVERY_PROVIDER = "missing_on_every_provider"
        const val OUTCOMES_VERSION = 2
        const val OUTCOMES_LOOKUP_PATH = "/nzb/outcomes"
        const val OUTCOMES_FORGET_PATH = "/nzb/outcomes/forget"
        /** The engine refuses a lookup with more entries in any list, or a longer link (400 invalid_request). */
        const val OUTCOME_LOOKUP_LIMIT = 512
        const val OUTCOME_LINK_BYTES = 8192

        /** True only for the release-outcome contract this app reads (`"outcomes"`, version 2). */
        fun advertisesReleaseOutcomes(raw: String): Boolean =
            runCatching { JSONObject(raw).optJSONObject("outcomes")?.opt("version") == OUTCOMES_VERSION }.getOrDefault(false)

        /** Only an admitted, identified engine response can support a fallback. Even a typed
         * timeout can happen before a provider is reached. Never infer authority from text. */
        internal fun engineFailure(status: Int, body: JSONObject?, admitted: Boolean): Unavailable {
            val reason = engineReason(body)
            val classified = when (reason) {
                MISSING_ON_EVERY_PROVIDER, "article_missing", "article_integrity_failed" -> status == 502
                "unsupported_archive_or_encoding" -> status == 422
                else -> false
            }
            val hash = if (admitted && classified && body != null && !body.has("key"))
                UsenetReleaseMemory.validPostHash(body.opt("postHash") as? String) else null
            return Unavailable(reason, coveredPost = hash)
        }

        /** The release fields of one create answer; anything malformed reads as absent. */
        fun releaseReport(status: Int, raw: String): ReleaseReport {
            val body = runCatching { JSONObject(raw) }.getOrNull()
            val hash = UsenetReleaseMemory.validPostHash(body?.opt("postHash") as? String)
            return ReleaseReport(
                postHash = hash,
                missingOnEveryProvider = hash != null && status == 502 && body?.opt("error") == MISSING_ON_EVERY_PROVIDER &&
                    !body.has("key"),
                opened = hash != null && status == 200 && body?.has("error") == false &&
                    (body.opt("key") as? String)?.matches(Regex("[a-f0-9]{32}")) == true,
            )
        }

        /**
         * Builds a lookup the engine accepts: at most [OUTCOME_LOOKUP_LIMIT] links (each at most
         * [OUTCOME_LINK_BYTES] bytes) and well-formed post hashes, each once, in order. Each saved server is reduced
         * to the provider endpoint the engine compares ([outcomeServer]), so no account name or password ever
         * leaves in a lookup.
         */
        fun outcomeLookup(urls: List<String>, postHashes: List<String>, servers: List<String>): OutcomeLookup = OutcomeLookup(
            nzbUrls = urls.filter { it.isNotEmpty() && it.toByteArray(Charsets.UTF_8).size <= OUTCOME_LINK_BYTES }
                .distinct().take(OUTCOME_LOOKUP_LIMIT),
            postHashes = postHashes.mapNotNull(UsenetReleaseMemory::validPostHash).distinct().take(OUTCOME_LOOKUP_LIMIT),
            servers = runCatching { NativeNzbInputs.eligibleServers(servers).mapNotNull(::outcomeServer) }
                .getOrNull()?.takeIf { it.size == servers.size }?.distinct().orEmpty(),
        )

        /**
         * `nntps://user:password@News.Example:563/8` -> `nntps://news.example:563/1`: scheme, host and port, with the
         * connection count path the engine's server parser requires. Null for anything else.
         */
        fun outcomeServer(raw: String): String? {
            val uri = runCatching { URI(raw) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme != "nntps" && (scheme != "nntp" || uri.rawUserInfo != null)) return null
            val host = uri.host?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
            if (uri.rawQuery != null || uri.rawFragment != null) return null
            val port = if (uri.port == -1) (if (scheme == "nntps") 563 else 119) else uri.port
            if (port !in 1..65535) return null
            return "$scheme://$host:$port/1"
        }

        /** The JSON body of a lookup; `servers` is left out when empty, so the engine judges by its last providers. */
        fun outcomeLookupBody(lookup: OutcomeLookup): String {
            val body = JSONObject().put("nzbUrls", JSONArray(lookup.nzbUrls)).put("postHashes", JSONArray(lookup.postHashes))
            if (lookup.servers.isNotEmpty()) body.put("servers", JSONArray(lookup.servers))
            return body.toString()
        }

        /**
         * One answer entry. A posts entry is never dead: a lookup by post hash alone can only hint. Anything
         * malformed reads as nothing known; an unknown outcome reads as known without a verdict.
         */
        fun releaseOutcome(entry: Any?, fromPosts: Boolean): ReleaseOutcome? {
            val value = entry as? JSONObject ?: return null
            val hash = UsenetReleaseMemory.validPostHash(value.opt("postHash") as? String) ?: return null
            fun seconds(raw: Any?): Long? = (raw as? Number)?.takeIf { raw !is Double || raw.isFinite() }?.toLong()
            value.optJSONObject("deadHint")?.let { hint ->
                val at = seconds(hint.opt("at")) ?: return ReleaseOutcome.Known(hash)
                val expires = seconds(hint.opt("expires")) ?: return ReleaseOutcome.Known(hash)
                return ReleaseOutcome.DeadHint(hash, at, expires)
            }
            val outcome = value.opt("outcome") as? String ?: return ReleaseOutcome.Known(hash)
            val at = seconds(value.opt("at")) ?: return ReleaseOutcome.Known(hash)
            val expires = seconds(value.opt("expires")) ?: return ReleaseOutcome.Known(hash)
            return when (outcome) {
                "dead" -> if (fromPosts) ReleaseOutcome.DeadHint(hash, at, expires) else ReleaseOutcome.Dead(hash, at, expires)
                "played" -> ReleaseOutcome.Played(hash, at, expires)
                else -> ReleaseOutcome.Known(hash)
            }
        }

        /** The engine's answer to [lookup], or null for a refusal or an answer that does not match the request. */
        fun releaseOutcomes(status: Int, raw: String, lookup: OutcomeLookup): ReleaseOutcomes? {
            if (status != 200) return null
            val body = runCatching { JSONObject(raw) }.getOrNull() ?: return null
            val links = body.optJSONArray("links") ?: return null
            val posts = body.optJSONArray("posts") ?: return null
            if (links.length() != lookup.nzbUrls.size || posts.length() != lookup.postHashes.size) return null
            return ReleaseOutcomes(
                links = (0 until links.length()).map { releaseOutcome(links.opt(it), fromPosts = false) },
                posts = (0 until posts.length()).map { releaseOutcome(posts.opt(it), fromPosts = true) },
            )
        }

        /** Optional, versioned evidence. Keep JSON types and duplicate keys visible to validation. */
        private fun advertisesSegmentHealth(raw: String): Boolean = runCatching {
            OHJson.integer(OHJson.Obj(raw.toByteArray()).raw("segmentHealth")) == 1L
        }.getOrDefault(false)

        internal fun selectedMissingParts(raw: String): Int? = runCatching {
            val response = OHJson.Obj(raw.toByteArray())
            if ("error" in response.keys) return@runCatching null
            val health = response.obj("segmentHealth")
            if (health.keys != setOf("missingParts")) return@runCatching null
            OHJson.integer(health.raw("missingParts")).takeIf { it in 1L..Int.MAX_VALUE }?.toInt()
        }.getOrNull()

        fun advertisesDiskPreload(raw: String): Boolean =
            runCatching { JSONObject(raw).optBoolean("diskPreload", false) }.getOrDefault(false)

        fun acceptsCapabilities(raw: String): Boolean = runCatching {
            val value = JSONObject(raw)
            val selection = value.optJSONObject("selection") ?: return@runCatching false
            value.opt("version") == 1 && value.opt("operationCancellation") == true &&
                value.opt("operationIdFormat") == "uuid" &&
                selection.opt("fileIdx") == true && selection.opt("fileMustInclude") == true && selection.opt("episode") == true &&
                selection.opt("fileIdxOrder") == "nzb-media-or-archive-entry-order" &&
                selection.opt("regexSyntax") == "bare-or-js-ims" &&
                value.opt("raw") == true && value.opt("multipartYenc") == true &&
                value.opt("checksumsRequired") == true && value.getJSONArray("archives").let { array ->
                val formats = (0 until array.length()).map { array.get(it) }.toSet()
                formats.containsAll(listOf("rar4-store", "rar5-store", "7z-copy"))
            }
        }.getOrDefault(false)

        private suspend fun checkCurrent(isCurrent: () -> Boolean) {
            currentCoroutineContext().ensureActive()
            if (!isCurrent()) throw CancellationException("Usenet playback owner changed")
        }
    }
}
