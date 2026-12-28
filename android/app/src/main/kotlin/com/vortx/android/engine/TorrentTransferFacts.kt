package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import com.vortx.android.player.PlaybackOwnerToken
import java.net.InetAddress
import java.net.Proxy
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request

/** Aggregate counters describe the whole torrent. File progress is never a playback-buffer estimate. */
internal data class TorrentTransferFacts(
    val peers: Long?,
    val connecting: Long?,
    val residentBytes: Long?,
    val bytesPerSecond: Double?,
    val selectedFile: SelectedFile? = null,
) {
    data class ReadWindow(val generation: Long, val length: Long, val contiguous: Long, val ageMs: Long) {
        companion object {
            fun decode(bytes: ByteArray, fileLength: Long, downloaded: Long): ReadWindow? = runCatching {
                val fields = OHJson.Obj(bytes)
                fun count(name: String) = fields[name]?.takeIf { it.size in 1..19 }
                    ?.let(OHJson::utf8)?.takeIf { it.all { c -> c in '0'..'9' } }?.toLongOrNull()
                if (fields.keys.size != 7 || count("version") != 1L) return null
                val generation = count("generation")?.takeIf { it in 1..9_007_199_254_740_991L } ?: return null
                val offset = count("offset")?.takeIf { it < fileLength } ?: return null
                val length = count("length")?.takeIf { it in 1..minOf(8_388_608L, fileLength - offset) } ?: return null
                val available = count("contiguous")?.takeIf { it <= minOf(length, downloaded) } ?: return null
                val age = count("ageMs")?.takeIf { it < 10_000L } ?: return null
                if (OHJson.utf8(fields.raw("missingCurrentPiece")) != (available == 0L).toString()) return null
                ReadWindow(generation, length, available, age)
            }.getOrNull()
        }
    }

    data class SelectedFile(val length: Long, val downloaded: Long, val contiguous: Long,
                            val readWindow: ReadWindow? = null) {
        val complete get() = downloaded == length
        val startCached get() = contiguous >= minOf(length, 3_000_001L)
    }

    companion object {
        const val LIMIT = 32 * 1024
        fun selectedEnabled() = RemoteConfig.isFeatureOn("torrentSession", true)

        fun decode(body: ByteArray, hash: String, requestedFile: Int? = null): TorrentTransferFacts? {
            if (body.size !in 1..LIMIT) return null
            return runCatching {
                val fields = OHJson.Obj(body)
                if (OHJson.text(fields.raw("infoHash")) != hash) return null
                fun raw(key: String) = fields[key]?.takeIf { it.size <= 48 }?.let(OHJson::utf8)
                val legacy = "transferVersion" !in fields.keys
                val selected = raw("transferVersion") == "2"
                if (!legacy && !selected && raw("transferVersion") != "1") return null
                // Legacy servers also emitted zeroes when there was no live sampler.
                val live = !legacy || raw("peerSearchRunning") == "true"
                fun count(key: String): Long? = raw(key)?.takeUnless { it.startsWith('-') }?.toLongOrNull()
                    ?.takeIf { it > 0 || live && it == 0L }
                val peers = count("peers")
                val connecting = if (!legacy) count("connecting") else {
                    val all = count("swarmConnections")
                    if (all != null && peers != null && (all > peers || live && all == peers)) all - peers else null
                }
                val speed = raw("downloadSpeed")?.toBigDecimalOrNull()?.let { value ->
                    value.toDouble().takeIf {
                        value <= Long.MAX_VALUE.toBigDecimal() && it.isFinite() && (it > 0 || live && value.signum() == 0)
                    }
                }
                val total = count("downloaded")
                val file = if (selected) {
                    if (requestedFile == null || count("fileIdx") != requestedFile.toLong()) return null
                    val length = count("fileLength") ?: return null
                    val downloaded = count("fileDownloaded") ?: return null
                    val contiguous = count("contiguous") ?: return null
                    if (length == 0L || downloaded > length || total == null || downloaded > total ||
                        contiguous > minOf(downloaded, 8_388_608L) ||
                        downloaded == length && contiguous != minOf(length, 8_388_608L)) return null
                    SelectedFile(length, downloaded, contiguous, fields["readWindow"]?.let {
                        ReadWindow.decode(it, length, downloaded)
                    })
                } else null
                TorrentTransferFacts(peers, connecting, total, speed, file)
                    .takeIf { peers != null || connecting != null || it.residentBytes != null || speed != null }
            }.getOrNull()
        }
    }
}

/** Issued only by the embedded resolver. Retaining a URL alone never grants an observation. */
class LocalTorrentObservation private constructor(
    private val base: String,
    private val hash: String,
    private val file: Int,
    private val confirmedFile: Boolean,
    private val owner: PlaybackOwnerToken,
    // A missing lifecycle lock permits only a prepared media read. A protected listener
    // additionally confirms its account on the worker and never grants audio evidence.
    private val lifecycle: Mutex?,
    private val protectedRead: (() -> Boolean)?,
    private val current: () -> Boolean,
) {
    internal fun permitsPreparedRead(url: String, origin: String?) =
        base == origin && url == "$base/$hash/$file" && owner.isActive && current()

    internal fun admits(url: String) = lifecycle != null && (protectedRead == null || TorrentTransferFacts.selectedEnabled()) &&
        permitsPreparedRead(url, base)

    /** Compare to the resolver's actual file. A missing source index cannot borrow the movie fallback. */
    internal fun admitsFile(url: String, infoHash: String?, index: Int?, viewer: PlaybackOwnerToken): Boolean =
        protectedRead == null && owner === viewer && file == index && hash == infoHash?.lowercase() && admits(url)

    // Serialised by lifecycle. A missing file sample gets one aggregate poll, never a second GET per tick.
    private var aggregateNext = false

    internal suspend fun sample(
        url: String,
        visible: () -> Boolean,
        calls: Call.Factory = client,
    ): TorrentTransferFacts? = withContext(Dispatchers.IO) {
        // stop() immediately unpublishes the origin. Hold the existing lifecycle lock
        // during this short read so a stopped port cannot be rebound mid-request.
        lifecycle?.withLock {
            val context = currentCoroutineContext()
            val selected = confirmedFile && !aggregateNext && TorrentTransferFacts.selectedEnabled()
            fun admitted(): Boolean {
                context.ensureActive()
                return visible() && admits(url) && (!selected || TorrentTransferFacts.selectedEnabled())
            }
            // The protected account check can read local storage. Recheck visibility and ownership afterwards.
            fun confirmed() = admitted() && (protectedRead == null || protectedRead() && admitted())
            if (!admitted()) return@withLock null
            try {
                val query = if (selected) "&fileIdx=$file" else ""
                val request = Request.Builder().url("$base/$hash/stats.json?view=transfer$query")
                    .header("Accept-Encoding", "identity").build()
                val call = calls.newCall(request)
                if (!confirmed()) return@withLock null
                aggregateNext = false
                call.execute().use { response ->
                    if (response.request.url != request.url || !admitted()) return@use null
                    if (response.code != 200) {
                        aggregateNext = selected && response.code in listOf(400, 404, 405, 501)
                        return@use null
                    }
                    val body = response.body
                    if (body.contentLength() > TorrentTransferFacts.LIMIT ||
                        body.source().request(TorrentTransferFacts.LIMIT + 1L)) return@use null
                    val bytes = body.bytes()
                    aggregateNext = selected && (bytes.isEmpty() || bytes.contentEquals(OHJson.literal("null")))
                    TorrentTransferFacts.decode(bytes, hash, if (selected) file else null)?.takeIf { confirmed() }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
        }
    }

    internal companion object {
        private val client by lazy {
            OkHttpClient.Builder().proxy(Proxy.NO_PROXY)
                .dns(object : okhttp3.Dns {
                    override fun lookup(hostname: String): List<InetAddress> {
                        require(hostname == "127.0.0.1")
                        return listOf(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)))
                    }
                })
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .callTimeout(1200, TimeUnit.MILLISECONDS).build()
        }

        fun bind(base: String, hash: String, index: Int, owner: PlaybackOwnerToken?, lifecycle: Mutex?,
                 sourceIndex: Int? = null, protectedRead: (() -> Boolean)? = null, current: () -> Boolean): LocalTorrentObservation? {
            val port = base.removePrefix("http://127.0.0.1:").toIntOrNull() ?: return null
            if (base != "http://127.0.0.1:$port" || port !in 1..65535 || index < 0 ||
                !hash.matches(Regex("[a-f0-9]{40}")) || owner?.isActive != true || !current()) return null
            return LocalTorrentObservation(base, hash, index, sourceIndex == index, owner, lifecycle, protectedRead, current)
        }
    }
}
