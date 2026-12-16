package com.vortx.android.mediaserver

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject

internal fun JSONObject.plexDownloadDenied() = has("canDownload") && opt("canDownload") != true

/** A playback URL can identify a PMS part. Only a separate download request can authorise it. */
internal class PlexDownloadPart private constructor(
    val base: String,
    val item: String,
    val media: String,
    val part: String,
    val key: String,
    val count: Int,
    val bytes: Long,
    val durationMs: Long,
    val container: String,
) {
    override fun toString() = "PlexDownloadPart"

    companion object {
        private fun numeric(value: String?) = value?.toLongOrNull()?.let { it > 0 && it.toString() == value } == true

        fun selected(config: MediaServerConfig, hit: MediaServerHit): PlexDownloadPart? {
            val part = hit.partId ?: return null
            val media = hit.editionId ?: return null
            val count = hit.mediaSourceCount ?: return null
            val duration = hit.durationMs ?: return null
            val bytes = hit.sizeBytes ?: return null
            val container = hit.container?.lowercase() ?: return null
            if (hit.kind != MediaServerKind.PLEX || config.kind != hit.kind || hit.serverId != config.id ||
                !validServerField(config.apiKey) || hit.partCount != 1 || count !in 1..32 || hit.canDownload == false ||
                !numeric(hit.itemId) || !numeric(media) || !numeric(part) || bytes <= 0 || duration <= 0) return null
            val url = hit.streamUrl.toHttpUrlOrNull() ?: return null
            if (url.fragment != null || url.querySize != 1 ||
                url.queryParameterValues("X-Plex-Token") != listOf(config.apiKey)) return null
            val base = config.urls.ifEmpty { listOf(config.baseUrl) }.mapNotNull(MediaServerResolve::normalizedBase)
                .distinct().singleOrNull { hit.streamUrl.startsWith("$it/library/parts/") } ?: return null
            val key = hit.streamUrl.removePrefix(base).substringBefore('?')
            if (!validPlexPart(key, part) || !numeric(key.substringAfter("/library/parts/$part/").substringBefore('/')) ||
                key.substringAfterLast('/').lowercase() != "file.$container") return null
            return PlexDownloadPart(base, hit.itemId, media, part, key, count, bytes, duration, container)
        }
    }

    fun matches(data: JSONObject, season: Int?, episode: Int?): Boolean {
        if (data.serverId("ratingKey") != item || data.opt("type") != (if (episode == null) "movie" else "episode") ||
            episode != null && (data.opt("parentIndex") != season || data.opt("index") != episode) ||
            data.plexDownloadDenied()) return false
        val rows = data.optJSONArray("Media") ?: return false
        if (rows.length() != count) return false
        var selected = false
        val mediaIds = mutableSetOf<String>()
        val partIds = mutableSetOf<String>()
        for (index in 0 until count) {
            val row = rows.optJSONObject(index) ?: return false
            val id = row.serverId("id") ?: return false
            val parts = row.optJSONArray("Part") ?: return false
            if (!numeric(id) || !mediaIds.add(id) || parts.length() !in 1..32) return false
            for (offset in 0 until parts.length()) {
                val file = parts.optJSONObject(offset) ?: return false
                val partId = file.serverId("id") ?: return false
                if (!numeric(partId) || !partIds.add(partId)) return false
                // A sibling can claim this file by its key even when it declares a different ID.
                if (file.has("key") && (file.opt("key") as? String)?.startsWith("/library/parts/$partId/") != true) return false
                if (id != media) continue
                if (row.plexDownloadDenied() || file.plexDownloadDenied() ||
                    parts.length() != 1 || row.has("partCount") && row.serverAmount("partCount") != 1L ||
                    partId != part || file.opt("key") != key ||
                    file.serverAmount("size") != bytes || (file.serverAmount("duration") ?: row.serverAmount("duration")) != durationMs ||
                    ((file.opt("container") ?: row.opt("container")) as? String)?.lowercase() != container ||
                    listOf("accessible", "exists").any { file.has(it) && file.opt(it) != true && file.opt(it) != 1 }) return false
                selected = true
            }
        }
        return selected
    }
}
