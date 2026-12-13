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
         * True exactly once per TorBox account and NZB: with own providers saved, a failure TorBox can fix
         * (timeout, incomplete or damaged NZB, unsupported archive) may start that one download.
         */
        claimFallbackCreate: (url: String) -> Boolean = { false },
        /** Gives back a claim the TorBox leg did not spend (its create failed, was refused, or never ran). */
        releaseFallbackCreate: (url: String) -> Unit = {},
        /** Why the encrypted store could not supply every enabled login, if any. */
        savedLoginBlock: UsenetLoginBlock? = null,
        protectedLocal: Boolean = false,
    ): NativeNzbPlayback? {
        var retained: NativeNzbPlayback? = null
        var transferred = false
        try {
            val result = withTimeout(timeoutMs) {
                val urls = NativeNzbInputs.mirrors(null, mirrors)
                require(urls.isNotEmpty()) { "NZB mirrors are missing" }
                val addon = NativeNzbInputs.eligibleServers(addonServers)
                val saved = NativeNzbInputs.eligibleServers(savedServers)
                val loginBlock = savedLoginBlock ?: UsenetLoginBlock.TLS_REQUIRED.takeIf {
                    addon.size != addonServers.size || saved.size != savedServers.size
                }
                val complete = loginBlock == null
                coroutineScope {
                    val work = async {
                        suspend fun current() {
                            currentCoroutineContext().ensureActive()
                            if (!isCurrent()) throw CancellationException("Usenet playback owner changed")
                        }
                        current()
                        // A cache hint is not proof of an existing job. When a login was blocked, a
                        // reuse miss must leave the ordered eligible servers available to play.
                        val cached = urls.firstOrNull { confirmedCached?.contains(it) == true }
                        if (cached != null && torBoxConfigured) {
                            val result = torBox(cached, complete)
                            current()
                            DiagnosticsLog.log("usenet", "route=torbox_cached outcome=${if (result != null) "ready" else "none"}")
                            if (result != null) return@async NativeNzbPlayback(result, AutoCloseable {}, isLocal = false)
                            if (complete) return@async null
                        }
                        var failedLocal = false
                        var localReason = loginBlock?.reason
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
                                val reason = (error as? NativeNzbTransport.Unavailable)?.reason
                                val kind = UsenetLocalFailure.of(reason)
                                if (complete || (kind != UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER &&
                                    kind != UsenetLocalFailure.OTHER && !UsenetLocalFailure.isIndexerRefusal(localReason))) {
                                    localReason = reason ?: localReason
                                }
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
                            var allowCreate = complete && saved.isEmpty() && !(protectedLocal && failedLocal)
                            var claimed = false
                            // Never for an indexer refusal: TorBox would fetch the same refused link.
                            if (complete && saved.isNotEmpty() && !allowCreate && failedLocal && UsenetLocalFailure.cloudCanRecover(localReason) &&
                                (!protectedLocal || (providerPlayIsCurrent() && isCurrent())) && claimFallbackCreate(url)) {
                                allowCreate = true
                                claimed = true
                                DiagnosticsLog.log("usenet", "route=torbox one download allowed after local reason=$localReason")
                            }
                            // Only a create TorBox acknowledged spends the claim; anything else gives it back.
                            val result = try {
                                current()
                                if (protectedLocal && allowCreate && failedLocal) {
                                    // Narrow a real gesture across both the existing-job read and any create.
                                    if (providerPlayIsCurrent()) withProviderPlay(isCurrent) { torBox(url, true) }
                                    else torBox(url, false)
                                } else torBox(url, allowCreate)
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
                            return@async result?.let { NativeNzbPlayback(it, AutoCloseable {}, isLocal = false) }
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
