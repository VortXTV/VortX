package com.vortx.android.player.mpv

import com.vortx.android.player.subtitles.SubtitleReferencePresentationCore
import kotlin.math.roundToLong

/** One admitted local file and the exact native entry that replaced the previous load. */
internal class MpvDownloadCaptionClock(private val admission: Any, private val entry: MpvMetadataLoadIdentity.Read) {
    data class Frame(val positionMs: Long, val delayMs: Long)

    fun accepts(grant: Any, read: MpvMetadataLoadIdentity.Read?) = grant === admission && owns(read)
    fun owns(read: MpvMetadataLoadIdentity.Read?) = read == entry

    // Preflight the clock before hiding native text. A seek can remove the position immediately
    // afterwards, so commit on the current visibility and ownership receipts, never a second clock.
    fun activate(allowed: () -> Boolean, seconds: (String) -> Double?, hide: () -> Unit, hidden: () -> Boolean): Boolean {
        if (sample(allowed, seconds) == null || !allowed()) return false
        hide()
        return allowed() && hidden() && allowed()
    }

    fun sample(allowed: () -> Boolean, seconds: (String) -> Double?): Frame? {
        if (!allowed()) return null
        val position = seconds("time-pos") ?: return null
        if (!position.isFinite() || position < 0 || position * 1000 > SubtitleReferencePresentationCore.maximumEndMs ||
            !allowed()) return null
        val delay = SubtitleReferencePresentationCore.overlayDelayMs(seconds("sub-delay") ?: return null) ?: return null
        return if (allowed()) Frame((position * 1000).roundToLong(), delay) else null
    }
}
