package com.vortx.android.iptv

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveBackupWiringTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
    }.first(File::isFile).readText()

    @Test fun aRestoredPhoneDetailCannotLoseItsPlaylistConstraint() {
        val code = source("ui/VortXApp")
        val launch = code.substringAfter("fun openLiveItem(").substringBefore("val onRandomLibraryPlay")
        assertTrue("forLiveRoute(" in launch)
        assertTrue("station.exclusive" in launch)
        assertTrue("openDetail(null)" in launch && "backupDetail =" in launch && "savedDetailId = persistentItem?.id" in code)
        assertTrue("backupDetail === current" in code)
    }

    @Test fun touchAndTvReachTheEditorPlayerRecoveryPickerAndStationDetail() {
        for (screen in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen")) {
            assertTrue(screen, "LiveBackupEditor(" in source(screen) && "R.string.live_backups" in source(screen))
        }
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val code = source(shell)
            assertTrue(shell, "rememberLiveBackupMenu(" in code)
            assertTrue(shell, "liveBackups =" in code.substringAfter("PlayerScreen(").substringBefore("onSourceFailed ="))
            assertTrue(shell, "liveBackups =" in code.substringAfter("ManualSourcePickOverlay(").substringBefore("onPick ="))
            assertTrue(shell, "liveBackups =" in code.substringAfter("DetailScreen(").substringBefore("onPlay ="))
        }
        val chrome = source("player/PlayerChrome")
        assertTrue("onLiveBackup" in chrome.substringAfter("ControlSheet.MORE ->").substringBefore("liveChannels.forEach"))
        assertTrue("onLiveBackup" in chrome.substringAfter("PlayerErrorOverlay(").substringBefore("detail = errorDetail"))
        assertTrue("onLiveBackup" in source("player/PlayerScreen"))
        for (detail in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(detail, "LiveBackupButton(" in source(detail))
        }
    }
}
