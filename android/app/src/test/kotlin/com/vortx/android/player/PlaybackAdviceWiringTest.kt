package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/** Exercise the platform-independent policy separately. These checks keep the installed readers on it. */
class PlaybackAdviceWiringTest {
    private val root = listOf(File("src/main"), File("app/src/main"), File("android/app/src/main")).first { it.isDirectory }
    private fun source(path: String) = root.resolve("kotlin/com/vortx/android/$path.kt").readText()

    @Test fun bothSettingsShellsReachTheOptInCheck() {
        assertTrue(source("ui/screens/PlaybackSettingsScreen").contains("PlaybackCheckSection("))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("R.string.playback_check_title"))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("PlaybackSettingsScreen("))
    }

    @Test fun localFormatCheckOnlyOpensTheOrdinaryDownloadsRoute() {
        assertTrue(source("ui/VortXApp").substringAfter("PlaybackSettingsScreen(onBack")
            .substringBefore("return@VortXTheme").contains("showDownloads = true"))
        assertTrue(source("ui/tv/TvShell").substringAfter("TvSettingsScreen(repo")
            .contains("onOpenDownloads = { changeDestination(TvDestination.DOWNLOADS) }"))
    }

    @Test fun retirementIsInstalledInTheMainProcessBeforeImportsOrAccountSync() {
        val startup = source("VortXApplication").substringAfter("override fun onCreate() {")
            .substringBefore("wireAccountSync()")
        assertTrue(startup.substringAfter("if (isCommunityJsBrokerProcess()) return", "")
            .contains("playbackAdviceRetirement ="))
    }

    @Test fun actualPlayerPreferencesApplyAndRetireLocalChoices() {
        for ((field, path) in mapOf(
            "BUFFER" to "player/tuning/BufferIntentProfile", "OUTPUT" to "player/PlayerSettings",
            "BACKGROUND" to "player/extras/PlayerVisualSettings", "FRAME" to "player/extras/PlayerVisualSettings",
        )) {
            assertTrue(field, source(path).contains("PlaybackAdjustment.$field.effective("))
            assertTrue(field, source(path).contains("PlaybackAdjustment.$field.retire("))
        }
        assertTrue(source("profile/ProfileStore").contains("forgetPlaybackAdvice("))
        for (file in listOf("backup_rules.xml", "data_extraction_rules.xml")) {
            assertTrue(root.resolve("res/xml/$file").readText().contains("vortx_caption_looks.xml"))
        }
    }
}
