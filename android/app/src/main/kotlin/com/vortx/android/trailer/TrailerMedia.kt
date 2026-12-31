package com.vortx.android.trailer

import com.vortx.android.model.Playable
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** HLS is a playlist, never a byte window. DASH is not a supported trailer transport. */
internal fun isTrailerPlaylist(raw: String): Boolean {
    val path = runCatching { URI(raw).path }.getOrNull()?.lowercase() ?: return true
    return ".m3u8" in path || ".mpd" in path || "/api/manifest/" in path || "/hls_variant/" in path || "/hls_playlist/" in path
}

internal fun URI.providerMedia(): Boolean {
    val name = host?.lowercase() ?: return false
    return scheme.equals("https", true) && userInfo == null && port in listOf(-1, 443) && fragment == null &&
        (name == "googlevideo.com" || name.endsWith(".googlevideo.com"))
}

internal fun trailerMasterUrl(raw: String): Boolean {
    val url = runCatching { URI(raw) }.getOrNull() ?: return false
    return url.providerMedia() && !url.path.contains(".mpd", true) &&
        (url.path.endsWith(".m3u8", true) || "/hls_variant/" in url.path)
}

/** Retain no addresses in the load policy. Unknown or conflicting lengths use the ordinary buffer. */
internal fun manualFileBytes(video: String, audio: String?): Long? {
    var total = 0L
    for (track in listOfNotNull(video, audio)) {
        val url = track.toHttpUrlOrNull() ?: return null
        if (!runCatching { URI(track).providerMedia() }.getOrDefault(false)) return null
        val bytes = url.queryParameterValues("clen").singleOrNull()?.toLongOrNull() ?: return null
        if (bytes <= 0L || bytes > Long.MAX_VALUE - total) return null
        total += bytes
    }
    return total
}

/** The file resolver and audio-language menu never fetch playlists. Only an admitted playback
 * request may read the offered master once. Both Android engines can open its muxed child directly. */
internal class TrailerMedia(
    private val open: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    private val proxy: (String, String, String) -> String? = VXTrailerProxy::proxied,
    private val denied: (String) -> Boolean = VXTrailerProxy::denied,
) {
    private val refusals = TrailerRefusals()

    sealed interface Selection {
        class Ready(val playable: Playable) : Selection
        data object Miss : Selection
        data object Refused : Selection
    }

    suspend fun select(
        source: YouTubeDirectResolver.Resolved, title: String, remainingMs: Long, manual: Boolean = false,
    ): Selection {
        currentCoroutineContext().ensureActive()
        // A separate Range probe may be refused even for an otherwise healthy stream.
        // Trust the actual delivery result, declared durations and provider expiration only.
        fun unavailable(track: String) = denied(track) ||
            trailerExpired(track, source.trailerTime(android.os.SystemClock.elapsedRealtime()))
        val ua = source.userAgent
        val master = source.hlsManifestUrl
        val alternate = source.manualFile?.takeIf { manual }
        if (master != null) {
            if (!trailerMasterUrl(master)) return Selection.Miss
            var blocked = refusals.denial(master) != null || manual && unavailable(master)
            if (!blocked) {
                val budget = remainingMs.coerceIn(0L, 2_000L)
                val rendition = withTimeoutOrNull(budget) {
                    withContext(Dispatchers.IO) { selectFromMaster(master, ua, source.hlsHeightCap, budget.toInt()) }
                }
                currentCoroutineContext().ensureActive()
                blocked = refusals.denial(master) != null || rendition != null &&
                    (refusals.denial(rendition) != null || manual && unavailable(rendition))
                if (!blocked && rendition != null) {
                    val playable = Playable(url = rendition, title = title, isTrailer = true, userAgent = ua)
                    return Selection.Ready(if (!manual) playable else playable.copy(mountIdentity =
                        TrailerDelivery(playable, refusals.Track(rendition), master = refusals.Track(master))))
                }
            }
            // A denial never starts another lookup. Only an independently supplied manual
            // file from the same response can still be considered, under its own checks.
            if (blocked && alternate == null) return Selection.Refused
        }
        val file = alternate ?: source
        if (file.videoUrl == master || isTrailerPlaylist(file.videoUrl) ||
            file.audioUrl?.let(::isTrailerPlaylist) == true)
            return if (alternate == null) Selection.Miss else Selection.Refused
        if (manual && (file.incompleteFile || !file.isMuxed && file.audioUrl == null ||
                unavailable(file.videoUrl) || file.audioUrl?.let(::unavailable) == true)) return Selection.Refused
        val video = proxy(file.videoUrl, "video/mp4", ua) ?: file.videoUrl
        val audio = file.audioUrl?.let { proxy(it, "audio/mp4", ua) ?: it }
        val playable = Playable(url = video, title = title, isTrailer = true, audioUrl = audio, userAgent = ua)
        if (!manual) return Selection.Ready(playable)
        val bytes = if (video == file.videoUrl || audio != null && audio == file.audioUrl) null
            else manualFileBytes(file.videoUrl, file.audioUrl)
        return Selection.Ready(playable.copy(mountIdentity =
            TrailerDelivery(playable, VXTrailerProxy.track(file.videoUrl), file.audioUrl?.let(VXTrailerProxy::track),
                fileBytes = bytes)))
    }

    private suspend fun selectFromMaster(url: String, agent: String, height: Int, timeout: Int): String? {
        var connection: HttpURLConnection? = null
        try {
            connection = open(URL(url)).apply {
                instanceFollowRedirects = false
                useCaches = false
                connectTimeout = timeout
                readTimeout = timeout
                setRequestProperty("User-Agent", agent)
            }
            val status = connection.responseCode
            if (status != 200) {
                refusals.record(url, status)
                return null
            }
            val bytes = ByteArray(128 * 1024 + 1)
            var offset = 0
            connection.inputStream.use { input ->
                while (offset < bytes.size) {
                    currentCoroutineContext().ensureActive()
                    val count = input.read(bytes, offset, bytes.size - offset)
                    if (count < 0) break
                    if (count == 0) return null
                    offset += count
                }
            }
            if (offset == bytes.size) return null
            return chooseRendition(URI(url), String(bytes, 0, offset, Charsets.UTF_8), height)
        } catch (_: IOException) {
            return null
        } finally {
            connection?.disconnect()
        }
    }
}

private val attribute = Regex("""([A-Z0-9-]+)=("[^"]*"|[^",]+)(?:,|$)""")
private val avc = Regex("avc1[.][0-9a-f]{6}")
private val aac = Regex("mp4a[.]40[.](2|5|29)")
private val dimensions = Regex("""[1-9][0-9]*x([1-9][0-9]*)""")

/** Restrict selection to self-contained AVC + AAC. Never drop an external audio group,
 * infer a resolution from a bitrate or hand a bare video stream to the player. */
private fun variantHeight(line: String): Int? {
    val fields = mutableMapOf<String, String>()
    var pos = 0
    while (pos < line.length) {
        val part = attribute.matchAt(line, pos) ?: return null
        if (fields.put(part.groupValues[1], part.groupValues[2].removeSurrounding("\"")) != null) return null
        pos = part.range.last + 1
    }
    if ("AUDIO" in fields || "VIDEO" in fields || (fields["BANDWIDTH"]?.toLongOrNull() ?: 0) <= 0) return null
    val codecs = fields["CODECS"]?.lowercase()?.split(',')?.map { it.trim() } ?: return null
    if (codecs.size != 2 || codecs.none(avc::matches) || codecs.none(aac::matches)) return null
    return dimensions.matchEntire(fields["RESOLUTION"] ?: return null)?.groupValues?.get(1)?.toIntOrNull()
}

private fun chooseRendition(master: URI, text: String, maxHeight: Int): String? {
    val lines = text.removePrefix("\uFEFF").lineSequence().map(String::trim).filter(String::isNotEmpty).iterator()
    if (!lines.hasNext() || lines.next() != "#EXTM3U") return null
    var selected: String? = null
    var best = 0
    for (line in lines) {
        if (line.startsWith("#EXT-X-SESSION-KEY:") || line.startsWith("#EXT-X-CONTENT-STEERING:")) return null
        if (!line.startsWith("#EXT-X-STREAM-INF:")) continue
        if (!lines.hasNext()) return null
        val path = lines.next()
        val height = variantHeight(line.substringAfter(':')) ?: continue
        if (height <= best || height > maxHeight) continue
        val uri = runCatching { master.resolve(path) }.getOrNull() ?: continue
        if (!uri.providerMedia() || !uri.path.endsWith(".m3u8", true) || uri == master) continue
        best = height
        selected = uri.toString()
    }
    return selected
}
