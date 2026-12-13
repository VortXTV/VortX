package com.vortx.android.mediaserver

import java.io.File
import java.io.IOException
import kotlinx.coroutines.runBlocking
import okhttp3.Dns
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class ServerGuidanceTest {
    private val root = "https://fixture.invalid"
    private val secret = "fixture-private"

    private class Replies(vararg replies: Pair<Int, String>) {
        val requests = mutableListOf<Request>()
        val calls = MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            val (status, body) = replies[requests.size]
            requests.add(request)
            Response.Builder().code(status).message("fixture-private").protocol(Protocol.HTTP_1_1)
                .request(request).body(body.toResponseBody()).build()
        }.build()
        val client = JellyfinClient(MediaServerHttp(calls))
    }

    @Test fun disabledAndDeniedAreDistinctBeforeAnApprovalCodeIsIssued() = runBlocking {
        assertFalse(Replies(200 to "false").client.quickConnectEnabled(root, "phone"))
        for (status in listOf(401, 403, 429, 500)) {
            val replies = Replies(status to secret)
            val failure = runCatching { replies.client.quickConnectEnabled(root, "phone") }.exceptionOrNull()
            assertEquals(MediaServerAuthException.Http(status), failure)
            assertEquals(1, replies.requests.size)
        }
    }

    @Test fun onlyNumericPairingCodesCanBeDisplayedAndTheSecretCannotBeTheCode() = runBlocking {
        for ((key, code) in listOf(secret to secret, "123456" to "123456", "1234" to "123456",
            secret to "https://fixture.invalid", secret to "12", secret to "09A987")) {
            val replies = Replies(200 to """{"Secret":"$key","Code":"$code"}""")
            val failure = runCatching { replies.client.initiateQuickConnect(root, "phone") }.exceptionOrNull()
            assertSame(MediaServerAuthException.Decode, failure)
        }
        val replies = Replies(200 to """{"Secret":"$secret","Code":"012345"}""")
        assertEquals("012345", replies.client.initiateQuickConnect(root, "phone").code)
    }

    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File("${it}src/main/kotlin/com/vortx/android/$path.kt")
    }.first(File::isFile).readText()

    @Test fun actualQuickConnectReportsPendingOnlyFromThePollAndUsesSafeFailures() {
        val settings = source("ui/screens/MediaServersScreen")
        val jellyfin = settings.substringAfter("private fun JellyfinAddFlow(").substringBefore("private fun EmbyAddFlow(")
        assertTrue("onPending =" in jellyfin && "checkingApproval" in jellyfin)
        assertFalse("e.message" in jellyfin || "it.message" in jellyfin)
        assertTrue("serverSignInMessage(" in jellyfin)
        assertTrue("MediaServersScreen(" in source("ui/tv/TvSettingsScreen"))
        assertTrue("MediaServersScreen(" in source("ui/VortXApp"))
    }

    @Test fun localProgressiveReaderAndBothRecoverySurfacesObserveTheSameLease() {
        val player = source("player/PlayerScreen")
        assertTrue("serverPlaybackIssue()" in player.substringAfter("var sourceFailureDispatched").substringBefore("val dispatch ="))
        assertTrue("serverPlaybackIssue()" in player.substringAfter("errorDetail = when {").substringBefore("sourceOptions ="))
        val engine = source("player/ExoPlayerEngine")
        val lease = engine.substringAfter("if (server != null) {").substringBefore("// yt-direct")
        assertTrue("MediaServerDataSource(server)" in lease)
        assertTrue("setLoadErrorHandlingPolicy(" in lease)
        assertTrue("kind = config.kind" in source("mediaserver/MediaServerSelection"))
    }

    @Test fun onlyAnExplicitFalseMarksAPollPendingAndOnlyTrueExchanges() = runBlocking {
        var pending = 0
        val replies = Replies(200 to """{"Authenticated":false}""", 200 to """{"Authenticated":true}""",
            200 to """{"AccessToken":"$secret","User":{"Id":"viewer"}}""", 200 to "{}")
        val result = replies.client.awaitQuickConnect(root, secret, "phone", interval = 1,
            onPending = { pending++ })
        assertEquals(1, pending)
        assertEquals(secret, result.accessToken)
        assertEquals(listOf("GET", "GET", "POST", "GET"), replies.requests.map { it.method })
        assertTrue(replies.requests[2].url.encodedPath.endsWith("/Users/AuthenticateWithQuickConnect"))
        assertEquals(1, replies.requests.count { it.method == "POST" })
    }

    @Test fun invalidPollCannotBecomePendingOrAnExchange() = runBlocking {
        for ((status, body) in listOf(200 to "{}", 200 to """{"Authenticated":"false"}""",
            200 to """{"Authenticated":"true"}""", 403 to """{"Authenticated":false}""",
            401 to """{"Authenticated":true}""", 429 to secret, 500 to secret)) {
            var pending = 0
            val replies = Replies(status to body)
            val problem = runCatching { replies.client.awaitQuickConnect(root, secret, "phone", interval = 1,
                onPending = { pending++ }) }.exceptionOrNull()
            assertEquals(if (status == 200) MediaServerAuthException.Decode else MediaServerAuthException.Http(status), problem)
            assertEquals(0, pending)
            assertEquals("GET", replies.requests.single().method)
        }
    }

    @Test fun timeoutAndRetirementHaveNoApprovalSideEffects() = runBlocking {
        val replies = Replies()
        assertSame(MediaServerAuthException.TimedOut, runCatching {
            replies.client.awaitQuickConnect(root, secret, "phone", expiresIn = 0, onPending = { fail() })
        }.exceptionOrNull())
        assertTrue(runCatching {
            replies.client.awaitQuickConnect(root, secret, "phone", current = { false }, onPending = { fail() })
        }.exceptionOrNull() is kotlinx.coroutines.CancellationException)
        assertTrue(replies.requests.isEmpty())
    }

    @Test fun failuresAreRedactedAndDistinguishPasswordAccessDeviceAndTimeout() {
        val password = serverSignInMessage(MediaServerAuthException.Http(401), password = true)
        val quick = serverSignInMessage(MediaServerAuthException.Http(401))
        val denied = serverSignInMessage(MediaServerAuthException.Http(403), password = true)
        val device = serverSignInMessage(MediaServerAuthException.DeviceDenied)
        val timeout = serverSignInMessage(MediaServerAuthException.TimedOut)
        assertEquals(5, setOf(password, quick, denied, device, timeout).size)
        assertTrue("password" in password)
        assertTrue("denied" in denied && "device" !in denied)
        assertTrue("device" in device && "timed out" in timeout.lowercase())
        for (error in listOf(IOException(secret), MediaServerAuthException.Network(secret),
            IllegalArgumentException("$root?token=$secret"))) {
            assertFalse(serverSignInMessage(error).contains(secret))
            assertFalse(serverSignInMessage(error).contains(root))
        }
    }

    @Test fun media3RefusalsAndRateLimitsStayOnTheExactReader() {
        for (kind in MediaServerKind.entries) for (status in listOf(401, 403, 429, 503)) {
            val replies = Replies(status to """{"message":"$secret session limit reached"}""")
            val refused = mutableListOf<Int>()
            val lease = MediaServerPlayback("handle", "$root/path?q=$secret", null, { true },
                { refused += it }, replies.calls, kind = kind)
            assertNull(lease.issue)
            assertThrows(IOException::class.java) { lease.open("handle", 0, -1L) }
            val issue = checkNotNull(lease.issue)
            val copy = issue.message.lowercase()
            assertFalse("$secret" in copy || "session" in copy || "subscription" in copy || "bandwidth" in copy)
            assertEquals(status == 401, "sign in" in copy)
            assertEquals(status == 403, "denied" in copy)
            assertEquals(status == 403 && kind == MediaServerKind.PLEX, "remote" in copy)
            assertEquals(status == 429, "requests" in copy)
            assertEquals(status == 503, "unavailable" in copy)
            assertEquals(status in setOf(401, 403, 429), issue.stopRetry)
            assertEquals(if (status in setOf(401,403)) listOf(status) else emptyList(), refused)
            assertEquals(1, replies.requests.size)
            lease.close()
            assertNull(lease.issue)
        }
    }

}
