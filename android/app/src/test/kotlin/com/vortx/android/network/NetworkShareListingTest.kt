package com.vortx.android.network

import java.io.IOException
import java.io.InputStream
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Offline fixtures. No listening port, share connection or account is needed. */
class NetworkShareListingTest {
    @Test fun davUsesOnlySuccessfulDirectProperties() {
        val root = "https://nas.invalid/films/"
        fun parse(body: String) = NetworkSharePolicy.parseWebDav(body, root, root)
        val rows = requireNotNull(parse("""
        <multistatus xmlns="DAV:" xmlns:v="urn:vendor">
          <response><href>/films/denied.mp4</href><status>HTTP/1.1 403 Forbidden</status>
            <propstat><prop><displayname>Hidden.mp4</displayname></prop><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/missing.mkv</href>
            <propstat><prop><getcontentlength>99</getcontentlength></prop><status>HTTP/1.1 404 Not Found</status></propstat></response>
          <response><href>/films/mixed.mp4</href>
            <propstat><prop><getcontentlength>11</getcontentlength><resourcetype><collection/></resourcetype></prop>
              <status>HTTP/1.1 403 Forbidden</status></propstat>
            <propstat><status>HTTP/2 200 OK</status><prop><displayname>Movie &amp; Co.mp4</displayname></prop></propstat>
            <propstat><prop><getcontentlength>8123456789</getcontentlength></prop><status>HTTP/1.1 206 Partial Content</status></propstat>
            <propstat><prop><displayname>Wrong.mp4</displayname><getcontentlength>9</getcontentlength></prop>
              <status>HTTP/1.1 404 Not Found</status></propstat></response>
          <response><v:href>/films/other.mp4</v:href><href>/films/keep.mkv</href>
            <propstat><prop><v:displayname>Other</v:displayname><v:getcontentlength>100</v:getcontentlength>
              <resourcetype><v:collection/></resourcetype><v:extension><collection/><getcontentlength>2</getcontentlength></v:extension>
              <collection/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/Shows</href><propstat><prop><resourcetype><collection/></resourcetype></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/invalid.mp4</href><propstat><prop><displayname>Invalid</displayname></prop>
            <status>HTTP/1.1 2000 Invalid</status></propstat></response>
          <response><href>/films/ambiguous.mp4</href><propstat><prop><displayname>Ambiguous</displayname></prop>
            <status>HTTP/1.1 404 Missing</status><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/legacy.mp4</href><propstat><prop><getcontentlength>73</getcontentlength></prop></propstat></response>
          <v:response><href>/films/vendor.mp4</href></v:response>
          <v:extension><response><href>/films/nested.mp4</href></response></v:extension>
        </multistatus>
        """.trimIndent()))
        assertEquals(listOf("Movie & Co.mp4", "keep.mkv", "Shows", "legacy.mp4"), rows.map { it.name })
        assertEquals(listOf(false, false, true, false), rows.map { it.isFolder })
        assertEquals(listOf(8_123_456_789L, null, null, 73L), rows.map { it.size })
        assertEquals(root + "keep.mkv", rows[1].url)
        assertEquals(root + "Shows/", rows[2].url)
        assertEquals(listOf("simple.mp4"), parse("""<multistatus><response><href>/films/simple.mp4</href></response></multistatus>""")?.map { it.name })
        val folder = """<d:multistatus xmlns:d="DAV:"><d:response><d:href>/films/Old/</d:href><d:collection/></d:response></d:multistatus>"""
        assertTrue(parse(folder)?.firstOrNull()?.isFolder == true)
        assertNull(parse("""<multistatus xmlns="urn:vendor"><response><href>/films/other.mp4</href></response></multistatus>"""))
    }

    /** Simulates a client waiting to finish a request header, without connecting a socket. */
    private class WaitingClient : Socket() {
        private val released = CountDownLatch(1)
        val closed get() = released.count == 0L
        override fun setSoTimeout(timeout: Int) = Unit
        override fun getInputStream() = object : InputStream() {
            override fun read(): Int {
                released.await(5, TimeUnit.SECONDS)
                throw IOException()
            }
        }
        override fun close() {
            released.countDown()
            super.close()
        }
    }

    @Test fun idleListenerDiscardsAnExpiredGrantWithoutAnotherAddressOrRequest() {
        var time = 0L
        val listener = object : ServerSocket() {
            var first = true
            override fun getLocalPort() = 18888
            override fun accept(): Socket {
                if (!first) throw IOException()
                first = false
                throw java.net.SocketTimeoutException()
            }
        }
        val relay = NetworkShareSmbRelay({ error("No file should open") }, now = { time })
        try {
            relay.javaClass.getDeclaredField("server").apply { isAccessible = true }.set(relay, listener)
            val location = checkNotNull(NetworkSharePolicy.smbLocation("smb://fixture.invalid/share/movie.mkv"))
            checkNotNull(relay.address(SmbTarget(location, NetworkShareClient.Login("", ""), "movie.mkv")))
            time += TimeUnit.HOURS.toMillis(13)
            relay.javaClass.getDeclaredMethod("acceptLoop", ServerSocket::class.java)
                .apply { isAccessible = true }.invoke(relay, listener)
            val grants = relay.javaClass.getDeclaredField("grants").apply { isAccessible = true }.get(relay) as Map<*, *>
            assertTrue("Expired file retained without another request", grants.isEmpty())
            assertTrue("Idle listener stayed open", listener.isClosed)
        } finally {
            relay.close()
        }
    }

    @Test fun productionShareLeaseBelongsToTheMountedPlayerAndSurvivesDecoderRebuilds() {
        fun source(path: String) = java.io.File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        val store = source("network/NetworkShareStore")
        val browser = source("ui/network/NetworkShareBrowser")
        val player = source("player/PlayerScreen")
        assertTrue(store.contains("relay.prepare("))
        assertTrue(store.contains("playbackLease = lease"))
        assertTrue(browser.contains("onPlay(playable)"))
        assertTrue(browser.contains("playable.playbackLease?.close()"))
        val effect = player.substringAfter("DisposableEffect(currentPlayable.playbackLease)")
            .substringBefore("fun releaseBoundEngine")
        assertTrue(effect.contains("currentPlayable.playbackLease?.close()"))
        val start = player.substringAfter("LaunchedEffect(playbackSessionKey, forceExoPlayer, enginePreference)")
        assertTrue(start.indexOf("smbPlayback?.mount()") in 0 until start.indexOf("resourceReleaseGate.beginConstruction()"))
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            assertTrue(source(host).contains("PlayerScreen("))
            assertTrue(source(host).contains(".providerIsCurrent()"))
        }
    }

    @Test fun relayRejectsExcessClientsAndCancelsPendingReadsOnClose() {
        val clients = List(10) { WaitingClient() }
        val listener = object : ServerSocket() {
            var index = 0
            override fun accept(): Socket = clients.getOrNull(index++) ?: throw IOException()
        }
        val relay = NetworkShareSmbRelay({ error("no file should open") })
        try {
            // Drive the listener synchronously so rejection and shutdown can be checked without sleeps.
            relay.javaClass.getDeclaredField("server").apply { isAccessible = true }.set(relay, listener)
            relay.javaClass.getDeclaredMethod("acceptLoop", ServerSocket::class.java)
                .apply { isAccessible = true }.invoke(relay, listener)
            assertEquals(8, clients.count { !it.closed })
            assertTrue(clients.takeLast(2).all { it.closed })
            relay.close()
            assertTrue(clients.all { it.closed })
        } finally {
            relay.close()
            clients.forEach { it.close() }
        }
    }
}
