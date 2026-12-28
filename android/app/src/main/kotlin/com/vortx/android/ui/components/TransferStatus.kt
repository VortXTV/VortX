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
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.MeasuredByteRate
import com.vortx.android.R
import com.vortx.android.downloads.DownloadActivity
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.Playable
import kotlinx.coroutines.delay

private fun TorrentTransferFacts.withoutWindow(): TorrentTransferFacts =
    if (selectedFile?.readWindow == null) this else copy(selectedFile = selectedFile.copy(readWindow = null))

internal data class ReadRevision(val screen: Long, val engine: Long)

internal data class TransferSample(val facts: TorrentTransferFacts, val measuredAt: Long,
                                   val revision: ReadRevision? = null) {
    fun fresh(now: Long, current: ReadRevision? = revision): TorrentTransferFacts? {
        if (measuredAt < 0 || now < measuredAt || now - measuredAt > 3000L ||
            facts.selectedFile != null && !TorrentTransferFacts.selectedEnabled()) return null
        val window = facts.selectedFile?.readWindow ?: return facts
        return if (current == revision && now - measuredAt < 10_000L - window.ageMs) facts else facts.withoutWindow()
    }
}

/** Owned by a mounted engine and file, including the time between visible buffering overlays. */
internal class ReadWindowHistory(initial: ReadRevision? = null) {
    private var revision = initial
    private var observed = initial != null
    private var generation: Long? = null
    private var retired: Long? = null
    private var lastSeek: Long? = null

    fun observe(current: ReadRevision?, at: Long) {
        if (observed && current != revision) {
            retired = generation
            lastSeek = at
        }
        observed = true
        revision = current
    }

    fun accept(facts: TorrentTransferFacts?, at: Long, issued: ReadRevision?, current: ReadRevision?,
               receivedAt: Long = at): TransferSample? {
        observe(current, receivedAt)
        if (facts == null) return null
        val window = facts.selectedFile?.readWindow
        if (window != null) {
            // An in-flight request can already name the next reader. Ignore this reply
            // without blacklisting the next generation on its own fresh poll.
            val seek = lastSeek
            if (current == null || issued != current || window.generation == retired ||
                seek != null && (at < seek || at - seek < window.ageMs))
                return TransferSample(facts.withoutWindow(), at, current)
            generation = window.generation
        }
        return TransferSample(facts, at, current)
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
    history: ReadWindowHistory,
    revision: () -> ReadRevision?,
    current: () -> Boolean,
): TorrentTransferFacts? {
    if (grant == null || !grant.admits(url) || !current()) return null
    return key(grant) {
        val visible by rememberUpdatedState(current)
        val seek by rememberUpdatedState(revision)
        var latest by remember { mutableStateOf<TransferSample?>(null) }
        LaunchedEffect(Unit) {
            while (grant.admits(url) && visible()) {
                val requestedAt = SystemClock.elapsedRealtime()
                val issued = seek()
                history.observe(issued, requestedAt)
                val facts = grant.sample(url, { visible() })
                if (!visible() || !grant.admits(url)) {
                    latest = null
                    break
                }
                latest = history.accept(facts, requestedAt, issued, seek(), SystemClock.elapsedRealtime())
                delay(1500)
            }
        }
        // Hide a near-expiry range between normal UI ticks without requesting any more data.
        LaunchedEffect(latest) {
            val sample = latest ?: return@LaunchedEffect
            val window = sample.facts.selectedFile?.readWindow ?: return@LaunchedEffect
            delay(10_000L - window.ageMs - (SystemClock.elapsedRealtime() - sample.measuredAt))
            if (latest === sample) latest = sample.copy(facts = sample.facts.withoutWindow())
        }
        latest?.fresh(maxOf(now, SystemClock.elapsedRealtime()), revision())
    }
}

internal fun TorrentTransferFacts.display(format: (Long) -> String): String = listOfNotNull(
    peers?.let { if (it == 1L) "1 peer" else "$it peers" },
    connecting?.takeIf { it > 0 }?.let { "$it connecting" },
    bytesPerSecond?.let { if (it > 0.0 && it < 1.0) "<1 B/s" else format(it.toLong()) + "/s" },
    if (selectedFile == null) residentBytes?.let { format(it) + " in torrent cache" }
    else format(selectedFile.downloaded) + " in selected file",
    selectedFile?.let { format(it.contiguous) + " from start" },
).joinToString(" · ") + (selectedFile?.readWindow?.let {
    val detail = if (it.contiguous == 0L) "Waiting for a piece"
        else format(it.contiguous) + " of " + format(it.length) + " cached"
    "\nCurrent read · $detail"
} ?: "")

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
internal fun torrentWaitLine(playable: Playable, history: ReadWindowHistory,
                             revision: () -> ReadRevision?, mounted: () -> Boolean): String? {
    if (!playable.isTorrent || !playable.viaStreamingServer || playable.streamingServerRoute != null ||
        !playable.providerIsCurrent() || !mounted()) return null
    val now = elapsedWhileVisible() ?: return null
    return key(history) {
        val facts = liveFacts(playable.torrentObservation, playable.url, now, history, revision) {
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
    val rate = remember(attempt) { MeasuredByteRate() }
    var speed by remember(attempt) { mutableStateOf<Double?>(null) }
    LaunchedEffect(attempt, now) {
        speed = rate.sample(SystemClock.elapsedRealtime(), attempt.writtenBytes(record))
    }
    val written = speed?.takeIf { current() }?.let {
        val value = if (it > 0 && it < 10_000) stringResource(R.string.playback_meter_small)
            else stringResource(R.string.playback_meter_number, it / 1_000_000)
        stringResource(R.string.playback_meter_write, value) + " · " + progress
    } ?: progress
    val peer = attempt.peer
    if (peer == null) {
        val unavailable = if (record.isTorrent && record.debridOwnerIdentity == null && record.debridOwnerGeneration == null)
            "Peer stats unavailable" else null
        return listOfNotNull(attempt.status(time), written, unavailable).joinToString(" · ")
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
            peerDownloadLine(attempt.status(time), written, latest?.fresh(time))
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
