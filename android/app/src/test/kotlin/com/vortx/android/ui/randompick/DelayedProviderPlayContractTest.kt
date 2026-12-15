package com.vortx.android.ui.randompick

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DelayedProviderPlayContractTest {
    private fun source(path: String): String =
        File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun randomButtonsCaptureBeforeTheAsynchronousMembershipAndMetadataReads() {
        for (path in listOf("ui/screens/OtherScreens", "ui/tv/TvLibraryScreen")) {
            val header = source(path).substringAfter("RandomLibraryPickHeader(").substringBefore("modifier = Modifier.fillMaxWidth()")
            val play = header.substringAfter("onPlay = {")
            assertFalse(header.substringBefore("onPlay = {").contains("captureProviderGesture()"))
            assertTrue(play.substringBefore("viewModel.randomPickForAction").contains("val gesture = captureProviderGesture()"))
            assertTrue(play.substringAfter("viewModel.randomPickForAction").contains("onRandomPlay(item, gesture)"))
        }
        val vm = source("ui/viewmodel/DetailViewModel")
        val button = vm.substringAfter("internal fun playRandomEpisode()").substringBefore("/// Next-episode")
        assertTrue(button.substringBefore("randomEpisodePicker.forAction").contains("val gesture = captureProviderGesture()"))
        assertTrue(button.substringAfter("randomEpisodePicker.forAction").contains("RandomEpisodePlayTarget(access, detail, episode, gesture)"))
        val lease = vm.substringAfter("randomEpisodePlayLease = randomPlay?.let").substringBefore("sourceSettlement.value")
        assertTrue(lease.contains("it.providerGesture() && sourceRequestFence.accepts(token, sourceSticky.currentProfileId())"))
    }

    @Test fun phoneCapturesOnlyDeliberateGesturesBeforeRouting() {
        val app = source("ui/VortXApp")
        val random = app.substringAfter("val onRandomLibraryPlay:").substringBefore("pendingRandomTitlePlayRequest = request")
        assertTrue(random.contains("randomPlay@{ item, gesture ->"))
        assertFalse(random.contains("captureProviderGesture()"))
        assertTrue(random.contains("randomPlay = true, providerGesture = gesture"))
        val queue = app.substringAfter("val openQueuePlay:").substringBefore("val admitted = request.isCurrent(")
        assertTrue(queue.substringBefore("openDetail(token.entry.item)").contains("if (automatic) null else captureProviderGesture()"))
        assertTrue(queue.contains("providerGesture = gesture"))
        val quick = app.substringAfter("CinemaQuickViewScreen(").substringAfter("onWatch = {").substringBefore("onDetails = {")
        assertTrue(quick.substringBefore("onItem(item)").contains("captureProviderGesture()"))
        assertTrue(app.contains("quickWatchIdentity === quickWatchForDetail"))
        assertTrue(app.contains("randomRequestForDetail == null -> quickWatchForDetail?.providerGesture"))
        assertTrue(app.contains("queueTokenForDetail != null && !pendingQueueAutomatic -> randomRequestForDetail?.providerGesture"))
        assertTrue(app.contains("!randomRequestForDetail.consumed -> randomRequestForDetail.providerGesture"))
    }

    @Test fun tvKeepsAmbientAndQueueAdvanceOutsideTheGesture() {
        val tv = source("ui/tv/TvApp")
        assertTrue(tv.contains("onRandomPlay = { item, gesture -> openLibraryPlay(item, randomPlay = true, providerGesture = gesture) }"))
        val queue = tv.substringAfter("fun openQueuePlay(").substringBefore("val request = pendingLibraryPlay")
        assertTrue(queue.substringBefore("openLibraryPlay(token.entry.item").contains("if (automatic) null else captureProviderGesture()"))
        assertTrue(queue.contains("openLibraryPlay(token.entry.item, providerGesture = gesture)"))
        assertFalse(tv.substringAfter("fun openAmbientResume(").substringBefore("LaunchedEffect(").contains("captureProviderGesture()"))
        assertTrue(tv.contains("queuePlayRequest != null && !queuePlayAutomatic -> libraryPlayRequest?.providerGesture"))
        assertTrue(tv.contains("!libraryPlayRequest.consumed -> libraryPlayRequest.providerGesture"))
    }

    @Test fun gestureMustBeRecheckedInsideTheActualWriteAdmission() {
        for (screen in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val detail = source(screen)
            assertTrue(detail.contains("autoWatchUserPlay: (() -> Boolean)? = null"))
            assertTrue(detail.contains("viewModel.playBestWhen(autoWatchAdmission, autoWatchUserPlay)"))
            assertFalse(detail.contains("captureProviderGesture()"))
        }
        val vm = source("ui/viewmodel/DetailViewModel")
        val delayed = vm.substringAfter("internal fun playBestWhen(").substringBefore("private fun playBest(")
        assertTrue(delayed.contains("admission = admission, delayedPlay = userPlay"))
        assertFalse(delayed.contains("userPlay = true"))
        val admission = vm.substringAfter("private fun playBest(").substringAfter("val playAdmission =")
            .substringBefore("playbackResolveJob = viewModelScope.launch")
        assertTrue(admission.contains("providerPlayAdmission(userPlay || delayedPlay != null, actionOwner)"))
        assertTrue(admission.contains("canPublishPlaybackResolve(resolveLease) && (userPlay || delayedPlay?.invoke() == true)"))
        assertFalse(vm.substringAfter("internal fun playBestWhen(").substringBefore("private suspend fun resolveBestViaFailover(")
            .contains("captureProviderGesture()"))
    }
}
