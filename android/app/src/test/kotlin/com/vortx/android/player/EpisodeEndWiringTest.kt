package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class EpisodeEndWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
    @Test fun eachShellUsesTheSamePromptAndItsExistingPickerAndLocalFileBoundary() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val shell = source(path)
            assertTrue(path, shell.contains("rememberEpisodeEnd("))
            assertTrue(path, shell.contains("onChooseSource ="))
            assertTrue(path, shell.contains("showEpisodeSources(episodeId)"))
            val local = shell.substringAfter("onDownloadedNaturalEnd = downloadedEnd@").substringBefore("liveChannels =")
            assertTrue(path, local.indexOf("choice.await()") in 0 until local.indexOf("refreshDownloadedPlaybackAdmission(appContext, next)"))
            assertTrue(path, local.contains("isDownloadedPlaybackAdmissionCurrent(admittedNext)"))
            assertFalse(path, local.contains("showEpisodeSources"))
        }
        val screen = source("player/PlayerScreen")
        assertTrue(screen.contains("BindEpisodeEnd("))
        assertTrue(screen.contains("offerEpisodeHandoff(outerPlaybackSessionId)"))
        assertTrue(source("ui/screens/PlaybackSettingsScreen").contains("EpisodeEndSettings("))
    }

    @Test fun watchCreditsAndChoosingASourceBothStopTheExistingSkipAndAReplayRetiresTheOffer() {
        val screen = source("player/PlayerScreen")
        assertTrue(screen.contains("episodeEnd?.holdsCredits"))
        assertTrue(screen.contains("episodeEnd?.presentingCredits"))
        assertTrue(screen.contains("withdrawEpisodeHandoff("))
        val card = source("player/EpisodeEndCard")
        assertTrue(card.contains("onKeepCredits()"))
        assertTrue(card.contains("Key.Escape"))
        assertTrue(card.contains("var paused by interaction::paused"))
        assertTrue(card.contains("var confirming by remember"))
        assertTrue(card.contains("Lifecycle.Event.ON_PAUSE"))
        assertTrue(source("player/CaptionLooks").contains("remove(episodeEndKey(key))"))
    }

    @Test fun localOffersCannotSpendTimeWhileThePlayerIsLockedOrInPictureInPicture() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val card = source(path).substringAfter("episode = next.downloadedEndEpisode()").substringBefore("onPlayNow =")
            assertTrue(path, card.contains("interactive = episodeEnd.interactive"))
        }
        val binder = source("player/EpisodeEnd").substringAfter("fun BindEpisodeEnd(")
        assertTrue(binder.indexOf("host.interactive = active") in 0 until binder.indexOf("val vm = host.vm ?: return"))
        val guard = source("player/PlayerScreen").substringAfter("BindEpisodeEnd(").substringBefore("val offerPostPlay")
        assertTrue(guard.contains("!controlsLocked && !pip.isInPip"))
    }

    @Test fun displayOnlyUsesTheRedactedModelAndDoesNotFetchAnything() {
        val ui = source("player/EpisodeEndCard")
        assertFalse(ui.contains("episode.title") || ui.contains("episode.thumbnail") || ui.contains("episode.overview"))
        assertTrue(ui.contains("CachePolicy.DISABLED"))
        assertTrue(ui.contains("SecureFlagPolicy.SecureOn"))
        assertTrue(ui.contains("Lifecycle.State.RESUMED"))
        assertTrue(ui.contains("Role.Button"))
        assertTrue(ui.contains("requestFocus()"))
        assertTrue(ui.contains("R.string.episode_end_autoplay_pending"))
        assertTrue(ui.contains("R.string.episode_end_watch_credits"))
        assertTrue(ui.contains("R.string.episode_end_choose_source"))
        assertFalse(ui.contains("delay(1_000)"))
    }
}
