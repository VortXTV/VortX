package com.vortx.android.usenet

import com.vortx.android.debrid.providerPlayIsCurrent
import com.vortx.android.debrid.withProviderPlay
import com.vortx.android.diagnostics.DiagnosticsLog
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout

/** One request per ordered provider array: article fallback belongs to Rust, not host-level singletons. */
internal object NativeNzbRouting {
    /** The whole route's budget: own providers first, then TorBox's bounded check. */
    const val DEFAULT_TIMEOUT_MS = 110_000L

    class ControlUnavailable : IllegalStateException("Local server unavailable")

    /** One clock per provider array, including runtime admission and the optional pattern retry. */
    class LocalBudget(timeoutMs: Long = 35_000L, private val nowNanos: () -> Long = System::nanoTime) {
        private val started = nowNanos()
        private val allowance = timeoutMs.coerceIn(0L, 35_000L) * 1_000_000L

        fun remainingMs(): Long {
            val elapsed = nowNanos() - started
            return if (elapsed in 0L until allowance) (allowance - elapsed) / 1_000_000L else 0L
        }

        suspend fun select(
            strict: NativeNzbTransport.Selection, protectedLocal: Boolean,
            report: (NativeNzbTransport.ReleaseReport) -> Unit,
            request: suspend (NativeNzbTransport.Selection, Long, (NativeNzbTransport.ReleaseReport) -> Unit) -> NativeNzbPlayback,
        ): NativeNzbPlayback {
            suspend fun remaining(): Long {
                currentCoroutineContext().ensureActive()
                val left = remainingMs()
                if (left > 0) return left
                if (protectedLocal) throw ControlUnavailable()
                throw NativeNzbTransport.Unavailable("provider_timeout")
            }

            suspend fun attempt(selection: NativeNzbTransport.Selection): NativeNzbPlayback {
                // Only the final, in-time reply can contribute release evidence.
                var heard: NativeNzbTransport.ReleaseReport? = null
                val ready = try {
                    request(selection, remaining()) { heard = it }
                } catch (failure: NativeNzbTransport.Unavailable) {
                    remaining()
                    heard?.takeIf { it.missingOnEveryProvider && it.postHash != null &&
                        it.postHash == failure.coveredPost && failure.reason == NativeNzbTransport.MISSING_ON_EVERY_PROVIDER
                    }?.let(report)
                    throw failure
                }
                try {
                    remaining()
                    heard?.let(report)
                    return ready
                } catch (failure: Throwable) {
                    ready.lease.close()
                    throw failure
                }
            }

            return try {
                attempt(strict)
            } catch (_: NativeNzbTransport.SelectionUnmatched) {
                // Only the add-on's own pattern can relax our episode or file selection.
                attempt(strict.addonPatternOnly ?: throw NativeNzbTransport.Unavailable())
            }
        }
    }

    // The common playback result requires a handle even when a cloud link has no local producer.
    // Only these links can shed their placeholder when handed to an offline worker.
    private class CloudLink(val url: String) : AutoCloseable {
        override fun close() = Unit
    }

    fun isCloudPlaceholder(lease: AutoCloseable, url: String) = lease is CloudLink && lease.url == url
    /** Narrow an existing gesture through the existing-job read and the final create reservation.
     * Background callers never receive a new gesture, even on the cloud-only route. */
    suspend fun <T> cloud(allowCreate: Boolean, current: () -> Boolean, request: suspend (Boolean) -> T): T =
        if (allowCreate && providerPlayIsCurrent() && current()) withProviderPlay(current) { request(true) }
        else request(false)

    suspend fun resolve(
        mirrors: List<String>, addonServers: List<String>, savedServers: List<String>,
        confirmedCached: Set<String>?, torBoxConfigured: Boolean,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS, isCurrent: () -> Boolean,
        local: suspend ProtectedNzbCommands.Route.(List<String>, List<String>) -> NativeNzbPlayback,
        /**
         * The cloud leg; `allowCreate` false means reuse an existing TorBox job only, never start a download.
         * Null when TorBox holds no job for a play that may not start one.
         */
        torBox: suspend (url: String, allowCreate: Boolean) -> String?,
        /**
         * True once per TorBox account and NZB, after every route reports a covered, recoverable failure.
         */
        claimFallbackCreate: (url: String) -> Boolean = { false },
        /** Gives back a claim the TorBox leg did not spend (its create failed, was refused, or never ran). */
        releaseFallbackCreate: (url: String) -> Unit = {},
        /** Why the encrypted store could not supply every enabled login, if any. */
        savedLoginBlock: UsenetLoginBlock? = null,
        protectedLocal: Boolean = false,
        allLocalRoutes: Boolean = true,
    ): NativeNzbPlayback? {
        var retained: NativeNzbPlayback? = null
        var transferred = false
        try {
            val result = withTimeout(timeoutMs) {
                val urls = NativeNzbInputs.mirrors(null, mirrors)
                require(urls.isNotEmpty()) { "NZB mirrors are missing" }
                val addon = NativeNzbInputs.eligibleServers(addonServers)
                val saved = NativeNzbInputs.eligibleServers(savedServers)
                val complete = allLocalRoutes && savedLoginBlock == null && addon.size == addonServers.size && saved.size == savedServers.size
                val cloudOnly = complete && addonServers.isEmpty() && savedServers.isEmpty()
                coroutineScope {
                    val work = async {
                        suspend fun current() {
                            currentCoroutineContext().ensureActive()
                            if (!isCurrent()) throw CancellationException("Usenet playback owner changed")
                        }
                        current()
                        // A cache hint is not proof of an existing job. A reuse miss must leave
                        // the viewer's ordered providers available to play.
                        val cached = urls.firstOrNull { confirmedCached?.contains(it) == true }
                        if (cached != null && torBoxConfigured) {
                            val result = cloud(cloudOnly, isCurrent) { torBox(cached, it) }
                            current()
                            DiagnosticsLog.log("usenet", "route=torbox_cached outcome=${if (result != null) "ready" else "none"}")
                            if (result != null) return@async NativeNzbPlayback(result, CloudLink(result), isLocal = false)
                            if (cloudOnly) return@async null
                        }
                        var failedLocal = false
                        var localReason = savedLoginBlock?.reason ?: if (complete) null
                            else if (NativeNzbInputs.hasPlainLogin(addonServers) || NativeNzbInputs.hasPlainLogin(savedServers))
                                UsenetLoginBlock.TLS_REQUIRED.reason else "provider_unavailable"
                        var allCovered = complete
                        var allMissing = true
                        var post: String? = null
                        for ((origin, servers) in listOf(ProtectedNzbCommands.Route.ADDON to addon,
                            ProtectedNzbCommands.Route.SAVED to saved).filter { it.second.isNotEmpty() }) {
                            current()
                            val route = origin.wire
                            val value = try { local(origin, urls, servers) }
                            catch (cancel: CancellationException) { throw cancel }
                            catch (_: ControlUnavailable) { throw NativeNzbTransport.Unavailable() }
                            catch (error: Exception) {
                                if (protectedLocal && error !is NativeNzbTransport.Unavailable &&
                                    error !is NativeNzbTransport.SelectionUnmatched) throw NativeNzbTransport.Unavailable()
                                failedLocal = true
                                // A failed subset cannot prove absence everywhere. Keep the repair action or
                                // a more specific failure (for example, an indexer refusal) in that case.
                                val failure = error as? NativeNzbTransport.Unavailable
                                val reason = failure?.reason
                                val hash = failure?.coveredPost
                                allCovered = allCovered && hash != null && (post == null || post == hash)
                                post = hash
                                allMissing = allMissing && reason == NativeNzbTransport.MISSING_ON_EVERY_PROVIDER
                                val kind = UsenetLocalFailure.of(reason)
                                if (!UsenetLocalFailure.isIndexerRefusal(localReason)) {
                                    if (kind == UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER) {
                                        if (allCovered && allMissing) localReason = reason
                                    } else if (kind != UsenetLocalFailure.OTHER || localReason == null) localReason = reason
                                }
                                if ((!allCovered || !allMissing) && localReason == NativeNzbTransport.MISSING_ON_EVERY_PROVIDER)
                                    localReason = "provider_unavailable"
                                DiagnosticsLog.log("usenet", "route=$route servers=${servers.size} outcome=failed reason=${
                                    if (error is NativeNzbTransport.SelectionUnmatched) "selection_unmatched" else "unavailable"}")
                                continue
                            }
                            retained = value
                            current()
                            DiagnosticsLog.log("usenet", "route=$route servers=${servers.size} outcome=playing")
                            return@async value
                        }
                        current()
                        if (torBoxConfigured && confirmedCached == null) {
                            // With their own providers saved, a play starts no TorBox download beyond the one per
                            // NZB below; an existing or finished TorBox job for this NZB is still used.
                            val url = urls.first()
                            var allowCreate = cloudOnly
                            var claimed = false
                            // Never for an indexer refusal: TorBox would fetch the same refused link.
                            if (allCovered && saved.isNotEmpty() && failedLocal && UsenetLocalFailure.cloudCanRecover(localReason) &&
                                providerPlayIsCurrent() && isCurrent() && claimFallbackCreate(url)) {
                                allowCreate = true
                                claimed = true
                                DiagnosticsLog.log("usenet", "route=torbox one download allowed after local reason=$localReason")
                            }
                            // Only a create TorBox acknowledged spends the claim; anything else gives it back.
                            val result = try {
                                current()
                                cloud(allowCreate, isCurrent) { torBox(url, it) }
                            } finally { if (claimed) releaseFallbackCreate(url) }
                            current()
                            DiagnosticsLog.log("usenet", "route=torbox allow_create=$allowCreate local_failed=$failedLocal " +
                                "outcome=${if (result != null) "ready" else "none"}")
                            // No TorBox job and none started: report the own providers' actual failure. An indexer
                            // refusal never mentions TorBox (it would fetch the same refused link).
                            if (result == null && (failedLocal || !complete)) {
                                throw NativeNzbTransport.Unavailable(localReason,
                                    torBoxNotTried = complete && !allowCreate && !UsenetLocalFailure.isIndexerRefusal(localReason))
                            }
                            return@async result?.let { NativeNzbPlayback(it, CloudLink(it), isLocal = false) }
                        }
                        DiagnosticsLog.log("usenet", "route=none addon_servers=${addon.size} saved_servers=${saved.size} " +
                            "torbox=$torBoxConfigured local_failed=$failedLocal")
                        if (failedLocal || !complete) throw NativeNzbTransport.Unavailable(localReason)
                        null
                    }
                    val monitor = launch {
                        while (isActive) {
                            delay(50)
                            if (!isCurrent()) {
                                work.cancel(CancellationException("Usenet playback owner changed"))
                                return@launch
                            }
                        }
                    }
                    try { work.await() } finally { monitor.cancel() }
                }
            }
            currentCoroutineContext().ensureActive()
            if (!isCurrent()) throw CancellationException("Usenet playback owner changed")
            transferred = true
            return result
        } finally {
            if (!transferred) retained?.lease?.close()
        }
    }
}
