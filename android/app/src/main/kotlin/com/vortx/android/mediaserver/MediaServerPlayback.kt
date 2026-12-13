package com.vortx.android.mediaserver

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import com.vortx.android.model.Playable
import okhttp3.Call
import okhttp3.Request
import okhttp3.Response
import java.io.IOException

/** Do not infer subscription, location, device approval or a concurrent-stream cap from a denial. */
internal enum class ServerPlaybackIssue(val message: String, val stopRetry: Boolean = true) {
    SIGN_IN("The server rejected this login. Sign in again in Media servers."),
    DENIED("The server denied playback. Ask its administrator to check your permissions."),
    PLEX_DENIED("Plex denied playback. If you’re away from home, ask the server owner to check remote access and your playback permissions."),
    RATE_LIMITED("The server received too many requests. Wait before trying again or choose another source."),
    UNAVAILABLE("The server is unavailable. Check your connection or choose another source.", stopRetry = false),
}

internal fun Playable.serverPlaybackIssue(): ServerPlaybackIssue? =
    (playbackLease as? MediaServerPlayback)?.issue

/** Limit this policy to the private progressive reader. Other sources retain their retry policy. */
@UnstableApi
internal class ServerReadPolicy(private val lease: MediaServerPlayback) : DefaultLoadErrorHandlingPolicy() {
    override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long =
        if (lease.issue?.stopRetry == true || !lease.active()) C.TIME_UNSET else super.getRetryDelayMsFor(loadErrorInfo)
}

/** Only the local progressive reader can turn a mounted opaque handle into a request. */
internal class MediaServerPlayback(
    val handle: String,
    private val target: String,
    private val authorization: String?,
    private val current: () -> Boolean,
    private val refusal: (Int) -> Unit,
    private val calls: Call.Factory = MediaServerHttp.client,
    private val kind: MediaServerKind? = null,
    // Opaque file identity for in-process switches only. Never inferred from a title or URL.
    val editionHandle: String? = null,
    private val progressTarget: JellyfinProgressTarget? = null,
) : AutoCloseable {
    internal fun canCheckProgress(durationMs: Long) = kind == MediaServerKind.JELLYFIN &&
        editionHandle != null && authorization != null && progressTarget?.matchesDuration(durationMs) == true && active()

    internal suspend fun checkProgress(durationMs: Long, sourceCurrent: () -> Boolean): JellyfinProgress? {
        if (!canCheckProgress(durationMs) || !sourceCurrent()) return null
        return progressTarget?.read(requireNotNull(authorization), calls) { active() && sourceCurrent() }
    }

    @Volatile private var lastIssue: ServerPlaybackIssue? = null
    val issue: ServerPlaybackIssue? get() = if (closed) null else lastIssue
    @Volatile private var closed = false
    @Volatile private var pending: Call? = null
    fun active() = !closed && current()

    fun open(uri: String, position: Long, length: Long): Response {
        if (uri != handle || !active() || position < 0 ||
            length != -1L && (length <= 0 || position > Long.MAX_VALUE - (length - 1))) {
            throw IOException("Invalid server playback request")
        }
        val request = Request.Builder().url(target)
            .apply { authorization?.let { header("Authorization", it) } }
            .header("Accept-Encoding", "identity")
            .apply {
                if (position > 0 || length != -1L) {
                    val end = if (length == -1L) "" else (position + (length - 1)).toString()
                    header("Range", "bytes=$position-$end")
                }
            }.build()
        if (!active()) throw IOException("Server playback expired")
        val call = calls.newCall(request)
        pending = call
        if (!active()) { call.cancel(); throw IOException("Server playback expired") }
        val response = try {
            call.execute()
        } catch (failure: IOException) {
            if (active() && !call.isCanceled()) lastIssue = ServerPlaybackIssue.UNAVAILABLE
            throw failure
        }
        try {
            if (!active()) throw IOException("Server playback expired")
            lastIssue = when (response.code) {
                401 -> ServerPlaybackIssue.SIGN_IN
                403 -> if (kind == MediaServerKind.PLEX) ServerPlaybackIssue.PLEX_DENIED else ServerPlaybackIssue.DENIED
                429 -> ServerPlaybackIssue.RATE_LIMITED
                in 500..599 -> ServerPlaybackIssue.UNAVAILABLE
                else -> null
            }
            if (response.code == 401 || response.code == 403) refusal(response.code)
            if (response.code == 206) {
                val range = RANGE.matchEntire(response.header("Content-Range").orEmpty())
                val start = range?.groupValues?.get(1)?.toLongOrNull()
                val end = range?.groupValues?.get(2)?.toLongOrNull()
                val size = response.body.contentLength()
                if (start != position || end == null || end < position ||
                    length != -1L && end - position >= length ||
                    size >= 0 && size - 1 != end - position) throw IOException("Invalid server byte range")
            } else if (response.code != 200 || position != 0L) {
                throw IOException("Server playback unavailable (HTTP ${response.code})")
            }
            return response
        } catch (error: Throwable) { response.close(); throw error }
    }

    fun read(input: java.io.InputStream, buffer: ByteArray, offset: Int, size: Int): Int {
        if (!active()) throw IOException("Server playback expired")
        val count = input.read(buffer, offset, size)
        if (!active()) throw IOException("Server playback expired")
        return count
    }

    override fun close() {
        closed = true
        pending?.cancel()
    }

    private companion object {
        val RANGE = Regex("""bytes (\d+)-(\d+)/(?:\d+|\*)""", RegexOption.IGNORE_CASE)
    }
}

@UnstableApi
internal class MediaServerDataSource(private val lease: MediaServerPlayback) : BaseDataSource(true) {
    private var response: Response? = null
    private var uri: Uri? = null
    private var remaining = -1L

    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        if (dataSpec.httpMethod != DataSpec.HTTP_METHOD_GET || dataSpec.httpBody != null)
            throw IOException("Invalid server playback request")
        val result = lease.open(dataSpec.uri.toString(), dataSpec.position, dataSpec.length)
        response = result
        uri = dataSpec.uri
        remaining = if (dataSpec.length != -1L) dataSpec.length else result.body.contentLength()
        transferStarted(dataSpec)
        return remaining
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (!lease.active()) throw IOException("Server playback expired")
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val count = lease.read(checkNotNull(response).body.byteStream(), buffer, offset,
            if (remaining < 0) length else minOf(length.toLong(), remaining).toInt())
        if (count < 0 && remaining > 0) throw IOException("Incomplete server response")
        if (count > 0) {
            if (remaining >= 0) remaining -= count
            bytesTransferred(count)
        }
        return count
    }

    override fun getUri(): Uri? = uri
    override fun close() {
        val prior = response ?: return
        response = null
        uri = null
        try { prior.close() } finally { transferEnded() }
    }
}
