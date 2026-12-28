package com.vortx.android.ui.episodes

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class EpisodeOrderWiringTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File("${it}src/main/kotlin/com/vortx/android/$path.kt")
    }.first(File::isFile).readText()

    @Test fun phoneTabletAndTvUseTheSameCardFocusOnlyRoute() {
        for (file in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val host = source(file)
            assertTrue(file, host.contains("rememberEpisodeOrderAccess("))
            assertTrue(file, host.contains("viewModel.beginEpisodeBrowse("))
            assertTrue(file, host.contains("viewModel.selectSeason(target.season)"))
            assertTrue(file, host.contains("episodeChoices?.revealFor(target)"))
        }
        val phone = source("ui/screens/DetailScreen")
        val tv = source("ui/tv/TvDetailSections")
        for (host in listOf(phone, tv)) {
            assertTrue(host.contains("EpisodeNavigationControls("))
            assertTrue(host.contains("numbering = numbering"))
        }
        val controls = source("ui/components/EpisodeNavigationControls")
        assertTrue(controls.contains("EpisodeOrderControl("))
        assertTrue(controls.contains("visit, tv, isCurrent, onJump"))
    }

    @Test fun editorIsLocalAndRetiresWithItsOwnerAndVisit() {
        val controls = source("ui/episodes/EpisodeOrderControl")
        val dialog = source("ui/episodes/EpisodeOrderDialog")
        assertTrue(controls.contains("isUnrestrictedAdult(roster)"))
        assertTrue(controls.contains("viewer.current()"))
        assertTrue(controls.contains("canUseEpisodeChoices(detail)"))
        assertTrue(controls.contains("noBackupFilesDir"))
        assertTrue(controls.contains("peekMeta("))
        assertTrue(controls.contains("Lifecycle.Event.ON_PAUSE"))
        assertTrue(source("profile/ProfileStore").contains("forgetEpisodeOrders("))
        assertTrue(dialog.contains("SecureFlagPolicy.SecureOn"))
        assertTrue(dialog.contains("playerSheetBackKeys("))
        assertTrue(dialog.contains("requestFocus()"))
        for (forbidden in listOf("selectEpisode(", "setWatched(", "setVideoWatched(", "nextEpisode(",
            "playBest(", "loadStreams(", "viewModel.play(", "repo.meta(", "rememberSaveable", ".thumbnail", ".overview")) {
            assertFalse(forbidden, (controls + dialog).contains(forbidden))
        }
    }

    @Test fun persistenceUsesTheVerifiedAccountEpochAndStreamingParentBinding() {
        assertTrue(source("ui/episodes/EpisodeOrderControl").contains("viewer.localScope"))
        assertTrue(source("advisories/AdvisoryViewer").contains("val localScope: String get() = slot"))
    }
}
