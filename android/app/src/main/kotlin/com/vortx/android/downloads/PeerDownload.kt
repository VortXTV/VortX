package com.vortx.android.downloads

import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.engine.PeerDownloadFile
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerToken
import java.io.File
import java.io.IOException
import java.net.Proxy
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import okhttp3.Call
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

/** Process-only, one worker and one file. The index never contains the port, hash, grant or peer facts. */
internal class PeerDownload private constructor(
    private val initial: DownloadRecord,
    private val file: PeerDownloadFile,
    private val prefix: PeerPartial?,
    private val witness: PeerCheckpoint?,
    private val clock: () -> Long,
) {
    private val digest = MessageDigest.getInstance("SHA-256")
    private var done = initial.bytesDone
    private var total = initial.bytesTotal
    private var verifiedFile: PeerPartial.VerifiedFile? = null
    @Volatile private var damaged = false
    var range: DownloadTransferPolicy.ContentRange? = null
        private set

    // A missing file or an unusable range must not be offered again after the worker stops.
    // An expired selection alone says nothing about the integrity of the stored bytes.
    private inline fun <T> validatePartial(check: () -> T): T = try {
        check()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        damaged = true
        throw error
    }

    fun checkedPart(folder: File) = validatePartial { DownloadStore.checkedPeerPart(initial, folder) }

    fun checkBeforeAppend() {
        if (prefix != null) validatePartial { check(verifiedFile?.matches() == true) }
    }

    fun checkCompleteFile() {
        check(done == total)
        if (prefix != null) validatePartial { check(verifiedFile?.matches(total) == true) }
    }

    // The manager serialises writes with retirement. The first read can block after opening the output.
    internal inline fun append(buffer: ByteArray, count: Int, write: () -> Unit) {
        check(count > 0 && count <= total - done)
        if (done == initial.bytesDone) checkBeforeAppend()
        write()
        digest.update(buffer, 0, count)
        done += count
    }

    fun checkpoint(): PeerPartial? {
        check(retired.get())
        if (damaged || !file.owner.isActive || done !in 1 until total) return null
        if (done == initial.bytesDone) return prefix
        return PeerPartial(initial, file, done, total, digest.digest(), witness)
    }

    private val grantedAt = clock()
    private val retired = AtomicBoolean()
    private val claimed = AtomicBoolean()
    private val request = AtomicReference<Call?>()
    private val started = AtomicBoolean()
    private val sent = AtomicBoolean()
    private class Reader(val url: String, val observation: LocalTorrentObservation)
    private val reader = AtomicReference<Reader?>()

    fun matches(row: DownloadRecord): Boolean =
        row.id == initial.id && row.transferGeneration == initial.transferGeneration &&
            row.state == DownloadState.DOWNLOADING && row.localFilename == initial.localFilename &&
            row.contentId == initial.contentId && row.videoId == initial.videoId && row.type == initial.type &&
            row.season == initial.season && row.episode == initial.episode && row.isTorrent &&
            row.headers == null && row.remoteURL == MARKER && row.serverOriginal == null &&
            row.debridOwnerIdentity == null && row.debridOwnerGeneration == null && live()

    fun accepts(viewer: PlaybackOwnerToken?) = viewer === file.owner && live()
    fun claim(row: DownloadRecord, viewer: PlaybackOwnerToken?) =
        row.bytesDone == initial.bytesDone && row.bytesTotal == initial.bytesTotal &&
            accepts(viewer) && matches(row) && claimed.compareAndSet(false, true)

    fun live() = !retired.get() && (sent.get() || clock() - grantedAt in 0L until 60_000L) && file.live()
    fun retire() {
        retired.set(true)
        request.get()?.cancel()
    }

    /** The only media request. A cancelled or stopped attempt cannot enter the swarm again. */
    suspend fun <T> transfer(
        cache: File,
        current: () -> Boolean,
        runtime: PeerDownloadRuntime = PeerDownloadServer,
        calls: (Interceptor) -> Call.Factory = ::mediaClient,
        part: File? = null,
        consume: suspend (Response) -> T,
    ): T {
        check(claimed.get() && started.compareAndSet(false, true))
        fun authorized() = live() && current() && file.mayStart()
        if (prefix != null) {
            check(authorized())
            verifiedFile = validatePartial {
                prefix.verify(checkNotNull(part), digest) { live() && current() }
            }
            check(authorized())
        }
        val lifecycle = Mutex()
        return PeerDownloadServer.run(cache, runtime, lifecycle, ::authorized) { origin ->
            val url = "$origin/${file.hash}/${file.index}"
            val observation = checkNotNull(LocalTorrentObservation.bind(origin, file.hash, file.index,
                file.owner, lifecycle, sourceIndex = file.index) { live() && current() })
            val bound = Reader(url, observation)
            reader.set(bound)
            try {
                val client = calls(Interceptor { chain ->
                    // Recheck after connecting, before the GET can leave this socket. No follow-ups.
                    if (!authorized() || !sent.compareAndSet(false, true)) throw IOException(RESELECT)
                    chain.proceed(chain.request())
                })
                val media = Request.Builder().url(url).header("Accept-Encoding", "identity")
                if (prefix != null) media.header("Range", "bytes=$done-")
                val call = client.newCall(media.build())
                check(request.compareAndSet(null, call) && authorized())
                call.execute().use { response ->
                    check(sent.get() && live() && current())
                    val encoding = response.headers("Content-Encoding")
                    validatePartial {
                        check(response.request.url.toString() == url && response.body.contentType()?.type == "video" &&
                            (encoding.isEmpty() || encoding.singleOrNull().equals("identity", ignoreCase = true)))
                    }
                    if (prefix == null) {
                        check(response.code == 200 && response.headers("Content-Range").isEmpty())
                        total = response.body.contentLength()
                        check(total > 0)
                    } else {
                        checkBeforeAppend()
                        range = validatePartial { prefix.range(response) }
                    }
                    consume(response)
                }
            } finally {
                reader.compareAndSet(bound, null)
            }
        }
    }

    suspend fun sample(calls: Call.Factory? = null, visible: () -> Boolean): TorrentTransferFacts? {
        val active = reader.get() ?: return null
        fun admitted() = sent.get() && live() && reader.get() === active && visible()
        if (!admitted()) return null
        return if (calls == null) active.observation.sample(active.url, ::admitted)
            else active.observation.sample(active.url, ::admitted, calls)
    }

    companion object {
        private fun mediaClient(guard: Interceptor) = OkHttpClient.Builder().proxy(Proxy.NO_PROXY)
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .readTimeout(60, TimeUnit.SECONDS).addNetworkInterceptor(guard).build()

        const val MARKER = "vortx-peer:offline"
        const val RESELECT = "Select the torrent again in Sources to continue."
        /** Under the manager lock only a successful one-shot claim owns cleanup. A duplicate
         * leaves that worker alone, even when its own viewer or clock is already stale. */
        fun takeForWorker(transfer: PeerDownload?, current: DownloadRecord, observed: DownloadRecord,
                          viewer: PlaybackOwnerToken?, stopUnclaimed: () -> Unit): PeerDownload? {
            if (transfer?.claimed?.get() == true) return null
            try {
                return transfer?.takeIf { it.matches(current) && it.claim(observed, viewer) }
            } finally {
                if (transfer?.claimed?.get() != true) stopUnclaimed()
            }
        }

        fun requiresReselection(row: DownloadRecord) = row.remoteURL == MARKER &&
            row.state != DownloadState.COMPLETED && row.state != DownloadState.FAILED &&
            !(row.state == DownloadState.PAUSED && PeerReselection.supports(row))

        fun interrupted(row: DownloadRecord) =
            row.copy(state = DownloadState.FAILED, transferGeneration = null, peerCheckpoint = null, errorText = RESELECT)

        fun bind(row: DownloadRecord, file: PeerDownloadFile,
                 prefix: PeerPartial? = null, witness: PeerCheckpoint? = null,
                 clock: () -> Long = android.os.SystemClock::elapsedRealtime): PeerDownload? {
            if (prefix == null) {
                if (row.bytesDone != 0L || row.bytesTotal != 0L) return null
            } else if (!prefix.matches(row, file)) return null
            if (row.transferGeneration.isNullOrBlank() ||
                row.representationETag != null || row.localFilename != "${row.id}.mp4") return null
            return PeerDownload(row, file, prefix, witness, clock).takeIf { it.matches(row) && file.claim() }
        }
    }
}
