package com.vortx.android.iptv

import com.vortx.android.model.Playable
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class LiveRecordHostTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
    }.first(File::isFile).readText()

    @Test fun mountedTransportMustRemainDirectAndSeekingClampsToTheCurrentWindow() {
        val source = Playable(recordRoot, "TV", isLive = true)
        assertTrue(source.isLiveRecordTransport())
        for (bad in listOf(source.copy(isLive = false), source.copy(isTorrent = true), source.copy(isTrailer = true),
            source.copy(communityJsTransport = true), source.copy(transportUrl = recordRoot), source.copy(userAgent = "agent"),
            source.copy(viaStreamingServer = true), source.copy(audioUrl = recordRoot), source.copy(externalSubtitles = listOf(recordRoot)),
            source.copy(headers = mapOf("Authorization" to "private")), source.copy(playbackLease = AutoCloseable {}))) {
            assertFalse(bad.isLiveRecordTransport())
        }
        assertEquals(0L, liveRecordSeek(25_000, 20_000, 5000, -30_000))
        assertEquals(20_000L, liveRecordSeek(25_000, 20_000, 5000, 30_000))
        assertEquals(20_000L, liveRecordSeek(25_000, 20_000, 5000, null))
        assertEquals(20_000L, liveRecordSeek(25_000, 20_000, -2000, null))
        assertEquals(24_000L, liveRecordSeek(25_000, 20_000, 24_000, 30_000))
        assertNull(liveRecordSeek(0, 0, 0, null))
        assertNull(liveRecordSeek(25_000, 25_001, 5000, null))
    }

    @Test fun phoneAndTvHaveOneForegroundRecorderAndLocalOnlyLibrary() {
        for (path in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen")) {
            assertTrue(path, source(path).contains("LiveRecordLibraryButton("))
        }
        assertTrue(source("ui/components/LiveGuideTools").contains("LiveRecordGuideButton("))
        assertTrue(source("player/PlayerScreen").contains("rememberLiveRecording("))
        assertTrue(source("player/PlayerChrome").contains("onLiveRecording"))
        assertTrue(source("ui/components/LiveRecordControls").contains("recordingSources("))
        assertTrue(source("ui/components/LiveRecordLibrary").contains("recordingSources("))
        assertTrue(source("ui/components/LiveRecordGuide").contains("recordingSources("))
        val player = source("player/LiveRecordPlayback")
        assertTrue(player.contains("player.clearMediaItems()") && player.contains("blockUntilDelivered"))
        assertTrue(player.contains("HlsMediaSource.Factory") && !player.contains("DefaultDataSource"))
        val control = source("ui/components/LiveRecordControls")
        assertTrue(control.contains("Lifecycle.Event.ON_PAUSE") && control.contains("onDispose"))
        val library = source("ui/components/LiveRecordLibrary")
        assertTrue(library.contains("FileDataSource.Factory()") && library.contains("release()"))
        assertTrue(library.contains("IS_PENDING") && !library.contains("ACTION_SEND"))
        assertTrue(source("iptv/LiveTVPreferences").contains("LiveRecordStore.retire("))
        assertTrue(source("engine/NativeCatalogRepository").contains("LiveRecordRights.urls(meta, direct)"))
        assertTrue(source("engine/NativeCatalogRepository").contains("LiveRecordRights.permitsEnvelope(metaReply.contentJson)"))
        assertTrue(source("engine/NativeCatalogRepository").contains("LiveRecordRights.permitsEnvelope(streamReply.contentJson)"))
        assertTrue(source("ui/tv/TvLiveScreen").contains("onOpenRecordings = numberInput::cancel"))
        assertTrue(source("ui/components/LiveRecordLibrary").contains("beforeOpen()"))
    }
}
