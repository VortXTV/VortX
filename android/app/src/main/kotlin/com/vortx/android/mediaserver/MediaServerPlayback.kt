package com.vortx.android.mediaserver

import android.net.Uri
import com.vortx.android.model.PlaybackContext
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import okhttp3.Call
import okhttp3.Request
import okhttp3.Response
import java.io.IOException

/** Do not infer subscription, location, device approval or a concurrent-stream cap from a denial. */
internal enum class ServerPlaybackIssue(val message: String, val stopRetry: Boolean = true) {
    ACCESS_ENDED("Access to this file has ended. Choose another source or check with the server owner."),
    SIGN_IN("The server rejected this login. Sign in again in Media servers."),
    DENIED("The server denied playback. Ask its administrator to check your permissions."),
    PLEX_DENIED("Plex denied playback. If you’re away from home, ask the server owner to check remote access and your playback permissions."),
    DIRECT_PLAY_BANDWIDTH("Plex reported too little bandwidth to play this file directly. Choose a lower-bitrate version if available, or try again later."),
    RATE_LIMITED("The server received too many requests. Wait before trying again or choose another source."),
    UNAVAILABLE("The server is unavailable. Check your connection or choose another source.", stopRetry = false),
}

internal fun Playable.serverPlaybackIssue(): ServerPlaybackIssue? =
    (playbackLease as? MediaServerPlayback)?.issue

internal fun Playable.serverAccessEnded(): Boolean =
    (playbackLease as? MediaServerPlayback)?.active() == false

/** Conversion failures return to the original. They never authorise a second video session. */
@UnstableApi
internal class ServerReadPolicy(private val lease: MediaServerPlayback, private val conversion: JellyfinVideoRoute? = null) :
    DefaultLoadErrorHandlingPolicy() {
    override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long =
        if (conversion != null || lease.issue?.stopRetry == true || !lease.active()) C.TIME_UNSET else super.getRetryDelayMsFor(loadErrorInfo)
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
    internal val segmentReader: ServerSegmentReader? = null,
    private val progressTarget: JellyfinProgressTarget? = null,
    private val plexPartId: String? = null,
    private val textTarget: JellyfinTextTarget? = null,
    private val replaySize: Long? = null,
    internal val periods: List<PlexPeriod> = emptyList(),
    private val videoTarget: JellyfinVideoTarget? = null,
) : AutoCloseable {
    // Only a foreground resolution pairs a history context with this specific mounted file.
    @Volatile private var historyContext: PlaybackContext? = null
    internal fun bindProgress(context: PlaybackContext) {
        if (progressTarget?.matchesContext(context) == true && historyContext == null) historyContext = context
    }
    internal fun ownsProgress(context: PlaybackContext) = historyContext === context

    internal fun canCheckText(output: JellyfinOutput) = kind == MediaServerKind.JELLYFIN &&
        editionHandle != null && authorization != null && textTarget?.matches(output) == true && active()

    internal suspend fun jellyfinTextTracks(output: JellyfinOutput, read: JellyfinCaptionRead): List<JellyfinTextTrack> {
        if (!canCheckText(output) || !read.current()) return emptyList()
        return textTarget?.tracks(output, read, calls, requireNotNull(authorization), ::active).orEmpty()
    }

    internal suspend fun jellyfinTextFile(output: JellyfinOutput, read: JellyfinCaptionRead,
        track: JellyfinTextTrack): ViewerSubtitleFile.Result.Loaded? {
        if (!canCheckText(output) || !read.current()) return null
        return textTarget?.file(output, read, calls, requireNotNull(authorization), ::active, track)
    }

    private val conversion = java.util.concurrent.atomic.AtomicReference<JellyfinVideoRoute?>()
    internal fun canConvertVideo() = videoTarget?.allowed() == true && editionHandle != null &&
        authorization != null && active() && conversion.get()?.active() != true

    internal suspend fun compatibleVideo(output: JellyfinOutput, read: JellyfinCaptionRead,
        supported: (JellyfinDecoder.Input) -> Boolean = JellyfinDecoder::supported): JellyfinVideoRoute? {
        val old = conversion.get()
        if (!canConvertVideo() || !canCheckText(output) || !read.current()) return null
        val route = videoTarget?.prepare(output, read, calls, requireNotNull(authorization), ::active, supported) ?: return null
        if (conversion.compareAndSet(old, route) && read.current() && route.active()) return route
        route.close()
        return null
    }

    internal fun ownsConversion(route: JellyfinVideoRoute) = conversion.get() === route && route.active()

    @Volatile private var replayTag: String? = null
    internal fun canCheckProgress(durationMs: Long) = kind == MediaServerKind.JELLYFIN &&
        editionHandle != null && authorization != null && progressTarget?.matchesDuration(durationMs) == true && active()

    internal suspend fun checkProgress(durationMs: Long, sourceCurrent: () -> Boolean): JellyfinProgress? {
        if (!canCheckProgress(durationMs) || !sourceCurrent()) return null
        return progressTarget?.read(requireNotNull(authorization), calls) { active() && sourceCurrent() }
    }

    internal suspend fun resumeIdentity(context: PlaybackContext, durationMs: Long, preview: JellyfinProgress,
                                        current: () -> Boolean): String? {
        val mounted = { ownsProgress(context) && current() && canCheckProgress(durationMs) }
        if (!mounted()) return null
        return progressTarget?.resumeIdentity(authorization ?: return null, calls, preview,
            editionHandle ?: return null, mounted)
    }

    internal val watchServerId get() = progressTarget?.serverId

    internal suspend fun syncWatch(context: PlaybackContext, durationMs: Long, previous: Boolean?,
                                   current: () -> Boolean, local: suspend () -> JellyfinWatchMark?,
                                   apply: suspend (JellyfinWatchMark, Boolean) -> Boolean): Boolean? {
        val mounted = { ownsProgress(context) && current() && canCheckProgress(durationMs) }
        if (!mounted()) return null
        return progressTarget?.sync(requireNotNull(authorization), calls, previous, mounted, local, apply)
    }

    @Volatile private var lastIssue: ServerPlaybackIssue? = null
    val issue: ServerPlaybackIssue? get() = if (closed) null else lastIssue
    @Volatile private var closed = false
    private val retired = MutableStateFlow(false)
    private val pending = mutableMapOf<Call, Response?>()
    private var opened = false

    fun active(): Boolean {
        if (closed || retired.value) return false
        if (!current()) retire()
        return !closed && !retired.value
    }

    // A catalogue refusal can arrive while the whole remainder of the file is buffered.
    // The boundary is only a wakeup. Recheck this exact grant, including on first subscription.
    suspend fun awaitRetirement(boundary: StateFlow<Long> = MediaServerRepository.configurationBoundary) {
        combine(retired, boundary) { ended, _ -> ended || !active() }.first { it }
    }

    private fun retire(denial: ServerPlaybackIssue? = null): Boolean {
        val outstanding = synchronized(pending) {
            if (retired.value) return false
            lastIssue = when {
                denial == ServerPlaybackIssue.DIRECT_PLAY_BANDWIDTH -> denial
                opened || denial == null -> ServerPlaybackIssue.ACCESS_ENDED
                else -> denial
            }
            retired.value = true
            pending.keys.toList().also { pending.clear() }
        }
        outstanding.forEach { it.cancel() }
        conversion.getAndSet(null)?.close()
        return true
    }

    private fun report(issue: ServerPlaybackIssue?) = synchronized(pending) {
        if (!retired.value) lastIssue = issue
    }

    fun release(response: Response) {
        try { response.close() } finally {
            synchronized(pending) { pending.values.remove(response) }
        }
    }

    /** One Media3 window owns all the periods. Refuse a changed boundary before publishing an end. */
    internal fun validTimeline(count: Int, index: Int, positionMs: Long, ended: Boolean,
                               durationAt: (Int) -> Long?): Boolean {
        fun reject(): Boolean {
            retire()
            return false
        }
        if (!active() || periods.isEmpty() || count != periods.size || index !in periods.indices) return reject()
        var advertised = 0L
        var observed = 0L
        for ((i, part) in periods.withIndex()) {
            val sample = durationAt(i)
            if (sample == null && ended && i == periods.lastIndex) return reject()
            val duration = sample ?: part.durationMs
            if (duration <= 0 || duration > Long.MAX_VALUE - observed) return reject()
            advertised += part.durationMs
            observed += duration
            if (kotlin.math.abs(observed - advertised) > 1000L) return reject()
        }
        if (ended && (index != periods.lastIndex || positionMs < 0 || kotlin.math.abs(positionMs - observed) > 1000L))
            return reject()
        return active()
    }

    fun open(uri: String, position: Long, length: Long): Response {
        val part = periods.singleOrNull { it.handle == uri }
        val permitted = if (periods.isEmpty()) uri == handle else
            part != null && position in 0 until part.bytes && (length == -1L || length <= part.bytes - position)
        if (!permitted || !active() || position < 0 ||
            length != -1L && (length <= 0 || position > Long.MAX_VALUE - (length - 1))) {
            throw IOException("Invalid server playback request")
        }
        val request = Request.Builder().url(part?.target ?: target)
            .apply { authorization?.let { header("Authorization", it) } }
            .apply {
                if (replaySize != null) {
                    header("Cache-Control", "no-cache")
                    replayTag?.let { header("If-Match", it) }
                }
            }
            .header("Accept-Encoding", "identity")
            .apply {
                if (position > 0 || length != -1L) {
                    val end = if (length == -1L) "" else (position + (length - 1)).toString()
                    header("Range", "bytes=$position-$end")
                }
            }.build()
        if (!active()) throw IOException("Server playback expired")
        val call = calls.newCall(request)
        if (replaySize != null && replayTag == null) call.timeout().timeout(10, java.util.concurrent.TimeUnit.SECONDS)
        synchronized(pending) {
            if (retired.value) throw IOException("Server playback expired")
            pending[call] = null
        }
        val response = try {
            if (!active()) throw IOException("Server playback expired")
            call.execute()
        } catch (failure: Throwable) {
            synchronized(pending) { pending.remove(call) }
            if (failure is IOException && active() && !call.isCanceled()) report(ServerPlaybackIssue.UNAVAILABLE)
            throw failure
        }
        try {
            if (!active()) throw IOException("Server playback expired")
            // PMS documents 509 only for GET /library/parts/{partId}/{changestamp}/{filename}.
            // A 503 on this route has several meanings. Neither status proves a session cap.
            val boundPart = part?.id ?: plexPartId
            if (response.code == 509 && kind == MediaServerKind.PLEX && boundPart != null &&
                response.priorResponse == null && response.request.url == request.url &&
                request.url.queryParameterNames == setOf("X-Plex-Token") &&
                PLEX_PART.find(request.url.encodedPath)?.groupValues?.get(1) == boundPart) {
                retire(ServerPlaybackIssue.DIRECT_PLAY_BANDWIDTH)
                throw IOException("Direct play bandwidth unavailable")
            }
            if (response.code == 401 || response.code == 403) {
                val denial = when {
                    response.code == 401 -> ServerPlaybackIssue.SIGN_IN
                    kind == MediaServerKind.PLEX -> ServerPlaybackIssue.PLEX_DENIED
                    else -> ServerPlaybackIssue.DENIED
                }
                if (retire(denial) && !closed && current()) refusal(response.code)
                throw IOException("Server playback denied")
            }
            report(when (response.code) {
                429 -> ServerPlaybackIssue.RATE_LIMITED
                in 500..599 -> ServerPlaybackIssue.UNAVAILABLE
                else -> null
            })
            if (part != null && (response.priorResponse != null || response.request.url != request.url ||
                    response.code in 200..299 && !part.accepts(response, position, length))) {
                retire()
                throw IOException("Plex part changed. Reload sources.")
            }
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
            synchronized(pending) {
                if (retired.value) throw IOException("Server playback expired")
                if (replaySize != null) {
                    // The initial bounded metadata read and every later seek must be the same original.
                    val tag = response.headers.values("ETag").singleOrNull()
                    val last = if (length == -1L) replaySize - 1 else minOf(position + (length - 1), replaySize - 1)
                    val range = response.headers.values("Content-Range")
                    val exact = if (response.code == 206) range == listOf("bytes $position-$last/$replaySize")
                        else range.isEmpty() && length == -1L && position == 0L
                    if (tag == null || !STRONG_TAG.matches(tag) || replayTag != null && replayTag != tag ||
                        !exact || last < position || response.body.contentLength() != last - position + 1 ||
                        response.headers.values("Content-Encoding").any { !it.equals("identity", true) }) {
                        throw IOException("Recording changed or unavailable")
                    }
                    replayTag = tag
                }
                opened = true
                pending[call] = response
            }
            return response
        } catch (error: Throwable) {
            synchronized(pending) { pending.remove(call) }
            response.close()
            throw error
        }
    }

    fun read(input: java.io.InputStream, buffer: ByteArray, offset: Int, size: Int): Int {
        if (!active()) throw IOException("Server playback expired")
        val count = input.read(buffer, offset, size)
        if (!active()) throw IOException("Server playback expired")
        return count
    }

    override fun close() {
        closed = true
        retire()
    }

    private companion object {
        val PLEX_PART = Regex("""/library/parts/([0-9]+)/[0-9]+/[^/]+$""")
        val STRONG_TAG = Regex("\"[!#-~]{1,128}\"")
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
        try { lease.release(prior) } finally { transferEnded() }
    }
}
