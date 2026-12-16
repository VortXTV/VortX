package com.vortx.android.mediaserver

import com.vortx.android.player.JellyfinTextEvidence
import com.vortx.android.player.JellyfinVideoChoice
import com.vortx.android.player.PlayerSubtitleSelection
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import java.io.IOException
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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

class JellyfinVideoRouteTest {
    private val user = "33333333333333333333333333333333"
    private val id = "11111111111111111111111111111111"
    private val device = UUID.randomUUID().toString()
    private val session = "abcd2222222222222222222222222222"
    private val base = "https://host.invalid/jellyfin"
    private val token = "private-access"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, token, user,
        UUID.randomUUID(), "My server", listOf(base), device)
    private val output = JellyfinOutput(12_000, "hevc", 1920, 1080, "eac3", 6)
    private val hit = MediaServerHit(config.kind, id, "Film", "movie", "mkv", 1080,
        requireNotNull(JellyfinProvider(config).streamUrl(id, id, "mkv")), config.id, "Server",
        12_000_000, "movie.mkv", mediaSourceId = id, editionId = id, partId = id, bitrate = 8_000_000,
        mediaSourceCount = 1, durationMs = 12000, itemVersion = "edition", durationTicks = 120000000L)
    private var alive = true
    private var operator = true
    private var approve = true
    private var status = 200
    private var segmentBody = ("G" + "s".repeat(187)).repeat(5)
    private val requests = CopyOnWriteArrayList<Request>()
    private var during: (Request) -> Unit = {}
    private val cleaned = CountDownLatch(1)
    private val policy = JSONObject().put("IsDisabled", false).put("EnableAllDevices", true)
        .put("EnableMediaPlayback", true).put("EnableVideoPlaybackTranscoding", true)
        .put("EnableAudioPlaybackTranscoding", true).put("EnablePlaybackRemuxing", true)
    private val profile = JSONObject().put("Id", user).put("Policy", policy)
    private val video = JSONObject().put("Index", 0).put("Type", "Video").put("Codec", "hevc").put("IsExternal", false)
        .put("Width", 1920).put("Height", 1080).put("VideoRange", "SDR").put("IsInterlaced", false).put("VideoRangeType", "SDR").put("RealFrameRate", 24)
    private val audio = JSONObject().put("Index", 2).put("Type", "Audio").put("Codec", "eac3")
        .put("IsExternal", false).put("Channels", 6).put("IsCommentary", false)
    private val file = JSONObject().put("Id", id).put("Container", "mkv").put("Size", hit.sizeBytes)
        .put("RunTimeTicks", hit.durationTicks).put("Path", "/library/movie.mkv")
        .put("Protocol", "File").put("IsRemote", false).put("RequiresOpening", false)
        .put("SupportsDirectPlay", true).put("SupportsTranscoding", true).put("Bitrate", 8_000_000)
        .put("MediaStreams", JSONArray().put(video).put(audio))
    private val row = JSONObject().put("Id", id).put("Type", "Movie").put("PlayAccess", "Full")
        .put("Etag", "edition").put("RunTimeTicks", hit.durationTicks).put("MediaSources", JSONArray().put(file))
    private val page = JSONObject().put("Items", JSONArray().put(row)).put("TotalRecordCount", 1)
    private val offer = "/videos/$id/master.m3u8?DeviceId=$device&MediaSourceId=$id&PlaySessionId=$session" +
        "&VideoCodec=h264&AudioCodec=aac&AudioStreamIndex=2&VideoBitrate=3808000&AudioBitrate=192000" +
        "&SegmentContainer=ts&SegmentLength=6&ApiKey=$token&allowVideoStreamCopy=false&allowAudioStreamCopy=false" +
        "&TranscodingMaxAudioChannels=2&RequireAvc=false&EnableAudioVbrEncoding=true&Tag=fixture"
    private val negotiated = JSONObject(file.toString()).put("SupportsDirectPlay", false)
        .put("SupportsDirectStream", false).put("TranscodingUrl", offer).put("DefaultAudioStreamIndex", 2)
    private val info = JSONObject().put("MediaSources", JSONArray().put(negotiated)).put("PlaySessionId", session)
    private fun useSession(next: String = UUID.randomUUID().toString()) {
        info.put("PlaySessionId", next)
        negotiated.put("TranscodingUrl", offer.replace(session, next))
    }
    private var editManifest: (String) -> String = { it }
    private fun playlist(query: String) = editManifest(buildString {
        append("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:0\n")
        repeat(2) { index ->
            append("#EXTINF:6.000000, nodesc\nhls1/main/$index.ts?$query&runtimeTicks=")
            append(index * 60000000L).append("&actualSegmentLengthTicks=60000000\n")
        }
        append("#EXT-X-ENDLIST\n")
    })
    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No network in fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        val path = request.url.encodedPath.removePrefix("/jellyfin")
        requests += request
        val body = when {
            path == "/Users/Me" -> profile.toString()
            path == "/Items" -> page.toString()
            path == "/Items/$id/PlaybackInfo" -> info.toString()
            path.endsWith("/main.m3u8") -> playlist(requireNotNull(request.url.encodedQuery))
            path.endsWith("/0.ts") || path.endsWith("/1.ts") -> segmentBody
            path == "/Videos/ActiveEncodings" -> { cleaned.countDown(); "" }
            else -> error("unknown path")
        }
        during(request)
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
            .code(if (path.endsWith(".ts")) status else 200).message("fixture")
            .body(body.toResponseBody()).build()
    }.build()

    private fun lease(settings: MediaServerConfig = config, media: MediaServerHit = hit): MediaServerPlayback {
        val selection = MediaServerSelection(settings, media, { alive }, { error("Separate playback grant") },
            calls, conversionOwner = { operator })
        return selection.resolve(selection.row.copy(nativePlaybackToken = "receipt")) { alive }
            .playbackLease as MediaServerPlayback
    }
    private suspend fun prepare(lease: MediaServerPlayback) =
        lease.compatibleVideo(output, JellyfinCaptionRead { approve }) { true }

    @Test fun requiresAdmissionWithoutWeakeningTheOriginal() = runBlocking {
        val plain = config.copy(baseUrl = base.replace("https:", "http:"), urls = emptyList())
        for (candidate in listOf(lease(config.copy(deviceId = null)), lease(plain,
            hit.copy(streamUrl = requireNotNull(JellyfinProvider(plain).streamUrl(id, id, "mkv")))),
            lease(media = hit.copy(mediaSourceCount = 2)), lease(media = hit.copy(bitrate = 2000000)))) {
            candidate.use {
                assertNull(prepare(it))
                assertTrue(it.active())
            }
        }
        lease().use {
            operator = false
            assertNull(prepare(it))
            operator = true
            approve = false
            assertNull(prepare(it))
        }
        assertTrue(requests.isEmpty())
    }

    @Test fun exactApprovedVersionUsesPrivateSegmentHandlesAndRetiresOnce() = runBlocking {
        val original = lease()
        assertTrue(original.canConvertVideo())
        assertTrue(requests.isEmpty())
        val route = checkNotNull(prepare(original))
        assertFalse(requests.any { it.url.encodedPath.endsWith(".ts") })
        val post = requests.single { it.method == "POST" }
        val body = JSONObject(Buffer().also { post.body!!.writeTo(it) }.readUtf8())
        assertEquals(id, body.getString("MediaSourceId"))
        assertEquals(2, body.getInt("AudioStreamIndex"))
        assertEquals(-1, body.getInt("SubtitleStreamIndex"))
        assertEquals(4_000_000, body.getInt("MaxStreamingBitrate"))
        for (key in listOf("EnableDirectPlay", "EnableDirectStream", "AllowVideoStreamCopy", "AllowAudioStreamCopy",
            "AutoOpenLiveStream")) assertFalse(body.getBoolean(key))
        assertTrue(body.getBoolean("EnableTranscoding"))
        val profile = body.getJSONObject("DeviceProfile").getJSONArray("TranscodingProfiles").getJSONObject(0)
        assertEquals("hls", profile.getString("Protocol"))
        assertEquals("ts", profile.getString("Container"))
        assertEquals("h264", profile.getString("VideoCodec"))
        assertEquals("aac", profile.getString("AudioCodec"))
        val manifest = route.bytes(route.handle).decodeToString()
        val segments = manifest.lines().filter { it.isNotBlank() && !it.startsWith("#") }
        assertEquals(2, segments.size)
        assertTrue(listOf(id, token, session, device, "host.invalid", "ApiKey", "PlaySessionId").none {
            it in manifest || it in route.handle || it in route.toString()
        })
        assertThrows(IOException::class.java) { route.bytes("$base/0.ts") }
        assertThrows(IOException::class.java) { route.bytes(segments.last().replace("1.ts","2.ts")) }
        assertEquals(segmentBody, route.bytes(segments.last()).decodeToString())
        val segment = requests.last().url
        assertTrue(segment.encodedPath.endsWith("/hls1/main/1.ts"))
        assertEquals("60000000", segment.queryParameter("runtimeTicks"))
        assertEquals(session, segment.queryParameter("PlaySessionId"))
        assertEquals("false", segment.queryParameter("allowVideoStreamCopy"))
        route.close()
        route.close()
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        val cleanup = requests.single { it.method == "DELETE" }
        assertEquals(device, cleanup.url.queryParameter("DeviceId"))
        assertEquals(session, cleanup.url.queryParameter("PlaySessionId"))
        assertEquals(2, cleanup.url.querySize)
        assertEquals("application/json", requests.single { it.method == "POST" }.header("Accept"))
        assertTrue(requests.all { it.url.host == "host.invalid" && it.url.encodedPath.startsWith("/jellyfin/") &&
            token !in it.url.toString() && it.header("Authorization")?.contains(token) == true })
        assertThrows(IOException::class.java) { route.bytes(segments.first()) }
        assertTrue(original.active())
        original.close()
    }

    @Test fun noRequestWhenDecoderUnavailableAndNoOfferOnConflictingTrackOrPermission() = runBlocking {
        lease().use {
            assertNull(it.compatibleVideo(output, JellyfinCaptionRead { true }) { false })
            assertTrue(requests.none { call -> call.method == "POST" })
            assertTrue(it.active())
        }
        for (name in listOf("EnableMediaPlayback", "EnableAudioPlaybackTranscoding",
            "EnableVideoPlaybackTranscoding", "EnablePlaybackRemuxing", "EnableAllDevices")) {
            policy.put(name, false)
            lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
            policy.put(name, true)
        }
        for ((field, broken) in listOf("PlayAccess" to "None", "Etag" to "other", "RunTimeTicks" to 120000001L)) {
            val original = row.get(field)
            row.put(field, broken)
            lease().use { assertNull(prepare(it)) }
            row.put(field, original)
        }
        val streams = file.getJSONArray("MediaStreams")
        for (extra in listOf(JSONObject(audio.toString()).put("Index", 3).put("IsCommentary", true),
            JSONObject(video.toString()).put("Index", 3), JSONObject().put("Type", "Subtitle").put("IsForced", true))) {
            streams.put(extra)
            lease().use { assertNull(prepare(it)) }
            streams.remove(2)
        }
        for ((field, broken) in listOf("VideoRange" to "HDR", "VideoRangeType" to "DOVI",
            "RealFrameRate" to 120, "Index" to 2, "Codec" to "av1", "IsInterlaced" to true)) {
            val original = video.get(field)
            video.put(field, broken)
            lease().use { assertNull(prepare(it)) }
            video.put(field, original)
        }
        assertTrue(requests.none { it.method == "POST" })
    }

    @Test fun refusesChangedServerLocationMediaSourceSessionAndStreamBeforeOpeningAnything() = runBlocking {
        for (url in listOf("https://else.invalid" + offer, offer.replace(device, session), offer.replace(session, device),
            offer.replace(id, session), offer.replace(token, "wrong"), "$offer&DeviceID=wrong", "$offer&api_key=different",
            offer.replace("AudioStreamIndex=2", "AudioStreamIndex=3"), "$offer&SubtitleStreamIndex=5",
            offer.replace("VideoBitrate=3808000", "VideoBitrate=10000000"), offer.replace("aac", "mp3"),
            offer.replace("false", "true"), "$offer&static=true", offer.replace("h264", "hevc"))) {
            negotiated.put("TranscodingUrl", url)
            lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        }
        negotiated.put("TranscodingUrl", offer)
        for ((key, value) in listOf("DefaultAudioStreamIndex" to 3, "DefaultSubtitleStreamIndex" to 7,
            "SupportsTranscoding" to false, "RunTimeTicks" to 120000010L, "Id" to session)) {
            val original = negotiated.opt(key)
            negotiated.put(key, value)
            lease().use { assertNull(prepare(it)) }
            negotiated.put(key, original)
        }
        assertTrue(requests.all { it.url.host == "host.invalid" && !it.url.encodedPath.contains(".m3u8") &&
            !it.url.encodedPath.contains(".ts") && it.method != "DELETE" })
    }

    @Test fun noExternalSegmentsKeysHolesOrChangedTimings() = runBlocking {
        val swaps = listOf("hls1/main/0.ts" to "https://else.invalid/0.ts", "hls1/main/1.ts" to "hls1/main/0.ts",
            "runtimeTicks=60000000" to "runtimeTicks=0", "actualSegmentLengthTicks=60000000" to "actualSegmentLengthTicks=3",
            "DeviceId=$device" to "DeviceId=$session", "#EXTINF:" to "#EXT-X-KEY:METHOD=AES-128,URI=bad\n#EXTINF:",
            "#EXT-X-ENDLIST" to "", "#EXT-X-TARGETDURATION:6" to "#EXT-X-TARGETDURATION:2", "#EXTINF:6." to "#EXTINF:4.")
        for ((from, to) in swaps) {
            useSession()
            editManifest = { it.replace(from, to) }
            lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        assertTrue(requests.none { it.url.host != "host.invalid" || it.url.encodedPath.endsWith(".ts") })
    }

    @Test fun dismissalAfterNegotiationOrAChangedVersionNeverPublishes() = runBlocking {
        during = { if (it.url.encodedPath.endsWith("main.m3u8")) approve = false }
        lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        approve = true
        useSession()
        during = { if (it.url.encodedPath.endsWith("main.m3u8")) row.put("Etag", "changed") }
        lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        assertTrue(requests.none { it.url.encodedPath.endsWith(".ts") })
    }

    @Test fun interruptionAndLateDenialRetireJustTheConversion() = runBlocking {
        lease().use { original ->
            val route = checkNotNull(prepare(original))
            assertFalse(original.canConvertVideo())
            assertNull(prepare(original))
            val segment = route.bytes(route.handle).decodeToString().lines().first { it.endsWith("0.ts") }
            status = 403
            assertThrows(IOException::class.java) { route.bytes(segment) }
            assertFalse(route.active())
            assertTrue(original.active())
            assertTrue(cleaned.await(3, TimeUnit.SECONDS))
            useSession()
            val other = checkNotNull(prepare(original))
            assertThrows(IOException::class.java) { other.bytes(segment) }
            val current = other.bytes(other.handle).decodeToString().lines().first { it.endsWith("0.ts") }
            operator = false
            assertThrows(IOException::class.java) { other.bytes(current) }
            operator = true
            assertFalse(other.active())
            assertTrue(original.active())
            assertEquals(1, requests.count { it.url.encodedPath.endsWith(".ts") })
        }
    }

    @Test fun originalClosureCancelsAConversionDuringReadAndOnlyItsOwnEncoding() = runBlocking {
        val original = lease()
        val route = checkNotNull(prepare(original))
        val segment = route.bytes(route.handle).decodeToString().lines().first { it.endsWith("0.ts") }
        during = { if (it.url.encodedPath.endsWith(".ts")) original.close() }
        assertThrows(IOException::class.java) { route.bytes(segment) }
        assertFalse(route.active())
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        assertEquals(1, requests.count { it.method == "DELETE" })
        assertThrows(IOException::class.java) { route.bytes(route.handle) }
        assertFalse(original.active())
    }
    @Test fun onlyAFreshExplicitChoiceCanSwitchAndTheOriginalCanBeRestored() = runBlocking {
        val lease = lease()
        val proof = JellyfinTextEvidence(Any(), output, PlayerSubtitleSelection(Any(), Any(), null))
        var live = proof
        var active: JellyfinVideoRoute? = null
        var installs = 0
        var restored = 0
        val choice = JellyfinVideoChoice(lease, { live }, { { approve } }, { session ->
            installs++
            active = session
            true
        }, { active }, {
            restored++
            active?.close()
            active = null
        }, { true })
        val first = checkNotNull(choice.offer())
        live = proof.copy(load = Any())
        var accepted = 0
        coroutineScope { choice.confirm(first, this) { accepted++ } }
        assertTrue(requests.isEmpty())
        assertTrue(choice.failed)
        assertNull(choice.offered)
        live = proof
        choice.dismiss()
        coroutineScope { choice.confirm(first, this) { accepted++ } }
        assertTrue(requests.isEmpty())
        val confirmed = checkNotNull(choice.offer())
        assertTrue(requests.isEmpty())
        coroutineScope {
            choice.confirm(confirmed, this) { accepted++ }
            choice.confirm(confirmed, this) { accepted++ }
        }
        assertEquals(1, installs)
        assertEquals(1, accepted)
        choice.dismiss()
        val route = checkNotNull(choice.current())
        assertTrue(route.active())
        choice.original(route)
        choice.original(route)
        assertEquals(1, restored)
        assertFalse(route.active())
        assertTrue(lease.active())
        lease.close()
    }

    @Test fun aReplacedOriginalOrRejectedMountCleansTheNewSession() = runBlocking {
        val lease = lease()
        val proof = JellyfinTextEvidence(Any(), output, PlayerSubtitleSelection(Any(), Any(), null))
        var source = proof
        var mounted = 0
        val choice = JellyfinVideoChoice(lease, { source }, { { true } }, { mounted++; false }, { null }, {}, { true })
        during = { if (it.url.encodedPath.endsWith("/main.m3u8")) source = proof.copy(load = Any()) }
        coroutineScope { choice.confirm(checkNotNull(choice.offer()), this) { error("Stale switch") } }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        assertEquals(0, mounted)
        assertFalse(choice.loading)
        assertTrue(choice.failed)
        choice.dismiss()
        during = {}
        useSession()
        coroutineScope { choice.confirm(checkNotNull(choice.offer()), this) { error("Ignored mount") } }
        assertEquals(1, mounted)
        assertTrue(choice.failed)
        assertTrue(lease.active())
        lease.close()
    }

    @Test fun selectedAudioAndVideoSurviveEnumerationAndContainerOrder() = runBlocking {
        val proof = checkNotNull(negotiated.getJSONArray("MediaStreams"))
        for (v in listOf("h264", "hevc", "av1", "vp9")) {
            for (a in listOf("aac", "ac3", "eac3", "opus", "flac")) {
                video.put("Codec", v)
                audio.put("Codec", a)
                for (reverse in listOf(false, true)) {
                    useSession()
                    proof.put(if (reverse) 1 else 0, JSONObject(video.toString()))
                    proof.put(if (reverse) 0 else 1, JSONObject(audio.toString()))
                    lease().use { current ->
                        val route = current.compatibleVideo(output.copy(video = v, audio = a), JellyfinCaptionRead { true }) {
                            it.width == 1920 && it.height == 1080 && it.channels == 2 && it.sampleRate == 48000
                        }
                        assertNotNull(route)
                    }
                }
            }
        }
        assertEquals(40, requests.count { it.method == "POST" })
        assertTrue(requests.none { it.url.encodedPath.endsWith(".ts") })
    }

    @Test fun explicitCancellationWhileTheServerPreparesItsManifestCleansOnlyTheAdmittedSession() = runBlocking {
        val started = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        during = { request ->
            if (request.url.encodedPath.endsWith("/main.m3u8")) {
                started.countDown()
                check(proceed.await(5, TimeUnit.SECONDS))
            }
        }
        lease().use { original ->
            val negotiating = async(Dispatchers.Default) { prepare(original) }
            assertTrue(started.await(3, TimeUnit.SECONDS))
            negotiating.cancel()
            proceed.countDown()
            negotiating.join()
            assertTrue(cleaned.await(3, TimeUnit.SECONDS))
            assertEquals(1, requests.count { it.method == "DELETE" })
            assertTrue(original.active())
        }
    }

    @Test fun malformedTransportStreamIsNeverReturnedToThePlayer() = runBlocking {
        lease().use { original ->
            val route = checkNotNull(prepare(original))
            segmentBody = "Not a video"
            val segment = route.bytes(route.handle).decodeToString().lines().first { it.endsWith("0.ts") }
            assertThrows(IOException::class.java) { route.bytes(segment) }
            assertTrue(original.active())
            assertFalse(route.active())
        }
    }

    @Test fun refusesOriginalDenialsBeforeAskingForPlaybackInfo() = runBlocking {
        for ((target, field) in listOf(file to "SupportsTranscoding", row to "SupportsTranscoding", row to "SupportsDirectPlay")) {
            val value = target.opt(field)
            for (denial in listOf(false, "true", 1, JSONObject.NULL)) {
                target.put(field, denial)
                lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
                assertTrue(requests.none { it.method == "POST" })
            }
            target.put(field, value)
        }
    }

    @Test fun rechecksOriginalPermissionsAfterObtainingTheManifest() = runBlocking {
        during = { if (it.url.encodedPath.endsWith("/main.m3u8")) file.put("SupportsTranscoding", false) }
        lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        assertEquals(1, requests.count { it.method == "DELETE" })
        assertEquals(2, requests.count { it.url.encodedPath.endsWith("/Items") })
        assertTrue(requests.none { it.url.encodedPath.endsWith(".ts") })
    }

    @Test fun sameFileNameDoesNotProveTheSameFullPath() = runBlocking {
        negotiated.put("Path", "/other/movie.mkv")
        lease().use { assertNull(prepare(it)) }
        assertTrue(requests.none { it.url.encodedPath.endsWith(".m3u8") })
        negotiated.put("Path", file.getString("Path"))
        row.put("Path", "/another/movie.mkv")
        lease().use { assertNull(prepare(it)) }
        assertEquals(1, requests.count { it.method == "POST" })
        row.remove("Path")
        during = { if (it.url.encodedPath.endsWith("/main.m3u8")) file.put("Path", "/new/movie.mkv") }
        lease().use { assertNull(prepare(it)); assertTrue(it.active()) }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
    }

    @Test fun refusesToBroadenNegotiatedVideoAudioOrSegmentLimits() = runBlocking {
        for (url in listOf("$offer&MaxWidth=640", "$offer&MaxHeight=360", "$offer&MaxFramerate=24",
            "$offer&AudioSampleRate=32000", "$offer&MaxFramerate=no", offer.replace("SegmentLength=6", "SegmentLength=12"))) {
            negotiated.put("TranscodingUrl", url)
            lease().use { assertNull(prepare(it)) }
        }
        assertTrue(requests.none { it.url.encodedPath.endsWith(".m3u8") })
        negotiated.put("TranscodingUrl", "$offer&MaxWidth=1920&MaxHeight=1080&MaxFramerate=30&AudioSampleRate=48000")
        lease().use { assertNotNull(prepare(it)) }
        val manifest = requests.single { it.url.encodedPath.endsWith(".m3u8") }.url
        assertEquals("1920", manifest.queryParameter("MaxWidth"))
        assertEquals("1080", manifest.queryParameter("MaxHeight"))
    }

    @Test fun aPendingStopCannotCancelAReplacementEvenOnAnotherMount() = runBlocking {
        val respond = CountDownLatch(1)
        during = { if (it.method == "DELETE") check(respond.await(5, TimeUnit.SECONDS)) }
        try {
            lease().use { original ->
                checkNotNull(prepare(original)).close()
                assertTrue(cleaned.await(3, TimeUnit.SECONDS))
                assertNull(prepare(original))
                useSession(session.uppercase())
                lease().use { assertNull(prepare(it)) }
                assertEquals(1, requests.count { it.url.encodedPath.endsWith(".m3u8") })
                assertEquals(1, requests.count { it.method == "DELETE" })
                useSession()
                assertNotNull(prepare(original))
            }
        } finally {
            respond.countDown()
        }
    }

    @Test fun concurrentNegotiationsCanNeverPublishOrDeleteAnOwnersSession() = runBlocking {
        val opening = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        during = { request ->
            if (request.url.encodedPath.endsWith("/main.m3u8") && opening.count != 0L) {
                opening.countDown()
                check(proceed.await(5, TimeUnit.SECONDS))
            }
        }
        lease().use { original ->
            val first = async(Dispatchers.Default) { prepare(original) }
            try {
                assertTrue(opening.await(3, TimeUnit.SECONDS))
                assertNull(prepare(original))
                assertEquals(1, requests.count { it.url.encodedPath.endsWith(".m3u8") })
                assertTrue(requests.none { it.method == "DELETE" })
            } finally {
                proceed.countDown()
            }
            assertTrue(checkNotNull(first.await()).active())
        }
        assertTrue(cleaned.await(3, TimeUnit.SECONDS))
        assertEquals(1, requests.count { it.method == "DELETE" })
    }
}
