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

/** One confirmation, one private foreground operation. Never publish a player session or
 * touch the playback server, release history or cache. A refused slot cannot queue or retry. */
internal class DownloadRecoveryRuntime(
    private val factory: () -> ProtectedNzbCommands = { ProtectedNzbCommands() },
) {
    private val busy = AtomicBoolean()
    @Volatile private var shutdownUnconfirmed = false

    class Support(val version: Long, val volumeLimit: Int)

    /** No source, login or file access. Probe only on an explicit enable action. */
    suspend fun support(current: () -> Boolean): Support? {
        if (shutdownUnconfirmed || !busy.compareAndSet(false, true)) return null
        return try {
            val job = currentCoroutineContext()
            val live = { job.isActive && current() }
            var supported: Support? = null
            val released = !shutdownUnconfirmed && live() && isolated(live, probe = true) { _, owner, _ ->
                supported = Support(owner.launch.recoveryVersion, owner.launch.volumeLimit)
                true
            }
            if (released && live()) supported else null
        } finally {
            busy.set(false)
        }
    }

    suspend fun repair(
        authority: ProtectedNzbRuntime.Authority, url: String, selection: NativeNzbTransport.Selection,
        read: RecoveryDocuments, current: () -> Boolean, files: RecoveryFiles? = null,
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
            if (RecoveryFiles.allowance(12, authority.disk()) == null) return false
            val servers = authority.saved()
            if (servers.isEmpty() || servers.any { !it.startsWith("nntps://") } ||
                NativeNzbInputs.eligibleServers(servers) != servers || !live()) return false
            val payload = selection.appendTo(JSONObject().put("servers", JSONArray(servers))
                .put("nzbUrl", url).put("segmentHealth", true)).toString().toByteArray()
            var copy: RecoveryCopy? = null
            try {
                val released = isolated(::live) { commands, owner, bind ->
                    copy = commands.recover(owner, payload, read, authority.disk, bind, files, ::live)
                    copy != null
                }
                if (!released || !live()) return false
                return when (val held = copy) {
                    is RecoveryInput.Verified -> publish(held.bytes, held.container, held.digest, ::live)
                    is RecoveryFiles.Pending -> held.publish(::live)
                    null -> false
                }
            } finally {
                payload.fill(0)
                copy?.close()
            }
        } finally {
            busy.set(false)
        }
    }

    private suspend fun isolated(
        live: () -> Boolean, probe: Boolean = false,
        work: suspend (ProtectedNzbCommands, ProtectedNzbCommands.Owner, (ProtectedNzbCommands.Lease?) -> Unit) -> Boolean,
    ): Boolean {
        val commands = factory()
        var owner: ProtectedNzbCommands.Owner? = null
        var watcher: Job? = null
        var lease: ProtectedNzbCommands.Lease? = null
        var released = false
        val completed = try {
            val attached = commands.startRecovery(live) ?: return false
            owner = attached
            // Independent of the cancelled caller so even a busy JNI conversion can be retired.
            watcher = CoroutineScope(Dispatchers.IO).launch {
                while (isActive && live()) delay(100)
                if (isActive) commands.retire(attached)
            }
            work(commands, attached) { lease = it }
        } finally {
            withContext(NonCancellable) {
                watcher?.cancelAndJoin()
                owner?.let {
                    val removed = lease?.remove() ?: probe
                    val retired = commands.retire(it)
                    released = removed && retired
                    if (!commands.closed) commands.stop(it)
                }
                if (commands.stopPending) commands.retryStop()
                shutdownUnconfirmed = commands.stopPending || (owner != null && !commands.closed)
            }
        }
        // No staging file can outlive a still-running or unconfirmed engine.
        return completed && released && !shutdownUnconfirmed
    }

    companion object {
        val local = DownloadRecoveryRuntime()
    }
}
