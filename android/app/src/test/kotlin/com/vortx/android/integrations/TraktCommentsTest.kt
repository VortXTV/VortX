package com.vortx.android.integrations

import com.vortx.android.assertDiagnosticOmits
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import java.io.File
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Callback
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TraktCommentsTest {
    private val imdb = "tt1234567"
    private val movie = checkNotNull(TraktCommentTarget.title(MediaType.MOVIE, imdb))
    private val show = checkNotNull(TraktCommentTarget.title(MediaType.SERIES, imdb))
    private val special = Episode("$imdb:0:2", "Special", 0, 2)
    private val row = """{"id":23,"user":{"username":"Reader","images":{"avatar":"https://invalid.test"}},"comment":"A quiet ending.","review":true,"spoiler":false,"likes":4,"created_at":"2026-11-21T03:02:01.000Z"}"""

    @Test fun exactIdentitiesOnly() {
        for (invalid in listOf("tt0000000", "tt123456", "tt12345678901", "TT1234567", "tt1234567\n",
            "tt1234567/ratings", "tt1234567?x", "tmdb:123", " tt1234567", "tt１２３４５６７")) {
            assertNull(TraktCommentTarget.title(MediaType.MOVIE, invalid))
        }
        assertNull(TraktCommentTarget.title(MediaType.TV, imdb))
        assertNull(TraktCommentTarget.title(MediaType.CHANNEL, imdb))
        assertNull(movie.episode(listOf(special), special.id))
        assertNull(show.episode(listOf(special), null))
        assertNull(show.episode(listOf(special), "unknown"))
        assertNull(show.episode(listOf(special, special.copy(episode = 1)), special.id))
        assertNull(show.episode(listOf(special, special.copy(id = "another")), special.id))
        for (invalid in listOf(special.copy(hasExplicitSeason = false), special.copy(hasExplicitEpisode = false),
            special.copy(season = -1), special.copy(season = 10000), special.copy(episode = 0),
            special.copy(episode = 100000), special.copy(id = "tt9999999:0:2"), special.copy(id = "opaque"),
            special.copy(id = "another:0:2"),
            special.copy(id = "$imdb:0:3"), special.copy(id = ""))) {
            assertNull(show.episode(listOf(invalid), invalid.id))
        }
    }

    @Test fun onlyUserSelectedPageAndSortGoToPublicRoute() = runBlocking {
        val requests = mutableListOf<Request>()
        val reader = synthetic { request, _ -> requests += request; reply(request) }
        assertTrue(requests.isEmpty())
        val episode = checkNotNull(show.episode(listOf(special), special.id))
        listOf(movie, show, episode).forEachIndexed { index, target ->
            assertTrue(reader.read(target, TraktCommentSort.entries[index], index + 1) { true } is TraktCommentPage)
        }
        assertEquals(listOf(
            "https://api.trakt.tv/movies/$imdb/comments/likes?page=1&limit=10",
            "https://api.trakt.tv/shows/$imdb/comments/newest?page=2&limit=10",
            "https://api.trakt.tv/shows/$imdb/seasons/0/episodes/2/comments/oldest?page=3&limit=10",
        ), requests.map { it.url.toString() })
        for (request in requests) {
            assertEquals("GET", request.method)
            assertNull(request.body)
            assertEquals("public-test-client", request.header("trakt-api-key"))
            assertEquals("2", request.header("trakt-api-version"))
            assertNull(request.header("Authorization"))
            assertNull(request.header("Cookie"))
        }
        for (page in listOf(-1, 0, 1001, Int.MAX_VALUE)) assertNull(reader.read(movie, TraktCommentSort.LIKES, page) { true })
        for (key in listOf("", "a\nb", "a b", "a".repeat(129))) {
            assertNull(synthetic(key) { _, _ -> error("invalid client") }.read(movie, TraktCommentSort.LIKES, 1) { true })
        }
        assertEquals(3, requests.size)
    }

    @Test fun noBodyOrMediaAppearsWithoutIndividualDisclosure() = runBlocking {
        val marker = """<b>[SpOiLeR]SECRET[/spoiler] ![img](https://invalid.test/x)\u202e"""
        val tagged = row.replace("A quiet ending.", marker).replace("23,", "24,").replace("\"review\":true", "\"review\":false")
        val flagged = row.replace("23,", "25,").replace("\"spoiler\":false", "\"spoiler\":true")
        val page = read("[$row,$tagged,$flagged]") as TraktCommentPage
        assertEquals(3, page.comments.size)
        assertTrue(page.comments.all { it.body(revealed = false) == null })
        val first = page.comments.first()
        assertFalse(first.spoiler)
        assertTrue(first.review)
        assertEquals("Reader", first.author)
        assertEquals(4L, first.likes)
        assertEquals("2026-11-21", first.created?.toString())
        assertEquals("A quiet ending.", first.body(revealed = true))
        assertNull(first.body(revealed = false))
        val second = page.comments[1]
        assertTrue(second.spoiler)
        assertTrue(page.comments[2].spoiler)
        assertFalse(second.review)
        assertNull(second.body(false))
        assertTrue(second.body(true)!!.contains("SECRET"))
        assertFalse(second.body(true)!!.contains('\u202e'))
        assertDiagnosticOmits(second, "SECRET")
        assertTrue((read("""[{"id":2,"comment":"[spoiler]unfinished"}]""") as TraktCommentPage).comments.single().spoiler)
    }

    @Test fun boundedStrictParserDoesNotTrustMalformedOrDuplicateItems() = runBlocking {
        for (bad in listOf("{}", "[] trailing", "[null]", "[{},false]", "[$row,$row]",
            "[${row.replace("A quiet ending.", "a".repeat(16001))}]", "[${row.replace("23,", "0,")}]",
            "[${row.replace("23,", "\"23\",")}]","[${row.replace("23,", "23,\"id\":24,")}]",
            "[" + List(11) { row.replace("23,", "${it + 1},") }.joinToString() + "]",
            " ".repeat(524288) + "[]")) assertTrue(read(bad) is TraktCommentFailure)
        val partial = read("[null,$row]") as TraktCommentPage
        assertEquals(1, partial.comments.size)
        assertFalse((read("[]") as TraktCommentPage).more)
        assertTrue(read("[]", type = "text/html") is TraktCommentFailure)
    }

    @Test fun pageHeadersRespectAClampedLimitAndNeverCrossBounds() = runBlocking {
        val headers = mapOf("X-Pagination-Page" to "1", "X-Pagination-Page-Count" to "2", "X-Pagination-Limit" to "1")
        assertTrue((read("[$row]", headers) as TraktCommentPage).more)
        assertFalse((read("[$row]", headers + ("X-Pagination-Page-Count" to "1")) as TraktCommentPage).more)
        assertFalse((read("[$row]", mapOf("X-Pagination-Page-Count" to "1001"), page = 1000) as TraktCommentPage).more)
        assertTrue(read("[$row]", headers + ("X-Pagination-Page" to "2")) is TraktCommentFailure)
        assertTrue(read("[$row]", headers + ("X-Pagination-Limit" to "0")) is TraktCommentFailure)
        assertTrue(read("[$row]", headers + ("X-Pagination-Page-Count" to "x")) is TraktCommentFailure)
    }

    @Test fun redirectsAndFailuresAreTerminalAndThrottlingSurvivesReopening() = runBlocking {
        var calls = 0
        var now = 100_000L
        val reader = synthetic(clock = { now }) { request, _ ->
            calls++
            if (calls == 1) reply(request, status = 429, headers = mapOf("Retry-After" to "23")) else reply(request)
        }
        assertEquals(23, (reader.read(movie, TraktCommentSort.LIKES, 1) { true } as TraktCommentThrottle).seconds)
        now += 2000L
        assertEquals(21, (reader.read(show, TraktCommentSort.NEWEST, 2) { true } as TraktCommentThrottle).seconds)
        assertEquals(1, calls)
        now += 21000L
        assertTrue(reader.read(movie, TraktCommentSort.OLDEST, 1) { true } is TraktCommentPage)
        assertEquals(2, calls)
        assertEquals(60, (read("[]", status = 429) as TraktCommentThrottle).seconds)
        for (code in listOf(201, 302, 404, 401, 503)) assertTrue(read("[]", status = code) is TraktCommentFailure)
        val redirected = synthetic { request, _ ->
            reply(request.newBuilder().url("https://invalid.test/").build())
        }
        assertTrue(redirected.read(movie, TraktCommentSort.LIKES, 1) { true } is TraktCommentFailure)
    }

    @Test fun failedCallCreationAndHttpDateCooldownStayInTheReader() = runBlocking {
        val unavailable = TraktCommentReader("public-test-client", transport = Call.Factory { error("No dispatcher") })
        assertTrue(unavailable.read(movie, TraktCommentSort.NEWEST, 1) { true } is TraktCommentFailure)
        val cooldown = synthetic(clock = { 100_000L }) { request, _ ->
            reply(request, status = 429, headers = mapOf("Retry-After" to "Thu, 1 Jan 1970 00:02:03 GMT"))
        }
        assertEquals(23, (cooldown.read(show, TraktCommentSort.OLDEST, 1) { true } as TraktCommentThrottle).seconds)
    }

    @Test fun retiredViewersCannotStartOrReceiveAndCancellationStopsTheCall() = runBlocking {
        var active = false
        var calls = 0
        val reader = synthetic { request, _ -> calls++; active = false; reply(request, "[$row]") }
        assertNull(reader.read(movie, TraktCommentSort.LIKES, 1) { active })
        assertEquals(0, calls)
        active = true
        assertNull(reader.read(movie, TraktCommentSort.LIKES, 1) { active })
        assertEquals(1, calls)
        val started = CompletableDeferred<Call>()
        val release = CountDownLatch(1)
        val blocked = synthetic { request, call ->
            started.complete(call)
            release.await(5, TimeUnit.SECONDS)
            reply(request)
        }
        val job = async(start = CoroutineStart.UNDISPATCHED) { blocked.read(show, TraktCommentSort.NEWEST, 1) { true } }
        try {
            val call = withTimeout(3000) { started.await() }
            job.cancelAndJoin()
            assertTrue(call.isCanceled())
        } finally { release.countDown() }
    }

    @Test fun bothDetailsRequireAnExplicitTransientVisitAndPrivatePlaybackLeavesDetail() {
        fun source(relative: String) = listOf("", "app/", "android/app/").map {
            File("${it}src/main/kotlin/com/vortx/android/ui/$relative.kt")
        }.first(File::isFile).readText()
        for (file in listOf("screens/DetailScreen", "tv/TvDetailScreen")) {
            assertTrue(source(file).contains("TraktCommentActions("))
        }
        for (file in listOf("VortXApp", "tv/TvApp")) {
            assertTrue(source(file).contains("playable.privateSession != null"))
            assertFalse(source(file).contains("TraktCommentActions("))
        }
        val reader = source("components/TraktCommentActions")
        assertTrue(reader.contains("isUnrestrictedAdult(roster)"))
        assertTrue(reader.contains("canReadTraktComments("))
        assertTrue(reader.contains("Lifecycle.Event.ON_STOP"))
        assertTrue(reader.contains("SecureFlagPolicy.SecureOn"))
        assertTrue(reader.contains("BuildConfig.TRAKT_CLIENT_ID"))
        assertTrue(reader.contains("focusRequester("))
        assertFalse(reader.contains("rememberSaveable"))
        assertFalse(reader.contains("TRAKT_CLIENT_SECRET"))
        assertFalse(reader.contains("TraktAuth"))
        assertFalse(reader.contains("AsyncImage"))
    }

    private suspend fun read(body: String, headers: Map<String, String> = emptyMap(), page: Int = 1,
                             status: Int = 200, type: String = "application/json") =
        synthetic { request, _ -> reply(request, body, status, headers, type) }.read(movie, TraktCommentSort.LIKES, page) { true }

    private fun synthetic(clientId: String = "public-test-client", clock: () -> Long = System::currentTimeMillis,
                          response: (Request, Call) -> Response) =
        TraktCommentReader(clientId, clock, Call.Factory { request ->
            // No HTTP client, DNS or socket. Only expose the asynchronous Call methods this reader owns.
            val cancelled = AtomicBoolean()
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { proxy, method, args ->
                when (method.name) {
                    "cancel" -> cancelled.set(true)
                    "isCanceled" -> cancelled.get()
                    "enqueue" -> {
                        val callback = args!!.single() as Callback
                        thread(isDaemon = true) { callback.onResponse(proxy as Call, response(request, proxy)) }
                    }
                    else -> error("Unexpected call method")
                }
            } as Call
        })

    private fun reply(request: Request, body: String = "[]", status: Int = 200,
                      headers: Map<String, String> = emptyMap(), type: String = "application/json") =
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(status).message("Synthetic")
            .body(body.toResponseBody(type.toMediaType())).apply {
                headers.forEach { (name, value) -> header(name, value) }
            }.build()
}
