package com.vortx.android.mediaserver

import java.net.URLEncoder
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONObject

/** A complete, ordered Plex edition. This value never enters a public row, a URL or a sync document. */
class PlexStack private constructor(
    private val owner: MediaServerConfig,
    private val base: String,
    private val item: String,
    private val edition: String,
    private val parts: List<Part>,
    internal val durationMs: Long,
    internal val sizeBytes: Long,
) {
    private class Part(val id: String, val key: String, val duration: Long, val size: Long)
    internal val count get() = parts.size
    internal val rowKey = parts.joinToString(",") { it.id }
    override fun toString() = "PlexStack(<private>)"

    internal fun matches(config: MediaServerConfig, hit: MediaServerHit) =
        owner == config && config.id == hit.serverId && hit.kind == MediaServerKind.PLEX &&
            hit.itemId == item && hit.editionId == edition && hit.partId == null && hit.streamUrl.isEmpty() &&
            hit.partCount == count && hit.sizeBytes == sizeBytes && hit.durationMs == durationMs && hit.hasAlternateCuts

    // Include each revision, length and boundary in order. A Plex login has no user ID in its app record.
    internal val digest by lazy {
        val identity = JSONArray(listOf("plex-stack-v1", owner.id.toString(), base, owner.userId, item, edition))
        parts.forEach { identity.put(JSONArray(listOf(it.id, it.key, it.duration, it.size))) }
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(owner.apiKey.toByteArray(), "HmacSHA256"))
        mac.doFinal(identity.toString().toByteArray()).joinToString("") {
            (it.toInt() and 255).toString(16).padStart(2, '0')
        }
    }

    internal fun mount(): List<PlexPeriod> = parts.map {
        PlexPeriod(it.id, it.duration, it.size, base + it.key + "?X-Plex-Token=" + URLEncoder.encode(owner.apiKey, "UTF-8"))
    }

    internal companion object {
        // Only progressive files with a Plex revision can occupy a period. A playlist or a disc image cannot.
        private val containers = setOf("mkv", "mp4", "mov", "m4v", "webm")
        private val original = Regex("/library/parts/[1-9][0-9]{0,18}/([1-9][0-9]{0,18})/[a-zA-Z0-9._-]+")

        fun parse(owner: MediaServerConfig, base: String, item: String, edition: String, media: JSONObject): PlexStack? {
            val source = media.optJSONArray("Part") ?: return null
            val total = media.serverAmount("duration") ?: return null
            if (owner.kind != MediaServerKind.PLEX || owner.apiKey.isBlank() || source.length() !in 2..32 ||
                base !in owner.urls.ifEmpty { listOf(owner.baseUrl) }.mapNotNull(MediaServerResolve::normalizedBase) ||
                media.has("partCount") && media.serverAmount("partCount") != source.length().toLong()) return null
            val declared = source.optJSONObject(0)?.has("index") == true
            val first = if (declared) source.optJSONObject(0)?.opt("index")?.toString()?.takeIf { it in listOf("0", "1") }
                ?.toInt() ?: return null else 0
            var duration = 0L
            var bytes = 0L
            val parts = (0 until source.length()).map { index ->
                val row = source.optJSONObject(index) ?: return null
                val id = row.serverId("id") ?: return null
                val path = row.opt("key") as? String ?: return null
                val length = row.serverAmount("duration") ?: return null
                val size = row.serverAmount("size") ?: return null
                val stamp = original.matchEntire(path)?.groupValues?.get(1)?.toLongOrNull() ?: return null
                val format = path.substringAfterLast('.').lowercase()
                if (!validPlexPart(path, id) || id.toLongOrNull() == null || stamp <= 0 || format !in containers ||
                    row.has("container") && row.opt("container")?.toString()?.lowercase() != format ||
                    media.has("container") && media.opt("container")?.toString()?.lowercase() != format ||
                    row.has("index") != declared ||
                    declared && row.opt("index").toString() != (index + first).toString() ||
                    listOf("accessible", "exists").any { row.has(it) && row.opt(it) != true && row.opt(it)?.toString() != "1" } ||
                    duration > Long.MAX_VALUE / 1000L - length || bytes > Long.MAX_VALUE - size) return null
                duration += length
                bytes += size
                Part(id, path, length, size)
            }
            if (parts.distinctBy { it.id }.size != parts.size || duration != total) return null
            return PlexStack(owner, base, item, edition, parts, duration, bytes)
        }
    }
}

/** Per-mount handles only. The player receives no address or credential. */
internal class PlexPeriod(val id: String, val durationMs: Long, val bytes: Long, val target: String) {
    val handle = "vortx-server://part/" + UUID.randomUUID()
    private var received = false
    private var tag: String? = null

    @Synchronized
    fun accepts(response: Response, start: Long, length: Long): Boolean {
        val end = if (length == -1L) bytes - 1 else start + (length - 1)
        val range = response.headers.values("Content-Range")
        val exact = if (response.code == 206) range == listOf("bytes $start-$end/$bytes")
            else response.code == 200 && range.isEmpty() && start == 0L && end == bytes - 1
        val tags = response.headers.values("ETag")
        if (!exact || response.body.contentLength() != end - start + 1 ||
            response.headers.values("Content-Encoding").any { !it.equals("identity", true) } ||
            tags.size > 1 || received && tag != tags.singleOrNull()) return false
        received = true
        tag = tags.singleOrNull()
        return true
    }

    override fun toString() = "PlexPeriod(<private>)"
}
