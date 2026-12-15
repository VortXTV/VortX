package com.vortx.android.downloads

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHttp
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerResolve
import com.vortx.android.mediaserver.accessHeaders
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

/** Only an unambiguous single Jellyfin original has a verified, separately authorised route. */
internal data class ServerOriginalFile(
    val item: String,
    val version: String,
    val bytes: Long,
    val container: String,
    val season: Int?,
    val episode: Int?,
) {
    override fun toString() = "ServerOriginalFile"

    private companion object {
        val guid = Regex("[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
        val formats = setOf("mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "wmv")
    }

    fun supported(config: MediaServerConfig): Boolean =
        config.kind == MediaServerKind.JELLYFIN && guid.matches(item) && guid.matches(config.userId) &&
            version.isNotBlank() && version.length <= 256 && bytes in 1..Long.MAX_VALUE / 2 &&
            container in formats && MediaServerResolve.normalizedBase(config.baseUrl) != null &&
            ((season == null && episode == null) || (season != null && season >= 0 && episode != null && episode > 0))

    fun reference(owner: String, config: MediaServerConfig) = ServerOriginalReference(owner,
        ServerDownloads.digest("original", config.id.toString(), config.baseUrl, config.userId, item, version,
            bytes.toString(), container, season.toString(), episode.toString()))

    private fun base(config: MediaServerConfig): okhttp3.HttpUrl {
        require(supported(config))
        val raw = requireNotNull(MediaServerResolve.normalizedBase(config.baseUrl))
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

    fun request(config: MediaServerConfig, offset: Long): Request {
        require(offset in 0 until bytes)
        val route = base(config).newBuilder().addPathSegment("Items").addPathSegment(item)
            .addPathSegment("Download").build()
        return Request.Builder().url(route)
            .header("Authorization", config.accessHeaders().getValue("Authorization"))
            .header("Accept-Encoding", "identity")
            .apply { if (offset > 0) header("Range", "bytes=$offset-") }
            .build()
    }

    private fun JSONObject.number(key: String): Long? = when (val value = opt(key)) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }

    fun matches(data: JSONObject): Boolean {
        if (data.opt("Id") != item || data.opt("CanDownload") != true || data.opt("Etag") != version ||
            !data.singleServerPart() || data.has("PlayAccess") && data.opt("PlayAccess") != "Full" ||
            data.has("SupportsDirectPlay") && data.opt("SupportsDirectPlay") != true ||
            data.has("IsFolder") && data.opt("IsFolder") != false ||
            data.has("PartCount") && data.number("PartCount") != 1L) return false
        if (episode == null) {
            if (data.opt("Type") != "Movie") return false
        } else if (data.opt("Type") != "Episode" || data.number("ParentIndexNumber") != season?.toLong() ||
            data.number("IndexNumber") != episode.toLong() ||
            data.has("IndexNumberEnd") && data.number("IndexNumberEnd") != episode.toLong()) return false
        val sources = data.optJSONArray("MediaSources") ?: return false
        val source = sources.takeIf { it.length() == 1 }?.optJSONObject(0) ?: return false
        return source.singleServerPart() && source.opt("Id") == item && source.number("Size") == bytes &&
            (!source.has("SupportsDirectPlay") || source.opt("SupportsDirectPlay") == true) &&
            (!source.has("RequiresOpening") || source.opt("RequiresOpening") == false) &&
            (source.opt("Container") as? String)?.lowercase() == container &&
            (!source.has("CanDownload") || source.opt("CanDownload") == true) &&
            (!source.has("PartCount") || source.number("PartCount") == 1L)
    }

    fun verificationUrl(config: MediaServerConfig) =
        base(config).newBuilder().addPathSegment("Items").addQueryParameter("Ids", item)
            .addQueryParameter("UserId", config.userId).addQueryParameter("Fields", "MediaSources,Etag,PlayAccess,CanDownload").build()

    suspend fun verify(config: MediaServerConfig, current: () -> Boolean) {
        val response = MediaServerHttp(oneOpen(current)).request("GET", verificationUrl(config).toString(),
            config.accessHeaders(), libraryCurrent = current)
        check(current())
        if (response.status == 401 || response.status == 403) throw ServerDownloadDenied(response.status)
        check(response.status == 200)
        val items = JSONObject(response.body).getJSONArray("Items")
        check(items.length() == 1 && matches(items.getJSONObject(0)))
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
        val headers = response.headers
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
        begin(validator)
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
