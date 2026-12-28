package com.vortx.android.trickplay

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TmdbImdbResolverCancellationTest {

    @Test
    fun `cancelling a resolver request disconnects blocked HTTP I O`() = runBlocking {
        val control = CommunityTrickplayRequestControl()
        val connection = BlockingConnection()
        val result = async {
            TmdbImdbResolver.fetchExternalImdbId(
                media = "movie",
                tmdbId = "42",
                requestControl = control,
                openConnection = { connection },
            )
        }

        withTimeout(2_000L) { connection.responseStarted.await() }
        control.cancel()

        assertEquals(TmdbImdbResolution.TransportFailure, withTimeout(2_000L) { result.await() })
        assertTrue(connection.disconnected)
    }

    @Test
    fun `late successful identity response is ignored if permission expires before delivery`() = runBlocking {
        var permitted = true
        val connection = object : HttpURLConnection(URL("https://example.invalid")) {
            override fun getResponseCode() = 200
            override fun getInputStream(): java.io.InputStream {
                permitted = false
                return """{"imdb_id":"tt1234567"}""".byteInputStream()
            }
            override fun disconnect() = Unit
            override fun usingProxy(): Boolean = false
            override fun connect() = Unit
        }
        val result = TmdbImdbResolver.fetchExternalImdbId(
            media = "movie",
            tmdbId = "42",
            requestControl = CommunityTrickplayRequestControl { permitted },
            openConnection = { connection },
        )
        assertEquals(TmdbImdbResolution.TransportFailure, result)
    }

    private class BlockingConnection : HttpURLConnection(URL("https://example.invalid")) {
        val responseStarted = CompletableDeferred<Unit>()
        private val release = CompletableDeferred<Unit>()
        var disconnected = false

        override fun getResponseCode(): Int = runBlocking {
            responseStarted.complete(Unit)
            release.await()
            throw IOException("disconnected")
        }

        override fun disconnect() {
            disconnected = true
            release.complete(Unit)
        }

        override fun usingProxy(): Boolean = false

        override fun connect() = Unit
    }
}
