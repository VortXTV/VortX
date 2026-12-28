package com.vortx.android.ui.randompick

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RandomProviderPlayContractTest {
    private fun source(path: String): String =
        File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun onlyTheRandomAndMixPlayActionsCreateRandomTitleGrants() {
        val phone = source("ui/VortXApp")
        val tv = source("ui/tv/TvApp")
        assertTrue(phone.substringAfter("val onRandomLibraryPlay:").substringBefore("pendingRandomTitlePlayRequest = request")
            .contains("randomPlay = true"))
        assertTrue(phone.contains("randomRequestForDetail?.randomPlay == true"))
        assertTrue(phone.contains("randomRequestForDetail.sameIntent(pendingRandomTitlePlayRequest)"))
        assertTrue(source("ui/tv/TvLibraryScreen").contains("if (pickerIsActive) onRandomPlay(item, gesture)"))
        assertTrue(source("ui/tv/TvShell").contains("onRandomPlay = onRandomPlay"))
        assertTrue(tv.contains("onRandomPlay = { item, gesture -> openLibraryPlay(item, randomPlay = true, providerGesture = gesture) }"))
        assertTrue(tv.contains("fun openLibraryPlay(item: MetaItem, randomPlay: Boolean = false, providerGesture: (() -> Boolean)? = null)"))
        assertTrue(tv.contains("randomPlay = randomPlay,"))
        assertTrue(tv.contains("libraryPlayRequest?.randomPlay == true"))
        assertTrue(tv.contains("libraryPlayRequest.sameIntent(pendingLibraryPlay)"))
        val ambient = tv.substringAfter("fun openAmbientResume(").substringBefore("LaunchedEffect(")
        assertTrue(ambient.contains("openDetail(item, tryLocalResume = true)"))
        assertFalse(ambient.contains("providerGesture"))
        assertFalse(ambient.contains("openLibraryPlay("))
        assertTrue(tv.substringAfter("fun openQueuePlay(").substringBefore("LaunchedEffect(")
            .contains("openLibraryPlay(token.entry.item, providerGesture = gesture)"))
        assertTrue(tv.substringAfter("onMixPlay = mix@{ launch ->")
            .contains("openLibraryPlay(launch.item, randomPlay = true, providerGesture = launch.gesture)"))
        assertTrue(phone.split("randomPlay = true").size == 2)
        assertTrue(tv.split("randomPlay = true").size == 3)
    }

    @Test fun theFirstRandomEpisodeWinnerMayWriteButNeverItsRetryOrFallback() {
        val vm = source("ui/viewmodel/DetailViewModel")
        assertTrue(vm.substringAfter("internal fun playRandomEpisode()").substringBefore("/// Next-episode")
            .contains("randomPlay = RandomEpisodePlayTarget(access, detail, episode, gesture)"))
        assertFalse(vm.substringAfter("internal fun openRandomEpisode(").substringBefore("internal fun playRandomEpisode()")
            .contains("RandomEpisodePlayTarget("))
        assertTrue(vm.substringAfter("randomEpisodePlayLease = randomPlay?.let").substringBefore("sourceSettlement.value")
            .contains("providerPlay = providerPlayAdmission(true, debridKeys.ownerToken())"))
        val consume = "randomPlay = if (hint == null) randomEpisodePlayLease?.takeProviderPlay(request) else null"
        assertTrue(vm.split(consume).size == 3)
        assertTrue(vm.substringAfter("private fun armAutomaticEpisodeBudget(").substringBefore("private fun cancelPlaybackResolve")
            .contains(consume))
        assertTrue(vm.substringAfter("autoPickIntent.accepts(autoPickLease)").substringBefore("catch (cancelled: CancellationException)")
            .contains(consume))
        val play = vm.substringAfter("private fun playAutomatically(").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(play.contains("randomPlay: (() -> Boolean)? = null"))
        assertTrue(play.contains("randomPlay = randomPlay"))
        assertTrue(play.contains("randomPlay?.takeIf { randomAdmission != null }"))
        assertTrue(play.contains("grant() && canPublishPlaybackResolve(resolveLease)"))
        assertTrue(play.contains("randomAdmission == null || acceptsRandomEpisodePlayback(randomAdmission)"))
        assertTrue(play.contains("playAdmission.takeIf { candidate === source }"))
        assertTrue(play.contains("explicitPick = manualPick"))
        val retry = vm.substringAfter("fun retrySameSource(").substringBefore("fun playerSourceOptions(")
        assertFalse(retry.contains("randomPlay ="))
        assertFalse(retry.contains("takeProviderPlay("))
    }
}
