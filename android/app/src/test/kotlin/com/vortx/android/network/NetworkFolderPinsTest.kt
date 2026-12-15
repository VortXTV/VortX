package com.vortx.android.network

import com.vortx.android.security.PersistentCredentialAvailability
import com.vortx.android.security.PersistentCredentialSnapshot
import java.io.File
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class NetworkFolderPinsTest {
    private val share = NetworkShare("share-one", "Hidden name", NetworkShareKind.WEBDAV,
        "https://private.invalid/root/", "secret-user", 100L)
    private var mounted = listOf(share)
    private var current = true
    private var available = true
    private val memory = mutableMapOf<String, String?>()
    private var writeAllowed = true
    private val pins = NetworkFolderPins({ mounted }, { keys ->
        PersistentCredentialSnapshot(if (available) PersistentCredentialAvailability.AVAILABLE
            else PersistentCredentialAvailability.UNAVAILABLE, keys.associateWith { memory[it] })
    }, { before, after ->
        (available && writeAllowed && before.all { (key, value) -> memory[key] == value }).also { if (it) memory.putAll(after) }
    })
    private fun viewer(account: String = "owner-id", profile: String = "profile-id") =
        checkNotNull(NetworkFolderViewer.admit(account, profile, kids = false, pending = false) { current })
    private val folder = share.url + "Family/Vacation%20films/"

    @Test fun onlyAListedFolderCanBeAddedAndOnlyAnExplicitOpenReturnsIt() {
        val owner = viewer()
        assertFalse(pins.change(owner, share, folder, listed = false, save = true))
        assertTrue(memory.isEmpty())
        assertTrue(pins.change(owner, share, folder, listed = true, save = true))
        assertFalse(pins.change(owner, share, folder, listed = true, save = true))
        val pin = pins.visible(owner).single()
        assertEquals("Vacation films", pin.label)
        assertEquals(folder, pin.url)
        assertTrue(pins.permits(owner, pin))
        for (forbidden in listOf(share.name, share.url, "private.invalid", share.username, "profile-id", "owner-id"))
            assertFalse(memory.toString().contains(forbidden))
        assertFalse(java.util.Objects.toString(pin).contains("Vacation"))
        assertTrue(pins.change(owner, share, folder, listed = false, save = false))
        assertFalse(pins.permits(owner, pin))
        assertTrue(pins.visible(owner).isEmpty())
    }

    @Test fun viewerAndShareReplacementCannotInheritAStaleShortcut() {
        val owner = viewer()
        assertTrue(pins.change(owner, share, folder, listed = true, save = true))
        val pin = pins.visible(owner).single()
        for (other in listOf(viewer(profile = "next"), viewer(account = "next"))) {
            assertTrue(pins.visible(other).isEmpty())
            assertFalse(pins.permits(other, pin))
        }
        for (changed in listOf(share.copy(id = "different"), share.copy(username = "replacement"),
            share.copy(name = "replacement"),
            share.copy(url = "https://other.invalid/root/"), share.copy(addedAtMs = 101),
            share.copy(kind = NetworkShareKind.HTTP))) {
            mounted = listOf(changed)
            assertTrue(pins.visible(owner).isEmpty())
            assertFalse(pins.permits(owner, pin))
            assertFalse(pins.change(owner, share, folder, listed = true, save = false))
        }
        mounted = listOf(share, share.copy())
        assertTrue(pins.visible(owner).isEmpty())
        mounted = listOf(share.copy())
        assertFalse(pins.permits(owner, pin))
        assertEquals(folder, pins.visible(owner).single().url)
        mounted = emptyList()
        assertTrue(pins.visible(owner).isEmpty())
        assertFalse(pins.permits(owner, pin))
    }

    @Test fun unresolvedOrRestrictedViewerAndUnreadableStorageCannotGrantAccess() {
        assertNull(NetworkFolderViewer.admit(null, "viewer", false, false) { true })
        assertNull(NetworkFolderViewer.admit("owner", "", false, false) { true })
        assertNull(NetworkFolderViewer.admit("owner", "viewer", true, false) { true })
        assertNull(NetworkFolderViewer.admit("owner", "viewer", false, true) { true })
        val owner = viewer()
        assertTrue(pins.change(owner, share, folder, listed = true, save = true))
        val pin = pins.visible(owner).single()
        available = false
        assertTrue(pins.visible(owner).isEmpty())
        assertFalse(pins.permits(owner, pin))
        assertFalse(pins.change(owner, share, folder, listed = true, save = false))
        available = true
        current = false
        assertFalse(pins.permits(owner, pin))
        assertTrue(pins.visible(owner).isEmpty())
        assertFalse(pins.change(owner, share, folder, listed = true, save = false))
    }

    @Test fun delayedShareRemovalRequiresTheOriginalViewerAndConfirmedErasureOfBothRecords() {
        val owner = viewer()
        val second = viewer(profile = "another")
        assertTrue(pins.change(owner, share, folder, true, true))
        assertTrue(pins.change(second, share, folder, true, true))
        memory["login-slot"] = "fixture"
        val before = memory.toMap()
        current = false
        assertFalse(pins.clearForRemoval(owner, share, "login-slot"))
        assertEquals(before, memory)
        current = true
        writeAllowed = false
        assertFalse(pins.clearForRemoval(owner, share, "login-slot"))
        assertEquals(before, memory)
        assertEquals(1, pins.visible(second).size)
        writeAllowed = true
        assertTrue(pins.clearForRemoval(owner, share, "login-slot"))
        assertNull(memory["login-slot"])
        assertTrue(pins.visible(owner).isEmpty())
        assertTrue(pins.visible(second).isEmpty())
    }

    @Test fun evenStoredOrServerSuppliedPathsCannotEscapeTheRoot() {
        val owner = viewer()
        for (kind in NetworkShareKind.entries) {
            val root = if (kind == NetworkShareKind.SMB) "smb://nas/video/" else "https://nas/video/"
            val source = share.copy(kind = kind, url = root)
            mounted = listOf(source)
            assertTrue(pins.change(owner, source, root + "Season%201/", listed = true, save = true))
            for (bad in listOf("../", "%2e%2E/", "%252e%252e/", "a%2Fb/", "a%5Cb/", "%00/",
                ".hidden/", "a/..;/", "a/%252f/", "a/?token=secret/", "a/#login/", "/host/", "", "file.mkv")) {
                assertFalse(bad, pins.change(owner, source, root + bad, listed = true, save = true))
            }
            assertFalse(pins.change(owner, source, root.replace("nas", "evil") + "Movies/", true, true))
            assertEquals("Season 1", pins.visible(owner).single().label)
        }
        for (path in listOf("../out", "%2E%2E/out", "%252E%252E/out", "a%2fb", "%5c..%5cout", "a%00b", "..;/out"))
            assertFalse(path, NetworkSharePolicy.isInside(share.url + path, share.url))
        assertFalse(NetworkSharePolicy.isInside("https://secret@private.invalid/root/a/", share.url))
    }

    @Test fun aRedirectCannotCarryAStaleViewerOrEscapeToAnotherFolderRoot() = runBlocking {
        val requests = mutableListOf<String>()
        var redirect = share.url + "next/"
        var retire = true
        val client = NetworkShareClient(OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            requests += request.url.encodedPath
            if (retire) current = false
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(302).message("redirect").header("Location", redirect).body("".toResponseBody()).build()
        }.build())
        val login = NetworkShareClient.Login("viewer", "fixture")
        suspend fun load() = client.list(folder, share.kind, share.url, login) { current }
        assertTrue(runCatching { load() }.isFailure)
        assertEquals(1, requests.size)
        assertTrue(runCatching { load() }.isFailure)
        assertEquals(1, requests.size)
        current = true
        retire = false
        redirect = share.url + "%252e%252e/out/"
        assertTrue(runCatching { load() }.isFailure)
        assertEquals(2, requests.size)
    }

    @Test fun leavingDuringAPlayProbeRetiresBothRedirectAndRangedGetWhileTheViewerIsStillLive() = runBlocking {
        val owner = viewer()
        for (status in listOf(302, 405, 501)) {
            var selected = true
            val requests = mutableListOf<String>()
            val client = NetworkShareClient(OkHttpClient.Builder().addInterceptor { chain ->
                requests += chain.request().method
                selected = false
                Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                    .code(status).message("fixture").header("Location", folder + "next.mp4")
                    .body("".toResponseBody()).build()
            }.build())
            val login = NetworkShareClient.Login("viewer", "fixture")
            assertTrue(runCatching {
                client.resolveForPlayback(folder + "file.mp4", share.url, login) { selected && owner.current() }
            }.isFailure)
            assertEquals(listOf("HEAD"), requests)
            assertTrue(owner.retained())
        }
    }

    @Test fun phoneAndTvOpenOnlyOnClickAndKeepSharePlaybackOutOfTheMetadataPipeline() {
        fun read(path: String) = File("src/main/kotlin/com/vortx/android/ui/" + path + ".kt").readText()
        for (screen in listOf("VortXApp", "tv/TvShell")) assertTrue(read(screen).contains("HomeWithPinnedFolders("))
        for (screen in listOf("screens/NetworkSharesScreen", "tv/TvNetworkSharesScreen")) {
            assertTrue(read(screen).contains("NetworkFolderPinControl("))
            assertTrue(read(screen).contains("if (browser.remove(share))"))
        }
        assertTrue(read("tv/TvApp").contains("local.providerIsCurrent()"))
        val home = read("network/HomeNetworkFolders")
        assertTrue(home.contains("openPinned("))
        assertFalse(home.contains("onFocusChanged"))
        assertFalse(home.contains("store.list("))
        val browser = read("network/NetworkShareBrowser")
        assertTrue(browser.contains("store.pins.permits("))
        assertTrue(browser.contains("store.playbackTarget("))
        assertTrue(browser.contains("current = selected, retained = access"))
        assertTrue(browser.contains("isActive && admitted(level)"))
        assertTrue(browser.substringAfter("fun back()").substringBefore("stack = stack.dropLast").contains("retire()"))
        assertFalse(browser.contains("mediaRef ="))
        assertFalse(browser.contains("subtitleMetadata ="))
    }
}
