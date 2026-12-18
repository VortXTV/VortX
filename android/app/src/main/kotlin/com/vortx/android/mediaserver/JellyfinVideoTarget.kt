package com.vortx.android.mediaserver

import com.vortx.android.engine.OHJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.json.JSONArray
import org.json.JSONObject

/** One explicit lower-bandwidth request for the loaded cut. No automatic conversion or unconfirmed tracks. */
internal class JellyfinVideoTarget private constructor(
    private val config: MediaServerConfig, private val base: String, private val item: MediaServerHit,
    private val device: String, val allowed: () -> Boolean,
) {
    private val id = item.itemId
    private val user = config.userId
    private val duration = requireNotNull(item.durationTicks)

    companion object {
        const val BUDGET = 4_000_000
        private val parameter = Regex("[A-Za-z0-9_-]+=[A-Za-z0-9_,.-]+")
        private val known = setOf(
            "deviceprofileid", "deviceid", "mediasourceid", "videocodec", "audiocodec", "audiostreamindex",
            "videobitrate", "audiobitrate", "audiosamplerate", "maxframerate", "maxwidth", "maxheight",
            "segmentcontainer", "segmentlength", "minsegments", "playsessionid", "apikey", "requirenonanamorphic",
            "transcodingmaxaudiochannels", "enablesubtitlesinmanifest", "enablempegtsm2tsmode", "estimatecontentlength",
            "transcodeseekinfo", "copytimestamps", "requireavc", "enableaudiovbrencoding", "tag", "subtitlemethod",
            "transcodereasons", "allowvideostreamcopy", "allowaudiostreamcopy",
        )
        private val guid = Regex("[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
        fun forSelection(config: MediaServerConfig, item: MediaServerHit, allowed: () -> Boolean): JellyfinVideoTarget? {
            val base = MediaServerResolve.normalizedBase(config.baseUrl) ?: return null
            val device = config.deviceId?.takeIf(guid::matches) ?: return null
            if (!base.startsWith("https://", true) || item.mediaSourceCount != 1 || item.itemId != item.mediaSourceId ||
                item.videoRange != null && item.videoRange != "SDR" ||
                item.fileName.isNullOrBlank() || (item.bitrate ?: 0) <= BUDGET || item.durationTicks == null ||
                JellyfinTextTarget.forSelection(config, item) == null) return null
            return JellyfinVideoTarget(config, base, item, device, allowed)
        }
    }

    private fun permission(profile: JSONObject) {
        check(profile.opt("Id") == user)
        val policy = profile.getJSONObject("Policy")
        check(policy.opt("IsDisabled") == false && policy.opt("EnableMediaPlayback") == true &&
            policy.opt("EnableVideoPlaybackTranscoding") == true && policy.opt("EnableAudioPlaybackTranscoding") == true &&
            policy.opt("EnablePlaybackRemuxing") == true)
        if (policy.opt("EnableAllDevices") != true) {
            val enabled = policy.getJSONArray("EnabledDevices")
            check(policy.opt("EnableAllDevices") == false && (0 until enabled.length()).any { enabled.opt(it) == device })
        }
    }

    private data class Tracks(val video: Int, val audio: Int, val frameRate: Double, private val path: String) {
        override fun toString() = "Tracks(<private>)"
    }

    private fun tracks(row: JSONObject, output: JellyfinOutput, converting: Boolean): Tracks {
        val file = row.getJSONArray("MediaSources").also { check(it.length() == 1) }.getJSONObject(0)
        val path = requireNotNull(file.opt("Path") as? String)
        check(file.opt("Id") == id && file.singleServerPart() && file.opt("Container") == item.container &&
            serverFileLabel(path) == item.fileName && (!row.has("Path") || row.opt("Path") == path) &&
            file.opt("Protocol") == "File" && file.opt("SupportsTranscoding") == true &&
            file.opt("IsRemote") == false && file.opt("RequiresOpening") == false && file.isNull("OpenToken") &&
            file.isNull("LiveStreamId") && (!file.has("RequiresClosing") || file.opt("RequiresClosing") == false) &&
            (!file.has("IsInfiniteStream") || file.opt("IsInfiniteStream") == false) &&
            file.opt("SupportsDirectPlay") == !converting && file.isNull("TranscodingUrl") == !converting &&
            file.serverAmount("Size") == item.sizeBytes && file.serverAmount("Bitrate") == item.bitrate &&
            file.serverAmount("RunTimeTicks") == duration)
        // Never drop a forced caption, guess between tracks or convert a different narration.
        val streams = file.getJSONArray("MediaStreams")
        check(streams.length() == 2)
        val pair = listOf(streams.getJSONObject(0), streams.getJSONObject(1))
        check(pair.all { it.opt("IsExternal") == false && (it.opt("Index") as? Int) in 0..65535 })
        val video = pair.single { it.opt("Type") == "Video" }
        val audio = pair.single { it.opt("Type") == "Audio" }
        check(video.opt("Index") != audio.opt("Index") && video.opt("Codec") == output.video &&
            video.opt("Width") == output.width && video.opt("Height") == output.height &&
            video.opt("VideoRange") == "SDR" && video.opt("VideoRangeType") == "SDR" && video.opt("IsInterlaced") == false &&
            audio.opt("Codec") == output.audio && audio.opt("Channels") == output.channels &&
            (!audio.has("IsCommentary") || audio.opt("IsCommentary") == false))
        val rate = (video.opt("RealFrameRate") as? Number)?.toDouble()
        check(rate != null && rate in 1.0..30.0)
        return Tracks(video.getInt("Index"), audio.getInt("Index"), rate, path)
    }

    private fun request(tracks: Tracks): String {
        val hls = JSONObject().put("Type", "Video").put("Context", "Streaming").put("Protocol", "hls")
            .put("Container", "ts").put("VideoCodec", "h264").put("AudioCodec", "aac")
            .put("MaxAudioChannels", "2").put("SegmentLength", 6).put("EnableSubtitlesInManifest", false)
        val profile = JSONObject().put("Name", "VortX Media3").put("MaxStreamingBitrate", BUDGET)
            .put("DirectPlayProfiles", JSONArray()).put("TranscodingProfiles", JSONArray().put(hls))
        return JSONObject().put("UserId", user).put("MediaSourceId", id).put("DeviceProfile", profile)
            .put("AudioStreamIndex", tracks.audio).put("SubtitleStreamIndex", -1).put("MaxAudioChannels", 2)
            .put("MaxStreamingBitrate", BUDGET).put("EnableTranscoding", true).put("AutoOpenLiveStream", false)
            .put("EnableDirectPlay", false).put("EnableDirectStream", false).put("AllowVideoStreamCopy", false)
            .put("AllowAudioStreamCopy", false).toString()
    }

    /** Use typed values only. Neither the server URL nor its echoed token ever enters a player request. */
    private fun playlist(reply: JSONObject, expected: Tracks, output: JellyfinOutput): Pair<String, String> {
        val session = reply.getString("PlaySessionId")
        check(guid.matches(session) && session.any { it != '0' && it != '-' } && reply.isNull("ErrorCode") &&
            tracks(reply, output, true) == expected)
        val source = reply.getJSONArray("MediaSources").getJSONObject(0)
        check(source.opt("DefaultAudioStreamIndex") == expected.audio &&
            (source.isNull("DefaultSubtitleStreamIndex") || source.opt("DefaultSubtitleStreamIndex") == -1))
        val path = source.opt("TranscodingUrl") as? String ?: error("No compatible video")
        check(path.length <= 4096)
        val itemPath = path.substringBefore("?").removePrefix("/videos/").removeSuffix("/master.m3u8")
        check(path.startsWith("/videos/$itemPath/master.m3u8?") && guid.matches(itemPath) &&
            itemPath.replace("-", "").equals(id.replace("-", ""), true))
        val args = path.substringAfter('?').split('&').map {
            check(parameter.matches(it))
            it.substringBefore('=').lowercase() to it.substringAfter('=')
        }
        val fields = args.toMap()
        check(fields.size == args.size && fields.keys.all { it in known } && fields["deviceid"] == device && fields["mediasourceid"] == id &&
            fields["playsessionid"] == session && (fields["apikey"] ?: config.apiKey) == config.apiKey &&
            fields["videocodec"] == "h264" && fields["audiocodec"] == "aac" && fields["segmentcontainer"] == "ts" &&
            fields["audiostreamindex"] == expected.audio.toString() && fields["allowvideostreamcopy"] == "false" &&
            fields["allowaudiostreamcopy"] == "false" &&
            fields["maxwidth"]?.let { it.toIntOrNull() == output.width } != false &&
            fields["maxheight"]?.let { it.toIntOrNull() == output.height } != false &&
            fields["maxframerate"]?.let { it.toDoubleOrNull() == 30.0 } != false &&
            fields["audiosamplerate"]?.let { it == "48000" } != false &&
            fields["segmentlength"]?.let { it == "6" } != false &&
            fields["transcodingmaxaudiochannels"]?.let { it == "2" } != false &&
            fields["enablesubtitlesinmanifest"]?.equals("false", ignoreCase = true) != false)
        val video = requireNotNull(fields["videobitrate"]?.toIntOrNull())
        val audio = requireNotNull(fields["audiobitrate"]?.toIntOrNull())
        check(video in 1..BUDGET && audio in 1..(BUDGET - video))
        val url = "$base/videos/$id/main.m3u8".toHttpUrl().newBuilder()
            .addQueryParameter("DeviceId", device).addQueryParameter("MediaSourceId", id)
            .addQueryParameter("PlaySessionId", session).addQueryParameter("AudioStreamIndex", expected.audio.toString())
            .addQueryParameter("VideoCodec", "h264").addQueryParameter("AudioCodec", "aac")
            .addQueryParameter("VideoBitrate", video.toString()).addQueryParameter("AudioBitrate", audio.toString())
            .addQueryParameter("MaxWidth", output.width.toString()).addQueryParameter("MaxHeight", output.height.toString())
            .addQueryParameter("AudioSampleRate", "48000").addQueryParameter("MaxFramerate", "30")
            .addQueryParameter("SegmentContainer", "ts").addQueryParameter("SegmentLength", "6")
            .addQueryParameter("TranscodingMaxAudioChannels", "2").addQueryParameter("allowVideoStreamCopy", "false")
            .addQueryParameter("allowAudioStreamCopy", "false").build()
        return url.toString() to session
    }

    suspend fun prepare(output: JellyfinOutput, read: JellyfinCaptionRead, calls: Call.Factory,
                        authorization: String, active: () -> Boolean,
                        supported: (JellyfinDecoder.Input) -> Boolean): JellyfinVideoRoute? {
        val live = { active() && allowed() }
        val current = { live() && read.current() }
        var candidate: JellyfinVideoRoute? = null
        var delivered = false
        try {
            val result = withContext(Dispatchers.IO) {
                check(current() && output.width <= 1920 && output.height <= 1080 &&
                    (item.width == null || item.width == output.width) && (item.height == null || item.height == output.height))
                val http = read.client(calls)
                suspend fun fetch(url: String, body: String? = null, accept: String = "application/json"): String {
                    currentCoroutineContext().ensureActive()
                    check(current())
                    val response = http.request(if (body == null) "GET" else "POST", url,
                        mapOf("Authorization" to authorization, "Accept" to accept), body, libraryCurrent = current, replay = true)
                    check(response.status == 200 && current())
                    return response.body
                }
                suspend fun json(url: String, body: String? = null): JSONObject {
                    val text = fetch(url, body)
                    OHJson.Obj(text.toByteArray())
                    return JSONObject(text)
                }
                suspend fun verify(): Tracks {
                    permission(json("$base/Users/Me"))
                    val page = json("$base/Items?Ids=$id&UserId=$user&Fields=MediaSources,MediaStreams,Etag,PlayAccess,Path" +
                        "&EnableUserData=false&EnableImages=false&EnableTotalRecordCount=true&Limit=2")
                    check(page.opt("TotalRecordCount") == 1 && (page.opt("StartIndex") ?: 0) == 0)
                    val row = page.getJSONArray("Items").also { check(it.length() == 1) }.getJSONObject(0)
                    check(row.opt("Id") == id && row.opt("Etag") == item.itemVersion && row.singleServerPart() &&
                        row.opt("Type") == (if (item.type == "movie") "Movie" else "Episode") &&
                        row.opt("PlayAccess") == "Full" && row.serverAmount("RunTimeTicks") == duration &&
                        (!row.has("SupportsDirectPlay") || row.opt("SupportsDirectPlay") == true) &&
                        (!row.has("SupportsTranscoding") || row.opt("SupportsTranscoding") == true) &&
                        (!row.has("UserId") || row.opt("UserId") == user) &&
                        (!row.has("MediaSourceCount") || row.opt("MediaSourceCount") == 1))
                    return tracks(row, output, false)
                }
                val before = verify()
                check(supported(JellyfinDecoder.Input(output.width, output.height, before.frameRate,
                    android.media.MediaCodecInfo.CodecProfileLevel.AVCProfileHigh,
                    android.media.MediaCodecInfo.CodecProfileLevel.AVCLevel41, 2, 48000)))
                val reply = json("$base/Items/$id/PlaybackInfo", request(before))
                val (url, session) = playlist(reply, before, output)
                val route = JellyfinVideoRoute.claim(base, device, session, url, authorization, calls, allowed, live)
                candidate = route
                route.bind(fetch(url, accept = "*/*"), duration)
                check(verify() == before && current())
                route
            }
            if (!current()) return null
            delivered = true
            return result
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return null
        } finally {
            if (!delivered) candidate?.close()
        }
    }
}
