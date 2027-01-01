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
        assertTrue("preparationChoice(episodeId)" in gate)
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
        assertTrue("canRequest" in warm && "playbackOnline()" in warm.substringAfter("canRequest").substringBefore("})"))
        assertTrue("playbackOnline()" in warm.substringAfter("suspend fun warmNextEpisode(")
            .substringBefore("repo.openSourcePreparation("))
    }

    @Test fun theMountedTrackTakesPriorityOverTheFirstSavedLanguage() {
        val choice = vm.substringAfter("private fun automaticChoice(").substringBefore("private fun automaticChoiceForAdvance(")
        assertTrue("read the same mounted decoder", "mount.heardLanguage?.invoke(mount.playable)" in choice)
        assertTrue("manual choice and heard track before saved order", "playbackAudioPreference.language ?: heard" in choice)
        assertTrue("carry intent across a failed start", "mount.access.retryLanguage(access, target, mount.playable)" in choice)
        assertTrue("reuse only the remaining verified deliveries", "it.deliveries?.carry(it.source, source," in vm)
        val retry = vm.substringAfter("if (!exactRetry && deliveries != null)").substringBefore("return proof.eligible(")
        assertTrue("check the original and replacement rows", "permitsResume(request, publication, groups, proof.source)" in retry &&
            "permitsResume(request, publication, visible, row)" in retry)
        assertFalse("retiring the pool never retires an installed add-on", "isRevoked(request)" in retry)
        assertTrue("keep decoder changes fenced", "mount.heardLanguage?.invoke(mount.playable) != heard" in vm)
        assertTrue("carry the target to the new engine", "inherited(proof.language ?: wantedLanguage" in vm)
    }

    @Test fun onlyTheLiveSkipPlanCanReplaceTheNormalSuccessorAndTheBrowserKeepsItsOwnTarget() {
        val selection = vm.substringAfter("private inner class AutomaticChoice(").substringBefore("private fun automaticChoice(")
        assertTrue("a plan cannot alter a viewer pick", "if (picked != null) return proof.verifiedEpisodeGroup" in selection)
        assertTrue("retired plans cannot authorise", "episodeAdvance === advancePlan" in selection)
        assertTrue("same plan for the complete candidate", "plan = advancePlan" in selection)
        assertTrue("Kids keep only the admitted direct release or its held copies",
            "proof.stableDirectGroup && (!sameEpisode || deliveries != null)" in selection)
        assertTrue("recheck parental filters on the live source", "prefs.isKids && !StreamRanking.passesUserFilters(proof.source, prefs)" in selection)
        assertTrue("recheck each candidate", "StreamRanking.applyUserFilters(groups, prefs)" in selection)
        assertTrue("explicit parental profile still required", "active?.let" in selection)
        val cold = vm.substringAfter("fun freshCandidates(): List<StreamSource>").substringBefore("val ranked = budget.collectRanked(")
        assertFalse("a valid plan can reach the fresh response", "episodeAdvance != null" in cold)
    }

    @Test fun decoderEvidenceCanStageAnUnlabelledDirectFileWithoutBecomingAStandingPermission() {
        val player = base.resolve("player/PlayerScreen.kt").readText()
        assertTrue("presented decoder receipt", "episodeAudio?.let { it::heardLanguage }" in player)
        assertTrue("dispose the engine reference", "episodeAudio?.detach()" in player)
        assertTrue("retry can remember only this played file", "episodeAudio?.beforeEngineFallback()" in player)
        assertTrue("repair stays separate from Next", "episodeAudio?.let { it::repairLanguage }" in player)
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(path, "confirmPresentedSource(video, progressOwner, heardLanguage, hasShown, repairLanguage)" in base.resolve(path).readText())
        }
        val gate = vm.substringAfter("fun preparationChoice(").substringBefore("fun canPrepareNextEpisode(")
        for (guard in listOf("automaticChoiceForAdvance(", "confirmedEnglish", "episodeAdvance", "progressOwner", "isKids"))
            assertTrue(guard, guard in gate)
        val warm = vm.substringAfter("suspend fun warmNextEpisode(").substringBefore("private fun recordPreparedPick(")
        assertTrue("exact successor", "preparationChoice(target.id)" in warm)
        assertTrue("complete publication", "completeChoice = if (!selection.canCheckComplete) null" in warm)
        assertTrue("current audio required even with a label", "automaticChoiceForAdvance(episodeId, observedEnglish = confirmedEnglish)" in gate)
        val record = vm.substringAfter("private fun recordPreparedPick(").substringBefore("fun playNextEpisode(")
        assertTrue("never persist a decoder-based choice", record.indexOf("if (value.completePublication != null) return") in
            0 until record.indexOf("PreparedEpisodePickStore(app).record("))
        val advance = vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("val previousTarget =")
        assertTrue("Play next and countdown both require the exact successor", "advance && episodeAdvance == null" in advance)
        assertFalse("a deliberate Next can use the same live receipt", "automatic && advance" in advance)
        assertTrue("a live decoder can authorise only the immediate successor", "nextEpisode() == target" in advance)
        assertTrue("revalidate the decoder", "claimed.episode.completePublication == null || selection?.canCheckComplete == true" in advance)
        val claim = vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("install = {")
        assertTrue("handoff must recheck admission", "selection?.acceptsPrepared(prepared)" in claim)
        val media = vm.substringAfter("fun preloadNextVideo(").substringBefore("fun hasPreparedNextEpisode(")
        assertTrue("speculative reads need a live decoder", "receipt?.invoke(playing) != false" in media)
        assertTrue("native owner must match the decoder", "preparation.owner != selection.mount.owner" in warm)
    }

    @Test fun selectionValidityIncludesDeepSleep() {
        val slot = vm.substringAfter("private val preparedEpisodeSlot =").substringBefore("private fun finalTransportEnabled")
        assertTrue("selectionNowMs = { android.os.SystemClock.elapsedRealtime() }" in slot)
    }
}
