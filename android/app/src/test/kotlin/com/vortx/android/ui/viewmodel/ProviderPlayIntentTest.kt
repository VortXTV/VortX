package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.providerPlayIsCurrent
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProviderPlayIntentTest {
    private val direct = StreamSource("row", "Add-on", "Movie", url = "https://video.example/stream.mkv",
        sourceInstallation = SourceInstallation(), nativePlaybackToken = "bound")

    @Test fun ordinaryDirectSelectionNeverCapturesAProviderWriteRevision() = runBlocking {
        var reads = 0
        for (row in listOf(direct, direct.copy(url = "http://cdn.example/movie?part=1",
            requestHeaders = mapOf("Referer" to "https://app.example/")))) {
            val grant = selectedProviderPlay(row) { reads++; { true } }
            assertEquals(0, reads)
            assertFalse(resolvePlaybackChoice(grant) { providerPlayIsCurrent() })
        }
    }

    @Test fun otherSelectionsRetainTheirOriginalSingleCaptureAndLiveGrant() = runBlocking {
        val unchanged = listOf(null, direct.copy(url = null), direct.copy(sourceInstallation = null),
            direct.copy(nativePlaybackToken = null), direct.copy(nativePlaybackToken = " "), direct.copy(url = "file:///movie"),
            direct.copy(url = "http://localhost/video"), direct.copy(url = "http://localhost./movie"),
            direct.copy(url = "http://mediaserver/movie"),
            direct.copy(url = "https://media.internal/video"), direct.copy(url = "https://media.LoCaLhOsT./video"),
            direct.copy(url = "https://home.arpa/video"), direct.copy(url = "https://media.home.arpa/video"),
            direct.copy(url = "https://203.0.113.7/video"), direct.copy(url = "https://[::ffff:203.0.113.7]/video"),
            direct.copy(url = "http://media.lan/video"), direct.copy(url = "https://[fd00::1]/stream"),
            direct.copy(url = "http://127.0.0.1/video"), direct.copy(url = "http://192.168.1.2/movie"),
            direct.copy(url = "http://[::1]/video"), direct.copy(url = "http://home.local/video"),
            direct.copy(url = "https:///invalid"), direct.copy(url = null, isTorrent = true, infoHash = "hash"),
            direct.copy(isTorrent = true), direct.copy(infoHash = "hash"), direct.copy(url = null, nzbUrl = "nzb"),
            direct.copy(fileIdx = 0), direct.copy(fileMustInclude = "episode"), direct.copy(nzbUrl = "nzb"),
            direct.copy(nzbUrls = listOf("nzb")), direct.copy(usenetKnownHash = "hash"),
            direct.copy(usenetServers = listOf("server")), direct.copy(isMediaServer = true), direct.copy(vortxProvider = "server"),
            direct.copy(communityJsTransport = true), direct.copy(communityJsAdmission = { error("unexpected grant read") }),
            direct.copy(archive = StreamSource.Archive(1, null, emptyList())), direct.copy(ytId = "trailer"),
            direct.copy(externalUrl = "https://external.example/"))
        for ((index, row) in unchanged.withIndex()) {
            var reads = 0
            var current = true
            val grant = selectedProviderPlay(row) { reads++; { current } }
            assertEquals("selection $index", 1, reads)
            resolvePlaybackChoice(grant) {
                assertTrue(providerPlayIsCurrent())
                current = false
                yield()
                assertFalse(providerPlayIsCurrent())
            }
        }
    }

    @Test fun onlyOneChoiceCarriesTheCurrentGestureAndRevocationSurvivesSuspension() = runBlocking {
        var current = true
        val grant = { current }
        val calls = mutableListOf<Boolean>()
        for (index in 0..3) {
            resolvePlaybackChoice(grant.takeIf { index == 0 }) {
                calls += providerPlayIsCurrent()
            }
            assertFalse(providerPlayIsCurrent())
        }
        assertEquals(listOf(true, false, false, false), calls)
        resolvePlaybackChoice(grant) {
            assertTrue(providerPlayIsCurrent())
            current = false
            yield()
            assertFalse(providerPlayIsCurrent())
        }
        assertFalse(resolvePlaybackChoice(null) { providerPlayIsCurrent() })
        assertFalse(providerPlayIsCurrent())
    }
}
