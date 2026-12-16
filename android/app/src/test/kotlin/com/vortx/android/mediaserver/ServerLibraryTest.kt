package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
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

class ServerLibraryTest {
    private val root = "https://fixture.invalid/subpath"
    private val secret = "fixture-secret"
    private fun config(kind: MediaServerKind) = MediaServerConfig(
        kind, root, secret, if (kind == MediaServerKind.PLEX) "" else "viewer-1",
        UUID.randomUUID(), "Server", listOf(root), "device",
    )

    private class Fixture {
        var active = true
        var now = Instant.parse("2026-12-16T08:00:00Z")
        var status = 200
        var body = ""
        var afterSend: () -> Unit = {}
        val requests = mutableListOf<Request>()
        val refused = mutableListOf<Int>()
        private val client = MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            requests.add(chain.request())
            afterSend()
            Response.Builder().code(status).message("fixture").protocol(Protocol.HTTP_1_1)
                .request(chain.request()).header("Location", "https://other.invalid/not-an-endpoint")
                .body(body.toResponseBody()).build()
        }.build()
        val http = MediaServerHttp(client)

        fun library(config: MediaServerConfig) = ServerLibrary(config, "client", { active },
            { refused.add(it) }, http, now = { now })
    }

    @Test fun recentHomeSeedsRequireAnExplicitMatchingServerTypeBeforeEnrichment() = runBlocking {
        val f = Fixture()
        f.body = """[{"Type":"Episode","ProviderIds":{"Imdb":"tt1"}},
            {"ProviderIds":{"Imdb":"tt2"}},{"Type":"Movie","ProviderIds":{"Imdb":"tt3"}}]"""
        val recent = RepositoryMediaServerCatalogSource
        for (kind in listOf(MediaServerKind.JELLYFIN, MediaServerKind.EMBY)) {
            val seeds = recent.fetchJellyfin(config(kind), MediaType.MOVIE, f.http).getOrThrow()
            assertEquals(listOf("tt3"), seeds.map { it.imdb })
        }
        f.body = """{"MediaContainer":{"Metadata":[{"type":"movie","guid":"imdb://tt1"},
            {"guid":"imdb://tt2"},{"type":"show","guid":"imdb://tt3"}]}}"""
        val seeds = recent.fetchPlex(config(MediaServerKind.PLEX), MediaType.SERIES, f.http, "client").getOrThrow()
        assertEquals(listOf("tt3"), seeds.map { it.imdb })
    }

    @Test fun jellyfinAndEmbyRequestOneUserPageAndKeepOnlyReturnedTitles() = runBlocking {
        for (kind in listOf(MediaServerKind.JELLYFIN, MediaServerKind.EMBY)) {
            val f = Fixture()
            val movies = f.library(config(kind)).shelves.first()
            assertTrue(f.requests.isEmpty())
            f.body = """{"TotalRecordCount":10000,"StartIndex":0,"Items":[
                {"Id":"11","Name":"First","Type":"Movie","ProductionYear":2023,"Overview":"One."},
                {"Id":"12","Name":"Other shelf","Type":"Series"},
                {"Id":"13","Name":"$secret","Type":"Movie"},
                {"Id":"14","Name":"Unrecognised","Type":"Unknown"},
                {"Id":"15","Name":"No external ID needed","Type":"Movie"}]}"""
            val first = movies.page(0)
            assertEquals(listOf("First","No external ID needed"), first.rows.map { it.title })
            assertEquals(5, first.next)
            val request = f.requests.single()
            assertEquals("/subpath/Items", request.url.encodedPath)
            assertEquals("viewer-1", request.url.queryParameter("UserId"))
            assertEquals("Movie", request.url.queryParameter("IncludeItemTypes"))
            assertEquals("0", request.url.queryParameter("StartIndex"))
            assertEquals("24", request.url.queryParameter("Limit"))
            assertFalse(secret in request.url.toString())
            assertTrue(request.header("Authorization")!!.contains(secret))
            assertEquals(if (kind == MediaServerKind.EMBY) secret else null, request.header("X-Emby-Token"))
            f.body = """{"TotalRecordCount":6,"StartIndex":5,"Items":[{"Id":"16","Name":"Last","Type":"Movie"}]}"""
            val last = movies.page(checkNotNull(first.next))
            assertEquals("Last", last.rows.single().title)
            assertNull(last.next)
            assertEquals("5", f.requests.last().url.queryParameter("StartIndex"))
            f.body = """{"StartIndex":0,"TotalRecordCount":0,"Items":[]}"""
            assertTrue(movies.page(0).rows.isEmpty())
        }
    }

    @Test fun plexUsesOnlyPermittedSectionAndCollectionNumbersAndNeverReturnedLinks() = runBlocking {
        val f = Fixture()
        val library = f.library(config(MediaServerKind.PLEX))
        f.body = """{"MediaContainer":{"size":3,"Directory":[
          {"type":"movie","key":"7","title":"Films"},
          {"type":"movie","key":"../8","title":"Bad path"},
          {"type":"artist","key":"9","title":"Unknown shelf"}]}}"""
        val section = library.shelves.single { it.label == "Libraries" }.page(0).rows.single()
        assertEquals("Films", section.title)
        f.body = """{"MediaContainer":{"size":3,"offset":0,"totalSize":3,"librarySectionID":7,"Metadata":[
          {"type":"collection","ratingKey":"42","title":"Classics","key":"https://other.invalid/private"},
          {"type":"collection","ratingKey":"../private","title":"Bad path"},
          {"type":"movie","ratingKey":"12","title":"Wrong type"}]}}"""
        val collection = section.shelves.single { it.label == "Collections" }.page(0).rows.single()
        assertEquals("Classics", collection.title)
        f.body = """{"MediaContainer":{"size":3,"offset":0,"totalSize":3,"Metadata":[
          {"type":"movie","librarySectionID":7,"ratingKey":"1","title":"Only this film"},
          {"type":"movie","librarySectionID":8,"ratingKey":"2","title":"Wrong section"},
          {"type":"episode","librarySectionID":7,"ratingKey":"3","title":"Wrong type"}]}}"""
        val page = collection.shelves.single().page(0)
        assertEquals(listOf("Only this film"), page.rows.map { it.title })
        assertEquals(listOf("/subpath/library/sections","/subpath/library/sections/7/collections",
            "/subpath/library/collections/42/items"), f.requests.map { it.url.encodedPath })
        for (request in f.requests) {
            assertEquals("fixture.invalid",request.url.host)
            assertEquals(secret,request.header("X-Plex-Token"))
            assertEquals("client",request.header("X-Plex-Client-Identifier"))
            assertFalse(secret in request.url.toString())
        }
        f.active = false
        assertTrue(runCatching { collection.shelves.single().page(0) }.isFailure)
        f.active = true
        assertTrue(runCatching { collection.shelves.single().page(0) }.isFailure)
        assertEquals(3,f.requests.size)
    }

    @Test fun plexScheduleShowsOnlyFutureRequestedAiringsWithoutTurningThemIntoPlayerLinks() = runBlocking {
        val f = Fixture()
        val library = f.library(config(MediaServerKind.PLEX))
        val schedule = library.shelves.single { it.label == "DVR schedule" }
        assertTrue(f.requests.isEmpty())
        val starts = f.now.plusSeconds(3600).epochSecond
        val ends = starts + 1200
        val media = """{"beginsAt":$starts,"endsAt":"$ends","channelIdentifier":"004","protocol":"livetv",
            "Part":[{"key":"https://other.invalid/untrusted"}]}"""
        val operation = """{"mediaSubscriptionID":9,"status":"scheduled","Metadata":{"title":"Storm",
            "grandparentTitle":"Weather","type":"episode","key":"/foreign","Media":[$media]}}"""
        val all = listOf(operation, operation.replace("scheduled","completed"),
            operation.replace("Storm",secret), operation.replace("livetv","https"),
            operation.replace(starts.toString(), ends.toString()), operation.replace(media,"$media,$media"),
            operation.replace(starts.toString(),"1").replace(ends.toString(),"2"))
        f.body = """{"MediaContainer":{"size":7,"MediaGrabOperation":[${all.joinToString()}]}}"""
        val result = schedule.page(0)
        val row = result.rows.single()
        assertTrue("Weather" in row.title && "Storm" in row.title)
        assertTrue("004" in row.detail && "other.invalid" !in row.detail)
        assertEquals(starts, row.endsAt?.epochSecond)
        assertEquals("Recording library", row.shelves.single().label)
        assertNull(row.replay)
        assertNull(result.next)
        val request = f.requests.single()
        assertEquals("GET", request.method)
        assertEquals("/subpath/media/subscriptions/scheduled", request.url.encodedPath)
        assertNull(request.url.query)
        assertEquals(secret, request.header("X-Plex-Token"))
        assertEquals("client", request.header("X-Plex-Client-Identifier"))
        assertEquals("no-cache", request.header("Cache-Control"))
        f.body = """{"MediaContainer":{"size":25,"MediaGrabOperation":[${List(25) { operation }.joinToString()}]}}"""
        val first = schedule.page(0)
        assertEquals(24, first.rows.size)
        assertEquals(1, schedule.page(checkNotNull(first.next)).rows.size)
        f.body = """{"MediaContainer":{"size":1,"offset":0,"totalSize":2,"MediaGrabOperation":[$operation]}}"""
        assertEquals(1, schedule.page(0).next)
        assertTrue(runCatching { schedule.page(1) }.isFailure)
    }

    @Test fun plexRecordingLibraryNeedsTheSelectedRuleAndAnIndependentPermittedSection() = runBlocking {
        val f = Fixture()
        val library = f.library(config(MediaServerKind.PLEX))
        val starts = f.now.plusSeconds(3600)
        f.body = """{"MediaContainer":{"size":1,"MediaGrabOperation":[{"mediaSubscriptionID":"42","status":"scheduled",
            "Metadata":{"type":"episode","title":"Rain","Media":[{"protocol":"livetv",
            "beginsAt":${starts.epochSecond},"endsAt":${starts.plusSeconds(600).epochSecond}}]}}]}}"""
        val programme = library.shelves.last().page(0).rows.single()
        val destination = programme.shelves.single()
        assertEquals(1, f.requests.size)
        assertNull(programme.replay)
        val rule = """{"MediaContainer":{"size":1,"MediaSubscription":[{"key":"42","targetLibrarySectionID":3}]}}"""
        val allowed = """{"MediaContainer":{"size":2,"Directory":[{"key":"8","type":"show","title":"Other"},
            {"key":"3","type":"show","title":"Saved TV"}]}}"""
        var currentRule = rule
        var sections = allowed
        f.afterSend = {
            f.body = when (f.requests.last().url.encodedPath) {
                "/subpath/media/subscriptions/42" -> currentRule
                "/subpath/library/sections" -> sections
                else -> error("Unexpected request")
            }
        }
        val rows = destination.page(0).rows
        assertEquals("Saved TV", rows.single().title)
        assertNull(rows.single().replay)
        assertEquals(listOf("Titles", "Collections"), rows.single().shelves.map { it.label })
        assertEquals(3, f.requests.size)
        for (invalid in listOf(rule.replace("42","43"), rule.replace("ID\":3","ID\":0"),
            rule.replace("ID\":3","ID\":\"../private\""))) {
            currentRule = invalid
            val before = f.requests.size
            assertTrue(destination.page(0).rows.isEmpty())
            assertEquals(before + 1, f.requests.size)
        }
        currentRule = rule
        for (unrelated in listOf(allowed.replace("\"3\"","\"4\""), allowed.replace("show","movie"),
            allowed.replace("\"8\"","\"3\""))) {
            sections = unrelated
            assertTrue(destination.page(0).rows.isEmpty())
        }
        f.status = 403
        assertTrue(destination.page(0).rows.isEmpty())
        assertTrue(library.current() && f.refused.isEmpty())
        f.status = 200
        val before = f.requests.size
        f.afterSend = { f.now = starts; f.body = rule }
        repeat(2) { assertTrue(destination.page(0).rows.isEmpty()) }
        assertEquals(before + 1, f.requests.size)
    }

    @Test fun plexDvrRefusalsStayScopedAndRetiredReadersCannotSurfaceScheduleData() = runBlocking {
        for (code in listOf(401, 403, 429)) {
            val f = Fixture()
            val library = f.library(config(MediaServerKind.PLEX))
            val schedule = library.shelves.single { it.label == "DVR schedule" }
            f.status = code
            val result = runCatching { schedule.page(0) }
            when (code) {
                401 -> assertTrue(result.isFailure && !library.current() && f.refused == listOf(401))
                403 -> {
                    assertTrue(result.getOrThrow().emptyMessage.contains("access", ignoreCase = true))
                    assertTrue(library.current() && f.refused.isEmpty())
                    f.status = 200
                    f.body = """{"MediaContainer":{"size":0}}"""
                    assertTrue(library.shelves.first().page(0).rows.isEmpty())
                }
                else -> assertTrue(result.exceptionOrNull() is LibraryRequestLimited && f.refused.isEmpty())
            }
        }
        val f = Fixture()
        val schedule = f.library(config(MediaServerKind.PLEX)).shelves.single { it.label == "DVR schedule" }
        f.body = """{"MediaContainer":{"size":0}}"""
        f.afterSend = { f.active = false }
        repeat(2) { assertTrue(runCatching { schedule.page(0) }.isFailure) }
        assertEquals(1, f.requests.size)
    }

    @Test fun plexShowsOpenOnlyTheirOwnLibraryEpisodesAndNeverAssumeARecording() = runBlocking {
        val f = Fixture()
        val library = f.library(config(MediaServerKind.PLEX))
        f.body = """{"MediaContainer":{"size":1,"Directory":[{"type":"show","key":"3","title":"TV"}]}}"""
        val section = library.shelves.first().page(0).rows.single()
        f.body = """{"MediaContainer":{"size":1,"Metadata":[{"type":"show","ratingKey":"22","title":"Weather"}]}}"""
        val show = section.shelves.first().page(0).rows.single()
        val episodes = show.shelves.single { it.label == "Episodes" }
        val episode = """{"type":"episode","ratingKey":"73","title":"Storm","grandparentRatingKey":"22",
            "librarySectionID":3,"index":2,"parentIndex":1,"key":"https://other.invalid/private"}"""
        f.body = """{"MediaContainer":{"size":3,"totalSize":4,"Metadata":[$episode,
            ${episode.replace("22","23")},${episode.replace("ID\":3","ID\":4")}]}}"""
        val page = episodes.page(0)
        val row = page.rows.single()
        assertEquals("Storm", row.title)
        assertTrue("S1" in row.detail && "E2" in row.detail && "record" !in row.detail.lowercase())
        assertNull(row.replay)
        assertEquals("/subpath/library/metadata/22/allLeaves", f.requests.last().url.encodedPath)
        assertEquals(3, page.next)
        f.body = """{"MediaContainer":{"size":1,"offset":3,"totalSize":4,"librarySectionID":5,"Metadata":[$episode]}}"""
        assertTrue(runCatching { episodes.page(3) }.isFailure)
        assertEquals("3", f.requests.last().header("X-Plex-Container-Start"))
        f.body = """{"MediaContainer":{"size":1,"Metadata":[${episode.replace("librarySectionID", "unverified")} ]}}"""
        assertTrue(episodes.page(0).rows.isEmpty())
        val special = episode.replace("parentIndex\":1","parentIndex\":0")
        f.body = """{"MediaContainer":{"size":2,"Metadata":[$special,${special.replace("73","0")}]}}"""
        assertEquals("S0 · E2", episodes.page(0).rows.single().detail)
    }

    @Test fun plexTitlesUseHeaderPaginationAndRejectMismatchedSections() = runBlocking {
        val f = Fixture()
        f.body = """{"MediaContainer":{"size":1,"Directory":[{"type":"show","key":"3","title":"Series"}]}}"""
        val section = f.library(config(MediaServerKind.PLEX)).shelves.single { it.label == "Libraries" }.page(0).rows.single()
        val titles = section.shelves.first()
        f.body = """{"MediaContainer":{"size":1,"offset":0,"totalSize":10000,"librarySectionID":"3",
          "Metadata":[{"type":"show","ratingKey":"400","title":"Example series","year":2020}]}}"""
        val page = titles.page(0)
        assertEquals("Example series",page.rows.single().title)
        assertEquals("Series · 2020",page.rows.single().detail)
        f.body = """{"MediaContainer":{"size":1,"offset":1,"totalSize":2,"librarySectionID":"4",
          "Metadata":[{"type":"show","ratingKey":"401","title":"Other library"}]}}"""
        assertTrue(runCatching { titles.page(checkNotNull(page.next)) }.isFailure)
        val request = f.requests.last()
        assertEquals("/subpath/library/sections/3/all",request.url.encodedPath)
        assertEquals("1",request.header("X-Plex-Container-Start"))
        assertEquals("24",request.header("X-Plex-Container-Size"))
        assertEquals(3, f.requests.size)
    }

    @Test fun noRequestForRetiredViewerMissingUserBadOffsetOrUnconnectedServer() = runBlocking {
        val f = Fixture()
        val base = config(MediaServerKind.JELLYFIN)
        for (invalid in listOf(base.copy(userId = ""), base.copy(apiKey = ""), base.copy(baseUrl = "file:///data"))) {
            assertTrue(runCatching { f.library(invalid).shelves.first().page(0) }.isFailure)
        }
        val shelf = f.library(base).shelves.first()
        for (offset in listOf(-1, Int.MAX_VALUE)) assertTrue(runCatching { shelf.page(offset) }.isFailure)
        f.active = false
        assertTrue(runCatching { shelf.page(0) }.isFailure)
        assertTrue(f.requests.isEmpty())
    }

    @Test fun lateSuccessOrDenialCannotReachAReplacementViewer() = runBlocking {
        for (status in listOf(200,401,403)) {
            val f = Fixture()
            f.body = """{"Items":[{"Type":"Movie","Id":"11","Name":"Old viewer"}],"TotalRecordCount":1}"""
            f.status = status
            f.afterSend = { f.active = false }
            val shelf = f.library(config(MediaServerKind.JELLYFIN)).shelves.first()
            assertTrue(runCatching { shelf.page(0) }.isFailure)
            assertEquals(1, f.requests.size)
            assertTrue(f.refused.isEmpty())
        }
    }

    @Test fun failuresNeverBroadenTheGrantFollowARedirectOrSubstituteCachedRows() = runBlocking {
        for (status in listOf(302,401,403,429,503)) {
            val f = Fixture()
            f.status = status
            val library = f.library(config(MediaServerKind.PLEX).copy(urls = listOf(root,"https://other.invalid")))
            val failure = runCatching { library.shelves.single { it.label == "Libraries" }.page(0) }.exceptionOrNull()
            assertNotNull(failure)
            assertEquals(1, f.requests.size)
            assertEquals(if (status == 401 || status == 403) listOf(status) else emptyList<Int>(), f.refused)
            assertFalse(failure.toString().contains(secret))
        }
    }

    @Test fun ignoredPagesAndOversizedRepliesFailClosed() = runBlocking {
        val f = Fixture()
        val shelf = f.library(config(MediaServerKind.JELLYFIN)).shelves.first()
        val tooMany = List(25) { """{"Type":"Movie","Id":"$it","Name":"Title"}""" }.joinToString()
        for (body in listOf(
            """{"Items":[],"StartIndex":0,"TotalRecordCount":24}""",
            """{"Items":[$tooMany],"StartIndex":24,"TotalRecordCount":100}""",
            """{"Items":[],"StartIndex":24,"TotalRecordCount":24}""" + " ".repeat(1_048_577),
        )) {
            f.body = body
            assertTrue(runCatching { shelf.page(24) }.isFailure)
        }
    }
}
