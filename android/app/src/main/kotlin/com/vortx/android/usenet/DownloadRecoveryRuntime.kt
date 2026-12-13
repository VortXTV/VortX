package com.vortx.android.usenet

import com.vortx.android.player.PlaybackOwnerEpoch
import java.net.URI
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** One confirmation, one private in-memory operation. Never publish a player session or
 * touch the playback server, release history or cache. A refused slot cannot queue or retry. */
internal class DownloadRecoveryRuntime(
    private val factory: () -> ProtectedNzbCommands = { ProtectedNzbCommands() },
) {
    private val busy = AtomicBoolean()
    @Volatile private var shutdownUnconfirmed = false

    suspend fun repair(
        authority: ProtectedNzbRuntime.Authority, url: String, selection: NativeNzbTransport.Selection,
        read: () -> RecoveryInput, current: () -> Boolean,
        publish: (ByteArray, String, String, () -> Boolean) -> Boolean,
    ): Boolean {
        if (shutdownUnconfirmed || !busy.compareAndSet(false, true)) return false
        try {
            val job = currentCoroutineContext()
            val revoked = AtomicBoolean()
            fun live(): Boolean {
                if (revoked.get()) return false
                val allowed = job.isActive && PlaybackOwnerEpoch.isCurrent(authority.epoch) &&
                    runCatching { current() && authority.valid() && authority.confirmed() }.getOrDefault(false)
                if (!allowed) revoked.set(true)
                return allowed && !revoked.get()
            }
            if (shutdownUnconfirmed || !live() || selection.fileIdx == null &&
                selection.fileMustInclude.isNullOrBlank() && selection.episode == null) return false
            val link = URI(NativeNzbInputs.mirrors(url, emptyList()).single())
            if (link.scheme != "https" || !NativeNzbInputs.permittedHost(link.host)) return false
            return read().use { input ->
                if (!live() || !input.valid() || input.allowance(authority.disk()) == null) return false
                val servers = authority.saved()
                if (servers.isEmpty() || servers.any { !it.startsWith("nntps://") } ||
                    NativeNzbInputs.eligibleServers(servers) != servers || !live()) return false
                val payload = selection.appendTo(JSONObject().put("servers", JSONArray(servers))
                    .put("nzbUrl", url).put("segmentHealth", true)).toString().toByteArray()
                val bytes = try {
                    runOnce(payload, input, authority, ::live)
                } finally {
                    payload.fill(0)
                } ?: return false
                try {
                    if (!live()) return false
                    val container = input.verifiedContainer(bytes) ?: return false
                    live() && publish(bytes, container, input.digest, ::live)
                } finally {
                    bytes.fill(0)
                }
            }
        } finally {
            busy.set(false)
        }
    }

    private suspend fun runOnce(
        payload: ByteArray, input: RecoveryInput, authority: ProtectedNzbRuntime.Authority, live: () -> Boolean,
    ): ByteArray? {
        val commands = factory()
        var owner: ProtectedNzbCommands.Owner? = null
        var watcher: Job? = null
        var lease: ProtectedNzbCommands.Lease? = null
        var released = false
        val bytes = try {
            val attached = commands.startRecovery(live) ?: return null
            owner = attached
            // Independent of the cancelled caller so even a busy JNI conversion can be retired.
            watcher = CoroutineScope(Dispatchers.IO).launch {
                while (isActive && live()) delay(100)
                if (isActive) commands.retire(attached)
            }
            commands.recover(attached, payload, input, authority.disk, { lease = it }, live)
        } finally {
            withContext(NonCancellable) {
                watcher?.cancelAndJoin()
                owner?.let {
                    val removed = lease?.remove() == true
                    val retired = commands.retire(it)
                    released = removed && retired
                    if (!commands.closed) commands.stop(it)
                }
                if (commands.stopPending) commands.retryStop()
                shutdownUnconfirmed = commands.stopPending || (owner != null && !commands.closed)
            }
        }
        // No staging file can outlive a still-running or unconfirmed engine.
        if (!released || shutdownUnconfirmed) {
            bytes?.fill(0)
            return null
        }
        return bytes
    }

    companion object {
        val local = DownloadRecoveryRuntime()
    }
}
