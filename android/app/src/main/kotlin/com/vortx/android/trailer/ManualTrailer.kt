package com.vortx.android.trailer

import com.vortx.android.model.Playable
import com.vortx.android.model.TrailerRequest
import java.net.URI
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject

/** A confirmed rejection can offer a second tap. Never forward a provider URL or a saved request. */
class ManualTrailerOffer internal constructor(private val id: String, private val admission: () -> Boolean) {
    private var closed = false

    internal fun current() = trailerKey.matches(id) && runCatching(admission).getOrDefault(false)

    internal fun available() = !closed && current()

    internal fun take(): String? {
        val accepted = available()
        closed = true
        return if (accepted) TrailerRequest("", youTubeID = id).watchURL else null
    }

    internal fun dismiss() { closed = true }

    override fun toString() = "ManualTrailerOffer"
}

/** Scoped to a manual delivery. Only digests follow the player, never a second copy of a signed URL. */
internal class TrailerDelivery(
    playable: Playable,
    private val video: TrailerRefusals.Track,
    private val audio: TrailerRefusals.Track? = null,
    private val master: TrailerRefusals.Track? = null,
    private val fileBytes: Long? = null,
) {
    val playlist get() = master != null
    fun pictureRefused() = video.denied()
    fun soundRefused() = audio?.denied() == true

    // Only a known small, complete local delivery may retain up to the first minute.
    // Leave headroom for forward playback, metadata and allocator rounding on low-memory TVs.
    fun retainBackBuffer(targetBytes: Int) = !playlist && fileBytes != null &&
        fileBytes in 1L..minOf(targetBytes / 4L, 32L * 1024 * 1024)

    private val pictureKey = trailerTrackKey(playable.url)
    private val audioKey = playable.audioUrl?.let(::trailerTrackKey)

    fun matches(playable: Playable) = playable.isTrailer && !playable.isLive && playable.privateSession == null &&
        playable.mediaRef == null && playable.playbackContext == null && pictureKey == trailerTrackKey(playable.url) &&
        audioKey == playable.audioUrl?.let(::trailerTrackKey)

    fun refused() = pictureRefused() || soundRefused()

    @Volatile private var playlistFailed = false

    fun failed() = playlistFailed || refused()

    fun playlistError(status: Int, failedUrl: String, rememberRefusal: Boolean) {
        if (master == null || !runCatching { URI(failedUrl).providerMedia() }.getOrDefault(false)) return
        // A terminal playlist error ends this mount even when the viewer cannot receive an offer.
        playlistFailed = true
        if (rememberRefusal && video.record(status)) master.record(status)
    }
}

private class ManualTrailerMount(val delivery: TrailerDelivery, val offer: ManualTrailerOffer)

internal fun Playable.bindTrailerOffer(id: String, current: () -> Boolean): Playable {
    val delivery = mountIdentity as? TrailerDelivery ?: return this
    if (!delivery.matches(this) || !trailerKey.matches(id)) return this
    return copy(mountIdentity = ManualTrailerMount(delivery, ManualTrailerOffer(id, current)))
}

internal fun Playable.recordTrailerPlaylistError(status: Int, failedUrl: String) {
    val mount = mountIdentity as? ManualTrailerMount ?: return
    if (mount.delivery.matches(this)) mount.delivery.playlistError(status, failedUrl, mount.offer.available())
}

internal fun Playable.manualTrailerDelivery(): TrailerDelivery? {
    val mount = mountIdentity as? ManualTrailerMount ?: return null
    return mount.delivery.takeIf { it.matches(this) }
}

internal fun Playable.manualTrailerPlaylist() = manualTrailerDelivery()?.playlist == true

internal fun Playable.retainTrailerBackBuffer(targetBytes: Int) =
    manualTrailerDelivery()?.retainBackBuffer(targetBytes) == true

internal const val TRAILER_TAIL_MS = 3_000L

/** A transport can report EOF after a short response. Conversely a refused speculative read
 * does not spoil a trailer whose buffered frames actually played through its normal tail. */
internal fun Playable.shouldCloseFailedTrailer(
    ended: Boolean, failed: Boolean, positionMs: Long = 0L, durationMs: Long = 0L,
): Boolean {
    if (!isTrailer) return false
    if (failed) return true
    if (!ended) return false
    if (positionMs >= 0 && durationMs > 0) return durationMs - positionMs > TRAILER_TAIL_MS
    return manualTrailerDelivery()?.failed() == true
}

internal fun Playable.refusedTrailerOffer(ended: Boolean, failed: Boolean): ManualTrailerOffer? {
    if (!isTrailer || !ended && !failed) return null
    val mount = mountIdentity as? ManualTrailerMount ?: return null
    return mount.offer.takeIf { mount.delivery.refused() && mount.delivery.matches(this) && it.available() }
}

/** Use the response clock and age including device sleep. With no Date, retain the wall-clock check. */
internal fun YouTubeDirectResolver.Resolved.receivedAt(dateMs: Long, elapsedMs: Long): YouTubeDirectResolver.Resolved =
    if (dateMs <= 0L) this else copy(hostDateMs = dateMs, receivedElapsedMs = elapsedMs,
        manualFile = manualFile?.copy(hostDateMs = dateMs, receivedElapsedMs = elapsedMs))

internal fun YouTubeDirectResolver.Resolved.trailerTime(elapsedMs: Long, wallMs: Long = System.currentTimeMillis()): Long {
    if (hostDateMs <= 0L) return wallMs
    if (elapsedMs < receivedElapsedMs) return Long.MAX_VALUE
    return hostDateMs + (elapsedMs - receivedElapsedMs).coerceAtMost(Long.MAX_VALUE - hostDateMs)
}

/** URL lifetimes apply independently to a master, a progressive file and both adaptive tracks. */
internal fun YouTubeDirectResolver.Resolved.expired(nowMs: Long): Boolean =
    listOfNotNull(videoUrl, audioUrl, hlsManifestUrl, manualFile?.videoUrl, manualFile?.audioUrl)
        .any { trailerExpired(it, nowMs) }

/** The enclosing cache TTL is checked first. An expired master must not retire an
 * independently valid manual file, and that file must not reopen the expired master. */
internal fun YouTubeDirectResolver.Resolved.cachedTrailer(nowMs: Long, manual: Boolean): YouTubeDirectResolver.Resolved? {
    if (!expired(nowMs)) return this
    if (!manual || hlsManifestUrl?.let { trailerExpired(it, nowMs) } != true) return null
    return manualFile?.copy(hlsManifestUrl = null, hlsHeightCap = 0)?.takeUnless { it.expired(nowMs) }
}

internal fun trailerExpired(raw: String, nowMs: Long): Boolean {
    val url = raw.toHttpUrlOrNull() ?: return false
    val fields = url.queryParameterValues("expire") + url.queryParameterValues("expires") +
        url.pathSegments.zipWithNext().filter { it.first == "expire" }.map { it.second }
    return fields.any { field ->
        val value = field?.toLongOrNull() ?: return@any false
        if (value > 10_000_000_000L) value <= nowMs else value <= nowMs / 1000L
    }
}

/**
 * Only reject a positively shorter leg. Provider durations can differ by ordinary audio
 * padding and second rounding. Missing durations do not imply a preview or a failed file.
 */
internal fun partialTrailer(
    video: String,
    audio: String?,
    formats: List<JSONObject>,
    expectedSeconds: Long?,
): Boolean {
    val lengths = listOfNotNull(video, audio).mapNotNull { track ->
        val row = formats.firstOrNull { it.opt("url") == track }
        row?.optLong("approxDurationMs")?.takeIf { it in 1..86_400_000L }
            ?: track.toHttpUrlOrNull()?.queryParameter("dur")?.toDoubleOrNull()
                ?.takeIf { it > 0 && it <= 86_400 }?.let { (it * 1000).toLong() }
    }
    val shortest = lengths.minOrNull() ?: return false
    val expected = expectedSeconds?.takeIf { it in 1..86_400L }?.times(1000) ?: 0L
    val longest = maxOf(expected, lengths.maxOrNull() ?: 0L)
    val gap = longest - shortest
    return gap > 10_000L && gap * 10 > longest
}
