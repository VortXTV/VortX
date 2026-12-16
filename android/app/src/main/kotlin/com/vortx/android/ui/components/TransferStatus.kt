package com.vortx.android.ui.components

import android.os.SystemClock
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.downloads.DownloadActivity
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.Playable
import kotlinx.coroutines.delay

internal data class TransferSample(val facts: TorrentTransferFacts, val measuredAt: Long) {
    fun fresh(now: Long) = facts.takeIf {
        measuredAt >= 0 && now >= measuredAt && now - measuredAt <= 3000L &&
            (it.selectedFile == null || TorrentTransferFacts.selectedEnabled())
    }
}

@Composable
private fun elapsedWhileVisible(): Long? {
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    if (lifecycle != Lifecycle.State.RESUMED) return null
    var elapsed by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    LaunchedEffect(Unit) {
        while (true) {
            delay(750)
            elapsed = SystemClock.elapsedRealtime()
        }
    }
    return elapsed
}

@Composable
private fun liveFacts(
    grant: LocalTorrentObservation?,
    url: String,
    now: Long,
    current: () -> Boolean,
): TorrentTransferFacts? {
    if (grant == null || !grant.admits(url) || !current()) return null
    return key(grant) {
        val visible by rememberUpdatedState(current)
        var latest by remember { mutableStateOf<TransferSample?>(null) }
        LaunchedEffect(Unit) {
            while (grant.admits(url) && visible()) {
                val requestedAt = SystemClock.elapsedRealtime()
                val facts = grant.sample(url, { visible() })
                latest = facts?.takeIf { visible() && grant.admits(url) }
                    ?.let { TransferSample(it, requestedAt) }
                delay(1500)
            }
        }
        latest?.fresh(maxOf(now, SystemClock.elapsedRealtime()))
    }
}

internal fun TorrentTransferFacts.display(format: (Long) -> String): String = listOfNotNull(
    peers?.let { if (it == 1L) "1 peer" else "$it peers" },
    connecting?.takeIf { it > 0 }?.let { "$it connecting" },
    bytesPerSecond?.let { if (it > 0.0 && it < 1.0) "<1 B/s" else format(it.toLong()) + "/s" },
    if (selectedFile == null) residentBytes?.let { format(it) + " in torrent cache" }
    else format(selectedFile.downloaded) + " in selected file",
    selectedFile?.let { format(it.contiguous) + " from start" },
).joinToString(" · ")

internal fun TorrentTransferFacts?.waitReason(): String = when {
    this == null -> "Waiting for torrent data · Live stats unavailable"
    selectedFile?.complete == true -> "Selected file cached"
    selectedFile?.startCached == true -> "Start of selected file cached"
    bytesPerSecond != null && bytesPerSecond > 0 -> "Receiving torrent data"
    connecting != null && connecting > 0 -> "Connecting to peers"
    peers == 0L && connecting == 0L -> "Waiting for peers"
    else -> "Waiting for torrent data"
}

@Composable
internal fun torrentWaitLine(playable: Playable, engine: Any, mounted: () -> Boolean): String? {
    if (!playable.isTorrent || !playable.viaStreamingServer || playable.streamingServerRoute != null ||
        !playable.providerIsCurrent() || !mounted()) return null
    val now = elapsedWhileVisible() ?: return null
    return key(engine) {
        val facts = liveFacts(playable.torrentObservation, playable.url, now) {
            mounted() && playable.providerIsCurrent()
        }
        facts.waitReason() + (facts?.let { "\n" + it.display(DownloadStore::formatBytes) } ?: "")
    }
}

@Composable
internal fun activeDownloadLine(record: DownloadRecord): String {
    val now = elapsedWhileVisible() ?: return "Waiting for an update"
    val progress = DownloadActivity.progress(record, DownloadStore::formatBytes)
    val attempt = DownloadActivity.find(record)
    if (attempt == null) return "Waiting for transfer · $progress"
    fun current() = DownloadStore.record(record.id)?.let(attempt::current) == true
    if (!current()) return "Waiting for an update"
    val time = maxOf(now, SystemClock.elapsedRealtime())
    val peer = attempt.peer
    if (peer == null) {
        val unavailable = if (record.isTorrent && record.debridOwnerIdentity == null && record.debridOwnerGeneration == null)
            "Peer stats unavailable" else null
        return listOfNotNull(attempt.status(time), progress, unavailable).joinToString(" · ")
    }
    return key(attempt) {
        val visible by rememberUpdatedState(::current)
        var latest by remember { mutableStateOf<TransferSample?>(null) }
        LaunchedEffect(peer) {
            while (visible()) {
                val requestedAt = SystemClock.elapsedRealtime()
                val facts = peer.sample { visible() }
                latest = facts?.takeIf { visible() }?.let { TransferSample(it, requestedAt) }
                delay(1500L)
            }
        }
        if (!visible()) "Waiting for an update" else
            peerDownloadLine(attempt.status(time), progress, latest?.fresh(time))
    }
}

/** Download progress comes only from local writes. Only peer counts are taken from the sampler. */
internal fun peerDownloadLine(file: String, progress: String, facts: TorrentTransferFacts?): String {
    val summary = when {
        facts == null -> "Peer stats unavailable"
        facts.peers == 0L && facts.connecting == 0L -> "0 peers"
        else -> listOfNotNull(
            facts.peers?.let { if (it == 1L) "1 peer" else "$it peers" } ?: "Peer count unknown",
            facts.connecting?.takeIf { it > 0 }?.let { "$it connecting" },
        ).joinToString(" · ")
    }
    val status = if (file == "Waiting for file data" || file == "Connecting") {
        when {
            facts?.connecting?.let { it > 0 } == true -> "Connecting to peers"
            facts?.peers == 0L && facts.connecting == 0L -> "Waiting for peers"
            else -> file
        }
    } else file
    return "$status · $summary · $progress"
}
