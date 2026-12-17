package com.vortx.android.mediaserver

import com.vortx.android.player.PlaybackOwnerToken
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.Dns
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class ServerTelevisionTest {
    private val viewer = "00112233445566778899aabbccddeeff"
    private val channel = "10".repeat(16)
    private val other = "20".repeat(16)
    private val secret = "fixture-secret"
    private val me = "/site/Users/Me"
    private val info = "/site/LiveTv/Info"
    private val channels = "/site/LiveTv/Channels"
    private val programs = "/site/LiveTv/Programs"
    private val recordings = "/site/LiveTv/Recordings"
    private fun user(access: String = "true") = """{"Id":"$viewer","Policy":{"IsDisabled":false,
        "EnableLiveTvAccess":$access,"EnableLiveTvManagement":false,"EnableMediaPlayback":false}}"""
    private fun page(rows: String, start: Int = 0, count: Int = 1) =
        """{"StartIndex":$start,"TotalRecordCount":$count,"Items":[$rows]}"""
    private fun station(id: String = channel) = """{"Id":"$id","Type":"TvChannel","Name":"News",
        "Path":"https://other.invalid/route","CurrentProgram":{"Name":"Do not display"}}"""
    private fun program(id: String = other, station: String = channel, end: String = "2026-12-14T11:00:00Z") =
        """{"Id":"$id","ChannelId":"$station","Name":"Bulletin","Type":"Program",
           "StartDate":"2026-12-14T09:30:00Z","EndDate":"$end"}"""

    private inner class Fixture(
        kind: MediaServerKind = MediaServerKind.JELLYFIN,
        account: String = viewer,
        private val host: String = "fixture.invalid",
        device: String? = "device",
    ) {
        var now = Instant.parse("2026-12-14T10:00:00Z")
        var active = true
        var profile = Any()
        private val owner = PlaybackOwnerToken()
        private val grant = ServerSettingsViewer(owner, profile)
        var identity = user()
        var service = """{"IsEnabled":true,"EnabledUsers":["$viewer"]}"""
        var body = page(station())
        var after: (String) -> Unit = {}
        var failure: Pair<String, Int>? = null
        val requests = mutableListOf<Request>()
        val paths get() = requests.map { it.url.encodedPath }
        val refused = mutableListOf<Int>()
        private val client = MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests.add(request)
            val path = request.url.encodedPath
            val reply = when (path) {
                me -> identity
                info -> service
                channels, programs, recordings, "/site/Items" -> body
                else -> error("Unexpected route")
            }
            after(path)
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(failure?.takeIf { it.first == path }?.second ?: 200)
                .message("fixture").header("Location", "https://other.invalid/")
                .body(reply.toResponseBody()).build()
        }.build()
        private val base = "https://$host/site"
        val library = ServerLibrary(MediaServerConfig(kind, base, secret, account, UUID.randomUUID(),
            "Server", listOf(base), device), "client", { active && grant.matches(owner, profile) }, { refused.add(it) }, MediaServerHttp(client)) { now }
        val guide get() = library.shelves.single { it.label == "TV guide" }
        val archive get() = library.shelves.single { it.label == "Recordings" }
        val access get() = library.shelves.single { it.label == "Access and limits" }

        fun checkRequests() {
            requests.forEach { request ->
                assertEquals("GET", request.method)
                assertEquals(host, request.url.host)
                assertTrue(request.header("Authorization")!!.contains(secret))
                assertNull(request.header("X-Emby-Token"))
                assertFalse(secret in request.url.toString())
                if (request.url.encodedPath !in listOf(me, info)) {
                    assertEquals(viewer, request.url.queryParameter("UserId"))
                    assertEquals("24", request.url.queryParameter("Limit"))
                }
            }
        }
    }

    @Test fun ordinaryShelvesNeverDiscoverTelevisionAndEachProviderHasItsOwnGuide() = runBlocking {
        val plex = Fixture(MediaServerKind.PLEX)
        assertEquals(listOf("Libraries", "DVR schedule"), plex.library.shelves.map { it.label })
        assertTrue(plex.requests.isEmpty())
        assertEquals(listOf("Movies", "Series"), Fixture(MediaServerKind.EMBY).library.shelves.map { it.label })
        val f = Fixture()
        assertEquals(listOf("Movies", "Series", "TV guide", "Recordings", "Access and limits"), f.library.shelves.map { it.label })
        assertTrue(f.requests.isEmpty())
        f.body = page("""{"Id":"1","Name":"Film","Type":"Movie"}""")
        assertEquals("Film", f.library.shelves.first().page(0).rows.single().title)
        assertEquals(listOf("/site/Items"), f.paths)
        for (bad in listOf("", "../malformed", "0".repeat(32))) {
            val invalid = Fixture(account = bad)
            assertTrue(invalid.guide.page(0).rows.isEmpty())
            assertTrue(invalid.requests.isEmpty())
        }
    }

    @Test fun bothPrincipalAndViewingPolicyAreRequiredBeforeAnyTvRead() = runBlocking {
        for (identity in listOf(user("false").replace("Management\":false", "Management\":true"),
            user("null"), user("1"), user("\"true\""), user().replace(viewer, other),
            user().replace("\"Policy\":{", "\"Policy\":{\"EnableAllDevices\":false,\"EnabledDevices\":[\"other\"],"),
            user().replace("IsDisabled\":false", "IsDisabled\":true"), """{"Id":"$viewer"}""")) {
            val f = Fixture()
            f.identity = identity
            assertTrue(f.archive.page(0).rows.isEmpty())
            assertEquals(listOf(me), f.paths)
            assertTrue(f.refused.isEmpty())
        }
        for (reply in listOf("""{"IsEnabled":false,"EnabledUsers":["$viewer"]}""",
            """{"IsEnabled":"true","EnabledUsers":["$viewer"]}""",
            """{"IsEnabled":true,"EnabledUsers":["$other"]}""", """{"IsEnabled":true}""")) {
            val f = Fixture()
            f.service = reply
            assertTrue(f.guide.page(0).rows.isEmpty())
            assertEquals(listOf(me, info), f.paths)
        }
    }

    @Test fun onlyAnExplicitAccessReadShowsTheCurrentAccountPolicyAndNeverClaimsALimitWasReached() = runBlocking {
        val f = Fixture()
        f.body = page("", count = 0)
        val first = f.library.shelves.first().page(0)
        assertTrue(first.rows.isEmpty())
        assertTrue(first.emptyMessage.contains("Access and limits"))
        assertEquals(listOf("/site/Items"), f.paths)
        f.identity = """{"Id":"$viewer","Name":"$secret","Policy":{"IsDisabled":false,
            "EnableAllDevices":false,"EnabledDevices":["device","$secret"],"EnableAllFolders":false,
            "EnableMediaPlayback":false,"MaxActiveSessions":3,"RemoteClientBitrateLimit":12500000}}"""
        val access = f.access.page(0)
        assertNull(access.next)
        val text = access.rows.joinToString { it.detail }
        assertTrue("on the approved list" in text && "selected libraries" in text && "disabled" in text)
        assertTrue("limit of 3" in text && "12.5 Mbps" in text)
        assertFalse(secret in text || viewer in text || "pending" in text || "reached" in text)
        assertTrue(access.rows.all { it.shelves.isEmpty() && it.summary == null })
        assertEquals(listOf("/site/Items", me), f.paths)
        f.identity = f.identity.replace("\"device\",", "")
        assertTrue("No exact device match" in f.access.page(0).rows.first().detail)
        f.identity = f.identity.replace(viewer, other)
        assertTrue(f.access.page(0).rows.isEmpty())
        assertTrue(runCatching { f.access.page(24) }.isFailure)
        assertEquals(listOf("/site/Items", me, me, me), f.paths)
        f.checkRequests()
    }

    @Test fun sameViewerWithRotatedPermissionsCannotPublishAccessOrRevokeALaterSession() = runBlocking {
        for (status in listOf(200, 401, 403)) {
            val f = Fixture()
            f.failure = me to status
            f.after = { f.profile = Any() }
            assertTrue(runCatching { f.access.page(0) }.isFailure)
            assertFalse(f.library.current())
            assertTrue(f.refused.isEmpty())
            assertTrue(runCatching { f.library.shelves.first().page(0) }.isFailure)
            assertEquals(listOf(me), f.paths)
        }
    }

    @Test fun administratorAndCaseOnlyMatchesDoNotSuggestDeviceExclusion() = runBlocking {
        for ((admin, device) in listOf(true to "other", false to "DEVICE")) {
            val f = Fixture()
            f.identity = """{"Id":"$viewer","Policy":{"IsDisabled":false,"IsAdministrator":$admin,
                "EnableAllDevices":false,"EnabledDevices":["$device"]}}"""
            assertTrue("did not confirm" in f.access.page(0).rows.single().detail)
        }
    }

    @Test fun unknownOrZeroPolicyCannotImplyAnUnlimitedAccountOrAPendingDevice() = runBlocking {
        for (limit in listOf("0", "-1", "null", "1.5", "\"1000000\"", "2147483648")) {
            val f = Fixture()
            f.identity = """{"Id":"$viewer","Policy":{"IsDisabled":false,"EnableAllDevices":"false",
                "EnabledDevices":["other"],"MaxActiveSessions":$limit,"RemoteClientBitrateLimit":$limit}}"""
            val only = f.access.page(0).rows.single()
            assertTrue("did not confirm" in only.detail)
            assertEquals(listOf(me), f.paths)
        }
    }

    @Test fun optionalPolicyRefusalAndThrottlePreserveMoviesAndNeverAutoRetry() = runBlocking {
        val f = Fixture()
        f.failure = me to 403
        assertTrue(f.access.page(0).emptyMessage.contains("denied"))
        f.failure = me to 429
        assertTrue(runCatching { f.access.page(0) }.exceptionOrNull() is LibraryRequestLimited)
        assertTrue(f.refused.isEmpty())
        f.body = page("""{"Id":"1","Name":"Film","Type":"Movie"}""")
        assertEquals("Film", f.library.shelves.first().page(0).rows.single().title)
        assertEquals(listOf(me, me, "/site/Items"), f.paths)
        f.failure = null
        f.after = { f.active = false }
        assertTrue(runCatching { f.access.page(0) }.isFailure)
        f.active = true
        assertTrue(runCatching { f.access.page(0) }.isFailure)
        assertEquals(listOf(me, me, "/site/Items", me), f.paths)
    }

    @Test fun ambiguousOrUnmatchedDevicePolicyStopsBeforeServiceDiscovery() = runBlocking {
        fun identity(policy: String) = user().replace("\"Policy\":{", "\"Policy\":{$policy,")
        val allowed = """ "EnableAllDevices":false,"EnabledDevices":["other","device"] """
        for (policy in listOf(
            """ "EnableAllDevices":"false","EnabledDevices":["other"] """,
            """ "EnableAllDevices":"true" """, """ "EnableAllDevices":null """, """ "EnableAllDevices":1 """,
            """ "EnabledDevices":["other"] """, """ "EnabledDevices":["device"] """,
            """ "EnableAllDevices":true,"EnabledDevices":null """,
            """ "EnableAllDevices":false """, """ "EnableAllDevices":false,"EnabledDevices":"device" """,
            """ "EnableAllDevices":false,"EnabledDevices":[] """,
            """ "EnableAllDevices":false,"EnabledDevices":["device",null] """,
            """ "EnableAllDevices":false,"EnabledDevices":["DEVICE"] """,
        )) {
            val f = Fixture()
            f.identity = identity(policy)
            assertTrue(f.guide.page(0).rows.isEmpty())
            assertEquals(listOf(me), f.paths)
            assertTrue(f.refused.isEmpty())
        }
        val missing = Fixture(device = null)
        missing.identity = identity(allowed)
        assertTrue(missing.archive.page(0).rows.isEmpty())
        assertEquals(listOf(me), missing.paths)
        for (policy in listOf(allowed, """ "EnableAllDevices":true,"EnabledDevices":[] """)) {
            val f = Fixture()
            f.identity = identity(policy)
            assertEquals("News", f.guide.page(0).rows.single().title)
            assertEquals(listOf(me, info, channels), f.paths)
        }
    }

    @Test fun sameLabelOnDifferentServersUsesOnlyThatChannelsOpaqueChoice() = runBlocking {
        val a = Fixture()
        val b = Fixture(host = "second.invalid")
        a.body = page(listOf(station(), station(), station("../bad"), station(other).replace("News", "/private/path"),
            station(other).replace("TvChannel", "Movie"), station(other).replace("News", secret)).joinToString(), count = 6)
        b.body = page(station(other))
        val first = a.guide.page(0).rows.single()
        val second = b.guide.page(0).rows.single()
        assertEquals("News", first.title)
        assertEquals(first.title, second.title)
        assertNull(first.summary)
        assertEquals(listOf(me, info, channels), a.paths)
        a.body = page(program())
        b.body = page(program(station = other))
        for ((row, f) in listOf(first to a, second to b)) {
            assertEquals("Bulletin", row.shelves.single().page(0).rows.single().title)
            assertEquals(listOf(me, info, channels, me, info, programs), f.paths)
            assertEquals(if (f === a) channel else other, f.requests.last().url.queryParameter("ChannelIds"))
            f.checkRequests()
        }
    }

    @Test fun threePagesKeepTheSameGuideWindowAndRejectExpiredOrForeignRows() = runBlocking {
        val f = Fixture()
        val guide = f.guide.page(0).rows.single().shelves.single()
        f.body = page(listOf(program(), program("30".repeat(16), other),
            program("40".repeat(16), end = "2026-12-14T10:00:00Z"),
            program("50".repeat(16), end = "missing"), program("60".repeat(16)).replace("14T", "16T"),
            program("70".repeat(16)).replace("Program", "Movie"),
            program("71".repeat(16), end = "+1000000000-01-01T00:00:00Z")).joinToString(), count = 9)
        val first = guide.page(0)
        val row = first.rows.single()
        assertEquals("Bulletin", row.title)
        assertTrue(row.shelves.isEmpty())
        assertEquals(7, first.next)
        f.now = f.now.plusSeconds(90)
        f.body = page(program("80".repeat(16)), 7, 9)
        val second = guide.page(checkNotNull(first.next))
        assertEquals(8, second.next)
        f.body = page(program("90".repeat(16)), 8, 9)
        assertNull(guide.page(checkNotNull(second.next)).next)
        val calls = f.requests.filter { it.url.encodedPath == programs }
        assertEquals(listOf("0", "7", "8"), calls.map { it.url.queryParameter("StartIndex") })
        assertEquals(setOf("2026-12-14T10:00:00Z"), calls.map { it.url.queryParameter("MinEndDate") }.toSet())
        assertEquals(setOf("2026-12-15T10:00:00Z"), calls.map { it.url.queryParameter("MaxStartDate") }.toSet())
        assertEquals(4, f.paths.count { it == me })
        f.now = f.now.plusSeconds(86400)
        assertTrue(guide.page(0).rows.isEmpty())
        assertEquals(3, f.paths.count { it == programs })
        f.checkRequests()
    }

    @Test fun recordingsNeedNoPlaybackRightAndAreNeverPresentedAsPlayableOrPresumedComplete() = runBlocking {
        val f = Fixture()
        f.body = page("""{"Id":"$channel","Type":"Recording","Name":"Sport","Status":"InProgress"},
            {"Id":"$other","Type":"Recording","Name":"News","Status":"Completed"},
            {"Id":"$viewer","Type":"Episode","Name":"Part 2","Path":"https://other.invalid/private"},
            {"Id":"${"30".repeat(16)}","Type":"Program","Name":"Wrong"}""", count = 4)
        val rows = f.archive.page(0).rows
        assertEquals(listOf("Sport", "News", "Part 2"), rows.map { it.title })
        assertEquals(listOf("Recording in progress", "Completed recording", "Recording · Status unavailable"),
            rows.map { it.detail })
        assertTrue(rows.all { it.shelves.isEmpty() && it.summary == null })
        assertEquals(listOf(me, info, recordings), f.paths)
        f.checkRequests()
    }

    @Test fun revokedAccessRetiresRowsButAnIsolatedTvDenialDoesNotRevokeMovies() = runBlocking {
        val f = Fixture()
        val held = f.guide.page(0).rows.single().shelves.single()
        f.identity = user("false")
        assertTrue(held.page(0).rows.isEmpty())
        assertEquals(listOf(me, info, channels, me), f.paths)
        f.identity = user()
        f.failure = recordings to 403
        assertTrue(f.archive.page(0).rows.isEmpty())
        assertTrue(f.refused.isEmpty())
        assertTrue(f.library.current())
        f.body = page("""{"Id":"1","Name":"Still available","Type":"Movie"}""")
        assertEquals("Still available", f.library.shelves.first().page(0).rows.single().title)
        f.failure = me to 401
        assertTrue(runCatching { f.archive.page(0) }.isFailure)
        assertEquals(listOf(401), f.refused)
        assertFalse(f.library.current())
    }

    @Test fun ownerRetirementDuringAnyReadDiscardsLateResultsWithoutRefusingTheNewViewer() = runBlocking {
        for (stage in listOf(me, info, channels)) for (status in listOf(200, 401, 403)) {
            val f = Fixture()
            f.after = { if (it == stage) f.active = false }
            f.failure = stage to status
            assertTrue(runCatching { f.guide.page(0) }.isFailure)
            assertEquals(stage, f.paths.last())
            assertTrue(f.refused.isEmpty())
            f.active = true
            assertTrue(runCatching { f.archive.page(0) }.isFailure)
            assertEquals(stage, f.paths.last())
        }
    }

    @Test fun failedTvReadNeverFallsBackToMovieCatalogOrAnotherHost() = runBlocking {
        for (status in listOf(302, 429, 503)) {
            val f = Fixture()
            f.failure = info to status
            assertTrue(runCatching { f.archive.page(0) }.isFailure)
            assertEquals(listOf(me, info), f.paths)
            assertTrue(f.refused.isEmpty())
        }
        val f = Fixture()
        f.body = page(station(), start = 0, count = 25)
        assertTrue(runCatching { f.guide.page(24) }.isFailure)
        assertTrue(runCatching { f.guide.page(Int.MAX_VALUE) }.isFailure)
        assertEquals(listOf(me, info, channels), f.paths)
    }
}
