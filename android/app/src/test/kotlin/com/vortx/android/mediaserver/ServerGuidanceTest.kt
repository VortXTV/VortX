package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
import com.vortx.android.player.PlaybackOwnerToken
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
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
    private val code = "012345"
    private fun poll(approved: String) =
        """{"DeviceId":"phone","Code":"$code","Secret":"$secret","Authenticated":$approved}"""

    private class Replies(vararg replies: Pair<Int, String>) {
        val requests = mutableListOf<Request>()
        var after: () -> Unit = {}
        val calls = MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            val (status, body) = replies[requests.size]
            requests.add(request)
            after()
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
        assertTrue("plexPartId = hit.partId" in source("mediaserver/MediaServerSelection"))
        assertTrue("init.secret, deviceId, init.code" in source("ui/screens/MediaServersScreen"))
        assertTrue("LibraryRequestLimited" in source("ui/screens/ServerLibraryScreen"))
        val settings = source("ui/screens/MediaServersScreen")
        assertTrue("preparedPlaybackAccess" in settings && "key(viewer, expired)" in settings)
        assertTrue("ServerLibrary.open(record.id, viewer" in settings && "signInCurrent = viewer::current" in settings)
        assertTrue("if (busy || !viewer.current()" in settings && "discoverServers(token, clientId, viewer::current)" in settings)
    }

    @Test fun onlyAnExplicitFalseMarksAPollPendingAndOnlyTrueExchanges() = runBlocking {
        var pending = 0
        val replies = Replies(200 to poll("false"), 200 to poll("true"),
            200 to """{"AccessToken":"$secret","User":{"Id":"viewer"}}""", 200 to "{}")
        val result = replies.client.awaitQuickConnect(root, secret, "phone", code, interval = 1,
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
            401 to """{"Authenticated":true}""", 429 to secret, 500 to secret,
            200 to poll("\"false\""), 200 to poll("\"true\""),
            200 to poll("true").replace(secret, "different"),
            200 to poll("false").replace(code, "999999"),
            200 to poll("true").replace("phone", "other"),
            200 to """{"Authenticated":false}""", 200 to """{"Authenticated":true}""")) {
            var pending = 0
            val replies = Replies(status to body)
            val problem = runCatching { replies.client.awaitQuickConnect(root, secret, "phone", code, interval = 1,
                onPending = { pending++ }) }.exceptionOrNull()
            assertEquals(if (status == 200) MediaServerAuthException.Decode else MediaServerAuthException.Http(status), problem)
            assertEquals(0, pending)
            assertEquals("GET", replies.requests.single().method)
        }
    }

    @Test fun timeoutAndRetirementHaveNoApprovalSideEffects() = runBlocking {
        val replies = Replies()
        assertSame(MediaServerAuthException.TimedOut, runCatching {
            replies.client.awaitQuickConnect(root, secret, "phone", code, expiresIn = 0, onPending = { fail() })
        }.exceptionOrNull())
        assertTrue(runCatching {
            replies.client.awaitQuickConnect(root, secret, "phone", code, current = { false }, onPending = { fail() })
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

    @Test fun plexPinPollStopsOnRefusalThrottleOrRetirementAndNeverTreatsJsonNullAsAToken() = runTest {
        val pin = PlexPin(123, "ABCD")
        for (status in listOf(401, 403, 429, 503)) {
            val replies = Replies(status to secret, 200 to """{"id":123,"authToken":"$secret"}""")
            val problem = runCatching {
                PlexClient.pollForToken(pin, "device", http = MediaServerHttp(replies.calls))
            }.exceptionOrNull()
            assertEquals(MediaServerAuthException.Http(status), problem)
            assertFalse(serverSignInMessage(problem as Exception).contains(secret))
            assertEquals(1, replies.requests.size)
        }
        val stale = Replies(200 to """{"id":123,"authToken":"$secret"}""")
        val expired = runCatching {
            PlexClient.pollForToken(pin, "device", current = { stale.requests.isEmpty() }, http = MediaServerHttp(stale.calls))
        }.exceptionOrNull()
        assertTrue(expired is kotlinx.coroutines.CancellationException)
        assertEquals(1, stale.requests.size)
        for (echo in listOf("", """"id":432,""", """"id":"123",""", """"id":123,"code":"WXYZ",""",
            """"id":123,"clientIdentifier":"other",""")) for (token in listOf("null", "\"$secret\"")) {
            val wrong = Replies(200 to """{${echo}"authToken":$token}""")
            assertSame(MediaServerAuthException.Decode, runCatching {
                PlexClient.pollForToken(pin, "device", http = MediaServerHttp(wrong.calls))
            }.exceptionOrNull())
            assertEquals(1, wrong.requests.size)
        }
        val good = Replies(200 to """{"id":123,"authToken":null}""",
            200 to """{"id":123,"code":"ABCD","clientIdentifier":"device","authToken":"$secret"}""")
        assertEquals(secret, PlexClient.pollForToken(pin, "device", http = MediaServerHttp(good.calls)))
        assertEquals(2, good.requests.size)
    }

    @Test fun profilePermissionRotationStopsHeldApprovalAndDiscoveryEvenOnTheSameOwner() = runBlocking {
        val owner = PlaybackOwnerToken()
        for (step in listOf("approval", "discovery", "probe")) {
            var profile = Any()
            val viewer = ServerSettingsViewer(owner, profile)
            fun current() = viewer.matches(owner, profile)
            val replies = if (step == "approval") Replies(200 to poll("true")) else Replies(200 to resources(), 200 to "{}")
            replies.after = { if (step != "probe" || replies.requests.size == 2) profile = Any() }
            val http = MediaServerHttp(replies.calls, signInCurrent = ::current)
            val problem = runCatching {
                if (step == "approval") JellyfinClient(http).awaitQuickConnect(root, secret, "phone", code, interval = 1,
                    current = ::current, onPending = { fail() })
                else PlexClient.discoverServers(secret, "device", ::current, http)
            }.exceptionOrNull()
            assertTrue(problem is kotlinx.coroutines.CancellationException)
            assertTrue(owner.isActive)
            assertFalse(current())
            assertEquals(if (step == "probe") 2 else 1, replies.requests.size)
            assertTrue(replies.requests.all { it.method == "GET" })
        }
    }

    private fun resources(name: String = "Server", machine: String = "machine", uri: String = root) =
        """[{"name":"$name","clientIdentifier":"$machine","accessToken":"server-key","provides":"server",
          "connections":[{"uri":"$uri"}]}]"""

    @Test fun plexDiscoveryKeepsCredentialEchoesOutOfNamesAndSavedConnectionDetails() = runBlocking {
        for (token in listOf(secret, "server-key")) {
            val replies = Replies(200 to resources(name = "Server $token"),
                200 to """{"MediaContainer":{"machineIdentifier":"machine"}}""")
            val found = PlexClient.discoverServers(secret, "device", { true }, MediaServerHttp(replies.calls))
            assertEquals("Plex", found.single().name)
            assertEquals(listOf("plex.tv", "fixture.invalid"), replies.requests.map { it.url.host })
            assertNull(replies.requests.last().header("X-Plex-Token"))
            for (unsafe in listOf(resources(machine = token), resources(uri = "$root/$token"))) {
                val reject = Replies(200 to unsafe)
                assertTrue(PlexClient.discoverServers(secret, "device", { true }, MediaServerHttp(reject.calls)).isEmpty())
                assertEquals(1, reject.requests.size)
            }
        }
    }

    @Test fun onlyTheSelectedPlexPartCanReportBandwidthAndStopFurtherRequestsIncludingAfterASeek() {
        val base = "$root/site"
        val target = "$base/library/parts/42/1700000000/file.mkv?X-Plex-Token=$secret"
        val config = MediaServerConfig(MediaServerKind.PLEX, base, secret, "", UUID.randomUUID(), "Server", listOf(base))
        val hit = MediaServerHit(config.kind, "9", "Fixture", "movie", "mkv", 1080, target, config.id,
            "Server", null, null, editionId = "7", partId = "42")
        for (seek in listOf(false, true)) {
            val replies = if (seek) Replies(200 to "file", 509 to secret) else Replies(509 to secret)
            val selection = MediaServerSelection(config, hit, { true }, { fail("A bandwidth limit is not a login refusal") }, replies.calls)
            val playable = selection.resolve(selection.row.copy(nativePlaybackToken = "selection")) { true }
            val lease = playable.playbackLease as MediaServerPlayback
            if (seek) lease.release(lease.open(playable.url, 0, -1))
            repeat(2) {
                assertThrows(IOException::class.java) { lease.open(playable.url, if (seek) 1L else 0L, -1) }
            }
            val issue = checkNotNull(playable.serverPlaybackIssue())
            assertEquals(ServerPlaybackIssue.DIRECT_PLAY_BANDWIDTH, issue)
            assertTrue(issue.stopRetry && !lease.active())
            assertTrue(issue.message.contains("lower-bitrate"))
            assertFalse(issue.message.contains(secret) || issue.message.contains("session"))
            assertEquals(if (seek) 2 else 1, replies.requests.size)
            assertEquals(target, replies.requests.last().url.toString())
            lease.close()
            assertNull(playable.serverPlaybackIssue())
        }
        for ((kind, url, part) in listOf(
            Triple(MediaServerKind.JELLYFIN, target, "42"), Triple(MediaServerKind.EMBY, target, "42"),
            Triple(MediaServerKind.PLEX, target, null), Triple(MediaServerKind.PLEX, target, "43"),
            Triple(MediaServerKind.PLEX, target.replace("/1700000000/", "/"), "42"),
            Triple(MediaServerKind.PLEX, target.replace("/parts/", "/other/"), "42"),
            Triple(MediaServerKind.PLEX, "$target&download=1", "42"),
        )) {
            val replies = Replies(509 to secret)
            val lease = MediaServerPlayback("handle", url, null, { true }, { fail() }, replies.calls, kind, plexPartId = part)
            assertThrows(IOException::class.java) { lease.open("handle", 0, -1) }
            assertEquals(ServerPlaybackIssue.UNAVAILABLE, lease.issue)
            lease.close()
        }
    }

    @Test fun plexRateRefusalDoesNotRetryAnotherAddressOfTheSameServer() = runBlocking {
        val replies = Replies(429 to secret, 200 to "{}")
        val config = MediaServerConfig(MediaServerKind.PLEX, root, secret, "", UUID.randomUUID(), "Server",
            listOf(root, "https://other.invalid"))
        val provider = PlexProvider(config, "client", MediaServerHttp(replies.calls))
        val failure = runCatching { provider.findByImdb("tt123", null, null) }.exceptionOrNull()
        assertTrue(failure is MediaServerProviderException.ProviderError)
        assertEquals(listOf("fixture.invalid"), replies.requests.map { it.url.host })
        val recent = Replies(429 to secret, 200 to "{}")
        val result = RepositoryMediaServerCatalogSource.fetchPlex(config, MediaType.MOVIE, MediaServerHttp(recent.calls), "client")
        assertTrue(result.exceptionOrNull() is MediaServerProviderException.ProviderError)
        assertEquals(listOf("fixture.invalid"), recent.requests.map { it.url.host })
    }

}
