package com.vortx.android.iptv

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveHudWiringTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
    }.first(File::isFile).readText()

    @Test fun bothShellsReuseTheExactStationRouteAfterPlayerExit() {
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val code = source(shell)
            assertTrue(shell, "openRecent = ::openStation" in code)
            assertTrue(shell, "playing != null" in code.substringAfter("fun openStation(").substringBefore("val backups ="))
            assertTrue(shell, "selected.vm.admitsChannel(selected, selected.item)" in code)
        }
        val chrome = source("player/PlayerChrome")
        assertTrue("LiveHudButton(" in chrome && "ControlSheet.LIVE" in chrome && "LiveHudPanel(" in chrome)
        val controls = source("player/LiveHudControls")
        assertTrue("horizontalScroll(" in controls && "focusRequester(" in controls && "playerSheetBackKeys(" in controls)
        for (term in listOf("LiveGuideLoader(", "ensureLiveCatalogsLoaded(", ".streamUpdates(", ".play(", ".resolve(")) {
            assertFalse(term, term in controls)
        }
    }

    @Test fun theSameHistoryControlsAreAvailableBeforeTuningAndDuringPlayback() {
        for (screen in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen")) {
            assertTrue(screen, "LiveHistoryButton(" in source(screen))
        }
        for (screen in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen",
            "ui/screens/LiveGuideScreen", "ui/tv/TvLiveGuideScreen")) {
            assertTrue(screen, "rememberLiveHistoryAccess(" in source(screen))
            assertTrue(screen, "history?.invoke() == true" in source(screen))
        }
        val dialog = source("ui/components/LiveHistoryButton")
        assertTrue("live_history_clear" in dialog && "live_history_disable" in dialog && "live_history_enable" in dialog)
        assertTrue("ChannelHistoryAction(" in source("player/LiveHudControls"))
        assertTrue("isUnrestrictedAdult(roster)" in dialog && "isPickerRosterCurrent(" in dialog)
        assertTrue("rememberLiveHudAccess(" in source("ui/components/LiveTVControls"))
        assertTrue("guideProgrammeText(" in source("player/LiveHudControls"))
        assertTrue("guideStationText(" in source("player/LiveHudControls"))
    }

    @Test fun manualStationChoicesReachRealRenderersWithoutChangingTheGlobalFit() {
        val player = source("player/PlayerScreen")
        assertTrue("rememberLiveHud(" in player && "liveEdits?.audio(track)" in player)
        val adjustment = player.substringAfter("onAdjustAudioDelay = adjust@{ delta ->", "")
            .substringBefore("onSelectAudioOutputMode =")
        assertTrue("val seconds = outputDelay.adjust(delta)" in adjustment)
        assertTrue("engine.setAudioDelay(seconds)" in adjustment && "liveEdits?.delay(seconds)" in adjustment)
        assertTrue("engine.setAudioDelay(outputDelay.setStation(seconds))" in player)
        assertTrue("liveEdits?.fit(mode)" in player && "else com.vortx.android.player.extras.AspectRatioSetting.setCurrent" in player)
        assertTrue("engine.setAudioDelay(" in player && "engine.selectAudioTrack(" in player)
        assertTrue("canObserveLocalBuffering(partySession?.state?.value?.phase" in player)
        assertTrue("sourceSwitchState.playable === currentPlayable" in player)
    }
}
