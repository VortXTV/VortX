package com.vortx.android.ui

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Both shells drive the prepared next episode the same way: the policy hears which warm the value may get again,
 * a re-warm only re-warms, and the prefetch arm waits for the link to settle. Continue Watching's Up next starts
 * the prepared source after the same profile, PIN and Continue Watching checks the direct resume uses, and the
 * remembered picks are forgotten at sign-out.
 */
class PreparedUpNextWiringContractTest {
    private val phone = File("src/main/kotlin/com/vortx/android/ui/VortXApp.kt").readText()
    private val tv = File("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt").readText()
    private val model = File("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt").readText()

    private val launch = File("src/main/kotlin/com/vortx/android/ui/ContinueWatchingLaunch.kt").readText()
    private val start = model.substringAfter("suspend fun playContinueWatching(").substringBefore("\n    }\n")

    private fun tick(shell: String) = shell.substringAfter("onWarmNext = onWarmNext@{").substringBefore("onBack =")

    @Test fun `each shell tells the policy what the value may get again and re-warms without resolving`() {
        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            val tick = tick(shell)
            assertTrue(name, tick.contains("val retained = vm.preparedNextRetained(next.id)"))
            assertTrue(name, tick.contains("retained = retained,"))
            assertTrue(name, tick.contains("preloadPolicy.isTransportSettled(target, retained)"))
            assertTrue(name, tick.contains("NextEpisodePreloadPolicy.AttemptKind.REWARM"))
            assertTrue(name, tick.contains("vm.rewarmPreparedNextEpisode(next.id)"))
            assertTrue(name, tick.contains("vm.warmNextEpisode(next.id)"))
        }
        val rewarm = model.substringAfter("suspend fun rewarmPreparedNextEpisode(").substringBefore("\n    }\n")
        assertTrue(rewarm.contains("preparedEpisodeSlot.rewarm(episodeId)"))
        assertFalse("a re-warm never opens a new preparation", rewarm.contains("openSourcePreparation"))
    }

    @Test fun `a successful preparation is remembered for Continue Watching's Up next`() {
        val warm = model.substringAfter("suspend fun warmNextEpisode(").substringBefore("fun playNextEpisode()")
        assertTrue(warm.contains("prefs.isKids != capture.access.kids"))
        assertTrue(warm.contains("recordPreparedPick(target, ticket, prefs.isKids)"))
        val record = model.substringAfter("private fun recordPreparedPick(").substringBefore("\n    }\n")
        assertTrue(record.contains("preparedEpisodeSlot.peek(target.id)"))
        assertTrue(record.contains("preparedEpisodeSlot.accepts(ticket)"))
        assertTrue(record.contains("preparedForKids = rankedForKids"))
        assertFalse(record.contains("activeIsKids"))
        assertTrue(record.contains("PreparedEpisodePickStore(app).record("))
    }

    @Test fun `both shells bind the original local card and revalidate it before handing off`() {
        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            assertTrue(name, shell.contains("ContinueWatchingRequest.capture("))
            val effect = shell.substringAfter("ContinueWatchingLaunch(resume, detailVm,").substringBefore("return@keyedContent")
            assertTrue(name, effect.contains("profileStore?.needsPicker == false"))
            assertTrue(name, effect.contains("!fileRecoveryPausedNow()"))
            assertTrue(name, effect.contains("playing == null"))
            assertTrue(name, effect.contains("=== resume"))
            assertTrue(name, effect.contains("detailGeneration =="))
        }
        assertTrue(launch.contains("PreparedUpNextStart.pickFor(context, item)"))
        assertTrue(launch.contains("item.continueWatchingAdmission?.canStart() == true"))
        assertTrue(launch.contains("remember(viewModel, request) { request.forLookup() }"))
        assertTrue(launch.contains("lookup.isCurrent() && lookup.selectionCurrent()"))
        assertTrue(launch.contains("viewModel.playContinueWatching(lookup.item, lookup.upNext, ::admitted)"))
        assertTrue(launch.contains("!admitted() || !ready.isAdmitted()"))
        assertTrue(launch.contains("viewModel.abandonPlaybackRoute()"))
        assertTrue(launch.contains("BackHandler(onBack = cancel)"))
        assertTrue(launch.contains("Lifecycle.Event.ON_PAUSE"))
        assertTrue(launch.contains("viewModel.metaUnavailable"))
        assertTrue(launch.contains("viewModel.movieFiles.shown"))
    }

    @Test fun `the original Up next choice guards the row wait and the final resolver publication`() {
        assertTrue(start.contains("pick.access ?: return false"))
        assertTrue(start.contains("continueWatchingAdmittedResult(continueWatchingAdmission)"))
        assertTrue(start.contains("awaitRememberedPublication("))
        assertTrue(start.contains("playbackResolveFence.attemptGeneration != generation"))
        assertTrue(start.contains("PreparedEpisodePickPolicy.sourceToStart("))
        assertTrue(start.contains("preparedAdmission = { accepts(source) && source.currentContinueLink() }"))
        assertTrue(start.contains("source !== preparedRow || preparedCurrent(prepared)"))
        val resolve = model.substringAfter("val resolveLease = playbackResolveFence.begin(request) {")
            .substringBefore("val nextPlayback = result.fold(")
        assertTrue(resolve.contains("preparedAdmission?.invoke() != false"))
        assertTrue(resolve.contains("val instantOnly = repair != null || continueWatching != null ||"))
        assertTrue(resolve.substringAfter("withBingeTransport(instantOnly)").contains("!canPublishPlaybackResolve(resolveLease)"))
    }

    @Test fun `ordinary installed add-ons can resume even when the optional source pool is disabled`() {
        assertFalse("The pool permission only owns pool rows", "sourcePublicationBridge.isRevoked(" in start)
        assertTrue("sourcePublicationBridge.visibleGroups(" in start)
        assertTrue("sourcePublicationBridge.currentGroups(" in start)
        assertTrue("earlyPublication = sourceModel.state" in start)
        assertTrue("readyForAdvance(" in start)
        assertTrue("currentRememberedSource(" in start)
        val retry = model.substringAfter("fun retryDirectSource(").substringBefore("fun retrySameSource(")
        assertFalse("sourcePublicationBridge.isRevoked(" in retry)
        assertTrue("sourcePublicationBridge.visibleGroups(" in retry)
    }

    @Test fun `a fresh explicit press uses an admitted current source without authorizing a provider write`() {
        val target = start.indexOf("continueWatchingStart(item, detail, request.targetId)")
        val choice = start.indexOf("continueWatchingSources(remembered, best, ranked, floor, target.episode, debridHash,")
        assertTrue(start.contains("requireRemembered = saved != null"))
        assertTrue(start.contains("missingDirectRelease(saved, profile, raw)"))
        assertTrue(start.contains("refreshed != null && saved != refreshed"))
        assertTrue(start.contains("refreshed = saved"))
        assertTrue(start.contains("!BadSourceAutoRetrySetting.isEnabled(app)"))
        val resolve = start.indexOf("play(source, manualPick = false")
        assertTrue(target >= 0 && choice > target && resolve > choice)
        assertFalse(start.contains("providerPlayAdmission("))
        assertFalse(start.contains("randomPlay ="))
        assertTrue(start.contains("continueWatching = target"))
        assertTrue(start.contains("preparedRow != null && !prepared.torrent"))
        assertTrue(start.contains("saved?.takeIf { it.debridService != null }?.infoHash"))
        assertTrue(start.contains("startPositionOverrideMs = target.offsetMs,"))
        assertTrue(start.contains("continueAudio = continueWatchingAudioIntent(saved != null && source === remembered,"))
        // A team-only hint can rank sources. Only an identified edition can carry
        // the watched quality floor or audio fallback into a different episode.
        assertTrue(start.contains(".orderedForUpNext(prior,"))
        assertTrue(start.contains("val priorEdition = prior?.takeIf { it.editionKey != null }"))
        assertTrue(start.contains("priorEdition?.source?.let(StreamRanking::knownResolution)"))
        assertTrue(start.contains("val hint = priorEdition?.withUpNextFormat("))
        assertTrue(start.contains("matchesWatchedTeam(source), (saved ?: priorEdition)?.dialogue"))
        assertTrue(model.contains("continueAudio?.takeIf { chosen === source && playable.audioUrl == null"))
        assertTrue(model.contains("!playbackSourcePreferences().preferredAudioOnly"))
    }

    @Test fun `both hosts renew one failed mount from new admitted rows before the existing retry ladder`() {
        for (host in listOf(phone, tv)) {
            val failure = host.substringAfter("onSourceFailed = if (").substringBefore("onProgress = ")
            val refresh = failure.indexOf(".retryDirectSource(failed, positionMs)")
            assertTrue(refresh >= 0 && refresh < failure.indexOf(".retrySameSource(positionMs)"))
        }
        val retry = model.substringAfter("fun retryDirectSource(").substringBefore("fun retrySameSource(")
        assertTrue(retry.contains("sourcePresentation?.failedRow(video)"))
        assertTrue(retry.contains("sameSourceReresolved = true"))
        assertTrue(retry.contains("startSourceLoad(request.targetId, forceRefresh = true)"))
        assertTrue(retry.contains("awaitRememberedPublication("))
        assertTrue(retry.contains("renewedDirectSource("))
        // A new address for the same file is not a choice between different releases.
        assertFalse(retry.contains("!in listOf(0, 1)"))
        assertTrue(retry.contains("directRetry = video.copy(inheritedAudioIntent = if (films.isEmpty() || movieVoice == null) audio else"))
        assertTrue(retry.contains("PlaybackAudioIntent(movieVoice, PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)"))
        assertTrue(retry.contains("bingeMeasuredHeight = mount.height.takeIf { it > 0 }"))
        assertTrue(retry.contains("manualPick = false"))
        assertTrue(retry.contains("startPositionOverrideMs = resumePositionMs"))
        assertFalse(retry.contains("providerPlayAdmission("))
        assertTrue(retry.contains("BadSourceAutoRetrySetting.isEnabled(app)"))
        val unwind = model.substringAfter("val nextPlayback = result.fold(").substringBefore("if (!publishPlaybackResolve(")
        assertTrue(unwind.contains("directRetry != null && nextPlayback !is Playback.Ready"))
        assertTrue(unwind.contains("retireRejectedPlaybackResolve(resolveLease)"))
        // The new delivery may itself reach the decoder and fail. Neither the Home path
        // nor the player path should then hand that mount back to the retry ladder.
        val start = model.substringAfter("suspend fun playContinueWatching(").substringBefore("fun recordLastStreamProgress(")
        assertTrue(start.contains("if (refreshed != null) markRenewedDelivery(result.playable)"))
        assertTrue(model.contains("if (directRetry != null) markRenewedDelivery(nextPlayback.playable)"))
        val renewed = model.substringAfter("fun markRenewedDelivery(").substringBefore("\n    }")
        assertTrue(renewed.contains("sameSourceReresolved = true"))
        assertTrue(renewed.contains("renewedDeliveryMount = playable.mountIdentity"))
        val next = model.substringAfter("fun retryNextSource(").substringBefore("val targetId =")
        assertTrue(next.contains("renewedDeliveryMount != null && renewedDeliveryMount === acceptedMount?.playable?.mountIdentity"))
    }

    @Test fun `manual episode source choice still shows and focuses the source picker`() {
        val prompt = model.substringAfter("fun showEpisodeSources(").substringBefore("\n    }\n")
        assertTrue(prompt.contains("pendingAutoPick = false"))
        assertTrue(prompt.contains("selectEpisode(target.id, userTap = false)"))
        assertTrue(prompt.contains("showSources = true"))
        val phoneUi = File("src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt").readText()
        val tvUi = File("src/main/kotlin/com/vortx/android/ui/tv/TvDetailScreen.kt").readText()
        assertTrue(phoneUi.substringAfter("if (anchor.showSources)").substringBefore("return@LaunchedEffect")
            .contains("sourcesOpen = true"))
        assertTrue(tvUi.substringAfter("if (anchor.showSources)").substringBefore("return@LaunchedEffect")
            .contains("sourcesFocus.requestFocus()"))
    }

    @Test fun `both shells forget the picks when the account signs out`() {
        assertTrue(phone.contains("PreparedEpisodePickSignOutPurge"))
        assertTrue(phone.contains("preparedPickPurge.observe(vortxSessionUi)"))
        assertTrue(tv.contains("PreparedEpisodePickSignOutPurge"))
        assertTrue(tv.contains("preparedPickPurge.observe(sessionUiState)"))
    }
}
