package com.vortx.android.skip

import com.vortx.android.downloads.DownloadedPlaybackAdmission
import com.vortx.android.downloads.DownloadedSelection
import com.vortx.android.integrations.buildMediaRef
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.extras.SkipEditPolicy.Submission
import com.vortx.android.player.extras.skipSubmissionSeason
import com.vortx.android.player.extras.skipSubmissionVideoId
import com.vortx.android.skip.SkipDBClient.Destinations
import com.vortx.android.skip.SkipDBClient.Outcome
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.util.concurrent.ConcurrentLinkedQueue

class SkipDBSubmissionTest {
    private val all = Destinations("community-test", "https://mirror.invalid", "mirror-test")
    private val none = Destinations(null, null, null)
    private val film = Submission(false, "tt1234567", null, null, "intro", 1000, 21000, null, "tt1234567")
    private val episode = Submission(true, "tt1234567", 0, 1, "recap", 0, 20000, 20000, "tt1234567:0:1")

    @Test fun realMediaRefOnlyRecoversSeasonZeroFromExactMountedVideo() = runBlocking {
        val special = Episode("tt1234567:0:3", "Special", 0, 3)
        val media = requireNotNull(buildMediaRef(MediaType.SERIES, film.imdbId, special, null, null))
        assertNull(media.season) // Keep the external scrobble contract unchanged.
        val bound = Playable("https://media.invalid", "Special", mediaRef = media, watchPartyVideoId = special.id)
        val context = PlaybackContext(PlaybackContext.Owner("local", true), film.imdbId, special.id, "series", 0, 3,
            special.title, null, PlaybackContext.Provenance(null, null, false, null, null))
        fun draft(playable: Playable): Submission {
            val ref = requireNotNull(playable.mediaRef)
            return Submission(ref.isSeries, requireNotNull(ref.imdb), skipSubmissionSeason(playable), ref.episode,
                "recap", 0, 20000, null, skipSubmissionVideoId(playable))
        }
        val good = listOf(bound, bound.copy(playbackContext = context),
            bound.copy(watchPartyVideoId = null, playbackContext = context, mediaRef = context.toMediaRef()))
        for (playable in good) {
            val edit = draft(playable)
            assertNull(edit.issue)
            val result = SkipDBClient.submit(edit, all, { true }, { all }) { _, _, body, _ ->
                val json = JSONObject(body)
                assertEquals(0, json.getInt("season"))
                assertEquals(3, json.getInt("episode"))
                SkipHttp.Result(201, """{"status":"approved"}""")
            }
            assertTrue(result.stored)
            assertEquals(3, result.receipts.size)
        }
        val ordinary = bound.copy(watchPartyVideoId = "tt1234567:1:3", mediaRef = media.copy(season = 1))
        val ordinaryContext = context.copy(videoId = "tt1234567:1:3", season = 1)
        val explicit = bound.copy(mediaRef = media.copy(season = 0))
        fun selected(id: String = film.imdbId, video: String = "opaque", season: Int = 1, episode: Int = 3) =
            requireNotNull(MountedSkipIdentity.create("series", id, video, season, episode, saved = false))
        val ambiguous = ordinary.copy(watchPartyVideoId = "opaque")
        val opaque = ambiguous.copy(skipIdentity = selected())
        assertEquals(1, draft(opaque).season)
        listOf(opaque, ordinary, ordinary.copy(playbackContext = ordinaryContext), explicit,
            explicit.copy(playbackContext = context)).forEach { assertNull(draft(it).issue) }
        val invalid = listOf(ambiguous, opaque.copy(skipIdentity = selected(episode = 4)),
            opaque.copy(skipIdentity = selected(season = 2)), opaque.copy(skipIdentity = selected(id = "tt7654321")),
            opaque.copy(skipIdentity = selected(video = "elsewhere")), opaque.copy(isTrailer = true),
            opaque.copy(isLive = true), bound.copy(watchPartyVideoId = null), bound.copy(watchPartyVideoId = "opaque"),
            bound.copy(watchPartyVideoId = "tt1234567:1:3"), bound.copy(watchPartyVideoId = "tt1234567:0:4"),
            bound.copy(watchPartyVideoId = "tt7654321:0:3"), bound.copy(playbackContext = context.copy(season = 1)),
            bound.copy(playbackContext = context.copy(episode = 4)), bound.copy(playbackContext = context.copy(type = "movie")),
            bound.copy(playbackContext = context.copy(contentId = "tt7654321")),
            bound.copy(playbackContext = context.copy(videoId = "tt1234567:0:4")),
            explicit.copy(watchPartyVideoId = "tt1234567:1:3"), explicit.copy(watchPartyVideoId = "opaque"),
            explicit.copy(watchPartyVideoId = null), explicit.copy(playbackContext = ordinaryContext),
            ordinary.copy(watchPartyVideoId = special.id), ordinary.copy(watchPartyVideoId = "tt7654321:1:3"),
            ordinary.copy(watchPartyVideoId = "tt1234567:1:4"), ordinary.copy(watchPartyVideoId = film.imdbId),
            ordinary.copy(watchPartyVideoId = "tt1234567:1:3:4"), ordinary.copy(watchPartyVideoId = " "),
            ordinary.copy(playbackContext = ordinaryContext.copy(season = 2)),
            ordinary.copy(playbackContext = ordinaryContext.copy(episode = 4)),
            ordinary.copy(playbackContext = ordinaryContext.copy(type = "movie")),
            ordinary.copy(playbackContext = ordinaryContext.copy(contentId = "tt7654321")),
            ordinary.copy(playbackContext = ordinaryContext.copy(videoId = special.id)))
        invalid.forEach { playable ->
            val edit = draft(playable)
            assertNotNull(edit.issue)
            SkipDBClient.submit(edit, all, { true }, { all }) { _, _, _, _ -> fail("unproven episode sent"); error("sent") }
        }
    }

    @Test fun savedEpisodesNeedTheExactVideoKeyWithoutAnOnlineCatalogueRow() = runBlocking {
        val record = DownloadRecord(id = "saved", contentId = film.imdbId, videoId = "tt1234567:1:3", type = "series",
            name = "Fixture", season = 1, episode = 3, remoteURL = "https://example.invalid/media",
            localFilename = "saved.mp4", state = DownloadState.COMPLETED)
        fun saved(row: DownloadRecord): Submission {
            val playable = row.localPlayable("file:///saved.mp4", PlaybackContext.Owner("local", true))
            val ref = requireNotNull(playable.mediaRef)
            return Submission(ref.isSeries, requireNotNull(ref.imdb), skipSubmissionSeason(playable), ref.episode,
                "recap", 0, 20_000, null, skipSubmissionVideoId(playable))
        }
        val owner = PlaybackContext.Owner("local", true)
        val token = PlaybackOwnerToken()
        val access = Any()
        val selection = DownloadedSelection(token, owner, access) { access }
        fun admitted(row: DownloadRecord) = row.localPlayable("file:///saved.mp4", owner).copy(
            watchPartyVideoId = row.videoId,
            downloadedPlaybackAdmission = DownloadedPlaybackAdmission(row.id, selection, row.playbackContext(owner), null))
        val exact = admitted(record)
        assertEquals(record.videoId, skipSubmissionVideoId(exact))
        assertNull(skipSubmissionVideoId(admitted(record.copy(videoId = "opaque"))))
        assertNull(skipSubmissionVideoId(exact.copy(playbackContext = null)))
        token.retire()
        assertNull(skipSubmissionVideoId(exact))
        assertNull(saved(record).issue)
        assertNull(saved(record.copy(season = 0, videoId = "tt1234567:0:3")).issue)
        for (row in listOf(record.copy(videoId = "opaque"), record.copy(videoId = "tt1234567:2:3"),
                record.copy(videoId = "tt7654321:1:3"), record.copy(season = 0, videoId = "opaque"))) {
            val draft = saved(row)
            assertNotNull(draft.issue)
            val report = SkipDBClient.submit(draft, all, { true }, { all }) { _, _, _, _ ->
                error("Unproved saved episode reached the transport")
            }
            assertEquals(List(3) { Outcome.INVALID }, report.receipts.map { it.outcome })
        }
    }

    @Test fun validationAndCompatibleBounds() {
        assertNull(film.issue)
        assertNull(episode.issue)
        listOf(film.copy(kind = "recap"), film.copy(kind = "unknown"), film.copy(season = 0, episode = 1),
            film.copy(videoId = "tt1234567:1:2"), film.copy(videoId = "tt7654321"), film.copy(videoId = null),
            episode.copy(season = null), episode.copy(episode = null), episode.copy(episode = 0),
            episode.copy(season = -1), episode.copy(episode = 100001), episode.copy(season = 1001),
            film.copy(startMs = -1), film.copy(startMs = 21000), film.copy(endMs = Long.MAX_VALUE),
            episode.copy(endMs = 20001), film.copy(imdbId = "tt1234567\n"), film.copy(imdbId = "tt१२३४५६७"),
        ).forEach { assertNotNull(it.issue) }
        assertFalse(film.copy(endMs = 5999).compatible)
        assertTrue(film.copy(endMs = 6000).compatible)
        assertTrue(film.copy(endMs = 301000).compatible)
        assertFalse(film.copy(endMs = 301001).compatible)
        assertTrue(film.copy(kind = "outro", endMs = 901000).compatible)
        assertFalse(film.copy(kind = "preview", endMs = 901001).compatible)
    }

    @Test fun eachDestinationGetsExactlyOneRequestAndOneReceipt() = runBlocking {
        assertEquals("Send to VortX · Community · Custom", all.summary(film))
        assertEquals("Send to VortX", none.summary(film))
        for (mask in 0..7) {
            val sent = ConcurrentLinkedQueue<Int>()
            val result = SkipDBClient.submit(film, all, { true }, { all }) { url, headers, body, _ ->
                val i = listOf("skip.vortx.tv", "api.skipdb.tv", "mirror.invalid").indexOf(URL(url).host)
                sent += i
                assertEquals(listOf(null, "Bearer community-test", "Bearer mirror-test")[i], headers["Authorization"])
                val json = JSONObject(body)
                assertEquals(1000, json.getInt("start_ms"))
                assertEquals(21000, json.getInt("end_ms"))
                assertEquals(if (i == 0) 7 else 4, json.length())
                for (name in listOf("season", "episode", "duration_ms")) {
                    assertEquals(i == 0, json.has(name))
                    if (i == 0) assertTrue(json.isNull(name))
                }
                if (mask and (1 shl i) != 0) SkipHttp.Result(201, """{"ok":true}""")
                else SkipHttp.Result(403, """{"error":"test-private"}""")
            }
            assertEquals(listOf(0, 1, 2), sent.sorted())
            assertEquals((mask and 1) != 0, result.stored)
            assertEquals((0..2).map { if (mask and (1 shl it) != 0) Outcome.SUBMITTED else Outcome.REJECTED },
                result.receipts.map { it.outcome })
            assertFalse(result.message.contains("private") || result.message.contains("tt1234567"))
        }
    }

    @Test fun aliasesAndReplacedCredentialsCannotAddDuplicateOrUnseenRecipients() = runBlocking {
        val duplicate = Destinations("community-test", "https://API.SKIPDB.TV:443/", null)
        assertEquals(listOf(SkipDBClient.Destination.PRIMARY, SkipDBClient.Destination.COMMUNITY), duplicate.enabled)
        val changed = Destinations("other-test", "https://other.invalid", null)
        val revoked = SkipDBClient.submit(film, all, { true }, { changed }) { url, _, _, _ ->
            assertEquals("skip.vortx.tv", URL(url).host)
            SkipHttp.Result(403, "")
        }
        assertEquals(listOf(Outcome.REJECTED, Outcome.CANCELLED, Outcome.CANCELLED), revoked.receipts.map { it.outcome })
        val keyless = Destinations(null, "https://mirror.invalid", null)
        val optional = SkipDBClient.submit(episode, keyless, { true }, { keyless }) { url, headers, body, _ ->
            assertTrue(headers.isEmpty())
            assertEquals(0, JSONObject(body).getInt("season"))
            assertEquals(1, JSONObject(body).getInt("episode"))
            if (URL(url).host == "skip.vortx.tv") SkipHttp.Result(429, "") else {
                assertEquals("mirror.invalid", URL(url).host)
                SkipHttp.Result(201, """{"status":"approved"}""")
            }
        }
        assertEquals(listOf(Outcome.LIMITED, Outcome.APPROVED), optional.receipts.map { it.outcome })
        assertFalse(optional.stored)
    }

    @Test fun episodeZeroSeasonAndStructuredResponses() = runBlocking {
        listOf(
            Triple(201, """{"status":"pending"}""", Outcome.PENDING),
            Triple(200, """{"status":"approved"}""", Outcome.APPROVED),
            Triple(409, """{"status":"already_approved"}""", Outcome.DUPLICATE),
            Triple(409, """{"error":"hidden","conflicting_segment_id":17}""", Outcome.CONFLICT),
            Triple(409, "unknown", Outcome.REJECTED), Triple(200, """{"error":"private"}""", Outcome.REJECTED),
            Triple(422, "private", Outcome.INVALID), Triple(429, "private", Outcome.LIMITED),
            Triple(307, "", Outcome.REJECTED), Triple(200, """{"ok":false}""", Outcome.REJECTED),
            Triple(200, "not JSON", Outcome.UNCERTAIN), Triple(202, "", Outcome.PENDING),
        ).forEach { (status, response, expected) ->
            val report = SkipDBClient.submit(episode, none, { true }, { all }) { _, _, body, _ ->
                val json = JSONObject(body)
                assertEquals(0, json.getInt("season"))
                assertEquals(1, json.getInt("episode"))
                assertEquals(20000, json.getInt("duration_ms"))
                SkipHttp.Result(status, response)
            }
            assertEquals(listOf(expected), report.receipts.map { it.outcome })
            assertEquals(expected == Outcome.APPROVED, report.stored)
        }
    }

    @Test fun settingsAndOwnershipRecheckedBeforeEveryWrite() = runBlocking {
        val report = SkipDBClient.submit(episode, all, { true }, { Destinations("community-test", null, null) }) { url, _, _, _ ->
            if (URL(url).host == "skip.vortx.tv") SkipHttp.Result(204, "") else {
                assertEquals("api.skipdb.tv", URL(url).host)
                throw SocketTimeoutException()
            }
        }
        assertTrue(report.stored)
        assertEquals(listOf(Outcome.SUBMITTED, Outcome.UNCERTAIN, Outcome.CANCELLED), report.receipts.map { it.outcome })
        val retired = SkipDBClient.submit(film, all, { false }, { all }) { _, _, _, _ -> fail("retired"); error("sent") }
        assertEquals(List(3) { Outcome.CANCELLED }, retired.receipts.map { it.outcome })
        val invalid = SkipDBClient.submit(film.copy(kind = "recap"), all, { true }, { all }) { _, _, _, _ -> fail("invalid"); error("sent") }
        assertEquals(List(3) { Outcome.INVALID }, invalid.receipts.map { it.outcome })
        val short = film.copy(endMs = 2000)
        assertFalse(all.summary(short).startsWith("Send to VortX · Community"))
        val partial = SkipDBClient.submit(short, all, { true }, { all }) { url, _, _, _ ->
            assertEquals("skip.vortx.tv", URL(url).host)
            SkipHttp.Result(200, """{"ok":true}""")
        }
        assertEquals(listOf(Outcome.SUBMITTED, Outcome.INVALID, Outcome.INVALID), partial.receipts.map { it.outcome })
    }

    @Test fun submissionRefusesRedirectsAndChecksAuthorityBeforeWriting() = runBlocking {
        val destination = "https://provider.invalid/api/segments"
        val opened = mutableListOf<String>()
        val output = ByteArrayOutputStream()
        var revokeOnOpen = false
        var allowed = true
        var disconnected = false
        val open: (URL) -> HttpURLConnection = { url ->
            opened += url.host
            object : HttpURLConnection(url) {
                override fun disconnect() { disconnected = true }
                override fun connect() {}
                override fun usingProxy() = false
                override fun getOutputStream(): ByteArrayOutputStream {
                    if (revokeOnOpen) allowed = false
                    return output
                }
                override fun getResponseCode(): Int {
                    assertFalse(instanceFollowRedirects)
                    return 307
                }
                override fun getHeaderField(name: String) = if (name == "Location") "https://other.invalid" else null
                override fun getInputStream() = ByteArrayInputStream(byteArrayOf())
            }
        }
        val headers = mapOf("Authorization" to "Bearer synthetic")
        assertEquals(307, SkipHttp.requestOnIO("POST", destination, headers, "test", submissionAllowed = { true }, open = open).status)
        assertEquals(listOf("provider.invalid"), opened)
        assertEquals("test", output.toString())
        SkipHttp.requestOnIO("POST", destination, headers, "forbidden", submissionAllowed = { false }, open = open)
        assertEquals("test", output.toString())
        disconnected = false
        revokeOnOpen = true
        val retired = SkipHttp.requestOnIO("POST", destination, headers, "late", submissionAllowed = { allowed }, open = open)
        assertEquals("test", output.toString())
        assertEquals(SkipHttp.CANCELLED, retired.status)
        assertTrue(disconnected)
    }
}
