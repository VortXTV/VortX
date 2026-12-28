package com.vortx.android.iptv

import com.vortx.android.communityjs.CommunityJsHttpPolicy
import com.vortx.android.engine.OHJson
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.player.warm.SourceWarmer
import java.net.URI
import java.util.Locale
import okhttp3.Headers
import org.json.JSONException
import org.json.JSONObject

private val caps = setOf("maxconnections", "maxstreams", "maxconcurrentstreams", "maxconcurrentconnections",
    "maxsimultaneousstreams", "connectionlimit", "streamlimit", "concurrentstreamlimit", "concurrentstreams")
private val used = setOf("activecons", "activeconnections", "activestreams")
private val scopes = setOf("behaviorhints", "limits", "userinfo")
private fun String.normalized() = lowercase(Locale.ROOT).replace("_", "").replace("-", "")

/** Providers may split a cap and a single account's usage across several objects.
 * Join declarations first, subtract once, then apply the local four-pane ceiling. */
internal class WallAllowance(private val maximum: Int = Int.MAX_VALUE, private val active: Int = 0) {
    val remaining get() = (maximum - active).coerceIn(0, 4)
    val declared get() = maximum != Int.MAX_VALUE || active > 0
    fun intersect(other: WallAllowance) = WallAllowance(minOf(maximum, other.maximum), maxOf(active, other.active))
}

private val denied = WallAllowance(0)

internal fun Headers.wallAllowance(): WallAllowance? {
    var result: WallAllowance? = null
    for ((key, value) in this) {
        val name = key.normalized().removePrefix("x")
        if (name !in caps && name !in used) continue
        val number = value.trim().toIntOrNull()?.takeIf { it >= 0 } ?: return denied
        val part = if (name in used) WallAllowance(active = number) else WallAllowance(number)
        result = result?.intersect(part) ?: part
    }
    return result
}

private val positiveRights = LiveAccessFlags.grants + setOf("allowmultiview", "multiviewallowed", "allowed", "multiview")
private val protection = LiveAccessFlags.restrictions + "drm"

internal fun Headers.permitsWall(): Boolean = all { (key, value) ->
    when (key.normalized().removePrefix("x")) {
        in positiveRights -> value.trim().equals("true", ignoreCase = true)
        in protection -> value.trim().equals("false", ignoreCase = true)
        else -> true
    }
}

private fun JSONObject.allowance(depth: Int = 0, countsOnly: Boolean = false): WallAllowance {
    var result = WallAllowance()
    for (key in keys()) when (key.normalized()) {
        in caps -> {
            val limit = opt(key).toString().toIntOrNull() ?: return denied
            if (limit <= 0) return denied
            result = result.intersect(WallAllowance(limit))
        }
        in used -> {
            val count = opt(key).toString().toIntOrNull() ?: return denied
            if (count < 0) return denied
            result = result.intersect(WallAllowance(active = count))
        }
        in positiveRights -> if (!countsOnly && opt(key) != true) return denied
        in protection -> if (!countsOnly && opt(key) != false) return denied
        in scopes, "rights", "permissions" -> {
            if (depth >= 3) return denied
            result = result.intersect(optJSONObject(key)?.allowance(depth + 1, countsOnly) ?: return denied)
        }
    }
    return result
}

private fun InstalledAddon.allowance(): WallAllowance = try {
    val raw = JSONObject(rawDescriptorJson)
    val manifest = raw.getJSONObject("manifest")
    var result = raw.allowance().intersect(manifest.allowance())
    for (field in listOf("catalogs", "resources")) {
        val entries = manifest.optJSONArray(field) ?: continue
        for (index in 0 until entries.length()) {
            val entry = entries.optJSONObject(index) ?: continue
            if (field == "catalogs" && entry.optString("type") !in setOf("tv", "channel", "channels", "live", "linear", "iptv")) continue
            if (field == "resources" && entry.optString("name") != "stream") continue
            result = result.intersect(entry.allowance())
        }
    }
    result
} catch (_: JSONException) { denied }

/** Preserve the real board projection, including hidden groups, aliases and ambiguous installations. */
internal fun multiviewStations(rows: List<Catalog>, board: LiveStationBoard, installed: List<InstalledAddon>): List<WallStation> {
    val limits = installed.associate { it.transportUrl to it.allowance() }
    return LiveBackupIndex(rows, board, installed).choices.mapNotNull { choice ->
        val channel = choice.listing.channel
        val budget = limits[channel.addonBase]?.takeIf { it.remaining > 0 } ?: return@mapNotNull null
        val request = wallStreamRequest(channel) ?: return@mapNotNull null
        WallStation(choice, guideDigest(URI(request).host.lowercase(Locale.ROOT)), budget)
    }
}

private val safeStationId = Regex("[A-Za-z0-9_:@.-]{1,512}")
private val command = Regex(
    """(?i)(?:^|[/?.&=_:-])(?:movie|series|vod|timeshift|catch-?up|archive|replay|command|cmd|action|resolve|unlock|unrestrict|download|magnet|torrent|nzb|usenet|acestream|license|drm|plugin|exec|proxy|redirect)(?:$|[/?.&=_:-])"""
)

private fun publicLocation(raw: String): URI? {
    if (raw.length !in 1..8192 || '\\' in raw || raw.any { it.isISOControl() || it.isWhitespace() }) return null
    val uri = try { URI(raw) } catch (_: Exception) { return null }
    val host = uri.host?.lowercase(Locale.ROOT) ?: return null
    if (!raw.startsWith("https://") || uri.rawUserInfo != null || uri.rawFragment != null ||
        uri.port !in setOf(-1, 443) || '.' !in host || host.endsWith('.') ||
        listOf(".local", ".localhost", ".internal", ".home.arpa", ".lan").any(host::endsWith) ||
        CommunityJsHttpPolicy.admit(raw) == null) return null
    val decoded = host + uri.path + "?" + uri.query.orEmpty()
    if ("://" in decoded || uri.query.orEmpty().split('&', ';').any {
            it.substringBefore('=').lowercase(Locale.ROOT) in setOf("url", "uri", "target", "redirect_uri", "destination")
        }) return null
    if ('%' in decoded || '\\' in decoded || decoded.any(Char::isISOControl) || command.containsMatchIn(decoded) ||
        SourceWarmer.mentionsDebrid(decoded) || uri.path.split('/').any { it == ".." || it == "." }) return null
    return uri
}

internal fun wallStreamRequest(channel: LiveGuideChannel): String? {
    val base = publicLocation(channel.addonBase) ?: return null
    if (base.rawQuery != null || !channel.addonBase.endsWith("/manifest.json") ||
        channel.type !in setOf("tv", "channel") || !safeStationId.matches(channel.id) ||
        channel.id == "." || channel.id == "..") return null
    val request = channel.addonBase.removeSuffix("manifest.json") + "stream/" + channel.type + "/" + channel.id + ".json"
    return request.takeIf { publicLocation(it) != null }
}

/** Ignore expiring query credentials when checking if a channel is already playing. */
internal fun wallLocation(raw: String): String {
    val uri = URI(raw)
    return guideDigest(uri.host.orEmpty().lowercase(Locale.ROOT) + "/" + uri.path)
}

internal fun wallMediaUrl(raw: String, playlist: Boolean): Boolean {
    val uri = publicLocation(raw) ?: return false
    val extension = uri.path.substringAfterLast('.', "").lowercase(Locale.ROOT)
    return if (playlist) extension == "m3u8" else extension == "ts"
}

/** An explicit account refusal can revoke other panes even if no stream was returned. */
internal class WallDelivery(val url: String?, val allowance: WallAllowance) {
    constructor(url: String, limit: Int) : this(url, WallAllowance(limit))
    val limit get() = allowance.remaining
}

private val incompatibleClaim = Regex(
    """(?i)(?:\[(?:rd|ad|pm|tb|ed)\+?]|\b(?:debrid|torrent|bittorrent|magnet|usenet|nzb|drm|protected|encrypted|widevine|playready|fairplay|acestream)\b)"""
)

private val rowFields = setOf("url", "name", "title", "description", "type", "id", "live", "islive", "quality")
private val hintFields = setOf("notwebready", "bingegroup", "islive", "live")

private fun JSONObject.directFields(allowed: Set<String>, channel: LiveGuideChannel, nested: Boolean = false): Boolean {
    val seen = hashSetOf<String>()
    for (key in keys()) {
        val name = key.normalized()
        if (!seen.add(name)) return false
        when {
            name in caps || name in used -> continue
            name in scopes && !nested -> if (optJSONObject(key)?.directFields(
                    if (name == "behaviorhints") hintFields else emptySet(), channel, true) != true) return false
            name !in allowed -> return false
            name == "live" || name == "islive" -> if (opt(key) != true) return false
            name == "type" -> if (opt(key) != channel.type) return false
            name == "id" -> if (opt(key) != channel.id) return false
            name in setOf("cachemaxage", "stalerevalidate", "staleerror") -> if (opt(key) !is Number) return false
            name == "notwebready" -> if (opt(key) !is Boolean) return false
            name != "streams" -> {
                val text = opt(key) as? String ?: return false
                if (SourceWarmer.mentionsDebrid(text) || incompatibleClaim.containsMatchIn(text)) return false
            }
        }
    }
    return true
}

/** Inspect the exact raw reply before general source projection can discard protection or command fields. */
internal fun wallDelivery(body: String, channel: LiveGuideChannel, current: () -> Boolean): WallDelivery? {
    if (!current() || body.length > 256 * 1024) return null
    return try {
        // Android JSONObject alone accepts trailing data and collapses duplicate fields.
        OHJson.Obj(body.toByteArray())
        val root = JSONObject(body)
        // Limits still bind active panes when the response cannot authorise another decoder.
        var combined = root.allowance(countsOnly = true)
        val rows = root.optJSONArray("streams")
        if (rows != null) for (index in 0 until rows.length()) {
            val fields = rows.optJSONObject(index) ?: continue
            combined = combined.intersect(fields.allowance(countsOnly = true))
        }
        val direct = root.directFields(setOf("streams", "id", "type", "live", "islive", "cachemaxage",
            "stalerevalidate", "staleerror"), channel)
        val row = if (direct && rows != null && rows.length() == 1)
            rows.optJSONObject(0)?.takeIf { it.directFields(rowFields, channel) } else null
        val url = (row?.opt("url") as? String)?.takeIf { combined.remaining > 0 && wallMediaUrl(it, true) }
        if (!current() || (url == null && !combined.declared)) null else WallDelivery(url, combined)
    } catch (_: Exception) { null }
}

private val bandwidth = Regex("""(?:^|,)BANDWIDTH=[1-9][0-9]{0,9}(?:,|$)""")
private val seconds = Regex("""[0-9]+(?:\.[0-9]+)?""")

/** Applied to every loaded HLS playlist, including variant changes and live window refreshes. */
internal fun clearLivePlaylist(body: String): Boolean {
    if (body.length > 512 * 1024) return false
    val lines = body.removePrefix("\uFEFF").lineSequence().map(String::trim).filter(String::isNotEmpty).iterator()
    if (!lines.hasNext() || lines.next() != "#EXTM3U") return false
    var master: Boolean? = null
    var duration = false
    var pending = false
    for (line in lines) when {
        line.startsWith("#EXT-X-KEY", true) || line.startsWith("#EXT-X-SESSION-KEY", true) ||
            line.startsWith("#EXT-X-ENDLIST", true) || line.startsWith("#EXT-X-CONTENT-STEERING", true) ||
            line.startsWith("#EXT-X-MAP", true) || line.startsWith("#EXT-X-BYTERANGE", true) ||
            line.startsWith("#EXT-X-PLAYLIST-TYPE", true) && !line.equals("#EXT-X-PLAYLIST-TYPE:EVENT", true) -> return false
        line.startsWith("#EXT-X-STREAM-INF:") -> {
            if (pending || master == false || !bandwidth.containsMatchIn(line.substringAfter(':'))) return false
            master = true
            pending = true
        }
        line.startsWith("#EXT-X-TARGETDURATION:") -> {
            if (duration || (line.substringAfter(':').toIntOrNull() ?: 0) <= 0) return false
            duration = true
        }
        line.startsWith("#EXTINF:") -> {
            val length = line.substringAfter(':').substringBefore(',')
            if (pending || master == true || ',' !in line || !seconds.matches(length) ||
                length.toDoubleOrNull()?.let { it.isFinite() && it > 0.0 } != true) return false
            master = false
            pending = true
        }
        !line.startsWith("#") -> {
            if (!pending || master == null) return false
            val uri = try { URI(line) } catch (_: Exception) { return false }
            if (uri.isAbsolute) {
                if (!wallMediaUrl(line, master)) return false
            } else {
                if (uri.rawAuthority != null || uri.rawFragment != null || command.containsMatchIn(uri.path) ||
                    !uri.path.endsWith(if (master) ".m3u8" else ".ts", ignoreCase = true)) return false
            }
            pending = false
        }
    }
    return !pending && master != null && duration != master
}
