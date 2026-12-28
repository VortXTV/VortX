package com.vortx.android.search

import android.net.Uri
import java.net.URI
import java.net.URLDecoder
import java.util.Locale

/// A classified "Play a link" input (SD-1), the Android port of Apple's `iOSOpenLinkView.play()` +
/// `OpenLinkMagnet.parse` (iOSRootView.swift:3643-3684, 3823-3845). The sheet classifies the raw text
/// with [classifyPlayLink] and dispatches on the result: a magnet resolves through the torrent/debrid
/// path (by its info hash), a direct/debrid/usenet http(s) link plays as-is, and anything else is a clear
/// error before any resolve is attempted.
sealed interface PlayLinkTarget {
    /// A magnet link with a usable BitTorrent info hash. [name] is the magnet `dn` when present (the
    /// display name), else null.
    data class Magnet(val link: String, val infoHash: String, val name: String?) : PlayLinkTarget

    /// A direct/debrid/usenet http(s) link (already resolved by the user's service). [title] is the last
    /// path component or host, for the player title bar.
    data class Direct(val url: String, val title: String) : PlayLinkTarget

    /// Not playable. [reason] is a short user-facing message.
    data class Invalid(val reason: String) : PlayLinkTarget
}

/// Classify a raw pasted string. [directLinksOnly] mirrors Apple's `PlaybackSettings.directLinksOnly`:
/// when set, a magnet is rejected outright (the error text omits the magnet option too).
fun classifyPlayLink(raw: String, directLinksOnly: Boolean = false): PlayLinkTarget {
    val text = raw.trim()
    if (text.isEmpty()) return PlayLinkTarget.Invalid("Enter a link to play.")

    if (text.lowercase(Locale.ROOT).startsWith("magnet:")) {
        if (directLinksOnly) {
            return PlayLinkTarget.Invalid("Magnet links are turned off. Use a direct or debrid http(s) link.")
        }
        val magnet = parseMagnet(text)
            ?: return PlayLinkTarget.Invalid("That magnet link has no usable info hash.")
        return PlayLinkTarget.Magnet(link = text, infoHash = magnet.infoHash, name = magnet.name)
    }

    // Bare host/path (no scheme but looks like a domain): assume https, matching Apple.
    val candidate = if (!text.contains("://") && text.contains(".")) "https://$text" else text
    val uri = runCatching { Uri.parse(candidate) }.getOrNull()
    val scheme = uri?.scheme?.lowercase(Locale.ROOT)
    if (uri == null || (scheme != "http" && scheme != "https")) {
        val hint = if (directLinksOnly) "Not a playable link. Paste a direct or debrid http(s) link."
        else "Not a playable link. Paste an http(s) link or a magnet."
        return PlayLinkTarget.Invalid(hint)
    }
    val title = uri.lastPathSegment?.takeIf { it.isNotBlank() } ?: uri.host ?: candidate
    return PlayLinkTarget.Direct(url = candidate, title = title)
}

// These labels describe the route, never a successful lookup. Do not show names, URLs or hashes.
internal fun playLinkPreview(input: String, directLinksOnly: Boolean): String? {
    if (input.isBlank()) return null
    return when (val target = classifyPlayLink(input, directLinksOnly)) {
        is PlayLinkTarget.Magnet -> "Magnet link · Debrid or peer streaming · Cache unknown"
        is PlayLinkTarget.Direct -> directLinkPreview(target.url)
        is PlayLinkTarget.Invalid -> if (input.trimStart().startsWith("magnet:", ignoreCase = true)) target.reason else null
    }
}

// TV passes a trimmed URL directly to the player. It has neither the phone's bare-host
// normalization nor its magnet resolver.
internal fun tvDirectLink(text: String): Boolean =
    text.startsWith("http://", ignoreCase = true) || text.startsWith("https://", ignoreCase = true)

internal fun tvPlayLinkPreview(text: String): String? = when {
    tvDirectLink(text) -> directLinkPreview(text)
    text.startsWith("magnet:", ignoreCase = true) -> "Magnet link · TV needs a direct HTTP or HTTPS link"
    else -> null
}

private fun directLinkPreview(text: String): String {
    // URI is only used for optional labels. An unrecognized shape never changes playback eligibility.
    val uri = runCatching { URI(text) }.getOrNull()
    val host = uri?.host?.lowercase(Locale.ROOT).orEmpty()
    val path = uri?.path.orEmpty()
    fun matches(domain: String) = host == domain || host.endsWith(".$domain")
    return when {
        path.endsWith(".torrent", ignoreCase = true) -> "Torrent file · Opens as a direct link · Cache unknown"
        matches("real-debrid.com") -> "Direct link · Real-Debrid · Cache unknown"
        matches("alldebrid.com") -> "Direct link · AllDebrid · Cache unknown"
        matches("premiumize.me") -> "Direct link · Premiumize · Cache unknown"
        matches("torbox.app") -> "Direct link · TorBox · Cache unknown"
        path.endsWith(".m3u8", ignoreCase = true) -> "Direct link · HLS"
        text.startsWith("https:", ignoreCase = true) -> "Direct link · HTTPS"
        else -> "Direct link · HTTP"
    }
}

/// The parsed pieces of a magnet link (the ones this port uses). Trackers are intentionally not carried:
/// the pasted magnet resolves through the existing torrent/debrid path, which forms the swarm itself.
data class ParsedMagnet(val infoHash: String, val name: String?)

/// Parse a `magnet:?xt=urn:btih:...` link. Accepts a 40-char hex hash (lowercased) or a 32-char RFC 4648
/// base32 hash (decoded to hex), mirroring Apple `OpenLinkMagnet.parse`. Returns null when no usable info
/// hash is present.
fun parseMagnet(link: String): ParsedMagnet? {
    if (!link.startsWith("magnet:", ignoreCase = true)) return null
    // Android treats magnet:?xt= as opaque, so Uri.getQueryParameters throws. Decode only
    // the two fields used by Play, splitting before decoding to keep escaped separators intact.
    val query = link.substringBefore('#').substringAfter('?', "").splitToSequence('&')
    fun decoded(field: String): String? = try {
        URLDecoder.decode(field.substringAfter('='), "UTF-8")
    } catch (_: IllegalArgumentException) { null }
    val infoHash = query.filter { it.startsWith("xt=") }
        .firstNotNullOfOrNull { decoded(it)?.let(::infoHashFromXt) } ?: return null
    val name = query.firstOrNull { it.startsWith("dn=") }?.let(::decoded)?.takeIf { it.isNotBlank() }
    return ParsedMagnet(infoHash = infoHash, name = name)
}

private fun infoHashFromXt(xt: String): String? {
    val prefix = "urn:btih:"
    if (!xt.lowercase(Locale.ROOT).startsWith(prefix)) return null
    val value = xt.substring(prefix.length)
    return when {
        value.length == 40 && value.all { it.isHexDigit() } -> value.lowercase(Locale.ROOT)
        value.length == 32 -> base32ToHex(value)
        else -> null
    }
}

private fun Char.isHexDigit(): Boolean = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'

/// Decode a 32-char RFC 4648 base32 info hash to a 40-char lowercase hex string. Null on any invalid
/// character. Mirrors Apple `OpenLinkMagnet.base32ToHex`.
private fun base32ToHex(base32: String): String? {
    val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    var buffer = 0L
    var bitsLeft = 0
    val out = StringBuilder()
    for (raw in base32) {
        val idx = alphabet.indexOf(raw.uppercaseChar())
        if (idx < 0) return null
        buffer = (buffer shl 5) or idx.toLong()
        bitsLeft += 5
        if (bitsLeft >= 8) {
            bitsLeft -= 8
            val byte = ((buffer shr bitsLeft) and 0xFF).toInt()
            out.append("%02x".format(byte))
        }
    }
    return out.toString().takeIf { it.length == 40 }
}
