package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CancellationException

/** A session can retire between an owner check and the subsequent mounted-session read. */
internal inline fun peerAdmission(probe: () -> Boolean): Boolean = try {
    probe()
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    false
}

/** A download lookup is never a Play gesture, even if its caller happens to have one. */
internal class PeerDownloadSelection(
    val selected: () -> Boolean,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<PeerDownloadSelection> {
        private fun plainTorrent(row: StreamSource) = row.isTorrent && !row.isUsenet && !row.isMediaServer &&
            row.url == null && row.fileMustInclude == null && row.externalUrl == null && row.ytId == null &&
            row.nzbUrl == null && row.nzbUrls.isEmpty() && row.usenetServers.isEmpty() &&
            row.usenetKnownHash == null && row.vortxProvider == null && !row.communityJsTransport

        fun noProvider(observed: Pair<Long, List<*>>?, expectedRevision: Long): Boolean =
            expectedRevision >= 0 && observed?.first == expectedRevision && observed.second.isEmpty()

        fun declared(source: StreamSource, original: StreamSource): Boolean =
            plainTorrent(source) && plainTorrent(original) &&
                !source.nativePlaybackToken.isNullOrBlank() && source.nativePlaybackToken == original.nativePlaybackToken &&
                source.sourceInstallation != null && source.sourceInstallation === original.sourceInstallation &&
                source.id == original.id && source.infoHash == original.infoHash &&
                source.infoHash?.matches(Regex("[0-9a-fA-F]{40}")) == true &&
                source.fileIdx != null && source.fileIdx >= 0 && source.fileIdx == original.fileIdx &&
                original.indexedTorrentEvidence == original.fileIdx
    }
}

/** A question, not a playable or a retrievable URL. The server is started only after confirmation. */
internal class PeerDownloadOffer(
    private val owner: PlaybackOwnerToken,
    private val hash: String,
    val index: Int,
    private val selection: PeerDownloadSelection,
    private val retained: () -> Boolean,
    private val permitted: () -> Boolean,
) : IllegalStateException("Confirm peer download from Sources.") {
    private val used = AtomicBoolean()
    fun current() = peerAdmission { owner.isActive && retained() && selection.selected() }

    fun confirm(viewer: PlaybackOwnerToken, stillSelected: () -> Boolean): PeerDownloadFile? {
        if (owner !== viewer || !used.compareAndSet(false, true) || !peerAdmission(stillSelected) || !current()) return null
        return PeerDownloadFile(owner, hash, index, retained, permitted)
    }
}

/** A cold file choice. No server is created until a matching worker owns the live generation. */
internal class PeerDownloadFile(
    val owner: PlaybackOwnerToken,
    val hash: String,
    val index: Int,
    private val retained: () -> Boolean,
    private val permitted: () -> Boolean,
) {
    private val claimed = AtomicBoolean()
    fun live() = peerAdmission { owner.isActive && retained() }
    fun mayStart() = live() && peerAdmission(permitted)
    fun claim() = live() && claimed.compareAndSet(false, true)
}
