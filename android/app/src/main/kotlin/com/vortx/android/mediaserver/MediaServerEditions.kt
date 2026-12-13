package com.vortx.android.mediaserver

import com.vortx.android.player.BingeQualityAdmission
import org.json.JSONObject

/** Never coerce a rounded JSON double, a negative or a string outside Long into a valid byte count. */
internal fun JSONObject.serverAmount(key: String): Long? {
    val raw = opt(key)
    if (raw !is Int && raw !is Long && raw !is String) return null
    return raw.toString().takeIf { it.length in 1..19 && it.all { c -> c in '0'..'9' } }
        ?.toLongOrNull()?.takeIf { it > 0L }
}

internal fun JSONObject.serverDimension(key: String): Int? =
    serverAmount(key)?.takeIf { it <= 65535 }?.toInt()

internal fun serverResolution(width: Int?, height: Int?): Int? =
    BingeQualityAdmission.decodedResolutionClass(width ?: 0, height ?: 0).takeIf { it > 0 }

// Only an absent season is eligible for the provider's existing episode-only fallback.
// A present, malformed number must not be rounded, truncated or treated as absent.
internal fun JSONObject.serverIndex(key: String): Int? =
    if (isNull(key)) null else serverAmount(key)?.takeIf { it <= Int.MAX_VALUE }?.toInt() ?: -1

private val serverIdentifier = Regex("[A-Za-z0-9_][A-Za-z0-9_-]{0,159}")

internal fun JSONObject.serverId(key: String): String? {
    val raw = opt(key)
    if (raw !is String && raw !is Int && raw !is Long) return null
    return raw.toString().takeIf { serverIdentifier.matches(it) }
}

internal fun String?.serverText(secret: String): String? =
    this?.trim()?.takeIf { value ->
        value.length in 1..180 && !value.contains(secret) &&
            value.none { it.isISOControl() || it in "/\\?#=&" }
    }

/** One reader handles one original. Incomplete sets cannot be promoted to a whole film. */
internal fun JSONObject.singleServerPart(): Boolean =
    (isNull("PartCount") || serverAmount("PartCount") == 1L) &&
        (isNull("AdditionalPartCount") || opt("AdditionalPartCount")?.toString() == "0") &&
        (isNull("HasAdditionalParts") || opt("HasAdditionalParts") == false) &&
        (isNull("AdditionalParts") || optJSONArray("AdditionalParts")?.length() == 0)

/** Identity comes from the server, never the display label, response order, or position in the list. */
internal fun orderedEditions(hits: List<MediaServerHit>, multipleItems: Boolean): List<MediaServerHit> {
    val versions = hits.sortedWith(compareBy({ it.itemId }, { it.editionId }, { it.partId }))
    return versions.mapIndexed { index, hit ->
        val label = if (versions.size > 1) listOfNotNull("Version " + (index + 1), hit.editionLabel)
            .joinToString(" · ") else hit.editionLabel
        hit.copy(editionLabel = label, hasAlternateCuts = multipleItems || versions.size > 1 ||
            (hit.mediaSourceCount ?: 0) > 1 || hit.hasAlternateCuts)
    }
}

/** Accept only a Plex original-file part route for that id. Never append the token to an arbitrary key. */
internal fun validPlexPart(key: String, partId: String): Boolean {
    val prefix = "/library/parts/$partId/"
    if (!key.startsWith(prefix)) return false
    val path = key.removePrefix(prefix).split('/')
    return path.size in 1..2 && path.all { it.length in 1..200 && it != "." && it != ".." &&
        it.all { c -> c.isLetterOrDigit() || c in "._-" } }
}
