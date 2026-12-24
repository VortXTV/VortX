package com.vortx.android.home

import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CollectionsHubProductionTransportTest {
    @Test
    fun retiringDuringSetupPreventsOpeningTheRequest() = runBlocking {
        val setting = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val attempts = AtomicInteger()
        val stalled = object : HttpURLConnection(URL("https://catalogs.vortx.tv/3/test")) {
            override fun usingProxy() = false
            override fun connect() = Unit
            override fun disconnect() { release.countDown() }
            override fun setRequestProperty(key: String, value: String) {
                if (key.equals("accept", true)) {
                    setting.complete(Unit)
                    release.await(5, TimeUnit.SECONDS)
                }
                super.setRequestProperty(key, value)
            }
            override fun getResponseCode(): Int {
                attempts.incrementAndGet()
                return HTTP_NO_CONTENT
            }
        }
        val transport = CollectionsHubHttpTransport(openConnection = { stalled })
        val read = async { transport.getJson("/movie/123/external_ids") }
        try {
            withTimeout(3_000) { setting.await() }
            read.cancel()
            assertTrue(release.await(2, TimeUnit.SECONDS))
            read.join()
            assertTrue(read.isCancelled)
            assertEquals(0, attempts.get())
        } finally { release.countDown() }
    }

    @Test
    fun retiringAViewerDisconnectsTheStalledCatalogueReadOnce() = runBlocking {
        val opened = CompletableDeferred<Unit>()
        val closed = CountDownLatch(1)
        val disconnects = AtomicInteger()
        val stalled = object : HttpURLConnection(URL("https://catalogs.vortx.tv/3/test")) {
            override fun usingProxy() = false
            override fun connect() = Unit
            override fun disconnect() {
                disconnects.incrementAndGet()
                closed.countDown()
            }
            override fun getResponseCode(): Int {
                opened.complete(Unit)
                closed.await(5, TimeUnit.SECONDS)
                throw IOException("stopped")
            }
        }
        val transport = CollectionsHubHttpTransport(openConnection = { stalled })
        val read = async { transport.getJson("/movie/123/external_ids") }
        try {
            withTimeout(3_000) { opened.await() }
            read.cancel()
            assertTrue("disconnect must precede read timeout", closed.await(2, TimeUnit.SECONDS))
            read.join()
            assertTrue(read.isCancelled)
            assertEquals(1, disconnects.get())
        } finally { closed.countDown() }
    }

    @Test
    fun `list page preserves typed auth and HTTP failures`() = runBlocking {
        val connections = ArrayDeque(
            listOf(
                FakeHttpURLConnection(status = HttpURLConnection.HTTP_UNAUTHORIZED),
                FakeHttpURLConnection(status = HttpURLConnection.HTTP_UNAVAILABLE),
            ),
        )
        val source = source(connections)

        val auth = runCatching { source.page(discoverTarget(), movies(), "GB", 1, true) }.exceptionOrNull()
        val http = runCatching { source.page(discoverTarget(), movies(), "GB", 2, true) }.exceptionOrNull()

        assertTrue(auth is CollectionsHubTransportFailure.Auth)
        assertEquals(HttpURLConnection.HTTP_UNAUTHORIZED, (auth as CollectionsHubTransportFailure.Auth).statusCode)
        assertTrue(http is CollectionsHubTransportFailure.Http)
        assertEquals(HttpURLConnection.HTTP_UNAVAILABLE, (http as CollectionsHubTransportFailure.Http).statusCode)
    }

    @Test
    fun `discover page preserves malformed JSON and IOException failures`() = runBlocking {
        val transportFailure = IOException("offline")
        val connections = ArrayDeque(
            listOf(
                FakeHttpURLConnection(body = "not-json"),
                FakeHttpURLConnection(responseFailure = transportFailure),
            ),
        )
        val source = source(connections)

        val malformed = runCatching {
            source.page(CollectionsHubTarget.Discover(DiscoverList.UPCOMING), movies(), "GB", 1, true)
        }.exceptionOrNull()
        val io = runCatching {
            source.page(CollectionsHubTarget.Discover(DiscoverList.UPCOMING), movies(), "GB", 2, true)
        }.exceptionOrNull()

        assertTrue(malformed is CollectionsHubTransportFailure.MalformedJson)
        val failure = io as? IOException ?: throw AssertionError("Expected an IOException", io)
        assertEquals(transportFailure.message, failure.message)
    }

    @Test
    fun `parsed payload without a results array is not an honest empty page`() = runBlocking {
        val source = source(ArrayDeque(listOf(FakeHttpURLConnection(body = "{}"))))

        val failure = runCatching { source.page(discoverTarget(), movies(), "GB", 1, true) }.exceptionOrNull()

        assertTrue(failure is CollectionsHubTransportFailure.MalformedJson)
    }

    @Test
    fun `valid zero results is an honest empty signed page`() = runBlocking {
        val connection = FakeHttpURLConnection(body = "{\"results\":[]}")
        val source = source(ArrayDeque(listOf(connection)))

        val page = source.page(discoverTarget(), movies(), "GB", 1, true)

        assertTrue(page.items.isEmpty())
        assertFalse(page.hasMore)
        assertNotNull(connection.getRequestProperty("X-VX-Ts"))
        assertNotNull(connection.getRequestProperty("X-VX-Kid"))
        assertNotNull(connection.getRequestProperty("X-VX-Sig"))
    }

    @Test
    fun `ranked page publishes canonical cards without per-card enrichment or shuffle`() = runBlocking {
        val connection = FakeHttpURLConnection(
            body = """{"results":[{"id":123,"title":"Ranked first"},{"id":456,"title":"Ranked second"}]}""",
        )
        val source = source(ArrayDeque(listOf(connection)))

        val page = source.page(
            CollectionsHubTarget.Genre(
                GenreSpec("action", com.vortx.android.R.string.collections_genre_action, 28, null),
            ),
            movies(),
            "GB",
            1,
            false,
        )

        assertEquals(listOf("tmdb:123", "tmdb:456"), page.items.map { it.id })
        assertEquals(listOf("Ranked first", "Ranked second"), page.items.map { it.name })
        assertTrue(connection.requestedUrl.query.contains("page=1"))
        assertFalse(connection.requestedUrl.query.contains("vxday="))
    }

    private fun source(connections: ArrayDeque<FakeHttpURLConnection>) = EdgeCollectionsHubSource(
        transport = CollectionsHubHttpTransport(
            openConnection = { url -> connections.removeFirst().also { it.requestedUrl = url } },
        ),
    )

    private fun discoverTarget() = CollectionsHubTarget.Discover(DiscoverList.POPULAR)

    private fun movies() = CollectionsHubCategory("movies", com.vortx.android.R.string.collections_category_movies)
}

private class FakeHttpURLConnection(
    status: Int = HttpURLConnection.HTTP_OK,
    private val body: String = "",
    private val responseFailure: IOException? = null,
) : HttpURLConnection(URL("https://catalogs.vortx.tv/3/test")) {
    var requestedUrl: URL = url

    init {
        responseCode = status
    }

    override fun connect() = Unit

    override fun disconnect() = Unit

    override fun usingProxy(): Boolean = false

    override fun getURL(): URL = requestedUrl

    override fun getResponseCode(): Int {
        responseFailure?.let { throw it }
        return super.getResponseCode()
    }

    override fun getInputStream(): InputStream = ByteArrayInputStream(body.toByteArray(Charsets.UTF_8))
}
