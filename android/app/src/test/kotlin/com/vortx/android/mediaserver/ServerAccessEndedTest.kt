package com.vortx.android.mediaserver

import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlayerSourceSwitchCoordinator
import com.vortx.android.player.PlayerSourceSwitchResolution
import com.vortx.android.player.PlayerSourceSwitchState
import com.vortx.android.player.PlayerState
import com.vortx.android.player.beginPlayerEpisodeSwitch
import com.vortx.android.player.beginPlayerSourceSwitch
import com.vortx.android.player.resolveAndApplyPlayerEpisodeSwitch
import com.vortx.android.player.resolveAndApplyPlayerSourceSwitch
import com.vortx.android.player.withServerInterruption
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class ServerAccessEndedTest {
    private class Fixture {
        val calls = mutableListOf<Call>()
        val refusals = mutableListOf<Int>()
        var current = true
        var code = 200
        val lease = MediaServerPlayback("opaque", "https://fixture.invalid/file", "fixture", { current },
            { refusals += it }, MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
                override fun lookup(hostname: String) = error("DNS forbidden")
            }).addInterceptor { chain ->
                calls += chain.call()
                Response.Builder().code(code).protocol(Protocol.HTTP_1_1).message("fixture")
                    .request(chain.request()).body("abcd".toResponseBody()).build()
            }.build())
        val playable = Playable(lease.handle, "Now", playbackLease = lease, providerAdmission = lease::active)
        fun start() { lease.release(lease.open(lease.handle, 0, -1)) }
    }

    @Test fun aDeniedSeekCancelsOtherOpenReadsWithoutRevivingTheGrant() = runBlocking {
        for (status in listOf(401, 403)) {
            val file = Fixture()
            val lease = file.lease
            val first = lease.open(lease.handle, 0L, -1L)
            val second = lease.open(lease.handle, 0L, -1L)
            val input = first.body.byteStream()
            assertEquals(1, lease.read(input, ByteArray(1), 0, 1))
            file.code = status
            assertThrows(IOException::class.java) { lease.open(lease.handle, 10L, -1L) }
            withTimeout(2_000L) { lease.awaitRetirement(MutableStateFlow(0L)) }
            assertEquals(ServerPlaybackIssue.ACCESS_ENDED, lease.issue)
            assertTrue(checkNotNull(lease.issue).stopRetry)
            assertTrue(file.calls.all { it.isCanceled() })
            assertFalse(file.playable.providerIsCurrent())
            assertThrows(IOException::class.java) { lease.read(input, ByteArray(1), 0, 1) }
            file.code = 200
            assertThrows(IOException::class.java) { file.start() }
            assertEquals(3, file.calls.size)
            assertEquals(listOf(status), file.refusals)
            lease.release(first)
            lease.release(second)
            lease.close()
            assertNull(lease.issue)
        }
    }

    @Test fun aPermissionChangeStopsTheExactBufferedFileWithoutAnExtraReadOrRequest() = runBlocking {
        val changes = MutableStateFlow(0L)
        val file = Fixture()
        val other = Fixture()
        file.start()
        other.start()
        val stopped = async { file.lease.awaitRetirement(changes) }
        val witness = CompletableDeferred<Unit>()
        val different = async {
            other.lease.awaitRetirement(changes)
            witness.complete(Unit)
        }
        withTimeout(2_000L) { changes.subscriptionCount.first { it == 2 } }
        file.current = false
        changes.value++
        withTimeout(2_000L) { stopped.await() }
        assertEquals(ServerPlaybackIssue.ACCESS_ENDED, file.lease.issue)
        assertEquals(1, file.calls.size)
        assertTrue(file.refusals.isEmpty())
        file.current = true
        assertFalse(file.lease.active())
        assertFalse(witness.isCompleted)
        assertTrue(other.lease.active())
        assertNull(other.lease.issue)
        other.lease.close()
        withTimeout(2_000L) { different.await() }
        assertNull(other.lease.issue)
        file.lease.close()
    }

    @Test fun aSilentProfileExpiryIsPermanentWithoutAnyCatalogueTickOrNewRead() = runBlocking {
        val file = Fixture()
        file.start()
        val unchanged = MutableStateFlow(7L)
        val stopped = async { file.lease.awaitRetirement(unchanged) }
        withTimeout(2_000L) { unchanged.subscriptionCount.first { it == 1 } }
        assertTrue(file.lease.active())
        file.current = false
        // Same liveness read as the existing position ticker, even if the player is paused.
        assertFalse(file.lease.active())
        withTimeout(2_000L) { stopped.await() }
        file.current = true
        assertTrue(file.playable.serverAccessEnded())
        assertEquals(ServerPlaybackIssue.ACCESS_ENDED, file.lease.issue)
        assertTrue(file.refusals.isEmpty())
        assertEquals(1, file.calls.size)
        assertEquals(7L, unchanged.value)
        file.lease.close()
    }

    @Test fun temporaryFailureCanReopenTheSameReader() {
        val file = Fixture()
        file.start()
        file.code = 503
        assertThrows(IOException::class.java) { file.start() }
        assertTrue(file.lease.active())
        assertFalse(checkNotNull(file.lease.issue).stopRetry)
        file.code = 200
        file.start()
        assertNull(file.lease.issue)
        assertTrue(file.refusals.isEmpty())
        assertEquals(3, file.calls.size)
        file.lease.close()
        assertTrue(file.calls.none { it.isCanceled() })
    }

    @Test fun pendingAndNewNextRequestsCannotInheritARevokedFileButManualRecoveryCanPlay() = runBlocking {
        for (whenDenied in listOf("before", "during", "commit", "never")) {
            val file = Fixture()
            file.start()
            val coordinator = PlayerSourceSwitchCoordinator()
            val outer = coordinator.replaceOuterSession()
            val now = StreamSource("first", "A", "1080p", bingeGroup = "release")
            val next = now.copy(id = "next")
            var state = beginPlayerEpisodeSwitch(PlayerSourceSwitchState(outer, file.playable, now),
                Episode("next", "Next", 1, 2), requireNotNull(coordinator.beginRequest(outer)), automatic = true)
            var calls = 0
            var commits = 0
            var discards = 0
            if (whenDenied == "before") file.current = false
            resolveAndApplyPlayerEpisodeSwitch(coordinator, requireNotNull(state.pendingEpisodeSwitch), resolver = {
                calls++
                if (whenDenied == "during") file.current = false
                Result.success(PlayerSourceSwitchResolution(
                    Playable("next", "Next", playbackLease = AutoCloseable { discards++ }), next,
                    PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = {
                        if (whenDenied == "commit") file.current = false
                        true
                    }, commitAccepted = { commits++ }))
            }, currentState = { state }, publishState = { accepted, acknowledge -> state = accepted; acknowledge() })
            assertFalse(state.isSwitching)
            assertNull(state.failedEpisode)
            assertEquals(if (whenDenied == "before") 0 else 1, calls)
            if (whenDenied == "never") {
                assertEquals("next", state.playable.url)
                assertEquals(1, commits)
                assertEquals(0, discards)
                state.playable.playbackLease?.close()
            } else {
                assertSame(file.playable, state.playable)
                assertEquals(0, commits)
                assertEquals(calls, discards)
                for (auto in listOf(true, false)) {
                    state = beginPlayerSourceSwitch(state, next, requireNotNull(coordinator.beginRequest(outer)), auto)
                    resolveAndApplyPlayerSourceSwitch(coordinator, requireNotNull(state.pendingSwitch), resolver = {
                        Result.success(PlayerSourceSwitchResolution(Playable("fresh", "Fresh"), next,
                            PlayerSourceSwitchCommitGate(), { true }, { commits++ }))
                    }, currentState = { state }, latestPositionMs = { 50_000L },
                        publishState = { accepted, acknowledge -> state = accepted; acknowledge() })
                    assertEquals(if (auto) 0 else 1, commits)
                    assertEquals(if (auto) file.lease.handle else "fresh", state.playable.url)
                }
            }
            file.lease.close()
        }
    }

    @Test fun aRevocationIsAnInterruptionEvenIfAnEndCallbackWasAlreadyQueued() {
        val interrupted = PlayerState(positionMs = 40_000L, durationMs = 90_000L, bufferedPositionMs = 90_000L,
            hasEnded = true, isBuffering = true).withServerInterruption()
        assertTrue(interrupted.hasError && interrupted.isPaused)
        assertFalse(interrupted.hasEnded || interrupted.isBuffering)
        assertEquals(0L, interrupted.bufferedPositionMs)
        assertEquals(40_000L, interrupted.positionMs)
        assertEquals(90_000L, interrupted.durationMs)
        assertEquals(PlaybackStartupEvidence.UNAVAILABLE, interrupted.startupEvidence)
    }

    @Test fun theActualPlayerStopsOnlyItsOwnLeaseAndBlocksTheEofAndWarmHooks() {
        fun source(file: String) = listOf("", "app/", "android/app/").map {
            File("${it}src/main/kotlin/com/vortx/android/player/$file.kt")
        }.first(File::isFile).readText()
        val engine = source("ExoPlayerEngine")
        val binding = engine.substringAfter("if (server != null) {").substringBefore("MediaServerDataSource(server)")
        assertTrue("server.awaitRetirement()" in binding && "interruptServerPlayback(server)" in binding)
        assertTrue("serverWatch?.cancel()" in engine.substringAfter("private fun load(playable:").substringBefore(binding))
        val stop = engine.substringAfter("private fun interruptServerPlayback(").substringBefore("private fun canControlPlayback")
        assertTrue(stop.indexOf("lastPlayable?.playbackLease !== server") in 0 until stop.indexOf("player.pause()"))
        assertTrue("player.stop()" in stop && "player.clearMediaItems()" in stop && "withServerInterruption()" in stop)
        val tick = engine.substringAfter("private val ticker = object").substringBefore("mainHandler.postDelayed(this, POSITION_POLL_MS)")
        assertTrue(tick.indexOf("!server.active()) interruptServerPlayback(server)") in 0 until tick.indexOf("if (player.isPlaying)"))
        val screen = source("PlayerScreen")
        assertTrue("!currentPlayable.serverAccessEnded()" in screen.substringAfter("PlayerProgressTimeline(castOwner,")
            .substringBefore("valid = { pos, dur"))
        assertTrue("if (currentPlayable.serverAccessEnded()) continue" in screen.substringAfter("delay(PROGRESS_REPORT_MS)")
            .substringBefore("progressTimeline.local("))
        assertTrue("currentPlayable.serverAccessEnded()" in screen.substringAfter("if (isLocalSession && !playerState.hasEnded)")
            .substringBefore("progressTimeline.finish("))
        assertTrue("currentPlayable.serverAccessEnded()" in screen.substringAfter("// PLR-8: drive")
            .substringBefore("val prepared = currentOnWarmNext("))
    }
}
