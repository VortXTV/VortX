package com.vortx.android.iptv

import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IPTVGuideRedirectTest {
    private val original = "https://guide.invalid/meta/tv/news.json"

    private class Reply(url: URL, val status: Int, val location: String? = null) : HttpURLConnection(url) {
        var closed = false
        override fun connect() = Unit
        override fun disconnect() { closed = true }
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getHeaderField(name: String) = if (name == "Location") location else null
        override fun getInputStream() = "listing".byteInputStream()
    }

    @Test fun returningToTheOriginalURLDoesNotRestoreStationEvidence() = runTest {
        val first = Reply(URL(original), 302, "https://cdn.invalid/listing")
        first.setRequestProperty("X-VX-Sig", "fixture")
        // The second connection's final URL simulates a platform redirect back to the start.
        val last = Reply(URL(original), 200)
        val requested = mutableListOf<String>()
        val result = IPTVHttp.request("GET", original) { url ->
            requested += url.toExternalForm()
            if (requested.size == 1) first else last
        }
        assertEquals(listOf(original, first.location), requested)
        assertFalse(first.instanceFollowRedirects)
        assertTrue(last.instanceFollowRedirects)
        assertNull(last.getRequestProperty("X-VX-Sig"))
        assertTrue(first.closed && last.closed)
        assertEquals("listing", result.body)
        assertTrue(result.isSuccess && result.redirected)
    }

    @Test fun directReadsRelativeRedirectsAndConverterPostStaySeparate() = runTest {
        val direct = IPTVHttp.request("GET", original) { Reply(it, 200) }
        assertTrue(direct.isSuccess && !direct.redirected)
        val relative = IPTVHttp.request("GET", original) {
            if (it.path.endsWith("news.json")) Reply(it, 307, "/today")
            else { assertEquals("/today", it.path); Reply(it, 200) }
        }
        assertTrue(relative.isSuccess && relative.redirected)
        var reads = 0
        val blocked = IPTVHttp.request("POST", original) { reads++; Reply(it, 302, "/other") }
        assertEquals(1, reads)
        assertFalse(blocked.isSuccess)
        assertFalse(blocked.confirmedRevocation)
        val invalid = IPTVHttp.request("GET", original) { reads++; Reply(it, 303, "file:///fixture") }
        assertFalse(invalid.isSuccess)
        assertEquals(2, reads)
    }
}
