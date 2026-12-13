package com.vortx.android.usenet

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

    suspend fun resolve(
        mirrors: List<String>, addonServers: List<String>, savedServers: List<String>,
        confirmedCached: Set<String>?, torBoxConfigured: Boolean,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS, isCurrent: () -> Boolean,
        local: suspend (List<String>, List<String>) -> NativeNzbPlayback,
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
    ): NativeNzbPlayback? {
        var retained: NativeNzbPlayback? = null
        var transferred = false
        try {
            val result = withTimeout(timeoutMs) {
                val urls = NativeNzbInputs.mirrors(null, mirrors)
                require(urls.isNotEmpty()) { "NZB mirrors are missing" }
                val addon = NativeNzbInputs.servers(addonServers)
                val saved = NativeNzbInputs.servers(savedServers)
                coroutineScope {
                    val work = async {
                        suspend fun current() {
                            currentCoroutineContext().ensureActive()
                            if (!isCurrent()) throw CancellationException("Usenet playback owner changed")
                        }
                        current()
                        // A positively cached TorBox mirror is an intentional cloud selection; do not start NNTP.
                        val cached = urls.firstOrNull { confirmedCached?.contains(it) == true }
                        if (cached != null && torBoxConfigured) {
                            val result = torBox(cached, true)
                            current()
                            DiagnosticsLog.log("usenet", "route=torbox_cached outcome=${if (result != null) "ready" else "none"}")
                            return@async result?.let { NativeNzbPlayback(it, AutoCloseable {}, isLocal = false) }
                        }
                        var failedLocal = false
                        var localReason: String? = null
                        for ((route, servers) in listOf("addon" to addon, "saved" to saved).filter { it.second.isNotEmpty() }) {
                            current()
                            val value = try { local(urls, servers) }
                            catch (cancel: CancellationException) { throw cancel }
                            catch (error: Exception) {
                                failedLocal = true
                                localReason = (error as? NativeNzbTransport.Unavailable)?.reason ?: localReason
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
                        if (torBoxConfigured && (confirmedCached == null || cached != null)) {
                            // With their own providers saved, a play starts no TorBox download beyond the one per
                            // NZB below; an existing or finished TorBox job for this NZB is still used.
                            val url = cached ?: urls.first()
                            var allowCreate = saved.isEmpty()
                            var claimed = false
                            // Never for an indexer refusal: TorBox would fetch the same refused link.
                            if (!allowCreate && failedLocal && UsenetLocalFailure.cloudCanRecover(localReason) &&
                                claimFallbackCreate(url)) {
                                allowCreate = true
                                claimed = true
                                DiagnosticsLog.log("usenet", "route=torbox one download allowed after local reason=$localReason")
                            }
                            // Only a create TorBox acknowledged spends the claim; anything else gives it back.
                            val result = try { torBox(url, allowCreate) } finally { if (claimed) releaseFallbackCreate(url) }
                            current()
                            DiagnosticsLog.log("usenet", "route=torbox allow_create=$allowCreate local_failed=$failedLocal " +
                                "outcome=${if (result != null) "ready" else "none"}")
                            // No TorBox job and none started: report the own providers' actual failure. An indexer
                            // refusal never mentions TorBox (it would fetch the same refused link).
                            if (result == null && failedLocal) {
                                throw NativeNzbTransport.Unavailable(localReason,
                                    torBoxNotTried = !allowCreate && !UsenetLocalFailure.isIndexerRefusal(localReason))
                            }
                            return@async result?.let { NativeNzbPlayback(it, AutoCloseable {}, isLocal = false) }
                        }
                        DiagnosticsLog.log("usenet", "route=none addon_servers=${addon.size} saved_servers=${saved.size} " +
                            "torbox=$torBoxConfigured local_failed=$failedLocal")
                        if (failedLocal) throw NativeNzbTransport.Unavailable(localReason)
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
