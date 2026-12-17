package com.vortx.android.mediaserver

import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.cast.CastEligibility
import com.vortx.android.model.MediaType
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.extras.PlayerHandoff
import com.vortx.android.profile.UserProfile
import java.io.IOException
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID

class MediaServerAuthorizationTest {
    private val secret = "test-credential-42"
    private val root = "https://fixture.invalid:8096/prefix"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, root, secret, "viewer",
        UUID.randomUUID(), "My server", listOf(root))

    private class Fixture {
        val requests = mutableListOf<Request>()
        var code = 200
        var body = "[]"
        var range: String? = null
        var afterRequest: () -> Unit = {}
        val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("DNS forbidden")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests.add(request)
            afterRequest()
            Response.Builder().code(code).message("test").request(request).protocol(Protocol.HTTP_1_1)
                .apply {
                    range?.let { header("Content-Range", it) }
                    if (code == 302) header("Location", "https://other.invalid/never")
                }.body(body.toResponseBody()).build()
        }.build()
        val http = MediaServerHttp(calls)
    }

    @Test fun malformedResponsesCannotFallBackToTitleSearchOrLookLikeEmptyLibraries() = runBlocking {
        for ((kind, body) in listOf(
            MediaServerKind.PLEX to """{"MediaContainer":{"Metadata":"not an array"}}""",
            MediaServerKind.PLEX to """{"MediaContainer":{"size":1}}""",
            MediaServerKind.JELLYFIN to """{"Items":[null]}""",
            MediaServerKind.EMBY to """{"Items":{}}""",
        )) {
            val fixture = Fixture().also { it.body = body }
            val server = config.copy(kind = kind)
            val provider = if (kind == MediaServerKind.PLEX) PlexProvider(server, "fixture", fixture.http)
                else JellyfinProvider(server, fixture.http)
            var fallback = false
            val failure = runCatching { provider.editionsByImdb("tt123", null, null) {
                fallback = true
                emptyList()
            } }.exceptionOrNull()
            assertFalse("$kind attempted a second search after malformed data", fallback)
            assertSame(MediaServerProviderException.Malformed, failure)
            assertEquals(1, fixture.requests.size)
        }
    }

    @Test fun anIncompleteLocalConfigurationDoesNotExpireCredentials() = runBlocking {
        val fixture = Fixture()
        val provider = JellyfinProvider(config.copy(userId = ""), fixture.http)
        val failure = runCatching { provider.editionsByImdb("tt123", null, null) }.exceptionOrNull()
        assertSame(MediaServerProviderException.Unsupported, failure)
        assertTrue(fixture.requests.isEmpty())
    }

    @Test fun jellyfinOnlyUsesMediaBrowser() = runBlocking {
        val fixture = Fixture()
        val client = JellyfinClient(fixture.http)
        fixture.body = """{"AccessToken":"$secret","User":{"Id":"viewer"}}"""
        val login = client.authByPassword(root, "local", "password", "phone")
        assertEquals(root, login.authenticatedBase)
        assertEquals(secret, login.accessToken)
        val signIn = fixture.requests.first()
        assertEquals("POST", signIn.method)
        assertTrue(signIn.url.encodedPath.endsWith("/Users/AuthenticateByName"))
        assertTrue(signIn.header("Authorization")!!.contains("DeviceId=\"phone\""))
        assertNull(signIn.header("X-Emby-Authorization"))
        assertNull(fixture.requests.last().header("Authorization"))

        val linked = config.copy(deviceId = "phone")
        fixture.body = "[]"
        val recent = RepositoryMediaServerCatalogSource.fetchJellyfin(linked, MediaType.MOVIE, fixture.http)
        assertTrue(recent.getOrThrow().isEmpty())
        val latest = fixture.requests.last().url
        assertEquals("/prefix/Items/Latest", latest.encodedPath)
        assertEquals(listOf("viewer"), latest.queryParameterValues("userId"))
        assertEquals("20", latest.queryParameter("Limit"))
        fixture.body = """{"Items":[]}"""
        assertNull(JellyfinProvider(linked, fixture.http).findByImdb("tt777", null, null))
        for (request in fixture.requests.takeLast(2)) {
            assertEquals(1, request.headers.values("Authorization").size)
            assertTrue(request.header("Authorization")!!.startsWith("MediaBrowser "))
            assertTrue(request.header("Authorization")!!.contains("DeviceId=\"phone\""))
            assertTrue(request.header("Authorization")!!.contains("Token=\"$secret\""))
            assertNull(request.header("X-Emby-Token"))
            assertFalse(request.url.toString().contains(secret))
        }
    }

    @Test fun embyRetainsItsOwnSignInAndStaticTransport() = runBlocking {
        val fixture = Fixture()
        fixture.body = """{"AccessToken":"$secret","User":{"Id":"viewer"}}"""
        JellyfinClient(fixture.http).authenticateByName(root, "local", "password", "X-Emby-Authorization", "tv")
        assertNull(fixture.requests.first().header("Authorization"))
        assertNotNull(fixture.requests.first().header("X-Emby-Authorization"))
        val emby = config.copy(kind = MediaServerKind.EMBY)
        fixture.body = "[]"
        assertTrue(RepositoryMediaServerCatalogSource.fetchJellyfin(emby, MediaType.SERIES, fixture.http).isSuccess)
        assertEquals(secret, fixture.requests.last().header("X-Emby-Token"))
        assertEquals("/prefix/Users/viewer/Items/Latest", fixture.requests.last().url.encodedPath)
        assertNull(fixture.requests.last().url.queryParameter("userId"))
        assertTrue(JellyfinProvider(emby).streamUrl("one", null, null)!!.endsWith("&api_key=$secret"))
        assertThrows(IllegalArgumentException::class.java) { config.copy(kind = MediaServerKind.PLEX).accessHeaders() }
        Unit
    }

    @Test fun onlyAnUnsupportedJellyfinRouteUsesTheLegacyOperation() = runBlocking {
        for (status in listOf(404, 405)) {
            val fixture = Fixture()
            fixture.afterRequest = { fixture.code = if (fixture.requests.size == 1) status else 200 }
            val recent = RepositoryMediaServerCatalogSource.fetchJellyfin(config, MediaType.MOVIE, fixture.http)
            assertTrue(recent.getOrThrow().isEmpty())
            assertEquals(listOf("/prefix/Items/Latest", "/prefix/Users/viewer/Items/Latest"),
                fixture.requests.map { it.url.encodedPath })
            assertEquals("viewer", fixture.requests.first().url.queryParameter("userId"))
            assertNull(fixture.requests.last().url.queryParameter("userId"))
            assertTrue(fixture.requests.all {
                it.url.queryParameter("IncludeItemTypes") == "Movie" &&
                    it.url.queryParameter("Fields") == "ProviderIds" &&
                    it.headers.values("Authorization").size == 1 && !it.url.toString().contains(secret)
            })
            val retired = Fixture()
            retired.code = status
            val http = MediaServerHttp(retired.calls, homeCurrent = { retired.requests.isEmpty() })
            assertTrue(RepositoryMediaServerCatalogSource.fetchJellyfin(config, MediaType.SERIES, http).isFailure)
            assertEquals(1, retired.requests.size)
            val emby = Fixture().apply { code = status }
            assertTrue(RepositoryMediaServerCatalogSource.fetchJellyfin(
                config.copy(kind = MediaServerKind.EMBY), MediaType.MOVIE, emby.http,
            ).isFailure)
            assertEquals(1, emby.requests.size)
        }
    }

    @Test fun accessAndDeviceEvidenceAreNeverInferredFromAnEmptyLibrary() = runBlocking {
        val fixture = Fixture()
        for (status in listOf(401, 403, 500, 302)) {
            fixture.code = status
            val denied = RepositoryMediaServerCatalogSource.fetchJellyfin(config, MediaType.MOVIE, fixture.http)
            when (status) {
                401 -> assertSame(MediaServerProviderException.AuthFailed, denied.exceptionOrNull())
                403 -> assertSame(MediaServerProviderException.Denied, denied.exceptionOrNull())
                else -> assertTrue(denied.isFailure)
            }
        }
        assertEquals(4, fixture.requests.size)
        assertFalse(fixture.calls.followRedirects)
        assertFalse(fixture.calls.followSslRedirects)
        fixture.code = 200
        fixture.body = "{}"
        assertTrue(RepositoryMediaServerCatalogSource.fetchJellyfin(config, MediaType.MOVIE, fixture.http).isFailure)
        val blocked = JSONObject("""{"Policy":{"EnableAllDevices":false,"EnabledDevices":["other"]}}""")
        assertTrue(deviceExcluded(blocked, "phone"))
        assertFalse(deviceExcluded(blocked, "other"))
        for (policy in listOf("{}", """{"EnableAllDevices":true,"EnabledDevices":[]}""",
            """{"EnableAllDevices":"false","EnabledDevices":[]}""", """{"EnableAllDevices":false,"EnabledDevices":[7]}""")) {
            assertFalse(deviceExcluded(JSONObject().put("Policy", JSONObject(policy)), "phone"))
        }
        fixture.body = JSONObject().put("AccessToken", secret).put("User", blocked.put("Id", "viewer")).toString()
        assertSame(MediaServerAuthException.DeviceDenied, runCatching {
            JellyfinClient(fixture.http).authByPassword(root, "local", "password", "phone")
        }.exceptionOrNull())
    }

    @Test fun streamLocatorHoldsNoJellyfinSecret() = runBlocking {
        val fixture = Fixture()
        fixture.body = """{"Items":[{"Id":"item","Name":"fixture","ProviderIds":{"Imdb":"tt777"},"MediaSources":[{"Id":"cut","Container":"mkv"}]}]}"""
        val hit = JellyfinProvider(config, fixture.http).findByImdb("tt777", null, null)!!
        val url = hit.streamUrl
        assertEquals("$root/Videos/item/stream?static=true&mediaSourceId=cut&container=mkv", url)
        assertFalse(url.contains(secret))
        assertFalse(url.contains("api_key", true))
        assertFalse(url.contains("ApiKey", true))
        val selection = MediaServerSelection(config, hit, { true }, {})
        val row = selection.row.copy(nativePlaybackToken = "fixture")
        val playable = selection.resolve(row) { true }
        assertTrue(playable.headers.isEmpty() && row.requestHeaders.isEmpty())
        assertTrue(playable.playbackLease is MediaServerPlayback)
        assertFalse(playable.url.contains(secret) || playable.url.contains(root))
        assertFalse(playable.toString().contains(secret) || row.toString().contains(secret))
        assertFalse(CastEligibility.isCastable(playable))
        assertFalse(PlayerHandoff.canRouteExternally(playable))
        assertFalse(CastEligibility.isCastable(playable.copy(playbackLease = null)))
        assertEquals(PlayerEngineRouter.Engine.EXOPLAYER, PlayerEngineRouter.choose(playable, PlayerEngineRouter.Override.MPV))
        for (mpv in listOf(true, false)) {
            assertEquals(listOf(PlayerEngineRouter.Override.EXOPLAYER), PlayerLaunchPolicy.sourceChoices(row, mpv).map { it.preference })
            assertEquals(PlayerEngineRouter.Override.EXOPLAYER, PlayerLaunchPolicy.effectivePreference(PlayerEngineRouter.Override.MPV, playable, mpv))
        }
        assertThrows(IllegalStateException::class.java) {
            selection.resolve(row.copy(url = "https://other.invalid")) { true }
        }
        assertThrows(IllegalStateException::class.java) {
            MediaServerSelection(config, hit.copy(streamUrl = "https://other.invalid"), { true }, {}).resolve(row) { true }
        }
        playable.playbackLease!!.close()
        assertFalse(playable.providerIsCurrent())
    }

    @Test fun exactReaderHandlesSeekAndRejectsRedirectsDenialsInvalidRangesAndStaleOwners() {
        val fixture = Fixture()
        val failures = mutableListOf<Int>()
        var current = true
        val target = "$root/Videos/file/stream?static=true"
        val reader = MediaServerPlayback("handle", target, config.accessHeaders().getValue("Authorization"),
            { current }, { failures += it }, fixture.calls)
        fixture.body = "abcd"
        reader.open("handle", 0, -1).use { assertEquals("abcd", it.body.string()) }
        assertNull(fixture.requests.single().header("Range"))
        fixture.code = 206
        fixture.range = "bytes 10-13/50"
        reader.open("handle", 10, 4).use { assertEquals("abcd", it.body.string()) }
        assertEquals("bytes=10-13", fixture.requests.last().header("Range"))
        for (call in fixture.requests) {
            assertEquals(target, call.url.toString())
            assertEquals(listOf(config.accessHeaders()["Authorization"]), call.headers.values("Authorization"))
            assertNull(call.header("X-Emby-Token"))
        }
        fixture.range = "bytes 1-4/50"
        assertThrows(IOException::class.java) { reader.open("handle", 10, 4) }
        for (status in listOf(302, 401, 403)) {
            fixture.code = status
            // Both denials must reach the server. Each refusal now permanently retires its own grant.
            val other = MediaServerPlayback("handle", target, config.accessHeaders().getValue("Authorization"),
                { current }, { failures += it }, fixture.calls)
            assertThrows(IOException::class.java) { other.open("handle", 0, -1) }
            assertEquals(status == 302, other.active())
            if (status != 302) assertThrows(IOException::class.java) { other.open("handle", 0, -1) }
            other.close()
        }
        assertEquals(listOf(401, 403), failures)
        assertEquals(6, fixture.requests.size)
        assertThrows(IOException::class.java) { reader.open("https://other.invalid", 0, -1) }
        assertThrows(IOException::class.java) { reader.open("handle", Long.MAX_VALUE, 2) }
        assertEquals(6, fixture.requests.size)
        fixture.afterRequest = { current = false }
        assertThrows(IOException::class.java) { reader.open("handle", 0, -1) }
        assertThrows(IOException::class.java) { reader.open("handle", 0, -1) }
        assertEquals(listOf(401, 403), failures)
        reader.close()
        current = true
        assertThrows(IOException::class.java) { reader.open("handle", 0, -1) }
        assertEquals(7, fixture.requests.size)
    }

    @Test fun namespacesSurviveColdRestartWithoutAdoptingLegacyOrAnotherAccount() {
        val first = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val second = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 2)
        val id = config.id
        val legacy = "vortx.mediaserver.$id.token"
        val disk = mutableMapOf(legacy to "legacy", "vortx_mediaserver_meta" to "legacy")
        fun keys(account: SessionOwnerSnapshot.Account) = MediaServerAccountKeys.forOwner(account)!!.run {
            listOf(metadata, plexToken, token(id), backup(id))
        }
        val a = keys(first)
        assertTrue(a.none { it.contains(first.id) || it in disk })
        a.forEach { disk[it] = "A" }
        assertNull(MediaServerAccountKeys.forOwner(null))
        assertNull(MediaServerAccountKeys.forOwner(SessionOwnerSnapshot.SignedOutLocal(3)))
        assertNull(MediaServerAccountKeys.forOwner(SessionOwnerSnapshot.UnknownOrUnavailable(4)))
        assertNull(MediaServerAccountKeys.forOwner(SessionOwnerSnapshot.Account("not-an-id", 5)))
        val b = keys(second)
        assertTrue(b.none { it in disk })
        b.forEach { disk[it] = "B" }
        val cold = disk.toMutableMap()
        keys(second.copy(generation = 8)).forEach { assertEquals("B", cold.remove(it)) }
        keys(first.copy(generation = 9)).forEach { assertEquals("A", cold[it]) }
        assertEquals("legacy", cold[legacy])
        assertEquals("legacy", cold["vortx_mediaserver_meta"])
    }

    @Test fun blockingReadCannotDeliverToAReplacementViewer() {
        var current = true
        val reader = MediaServerPlayback("opaque", root, null, { current }, {})
        val held = object : java.io.ByteArrayInputStream(byteArrayOf(1)) {
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                current = false
                return super.read(buffer, offset, length)
            }
        }
        assertThrows(IOException::class.java) { reader.read(held, ByteArray(1), 0, 1) }
        assertEquals("movie.mkv", serverFileLabel("C:\\private\\movie.mkv?ApiKey=$secret"))
        assertEquals("show.mkv", serverFileLabel("https://host/path/show.mkv?token=$secret#fragment"))
    }

    @Test fun plexAndEmbyKeepTheirOwnTransportInsideTheLocalReader() {
        for (kind in listOf(MediaServerKind.EMBY, MediaServerKind.PLEX)) {
            val linked = config.copy(kind = kind)
            val target = if (kind == MediaServerKind.EMBY) "$root/Videos/file/stream?static=true&api_key=$secret"
                else "$root/library/parts/file?X-Plex-Token=$secret"
            val hit = MediaServerHit(kind, "file", "Title", "movie", null, 720,
                target, linked.id, "Server", 44, null)
            val selection = MediaServerSelection(linked, hit, { true }, {})
            val playable = selection.resolve(selection.row.copy(nativePlaybackToken = "fixture")) { true }
            assertTrue(playable.playbackLease is MediaServerPlayback)
            assertTrue(playable.headers.isEmpty())
            assertFalse(playable.url.contains(secret))
            assertFalse(CastEligibility.isCastable(playable))
            assertFalse(PlayerHandoff.canRouteExternally(playable))
            playable.playbackLease!!.close()
        }
    }

    @Test fun onlySettledOwnerAndSharedAdultMayUseExistingServerLinks() {
        val shared = UserProfile(name = "Shared", avatar = "blue")
        assertTrue(serverProfileEligible(shared, false))
        assertTrue(serverProfileEligible(shared.copy(isOwner = true), false))
        assertFalse(serverProfileEligible(shared.copy(usesOwnAccount = true), false))
        assertFalse(serverProfileEligible(shared.copy(isKids = true), false))
        assertFalse(serverProfileEligible(shared, true))
        assertFalse(serverProfileEligible(null, false))
    }

    @Test fun sourceIdentifiersNeverContainLocatorsOrCredentials() {
        for (kind in MediaServerKind.entries) {
            val hit = MediaServerHit(kind, "item", "Title", "movie", "mkv", 720,
                "$root/Videos/item/stream?static=true&ApiKey=$secret", config.id, "Server", 44, null)
            val row = MediaServerRepository.buildGroups(listOf(hit)).single().streams.single()
            assertFalse(row.id.contains(root))
            assertFalse(row.id.contains(secret))
            assertFalse(row.toString().contains(secret))
            assertFalse(hit.toString().contains(secret))
        }
    }

    @Test fun noSecretInValuesOrDurableDiagnostics() {
        val values = listOf(config, MediaServerAuthResult(secret, "viewer", null, null), QuickConnectInit(secret, "123456"))
        for (value in values) assertFalse(value.toString().contains(secret))
        for (line in listOf("?ApiKey=$secret", "&api_key=$secret", "Authorization: MediaBrowser Client=\"App\", Token=\"$secret\"")) {
            assertFalse(DiagnosticRedaction.scrub(line).contains(secret))
        }
    }

    @Test fun unsafeBaseIsNeverUsedForServerCredentials() {
        for (bad in listOf("$root?ApiKey=$secret", "$root#frag", "https://user@fixture.invalid", "http://host:99999")) {
            assertNull(MediaServerResolve.normalizedBase(bad))
        }
        assertEquals(root, MediaServerResolve.normalizedBase("$root/"))
    }
}
