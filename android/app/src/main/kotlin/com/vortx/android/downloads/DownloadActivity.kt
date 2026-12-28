package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerToken
import java.util.concurrent.ConcurrentHashMap

/** One admitted worker attempt. No transport URLs, credentials or persistent status. */
internal class DownloadActivity private constructor(
    private val id: String,
    private val generation: String,
    private val viewer: PlaybackOwnerToken,
    val peer: PeerDownload?,
) {
    @Volatile private var opened = false
    @Volatile private var waitingSince = -1L
    @Volatile private var lastWrite = -1L
    @Volatile private var written = 0L

    fun connecting() { opened = true }
    fun waiting(now: Long) { waitingSince = now }
    // Only this attempt's worker writes this counter. Never include a restored prefix or a peer cache.
    fun received(now: Long, count: Int = 0) {
        if (count > 0) written += count
        lastWrite = now
    }

    fun writtenBytes(row: DownloadRecord): Long? = written.takeIf { it > 0 && current(row) }

    fun retire() { active.remove(id to generation, this) }

    fun current(row: DownloadRecord) = row.id == id && row.state == DownloadState.DOWNLOADING &&
        row.transferGeneration == generation && viewer.isActive && active[id to generation] === this &&
            if (peer != null) peer.matches(row) else row.remoteURL != PeerDownload.MARKER && ServerDownloads.visible(row)

    fun status(now: Long): String {
        val last = lastWrite
        val waiting = waitingSince
        return when {
            last > now || waiting > now -> "Waiting for an update"
            last >= 0 && now - last >= STALLED_MS -> "Stalled · No file progress for " + (now - last) / 1000 + " s"
            last >= 0 -> "Receiving"
            waiting >= 0 -> "Waiting for file data"
            opened -> "Connecting"
            else -> "Starting"
        }
    }

    companion object {
        private const val STALLED_MS = 15_000L
        private val active = ConcurrentHashMap<Pair<String, String>, DownloadActivity>()
        fun begin(id: String, generation: String, owner: PlaybackOwnerToken?, peer: PeerDownload? = null): DownloadActivity? {
            if (owner?.isActive != true || generation.isBlank() || peer?.accepts(owner) == false) return null
            return DownloadActivity(id, generation, owner, peer).also { active[id to generation] = it }
        }

        fun find(row: DownloadRecord): DownloadActivity? = row.transferGeneration?.let { generation ->
            active[row.id to generation]?.takeIf { it.current(row) }
        }

        fun progress(row: DownloadRecord, format: (Long) -> String): String {
            val done = row.bytesDone
            val total = row.bytesTotal
            return when {
                done < 0 || total < 0 || total > 0 && done > total -> "Progress unavailable"
                total > 0 -> format(done) + " of " + format(total) + " · " + (row.fractionComplete * 100).toInt() + "%"
                done > 0 -> format(done) + " · Total unknown"
                else -> "Total unknown"
            }
        }
    }
}
