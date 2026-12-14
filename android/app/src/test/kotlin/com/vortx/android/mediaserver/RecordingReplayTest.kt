package com.vortx.android.mediaserver

import com.vortx.android.engine.ArchiveReplayPolicy
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.Dns
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RecordingReplayTest {
    private val user = "ab".repeat(16)
    private val channel = "cd".repeat(16)
    private val recording = "ef".repeat(16)
    private val token = "SYNTHETIC-PRIVATE"
    private val start = "2026-12-14T09:00:00Z"
    private val stop = "2026-12-14T10:00:00Z"
    private fun page(vararg rows: JSONObject) = JSONObject().put("Items", JSONArray(rows.toList()))
        .put("TotalRecordCount", rows.size).put("StartIndex", 0).toString()

    private inner class Fixture(overridePolicy: ArchiveReplayPolicy? = null) {
        var current = true
        var native = true
        var elapsed = 500L
        var date: String? = "Mon, 14 Dec 2026 10:05:00 GMT"
        var tag: String? = "\"strong-file\""
        var original = recordingIndex()
        var failure: Pair<String, Int>? = null
        var after: (String) -> Unit = {}
        var afterDecision: (JSONObject) -> JSONObject = { it }
        val refused = mutableListOf<Int>()
        val requests = mutableListOf<Request>()
        val queries = mutableListOf<JSONObject>()
        val profile = JSONObject("""{"Id":"$user","Policy":{"IsDisabled":false,"EnableLiveTvAccess":true,
            "EnableMediaPlayback":true,"EnableLiveTvManagement":false}}""")
        val row = JSONObject("""{"Id":"$recording","Type":"Recording","Name":"Bulletin","Status":"Completed",
            "StartDate":"$start","EndDate":"$stop","ChannelId":"$channel","Etag":"fixture-1"}""")
        val source = JSONObject("""{"Id":"$recording","Protocol":"File","IsRemote":false,"SupportsDirectPlay":true,
            "RequiresOpening":false,"IsInfiniteStream":false,"Container":"mp4",
            "Size":${original.size},"RunTimeTicks":36000000000}""")
        val item = JSONObject("""{"Id":"$recording","Type":"Recording","PlayAccess":"Full","Etag":"fixture-1"}""")
            .put("MediaSources", JSONArray().put(source))
        var duplicate = false
        private val client = MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests.add(request)
            val path = request.url.encodedPath.removePrefix("/site")
            val body = when (path) {
                "/Users/Me" -> profile.toString()
                "/LiveTv/Info" -> """{"IsEnabled":true,"EnabledUsers":["$user"]}"""
                "/LiveTv/Channels" -> page(JSONObject("""{"Type":"TvChannel","Id":"$channel","Name":"News"}"""))
                "/LiveTv/Recordings" -> if (duplicate) page(row, row) else page(row)
                "/Items" -> page(item)
                "/Videos/$recording/stream" -> "fixture"
                else -> error("No other routes")
            }
            after(path)
            val file = path.startsWith("/Videos/")
            val partial = file && request.header("Range") != null
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(failure?.takeIf { it.first == path }?.second ?: if (partial) 206 else 200)
                .message("fixture").apply { date?.let { header("Date", it) } }
                .apply {
                    if (file) tag?.let { header("ETag", it) }
                    if (partial) header("Content-Range", "bytes 0-${original.lastIndex}/${original.size}")
                }.body(if (file) original.toResponseBody() else body.toResponseBody()).build()
        }.build()
        private val policy = overridePolicy ?: ArchiveReplayPolicy("viewer", { native }) { input ->
            queries.add(input)
            afterDecision(JSONObject().put("kind", "archive_replay").put("version", 1)
                .put("recordingRef", input.getLong("recordingRef"))
                .put("startMs", input.getLong("authorizedStartMs"))
                .put("endMs", input.getLong("authorizedEndMs")))
        }
        val library = ServerLibrary(MediaServerConfig(MediaServerKind.JELLYFIN, "https://fixture.invalid/site",
            token, user, UUID.randomUUID(), "Server", emptyList()), "client", { current }, { refused.add(it) },
            MediaServerHttp(client), replayPolicy = { policy }, elapsedMs = { elapsed }) { Instant.parse("2026-12-14T10:05:00Z") }
        suspend fun row() = library.shelves.single { it.label == "Recordings" }.page(0).rows.single()
        suspend fun replay() = checkNotNull(row().replay)
    }

    internal suspend fun replayWith(policy: ArchiveReplayPolicy) = Fixture(policy).replay().open()

    @Test fun guideAndRecordingsOpenOnlyTheExactPrivateFileAfterExplicitPermission() = runBlocking {
        val f = Fixture()
        val channelRow = f.library.shelves.single { it.label == "TV guide" }.page(0).rows.single()
        val archive = requireNotNull(channelRow.shelves.single().archive)
        val selected = archive.page(0).rows.single()
        assertTrue(f.queries.isEmpty())
        assertFalse(f.requests.any { it.url.encodedPath.endsWith("/Items") })
        val playable = requireNotNull(requireNotNull(selected.replay).open())
        val lease = playable.playbackLease as MediaServerPlayback
        try {
            assertEquals("Bulletin", playable.title)
            assertTrue(playable.url.startsWith("vortx-server://media/"))
            assertFalse(playable.toString().contains(token))
            assertTrue(playable.headers.isEmpty())
            assertFalse(playable.isLive)
            assertEquals(2, f.requests.count { it.url.encodedPath.endsWith("/LiveTv/Recordings") })
            val query = f.queries.single()
            assertEquals("archive_replay", query.getString("kind"))
            assertEquals("viewer", query.getString("profileId"))
            assertEquals(true, query.opt("explicitReplay"))
            assertEquals(true, query.opt("clearOriginal"))
            for (sensitive in listOf(token, channel, user, recording, "Bulletin", "fixture.invalid", "fixture-1")) {
                assertFalse(query.toString().contains(sensitive))
            }
            assertEquals(Instant.parse(start).toEpochMilli(), query.getLong("selectedStartMs"))
            assertEquals(Instant.parse(stop).toEpochMilli(), query.getLong("archiveEndMs"))
            assertEquals(Instant.parse("2026-12-14T10:05:00Z").toEpochMilli(), query.getLong("serverDateMs"))
            assertEquals("bytes=0-${f.original.lastIndex}", f.requests.last().header("Range"))
            lease.release(lease.open(playable.url, 0, -1))
            assertEquals(f.tag, f.requests.last().header("If-Match"))
            assertEquals("/site/Videos/$recording/stream", f.requests.last().url.encodedPath)
            assertEquals("true", f.requests.last().url.queryParameter("static"))
            assertEquals(recording, f.requests.last().url.queryParameter("mediaSourceId"))
            assertTrue(f.requests.all { it.url.host == "fixture.invalid" && token !in it.url.toString() &&
                it.header("Authorization").orEmpty().contains(token) })
            f.native = false
            assertFalse(lease.active())
        } finally {
            lease.close()
        }
    }

    @Test fun noReplayFromUnattributedIncompleteOrChangedBroadcasts() = runBlocking {
        for (field in listOf("Id", "ChannelId", "StartDate", "EndDate", "Status", "Etag")) {
            val f = Fixture()
            val select = f.replay()
            f.row.remove(field)
            assertNull(select.open())
            assertTrue(f.queries.isEmpty())
        }
        for (edit in listOf<(Fixture) -> Unit>(
            { it.row.put("ChannelId", user) }, { it.row.put("StartDate", "2026-12-14T08:59:00Z") },
            { it.row.put("Status", "InProgress") }, { it.row.put("Etag", "changed") },
            { it.duplicate = true }, { it.profile.getJSONObject("Policy").put("EnableMediaPlayback", false) },
            { it.profile.put("Id", channel) }, { it.date = null }, { it.date = "bad" },
        )) {
            val f = Fixture()
            val select = f.replay()
            edit(f)
            assertNull(select.open())
            assertTrue(f.queries.isEmpty())
        }
        val f = Fixture()
        f.row.put("Status", "InProgress")
        assertNull(f.row().replay)
    }

    @Test fun ambiguousProtectedAndIndirectCopiesCannotAcquireReplayGrants() = runBlocking {
        for (edit in listOf<(Fixture) -> Unit>(
            { it.item.put("PlayAccess", "None") }, { it.item.put("Id", channel) },
            { it.item.put("Status", "Cancelled") }, { it.item.put("Name", "Different") },
            { it.row.put("MediaSources", JSONArray().put(it.source.put("IsEncrypted", true))) },
            { it.item.put("Etag", "changed") }, { it.source.put("Id", user) },
            { it.source.put("RunTimeTicks", 36000000001L) }, { it.source.put("Size", 0) },
            { it.source.put("IsEncrypted", true) }, { it.original = recordingIndex(video = "encv") },
            { it.source.put("IsProtected", true) }, { it.source.put("Protocol", "Http") },
            { it.source.put("IsInfiniteStream", true) }, { it.source.put("RequiresOpening", true) },
            { it.source.put("SupportsDirectPlay", false) }, { it.source.put("IsRemote", true) },
            { it.item.getJSONArray("MediaSources").put(it.source) }, { it.tag = "W/\"weak\"" }, { it.tag = null },
        )) {
            val f = Fixture()
            val select = f.replay()
            edit(f)
            assertNull(select.open())
            assertTrue(f.queries.isEmpty())
        }
    }

    @Test fun staleAuthorityDenialsAndUnknownEngineNeverFallThroughToLive() = runBlocking {
        for (path in listOf("/Users/Me", "/LiveTv/Info", "/LiveTv/Recordings", "/Items")) {
            val f = Fixture()
            val select = f.replay()
            f.after = { if (it == path) f.current = false }
            assertNull(select.open())
            assertEquals("/site$path", f.requests.last().url.encodedPath)
            assertTrue(f.queries.isEmpty())
            val denied = Fixture()
            val held = denied.replay()
            denied.failure = path to 403
            assertNull(held.open())
            assertTrue(denied.refused.isEmpty())
            assertTrue(denied.library.current())
        }
        for (reply in listOf<(JSONObject) -> JSONObject>(
            { JSONObject().put("kind", "error") }, { it.put("version", "1") }, { it.put("extra", 1) },
            { it.put("endMs", it.getLong("endMs") + 1000) }, { it.put("recordingRef", -1) },
            { throw UnsatisfiedLinkError() },
        )) {
            val f = Fixture()
            f.afterDecision = reply
            assertNull(f.replay().open())
            val probe = f.requests.single { "/Videos/" in it.url.encodedPath }
            assertNotNull(probe.header("Range"))
        }
    }

    @Test fun changedFileIsRejectedOnThePlayerRequest() = runBlocking {
        val f = Fixture()
        val playable = requireNotNull(f.replay().open())
        val lease = playable.playbackLease as MediaServerPlayback
        try {
            f.tag = "\"replacement\""
            assertTrue(runCatching { lease.open(playable.url, 0, -1) }.isFailure)
            assertEquals("\"strong-file\"", f.requests.last().header("If-Match"))
        } finally { lease.close() }
    }

    @Test fun ownerRetirementOrDismissalAtFinalDecisionCannotPublishAPlayable() = runBlocking {
        val f = Fixture()
        val held = f.replay()
        val before = f.requests.size
        assertNull(held.open { false })
        assertEquals(before, f.requests.size)
        f.afterDecision = { f.native = false; it }
        assertNull(held.open())
        assertEquals(1, f.queries.size)
        val late = Fixture()
        late.afterDecision = { late.elapsed += 30_001; it }
        assertNull(late.replay().open())
        val retired = Fixture()
        val stale = retired.replay()
        retired.current = false
        assertFalse(retired.library.current())
        retired.current = true
        assertNull(stale.open())
        assertTrue(retired.queries.isEmpty())
    }
}
