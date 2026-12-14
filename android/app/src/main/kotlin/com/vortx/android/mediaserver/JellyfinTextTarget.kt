package com.vortx.android.mediaserver

import com.vortx.android.engine.OHJson
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import java.net.URI
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONArray
import org.json.JSONObject

/** Only the currently decoded original's inputs. Never infer either codec from the title or extension. */
internal data class JellyfinOutput(
    val durationMs: Long, val video: String, val width: Int, val height: Int, val audio: String, val channels: Int,
)

/** One sheet owns the entire read, including any in-flight server request. */
internal class JellyfinCaptionRead(private val admitted: () -> Boolean) {
    private val closed = AtomicBoolean()
    private val pending = AtomicReference<Call?>()
    fun current(): Boolean {
        if (closed.get()) return false
        if (!admitted()) cancel()
        return !closed.get()
    }
    fun cancel() {
        closed.set(true)
        pending.getAndSet(null)?.cancel()
    }
    fun client(calls: Call.Factory) = MediaServerHttp(object : Call.Factory {
        override fun newCall(request: okhttp3.Request) = calls.newCall(request).also { call ->
            call.timeout().timeout(8, TimeUnit.SECONDS)
            pending.set(call)
            if (!current()) call.cancel()
        }
    })
}

internal class JellyfinTextTrack(
    val index: Int, val language: String?, val forced: Boolean, val hearingImpaired: Boolean,
    internal val codec: String, internal val audioIndex: Int, internal val videoIndex: Int,
    internal val bitrate: Int, internal val target: JellyfinTextTarget, internal val owner: JellyfinCaptionRead,
) {
    fun sameStream(other: JellyfinTextTrack) = index == other.index && language == other.language &&
        forced == other.forced && hearingImpaired == other.hearingImpaired && codec == other.codec &&
        audioIndex == other.audioIndex && videoIndex == other.videoIndex && bitrate == other.bitrate &&
        target === other.target && owner === other.owner
    override fun toString() = "JellyfinTextTrack(<private>)"
}

/** An in-memory text alternative only. Never open a video stream or pass the server's delivery URL to a player. */
internal class JellyfinTextTarget private constructor(
    private val base: String,
    private val user: String,
    private val token: String,
    private val item: MediaServerHit,
) {
    private val sourceId = requireNotNull(item.mediaSourceId)
    override fun toString() = "JellyfinTextTarget(<private>)"

    companion object {
        private val guid = Regex("[a-fA-F0-9]{32}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
        private val languageTag = Regex("[a-zA-Z]{2,3}(?:-[a-zA-Z]{4})?(?:-[a-zA-Z]{2}|-[0-9]{3})?")
        private fun valid(value: String?) = value != null && guid.matches(value) && value.any { it != '0' && it != '-' }

        fun forSelection(config: MediaServerConfig, hit: MediaServerHit): JellyfinTextTarget? {
            if (config.kind != MediaServerKind.JELLYFIN || config.id != hit.serverId || config.kind != hit.kind ||
                !valid(config.userId) || !valid(hit.itemId) || !valid(hit.mediaSourceId) || !validServerField(config.apiKey) ||
                hit.type !in setOf("episode", "movie") || hit.container !in setOf("mkv", "mp4") ||
                hit.mediaSourceId != hit.partId || hit.partId != hit.editionId || hit.partCount != 1 ||
                (hit.mediaSourceCount ?: 0) !in 1..32 || hit.itemVersion.isNullOrBlank() ||
                (hit.sizeBytes ?: 0) <= 0 || (hit.durationMs ?: 0) !in 1..86_400_000L ||
                hit.durationTicks?.div(10000L) != hit.durationMs) return null
            val base = MediaServerResolve.normalizedBase(config.baseUrl) ?: return null
            val url = base.toHttpUrlOrNull() ?: return null
            if (URI(base).rawPath.ifEmpty { "/" } != url.encodedPath ||
                url.pathSegments.any { '/' in it || '\\' in it || '%' in it }) return null
            return JellyfinTextTarget(base, config.userId, config.apiKey, hit)
        }
    }

    fun matches(output: JellyfinOutput) = item.durationMs == output.durationMs &&
        output.video in setOf("h264", "hevc", "av1", "vp9") && output.audio in setOf("aac", "ac3", "eac3", "opus", "flac", "mp3") &&
        output.channels in 1..8 && output.width in 1..8192 && output.height in 1..8192

    private suspend fun <T> guarded(read: JellyfinCaptionRead, active: () -> Boolean, block: suspend () -> T): T? =
        withContext(Dispatchers.IO) {
            try {
                currentCoroutineContext().ensureActive()
                if (!read.current() || !active()) return@withContext null
                val result = block()
                currentCoroutineContext().ensureActive()
                result.takeIf { read.current() && active() }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        }

    private suspend fun get(
        url: String, read: JellyfinCaptionRead, calls: Call.Factory, authorization: String,
        active: () -> Boolean, post: JSONObject? = null, text: Boolean = false,
    ): String {
        val headers = mapOf("Authorization" to authorization, "Accept" to if (text) "text/vtt" else "application/json")
        val result = read.client(calls).request(
            if (post == null) "GET" else "POST", url, headers, post?.toString(),
            libraryCurrent = { read.current() && active() },
        )
        check(result.status == 200 && read.current() && active())
        if (!text) OHJson.Obj(result.body.toByteArray(Charsets.UTF_8))
        return result.body
    }

    suspend fun tracks(output: JellyfinOutput, read: JellyfinCaptionRead, calls: Call.Factory,
        authorization: String, active: () -> Boolean): List<JellyfinTextTrack> = guarded(read, active) {
        val url = "$base/Items?Ids=${item.itemId}&UserId=$user&Fields=MediaSources,MediaStreams,Etag,PlayAccess,Path" +
            "&EnableUserData=false&EnableImages=false&EnableTotalRecordCount=true&Limit=2"
        val page = JSONObject(get(url, read, calls, authorization, active))
        val row = page.single("Items")
        check(page.int("TotalRecordCount") == 1 && row.opt("Id") == item.itemId && row.opt("Etag") == item.itemVersion &&
            row.opt("Type") == (if (item.type == "movie") "Movie" else "Episode") && row.singleServerPart() &&
            row.opt("PlayAccess") == "Full" && (!row.has("UserId") || row.opt("UserId") == user) &&
            (!row.has("SupportsDirectPlay") || row.opt("SupportsDirectPlay") == true) &&
            (!row.has("MediaSourceCount") || row.int("MediaSourceCount") == item.mediaSourceCount))
        val versions = row.getJSONArray("MediaSources")
        check(versions.length() == item.mediaSourceCount)
        val source = (0 until versions.length()).map { versions.getJSONObject(it) }.single {
            (it.opt("Id") as? String).equals(sourceId, ignoreCase = true)
        }
        decode(source, output, read)
    }.orEmpty()

    private fun JSONObject.single(key: String) = getJSONArray(key).also { check(it.length() == 1) }.getJSONObject(0)
    private fun JSONObject.int(key: String) = opt(key) as? Int

    private fun decode(source: JSONObject, output: JellyfinOutput, read: JellyfinCaptionRead): List<JellyfinTextTrack> {
        check(source.opt("Id") == sourceId && source.singleServerPart() && source.opt("Container") == item.container &&
            (item.fileName == null || serverFileLabel(source.opt("Path") as? String) == item.fileName) &&
            (!source.has("IsInfiniteStream") || source.opt("IsInfiniteStream") == false) &&
            (!source.has("RequiresClosing") || source.opt("RequiresClosing") == false) && source.isNull("OpenToken") &&
            source.opt("Protocol") == "File" && source.opt("IsRemote") == false && source.opt("RequiresOpening") == false &&
            source.opt("SupportsDirectPlay") == true && source.isNull("TranscodingUrl") && source.isNull("LiveStreamId") &&
            source.serverAmount("RunTimeTicks") == item.durationTicks && source.serverAmount("Size") == item.sizeBytes)
        val bitrate = requireNotNull(source.int("Bitrate")?.takeIf { it > 0 })
        val array = source.getJSONArray("MediaStreams")
        check(array.length() in 3..256)
        val streams = (0 until array.length()).map { array.getJSONObject(it) }
        val indices = streams.map { it.int("Index") }
        check(indices.all { it != null && it in 0..65535 } && indices.distinct().size == indices.size)
        // A decoder selector is not a Jellyfin stream index. Without a unique video and audio
        // input we cannot prove the original choice, especially a language-matched commentary.
        val audio = streams.single { it.opt("Type") == "Audio" }
        val video = streams.single { it.opt("Type") == "Video" }
        check(audio.opt("IsExternal") == false && video.opt("IsExternal") == false &&
            audio.opt("Codec") == output.audio && audio.int("Channels") == output.channels &&
            video.opt("Codec") == output.video && video.int("Width") == output.width && video.int("Height") == output.height)
        return streams.mapNotNull { row ->
            if (row.opt("Type") != "Subtitle" || row.opt("IsTextSubtitleStream") != true ||
                row.opt("IsExternal") != false || !row.isNull("IsExternalUrl") && row.opt("IsExternalUrl") != false ||
                row.opt("SupportsExternalStream") != true) return@mapNotNull null
            val codec = row.opt("Codec") as? String ?: return@mapNotNull null
            if (codec !in setOf("subrip", "srt", "webvtt", "vtt", "mov_text")) return@mapNotNull null
            val language = if (row.isNull("Language")) null else
                (row.opt("Language") as? String)?.takeIf(languageTag::matches) ?: return@mapNotNull null
            JellyfinTextTrack(row.getInt("Index"), language, row.opt("IsForced") as? Boolean ?: return@mapNotNull null,
                row.opt("IsHearingImpaired") as? Boolean ?: return@mapNotNull null, codec,
                audio.getInt("Index"), video.getInt("Index"), bitrate, this, read)
        }
    }

    private fun profile(output: JellyfinOutput, track: JellyfinTextTrack): JSONObject {
        val direct = JSONObject().put("Type", "Video").put("Container", item.container)
            .put("VideoCodec", output.video).put("AudioCodec", output.audio)
        val text = JSONObject().put("Format", "vtt").put("Method", "External")
        val profile = JSONObject().put("Name", "VortX Media3").put("MaxStreamingBitrate", track.bitrate)
            .put("MaxStaticBitrate", track.bitrate).put("DirectPlayProfiles", JSONArray().put(direct))
            .put("SubtitleProfiles", JSONArray().put(text)).put("TranscodingProfiles", JSONArray())
        return JSONObject().put("UserId", user).put("MediaSourceId", sourceId).put("DeviceProfile", profile)
            .put("AudioStreamIndex", track.audioIndex).put("SubtitleStreamIndex", track.index)
            .put("MaxAudioChannels", output.channels).put("MaxStreamingBitrate", track.bitrate)
            .put("EnableDirectPlay", true).put("EnableDirectStream", false).put("EnableTranscoding", false)
            .put("AutoOpenLiveStream", false).put("AlwaysBurnInSubtitleWhenTranscoding", false)
    }

    suspend fun file(output: JellyfinOutput, read: JellyfinCaptionRead, calls: Call.Factory, authorization: String,
        active: () -> Boolean, track: JellyfinTextTrack): ViewerSubtitleFile.Result.Loaded? = guarded(read, active) {
        check(track.target === this && track.owner === read)
        val info = JSONObject(get("$base/Items/${item.itemId}/PlaybackInfo", read, calls, authorization, active,
            profile(output, track)))
        check(info.isNull("ErrorCode") && valid(info.opt("PlaySessionId") as? String))
        val source = info.single("MediaSources")
        check(source.int("DefaultAudioStreamIndex") == track.audioIndex && source.int("DefaultSubtitleStreamIndex") == track.index &&
            decode(source, output, read).singleOrNull(track::sameStream) != null)
        val streams = source.getJSONArray("MediaStreams")
        val chosen = (0 until streams.length()).map { streams.getJSONObject(it) }.single { it.int("Index") == track.index }
        check(chosen.opt("DeliveryMethod") == "External" && chosen.opt("IsExternalUrl") == false)
        // PlaybackInfo may echo the login in its relative URL. Validate it, then construct a new
        // path without the query. No server-supplied location is ever opened, logged or displayed.
        val path = "/Videos/${item.itemId}/$sourceId/Subtitles/${track.index}/0/Stream.vtt"
        val guidPath = path.replaceFirst(item.itemId, item.itemId.replace("-", "")
            .replace(Regex("(.{8})(.{4})(.{4})(.{4})(.{12})"), "$1-$2-$3-$4-$5"))
        val supplied = chosen.opt("DeliveryUrl") as? String ?: return@guarded null
        check(supplied.removeSuffix("?ApiKey=$token") in setOf(path, guidPath))
        val vtt = get(base + path, read, calls, authorization, active, text = true)
        val header = vtt.removePrefix("\uFEFF").substringBefore('\n').removeSuffix("\r")
        check("-->" !in header && (header == "WEBVTT" || header.startsWith("WEBVTT ") || header.startsWith("WEBVTT\t")))
        // Refuse server delivery information both in the response and after stripping cue markup.
        val privateValues = listOf(base, token, authorization, sourceId, item.itemId, user, "/Videos/", "ApiKey=")
        fun safe(text: String) = privateValues.none { text.contains(it, ignoreCase = true) }
        check(safe(vtt))
        val file = ViewerSubtitleFile.load(vtt.toByteArray(Charsets.UTF_8), "Jellyfin.vtt")
            as? ViewerSubtitleFile.Result.Loaded ?: return@guarded null
        check(file.format == ViewerSubtitleFile.Format.VTT && file.cues.all { it.startMs >= 0 && it.endMs <= output.durationMs })
        check(safe(file.cues.joinToString("") { it.text }))
        check(tracks(output, read, calls, authorization, active).singleOrNull(track::sameStream) != null)
        file
    }
}
