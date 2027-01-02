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

    @Test fun onlyProvenFinalCreditsOrAnEntireFileCanHandoffEarlyWithoutProgress() {
        val screen = source("player/PlayerScreen")
        val body = screen.substringAfter("fun BindProgressEffects()").substringBefore("// Periodic progress writeback")
        assertTrue(body.contains("remember(playbackSessionKey, engine)"))
        assertTrue(body.contains("skipTimeline.canHandoffLateCredits("))
        assertTrue(body.contains("episodeEndOptions(captionSettings.viewer).first.autoplay"))
        assertTrue(body.contains("!episodeEnd.holdsCredits && closing.canHandoff("))
        assertTrue(body.contains("engine.completedEpisodeInput(currentPlayable, s)"))
        assertTrue(body.contains("recoveryNext() != null"))
        assertTrue(body.contains("!waitingForMarkers && !skipTimeline.holdsAdvance(s.durationMs) && recoveryNext(s) != null"))
        assertTrue(body.contains("!requestedEnd && !progressTimeline.completedCreditsSkip("))
        assertTrue(screen.contains("viewerEndSeek.reached(requestedEnd, live, playbackIntent.snapshot())"))
        assertTrue(screen.contains("viewerEndSeek.issued(state, after, playbackIntent.snapshot())"))
        assertTrue(screen.contains("viewerEndSeek.issued(before, after, playbackIntent.snapshot())"))
        assertTrue(body.contains("if (!lateCredits && !requestedEnd) progressTimeline.finish(s.positionMs, s.durationMs)"))
        assertTrue(body.contains("episodeEnd?.capture(s, engine"))
        assertTrue(body.contains("currentOnEnded()"))
    }

    @Test fun aLateFailureRetriesBeforeOfferingAnExplicitChoiceWithoutFinishing() {
        val screen = source("player/PlayerScreen")
        val recovery = screen.substringAfter("fun recoveryNext(").substringBefore("var sourceFailureDispatched")
        assertTrue(recovery.contains("canOfferRecoveryNext("))
        assertTrue(recovery.contains("episodeEnd?.next()"))
        assertTrue(recovery.contains("!sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)"))
        assertTrue(recovery.contains("engineHolder.get() !== engine"))
        val ladder = screen.substringAfter("var sourceFailureDispatched").substringBefore("dispatch(admission.position.positionMs)")
        assertTrue(ladder.indexOf("episodeStopAction(") in 0 until ladder.indexOf("currentOnSourceFailed"))
        assertTrue(ladder.contains("failed(mountedSource.retryPosition(positionMs), renewable, nearEnd,"))
        assertTrue(ladder.contains("mountedSource.episodeResume?.pending == true)"))
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val host = source(path)
            assertTrue(path, host.contains("episodeRecoveryPending = retryingSource && recoveringNearEnd"))
            assertTrue(path, host.contains("recoveringNearEnd = nearEnd"))
            assertTrue(path, host.contains("else if (recoveringNearEnd)"))
        }
        val rejected = screen.substringAfter("engine.disarmNextEpisodePrefetch(\"junk\")").substringBefore("progressTimeline.finish(")
        assertTrue(rejected.contains("EpisodeStopAction.RETIRE"))
        assertTrue(rejected.contains("return@LaunchedEffect"))
        val action = screen.substringAfter("onRecoveryNext = ").substringBefore("onRetryEpisode = ")
        assertTrue(action.contains("sameEndDestination(recoveryNext())"))
        assertTrue(action.contains("playManualNext(next)"))
        val overlay = source("player/PlayerChrome").substringAfter("private fun PlayerErrorOverlay(")
        assertTrue(overlay.contains("R.string.player_episode_switching"))
        assertTrue(overlay.contains("CircularProgressIndicator("))
        assertTrue(overlay.contains("R.string.episode_end_play"))
        assertTrue(overlay.contains("onRecoveryNext(false)"))
        assertTrue(overlay.contains("onRecoveryNext(true)"))
        assertTrue(overlay.contains("val focusNext = isTvPlayer && !privateSession && panel == EpisodeRecoveryPanel.NEXT"))
        assertTrue(overlay.contains("if (focusNext) Modifier else initialFocus"))
        assertTrue(overlay.contains("if (focusNext) initialFocus else Modifier"))
        assertTrue(screen.contains("s.watchdogLimitMs(playbackSessionKey.playable, everAdvanced)"))
        assertTrue(action.contains("currentOnEpisodeSources(next.id)"))
        assertTrue(screen.contains("onFailedEpisodeSources = currentOnEpisodeSources"))
        val menu = source("player/PlayerChrome").substringAfter("failedEpisode?.let { failed ->")
            .substringBefore("if (episodeChoices.size > 1)")
        assertTrue(menu.contains("R.string.episode_end_choose_source"))
        assertTrue(menu.contains("onFailedEpisodeSources(failed.id)"))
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
