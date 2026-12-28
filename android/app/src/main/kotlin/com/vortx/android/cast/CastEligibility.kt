package com.vortx.android.cast

import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.model.ExternalSubtitle
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import java.net.URI

/// Pure, engine-free gating logic that decides whether a [Playable] can be handed to a Google Cast
/// receiver, plus the format evidence the load request needs. Kept as pure functions (no Android / Cast SDK
/// types) so it is unit-testable in isolation and mirrors the Apple `PlayerEngineRouter` gate: a Cast
/// receiver is a SEPARATE device that refetches the URL itself, so the exact same streams that can never
/// leave the phone on Apple (the in-process streaming server's loopback torrent URL) can never be cast
/// here either.
object CastEligibility {
    internal data class Episode(val season: Int?, val number: Int?)

    // Source titles can contain a filename or the add-on's full description.
    internal fun catalogueTitle(playable: Playable): String? {
        val row = playable.playbackContext
        if (row != null && playable.watchPartyVideoId?.let { it != row.videoId } == true) return null
        val raw = row?.title ?: playable.mediaRef?.title ?: return null
        if (raw.length > 120 || raw.any { it.isISOControl() || it.category == CharCategory.FORMAT }) return null
        return raw.trim().takeIf { it.isNotEmpty() && it != row?.contentId && it != row?.videoId &&
            "://" !in it && !it.contains("magnet:", ignoreCase = true) }
    }

    internal fun episode(playable: Playable): Episode? {
        if (playable.isLive || playable.isTrailer) return null
        // The mounted catalogue row is independent of whether a tracker recognises the show.
        playable.playbackContext?.let { row ->
            if (row.type != "series" || playable.watchPartyVideoId?.let { it != row.videoId } == true) return null
            return Episode(row.season?.takeIf { row.hasExplicitSeason && it >= 0 },
                row.episode?.takeIf { row.hasExplicitEpisode && it > 0 })
        }
        val ref = playable.mediaRef?.takeIf { it.isSeries } ?: return null
        return Episode(ref.season?.takeIf { it >= 0 }, ref.episode?.takeIf { it > 0 })
    }

    // Legacy receivers may declare neither output. They still have to acknowledge this specific load.
    internal fun canSendVideo(audioOut: Boolean, videoOut: Boolean) = videoOut || !audioOut

    /// The receiver refetches the final resolved URL. Torrent identity is not a transport veto: a
    /// chosen remote streaming server may serve it. Ordinary self-hosted LAN/Tailscale URLs retain
    /// their existing receiver route; only a torrent requires selected-server origin/path authority.
    fun isCastable(playable: Playable): Boolean {
        if (playable.privateSession != null || playable.isTrailer || playable.headers.isNotEmpty() || playable.audioUrl != null ||
            playable.userAgent != null) return false
        // A video buffer belongs to the local player only.
        val lease = playable.playbackLease
        if (lease != null && (lease !is NextVideoPlayback || !lease.matches(playable))) return false
        if (!isRemoteHttpUrl(playable.url)) return false
        if (playable.isTorrent) {
            // The actual resolver captures this exact server/hash/file before I/O. Neither a caller's
            // current preference nor an add-on URL can grant a torrent a receiver lifetime.
            val route = playable.streamingServerRoute ?: return false
            if (!playable.viaStreamingServer || route.contentType == null || !route.permits(playable.url)) return false
        }
        if (receiverContentType(playable) != null) return true
        return !playable.communityJsTransport && lease == null && playable.downloadedPlaybackAdmission == null &&
            playable.providerRenewal == null && playable.transportUrl == null && reusableAddress(playable.url)
    }

    internal fun reusableAddress(url: String): Boolean {
        val target = parse(url) ?: return false
        return target.rawQuery == null && url == url.trim() && hostScope(target.host) != Scope.FORBIDDEN
    }

    internal fun allowedAddress(host: String, numeric: String): Boolean = when (hostScope(numeric)) {
        Scope.PUBLIC -> true
        Scope.LAN -> hostScope(host) == Scope.LAN
        Scope.FORBIDDEN -> false
    }

    // The receiver fetches this independently. Only share conventional public sidecar paths, never
    // arbitrary directories, signed links, embedded tracks or a private add-on transport.
    private val captionPath = Regex(
        "/(?:(?:subs|subtitles|captions)/)?(?:tt[0-9]{1,12}/(?:s[0-9]{1,3}e[0-9]{1,4}/)?)?" +
            "(?:[a-z]{2,3}(?:[-_][a-z]{4})?(?:[-_](?:[a-z]{2}|[0-9]{3}))?|captions|subtitles)" +
            "(?:[.-](?:forced|sdh|cc))?[.]vtt",
        RegexOption.IGNORE_CASE,
    )

    internal fun permittedCaption(playable: Playable, selectedKey: String?): String? {
        if (selectedKey == null || playable.isLive || playable.communityJsTransport || !playable.providerIsCurrent() ||
            !isCastable(playable)) return null
        val candidates = playable.externalSubtitleTracks.ifEmpty {
            playable.externalSubtitles.map { ExternalSubtitle(it) }
        }
        val track = candidates.singleOrNull { SubtitleTimingMemory.addonSubtitleKey(it.url) == selectedKey }
            ?: return null
        if (track.headers.isNotEmpty() || track.url != track.url.trim()) return null
        val url = parse(track.url) ?: return null
        val media = parse(playable.url) ?: return null
        val host = url.host.lowercase()
        if (media.rawQuery != null || playable.url != playable.url.trim() ||
            !media.scheme.equals("https", true) || !url.scheme.equals("https", true) ||
            !media.host.equals(host, true) || (media.port != -1 && media.port != 443) ||
            (url.port != -1 && url.port != 443) || url.rawQuery != null || !captionPath.matches(url.rawPath)) return null
        if (host.last() !in 'a'..'z' || host.endsWith(".lan") || host.endsWith(".home") ||
            host.endsWith(".arpa") || host.endsWith(".ts.net") || host.endsWith(".corp") ||
            host.endsWith(".private") || host.endsWith(".localdomain") || host.endsWith(".onion") ||
            host.split('.').any { it.startsWith("xn--") } || hostScope(host) != Scope.PUBLIC) return null
        return track.url
    }

    /** Receiver URL policy only. A selected streaming server is required by the torrent branch above. */
    fun isRemoteHttpUrl(url: String): Boolean {
        val media = parse(url) ?: return false
        return when (hostScope(media.host)) {
            Scope.PUBLIC, Scope.LAN -> true
            Scope.FORBIDDEN -> false
        }
    }

    private enum class Scope { PUBLIC, LAN, FORBIDDEN }
    private fun parse(raw: String): URI? = runCatching { URI(raw.trim()) }.getOrNull()?.takeIf {
        it.scheme?.lowercase() in setOf("http", "https") && !it.host.isNullOrBlank()
            && it.rawUserInfo == null && it.fragment == null && (it.port == -1 || it.port in 1..65535)
    }

    private fun hostScope(raw: String): Scope {
        val host = raw.lowercase().removePrefix("[").removeSuffix("]").trimEnd('.')
        if (host.isBlank() || '%' in host || host == "localhost" || host.endsWith(".localhost")
            || host == "metadata.google.internal" || host.endsWith(".metadata.google.internal")
            || host == "instance-data.ec2.internal") return Scope.FORBIDDEN
        if (':' in host) {
            val bytes = runCatching { java.net.InetAddress.getByName(host).address }.getOrNull() ?: return Scope.FORBIDDEN
            if (bytes.size == 4) return ipv4Scope(bytes.map { it.toInt() and 255 })
            val b = bytes.map { it.toInt() and 255 }
            if (b.size != 16 || b.take(15).all { it == 0 } && b[15] <= 1) return Scope.FORBIDDEN
            if (b[0] == 255 || b[0] == 254 && b[1] and 192 == 128) return Scope.FORBIDDEN
            if (b.take(4) in listOf(listOf(253,0,14,194), listOf(253,32,0,206)) && b.subList(4,14).all { it == 0 } && b[14] == 2 && b[15] == 84) return Scope.FORBIDDEN
            if (b[0] and 254 == 252) return Scope.LAN
            if (b.take(12).all { it == 0 } || b.take(4) == listOf(0, 100, 255, 155)) return Scope.FORBIDDEN
            return Scope.PUBLIC
        }
        val parts = host.split('.')
        if (parts.size == 4 && parts.all { it.isNotEmpty() && it.all(Char::isDigit) }) {
            if (parts.any { it.length > 1 && it.startsWith('0') }) return Scope.FORBIDDEN
            val octets = parts.map { it.toIntOrNull() ?: return Scope.FORBIDDEN }
            if (octets.any { it !in 0..255 }) return Scope.FORBIDDEN
            return ipv4Scope(octets)
        }
        if (host.all { it.isDigit() || it == '.' } || host.startsWith("0x")) return Scope.FORBIDDEN
        if ('.' !in host || host.endsWith(".local") || host.endsWith(".internal")) return Scope.LAN
        return Scope.PUBLIC
    }
    private fun ipv4Scope(b: List<Int>): Scope {
        val a = b[0]; val second = b[1]
        if (b == listOf(168,63,129,16) || b == listOf(100,100,100,200)) return Scope.FORBIDDEN
        if (a == 0 || a == 127 || a >= 224 || a == 169 && second == 254) return Scope.FORBIDDEN
        if (a == 10 || a == 172 && second in 16..31 || a == 192 && second == 168 || a == 100 && second in 64..127) return Scope.LAN
        if (a == 198 && second in 18..19) return Scope.FORBIDDEN
        return Scope.PUBLIC
    }

    /// The lower-cased host of [url], or null when it cannot be parsed.
    fun hostOf(url: String): String? =
        runCatching { URI(url.trim()).host }.getOrNull()?.lowercase()?.takeIf { it.isNotBlank() }

    /** The hash/file endpoint has no extension; use its original resolver-owned file metadata. */
    fun receiverContentType(playable: Playable): String? {
        val route = playable.streamingServerRoute
        if (playable.isTorrent && route?.permits(playable.url) == true)
            return route.contentType ?: "application/octet-stream"
        return contentType(playable.url)
    }

    /** A missing extension requires metadata from the explicit sender preflight. */
    fun contentType(url: String): String? {
        val path = pathOf(url)
        return when {
            path.endsWith(".m3u8", ignoreCase = true) -> "application/x-mpegURL"
            path.endsWith(".mpd", ignoreCase = true) -> "application/dash+xml"
            path.endsWith(".webm", ignoreCase = true) -> "video/webm"
            path.endsWith(".mkv", ignoreCase = true) -> "video/x-matroska"
            path.endsWith(".mov", ignoreCase = true) -> "video/quicktime"
            path.endsWith(".m4v", true) || path.endsWith(".mp4", true) -> "video/mp4"
            else -> null
        }
    }

    /// A best-effort content-type for a sidecar subtitle track. The Default Media Receiver renders WebVTT
    /// natively; other formats are typed correctly for a custom receiver but may not display on the default
    /// one (the same practical limit AirPlay hits with non-WebVTT sidecars).
    fun subtitleContentType(url: String): String {
        val path = pathOf(url)
        return when {
            path.endsWith(".srt", ignoreCase = true) -> "application/x-subrip"
            path.endsWith(".ttml", ignoreCase = true) || path.endsWith(".dfxp", ignoreCase = true) -> "application/ttml+xml"
            path.endsWith(".ssa", ignoreCase = true) || path.endsWith(".ass", ignoreCase = true) -> "text/x-ssa"
            else -> "text/vtt"
        }
    }

    private fun pathOf(url: String): String =
        runCatching { URI(url.trim()).path }.getOrNull().orEmpty()

}
