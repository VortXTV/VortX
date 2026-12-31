package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Integration contracts complement the executable preload-policy and task-owner regressions. */
class TvBingePreloadContractTest {
    @Test
    fun `audio lifetime resets outer routes but preserves mounted handoffs retry and Ready consumption`() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val cold = vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("private fun preparedEpisodeResolution(")
        assertTrue(cold.contains("val prefs = playbackSourcePreferences()"))
        assertTrue(cold.contains("val groups = settled?.groups"))
        assertFalse(cold.contains("settled?.best"))
        assertTrue(cold.contains("audioRevision == playbackAudioPreference.revision"))
        assertTrue(vm.substringAfter("suspend fun warmNextEpisode(").substringBefore("fun playNextEpisode()")
            .contains("val prefs = playbackSourcePreferences()"))
        assertTrue(vm.substringAfter("private fun play(").substringBefore("suspend fun resolveSourceSwitch(")
            .contains("if (freshPlayback) resetPlaybackAudioIntent()"))
        assertTrue(vm.substringAfter("private fun playBest(").substringBefore("private suspend fun resolveBestViaFailover(")
            .contains("if (freshPlayback) resetPlaybackAudioIntent()"))
        assertTrue(vm.substringAfter("fun playTrailer() {").substringBefore("fun playBest(").contains("resetPlaybackAudioIntent()"))
        assertTrue(vm.substringAfter("fun abandonPlaybackRoute() {").substringBefore("private fun canPublishPlaybackResolve")
            .contains("resetPlaybackAudioIntent()"))
        assertTrue(vm.substringAfter("private fun rebuildForProfile(").substringBefore("private suspend fun loadMetaAndSources(")
            .contains("resetPlaybackAudioIntent(refreshRanking = false)"))
        assertFalse(vm.substringAfter("fun clearPlayback() {").substringBefore("fun clearMutationError()")
            .contains("resetPlaybackAudioIntent"))
        assertFalse(vm.substringAfter("suspend fun resolveSourceSwitch(").substringBefore("private fun preparedEpisodeResolution(")
            .contains("resetPlaybackAudioIntent"))
        assertTrue(vm.substringAfter("fun retrySameSource(").substringBefore("fun retryNextSource(")
            .contains("preserveAudioIntent = true"))
        assertTrue(vm.substringAfter("fun retryNextSource(").substringBefore("fun playerSourceOptions(")
            .contains("preserveAudioIntent = true"))
        val refresh = vm.substringAfter("private fun refreshPlaybackAudioRanking() {").substringBefore("fun hasPreparedNextEpisode(")
        assertTrue(refresh.contains("sourceModel.setContext(updated)"))
        assertFalse(refresh.contains("sourceRequestFence.begin"))
        assertFalse(refresh.contains("startSourceLoad"))
        assertFalse(refresh.contains("repo."))
    }

    @Test
    fun `TV wires preload natural end and binge boundary rather than exit defaults`() {
        val app = source("ui/tv/TvApp.kt")
        val player = app.substringAfter("PlayerScreen(").substringBefore("return@VortXTheme")
        for (hook in listOf("onWarmNext =", "onEnded =", "autoAdvanceCount =", "onBingePrompted =")) {
            assertTrue("Missing TV hook: $hook", player.contains(hook))
        }
        assertTrue(player.contains("preloadPolicy.evaluate("))
        assertTrue(player.contains("preloadTaskOwner.launch("))
        assertTrue(player.contains("vm.warmNextEpisode(next.id)"))
        assertTrue(player.contains("preloadPolicy.complete(attempt"))
        assertTrue(player.contains("historyIdentity.acceptedRevision"))
        assertTrue(player.contains("episodeHandoffRequest = PlayerEpisodeHandoffRequest("))
        assertTrue(player.contains("automatic = true"))
        assertTrue(player.contains("autoAdvanceStreak[0] = if (automatic) autoAdvanceStreak[0] + 1 else 0"))
        assertTrue(player.contains("!advancingEpisode"))
    }

    @Test
    fun `TV warm and advance ownership retire on back error and replacement`() {
        val app = source("ui/tv/TvApp.kt")
        assertTrue(app.contains("remember(historyIdentity, playerOwnerKey)"))
        assertTrue(app.contains("activeProfile?.id}:\$detailSourceEpoch"))
        assertTrue(app.contains("val launchedPlayerPrincipal = remember(playable) { currentPlayerPrincipal }"))
        assertTrue(app.contains("val launchedPlayerViewModel = remember(playable) { playerVm }"))
        assertTrue(app.contains("launchedPlayerViewModel !== playerVm && (advancingEpisode || retryingSource)"))
        assertTrue(app.contains("DisposableEffect(historyIdentity, playerOwnerKey)"))
        val dispose = app.substringAfter("DisposableEffect(historyIdentity, playerOwnerKey)")
            .substringAfter("onDispose {").substringBefore("}")
        assertTrue(dispose.contains("cancelPreload()"))
        assertTrue(dispose.contains("launchedPlayerViewModel?.stopNextVideo()"))
        val exit = app.substringAfter("fun exitPlayer() {").substringBefore("LaunchedEffect(")
        assertTrue(exit.contains("cancelPreload()"))
        assertTrue(exit.contains("advancingEpisode = false"))
        assertTrue(exit.contains("retryingSource = false"))
        assertTrue(exit.contains("returnToBrowse()"))
        assertTrue(app.contains("playerVm?.abandonPlaybackRoute()"))
        assertTrue(app.contains("takeIf { it === launchedPlayerViewModel && !retryingSource }"))
        assertTrue(app.contains("if (!ownsReplacement() || advancingEpisode || retryingSource || manualSourcePick) return@onWarmNext"))
        assertTrue(app.contains("BackHandler(onBack = ::exitPlayer)"))
        assertTrue(app.contains("onBack = ::exitPlayer"))
        assertTrue(app.contains("onError = ::exitPlayer"))
        assertFalse(app.contains("LaunchedEffect(advancingEpisode, retryPlayback)"))
        val advance = app.substringAfter("onSwitchEpisode =").substringBefore("episodeHandoffRequest =")
        assertTrue(advance.contains("launchedPlayerPrincipal == currentPlayerPrincipal"))
        assertTrue(advance.contains("vm.resolveEpisodeSwitch(episodeId, playAdmission, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested)"))
        assertFalse(advance.contains("exitPlayer()"))
    }

    @Test
    fun `TV keeps a pending preload through natural end until the acknowledged switch can claim it`() {
        val app = source("ui/tv/TvApp.kt")
        val ended = app.substringAfter("onEnded = {").substringBefore("onSourceFailed =")
        assertTrue(ended.contains("val next = episodeEnd.next()"))
        assertTrue(ended.contains("if (next != null) upNext = next"))
        assertFalse(ended.contains("PlayerEpisodeHandoffRequest(") || ended.contains("cancelPreload()"))
        val accepted = app.substringAfter("upNext?.let { next ->").substringBefore("if (manualSourcePick &&")
        assertTrue(accepted.contains("episodeEnd.accepts(next)"))
        assertTrue(accepted.contains("++episodeHandoffSequence, next, automatic"))
        assertTrue(accepted.contains("onAutoAdvance = { requestNext(automatic = true) }"))
        assertTrue(accepted.contains("onPlayNow = { requestNext(automatic = false) }"))
        assertTrue(accepted.contains("episodeHandoffRequest = PlayerEpisodeHandoffRequest("))
        assertFalse(accepted.contains("cancelPreload()") || accepted.contains("preloadTaskOwner.cancel()"))
        assertTrue(ended.contains("exitPlayer()"))
    }

    @Test
    fun `phone and TV settle only the exact admitted advance within its existing source budget`() {
        for (path in listOf("ui/tv/TvApp.kt", "ui/VortXApp.kt")) {
            val app = source(path)
            val advance = app.substringAfter("onSwitchEpisode =").substringBefore("episodeHandoffRequest =")
            assertTrue(advance.contains("preloadTaskOwner.handoff("))
            assertTrue(advance.contains("requestCurrent() && ownsReplacement()"))
            assertTrue(advance.contains("historyIdentity === identity"))
            assertFalse(advance.contains("preloadTaskOwner.cancel()") || advance.contains("cancelPreload()"))
        }
        val vm = source("ui/viewmodel/DetailViewModel.kt").substringAfter("suspend fun resolveEpisodeSwitch(")
            .substringBefore("private fun preparedEpisodeResolution(")
        assertTrue(vm.contains("selection != null && nextEpisode()?.id == episodeId && !hasPreparedNextEpisode(episodeId)"))
        assertTrue(vm.contains("preparedEpisodeSlot.accepts(pending)"))
        val budget = vm.indexOf("val budget = episodeBudget()")
        val settle = vm.indexOf("settleWarm(budget.sourceRemainingMs()")
        val claim = vm.indexOf("preparedEpisodeSlot.claim(target.id)")
        assertTrue(budget >= 0 && budget < settle && settle < claim && claim < vm.indexOf("startSourceLoad(target.id"))
    }

    @Test
    fun `both hosts cancel source warm scheduling before and after manual resolve`() {
        for (path in listOf("ui/tv/TvApp.kt", "ui/VortXApp.kt")) {
            val app = source(path)
            val manual = app.substringAfter("onSwitchSource =").substringBefore("onSwitchEpisode =")
            assertTrue(manual.contains("finally"))
            assertTrue(manual.contains("vm.resolveSourceSwitch(source, playAdmission, automatic)"))
            assertTrue(manual.contains("cancelPreload()") || manual.contains("preloadTaskOwner.cancel()"))
        }
    }

    @Test
    fun `only accepted manual source clears published next episode warm choice`() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val resolver = vm.substringAfter("suspend fun resolveSourceSwitch(")
            .substringBefore("suspend fun resolveEpisodeSwitch(")
        assertFalse(resolver.substringBefore("commitAccepted =").contains("invalidateWarmNextSource()"))
        val commit = resolver.substringAfter("commitAccepted = {")
        assertTrue(commit.contains("invalidateWarmNextSource()"))
        assertTrue(commit.indexOf("invalidateWarmNextSource()") < commit.indexOf("lastPlayedSource = source"))
        assertFalse(commit.contains("sourceSticky.record("))
        assertTrue(commit.substringAfter("commitPublished = {").contains("stageSourcePresentation(source, resolution.playable"))
        val accepted = vm.substringAfter("fun confirmPresentedSource(").substringBefore("fun recordBingeDimensions(")
        assertTrue(accepted.contains("if (presentation.explicit)"))
        assertTrue(accepted.contains("sourceSticky.record(it, source.addon, source.bingeGroup, StreamRanking.knownResolution(source))"))
    }

    @Test
    fun `route abandonment clears queued auto intent without weakening source target replacement`() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val abandoned = vm.substringAfter("fun abandonPlaybackRoute() {").substringBefore("private fun canPublishPlaybackResolve")
        assertTrue(abandoned.contains("pendingAutoPick = false"))
        assertTrue(abandoned.contains("pendingAdvanceHint = null"))
        assertTrue(abandoned.contains("abandonPlaybackResolve()"))
        assertTrue(abandoned.contains("_playback.value = Playback.Idle"))
        val internal = vm.substringAfter("private fun cancelPlaybackResolveForSourceTargetInvalidation() {")
            .substringBefore("fun abandonPlaybackResolve()")
        assertFalse(internal.contains("abandonPlaybackRoute()"))
        assertTrue(vm.contains("autoPickIntent.consume(update.selectionReady)"))
        assertTrue(vm.contains("if (!autoPickIntent.accepts(autoPickLease)) return@collect"))
    }

    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Missing $relative")
    }
}
