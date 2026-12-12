package com.vortx.android.player

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The decoded-size check of an automatic binge pick at its first frame (Apple RC4). The incident's "1080p"
 * torrent decoded 640x480: a decoded class one or more rungs below the chosen floor rejects an automatic pick
 * once per advance, whatever its label claimed, and the player hops through its existing automatic source
 * switch. Manual picks, no floor, live, trailers and unknown dimensions always pass.
 */
class BingeQualityAdmissionTest {
    private fun rejects(width: Int, height: Int, floor: Int?, automatic: Boolean = true,
                        isLive: Boolean = false, isTrailer: Boolean = false) =
        BingeQualityAdmission.rejects(width, height, floor, automatic, isLive, isTrailer)

    @Test
    fun aDecodedClassBelowTheFloorRejectsAnAutomaticPick() {
        assertTrue("the incident file", rejects(640, 480, floor = 1080))
        assertTrue(rejects(1024, 576, floor = 1080))
        assertTrue(rejects(1280, 720, floor = 2160))
        assertTrue("a known 720p drop needs a different source", rejects(1280, 720, floor = 1080))
        assertTrue(rejects(1920, 1080, floor = 2160))
        assertTrue(rejects(1920, 1080, floor = 1440))
        assertTrue(rejects(640, 480, floor = 576))
        assertFalse(rejects(3840, 1600, floor = 4000))
        assertFalse(rejects(1920, 1080, floor = 1080))
    }

    @Test
    fun scopeAndFourByThreeFilesReachTheirRung() {
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(1920, 800))
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(1440, 1080))
        assertFalse(rejects(1916, 796, floor = 1080))
        assertFalse(rejects(1276, 534, floor = 720))
        assertEquals(listOf(4, 3, 3, 2, 1, 0), listOf(2160, 1440, 1080, 720, 480, 360).map(BingeQualityAdmission::qualityStep))
    }

    @Test
    fun everyUncertainOrViewerOwnedPlaybackFailsOpen() {
        assertFalse("manual pick", rejects(640, 480, floor = 1080, automatic = false))
        assertFalse("no floor", rejects(640, 480, floor = null))
        assertFalse(rejects(640, 480, floor = 0))
        assertFalse("live", rejects(640, 480, floor = 1080, isLive = true))
        assertFalse("trailer", rejects(640, 480, floor = 1080, isTrailer = true))
        assertFalse("unknown size", rejects(0, 0, floor = 1080))
        assertFalse(rejects(640, 0, floor = 1080))
    }

    @Test
    fun onlyARenderedPictureCountsAsFirstFrameEvidence() {
        assertTrue(BingeQualityAdmission.rendersPicture(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME))
        assertTrue(BingeQualityAdmission.rendersPicture(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK))
        for (other in listOf(PlaybackStartupEvidence.UNAVAILABLE, PlaybackStartupEvidence.AWAITING,
            PlaybackStartupEvidence.SAME_MEDIA_REMOUNT, PlaybackStartupEvidence.AUDIO_ONLY)) {
            assertFalse(other.name, BingeQualityAdmission.rendersPicture(other))
        }
    }

    @Test
    fun theHopTakesTheFirstOtherRankedReleaseThatMeetsTheFloorAndKeepsInstantPlaybackOffPeers() {
        val current = StreamSource("current#a", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val sameHandle = StreamSource("current#b", "Other", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val peer = StreamSource("peer", "Aggregator", "Show S01E02 1080p WEB-DL", isTorrent = true, infoHash = "a".repeat(40))
        val low = StreamSource("low", "Other", "Show S01E02 720p WEB-DL", url = "https://debrid.invalid/2")
        val foreign = StreamSource("foreign", "Other", "1080p", url = "https://foreign.invalid/file")
        val good = StreamSource("good", "Aggregator", "Show S01E02 1080p BluRay", url = "https://debrid.invalid/3")
        val options = listOf(current, sameHandle, peer, low, foreign, good)

        assertEquals("good", BingeQualityAdmission.alternate(current, options, floor = 1080, currentIsPeerToPeer = false)?.id)
        assertEquals("a peer series may hop to a peer row", "peer",
            BingeQualityAdmission.alternate(current, options, floor = 1080, currentIsPeerToPeer = true)?.id)
        assertNull("nothing else meets the floor: keep playing",
            BingeQualityAdmission.alternate(current, listOf(current, peer, low), floor = 1080, currentIsPeerToPeer = false))
    }

    @Test
    fun theAutomaticSwitchMarksItsResolutionAsTheAdmissionsChoice() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val current = StreamSource("current", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val alternate = StreamSource("good", "Other", "Show S01E02 1080p BluRay", url = "https://debrid.invalid/3")
        for (automatic in listOf(true, false)) {
            val state = beginPlayerSourceSwitch(PlayerSourceSwitchState(outer, Playable("https://debrid.invalid/1", "Now"), current),
                alternate, requireNotNull(coordinator.beginRequest(outer)), automatic = automatic)
            val resolution = PlayerSourceSwitchResolution(Playable("https://debrid.invalid/3", "Next"),
                commitGate = PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {})
            completePlayerSourceSwitch(state, requireNotNull(state.pendingSwitch), Result.success(resolution), 1_000L)
            assertEquals(automatic, resolution.automaticSelection)
            resolution.discard()
        }
    }

    @Test
    fun automaticBingePicksCarryTheFloorAndThePlayerHopsOnceThroughItsAutomaticSwitch() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val cold = vm.substringAfter("val autoPickLease = autoPickIntent.consume(").substringBefore("} catch (cancelled: CancellationException)")
        assertTrue(cold.contains("bingeQualityFloor = if (hint != null) sticky?.resolution else null"))
        val play = vm.substringAfter("private fun play(\n        source: StreamSource,").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(play.contains("bingeQualityFloor = bingeQualityFloor.takeUnless { manualPick }"))
        assertTrue(vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("private fun preparedEpisodeResolution(")
            .contains("bingeQualityFloor = preference?.resolution"))
        assertTrue(vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("rollback = {")
            .contains("bingeQualityFloor = preference?.resolution"))
        val switchCommit = vm.substringAfter("suspend fun resolveSourceSwitch(").substringBefore("suspend fun resolveEpisodeSwitch(")
            .substringAfter("commitAccepted = {")
        assertTrue(switchCommit.contains("val automatic = resolution.automaticSelection"))
        assertTrue(switchCommit.contains("rememberWatchedClass(stickyWrite, resolved, explicit = !automatic)"))

        val player = source("player/PlayerScreen.kt")
        val wiring = player.substringAfter("// Decoded-size admission of an automatic binge pick")
            .substringBefore("LaunchedEffect(playbackSessionKey, engine, trackSelectionPhases, addonSubtitles")
        assertTrue(wiring.contains("BingeQualityAdmissionEffect(playbackSessionKey, outerPlaybackSessionId, currentPlayable, engine,"))
        assertTrue(wiring.contains("playerState.startupEvidence"))
        assertTrue(wiring.contains("BingeQualityAdmission.alternate(sourceSwitchState.currentSource, sourceOptions, floor,"))
        assertTrue(wiring.contains("beginPlayerSourceSwitch(sourceSwitchState, alternate, authority, automatic = true)"))
        val check = source("player/BingeQualityAdmission.kt").substringAfter("internal fun BingeQualityAdmissionEffect(")
        assertTrue(check.contains("playable.bingeQualityFloor"))
        assertTrue(check.contains("rememberUpdatedState(hop)"))
        assertTrue(check.indexOf("rejected.value()") in 0 until check.indexOf("if (latch.value)"))
        for (shell in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(source(shell).contains("recordBingeDimensions(video, width, height)"))
        }
        assertTrue(check.contains("BingeQualityAdmission.rendersPicture(startupEvidence)"))
        assertTrue(check.contains("BingeQualityAdmission.rejects("))
        assertTrue(check.contains("automatic = !playable.userForcedSource"))
        assertTrue("once per episode", check.contains("latch.value = true"))
        assertFalse("the decoded check never logs a release title", (wiring + check).contains(".title"))
    }

    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Missing $relative")
    }
}
