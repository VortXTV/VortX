package com.vortx.android.mediaserver

import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerSourceSwitchCoordinator
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SkipSegment
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ServerSegmentReaderTest {
    private val base = "https://server.invalid/prefix"
    private val secret = "private-credential"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, secret, "user",
        UUID.randomUUID(), "Server", listOf(base))
    private val id = "2f5df28a0bbd4689a393ac12e43cbf37"
    private val runtime = 1_200_000L
    private val hit = MediaServerHit(config.kind, id, "Film", "movie", "mkv", 1080,
        requireNotNull(JellyfinProvider(config).streamUrl(id, id, "mkv")), config.id, "Server",
        8000000000L, "film.mkv", mediaSourceId = id, editionId = id, partId = id, mediaSourceCount = 1,
        durationMs = runtime, itemVersion = "etag")
    private val plex = config.copy(kind = MediaServerKind.PLEX, userId = "",
        baseUrl = "https://unused.invalid", urls = listOf("https://unused.invalid", base))
    private val partKey = "/library/parts/3/1234/film.mkv"
    private val plexHit = hit.copy(kind = plex.kind, itemId = "1", editionId = "2", partId = "3",
        streamUrl = base + partKey + "?X-Plex-Token=" + secret, mediaSourceId = null, itemVersion = null)
    private var live = true
    private var observedDuration = runtime
    private val requests = mutableListOf<Request>()
    private var responseCode = 200
    private var reply: (Request) -> String = { error("Unexpected marker request") }
    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No DNS in fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        requests += request
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(responseCode).message("fixture")
            .body(reply(request).toResponseBody()).build()
    }.build()

    private fun play(server: MediaServerConfig = config, version: MediaServerHit = hit): Playable {
        val row = MediaServerSelection(server, version, { live }, { error("Not a playback refusal") }, calls)
        return row.resolve(row.row.copy(nativePlaybackToken = "native")) { live }
    }

    private suspend fun read(playable: Playable): List<SegmentCandidate> =
        playable.serverSegmentReader(observedDuration)?.let { reader ->
            ServerSegmentReader.Choice().picked().resolve(reader, playable) { observedDuration }.markers
        }.orEmpty()

    private fun marker() = JSONObject().put("Type", "Intro").put("ItemId", id)
        .put("StartTicks", 0L).put("EndTicks", 187500000L)

    private fun item() = JSONObject().put("Id", id).put("Type", "Movie").put("Etag", "etag").put("PlayAccess", "Full")
        .put("MediaSources", JSONArray().put(JSONObject().put("Id", id).put("Size", hit.sizeBytes)
            .put("Container", "mkv").put("RunTimeTicks", runtime * 10000L)))

    private fun items(vararg values: JSONObject) = JSONObject().put("Items", JSONArray(values.toList())).toString()

    /** The Jellyfin DTO has no Etag, PlayAccess or CanDownload unless explicitly requested. */
    private fun projected(request: Request): String {
        if (request.url.encodedPath.endsWith("/MediaSegments/" + id)) return items(marker())
        val fields = request.url.queryParameter("Fields").orEmpty().split(',')
        val type = request.url.queryParameter("IncludeItemTypes") ?: "Movie"
        val row = item().put("Name", "Film").put("Type", type).put("CanDownload", true)
            .put("ProviderIds", JSONObject().put("Imdb", "tt123"))
        if (type == "Episode") row.put("ParentIndexNumber", 1).put("IndexNumber", 2)
        for (field in listOf("ProviderIds", "MediaSources", "CanDownload", "Etag", "PlayAccess")) {
            if (field !in fields) row.remove(field)
        }
        return items(row)
    }

    @Test fun realProviderRequestsTheVersionOnBothDiscoveryRoutesAndTheFreshReadOnlyForJellyfin() = runBlocking {
        reply = ::projected
        val jellyfin = JellyfinProvider(config, MediaServerHttp(calls))
        val movie = jellyfin.editionsByImdb("tt123", null, null).single()
        assertEquals("etag", movie.itemVersion)
        assertEquals(true, movie.canDownload)
        assertEquals("etag", jellyfin.editionsByTitle("Film", null, null, null).single().itemVersion)
        assertEquals("etag", jellyfin.editionsByImdb("tt123", 1, 2).single().itemVersion)
        val show = requests.single { it.url.queryParameter("IncludeItemTypes") == "Series" }
        assertEquals("ProviderIds", show.url.queryParameter("Fields"))
        assertEquals(1, read(play(version = movie)).size)
        assertEquals(setOf("MediaSources", "PlayAccess", "Etag"),
            requests.last().url.queryParameter("Fields")!!.split(',').toSet())
        val emby = JellyfinProvider(config.copy(kind = MediaServerKind.EMBY), MediaServerHttp(calls))
        val other = emby.editionsByImdb("tt123", null, null).single()
        assertNull(other.itemVersion)
        assertNull(other.canDownload)
        assertEquals("ProviderIds,Path,MediaSources,MediaStreams", requests.last().url.queryParameter("Fields"))
    }

    @Test fun defaultFocusCancelAndHiddenStatesNeverReadAndRetryNeedsAnotherPick() = runBlocking {
        val playable = play()
        val reader = requireNotNull(playable.serverSegmentReader(runtime))
        suspend fun load(choice: ServerSegmentReader.Choice) = choice.resolve(reader, playable) { runtime }
        val initial = ServerSegmentReader.Choice()
        assertSame(initial, load(initial))
        val checking = initial.picked()
        assertTrue(checking.checking)
        val cancelled = checking.picked()
        assertSame(cancelled, load(cancelled))
        assertTrue(requests.isEmpty())
        reply = { items() }
        val noTimes = load(cancelled.picked())
        assertEquals(emptyList<SegmentCandidate>(), noTimes.markers)
        assertSame(noTimes, load(noTimes))
        assertEquals(1, requests.size)
        reply = { if (it.url.encodedPath.endsWith("/Items")) items(item()) else items(marker()) }
        val shown = load(noTimes.picked())
        assertEquals(1, shown.markers?.size)
        assertSame(shown, load(shown))
        val hidden = shown.picked()
        assertNull(load(hidden).markers)
        assertEquals(3, requests.size)
    }

    @Test fun mountedSingleFileOnlyReadsScopedJellyfinMetadataWithPrivateHeaders() = runBlocking {
        val playable = play()
        assertTrue(requests.isEmpty())
        reply = { request ->
            if (request.url.encodedPath.endsWith("/Items")) items(item()) else items(marker(),
                marker().put("Type", "Outro").put("StartTicks", 11000000000L).put("EndTicks", 12000000000L),
                marker().put("Type", "Commercial"))
        }
        val segments = read(playable)
        assertEquals(listOf(SkipSegment.Kind.INTRO, SkipSegment.Kind.CREDITS), segments.map { it.kind })
        assertTrue(segments.all { it.source == SegmentCandidate.Source.SERVER })
        assertEquals(18.75, segments.first().end, 0.0)
        assertEquals(listOf("/prefix/MediaSegments/" + id, "/prefix/Items"), requests.map { it.url.encodedPath })
        assertEquals(id, requests.last().url.queryParameter("Ids"))
        assertEquals("user", requests.last().url.queryParameter("UserId"))
        assertTrue(requests.all { it.method == "GET" && it.url.host == "server.invalid" &&
            !it.url.toString().contains(secret) && it.header("Authorization")?.contains(secret) == true })
        assertFalse(segments.toString().contains(id))
        assertFalse(java.util.Objects.toString(requireNotNull(playable.serverSegmentReader(runtime))).contains(secret))
        playable.playbackLease?.close()
        assertNull(playable.serverSegmentReader(runtime))
    }

    @Test fun noReadsForAmbiguousSourcesUnverifiedDurationOrWrongHandle() = runBlocking {
        for (other in listOf(hit.copy(hasAlternateCuts = true), hit.copy(mediaSourceCount = 2),
            hit.copy(mediaSourceCount = null), hit.copy(itemVersion = null), hit.copy(durationMs = null),
            hit.copy(sizeBytes = 0), hit.copy(itemId = "other",
                streamUrl = requireNotNull(JellyfinProvider(config).streamUrl("other", id, "mkv"))))) {
            assertTrue(read(play(version = other)).isEmpty())
        }
        val playable = play()
        assertNull(playable.serverSegmentReader(0L))
        assertNull(playable.serverSegmentReader(runtime + 1))
        assertNull(playable.copy(url = "different").serverSegmentReader(runtime))
        assertNull(playable.copy(isLive = true).serverSegmentReader(runtime))
        assertNull(playable.copy(isTrailer = true).serverSegmentReader(runtime))
        assertNull(play(plex, plexHit.copy(hasAlternateCuts = true)).serverSegmentReader(runtime))
        val emby = config.copy(kind = MediaServerKind.EMBY)
        assertNull(play(emby, hit.copy(kind = emby.kind,
            streamUrl = requireNotNull(JellyfinProvider(emby).streamUrl(id, id, "mkv")))).serverSegmentReader(runtime))
        live = false
        assertNull(playable.serverSegmentReader(runtime))
        assertTrue(requests.isEmpty())
    }

    @Test fun jellyfinCannotBorrowAMarkerFromADifferentCutOrMalformedTimeline() = runBlocking {
        val playable = play()
        for (bad in listOf(marker().put("ItemId", UUID.randomUUID().toString()), marker().put("Type", "intro"),
            marker().put("StartTicks", -1), marker().put("EndTicks", 1.1), marker().put("EndTicks", "1e8"),
            marker().put("EndTicks", runtime * 10000L + 1), marker().put("EndTicks", Long.MAX_VALUE))) {
            reply = { if (it.url.encodedPath.endsWith("/Items")) items(item()) else items(bad) }
            assertTrue(read(playable).isEmpty())
        }
        for (bad in listOf(item().put("Etag", "new"), item().put("PlayAccess", "None"),
            item().put("PartCount", 2), item().put("Id", "wrong"),
            item().apply { getJSONArray("MediaSources").put(JSONObject()) },
            item().apply { getJSONArray("MediaSources").getJSONObject(0).put("Size", 1) },
            item().apply { getJSONArray("MediaSources").getJSONObject(0).put("RunTimeTicks", 10000) })) {
            reply = { if (it.url.encodedPath.endsWith("/Items")) items(bad) else items(marker()) }
            assertTrue(read(playable).isEmpty())
        }
    }

    @Test fun revocationOrDurationChangeBetweenReadsPreventsTheSecondRequest() = runBlocking {
        val playable = play()
        reply = { observedDuration++; items(marker()) }
        assertTrue(read(playable).isEmpty())
        assertEquals(1, requests.size)
        observedDuration = runtime
        reply = { live = false; items(marker()) }
        assertTrue(read(playable).isEmpty())
        assertEquals(2, requests.size)
    }

    @Test fun choicesCannotBorrowAnotherLeaseOrFinishACancelledCheckOnRetry() = runBlocking {
        val playable = play()
        val reader = requireNotNull(playable.serverSegmentReader(runtime))
        val checking = ServerSegmentReader.Choice().picked()
        assertTrue(checking.resolve(reader, play()) { runtime }.markers.isNullOrEmpty())
        assertTrue(requests.isEmpty())
        var current = checking
        reply = {
            current = current.picked().picked() // cancel, then request again before the old response arrives
            items(marker())
        }
        val stale = checking.resolve(reader, playable) { runtime }
        assertTrue(stale.markers.isNullOrEmpty())
        assertTrue(current.checking)
        assertNotSame(checking, current)
        assertEquals(1, requests.size)
    }

    @Test fun exitAndSourceReplacementRetireTheDispatchBeforeDisposalEvenIfTheOldEngineIsStillPlaying() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val playable = play()
        val reader = requireNotNull(playable.serverSegmentReader(runtime))
        for (exit in listOf(true, false)) {
            val session = coordinator.replaceOuterSession()
            val mounted = requireNotNull(coordinator.captureSourceWitness(session))
            requests.clear()
            reply = {
                if (exit) coordinator.invalidateIfCurrent(session)
                else {
                    val switch = requireNotNull(coordinator.beginRequest(session))
                    coordinator.finishIfCurrent(switch) {}
                }
                items(marker())
            }
            val result = ServerSegmentReader.Choice().picked().resolve(reader, playable) {
                if (mounted()) runtime else 0L
            }
            assertFalse(mounted())
            assertEquals(1, requests.size)
            assertTrue(result.markers.isNullOrEmpty())
        }
    }

    @Test fun optionalMetadataDenialMalformedOrOversizeNeverChangesPlaybackAuthority() = runBlocking {
        val playable = play()
        for (status in listOf(302, 401, 403, 404, 500)) {
            responseCode = status
            reply = { items(marker()) }
            assertTrue(read(playable).isEmpty())
        }
        responseCode = 200
        for (body in listOf("not JSON", items(marker()) + " ".repeat(1048577))) {
            reply = { body }
            assertTrue(read(playable).isEmpty())
        }
        assertTrue(playable.providerIsCurrent())
        assertNull(playable.serverPlaybackIssue())
    }

    private fun plexItem() = JSONObject().put("ratingKey", "1").put("type", "movie")
        .put("Media", JSONArray().put(JSONObject().put("id", "2").put("Part",
            JSONArray().put(JSONObject().put("id", "3").put("key", partKey)
                .put("size", hit.sizeBytes).put("duration", runtime)))))
        .put("Marker", JSONArray().put(JSONObject().put("type", "intro")
            .put("startTimeOffset", 1000).put("endTimeOffset", 40800)))

    private fun plexBody(data: JSONObject) =
        JSONObject().put("MediaContainer", JSONObject().put("Metadata", JSONArray().put(data))).toString()

    @Test fun plexRecognizesDocumentedCreditAndClientCreditsWithIntegerIdsAndMillisecondOffsets() = runBlocking {
        val playable = play(plex, plexHit)
        for (type in listOf("credit", "credits", "commercial", "bookmark", "resume")) {
            val data = plexItem().put("ratingKey", 1)
            data.getJSONArray("Media").getJSONObject(0).put("id", 2).getJSONArray("Part").getJSONObject(0).put("id", 3)
            data.getJSONArray("Marker").getJSONObject(0).put("type", type)
                .put("startTimeOffset", 1125125).put("endTimeOffset", 1200000)
            reply = { plexBody(data) }
            val markers = read(playable)
            if (type == "credit" || type == "credits") {
                assertEquals(SkipSegment.Kind.CREDITS, markers.single().kind)
                assertEquals(1125.125, markers.single().start, 0.0)
            } else assertTrue(markers.isEmpty())
        }
    }

    @Test fun plexRequiresTheExactSelectedHostItemMediaPartAndTimelineInTheMarkerResponse() = runBlocking {
        val playable = play(plex, plexHit)
        reply = { plexBody(plexItem()) }
        val marker = read(playable).single()
        assertEquals(1.0, marker.start, 0.0)
        assertEquals(40.8, marker.end, 0.0)
        val request = requests.single()
        assertEquals("server.invalid", request.url.host)
        assertEquals("/prefix/library/metadata/1", request.url.encodedPath)
        assertEquals("1", request.url.queryParameter("includeMarkers"))
        assertEquals(secret, request.header("X-Plex-Token"))
        assertFalse(request.url.toString().contains(secret))
        for (bad in listOf(plexItem().put("ratingKey", "7"), plexItem().put("editionTitle", "Cut"),
            plexItem().apply { getJSONArray("Media").put(JSONObject()) },
            plexItem().apply { getJSONArray("Media").getJSONObject(0).put("id", "7") },
            plexItem().apply { getJSONArray("Media").getJSONObject(0).getJSONArray("Part").put(JSONObject()) },
            plexItem().apply { getJSONArray("Marker").getJSONObject(0).put("endTimeOffset", runtime + 1) })) {
            reply = { plexBody(bad) }
            assertTrue(read(playable).isEmpty())
        }
        for ((key, value) in listOf("id" to "7", "size" to 1, "duration" to runtime - 1,
            "key" to "/library/parts/3/1234/other.mkv", "accessible" to false)) {
            val bad = plexItem()
            bad.getJSONArray("Media").getJSONObject(0).getJSONArray("Part").getJSONObject(0).put(key, value)
            reply = { plexBody(bad) }
            assertTrue(read(playable).isEmpty())
        }
        reply = { live = false; plexBody(plexItem()) }
        assertTrue(read(playable).isEmpty())
    }
}
