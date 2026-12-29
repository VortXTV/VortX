package com.vortx.android.player

import com.vortx.android.cast.CastEligibility
import com.vortx.android.model.Playable
import com.vortx.android.player.warm.EpisodeOrigin
import com.vortx.android.player.warm.NextVideoPlayback
import org.junit.Assert.*
import org.junit.Test
import java.io.File

class NextVideoWiringTest {
    private val root = File("src/main/kotlin/com/vortx/android")

    @Test fun onlyAnAcceptedAndPlayingDeviceCanRequestVideo() {
        val loop = root.resolve("player/PlayerScreen.kt").readText()
            .substringAfter("// Periodic progress writeback while playing").substringBefore("// Save-on-exit")
        for (condition in listOf("!isLocalSession", "!castOwned", "!sourceSwitchState.isSwitching",
            "!playerExitRequested", "!s.isBuffering", "!sleepAtEpisodeEnd", "!partyFollower()",
            "!s.hasError", "!s.hasEnded", "!qualityMismatch", "!knownAudioMismatch", "!runtimeMismatch",
            "currentOnWarmNext(s.positionMs, s.durationMs, playingVideo)")) {
            assertTrue(condition, loop.contains(condition))
        }
        for (host in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val warm = root.resolve(host).readText().substringAfter("onWarmNext = onWarmNext@")
                .substringBefore("val prefetch =")
            for (expected in listOf("ownsReplacement()", "visibleQueueState?.entries.isNullOrEmpty()",
                    "vm.preloadNextVideo(", "manualSourcePick")) {
                assertTrue("$host $expected", warm.contains(expected))
            }
        }
    }

    @Test fun preparationAndAdoptionCheckTheSameSourceAndFreshViewer() {
        val vm = root.resolve("ui/viewmodel/DetailViewModel.kt").readText()
        val function = vm.substringAfter("fun preloadNextVideo(").substringBefore("fun hasPreparedNextEpisode")
        for (item in listOf("isTransportRewarmEligible", "retireExpiringSelection(", "partyAcceptedSource(playing)", "finalTransportEnabled()",
                "admitsPreparedEpisode(", "prepared.source.url != prepared.playable.url", "SourceWarmer.canStageLocally",
                "PlaybackOwnerEpoch.isCurrent", "preparedPlaybackAccess ===", "DebridKeys.credentialRevision.value",
                "prepared.nextVideo.start(", "isRouteAdmissionCurrent()")) {
            assertTrue(item, function.contains(item))
        }
        val mount = vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("return Result.success(preparedEpisodeHandoff")
        assertTrue(mount.contains("prepared.nextVideo.adopt(original, finalTransportEnabled()) ?: run"))
        assertTrue(function.contains("redirects = acceptedMount?.redirects ?: return"))
        val advance = vm.substringAfter("private inner class AutomaticChoice(").substringBefore("fun eligible(")
        assertTrue(advance.contains("if (!mount.redirects.permits(target)) return false"))
        assertTrue(mount.indexOf("admitsPreparedEpisode(") in 0 until mount.indexOf("prepared.nextVideo.adopt("))
        val close = root.resolve("ui/viewmodel/PreparedEpisodeSlot.kt").readText()
            .substringAfter("class PreparedEpisode(").substringBefore("internal fun preparedEpisodeHandoff")
        assertTrue(close.contains("nextVideo.close()"))
    }

    @Test fun media3ConsumesTheSameBytesButNeverForwardsThePrivateReaderToCastOrTuning() {
        val origin = EpisodeOrigin()
        val reads = origin.connection()
        NextVideoPlayback(reads, origin.buffered(reads)).use { lease ->
            val selection = Playable("https://addon.example/debrid/movie.mkv?token=private", "Two",
                watchPartyVideoId = "e2", mountIdentity = Any())
            val next = requireNotNull(lease.attach(selection, 123L))
            assertEquals(next.transportUrl, media3TransportTarget(next, "VortX"))
            assertNull(media3TransportTarget(next.copy(mountIdentity = Any()), "VortX"))
            assertNull(media3TransportTarget(next.copy(playbackLease = null), "VortX"))
            assertNull(media3TransportTarget(next.copy(transportUrl = null), "VortX"))
            assertTrue(CastEligibility.isCastable(selection))
            assertTrue(CastEligibility.isCastable(next))
            assertFalse(CastEligibility.isCastable(next.copy(url = requireNotNull(next.transportUrl))))
            assertEquals(selection.url, next.url)
            noteAdaptiveStreamIfTrusted(next) { _, _ -> fail("would open the resolver twice") }
            lease.close()
            assertNull(media3TransportTarget(next, "VortX"))
            assertFalse(CastEligibility.isCastable(next))
        }
    }

    @Test fun everyAcceptedLeaseHasAnOwnerBeforeAcknowledgement() {
        val screen = root.resolve("player/PlayerScreen.kt").readText()
        assertTrue(screen.contains("remember(outerPlaybackSessionId) { NextVideoPublication() }"))
        assertTrue(screen.substringAfter("DisposableEffect(outerPlaybackSessionId)").substringBefore("DisposableEffect(currentPlayable.playbackLease)")
            .contains("videoPublication.close()"))
        assertTrue(screen.substringAfter("DisposableEffect(currentPlayable.playbackLease)").substringBefore("fun releaseBoundEngine")
            .contains("videoPublication.bound(currentPlayable)"))
        for (value in listOf("replacement", "accepted")) {
            val commit = screen.substringAfter("publishState = { $value, acknowledgePublished ->")
                .substringBefore("acknowledgePublished()")
            assertTrue(value, commit.contains("videoPublication.publish($value.playable)"))
        }
    }

    @Test fun progressRechecksFreshCastOwnershipEvenWithoutAPlayerChange() {
        val screen = root.resolve("player/PlayerScreen.kt").readText()
        val loop = screen.substringAfter("// Periodic progress writeback while playing").substringBefore("currentOnWarmNext(")
        assertTrue(loop.contains("castManager.state.value"))
    }
}
