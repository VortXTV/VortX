package com.vortx.android.iptv

import com.vortx.android.engine.DeadlinePublicDns
import java.io.ByteArrayOutputStream
import java.net.Proxy
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request

internal interface LiveRecordInput : AutoCloseable {
    fun read(url: String, playlist: Boolean): ByteArray
}

internal fun liveRecordResponse(
    url: String, finalUrl: String, code: Int, mime: String, headers: Map<String, List<String>>, prior: Boolean, playlist: Boolean,
): Boolean {
    if (prior || code != 200 || finalUrl != url || headers.any { (key, values) ->
        key.lowercase() in setOf("set-cookie", "set-cookie2", "www-authenticate", "location", "content-range", "content-encoding") ||
            !LiveRecordRights.response(key, values)
    }) return false
    return when (mime.substringBefore(';').trim().lowercase()) {
        "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl" -> playlist
        "video/mp2t", "application/octet-stream" -> !playlist
        else -> false
    }
}

/** Same public-only DNS policy as the direct client, with no credentials, redirects, retries or proxy. */
internal class LiveRecordHttp(private val root: String, private val current: () -> Boolean) : LiveRecordInput {
    private val call = AtomicReference<Call?>()
    @Volatile private var closed = false
    private val client = OkHttpClient.Builder().dns(DeadlinePublicDns(8000)).proxy(Proxy.NO_PROXY)
        .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .callTimeout(12, TimeUnit.SECONDS).build()

    override fun read(url: String, playlist: Boolean): ByteArray {
        check(LiveRecordPlaylist.acceptsRoot(root) &&
            if (playlist) url == root else LiveRecordPlaylist.segmentUrl(root, url) == url)
        val request = Request.Builder().url(url).header("Accept-Encoding", "identity").get().build()
        val next = client.newCall(request)
        check(call.compareAndSet(null, next))
        try {
            check(!closed && current())
            next.execute().use { response ->
                check(liveRecordResponse(url, response.request.url.toString(), response.code,
                    response.header("Content-Type").orEmpty(), response.headers.toMultimap(), response.priorResponse != null, playlist))
                check(!response.cacheControl.noStore)
                val limit = if (playlist) LiveRecordPlaylist.MAX_PLAYLIST else LiveRecordMedia.MAX_SEGMENT
                val body = response.body
                val expected = body.contentLength()
                check(expected in -1L..limit.toLong())
                val result = ByteArrayOutputStream(if (expected > 0) expected.toInt() else 8192)
                val chunk = ByteArray(64 * 1024)
                val stream = body.byteStream()
                while (!closed) {
                    val count = stream.read(chunk)
                    if (count == -1) break
                    check(result.size() + count <= limit)
                    result.write(chunk, 0, count)
                }
                check(!closed && current() && result.size() > 0 && (expected < 0 || result.size().toLong() == expected))
                return result.toByteArray()
            }
        } finally {
            call.compareAndSet(next, null)
        }
    }

    override fun close() {
        closed = true
        call.get()?.cancel()
    }
}

internal enum class LiveRecordIssue { UNAVAILABLE, FULL, CHANGED, STALLED }

internal data class LiveRecordStatus(
    val bufferMs: Long = 0, val saving: Boolean = false, val conflict: Boolean = false,
    val saved: Int = 0, val problem: LiveRecordIssue? = null,
)

/** The sole network reader also feeds the decoder while paused. Never start from a stored URL. */
internal class LiveRecordRun(
    private val root: String, private val station: String, private val targetSeconds: Int,
    private val seed: LiveRecordPlaylist.Entry, private val library: LiveRecordStore,
    private val schedule: List<LiveGuideProgramme>, private val input: LiveRecordInput,
    private val clock: () -> Long = System::currentTimeMillis, private val current: () -> Boolean,
) {
    private val mutableStatus = MutableStateFlow(LiveRecordStatus())
    val status = mutableStatus.asStateFlow()
    @Volatile private var stopped = false
    private enum class Mode { SCHEDULED, MANUAL, STOP }
    private val mode = AtomicReference(Mode.SCHEDULED)

    fun save(enabled: Boolean) { mode.set(if (enabled) Mode.MANUAL else Mode.STOP) }

    fun stop() {
        stopped = true
        input.close()
    }

    suspend fun run(
        approved: Boolean, ready: suspend (LiveRecordStore.Buffer) -> Unit,
        pause: suspend (Long) -> Unit = { delay(it) },
    ) {
        var issue: LiveRecordIssue? = null
        try {
            check(approved && !stopped && current() && library.admits(station) && LiveRecordPlaylist.acceptsRoot(root))
            val saved = library.saved(clock())
            val finished = saved.mapTo(mutableSetOf()) { it.event }
            val episodes = saved.mapTo(mutableSetOf()) { it.episode }
            val needsDate = schedule.any { it.recordingDenied }
            fun eligible(entry: LiveRecordPlaylist.Entry): Boolean {
                val start = entry.broadcastMs ?: return !needsDate
                val end = start + entry.durationMs
                val covering = schedule.filter { it.startMs < end && it.endMs > start }
                return covering.isNotEmpty() && covering.first().startMs <= start && covering.last().endMs >= end &&
                    covering.all { it.mayRecord(station) } && covering.zipWithNext().all { (a, b) -> a.endMs == b.startMs }
            }
            var previous = seed
            var mounted = false
            var advanced = clock()
            var recording: LiveGuideProgramme? = null
            var manualEvent: String? = null
            fun permitted() = !stopped && current() && library.admits(station) &&
                schedule.singleOrNull { it.isOn(clock()) }?.mayRecord(station) == true

            library.buffer(station, targetSeconds).use { buffer ->
                fun finish() {
                    val show = recording ?: return
                    recording = null
                    if (!buffer.finish()) return
                    finished += checkNotNull(show.occurrence).event
                    show.recordingEpisode?.let { episodes += it }
                    mutableStatus.value = status.value.copy(saving = false, saved = status.value.saved + 1)
                }
                fun requestedStop() {
                    // Consume this stop once. The sealed event is in finished, so later schedules stay armed.
                    if (mode.compareAndSet(Mode.STOP, Mode.SCHEDULED)) {
                        manualEvent?.let(finished::add)
                        manualEvent = null
                        finish()
                    }
                }
                try {
                    while (!stopped) {
                        requestedStop()
                        currentCoroutineContext().ensureActive()
                        if (!permitted()) { issue = LiveRecordIssue.CHANGED; break }
                        if (clock() - advanced !in 0L..maxOf(15_000L, 3_000L * targetSeconds)) {
                            issue = LiveRecordIssue.STALLED
                            break
                        }
                        val body = input.read(root, true).decodeToString(throwOnInvalidSequence = true)
                        val list = checkNotNull(LiveRecordPlaylist.parse(root, body))
                        check(list.targetSeconds == targetSeconds)
                        val added = checkNotNull(list.after(previous))
                        val entries = if (mounted) added else listOf(previous) + added
                        for (entry in entries) {
                            currentCoroutineContext().ensureActive()
                            if (!permitted()) break
                            check(eligible(entry))
                            val media = input.read(entry.url, false)
                            if (!permitted()) break
                            currentCoroutineContext().ensureActive()
                            requestedStop()
                            val now = clock()
                            val broadcast = entry.broadcastMs ?: now
                            val plan = liveRecordPlan(library.rules(broadcast), schedule, station, broadcast, finished, episodes)
                            val saving = mode.get() == Mode.MANUAL
                            val selected = if (saving) recording ?: schedule.singleOrNull { it.isOn(broadcast) }
                                else plan.selected
                            if (recording != selected) {
                                finish()
                                if (selected != null) {
                                    val event = checkNotNull(selected.occurrence).event
                                    buffer.start(event, selected.recordingEpisode ?: event, now)
                                    recording = selected
                                }
                            }
                            buffer.append(entry, media)
                            manualEvent = if (saving) schedule.singleOrNull { it.isOn(broadcast) }?.occurrence?.event else null
                            advanced = clock()
                            previous = entry
                            mutableStatus.value = status.value.copy(bufferMs = buffer.durationMs, saving = buffer.recording,
                                conflict = plan.conflict || saving && plan.selected != null && selected != plan.selected)
                            if (!mounted) {
                                if (!permitted()) break
                                ready(buffer)
                                mounted = true
                            }
                        }
                        requestedStop()
                        if (!stopped) pause(targetSeconds * 500L)
                    }
                } finally {
                    // A route can close before its completed bytes have been sealed. The
                    // original storage owner still has to be active at publication.
                    if (recording != null && library.valid()) finish()
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: RecordingFull) {
            issue = LiveRecordIssue.FULL
        } catch (_: Exception) {
            if (!stopped) issue = LiveRecordIssue.UNAVAILABLE
        } finally {
            input.close()
            mutableStatus.value = status.value.copy(saving = false, problem = issue)
        }
    }
}
