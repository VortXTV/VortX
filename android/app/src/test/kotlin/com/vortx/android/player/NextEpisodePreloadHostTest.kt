package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NextEpisodePreloadHostTest {
    private val base = File("src/main/kotlin/com/vortx/android")
    private val vm = base.resolve("ui/viewmodel/DetailViewModel.kt").readText()
    private val hosts = listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")

    @Test fun bothHostsWaitForTheAcceptedReleaseAndWakeTheSamePlayerWhenSelectionFinishes() {
        for (name in hosts) {
            val host = base.resolve(name).readText()
            val tick = host.substringAfter("onWarmNext = onWarmNext@").substringBefore("onBack =")
            assertTrue(name, "vm.canPrepareNextEpisode(playingVideo, next.id)" in tick)
            assertTrue(name, "preloadPolicy.warmFailed(target, now)" in tick)
            val ready = tick.substringAfter("onComplete =").substringBefore("timeoutMs =")
            assertTrue(name, ready.indexOf("NextEpisodePreloadPolicy.Completion.READY") in
                0 until ready.indexOf("episodeEnd.preload?.wake()"))
            val picture = host.substringAfter("onBingeDimensions =").substringBefore("onWarmNext =")
            assertTrue(name, picture.indexOf("recordBingeDimensions(") in
                0 until picture.indexOf("episodeEnd.preload?.wake()"))
        }
        val gate = vm.substringAfter("fun canPrepareNextEpisode(").substringBefore("fun preloadNextVideo(")
        assertTrue("partyAcceptedSource(playing)" in gate)
        assertTrue("automaticChoiceForAdvance(episodeId)" in gate)
    }

    @Test fun readinessSignalsPassTheSameLiveOwnershipChecksWithoutWritingHistory() {
        val screen = base.resolve("player/PlayerScreen.kt").readText()
        val loop = screen.substringAfter("// Periodic progress writeback").substringBefore("// Save-on-exit")
        val signal = loop.indexOf("preload.awaitReport(")
        val recheck = loop.indexOf("val s = engine.state.value")
        val admit = loop.indexOf("currentOnWarmNext(")
        assertTrue(signal in 0 until recheck && recheck < admit)
        for (guard in listOf("if (report) progressTimeline.local(", "!s.isPaused", "s.hasPlaybackReceipt()",
            "!castOwned", "!isLocalSession", "!playerExitRequested", "!sourceSwitchState.isSwitching",
            "!partyFollower()", "!stillWatchingPrompt", "network?.value?.online == true")) {
            assertTrue(guard, guard in loop.substring(recheck, admit))
        }
    }

    @Test fun saveDataDoesNotDisarmTheNextEpisodeOrBlockItsSelectedRelease() {
        for (name in hosts) {
            val owner = base.resolve(name).readText().substringAfter("LaunchedEffect(preloadTaskOwner, app)")
                .substringBefore("DisposableEffect(")
            assertTrue(name, "if (!use.online)" in owner && "pauseSpeculation(preloadPolicy)" in owner)
            assertFalse(name, ".saving" in owner)
        }
        val player = base.resolve("player/PlayerScreen.kt").readText()
            .substringAfter("// Periodic progress writeback").substringBefore("// Save-on-exit")
        assertTrue("network.map { it.online }" in player)
        assertFalse(".saving" in player)
        val warm = vm.substringAfter("fun canPrepareNextEpisode(").substringBefore("recordPreparedPick(target, ticket")
        assertFalse("a validated connection can be metered", ".metered" in warm)
        assertTrue("canRequest" in warm && "nextEpisodeOnline()" in warm.substringAfter("canRequest").substringBefore("})"))
        assertTrue("nextEpisodeOnline()" in warm.substringAfter("suspend fun warmNextEpisode(")
            .substringBefore("repo.openSourcePreparation("))
    }

    @Test fun selectionValidityIncludesDeepSleep() {
        val slot = vm.substringAfter("private val preparedEpisodeSlot =").substringBefore("private fun finalTransportEnabled")
        assertTrue("selectionNowMs = { android.os.SystemClock.elapsedRealtime() }" in slot)
    }
}
