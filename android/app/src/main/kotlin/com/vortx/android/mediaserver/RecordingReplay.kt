package com.vortx.android.mediaserver

import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.model.Playable
import java.time.OffsetDateTime
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** Only the server's actual recording can establish an occurrence. Never join by guide title or inferred end. */
@ConsistentCopyVisibility
internal data class RecordedEvent private constructor(
    val id: String, private val channel: String, private val type: String, private val name: String,
    private val version: String, val startMs: Long, val endMs: Long, private val knownSize: Long?,
) {
    override fun toString() = "RecordedEvent(<private>)"

    companion object {
        private val guid = Regex("[A-Fa-f0-9]{32}|[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}")
        private fun canonicalId(value: Any?) = (value as? String)?.takeIf(guid::matches)?.replace("-", "")?.lowercase()
            ?.takeUnless { it.all { char -> char == '0' } }
        private fun time(value: Any?) = (value as? String)?.takeIf { it.length in 20..40 && it[4] == '-' }
            ?.let { runCatching { OffsetDateTime.parse(it).toInstant() }.getOrNull() }?.takeIf { it.nano == 0 }
            ?.toEpochMilli()
        private fun consistent(item: JSONObject, user: String) =
            (!item.has("UserId") || canonicalId(item.opt("UserId")) == user) &&
                (!item.has("Status") || item.opt("Status") == "Completed") &&
                listOf("IsEncrypted", "IsProtected", "IsDrm", "IsInfiniteStream", "IsRemote", "RequiresOpening",
                    "IsInProgress").all { !item.has(it) || item.opt(it) == false } &&
                listOf("Drm", "DrmInfo", "LiveStreamId", "LicenseUrl", "Encryption").all { item.isNull(it) } &&
                (!item.has("PlayAccess") || item.opt("PlayAccess") == "Full") &&
                (!item.has("SupportsDirectPlay") || item.opt("SupportsDirectPlay") == true) &&
                item.singleServerPart()

        private fun sourceSize(row: JSONObject, user: String, id: String, ticks: Long): Long? {
            val source = row.optJSONArray("MediaSources")?.takeIf { it.length() == 1 }?.optJSONObject(0) ?: return null
            if (canonicalId(source.opt("Id")) != id || !consistent(source, user) || source.opt("Protocol") != "File" ||
                source.opt("Container") != "mp4" || source.opt("IsRemote") != false ||
                source.opt("SupportsDirectPlay") != true || source.opt("RequiresOpening") != false ||
                source.opt("IsInfiniteStream") != false || source.serverAmount("RunTimeTicks") != ticks ||
                !source.isNull("RequiredHttpHeaders") && source.optJSONObject("RequiredHttpHeaders")?.length() != 0) return null
            return source.serverAmount("Size")
        }

        fun from(row: JSONObject, user: String): RecordedEvent? {
            if (row.opt("Status") != "Completed" || !consistent(row, user)) return null
            val id = canonicalId(row.opt("Id")) ?: return null
            val channel = canonicalId(row.opt("ChannelId"))?.takeIf { it != id } ?: return null
            val type = (row.opt("Type") as? String)?.takeIf { it in setOf("Recording", "Movie", "Episode", "Video") }
                ?: return null
            val start = time(row.opt("StartDate")) ?: return null
            val end = time(row.opt("EndDate")) ?: return null
            if (start < 0 || end - start !in 1L..86_400_000L) return null
            val version = (row.opt("Etag") as? String)?.takeIf { it.isNotBlank() && it.length <= 128 } ?: return null
            val name = (row.opt("Name") as? String)?.takeIf { it.isNotBlank() && it.length <= 180 } ?: return null
            val ticks = (end - start) * 10_000L
            if (row.has("RunTimeTicks") && row.serverAmount("RunTimeTicks") != ticks ||
                row.has("MediaSourceCount") && row.opt("MediaSourceCount") != 1) return null
            val size = if (row.has("MediaSources")) sourceSize(row, user, id, ticks) ?: return null else null
            return RecordedEvent(id, channel, type, name, version, start, end, size)
        }
    }

    /** This proves direct-file access only. Actual sample descriptions must still prove clear playback. */
    fun originalSize(page: JSONObject, user: String): Long? {
        if (page.opt("TotalRecordCount") != 1 || page.has("StartIndex") && page.opt("StartIndex") != 0) return null
        val row = page.optJSONArray("Items")?.takeIf { it.length() == 1 }?.optJSONObject(0) ?: return null
        val ticks = (endMs - startMs) * 10_000L
        if (canonicalId(row.opt("Id")) != id || row.opt("Type") != type || row.opt("Etag") != version ||
            row.has("Name") && row.opt("Name") != name ||
            row.opt("PlayAccess") != "Full" || !consistent(row, user) ||
            row.has("MediaSourceCount") && row.opt("MediaSourceCount") != 1 ||
            row.has("ChannelId") && canonicalId(row.opt("ChannelId")) != channel ||
            row.has("StartDate") && time(row.opt("StartDate")) != startMs ||
            row.has("EndDate") && time(row.opt("EndDate")) != endMs ||
            row.has("RunTimeTicks") && row.serverAmount("RunTimeTicks") != ticks) return null
        return sourceSize(row, user, id, ticks)?.takeIf { knownSize == null || it == knownSize }
    }
}

internal class RecordingReplay(
    private val config: MediaServerConfig,
    private val http: MediaServerHttp,
    private val event: RecordedEvent,
    private val title: String,
    private val policy: ArchiveReplayPolicy,
    private val libraryCurrent: () -> Boolean,
    private val elapsedMs: () -> Long,
    private val refused: (Int) -> Unit,
    private val confirm: suspend (owner: () -> Boolean) -> Pair<RecordedEvent, Long>,
) {
    private val selected = policy.Selection(event.startMs, event.endMs)

    /** Only a Replay recording click invokes this method. No resolution of channel URLs on any exit. */
    suspend fun open(mounted: () -> Boolean = { true }): Playable? {
        var lease: MediaServerPlayback? = null
        var handedOff = false
        val started = elapsedMs()
        fun ageMs() = elapsedMs() - started
        fun current() = libraryCurrent() && policy.current() && mounted()
        return try {
            val accepted = withContext(Dispatchers.IO) {
                check(config.kind == MediaServerKind.JELLYFIN && current())
                val (fresh, size) = confirm { current() && ageMs() in 0L..30_000L }
                check(fresh == event && current())
                val target = checkNotNull(JellyfinProvider(config).streamUrl(event.id, event.id, "mp4"))
                val reader = http.recordingLease(target, config.accessHeaders().getValue("Authorization"), size,
                    ::current, refused)
                lease = reader
                currentCoroutineContext().ensureActive()
                val length = minOf(size, RecordingOriginal.PREFIX_LIMIT.toLong())
                val (dateMs, clear) = replayRead(reader::close) {
                    check(current() && ageMs() in 0L..30_000L)
                    val response = reader.open(reader.handle, 0, length)
                    try {
                        check(response.code == 206 && response.cacheResponse == null &&
                            response.headers.values("Age").all { it == "0" })
                        val date = response.headers.values("Date").single()
                        check(date.endsWith(" GMT"))
                        val dateMs = ZonedDateTime.parse(date, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli()
                        check(dateMs >= fresh.endMs && current())
                        val prefix = response.body.source().readByteArray(length)
                        dateMs to RecordingOriginal.clear(prefix, size, fresh.endMs - fresh.startMs)
                    } finally {
                        reader.release(response)
                    }
                }
                currentCoroutineContext().ensureActive()
                check(current() && selected.approve(fresh.startMs, fresh.endMs, dateMs, ageMs(),
                    explicitReplay = true, clearOriginal = clear))
                check(current() && ageMs() in 0L..30_000L)
                Playable(reader.handle, title, playbackLease = reader, providerAdmission = reader::active)
            }
            currentCoroutineContext().ensureActive()
            check(current() && ageMs() in 0L..30_000L)
            handedOff = true
            accepted
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } catch (_: LinkageError) {
            null
        } finally {
            if (!handedOff) lease?.close()
        }
    }
}
