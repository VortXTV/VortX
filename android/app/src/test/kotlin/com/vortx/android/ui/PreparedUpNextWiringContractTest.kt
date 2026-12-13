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

    @Test fun `Up next starts the prepared source only after the direct resume checks`() {
        val open = phone.substringAfter("val openDirectResume: (MetaItem) -> Unit").substringBefore("var playingEngineOverride")
        assertTrue(open.contains("PreparedUpNextStart.pickFor(appContext, item)"))
        val effect = phone.substringAfter("LaunchedEffect(detailVm, pendingDirectResumeTarget)")
            .substringBefore("val randomRequestForDetail")
        assertTrue(effect.contains("profileStore?.needsPicker == false"))
        assertTrue(effect.contains("!fileRecoveryPausedNow()"))
        assertTrue(effect.contains("current.continueWatchingAdmission?.isCurrent() != false"))
        assertTrue(effect.contains("detailVm.playPreparedUpNext(upNext)"))

        val tvOpen = tv.substringAfter("fun openDetail(item: MetaItem, tryLocalResume: Boolean = false)")
            .substringBefore("fun openLibraryPlay(")
        assertTrue(tvOpen.contains("PreparedUpNextStart.pickFor("))
        assertTrue(tvOpen.contains("pendingUpNextStart = null"))
        val tvEffect = tv.substringAfter("LaunchedEffect(detailVm, upNextStart)").substringBefore("TvDetailScreen(")
        assertTrue(tvEffect.contains("profileStore?.needsPicker == false"))
        assertTrue(tvEffect.contains("!fileRecoveryPausedNow()"))
        assertTrue(tvEffect.contains("playing == null"))
        assertTrue(tvEffect.contains("current.continueWatchingAdmission?.isCurrent() != false"))
        assertTrue(tvEffect.contains("detailVm.playPreparedUpNext(start.pick)"))

        val play = model.substringAfter("fun playPreparedUpNext(").substringBefore("\n    }\n")
        assertTrue(play.contains("continueWatchingAdmittedResult(continueWatchingAdmission)"))
        assertTrue(play.contains("PreparedEpisodePickPolicy.sourceToStart("))
        assertTrue("the binge transport keeps an instant binge off a raw swarm",
            play.contains("playAutomatically(source, preserveAudioIntent = true,"))
    }

    @Test fun `the original Up next choice guards the row wait and the final resolver publication`() {
        val start = model.substringAfter("fun playPreparedUpNext(").substringBefore("\n    }\n")
        assertTrue(start.contains("pick.access ?: return false"))
        assertTrue(start.contains("playbackResolveFence.attemptGeneration != attempt"))
        assertTrue(start.contains("preparedAdmission ="))
        val resolve = model.substringAfter("val resolveLease = playbackResolveFence.begin(request) {")
            .substringBefore("val nextPlayback = result.fold(")
        assertTrue(resolve.contains("preparedAdmission?.invoke(publishedClass) != false"))
        assertTrue(resolve.substringAfter("withBingeTransport(instantOnly)").contains("!canPublishPlaybackResolve(resolveLease)"))
    }

    @Test fun `fresh Home hints with no accepted mount open the exact source picker without resolving`() {
        val home = model.substringAfter("fun playPreparedUpNext(").substringBefore("\n    }\n")
        val admission = home.indexOf("automaticChoiceForAdvance(pick.videoId)")
        val choice = home.indexOf("showEpisodeSources(pick.videoId)")
        val resolve = home.indexOf("playAutomatically(source,")
        assertTrue(admission >= 0 && choice > admission && resolve > choice)
        assertTrue(home.substring(choice, resolve).contains("return@launch"))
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
