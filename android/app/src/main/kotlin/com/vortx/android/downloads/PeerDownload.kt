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
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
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
    private val clock: () -> Long,
) {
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
        consume: suspend (Response) -> T,
    ): T {
        check(claimed.get() && started.compareAndSet(false, true))
        fun authorized() = live() && current() && file.mayStart()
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
                val call = client.newCall(Request.Builder().url(url).header("Accept-Encoding", "identity").build())
                check(request.compareAndSet(null, call) && authorized())
                call.execute().use { response ->
                    check(sent.get() && live() && current() && response.code == 200 &&
                        response.request.url.toString() == url && response.body.contentType()?.type == "video" &&
                        response.body.contentLength() > 0)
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
        const val RESELECT = "Select the torrent in Sources to restart this download."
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
            row.state != DownloadState.COMPLETED && row.state != DownloadState.FAILED

        fun interrupted(row: DownloadRecord) =
            row.copy(state = DownloadState.FAILED, transferGeneration = null, errorText = RESELECT)

        fun bind(row: DownloadRecord, file: PeerDownloadFile,
                 clock: () -> Long = android.os.SystemClock::elapsedRealtime): PeerDownload? {
            if (row.transferGeneration.isNullOrBlank() || row.bytesDone != 0L || row.bytesTotal != 0L ||
                row.representationETag != null || row.localFilename != "${row.id}.mp4") return null
            return PeerDownload(row, file, clock).takeIf { it.matches(row) && file.claim() }
        }
    }
}
