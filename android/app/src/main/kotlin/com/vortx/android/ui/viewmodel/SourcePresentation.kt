package com.vortx.android.ui.viewmodel

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourceRequestFence

/** One main-thread receipt. A resolved row or a preloaded next file has no viewing authority. */
internal class SourcePresentation(
    val source: StreamSource,
    private val expected: Playable,
    val stickyWrite: SeriesSourceSticky.WriteToken?,
    val explicit: Boolean,
    val continuation: Boolean,
    val resume: NativeDebridResumeRef?,
    request: SourceRequestFence.Token,
    private val current: (SourceRequestFence.Token) -> Boolean,
) {
    var request = request
        private set

    /** Only a still-owned rollback may transfer the same decoder to a fresh source request. */
    fun restore(restored: SourceRequestFence.Token): Boolean {
        if (expected.privateSession != null || restored.profileId != request.profileId || restored.targetId != request.targetId ||
            !current(restored) || !expected.providerIsCurrent()) return false
        request = restored
        return true
    }

    private var shownAtMs = 0L
    var progressOwner: String? = null
        private set
    var pendingSize: Pair<Int, Int>? = null
        private set

    private fun accepts(video: Playable): Boolean =
        expected.privateSession == null && video.privateSession == null &&
            video.mountIdentity != null && video.mountIdentity === expected.mountIdentity &&
            video.watchPartyVideoId == expected.watchPartyVideoId && video.url == expected.url &&
            !video.isTrailer && !video.isLive && current(request) && video.providerIsCurrent()

    fun confirms(video: Playable, owner: String): Boolean {
        if (owner.isBlank() || progressOwner != null || !accepts(video)) return false
        progressOwner = owner
        shownAtMs = System.nanoTime() / 1_000_000L
        return true
    }

    // A retry that immediately fails in the decoder must not start a loop.
    // A long pause can expire a working address without moving the playhead.
    fun mayRenewAgain(video: Playable, nowMs: Long = System.nanoTime() / 1_000_000L): Boolean =
        progressOwner != null && nowMs - shownAtMs >= 60_000L && accepts(video)

    /** Only the current, already presented file can supply an alternate series title. */
    fun presentedSource() = source.takeIf { progressOwner != null && accepts(expected) }

    /** Failure may precede the first playback receipt. It must still belong to this mount. */
    fun failedRow(video: Playable): StreamSource? = source.takeIf { accepts(video) }

    fun dimensions(video: Playable, width: Int, height: Int): Boolean {
        if (width <= 0 || height <= 0 || !accepts(video)) return false
        if (progressOwner != null) return true
        // Picture admission can finish before audio. Hold its evidence for this mount only.
        pendingSize = width to height
        return false
    }
}
