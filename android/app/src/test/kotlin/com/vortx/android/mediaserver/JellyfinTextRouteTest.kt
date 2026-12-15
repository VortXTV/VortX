package com.vortx.android.mediaserver

import com.vortx.android.player.JellyfinTextChoice
import com.vortx.android.player.JellyfinTextEvidence
import com.vortx.android.player.PlayerSubtitleSelection
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import java.util.UUID
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class JellyfinTextRouteTest {
    private val id = "11111111111111111111111111111111"
    private val file = "abcd2222222222222222222222222222"
    private val user = "33333333333333333333333333333333"
    private val base = "https://host.invalid/jellyfin"
    private val secret = "private-access"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, secret, user, UUID.randomUUID(), "My server", listOf(base))
    private val hit = MediaServerHit(config.kind, id, "Film", "movie", "mkv", 1080,
        requireNotNull(JellyfinProvider(config).streamUrl(id, file, "mkv")), config.id, "Server",
        600000000, "movie.mkv", mediaSourceId = file, editionId = file, partId = file,
        mediaSourceCount = 2, hasAlternateCuts = true, durationMs = 600000, itemVersion = "edition",
        durationTicks = 6000000001)
    private val output = JellyfinOutput(600000, "h264", 1920, 1080, "aac", 2)
    private var alive = true
    private val requests = mutableListOf<Request>()
    private var during: (Int) -> Unit = {}
    private val endpoint = "/Videos/$id/$file/Subtitles/7/0/Stream.vtt"
    private val caption = "WEBVTT\n\n00:00:02.000 --> 00:00:04.500\nHello there\n\n"
    private var delivered = caption
    private var status = 200

    private fun stream(type: String, codec: String, index: Int) = JSONObject().put("Type", type)
        .put("Codec", codec).put("Index", index).put("IsExternal", false)
    private fun text(index: Int) = stream("Subtitle", "subrip", index).put("Language", "eng")
        .put("SupportsExternalStream", true)
        .put("IsTextSubtitleStream", true).put("IsForced", index == 7).put("IsHearingImpaired", false)
    private fun source() = JSONObject().put("Id", file).put("Size", hit.sizeBytes)
        .put("Path", "/library/movie.mkv").put("IsInfiniteStream", false)
        .put("Protocol", "File").put("IsRemote", false).put("SupportsDirectPlay", true)
        .put("RequiresOpening", false).put("Container", "mkv").put("RunTimeTicks", 6000000001L)
        .put("Bitrate", 8500000).put("MediaStreams", JSONArray()
            .put(stream("Video", "h264", 0).put("Width", 1920).put("Height", 1080))
            .put(stream("Audio", "aac", 2).put("Channels", 2))
            .put(text(7)).put(text(6)).put(stream("Subtitle", "pgssub", 5).put("IsTextSubtitleStream", false)))
    private val row = JSONObject().put("Id", id).put("Etag", "edition").put("PlayAccess", "Full")
        .put("Type", "Movie").put("MediaSources", JSONArray().put(JSONObject().put("Id", id)).put(source()))
    private val negotiated = source().put("DefaultAudioStreamIndex", 2).put("DefaultSubtitleStreamIndex", 7)
    private val choice = negotiated.getJSONArray("MediaStreams").getJSONObject(2)
        .put("DeliveryMethod", "External").put("IsExternalUrl", false).put("DeliveryUrl", "$endpoint?ApiKey=$secret")
    private val info = JSONObject().put("MediaSources", JSONArray().put(negotiated))
        .put("PlaySessionId", UUID.randomUUID().toString())

    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No DNS in fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        requests += request
        during(requests.size)
        val body = when (request.url.encodedPath) {
            "/jellyfin/Items" -> JSONObject().put("TotalRecordCount", 1).put("Items", JSONArray().put(row)).toString()
            "/jellyfin/Items/$id/PlaybackInfo" -> info.toString()
            "/jellyfin$endpoint" -> delivered
            else -> error("Unexpected path")
        }
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(status).message("fixture")
            .body(body.toResponseBody()).build()
    }.build()

    private fun lease(): MediaServerPlayback {
        val selection = MediaServerSelection(config, hit, { alive }, { error("separate playback grant") }, calls)
        return selection.resolve(selection.row.copy(nativePlaybackToken = "receipt")) { alive }.playbackLease as MediaServerPlayback
    }
    private val read = JellyfinCaptionRead { alive }
    private suspend fun choose(lease: MediaServerPlayback): ViewerSubtitleFile.Result.Loaded? {
        val sheet = JellyfinCaptionRead { alive }
        val track = lease.jellyfinTextTracks(output, sheet).singleOrNull { it.index == 7 } ?: return null
        return lease.jellyfinTextFile(output, sheet, track)
    }

    @Test fun explicitTrackOnlySameTargetAfterReorderingNoMediaConversionOrTokenInPath() = runBlocking {
        val lease = lease()
        assertTrue(requests.isEmpty())
        val choices = lease.jellyfinTextTracks(output, read)
        assertEquals(listOf(7, 6), choices.map { it.index })
        assertEquals(1, requests.size)
        val forced = choices.single { it.forced }
        assertFalse(forced.toString().contains(secret))
        negotiated.getJSONArray("MediaStreams").put(2, text(6)).put(3, choice)
        val result = requireNotNull(lease.jellyfinTextFile(output, read, forced))
        assertEquals(ViewerSubtitleFile.Format.VTT, result.format)
        assertEquals("Hello there", result.cues.single().text)
        assertEquals(4, requests.size)
        val post = requests.single { it.method == "POST" }
        val json = JSONObject(Buffer().also { post.body!!.writeTo(it) }.readUtf8())
        assertEquals(file, json.getString("MediaSourceId"))
        assertEquals(7, json.getInt("SubtitleStreamIndex"))
        assertEquals(2, json.getInt("AudioStreamIndex"))
        for (field in listOf("EnableDirectStream", "EnableTranscoding", "AutoOpenLiveStream", "AlwaysBurnInSubtitleWhenTranscoding"))
            assertFalse(json.getBoolean(field))
        assertEquals("vtt", json.getJSONObject("DeviceProfile").getJSONArray("SubtitleProfiles").getJSONObject(0).getString("Format"))
        assertTrue(requests.all { it.url.host == "host.invalid" && !it.url.toString().contains(secret) &&
            it.header("Authorization")?.contains(secret) == true })
        assertEquals("/jellyfin$endpoint", requests[2].url.encodedPath)
        assertTrue(lease.active())
    }

    @Test fun blocksWrongRouteCutRoleDowngradeAndUnknownSelectorBeforeCaptionRead() = runBlocking {
        for (url in listOf("https://else.invalid$endpoint", "//$endpoint", endpoint.replace("/7/", "/6/"),
            endpoint.replace(file, id), endpoint + "?ApiKey=wrong", "$endpoint?ApiKey=$secret&index=6",
            endpoint.replace("/0/", "/1/"), endpoint.replace("Stream.vtt", "subtitles.m3u8"))) {
            requests.clear()
            choice.put("DeliveryUrl", url)
            assertNull(choose(lease()))
            assertEquals(2, requests.size)
        }
        choice.put("DeliveryUrl", endpoint)
        for ((field, value) in listOf("DefaultAudioStreamIndex" to 1, "DefaultSubtitleStreamIndex" to 6,
            "SupportsDirectPlay" to false, "TranscodingUrl" to "/other", "RequiresOpening" to true,
            "Id" to id, "IsRemote" to true, "RunTimeTicks" to 6000000002L,
            "IsInfiniteStream" to true, "RequiresClosing" to true, "OpenToken" to "unexpected",
            "Path" to "/library/another.mkv")) {
            val prior = negotiated.opt(field)
            negotiated.put(field, value)
            assertNull(choose(lease()))
            negotiated.put(field, prior)
        }
        choice.put("IsForced", false)
        assertNull(choose(lease()))
        assertFalse(requests.any { it.url.encodedPath.endsWith("Stream.vtt") })
    }

    @Test fun inconsistentLibraryAuthorityAmbiguousVersionAndUnsupportedTracksAreWithheld() = runBlocking {
        val lease = lease()
        val versions = row.getJSONArray("MediaSources")
        val selected = versions.getJSONObject(1)
        val subtitle = selected.getJSONArray("MediaStreams").getJSONObject(2)
        val other = versions.getJSONObject(0)
        other.put("Id", file.uppercase())
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        other.put("Id", id)
        row.put("MediaSourceCount", 1)
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        row.put("MediaSourceCount", 2).put("SupportsDirectPlay", false)
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        row.put("SupportsDirectPlay", true)
        selected.put("Path", "/library/unrelated.mkv")
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        selected.put("Path", "/library/movie.mkv")
        for ((key, value) in listOf("Codec" to "ass", "Codec" to "ssa",
            "SupportsExternalStream" to false, "Language" to "Script / password")) {
            val prior = subtitle.opt(key)
            subtitle.put(key, value)
            assertEquals(listOf(6), lease.jellyfinTextTracks(output, read).map { it.index })
            subtitle.put(key, prior)
        }
        subtitle.put("Language", "en-US")
        val track = lease.jellyfinTextTracks(output, read).single { it.forced }
        assertEquals("en-US", track.language)
        choice.put("Language", "fr-CA")
        assertNull(lease.jellyfinTextFile(output, read, track))
        assertFalse(requests.any { it.url.encodedPath.endsWith("Stream.vtt") })
    }

    @Test fun malformedVttAndPrivateEchoesAreRefusedBeforeRecheck() = runBlocking {
        val lease = lease()
        val malformed = "WEBVTTjunk\n\n00:01.000 --> 00:02.000\nHeader spoof\n\n"
        for (bad in listOf(malformed) + listOf(secret, base, endpoint, "$endpoint?ApiKey=$secret",
            "private-<i>access</i>", "https://host.invalid/<b>jellyfin</b>").map { caption.replace("Hello there", it) }) {
            requests.clear()
            delivered = bad
            assertNull(choose(lease))
            assertEquals(3, requests.size)
            assertTrue(lease.active())
        }
    }

    @Test fun overlayRefusalNeverBeginsSubtitleSelectionOrReportsASuccessfulPick() = runBlocking {
        val proof = JellyfinTextEvidence(Any(), output, PlayerSubtitleSelection(Any(), Any(), null))
        var selectionChanges = 0
        var successes = 0
        val session = JellyfinTextChoice(lease(), { proof }, { { alive } }) { _, _ ->
            selectionChanges++
            true
        }
        delivered = buildString {
            append("WEBVTT\n\n")
            repeat(129) { append("00:00:01.000 --> 00:00:03.000\nCue $it\n\n") }
        }
        // The first-stage reader admits all 129 cues. The actual Media3 preflight refuses this overlap.
        assertEquals(129, requireNotNull(choose(lease())).cues.size)
        requests.clear()
        coroutineScope { assertTrue(session.check(this)) }
        val track = session.preview().single { it.forced }
        coroutineScope { session.choose(this, track) { successes++ } }
        assertEquals(4, requests.size)
        assertFalse(session.loading)
        assertEquals(0, selectionChanges)
        assertEquals(0, successes)
        session.dismiss()
    }

    @Test fun stoppedSheetAndReplacedSelectionCannotReviveOrAdmitAnotherRead() = runBlocking {
        val proof = JellyfinTextEvidence(Any(), output, PlayerSubtitleSelection(Any(), Any(), null))
        var current = proof
        var mutations = 0
        val session = JellyfinTextChoice(lease(), { current }, { captured -> { current == captured } }) { _, _ ->
            mutations++
            true
        }
        coroutineScope { assertTrue(session.check(this)) }
        val old = session.preview().single { it.forced }
        session.dismiss()
        coroutineScope { session.choose(this, old) { mutations++ } }
        assertEquals(1, requests.size)
        requests.clear()
        coroutineScope { assertTrue(session.check(this)) }
        val replacement = session.preview().single { it.forced }
        during = { if (it == 2) current = proof.copy(selection = PlayerSubtitleSelection(Any(), Any(), null)) }
        coroutineScope { session.choose(this, replacement) { mutations++ } }
        assertEquals(2, requests.size)
        current = proof
        assertFalse(replacement.owner.current())
        assertTrue(session.preview().isEmpty())
        assertEquals(0, mutations)
        session.dismiss()
    }

    @Test fun noTrackByGuessOrUnverifiedOwnerAndNoMutationOfThePlayingFile() = runBlocking {
        val lease = lease()
        assertTrue(lease.jellyfinTextTracks(output.copy(durationMs = 599999), read).isEmpty())
        assertTrue(requests.isEmpty())
        val media = row.getJSONArray("MediaSources").getJSONObject(1)
        val streams = media.getJSONArray("MediaStreams")
        streams.put(stream("Audio", "aac", 1).put("Channels", 2).put("Title", "Commentary"))
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        streams.remove(streams.length() - 1)
        streams.put(text(7))
        assertTrue(lease.jellyfinTextTracks(output, read).isEmpty())
        streams.remove(streams.length() - 1)
        val track = lease.jellyfinTextTracks(output, read).first()
        assertNull(lease().jellyfinTextFile(output, read, track))
        requests.clear()
        read.cancel()
        assertNull(lease.jellyfinTextFile(output, read, track))
        assertTrue(requests.isEmpty())
        assertTrue(lease.active())
    }

    @Test fun lateRetirementDenialAndChangedEditionCannotMountOrStartAnotherRead() = runBlocking {
        for (step in 1..4) {
            alive = true
            requests.clear()
            during = { if (it == step) alive = false }
            assertNull(choose(lease()))
            assertEquals(step, requests.size)
        }
        alive = true
        requests.clear()
        during = { if (it == 4) row.put("Etag", "replacement") }
        assertNull(choose(lease()))
        during = {}
        row.put("Etag", "edition")
        for (code in listOf(302, 401, 403, 429)) {
            status = code
            val lease = lease()
            assertNull(choose(lease))
            assertTrue(lease.active())
        }
        status = 200
        for (bad in listOf("<html>denied</html>", "WEBVTT\n" + "x".repeat(1048577))) {
            delivered = bad
            assertNull(choose(lease()))
        }
    }
}
