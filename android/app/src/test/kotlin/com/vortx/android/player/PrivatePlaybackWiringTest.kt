package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The same early return must precede every shell-owned write, including the queue acceptance. */
class PrivatePlaybackWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun bothShellsKeepPrivateMountsOutOfNormalHistoryAndQueueConsumption() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val shell = source(path)
            val player = shell.substringAfter("if (playable != null) {")
            val privateHost = player.indexOf("PrivatePlayer(")
            assertTrue(path, privateHost >= 0 && privateHost < player.indexOf("var historyIdentity"))
            val exit = if (path.endsWith("/TvApp")) "return@TvMaterialTheme" else "return@VortXTheme"
            assertTrue(path, exit in player.substring(privateHost, player.indexOf("var historyIdentity")))
            val launch = shell.substringAfter("loadedMeta, requestedEngine ->").substringBefore("consumeAfterAccepted(")
            assertTrue(path, "privateSession != null" in launch)
            assertTrue(path, "return@" in launch.substringAfter("privateSession != null"))
        }
    }

    @Test fun explicitEntryIsEphemeralAndPrivateRouteNeverAttachesTrackingOrNext() {
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen", "ui/search/PlayLinkScreen")) {
            assertTrue(path, "PrivatePlaybackAction(" in source(path))
        }
        val host = source("player/PrivatePlayer")
        assertFalse(host.contains("rememberSaveable"))
        assertTrue(host.contains("Lifecycle.Event.ON_STOP"))
        val mount = host.substringAfter("PlayerScreen(").substringBefore("\n    )")
        for (callback in listOf("onSourcePresented", "onProgress", "watchPartyRoom", "onQueueNaturalEnd",
            "onWarmNext", "onSwitchEpisode", "onSwitchSource", "onSourceFailed", "onDownloadedNaturalEnd")) {
            assertFalse(callback, callback in mount)
        }
        assertTrue("isTvPlayer" in mount && "onBack" in mount)
    }

    @Test fun downloadsAndTvDirectLinksUseTheSameSingleUseAdmission() {
        for (path in listOf("ui/screens/DownloadsScreen", "ui/tv/TvDownloadsScreen")) {
            val screen = source(path)
            assertTrue(path, "rememberPrivateDownloadPlayback(" in screen)
            assertTrue(path, "PrivatePlaybackAction(" in screen)
        }
        val tv = source("ui/tv/TvDownloadsScreen").substringAfter("internal fun TvPlayLinkSheet(")
        assertTrue("rememberPrivateLinkPlayback(" in tv)
        val shell = source("ui/tv/TvShell")
        assertTrue(shell.lines().filter { "TvDownloadsScreen(" in it }.all { "partyRoom = partyRoom" in it })
        assertTrue("partyRoom = partyRoom" in shell.substringAfter("TvPlayLinkSheet(").substringBefore("onPlay ="))
    }

    @Test fun noNeighbourUpdatesOrTrackLearningDuringPrivatePlayback() {
        val downloads = source("downloads/DownloadedPlayback")
        val open = downloads.substringAfter("suspend fun openPrivateDownload(").substringBefore("private suspend fun openDownloadedPlayback(")
        assertTrue("refreshSeasonBoundaryOnMount = false" in open && "persistCapabilities = false" in open)
        assertTrue("playable.privateSession != null" in downloads.substringAfter("suspend fun refreshMountedDownloadSeasonBoundaries(")
            .substringBefore("val launchFile"))
        assertTrue("ended.privateSession != null" in downloads.substringAfter("suspend fun nextDownloadedPlayback(")
            .substringBefore("val current"))
        val chrome = source("player/PlayerChrome")
        assertTrue(chrome.lineSequence().filter { "trackStore.save(" in it }.all { "playable.privateSession == null" in it })
        val screen = source("player/PlayerScreen")
        assertTrue("currentPlayable.privateSession == null" in screen.substringBefore("currentOnAudioIntentChanged(intent)")
            .substringAfter("fun selectPlaybackAudio("))
        assertTrue("currentPlayable.privateSession != null" in screen.substringAfter("val dispatch = currentOnSourceFailed")
            .substringBefore("sourceFailureDispatched = true"))
    }

    @Test fun privacyCoversDirectCallbacksAndBackgroundPublication() {
        val screen = source("player/PlayerScreen")
        assertTrue("playable.privateSession?.owner" in screen)
        assertTrue("currentPlayable.privateSession == null && castManager.isEnabled" in screen)
        assertTrue("currentPlayable.privateSession != null" in screen.substringAfter("val trickplayCapture")
            .substringBefore("engine.captureFrameJpeg"))
        assertTrue("playable.privateSession != null" in source("player/PlayerMediaSession"))
        assertTrue("playable.privateSession != null" in source("profile/LastStreamStore")
            .substringAfter("fun saveReady(").substringBefore("latestPosition = null"))
    }
}
