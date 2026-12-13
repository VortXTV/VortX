package com.vortx.android.usenet

import kotlinx.coroutines.CancellationException

/** Pure sequential fallback policy: priority order, cancellation propagation, and no disabled attempts. */
internal object UsenetProviderFallbackPolicy {
    class NoEnabledProviders : IllegalStateException("No enabled Usenet servers are configured")
    class AllProvidersFailed(val attemptedIds: List<String>, cause: Throwable?) :
        IllegalStateException("All eligible Usenet servers failed readiness", cause)

    suspend fun <T> firstReady(
        servers: List<UsenetProviderServer>,
        stillCurrent: () -> Boolean,
        discard: (T) -> Unit = {},
        attempt: suspend (UsenetProviderServer) -> T,
    ): T {
        if (servers.any { it.restricted }) throw NoEnabledProviders()
        val enabled = servers.filter { it.enabled && NativeNzbInputs.savedEndpoint(it) != null }
        if (enabled.isEmpty()) throw NoEnabledProviders()
        var lastError: Throwable? = null
        val attempted = mutableListOf<String>()
        for (server in enabled) {
            if (!stillCurrent()) throw CancellationException("Usenet owner or configuration changed")
            attempted += server.id
            try {
                val value = attempt(server)
                if (!stillCurrent()) {
                    // The attempt may have registered a progressive loopback session before the final owner
                    // fence. Dispose it before propagating cancellation; otherwise no later player owns it.
                    try {
                        discard(value)
                    } finally {
                        throw CancellationException("Usenet owner or configuration changed")
                    }
                }
                return value
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: Throwable) {
                lastError = failure
            }
        }
        throw AllProvidersFailed(attempted, lastError)
    }
}
