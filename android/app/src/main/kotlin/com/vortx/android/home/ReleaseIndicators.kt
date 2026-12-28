package com.vortx.android.home

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.lang.ref.WeakReference

/** Bind a decoded picture to the exact on-demand detail. An opaque or reused child cannot
 * lend its measurement to a neighbouring episode on another installation. */
internal fun MetaDetail.releasePlaybackKey(target: String): String? {
    if (liveEvidence) return null
    if (type == MediaType.MOVIE && movieVideoId != null && movieVideoId != target) return null
    if (type == MediaType.SERIES) {
        val selected = videos.singleOrNull { it.id == target } ?: return null
        if (!selected.hasExplicitSeason || !selected.hasExplicitEpisode || selected.shuffleBlocked ||
            target != "$id:${selected.season}:${selected.episode}" ||
            videos.count { it.season == selected.season && it.episode == selected.episode } != 1) return null
    }
    return releaseIdentity(type, id, target)
}

internal enum class ReleaseQuality { HD, UHD }

/** Measurements come after the accepted player receipt. No source names, credentials or media
 * locations survive the mount. An opted-out viewer never accumulates observations. */
internal class ReleaseIndicators {
    private class Measurement(
        val consent: Any, val target: String, row: Any, val quality: ReleaseQuality,
        val whenSeen: Long, val provider: String?, val current: () -> Boolean,
    ) {
        // A failed start can retract its own receipt. Returning to Calendar disposes the
        // player row and must neither retain it nor make the observed dimensions disappear.
        val source = WeakReference(row)
        fun eligible(now: Long) = now - whenSeen in 0L until 1_800_000L && current()
    }
    private val receipts = ArrayDeque<Measurement>()

    @Synchronized
    fun record(consent: Any, target: String, row: Any, width: Int, height: Int, now: Long, provider: String? = null, current: () -> Boolean) {
        if (width !in 1280..8192 || height !in 720..4320 || width < height || width > 4 * height) return
        val quality = when {
            width >= 3840 && height >= 2160 -> ReleaseQuality.UHD
            else -> ReleaseQuality.HD
        }
        if (!current()) return
        receipts.removeAll { it.consent != consent || !it.eligible(now) }
        if (receipts.any { it.target == target && it.quality >= quality && it.source.get() === row }) return
        if (receipts.size == 64) receipts.removeFirst()
        receipts.addLast(Measurement(consent, target, row, quality, now, provider, current))
    }

    @Synchronized
    fun get(consent: Any, target: String?, now: Long, installed: Set<String>? = null): ReleaseQuality? =
        receipts.filter { it.consent == consent && it.target == target && it.eligible(now) &&
            (installed == null || it.provider in installed) }.maxOfOrNull { it.quality }

    @Synchronized fun forget(row: Any) { receipts.removeAll { it.source.get() === row } }
    @Synchronized fun clear() { receipts.clear() }

    companion object {
        val current = ReleaseIndicators()
    }
}
