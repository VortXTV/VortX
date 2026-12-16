package com.vortx.android.downloads

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHttp
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerResolve
import com.vortx.android.mediaserver.MediaServerOriginal
import com.vortx.android.mediaserver.PlexDownloadPart
import com.vortx.android.mediaserver.accessHeaders
import com.vortx.android.mediaserver.serverItemGuid
import com.vortx.android.mediaserver.validServerField
import com.vortx.android.mediaserver.singleServerPart
import com.vortx.android.model.ServerOriginalReference
import java.io.IOException
import java.net.URI
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject

internal class ServerDownloadDenied(val status: Int) : IllegalStateException()

/** Kept in the active grant. Only the opaque owner and edition reference are persisted. */
internal data class ServerOriginalFile(
    val item: String,
    val version: String,
    val bytes: Long,
    val container: String,
    val season: Int?,
    val episode: Int?,
    val kind: MediaServerKind = MediaServerKind.JELLYFIN,
    val source: String = item,
    val count: Int = 1,
    val ticks: Long? = null,
    val plex: PlexDownloadPart? = null,
) {
    override fun toString() = "ServerOriginalFile"

    companion object {
        private val embyId = Regex("[1-9][0-9]{0,18}")
        private val formats = setOf("mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "wmv")

        fun selected(original: MediaServerOriginal, season: Int?, episode: Int?): ServerOriginalFile? {
            val hit = original.hit
            val config = original.config
            val plex = original.plex
            if (hit.serverId != config.id || hit.kind != config.kind || hit.partCount != 1 ||
                hit.type != (if (episode == null) "movie" else "episode") || !original.current()) return null
            if (plex == null && (hit.canDownload != true || hit.mediaSourceId != hit.editionId ||
                    hit.partId != hit.editionId)) return null
            return ServerOriginalFile(hit.itemId, plex?.key ?: hit.itemVersion ?: return null,
                hit.sizeBytes ?: return null, hit.container?.lowercase() ?: return null, season, episode,
                hit.kind, hit.editionId ?: return null, hit.mediaSourceCount ?: return null, hit.durationTicks, plex)
                .takeIf { it.supported(config) }
        }
    }

    fun supported(config: MediaServerConfig): Boolean {
        if (config.kind != kind || !validServerField(config.apiKey) || version.isBlank() || version.length > 256 ||
            bytes !in 1..Long.MAX_VALUE / 2 || container !in formats || count !in 1..32 ||
            MediaServerResolve.normalizedBase(config.baseUrl) == null ||
            !((season == null && episode == null) || (season != null && season >= 0 && episode != null && episode > 0))) return false
        return when (kind) {
            MediaServerKind.JELLYFIN -> plex == null && serverItemGuid.matches(config.userId) &&
                serverItemGuid.matches(item) && serverItemGuid.matches(source) &&
                (if (count == 1) item == source else (ticks ?: 0) > 0)
            MediaServerKind.EMBY -> plex == null && count == 1 && item == source &&
                listOf(config.userId, item).all { embyId.matches(it) || serverItemGuid.matches(it) }
            MediaServerKind.PLEX -> plex != null && plex.item == item && plex.media == source &&
                plex.key == version && plex.bytes == bytes && plex.container == container && plex.count == count &&
                config.urls.ifEmpty { listOf(config.baseUrl) }.any { MediaServerResolve.normalizedBase(it) == plex.base }
        }
    }

    fun reference(owner: String, config: MediaServerConfig): ServerOriginalReference {
        // Preserve existing single-file Jellyfin references across upgrades and token rotation.
        val identity = ServerDownloads.digest("original", config.id.toString(), config.baseUrl, config.userId, item, version,
            bytes.toString(), container, season.toString(), episode.toString())
        val edition = if (kind == MediaServerKind.JELLYFIN && count == 1) identity else
            ServerDownloads.digest("original-v2", identity, kind.wire, source, ticks.toString(),
                plex?.base.orEmpty(), plex?.durationMs.toString())
        return ServerOriginalReference(owner, edition)
    }

    private fun base(config: MediaServerConfig): okhttp3.HttpUrl {
        require(supported(config))
        val raw = plex?.base ?: requireNotNull(MediaServerResolve.normalizedBase(config.baseUrl))
        val base = raw.toHttpUrl()
        // A proxy can host several installations on the same origin.
        require((URI(raw).rawPath.ifEmpty { "/" } == base.encodedPath) &&
            base.pathSegments.none { '/' in it || '\\' in it || '%' in it })
        return base
    }

    /** A network interceptor runs again for implicit follow-ups, including intermediary retries. */
    fun oneOpen(current: () -> Boolean): OkHttpClient {
        val opened = AtomicBoolean()
        return MediaServerHttp.client.newBuilder().addNetworkInterceptor { chain ->
            if (!opened.compareAndSet(false, true) || !current()) throw IOException("Server download retired")
            chain.proceed(chain.request())
        }.build()
    }

    private fun headers(config: MediaServerConfig): Map<String, String> =
        if (kind == MediaServerKind.PLEX) mapOf("X-Plex-Token" to config.apiKey, "Accept" to "application/json")
        else config.accessHeaders()

    fun request(config: MediaServerConfig, offset: Long): Request {
        // PMS documents authorisation on a complete download request. Do not infer it from a range.
        require(offset in 0 until bytes && (plex == null || offset == 0L))
        val builder = base(config).newBuilder()
        if (plex != null) {
            builder.addPathSegments(plex.key.drop(1)).addQueryParameter("download", "1")
        } else {
            builder.addPathSegment("Items").addPathSegment(source).addPathSegment("Download")
        }
        return Request.Builder().url(builder.build())
            .apply { headers(config).filterKeys { it != "Accept" }.forEach { (name, value) -> header(name, value) } }
            .header("Accept-Encoding", "identity")
            .apply { if (offset > 0) header("Range", "bytes=$offset-") }
            .build()
    }

    private fun JSONObject.number(key: String): Long? = when (val value = opt(key)) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }

    fun matches(data: JSONObject, requested: String = item): Boolean {
        if (requested != item && requested != source) return false
        if (plex != null) return requested == item && plex.matches(data, season, episode)
        val etag = data.opt("Etag") as? String ?: return false
        if (data.opt("Id") != requested || data.opt("CanDownload") != true || etag.isBlank() || etag.length > 256 ||
            requested == item && etag != version || !data.singleServerPart() ||
            data.has("PlayAccess") && data.opt("PlayAccess") != "Full" ||
            data.has("SupportsDirectPlay") && data.opt("SupportsDirectPlay") != true ||
            data.has("IsFolder") && data.opt("IsFolder") != false ||
            data.has("PartCount") && data.number("PartCount") != 1L) return false
        if (episode == null) {
            if (data.opt("Type") != "Movie") return false
        } else if (data.opt("Type") != "Episode" || data.number("ParentIndexNumber") != season?.toLong() ||
            data.number("IndexNumber") != episode.toLong() ||
            data.has("IndexNumberEnd") && data.number("IndexNumberEnd") != episode.toLong()) return false
        val sources = data.optJSONArray("MediaSources") ?: return false
        if (sources.length() !in 1..32 || requested == item && sources.length() != count ||
            data.has("MediaSourceCount") && data.number("MediaSourceCount") != sources.length().toLong()) return false
        val ids = mutableSetOf<String>()
        var match: JSONObject? = null
        for (index in 0 until sources.length()) {
            val file = sources.optJSONObject(index) ?: return false
            val id = file.opt("Id") as? String ?: return false
            if ((count > 1 && !serverItemGuid.matches(id)) || !ids.add(id.lowercase().replace("-", ""))) return false
            if (id == source) match = file
        }
        val selected = match ?: return false
        return selected.singleServerPart() && selected.number("Size") == bytes &&
            (ticks == null || selected.number("RunTimeTicks") == ticks) &&
            (!selected.has("SupportsDirectPlay") || selected.opt("SupportsDirectPlay") == true) &&
            (!selected.has("RequiresOpening") || selected.opt("RequiresOpening") == false) &&
            (!selected.has("RequiresClosing") || selected.opt("RequiresClosing") == false) &&
            (selected.opt("Container") as? String)?.lowercase() == container &&
            (!selected.has("CanDownload") || selected.opt("CanDownload") == true) &&
            (!selected.has("PartCount") || selected.number("PartCount") == 1L)
    }

    fun verificationUrl(config: MediaServerConfig, requested: String = item): okhttp3.HttpUrl {
        require(requested == item || kind == MediaServerKind.JELLYFIN && requested == source)
        val route = base(config).newBuilder()
        return when (kind) {
            MediaServerKind.PLEX -> route.addPathSegments("library/metadata").addPathSegment(item)
            MediaServerKind.EMBY -> route.addPathSegment("Users").addPathSegment(config.userId).addPathSegment("Items")
                .addQueryParameter("Ids", item).addQueryParameter("Fields", "MediaSources")
            MediaServerKind.JELLYFIN -> route.addPathSegment("Items").addQueryParameter("Ids", requested)
                .addQueryParameter("UserId", config.userId).addQueryParameter("Fields", "MediaSources,Etag,PlayAccess,CanDownload")
        }.build()
    }

    // The group proves membership. Jellyfin's download endpoint accepts an item ID, not a source selector.
    fun verificationItems() = if (kind == MediaServerKind.JELLYFIN && source != item) listOf(item, source) else listOf(item)

    suspend fun verify(config: MediaServerConfig, current: () -> Boolean) {
        for (requested in verificationItems()) {
            val response = MediaServerHttp(oneOpen(current)).request("GET", verificationUrl(config, requested).toString(),
                headers(config), libraryCurrent = current)
            check(current())
            if (response.status == 401 || response.status == 403) throw ServerDownloadDenied(response.status)
            check(response.status == 200)
            com.vortx.android.engine.OHJson.Obj(response.body.toByteArray())
            val root = JSONObject(response.body)
            val items = if (plex == null) root.getJSONArray("Items")
                else root.getJSONObject("MediaContainer").getJSONArray("Metadata")
            check(items.length() == 1 && matches(items.getJSONObject(0), requested))
        }
    }

    /** One open only. A redirect, a full response to a resume, or a changed validator parks the transfer. */
    fun copyResponse(
        response: Response,
        offset: Long,
        prior: String?,
        current: () -> Boolean,
        begin: (String?) -> Unit,
        append: (ByteArray, Int) -> Unit,
    ) {
        check(current() && offset in 0 until bytes)
        if (response.code == 401 || response.code == 403) throw ServerDownloadDenied(response.code)
        check(response.priorResponse == null)
        if (plex != null) {
            val url = response.request.url
            check(offset == 0L && url.toString() == plex.base + plex.key + "?download=1" && response.request.method == "GET" &&
                response.request.headers.values("X-Plex-Token").singleOrNull()?.let(::validServerField) == true)
        }
        val headers = response.headers
        check(headers.values("Content-Type").size <= 1 && headers.values("ETag").size <= 1)
        val type = headers["Content-Type"]?.substringBefore(';')?.trim()?.lowercase()
        check(type == null || type == "application/octet-stream" || type.startsWith("video/"))
        val encoding = headers.values("Content-Encoding")
        check(encoding.isEmpty() || encoding == listOf("identity"))
        check(headers.values("Content-Length").singleOrNull()?.toLongOrNull() == bytes - offset)
        val validator = ServerDownloads.validator(headers.values("ETag").singleOrNull())
        if (offset > 0) {
            check(response.code == 206 && prior != null && prior == validator)
            val range = DownloadTransferPolicy.contentRangeForResume(headers.values("Content-Range").singleOrNull(), offset)
            check(range != null && range.totalBytes == bytes && range.endInclusive == bytes - 1)
        } else check(response.code == 200 && headers.values("Content-Range").isEmpty())
        check(current())
        begin(validator.takeIf { plex == null })
        val buffer = ByteArray(64 * 1024)
        var done = offset
        val input = response.body.byteStream()
        while (true) {
            check(current())
            val count = input.read(buffer)
            if (count < 0) break
            check(count > 0 && count.toLong() <= bytes - done && current())
            append(buffer, count)
            done += count
        }
        check(done == bytes && current())
    }
}
