package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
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
            { refused.add(it) }, http)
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
        val section = library.shelves.single().page(0).rows.single()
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

    @Test fun plexTitlesUseHeaderPaginationAndRejectMismatchedSections() = runBlocking {
        val f = Fixture()
        f.body = """{"MediaContainer":{"size":1,"Directory":[{"type":"show","key":"3","title":"Series"}]}}"""
        val section = f.library(config(MediaServerKind.PLEX)).shelves.single().page(0).rows.single()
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
            val failure = runCatching { library.shelves.single().page(0) }.exceptionOrNull()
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
