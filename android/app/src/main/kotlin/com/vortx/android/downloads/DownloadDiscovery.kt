package com.vortx.android.downloads

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.NativeNzbInputs
import com.vortx.android.usenet.NativeNzbRouting
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Process-wide source lookups only. Transfers, playback and prefetch have their own lifetimes. */
internal object DownloadDiscovery {
    private const val LIMIT = 2
    private val slots = Semaphore(LIMIT)
    private class Provider {
        val queue = Mutex()
        var users = 0
    }
    private val providers = mutableMapOf<String?, Provider>()

    /** A selected row must still be visible under the same installation after either wait.
     * Torrent and NZB rows may resolve through the same service across unrelated add-ons. */
    suspend fun resolve(
        source: StreamSource,
        groups: () -> List<StreamGroup>,
        isCurrent: () -> Boolean,
        lookup: suspend () -> Result<Playable>,
    ): Result<Playable>? {
        if (!isCurrent()) return null
        if (ServerDownloads.requiresConsent(source))
            return Result.failure(IllegalStateException(ServerDownloads.UNAVAILABLE))
        fun installation() = groups().asSequence().filter { source in it.streams }
            .map { it.sourceInstanceId }.distinct().singleOrNull()
        val instance = installation() ?: return null
        val provider = if (source.isTorrent || source.isUsenet) "debrid"
            else instance.toHttpUrlOrNull()?.host?.trimEnd('.')?.let { "addon:$it" }
        return run(provider, isCurrent = { isCurrent() && installation() == instance }) {
            val resolved = lookup()
            val playable = resolved.getOrNull() ?: return@run resolved
            // WorkManager persists only the URL. It cannot keep a playback producer alive, even
            // when a duplicate, a completed copy or cancellation means the worker never starts.
            val lease = playable.playbackLease
            if (lease != null) runCatching { lease.close() }
            val cloud = source.isUsenet && playable.url.toHttpUrlOrNull()?.let {
                it.isHttps && it.username.isEmpty() && it.password.isEmpty() && NativeNzbInputs.permittedHost(it.host)
            } == true
            if (ServerDownloads.reserved(playable.url, playable.headers) || (source.isUsenet && !cloud) ||
                (lease != null && !(cloud && NativeNzbRouting.isCloudPlaceholder(lease, playable.url)))) {
                Result.failure(IllegalStateException(
                    "This source needs a playback session. Choose a direct file or a cloud link to download."))
            } else if (lease == null) resolved else Result.success(playable.copy(playbackLease = null))
        }
    }

    /** FIFO per provider before taking global capacity. A search spanning unknown providers
     * needs both slots. Its own queue ensures two such searches cannot each hold half. */
    suspend fun <T> run(
        provider: String? = null,
        isCurrent: () -> Boolean,
        discard: (T) -> Unit = {},
        lookup: suspend () -> T,
    ): T? {
        val caller = currentCoroutineContext()
        caller.ensureActive()
        if (!isCurrent()) return null
        val entry = synchronized(providers) { providers.getOrPut(provider) { Provider() }.also { it.users++ } }
        try {
            return entry.queue.withLock {
                var held = 0
                try {
                    repeat(if (provider == null) LIMIT else 1) {
                        caller.ensureActive()
                        if (!isCurrent()) return@withLock null
                        slots.acquire()
                        held++
                    }
                    caller.ensureActive()
                    if (!isCurrent()) return@withLock null
                    val result = lookup()
                    var delivered = false
                    try {
                        caller.ensureActive()
                        if (!isCurrent()) return@withLock null
                        delivered = true
                        result
                    } finally {
                        if (!delivered) runCatching { discard(result) }
                    }
                } finally {
                    repeat(held) { slots.release() }
                }
            }
        } finally {
            synchronized(providers) {
                entry.users--
                if (entry.users == 0) providers.remove(provider)
            }
        }
    }
}
