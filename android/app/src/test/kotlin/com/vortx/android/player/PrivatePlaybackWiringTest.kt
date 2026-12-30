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

    @Test fun privatePlaybackNeverBindsAndOnlyConfirmedVideoSurfaceFramesMayBeSaved() {
        val host = source("player/PlaybackPicture")
        val admitted = host.indexOf("!before.matches(after)")
        val timeline = host.indexOf("val anchor = previous.follow(key, engine, prefs, load, duration)")
        val bind = host.indexOf("it.attach(playable, anchor.durationMs)")
        val gate = host.indexOf("if (privateSession || viewer == null")
        assertTrue(gate >= 0 && gate < timeline && timeline < bind && bind < admitted &&
            admitted < host.indexOf("session.recordFrame("))
        assertTrue("state.durationMs <= 0 || isJunkPlayerDuration" in host.substringBefore("it.attach("))
        assertTrue("shield.permitsCommunity" in host.substringBefore("session.beginCommunityPreview("))
        assertTrue("engine.permitsStoredPreview(load)" in host)
        val stored = source("player/ExoPlayerEngine").substringAfter("fun permitsStoredPreview(")
            .substringBefore("override suspend fun captureFrameJpeg")
        assertTrue("video.cryptoType == C.CRYPTO_TYPE_NONE" in stored && "video.drmInitData == null" in stored &&
            "item.drmConfiguration == null" in stored)
        val media = source("player/ExoPlayerEngine").substringAfter("override suspend fun captureFrameJpeg")
            .substringBefore("override fun onEnterBackground(")
        assertTrue("playable.privateSession != null" in media && "item.drmConfiguration == null" in media)
        assertTrue("videoInputRange(video) == PlaybackDynamicRange.SDR" in media)
        assertTrue("state.value.seekRevision == revision" in media)
        assertTrue("playerView?.videoSurfaceView === surface" in media)
        val capture = source("player/SurfacePreview")
        assertTrue("val original = holder.surface" in capture && "PixelCopy.request(original, bitmap" in capture)
        assertFalse("MediaMetadataRetriever" in capture)
    }

    @Test fun privacyCoversDirectCallbacksAndBackgroundPublication() {
        val screen = source("player/PlayerScreen")
        assertTrue("playable.privateSession?.owner" in screen)
        assertTrue("currentPlayable.privateSession == null && castManager.isEnabled" in screen)
        assertTrue("privateSession = currentPlayable.privateSession != null" in
            screen.substringAfter("rememberPlaybackPicture(").substringBefore("create = { TrickplaySession"))
        val picture = source("player/PlaybackPicture")
        val capture = picture.substringBefore("engine.captureFrameJpeg")
        assertTrue("if (privateSession || viewer == null" in capture.substringBefore("create().also"))
        assertTrue("density == PreviewDensity.OFF" in capture)
        val sample = capture.substringAfter("fun sample(): CaptureStamp?").substringBefore("return CaptureStamp(")
        assertTrue("val live = engine.state.value" in sample)
        assertTrue("if (!active() || live.isPaused || live.seekRevision != revision || !live.hasPlaybackReceipt()) return null" in sample)
        assertTrue("val before = sample() ?: continue" in capture)
        val afterCapture = picture.substringAfter("engine.captureFrameJpeg").substringBefore("session.recordFrame")
        assertTrue("val after = sample() ?: continue" in afterCapture && "!before.matches(after)" in afterCapture)
        assertTrue("playable.privateSession != null" in source("player/PlayerMediaSession"))
        assertTrue("playable.privateSession != null" in source("profile/LastStreamStore")
            .substringAfter("fun saveReady(").substringBefore("latestPosition = null"))
    }
}
