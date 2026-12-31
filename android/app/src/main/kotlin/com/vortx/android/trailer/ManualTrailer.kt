package com.vortx.android.trailer

import com.vortx.android.model.TrailerRequest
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
    return longest - shortest > 2_000L
}
