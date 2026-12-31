package com.vortx.android.ui.viewmodel

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class ProviderPlayCallerContractTest {
    private fun source(path: String): String =
        File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun onlyTheChosenRowGetsPlayAuthorityAndTheSavedProviderFallbackIsNarrower() {
        val vm = source("ui/viewmodel/DetailViewModel")
        val row = vm.substringAfter("private fun play(\n").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(row.contains("selectedProviderPlay(source.takeIf { manualPick && repo is NativeCatalogRepository && !isLivePlayback() }) {"))
        assertTrue(row.contains("providerPlayAdmission(manualPick, actionOwner) { canPublishPlaybackResolve(resolveLease) }"))
        assertTrue(row.contains("resolvePlaybackChoice(playAdmission.takeIf { candidate === source })"))
        assertTrue(row.contains("if (candidate === source) resolveForOwner(source, episode, actionOwner, explicitPick = manualPick,"))
        assertTrue(row.contains("serverStartMs = requestedServerStart(manualPick, false, startPositionOverrideMs)"))
        val hero = vm.substringAfter("private fun playBest(").substringBefore("private suspend fun resolveBestViaFailover(")
        assertTrue(hero.contains("selectedProviderPlay(best.takeIf { (userPlay || delayedPlay != null) && repo is NativeCatalogRepository && !isLivePlayback() }) {"))
        assertTrue(hero.contains("userPlay: Boolean = false"))
        assertTrue(hero.contains("providerPlayAdmission(userPlay || delayedPlay != null, actionOwner)"))
        assertTrue(hero.contains("canPublishPlaybackResolve(resolveLease) && (userPlay || delayedPlay?.invoke() == true)"))
        assertTrue(hero.contains("resolvePlaybackChoice(playAdmission)"))
        assertTrue(hero.contains("val requestedStart = if (best.isMediaServer) requestedServerStart(userPlay, fromStart, startPositionOverrideMs)"))
        assertTrue(hero.contains("serverStartMs = requestedStart"))
        assertTrue(hero.contains("playable.startPositionMs, resumeMs, requestedStart, fromStart"))
        assertFalse(hero.contains("playable.startPositionMs, resumeMs, startPositionOverrideMs, fromStart"))
        assertTrue(row.contains("!chosen.isMediaServer || manualPick || selection?.exactRetry == true"))
        assertFalse(hero.contains("explicitPick = true"))
        val retries = vm.substringAfter("fun retrySameSource(").substringBefore("fun playerSourceOptions(")
        assertTrue(retries.contains("playAutomatically(source,"))
        assertTrue(retries.contains("playAutomatically(next,"))
        assertFalse(retries.contains("resolvePlaybackChoice("))
        val admission = vm.substringAfter("private fun providerPlayAdmission(").substringBefore("private suspend fun resolveForOwner(")
        assertTrue(admission.contains("isActionOwnerCurrent(owner)"))
        assertTrue(admission.contains("debridKeys.currentCredentialRevision() == revision"))
    }

    @Test fun coldUpNextReadsOnlyTheSelectedTransferUnderTheCapturedPlan() {
        val vm = source("ui/viewmodel/DetailViewModel")
        val start = vm.substringAfter("suspend fun playContinueWatching(").substringBefore("fun recordLastStreamProgress(")
        val ordered = start.indexOf(".orderedForUpNext(prior,")
        val attempts = start.indexOf("continueWatchingAttempts(candidates, upNext != null, pinned || orderPrefs.useAddonOrder)")
        val route = start.indexOf("heldUpNext = if (upNext != null && target.episode != null) source.heldUpNextPlan(::torrentRoutePlanForHash)")
        assertTrue(ordered >= 0 && attempts > ordered && route > attempts)
        assertTrue(start.contains("val saved = if (upNext != null) null else"))
        val play = vm.substringAfter("private fun play(\n").substringBefore("val nextPlayback = result.fold(")
        assertTrue(play.contains("heldUpNext?.isCurrent() != false && preparedAdmission?.invoke() != false"))
        assertTrue(start.indexOf("playbackResolveFence.holdContinueRows(request,") in 0 until attempts)
        val cache = vm.substringAfter("private fun runCacheCheck(")
        val evidence = cache.indexOf("debridCacheEvidence = DebridCacheEvidence(")
        val hold = cache.indexOf("playbackResolveFence.awaitContinueHandoff(request, _playback)")
        val current = cache.indexOf("hashes.current()", hold)
        val publish = cache.indexOf("sourceModel.setRawGroups(")
        assertTrue(evidence >= 0 && hold > evidence && current > hold && publish > current)
        assertTrue(play.contains("candidate === source && continueWatching != null && source.isTorrent"))
        assertTrue(play.contains("resolveHeldFile(source, episode, actionOwner, rememberedService, upNextPlan = heldUpNext,"))
        assertTrue(play.contains("canDispatch = { playbackResolveFence.ownsAttempt(resolveLease) }"))
        val held = vm.substringAfter("private suspend fun resolveHeldFile(").substringBefore("private suspend fun resolveForOwner(")
        assertTrue(held.contains("val plan = upNextPlan ?: torrentRoutePlan() ?: return refused()"))
        assertTrue(held.contains("val service = saved ?: plan.service(hash, source) ?: return refused()"))
        assertTrue(held.contains("ExistingTorrentRequest(source, route).resolve"))
        assertTrue(held.contains("!file.identifies(source, expected, request.profileId, video.url)"))
    }

    @Test fun aDeliberateNextStillChecksTheWatchedReleaseBeforeWarmOrColdResolution() {
        val screen = source("player/PlayerScreen")
        val model = source("ui/viewmodel/DetailViewModel")
        val resolver = model.substringAfter("suspend fun resolveEpisodeSwitch(")
            .substringBefore("private fun preparedEpisodeResolution(")
        val check = resolver.indexOf("if (automatic || advance) automaticChoiceForAdvance(target.id, observedEnglish = observedEnglish)")
        assertTrue("Playback intent must not be the only reason to enforce quality", check >= 0)
        assertTrue(resolver.indexOf("preparedEpisodeSlot.claim(target.id)") > check)
        assertTrue(resolver.indexOf("selection?.eligible(groups)") > check)
        assertTrue(resolver.contains("providerPlayAdmission(!automatic && switchIsCurrent != null, actionOwner)"))
        assertTrue(screen.contains("providerGesture = request.providerGesture, advance = true"))
        val denied = screen.substringBefore("currentOnEpisodeSources(pending.episode.id)").substringAfterLast("acknowledgePublished()")
        assertTrue("a failed Play now or keyboard Next must offer sources", denied.contains("pending.deniedAdvance(previous, accepted)"))
        assertTrue(denied.contains("!playerExitRequested") && denied.contains("sourceSwitchCoordinator.isCurrent(pending.authority)"))
        assertTrue(screen.contains("requestEpisodeSwitch(episode, advance = shortcut == PlayerKeyboardShortcut.NEXT_EPISODE)"))
        for (body in listOf(resolver, model.substringAfter("private fun preparedEpisodeResolution("))) {
            assertTrue(body.contains("bingeMeasuredHeight = selection?.proof?.measuredHeight"))
            assertTrue(body.contains("bingeQualityFloor = selection?.qualityFloor(preference?.resolution)"))
            assertTrue(body.contains("inheritedAudioIntent = selection?.inheritedAudioIntent"))
        }
    }

    @Test fun bothPlayerSwitchesCarryManualIntentAndRejectExpiredAuthorityBeforeDispatch() {
        val player = source("player/PlayerScreen")
        assertTrue(player.contains("resolver?.invoke(source, playAdmission, pending.automatic)"))
        assertTrue(player.contains("resolver?.invoke(episode.id, playAdmission, pending.automaticResolution, pending.advance, confirmedEnglish, pending::resumeRequested)"))
        assertTrue(player.contains("pending.advance && !pending.retry"))
        assertFalse(player.contains("pending.automatic && pending.advance && !pending.retry"))
        assertTrue(player.contains("episodeAudio?.acceptsCurrent(mounted)"))
        assertTrue(player.contains("episodeAudio?.attach {"))
        assertTrue(player.contains("onDispose { episodeAudio?.detach() }"))
        assertTrue(player.contains("episodeAudio?.observe(state)"))
        assertTrue(player.contains("if (pending.automatic) null else"))
        assertTrue(player.contains("if (pending.automaticResolution || pending.providerGesture == null) null else"))
        assertTrue(player.contains("beginPressedEpisodeRetry(sourceSwitchState, failed, authority)"))
        val state = source("player/PlayerSourceSwitching")
        assertTrue(state.contains("providerGesture.takeUnless { automatic || retry }"))
        assertTrue(state.contains("retry.pendingEpisodeSwitch?.takeIf { it.manualPick }"))
        assertTrue(state.contains("pending.copy(providerGesture = capture())"))
        assertTrue(state.contains("state.failedEpisode == episode && state.failedEpisodeWasPick"))
        assertTrue(state.contains("automaticResolution get() = automatic || retry && !retryingPick"))
        assertTrue(player.contains("sourceSwitchCoordinator.beginEpisodeRequest(sourceSwitchState, failed)"))
        val chrome = source("player/PlayerChrome")
        assertTrue(chrome.contains("remember(visit, failedEpisode, sourceSwitching)"))
        assertTrue(chrome.contains("enabled = !sourceSwitching, dismissOnPick = false, onPick = onRetryEpisode"))
        assertTrue(player.contains("providerGesture = request.providerGesture"))
        assertTrue(player.split("pending.providerGesture?.invoke() == true").size >= 3)
        assertTrue(player.split("sourceSwitchCoordinator.isCurrent(pending.authority)").size >= 3)
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val app = source(shell)
            assertTrue(app.contains("vm.resolveSourceSwitch(source, playAdmission, automatic)"))
            assertTrue(app.contains("vm.resolveEpisodeSwitch(episodeId, playAdmission, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested)"))
        }
        val vm = source("ui/viewmodel/DetailViewModel")
        val switches = vm.substringAfter("suspend fun resolveSourceSwitch(").substringBefore("private fun preparedEpisodeResolution(")
        val episode = switches.substringAfter("suspend fun resolveEpisodeSwitch(")
        assertTrue(episode.contains("ManualEpisodeTarget(target) { requestCurrent() && switchIsCurrent?.invoke() != false }"))
        assertTrue(episode.contains("else if (switchIsCurrent == null) {"))
        assertTrue(episode.contains("val watched = presented?.presentedSource()"))
        assertTrue(episode.contains("WatchedRelease.permitsPickedMember(row, detail, target, watched, from)"))
        assertTrue(episode.contains("permitsMember(claimed.episode.source)"))
        assertTrue(episode.contains("member = ::permitsMember, watchedPeer = acceptedMount?.playable?.isTorrent == true"))
        assertTrue(episode.contains("peerGrant = open::peerGrant, accountCurrent = playAdmission, plan = ::torrentRoutePlan"))
        assertTrue(episode.contains("fun permitsPick(row: StreamSource) = selection != null || pick.route(row) != null"))
        assertTrue(episode.contains("if (selection == null && candidate.isTorrent)"))
        val pick = episode.substringAfter("return pick.resolveHash(candidate) {").substringBefore("if (recovered != null")
        assertTrue(pick.contains("Route.CLOUD -> resolveHeldFile(candidate, target, actionOwner, canDispatch = ::canDispatch)"))
        assertTrue(pick.contains("Route.PEER -> resolveForOwner(candidate, target, actionOwner)"))
        assertTrue(episode.contains("fun canDispatch() = audioRevision == playbackAudioPreference.revision"))
        assertTrue(episode.contains("requestCurrent() && switchIsCurrent?.invoke() != false"))
        assertTrue(episode.contains("selection == null && !pick.accepts(source, resolved)"))
        assertTrue(episode.contains(").filter(::permitsPick)"))
        assertFalse(episode.contains("switchIsCurrent != null && acceptedMount"))
        assertTrue(episode.contains("providerPlayAdmission(!automatic && switchIsCurrent != null, actionOwner)"))
        assertTrue(switches.contains("resolvePlaybackChoice(playAdmission.takeIf { candidate === ranked.first() })"))
        assertTrue(switches.split("sourceRequestFence.accepts(request, sourceSticky.currentProfileId())").size >= 3)
        assertTrue(switches.split("switchIsCurrent?.invoke() == true").size >= 3)
    }

    @Test fun queueAutoplayCannotInheritTheExplicitQueueCommand() {
        val phone = source("ui/VortXApp")
        val tv = source("ui/tv/TvApp")
        assertTrue(phone.contains("queueTokenForDetail != null && !pendingQueueAutomatic"))
        assertTrue(tv.contains("queuePlayRequest != null && !queuePlayAutomatic"))
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val screen = source(path)
            assertTrue(screen.contains("autoWatchUserPlay: (() -> Boolean)? = null"))
            assertTrue(screen.contains("viewModel.playBestWhen(autoWatchAdmission, autoWatchUserPlay)"))
        }
    }
}
