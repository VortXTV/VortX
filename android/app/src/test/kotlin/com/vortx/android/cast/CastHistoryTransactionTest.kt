package com.vortx.android.cast

import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PlaybackSessionToken
import com.vortx.android.engine.nativeContinueWatchingItem
import com.vortx.android.home.ContinueWatchingWindow
import com.vortx.android.home.boundContinueWatching
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackProgressCache
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlayerEpisodeHistoryIdentity
import com.vortx.android.player.PlayerProgressSnapshot
import com.vortx.android.player.PlayerProgressTimeline
import com.vortx.android.player.ManualEpisodeResume
import com.vortx.android.player.PlayerState
import com.vortx.android.player.canReportPlayerProgress
import com.vortx.android.player.openingResumeProtection
import com.vortx.android.player.isRejectedPlayerEnd
import com.vortx.android.ui.tv.TvPlaybackHistorySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class CastHistoryTransactionTest {

    @Test fun manualEpisodeProtectsRealHistoryUntilOneMeasuredSeekInEitherReceiptOrder() {
        for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) for (durationFirst in listOf(false, true)) {
            val host = Opening()
            host.sample = host.sample.copy(durationMs = if (durationFirst) DURATION else 0L,
                startupEvidence = if (durationFirst) PlaybackStartupEvidence.AWAITING else evidence)
            host.step()
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            assertTrue(host.commands.isEmpty())
            host.sample = host.sample.copy(durationMs = DURATION, startupEvidence = evidence)
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            host.step()
            host.step()
            assertEquals(listOf(83_000L), host.commands)
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            val pending = host.sample
            host.sample = pending.copy(seekPending = false, positionMs = 82_850, seekLandingMs = 82_850)
            host.step(pending)
            host.tickAndExit()
            assertTrue("A stale sample cannot acknowledge a newer clock", host.writes.isEmpty())
            host.step()
            host.tickAndExit()
            assertEquals(listOf(82_850L), host.writes.map { it.positionMs })
            assertEquals(1, host.trackerStarts)
            assertEquals(1, host.commands.size)
        }
    }

    @Test fun continueWatchingProtectsAnIgnoredDecoderSeekWithoutIssuingAnotherCommand() {
        val file = Playable("https://fixture.invalid/episode", "Episode", startPositionMs = 400_000L)
        assertNull(file.copy(startPositionMs = 5_000L).openingResumeProtection())
        assertNull(file.copy(isTrailer = true).openingResumeProtection())
        assertNull(file.copy(isLive = true).openingResumeProtection())
        for (landing in listOf(null, 1_000L, 399_000L)) {
            val host = Opening()
            val opening = requireNotNull(file.openingResumeProtection())
            host.timeline.episodeResume = opening
            assertFalse(opening.pending)
            host.sample = host.sample.copy(seekRevision = 5, seekPending = true, seekTargetMs = 400_000L,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            host.step()
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            host.sample = host.sample.copy(positionMs = landing ?: 4_000L, seekLandingMs = landing,
                seekPending = false, seekTargetMs = null)
            host.step()
            host.tickAndExit()
            if (landing == 399_000L) assertEquals(landing, host.writes.single().positionMs)
            else {
                assertTrue(host.writes.isEmpty())
                assertEquals(400_000L, opening.protectedPositionMs)
                host.sample = host.sample.copy(positionMs = 400_001L)
                host.step()
                host.tickAndExit()
                assertEquals(400_001L, host.writes.single().positionMs)
            }
            assertTrue(host.commands.isEmpty())
        }
    }

    @Test fun passiveProtectionHonoursTheViewerAndNeverSeeksForAWaitingGuest() {
        for (guest in listOf(false, true)) {
            val host = Opening()
            val opening = if (guest) ManualEpisodeResume.protectOnly(83_000L) else ManualEpisodeResume.engineStart(83_000L)
            host.timeline.episodeResume = opening
            host.step()
            host.tickAndExit()
            assertTrue(host.commands.isEmpty())
            assertTrue(host.writes.isEmpty())
            assertEquals(guest, opening.followingOnly)
            val before = host.sample
            host.sample = before.copy(seekPending = true, seekTargetMs = 0L, seekRevision = 5)
            opening.viewerSeek(before, host.sample, 0L)
            assertFalse(opening.followingOnly)
            host.step()
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            host.sample = host.sample.copy(positionMs = 0L, seekLandingMs = 0L, seekPending = false, seekTargetMs = null)
            host.step()
            host.tickAndExit()
            assertEquals(0L, host.writes.single().positionMs)
        }
        for (hostClock in listOf(false, true)) {
            val host = Opening()
            val opening = ManualEpisodeResume.protectOnly(83_000L)
            host.timeline.episodeResume = opening
            host.step()
            host.timeline.followHostClock(host.sample.copy(seekLoad = 21))
            assertTrue(opening.followingOnly)
            if (hostClock) host.timeline.followHostClock(host.sample)
            host.sample = host.sample.copy(positionMs = if (hostClock) 12_345L else 83_010L)
            host.step()
            host.tickAndExit()
            assertFalse(opening.followingOnly)
            assertEquals(host.sample.positionMs, host.writes.single().positionMs)
            assertTrue(host.commands.isEmpty())
        }
    }

    @Test fun castAfterAnExpiredOpeningJumpKeepsTheSavedSpotThroughReceiverAndHandback() {
        for (handback in listOf(false, true)) {
            val host = Opening()
            host.step()
            assertNull(host.timeline.localCastStart(host.sample.castSeekStamp(3)))
            host.sample = host.sample.copy(positionMs = 4_000L, seekPending = false, seekTargetMs = null)
            host.step()
            val stamp = host.sample.castSeekStamp(3)
            assertEquals(CastSeekStamp(3, 5), host.timeline.localCastStart(stamp))
            assertNull(host.timeline.localCastStart(CastSeekStamp(3, 6)))
            host.sample = host.sample.copy(isBuffering = true)
            assertNull(host.timeline.localCastStart(stamp))
            host.sample = host.sample.copy(isBuffering = false)
            val low = CastConfirmedProgress(OWNER, 12_000L, DURATION, true)
            host.timeline.remote(low, true, null)
            host.timeline.remote(low.copy(owner = "other", positionMs = 100_000L), true, null)
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            assertEquals(83_000L, host.timeline.episodeResume?.protectedPositionMs)
            if (handback) {
                host.timeline.remote(low, false, low.positionMs)
                val ticket = requireNotNull(host.timeline.beginLocalResume(host.token, host.sample))
                host.sample = host.sample.copy(seekRevision = 6, positionMs = low.positionMs, seekLandingMs = low.positionMs)
                ticket.issued(host.sample)
                assertTrue(host.timeline.acknowledgeLocalResume(ticket, host.token, OWNER, host.sample,
                    low.positionMs, DURATION, false))
                host.step()
                host.tickAndExit()
                assertTrue(host.writes.isEmpty())
                host.sample = host.sample.copy(positionMs = 83_012L)
                host.step()
                host.tickAndExit()
            } else host.timeline.remote(low.copy(positionMs = 83_012L), true, null)
            assertEquals(83_012L, host.writes.single().positionMs)
            assertEquals(listOf(83_000L), host.commands)
        }
    }

    @Test fun acceptedViewerSeekWinsBeforeTheFirstPictureOrDuringTheJump() {
        for (duringJump in listOf(false, true)) {
            val host = Opening()
            if (duringJump) host.step()
            host.sample = host.sample.copy(seekRevision = host.sample.seekRevision + 1,
                seekTargetMs = 13_000, seekPending = true)
            host.step()
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            host.sample = host.sample.copy(positionMs = 13_200, seekLandingMs = 13_200, seekPending = false)
            host.step()
            host.tickAndExit()
            assertEquals(listOf(13_200L), host.writes.map { it.positionMs })
            assertEquals(if (duringJump) 1 else 0, host.commands.size)
        }
    }

    @Test fun failedOrStaleManualResumeNeverMakesTheOpeningSecondsTheSavedPoint() {
        val refused = Opening()
        refused.acceptSeek = false
        refused.step()
        refused.sample = refused.sample.copy(positionMs = 10_344)
        refused.step()
        refused.tickAndExit()
        assertTrue(refused.writes.isEmpty())
        assertEquals(listOf(83_000L), refused.commands)
        assertEquals(0, refused.trackerStarts)
        refused.sample = refused.sample.copy(positionMs = 83_050)
        refused.step()
        refused.tickAndExit()
        assertEquals(83_050L, refused.writes.single().positionMs)
        val wrong = Opening()
        wrong.step()
        wrong.sample = wrong.sample.copy(positionMs = 100, seekPending = false, seekLandingMs = 100)
        wrong.step()
        wrong.tickAndExit()
        assertTrue(wrong.writes.isEmpty())
        val retired = Opening()
        retired.owner.retire()
        retired.step()
        retired.tickAndExit()
        assertTrue(retired.commands.isEmpty())
        assertTrue(retired.writes.isEmpty())
        val stale = Opening()
        stale.step(stale.sample.copy(seekLoad = 2, seekRevision = 2))
        stale.timeline.close()
        stale.step()
        assertTrue(stale.commands.isEmpty())
        val tail = Opening(DURATION - 10_000L)
        tail.step()
        tail.tickAndExit()
        assertTrue(tail.commands.isEmpty())
        assertEquals(42L, tail.writes.single().positionMs)
    }

    @Test fun aNewEngineLoadAfterAnUnlandedJumpGetsItsOwnSingleAttempt() {
        val host = Opening()
        host.step()
        assertEquals(listOf(83_000L), host.commands)
        host.sample = host.sample.copy(positionMs = 901L, seekLoad = 7, seekRevision = 7,
            seekPending = false, seekLandingMs = null)
        host.step()
        host.step()
        host.tickAndExit()
        assertTrue(host.writes.isEmpty())
        assertEquals(listOf(83_000L, 83_000L), host.commands)
        host.sample = host.sample.copy(positionMs = 82_935, seekPending = false, seekLandingMs = 82_935)
        host.step()
        host.tickAndExit()
        assertEquals(82_935L, host.writes.single().positionMs)
    }

    @Test fun physicalReplacementWithTheSameLoadNumberRearmsUntilLandingButNeverAfter() {
        val host = Opening()
        host.step()
        host.token = Any()
        host.sample = host.sample.copy(positionMs = 600, seekPending = false, seekRevision = host.sample.seekLoad)
        host.step()
        host.step()
        assertEquals(listOf(83_000L, 83_000L), host.commands)
        host.sample = host.sample.copy(positionMs = 83_080L, seekPending = false, seekLandingMs = 83_080L)
        host.step()
        host.token = Any()
        host.sample = host.sample.copy(positionMs = 100, seekRevision = host.sample.seekLoad, seekLandingMs = null)
        host.step()
        assertEquals(2, host.commands.size)
    }

    @Test fun aRealViewerRewindSupersedesTheTargetEvenIfTheEngineIsRebuiltWhileSeeking() {
        for (requested in listOf(0L, 42_000L, 83_000L)) {
            val host = Opening()
            host.step()
            host.sample = host.sample.copy(seekRevision = host.sample.seekRevision + 1,
                seekTargetMs = requested, seekPending = true)
            host.step()
            val opening = requireNotNull(host.timeline.episodeResume)
            assertFalse(opening.pending)
            assertEquals(requested, opening.protectedPositionMs)
            host.tickAndExit()
            assertTrue(host.writes.isEmpty())
            host.token = Any()
            host.sample = host.sample.copy(positionMs = requested, seekPending = false, seekRevision = host.sample.seekLoad)
            host.step()
            host.tickAndExit()
            assertFalse(opening.protecting)
            assertEquals(1, host.commands.size)
            assertEquals(requested, host.writes.single().positionMs)
        }
    }

    @Test fun viewerSeekBeforeDurationEvenWhenPermissionToSeekWasInitiallyDenied() {
        val host = Opening()
        val opening = requireNotNull(host.timeline.episodeResume)
        val before = host.sample.copy(durationMs = 0, startupEvidence = PlaybackStartupEvidence.AWAITING)
        opening.viewerSeek(before, before, 100)
        assertTrue(opening.pending)
        val after = before.copy(seekRevision = before.seekRevision + 1, seekPending = true, seekTargetMs = 0)
        opening.viewerSeek(before, after, 0L)
        assertFalse(opening.pending)
        assertEquals(0L, opening.protectedPositionMs)
        host.sample = after
        host.step()
        host.tickAndExit()
        assertTrue(host.writes.isEmpty())
        host.sample = after.copy(durationMs = DURATION, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            seekPending = false, seekLandingMs = 0L, positionMs = 0)
        host.step()
        host.tickAndExit()
        assertEquals(0L, host.writes.single().positionMs)
        assertTrue(host.commands.isEmpty())
    }

    @Test fun noCastLoadUsesAnEarlyClockBeforeDurationOrAfterTheOpeningCommandIsRejected() {
        val host = Opening()
        host.sample = host.sample.copy(durationMs = 0L, positionMs = 900L)
        host.step()
        assertTrue(host.timeline.episodeResume?.protecting == true)
        assertFalse(host.sample.seekPending)
        assertNull(host.timeline.localCastStart(host.sample.castSeekStamp(3L)))
        host.sample = host.sample.copy(durationMs = DURATION)
        host.acceptSeek = false
        host.step()
        assertFalse(host.sample.seekPending)
        assertNull(host.timeline.localCastStart(host.sample.castSeekStamp(3L)))
        host.sample = host.sample.copy(positionMs = 83_020L)
        host.step()
        assertEquals(CastSeekStamp(3L, host.sample.seekRevision), host.timeline.localCastStart(host.sample.castSeekStamp(3L)))
        val normal = Opening()
        normal.step()
        assertNull(normal.timeline.localCastStart(normal.sample.castSeekStamp(4L)))
        normal.sample = normal.sample.copy(positionMs = 82_840, seekLandingMs = 82_840, seekPending = false)
        normal.step()
        assertEquals(CastSeekStamp(4L, normal.sample.seekRevision), normal.timeline.localCastStart(normal.sample.castSeekStamp(4L)))
        val screen = java.io.File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        assertTrue("localSeekProvider = { progressTimeline.localCastStart(engine.state.value.castSeekStamp(skipSeekRevision)) }" in screen)
    }

    @Test fun acceptedHostClockCancelsAPersonalResumeEvenWhenNoSeekIsNeeded() {
        for (early in listOf(true, false)) {
            val host = Opening()
            if (!early) host.step()
            host.timeline.followHostClock(host.sample.copy(seekLoad = 32))
            assertTrue(host.timeline.episodeResume!!.protecting)
            host.timeline.followHostClock(host.sample)
            host.sample = host.sample.copy(positionMs = 12_300L, seekPending = false)
            host.step() // Leaving the room must not issue an old personal jump.
            host.tickAndExit()
            assertEquals(12_300L, host.writes.single().positionMs)
            assertEquals(if (early) 0 else 1, host.commands.size)
            assertTrue(host.timeline.localCastStart(host.sample.castSeekStamp(1)) != null)
        }
        for (closed in listOf(true, false)) {
            val cancelled = Opening()
            if (closed) cancelled.timeline.close() else cancelled.owner.retire()
            cancelled.timeline.followHostClock(cancelled.sample)
            assertTrue(cancelled.timeline.episodeResume!!.protecting)
        }
    }

    @Test fun noSeekEventKeepsTheSavedSpotUntilTheClockCatchesUpAndAllowsNormalEnd() {
        val host = Opening(1_530_000L)
        host.step()
        host.sample = host.sample.copy(seekPending = false, seekTargetMs = null, positionMs = 600_000L)
        host.step()
        host.tickAndExit()
        assertTrue(host.writes.isEmpty())
        host.sample = host.sample.copy(positionMs = 1_700_000L)
        host.step()
        host.tickAndExit()
        assertEquals(1_700_000L, host.writes.single().positionMs)
        assertEquals(listOf(1_530_000L), host.commands)
        host.sample = host.sample.copy(hasEnded = true, positionMs = DURATION)
        assertTrue(host.timeline.admitsEnd(host.sample))
    }

    @Test fun knownDurationBeforeFirstPresentationNeverOverwritesAnOlderSpotOnTickBackOrDisposal() {
        for (start in listOf(0L, 1_530_000L)) for (proof in listOf(PlaybackStartupEvidence.AWAITING,
            PlaybackStartupEvidence.UNAVAILABLE)) for (viewer in listOf(true, false)) {
            val host = Opening(start)
            host.timeline.episodeResume = null // Ordinary Next or Continue Watching
            val file = Playable("https://fixture.invalid/episode", "Episode", startPositionMs = start)
            host.sample = host.sample.copy(positionMs = 0, startupEvidence = proof)
            host.timeline.local(0L, DURATION)
            host.timeline.exit(host.sample, file, viewer)
            assertTrue(host.writes.isEmpty())
            val stale = host.sample
            host.sample = stale.copy(positionMs = 35_000L,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            host.timeline.local(0L, DURATION)
            assertTrue(host.writes.isEmpty())
            host.timeline.exit(stale, file, viewer)
            assertEquals(35_000L, host.writes.single().positionMs)
        }
    }

    private class Opening(target: Long = 83_000L) {
        var token = Any()
        val owner = PlaybackOwnerToken()
        private val playable = Playable("https://fixture.invalid/episode", "Episode", startPositionMs = target)
        var sample = PlayerState(positionMs = 42, durationMs = DURATION, seekLoad = 4, seekRevision = 4,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val writes = mutableListOf<PlayerProgressSnapshot>()
        val commands = mutableListOf<Long>()
        var acceptSeek = true
        var trackerStarts = 0
        val timeline = PlayerProgressTimeline(OWNER, owner, { owner.isActive },
            { pos, dur -> canReportPlayerProgress(playable, pos, dur) }, { writes += it }, { sample }).also {
            it.episodeResume = ManualEpisodeResume(target)
            it.tracker = lazy { trackerStarts++; null }
        }

        fun step(state: PlayerState = sample) {
            timeline.resumeEpisode(state, token) { target ->
                commands += target
                if (acceptSeek) sample = sample.copy(seekPending = true, seekTargetMs = target,
                    seekRevision = sample.seekRevision + 1)
                sample
            }
        }

        fun tickAndExit() {
            timeline.local(sample.positionMs, sample.durationMs)
            timeline.updateTracker()
            timeline.exit(sample, playable)
            timeline.exit(sample, playable, viewerExit = true)
        }
    }

    @Test fun `only the original live owner can send an external stop after exit or Cast retirement`() = runTest {
        for (tv in listOf(false, true)) for (cast in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            if (cast) {
                f.start(); f.status(DURATION)
            }
            f.timeline.exit(PlayerState(positionMs = DURATION, durationMs = DURATION,
                startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME),
                f.playable, viewerExit = true)
            f.timeline.close()
            f.admitted = false
            assertEquals(100.0, requireNotNull(f.timeline.scrobbleStopProgress(rejected = false)), 0.0)
            f.owner.retire()
            if (cast) f.coordinator.prepareExit(OWNER, false)
            assertNull(f.timeline.scrobbleStopProgress(rejected = false))
            f.end(); advanceUntilIdle()
        }
    }

    @Test fun `engine disposal and late errors cannot promote provisional progress on either host`() = runTest {
        val unexpected = mutableListOf<String>()
        for (tv in listOf(false, true)) for (error in listOf(false, true)) {
            val s = PlayerState(positionMs = 2_605_000L, durationMs = 2_700_000L, hasError = error,
                startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
            val f = Fixture(this, tv, s.durationMs)
            f.begin(); runCurrent()
            f.timeline.local(2_600_000L, s.durationMs)
            f.timeline.exit(s, f.playable, viewerExit = error)
            assertEquals(0.0, requireNotNull(f.timeline.scrobbleStopProgress(rejected = false)), 0.0)
            f.end(); advanceUntilIdle()
            assertEquals(s.positionMs, f.last()!!.positionMs)
            assertEquals(s.durationMs, f.last()!!.durationMs)
            if (f.watched || f.final.single() != (s.positionMs to 0L)) {
                unexpected += "tv=$tv error=$error exit=${f.final}"
            }
        }
        assertTrue("Internal exits promoted: $unexpected", unexpected.isEmpty())
    }

    @Test fun `accepted end followed by sleep exit and disposal publishes once per owner`() = runTest {
        val end = PlayerState(positionMs = 2_700_000L, durationMs = 2_700_000L, hasEnded = true)
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv, end.durationMs)
            f.begin(); runCurrent()
            f.timeline.finish(end.positionMs, end.durationMs)
            f.timeline.finish(end.positionMs, end.durationMs)
            f.timeline.exit(end, f.playable)
            f.timeline.exit(end, f.playable, viewerExit = true)
            assertEquals(100.0, requireNotNull(f.timeline.scrobbleStopProgress(rejected = false)), 0.0)
            f.end(); advanceUntilIdle()
            assertEquals(1, f.emitted.size)
            assertTrue(f.watched)
        }
    }

    @Test fun `an older disposal snapshot cannot undo an accepted end`() = runTest {
        val duration = 2_700_000L
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv, duration)
            f.begin(); runCurrent()
            f.timeline.finish(duration, duration)
            f.timeline.exit(PlayerState(positionMs = 2_605_000L, durationMs = duration), f.playable)
            f.end(); advanceUntilIdle()
            assertEquals(duration to duration, f.final.single())
            assertEquals(1, f.emitted.size)
        }
    }

    @Test fun `confirmed Cast retirement and local disposal do not repeat the same remote publication`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.start(); f.status(DURATION)
            f.coordinator.leavePlayer(OWNER)
            f.timeline.exit(PlayerState(positionMs = 300_000L, durationMs = DURATION), f.playable)
            assertEquals(100.0, requireNotNull(f.timeline.scrobbleStopProgress(rejected = false)), 0.0)
            f.end(); advanceUntilIdle()
            assertEquals(DURATION to DURATION, f.final.single())
            assertEquals(1, f.emitted.size)
        }
    }

    @Test fun `automatic retry uses the last accepted position only for a rejected end`() = runTest {
        val cut = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv, cut.durationMs)
            f.begin(); runCurrent()
            assertEquals(cut.positionMs, f.timeline.retryPositionMs(cut, f.playable))
            f.timeline.local(2_605_000L, cut.durationMs)
            assertEquals(2_605_000L, f.timeline.retryPositionMs(cut, f.playable))
            val networkError = cut.copy(hasEnded = false, hasError = true)
            assertEquals(cut.positionMs, f.timeline.retryPositionMs(networkError, f.playable))
            assertEquals(0L, f.timeline.retryPositionMs(networkError.copy(positionMs = -1L), f.playable))
            f.end(); advanceUntilIdle()
        }
    }

    @Test fun `a cut keeps the mount start or a verified backward seek without overriding protected Cast`() = runTest {
        val cut = PlayerState(positionMs = 2_610_000L, durationMs = DURATION, hasEnded = true)
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            fun retry(admittedMs: Long) = f.timeline.retryPositionMs(cut, f.playable, admittedMs)
            assertEquals(15_000L, retry(15_000L))
            assertTrue(f.emitted.isEmpty())
            f.timeline.local(2_605_000L, DURATION)
            // A real seek, including to zero, can land after the last periodic history tick.
            assertEquals(600_000L, retry(600_000L))
            assertEquals(0L, retry(0L))
            assertEquals(1, f.emitted.size)
            f.start(); f.status(1_200_000L)
            assertEquals(1_200_000L, retry(0L))
            f.coordinator.leavePlayer(OWNER)
            assertEquals(1_200_000L, retry(0L))
            f.end(); advanceUntilIdle()
            assertFalse(f.watched)
        }
    }

    @Test fun `pending picture or audio evidence cannot credit a tick exit or finish on the mounted timeline`() {
        val owner = PlaybackOwnerToken()
        val playable = Playable("https://fixture.invalid/movie.mkv", "Movie", expectedDurationMs = DURATION)
        val writes = mutableListOf<PlayerProgressSnapshot>()
        var pending = true
        val timeline = PlayerProgressTimeline(OWNER, owner, { owner.isActive },
            { pos, dur -> !pending && canReportPlayerProgress(playable, pos, dur) }, { writes += it })
        val credits = PlayerState(positionMs = DURATION - 10_000L, durationMs = DURATION)
        timeline.local(credits.positionMs, DURATION)
        timeline.exit(credits, playable, viewerExit = true)
        timeline.finish(DURATION, DURATION)
        timeline.remote(CastConfirmedProgress(OWNER, DURATION, DURATION), active = true, resumePositionMs = null)
        assertTrue(writes.isEmpty())
        assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(rejected = pending)), 0.0)
        pending = false
        timeline.remote(CastConfirmedProgress(OWNER, DURATION, DURATION), active = true, resumePositionMs = null)
        assertEquals(DURATION, writes.single().positionMs)
        assertEquals(100.0, requireNotNull(timeline.scrobbleStopProgress(rejected = pending)), 0.0)
        owner.retire()
        assertNull(timeline.scrobbleStopProgress(rejected = false))
    }

    @Test fun `a cut after a real late tick keeps its last position without recording a watch on either host`() = runTest {
        val cut = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        val unexpected = mutableListOf<String>()
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv, cut.durationMs)
            f.begin(); runCurrent()
            f.timeline.local(2_605_000L, cut.durationMs)
            runCurrent()
            f.timeline.exit(cut, f.playable)
            f.timeline.close()
            f.end(); advanceUntilIdle()
            assertEquals(2_605_000L, f.last()!!.positionMs)
            assertEquals(cut.durationMs, f.last()!!.durationMs)
            assertEquals(2_605_000L, f.reports.single().first)
            assertEquals(2_605_000L, f.final.single().first)
            if (f.watched || f.reports.single().second != 0L || f.final.single().second != 0L) {
                unexpected += "tv=$tv tick=${f.reports} exit=${f.final}"
            }
        }
        assertTrue("Premature watched ratios: $unexpected", unexpected.isEmpty())
    }

    @Test fun `Continue Watching retains the previous real position with known or unknown duration`() {
        for (duration in listOf(2_700_000L, 0L)) {
            val item = nativeContinueWatchingItem(JSONObject().put("metaId", "tt1000001").put("type", "series")
                .put("name", "Late cut").put("videoId", "tt1000001:3:8").put("offsetMs", 2_605_000L)
                .put("watched", false).put("durationMs", duration).put("updatedAt", 1_000L), emptyList())
            val row = boundContinueWatching(listOf(item), ContinueWatchingWindow.ITEMS_20, 1_000L).single()
            assertEquals(2605.0, row.resumeSeconds!!, 0.0)
            assertFalse(row.preferredEpisode!!.upNext)
        }
    }

    @Test fun `Back at the credits and a confirmed Cast end keep their full duration after a real late tick`() = runTest {
        val duration = 2_700_000L
        for (tv in listOf(false, true)) for (cast in listOf(false, true)) {
            val f = Fixture(this, tv, duration)
            f.begin(); runCurrent()
            f.timeline.local(2_605_000L, duration)
            if (cast) {
                f.start()
                f.status(duration, duration)
            }
            f.timeline.exit(PlayerState(positionMs = 2_610_000L, durationMs = duration, hasEnded = cast,
                startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME),
                f.playable, viewerExit = true)
            f.timeline.close()
            f.end(); advanceUntilIdle()
            assertEquals((if (cast) duration else 2_610_000L) to duration, f.final.single())
            assertTrue(f.watched)
        }
    }

    @Test fun `normal progress and a genuine completion retain their duration on both hosts`() = runTest {
        val end = PlayerState(positionMs = 2_700_000L, durationMs = 2_700_000L, hasEnded = true)
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv, end.durationMs)
            f.begin(); runCurrent()
            f.timeline.local(2_429_999L, end.durationMs)
            runCurrent()
            assertEquals(2_429_999L to end.durationMs, f.reports.single())
            f.timeline.local(2_605_000L, end.durationMs)
            assertFalse(end.isRejectedPlayerEnd(f.playable))
            f.timeline.finish(end.positionMs, end.durationMs)
            f.admitted = false
            f.end(); advanceUntilIdle()
            assertEquals(end.positionMs to end.durationMs, f.final.single())
            assertTrue(f.watched)
        }
    }

    @Test fun `phone and TV exit retain minute30 remote point instead of minute5 paused local snapshot`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start()
            f.status(1_800_000L)
            // No five-second progress tick. The production coordinator already forwarded this received point.
            assertEquals(1_800_000L, f.last()!!.positionMs)
            assertNull(f.coordinator.prepareExit(OWNER, f.admitted))
            f.timeline.finish(300_000L, DURATION)
            f.timeline.close() // This is the synchronous host hook, before invalidating the exit gate.
            f.admitted = false
            assertNull(f.coordinator.tick(false, 1_000L))
            f.status(7_199_000L)
            f.timeline.local(300_000L, DURATION)
            f.timeline.finish(300_000L, DURATION)
            f.coordinator.detach()
            f.end(); advanceUntilIdle()
            assertEquals(OWNER, f.last()!!.owner)
            assertEquals(1_800_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `phone and TV pause or stop before periodic tick save the last confirmed position and duration`() = runTest {
        for (tv in listOf(false, true)) for (stop in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start()
            f.status(1_800_000L, paused = true)
            if (stop) f.coordinator.retire(false)
            f.timeline.finish(300_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_800_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `phone and TV pending near-end seek and stale resumed cache cannot mark watched`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(1_800_000L)
            f.coordinator.seek(7_199_000L, 100L)
            f.status(1_801_000L) // Fresh but not the requested seek: it cannot replace confirmed progress.
            f.coordinator.suspended(f.session, f.client, 200L)
            f.coordinator.resumed(f.session, f.client, "receiver", 300L, f.session)
            // Cached media still says playing near EOF, but the real adapter does not call freshStatus for it.
            f.coordinator.tick(true, 400L)
            f.coordinator.leavePlayer(OWNER)
            f.timeline.finish(300_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_800_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `phone and TV confirmed zero is retained while stale local final writes are suppressed`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(0L)
            f.coordinator.retire(false)
            assertEquals(0L, f.coordinator.takeResume(OWNER)!!.positionMs)
            f.timeline.finish(300_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(0L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `local history resumes only after the returned confirmed point is actually observed`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(1_800_000L)
            f.coordinator.retire(false)
            f.timeline.local(300_000L, DURATION)
            f.timeline.local(1_800_000L, DURATION, buffering = true)
            assertEquals(1_800_000L, f.last()!!.positionMs)
            val engine = Any()
            val baseline = PlayerState(positionMs = 300_000L, durationMs = DURATION, isPaused = true)
            val ticket = f.timeline.beginLocalResume(engine, baseline)!!
            val accepted = PlayerState(positionMs = 1_801_000L, durationMs = DURATION)
            assertTrue(f.timeline.acknowledgeLocalResume(ticket, engine, OWNER, accepted,
                accepted.positionMs, accepted.durationMs, accepted.isBuffering))
            f.timeline.local(1_801_000L, DURATION)
            f.timeline.finish(1_802_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_802_000L to DURATION, f.final.single())
        }
    }

    @Test fun `foreign owner revocation and junk-duration status cannot poison either final cache`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(1_800_000L)
            f.timeline.remote(CastConfirmedProgress("other-owner", 7_199_000L, DURATION), true, null)
            f.status(9_999L, duration = 10_000L)
            assertEquals(1_800_000L, f.last()!!.positionMs)
            f.admitted = false
            f.coordinator.tick(false, 100L)
            f.timeline.finish(300_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_800_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `buffering receipt without any confirmed remote point does not suppress local history forever`() = runTest {
        val f = Fixture(this, false)
        f.begin(); runCurrent()
        f.timeline.local(300_000L, DURATION)
        f.start()
        f.coordinator.freshStatus(f.coordinator.binding!!,
            CastSessionCoordinator.Status("load", 7_199_000L, DURATION, false, false, true), 20L)
        f.coordinator.retire(false)
        f.timeline.local(301_000L, DURATION)
        f.end(); advanceUntilIdle()
        assertEquals(301_000L to DURATION, f.final.single())
        assertFalse(f.watched)
    }

    @Test fun `pending receiver never takes the local cursor on phone or television`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start()
            val binding = f.coordinator.binding!!
            f.coordinator.freshStatus(binding,
                CastSessionCoordinator.Status("load", 7_199_000L, DURATION, false, false, true), 20L)
            f.timeline.local(301_000L, DURATION)
            assertEquals(301_000L, f.last()!!.positionMs)
            f.coordinator.failLoad(binding, "load")
            f.timeline.finish(302_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(302_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `owner cleanup at100ms revokes synchronously before the1sCast timer on both hosts`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(1_800_000L)
            val oldBinding = f.coordinator.binding!!
            val writesBeforeRevocation = f.emitted.size
            f.admitted = false // originalPlaybackOwner.isActive changed before the host's 100 ms poll.
            advanceTimeBy(100L)
            val exactStop = f.coordinator.prepareExit(OWNER, f.admitted)!!
            assertTrue(exactStop.binding.session === f.session)
            assertTrue(exactStop.binding.client === f.client)
            assertEquals("load", exactStop.loadId)
            f.timeline.finish(300_000L, DURATION)
            f.timeline.close()
            assertNull(f.coordinator.tick(false, 1_000L)) // The later Cast clock cannot send a second stop.
            f.coordinator.freshStatus(oldBinding,
                CastSessionCoordinator.Status("load", 7_199_000L, DURATION, true, false, false), 1_001L)
            f.coordinator.detach()
            assertEquals(writesBeforeRevocation, f.emitted.size)
            f.end(); advanceUntilIdle()
            assertEquals(1_800_000L to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `real engine telemetry accepts handback between5s history ticks including zero on both hosts`() = runTest {
        for (tv in listOf(false, true)) for (target in listOf(0L, 1_800_000L)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.timeline.local(300_000L, DURATION)
            f.start(); f.status(target)
            val engine = Any()
            val baseline = PlayerState(positionMs = if (target == 0L) 0L else 300_000L,
                durationMs = DURATION, isPaused = true)
            val telemetry = MutableStateFlow(baseline)
            val observer = launch {
                telemetry.collect { sample ->
                    f.timeline.localResumeTicket?.let { ticket ->
                        f.timeline.acknowledgeLocalResume(ticket, engine, OWNER, sample,
                            sample.positionMs, sample.durationMs, sample.isBuffering)
                    }
                }
            }
            runCurrent() // The existing collector observed the pre-seek state before handback.
            f.timeline.local(baseline.positionMs, DURATION) // history tick at t=0 while Cast owns it.
            advanceTimeBy(1L)
            f.coordinator.retire(false) // Disconnect immediately after the history tick.
            val staleTicket = f.timeline.beginLocalResume(engine, baseline)!!
            val ticket = f.timeline.beginLocalResume(engine, baseline)!! // current mounted seek generation
            val atTarget = PlayerState(positionMs = target, durationMs = DURATION)
            assertFalse(f.timeline.acknowledgeLocalResume(staleTicket, engine, OWNER, atTarget, target, DURATION, false))
            assertFalse(f.timeline.acknowledgeLocalResume(ticket, Any(), OWNER, atTarget, target, DURATION, false))
            assertFalse(f.timeline.acknowledgeLocalResume(ticket, engine, "old-mount", atTarget, target, DURATION, false))
            assertFalse(f.timeline.acknowledgeLocalResume(ticket, engine, OWNER, baseline, target, DURATION, false))
            telemetry.value = atTarget.copy(isBuffering = true)
            runCurrent()
            assertTrue(f.timeline.localResumeTicket === ticket)
            advanceTimeBy(99L)
            telemetry.value = atTarget // real current-engine acknowledgement at t=100 ms, independent of reporting
            runCurrent()
            assertNull(f.timeline.localResumeTicket)
            advanceTimeBy(4_900L)
            telemetry.value = PlayerState(positionMs = target + 5_000L, durationMs = DURATION)
            runCurrent()
            f.timeline.local(telemetry.value.positionMs, telemetry.value.durationMs) // first next 5 s tick
            assertEquals(target + 5_000L, f.last()!!.positionMs)
            f.timeline.finish(target + 6_000L, DURATION)
            observer.cancel(); runCurrent()
            f.end(); advanceUntilIdle()
            assertEquals((target + 6_000L) to DURATION, f.final.single())
            assertFalse(f.watched)
        }
    }

    @Test fun `a5s periodic sample cannot substitute for a missing current engine acknowledgement`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.start(); f.status(1_800_000L)
            f.coordinator.retire(false)
            val engine = Any()
            val baseline = PlayerState(positionMs = 300_000L, durationMs = DURATION)
            f.timeline.beginLocalResume(engine, baseline)
            advanceTimeBy(5_000L)
            f.timeline.local(1_805_000L, DURATION)
            f.timeline.finish(300_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_800_000L to DURATION, f.final.single())
        }
    }

    @Test fun `failed unconfirmed retry cannot replay an old Cast point over resumed local history`() = runTest {
        for (tv in listOf(false, true)) {
            val f = Fixture(this, tv)
            f.begin(); runCurrent()
            f.start(); f.status(1_800_000L)
            f.coordinator.retire(false)
            val engine = Any()
            val baseline = PlayerState(positionMs = 300_000L, durationMs = DURATION)
            val ticket = f.timeline.beginLocalResume(engine, baseline)!!
            val sample = PlayerState(positionMs = 1_800_000L, durationMs = DURATION)
            assertTrue(f.timeline.acknowledgeLocalResume(ticket, engine, OWNER, sample,
                sample.positionMs, sample.durationMs, sample.isBuffering))
            f.timeline.local(1_805_000L, DURATION)
            f.start() // explicit retry has not received its own matching playable status
            f.coordinator.retire(false)
            assertEquals(1_805_000L, f.last()!!.positionMs)
            f.timeline.finish(1_806_000L, DURATION)
            f.end(); advanceUntilIdle()
            assertEquals(1_806_000L to DURATION, f.final.single())
        }
    }

    private class Fixture(scope: CoroutineScope, tv: Boolean, duration: Long = DURATION) {
        val owner = PlaybackOwnerToken()
        var admitted = true
        var watched = false
        val final = mutableListOf<Pair<Long, Long>>()
        val emitted = mutableListOf<PlayerProgressSnapshot>()
        val reports = mutableListOf<Pair<Long, Long>>()
        val playable = Playable("https://media.example/movie.mp4", "Movie", expectedDurationMs = duration)
        private val lifecycle = PlaybackSessionLifecycle(scope,
            beginSession = { _, _ -> PlaybackSessionToken(1L) },
            reportSession = { _, pos, dur -> reports += pos to dur },
            endSession = { _, pos, dur ->
                final += pos to dur
                watched = dur > 0L && pos.toDouble() / dur >= 0.90
                null
            }, nanoClock = { 0L }) // Report throttling cannot conceal or substitute the final transaction.
        private val handle = lifecycle.newHandle()
        private val phone = if (!tv) PlaybackProgressCache(lifecycle, handle) else null
        private val television = if (tv) TvPlaybackHistorySession(PlayerEpisodeHistoryIdentity(playable), lifecycle, null) else null
        val timeline = PlayerProgressTimeline(OWNER, owner, { admitted },
            { pos, dur -> canReportPlayerProgress(playable, pos, dur) },
            { point -> emitted += point; phone?.report(point) ?: television!!.report(point) })
        val coordinator = CastSessionCoordinator(validProgress = { pos, dur -> canReportPlayerProgress(playable, pos, dur) }) {
            timeline.remote(it.point, it.remoteActive, it.resumePositionMs)
        }
        val session = Any(); val client = Any()
        init { coordinator.select(OWNER) }
        fun begin() { if (phone != null) lifecycle.begin(handle) else television!!.begin() }
        fun end() { if (phone != null) phone.end() else television!!.end() }
        fun last(): PlayerProgressSnapshot? = phone?.snapshot ?: television?.lastProgress
        fun start() {
            check(coordinator.chooseRoute(OWNER, "receiver", 0L))
            coordinator.starting(session, "receiver", 1L)
            check(coordinator.begin(coordinator.started(session, client, "receiver", 2L, session)!!, "load", 3L, "https://receiver.invalid/file"))
        }
        fun status(position: Long, duration: Long = DURATION, paused: Boolean = false) {
            val binding = coordinator.binding ?: return
            coordinator.freshStatus(binding, CastSessionCoordinator.Status("load", position, duration,
                playing = !paused, paused = paused, buffering = false, supportsPause = true, supportsSeek = true), 50L)
        }
    }
    companion object { private const val OWNER = "mounted-title"; private const val DURATION = 7_200_000L }
}
