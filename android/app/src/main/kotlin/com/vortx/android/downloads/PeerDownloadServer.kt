package com.vortx.android.downloads

import com.vortx.android.engine.VortxServer
import java.io.File
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** Each worker owns a distinct handle, ephemeral port and cache. The player's server is never touched. */
internal interface PeerDownloadRuntime {
    fun start(home: File): Long
    fun origin(handle: Long): String?
    fun stop(handle: Long)
}

internal object PeerDownloadServer : PeerDownloadRuntime {
    private const val PREFIX = "vortx-peer-download-"
    private val process = UUID.randomUUID().toString()

    override fun start(home: File): Long {
        if (!VortxServer.isAvailable()) return 0L
        return VortxServer.nativeStart(JSONObject().put("serverHome", home.absolutePath)
            .put("bind", "127.0.0.1").put("port", 0).put("cacheSize", 134_217_728L)
            .put("btMaxConnections", 35L).toString())
    }

    override fun origin(handle: Long) = VortxServer.nativeBaseUrl(handle)
    override fun stop(handle: Long) = VortxServer.nativeStop(handle)

    /** Only worker-owned homes, never links into other caches or the playback server. */
    private fun remove(home: File) {
        runCatching {
            Files.walk(home.toPath()).use { paths ->
                paths.sorted(Comparator.reverseOrder()).forEach { Files.deleteIfExists(it) }
            }
        }
    }

    fun sweepInterruptedHomes(cache: File) {
        CoroutineScope(Dispatchers.IO).launch {
            val owned = Regex("${PREFIX}[0-9a-f-]{36}-[0-9a-f-]{36}")
            cache.listFiles()?.filter { owned.matches(it.name) && !it.name.startsWith("$PREFIX$process-") }
                ?.forEach(::remove)
        }
    }

    /** Called by the IO worker. Drain the bounded in-flight stats read before consuming the handle. */
    suspend fun <T> run(cache: File, runtime: PeerDownloadRuntime, lifecycle: Mutex,
                        current: () -> Boolean, work: suspend (String) -> T): T {
        val home = File(cache, "$PREFIX$process-${UUID.randomUUID()}")
        check(current() && home.mkdir())
        try {
            check(current())
            val handle = runtime.start(home)
            check(handle != 0L)
            try {
                check(current())
                return work(checkNotNull(runtime.origin(handle)))
            } finally {
                withContext(NonCancellable) { lifecycle.withLock { runtime.stop(handle) } }
            }
        } finally {
            remove(home)
        }
    }
}
