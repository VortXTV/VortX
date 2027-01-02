package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.cast.CastSessionCoordinator
import com.vortx.android.integrations.PlaybackScrobbler
import com.vortx.android.integrations.TrackerCall
import com.vortx.android.integrations.TrackerRoute
import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipTimeline
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerTrackerTimingTest {
    private val movie = Playable("https://fixture.invalid/movie", "Movie")
    private val resume = PlayerState(positionMs = 850_000L, durationMs = 1_000_000L,
        startupEvidence = PlaybackStartupEvidence.AWAITING)

    @Test fun aGrowingFileSavesEveryTickAndBackAndRetriesFromTheLastPresentedFrame() {
        for (start in listOf(0L, 300_000L)) {
            val source = movie.copy(startPositionMs = start, expectedDurationMs = 700_000L)
            val admitted = AdmittedPlayerPosition(source)
            val snapshots = mutableListOf<PlayerProgressSnapshot>()
            val engine = Any()
            var live = PlayerState(positionMs = start, durationMs = source.expectedDurationMs, durationEstimated = true,
                seekLoad = 2L, seekRevision = 3L, seekLandingMs = start,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            val timeline = PlayerProgressTimeline("file", PlaybackOwnerToken(), { true },
                { p, d -> canReportPlayerProgress(source, p, d) }, { snapshots += it }, { live }).also {
                it.episodeResume = source.openingResumeProtection()
            }
            timeline.resumeEpisode(live, engine) { error("the opening seek already landed") }
            for (elapsed in 5L..40L step 5) {
                live = live.copy(positionMs = start + elapsed * 1_000)
                assertTrue(live.canReportLocalProgress(source))
                timeline.local(live.positionMs, live.durationMs)
            }
            live = live.copy(positionMs = start + 42_000L)
            timeline.exit(live, source, viewerExit = true)
            assertEquals((5L..40L step 5).map { start + it * 1_000L } + (start + 42_000L),
                snapshots.map { it.positionMs })
            assertEquals(700_000L, snapshots.last().historyDurationMs)
            admitted.observe(live, false, false, null, timeline.episodeResume)
            for (cut in listOf(live.copy(hasError = true), live.copy(seekPending = true), live.copy(isBuffering = true),
                    live.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))) {
                admitted.observe(cut.copy(positionMs = 640_000L), false, false, null)
                assertEquals(start + 42_000L, admitted.positionMs)
            }
            live = live.copy(positionMs = 12_000L, seekRevision = 4L, seekLandingMs = 12_000L)
            admitted.observe(live, false, false, null)
            assertEquals(12_000L, admitted.positionMs)
        }
    }

    @Test fun theMovingRatioCannotBecomeAWatchedMarkAtBackOrAnEnd() {
        val source = movie.copy(expectedDurationMs = 0L)
        val live = PlayerState(positionMs = 42_000L, durationMs = 42_500L, durationEstimated = true,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val snapshots = mutableListOf<PlayerProgressSnapshot>()
        val timeline = PlayerProgressTimeline("file", PlaybackOwnerToken(), { true },
            { _, _ -> live.canReportLocalProgress(source) }, { snapshots += it }, { live })
        timeline.exit(live, source, viewerExit = true)
        assertEquals(42_000L, snapshots.single().positionMs)
        assertEquals(0L, snapshots.single().historyDurationMs)
        assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
        assertFalse(timeline.admitsEnd(live.copy(hasEnded = true)))
        assertFalse(live.copy(hasError = true).canOfferRecoveryNext(source, false, live.positionMs))
        assertFalse(live.canReportLocalProgress(source.copy(isLive = true)))
        assertFalse(live.canReportLocalProgress(source.copy(isTrailer = true)))
    }

    @Test fun theFinalPacketCanShortenAnEstimatedEndSeekWithoutCreditingTheDestination() {
        val intent = PlaybackIntentState(viewerIntentRevision = 3)
        val steps = ViewerEndSeek()
        val first = PlayerState(positionMs = 300_000L, durationMs = 977_000L, durationEstimated = true,
            seekLoad = 2L, seekRevision = 2L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val press = first.copy(seekRevision = 3L, seekPending = true, seekTargetMs = 690_000L)
        steps.issued(first, press, intent)
        val again = press.copy(seekRevision = 4L, seekTargetMs = 700_000L)
        steps.issued(press, again, intent)
        val end = again.copy(durationMs = 699_988L, durationEstimated = false, seekTargetMs = 699_988L,
            positionMs = 699_833L, hasEnded = true)
        assertTrue(steps.reached(end, end, intent))
        assertFalse(steps.reached(end, end.copy(seekRevision = 5), intent))
        assertFalse(steps.reached(end, end, intent.copy(userWantsPlay = false)))
        val timeline = PlayerProgressTimeline("file", PlaybackOwnerToken(), { true }, { _, _ -> true },
            { error("an unlanded destination must not be credited") }, { end }).also { it.viewerEndSeek = steps }
        assertTrue(timeline.admitsEnd(end))
        timeline.finishRequestedEnd(end)
        timeline.exit(end, movie, viewerExit = true)
    }

    @Test fun backingOutOfAnUnstartedResumeNeverConfirmsAWatch() {
        for (startup in listOf(PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.UNAVAILABLE))
            for (buffering in listOf(false, true)) {
                val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {})
                timeline.exit(resume.copy(startupEvidence = startup, isBuffering = buffering), movie, viewerExit = true)
                timeline.close()
                assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
            }
    }

    @Test fun backAndDisposalCannotCreditAPendingSeekOrReuseAnEarlierRebuffer() {
        for (engine in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.AUDIO_ONLY))
            for (buffering in listOf(false, true)) for (viewer in listOf(false, true)) {
                val before = resume.copy(positionMs = 960_000L, startupEvidence = engine)
                var live = before
                val history = mutableListOf<PlayerProgressSnapshot>()
                val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                    { history.add(it) }, mountedState = { live })
                timeline.observePresentation(before, rejected = false)
                live = before.copy(seekRevision = 1, seekPending = true, isBuffering = buffering)
                timeline.local(before.positionMs, before.durationMs)
                timeline.exit(before, movie, viewerExit = viewer)
                assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
                assertTrue(history.isEmpty())
                assertFalse(live.hasPlaybackReceipt())

                live = live.copy(seekPending = false, isBuffering = true)
                timeline.exit(before, movie, viewerExit = true)
                assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
                live = live.copy(positionMs = 300_000L, isBuffering = false)
                timeline.exit(before, movie, viewerExit = true)
                assertEquals(30.0, timeline.scrobbleStopProgress(false)!!, 0.001)
            }
    }

    @Test fun seekingIntoCreditsDoesNotCertifyTheOptimisticClock() {
        val live = resume.copy(positionMs = 960_000L, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            seekRevision = 2, seekPending = true)
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
            mountedState = { live })
        timeline.exit(live, movie, viewerExit = true)
        assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
    }

    private inner class Session(scope: CoroutineScope) {
        val calls = mutableListOf<TrackerCall>()
        val progress = mutableListOf<Pair<TrackerCall, Int>>()
        val original = PlayerPlaybackSessionKey(1, movie, 0)
        var key = original
        var engineMatches = true
        var admitted = true
        var current = resume
        val owner = PlaybackOwnerToken()
        val timeline = PlayerProgressTimeline("mount", owner, { admitted },
            { position, duration -> canReportPlayerProgress(movie, position, duration) }, {},
            mountedState = { current.takeIf { original.ownsPlaybackReceipt(key, engineMatches) } })
        private val route = TrackerRoute({ true }) { action, body, permit ->
            if (permit.approve() && permit()) {
                calls += action
                if (action != TrackerCall.HISTORY) progress += action to JSONObject(body).getInt("progress")
            }
            201
        }
        val tracker = lazy { PlaybackScrobbler(scope, MediaRef(false, tmdb = 7), route, route) }
        init { timeline.tracker = tracker }
        fun tick(observed: PlayerState = current) {
            timeline.observePresentation(observed, rejected = !admitted)
            timeline.updateTracker()
        }
        val receiver = Any()
        private val client = Any()
        val cast = CastSessionCoordinator { timeline.remote(it.point, it.remoteActive, it.resumePositionMs) }
        fun connect() {
            cast.select("mount")
            check(cast.chooseRoute("mount", "tv", 0))
            cast.starting(receiver, "tv", 1)
            val ticket = requireNotNull(cast.started(receiver, client, "tv", 2, receiver))
            check(cast.begin(ticket, "load", 3, "https://fixture.invalid/cast"))
        }
        fun status(percent: Int, playing: Boolean = true, buffering: Boolean = false, receipt: String = "load") {
            cast.freshStatus(requireNotNull(cast.binding), CastSessionCoordinator.Status(
                receipt, percent * 10_000L, 1_000_000L, playing, !playing, buffering), 6)
        }
        fun back(observed: PlayerState = current) {
            cast.leavePlayer("mount")
            timeline.exit(observed, movie, viewerExit = true)
            timeline.close()
            if (tracker.isInitialized()) tracker.value.stop(timeline.scrobbleStopPoint(false))
        }
    }

    @Test fun durationAndIntentCannotOpenEitherTrackerBeforeStartup() {
        val session = runBlocking {
            Session(this).apply {
                for (state in listOf(resume, resume.copy(isBuffering = true),
                    resume.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE))) {
                    current = state
                    tick()
                    tick(state.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME))
                }
                back()
            }
        }
        assertFalse(session.tracker.isInitialized())
        assertTrue(session.calls.isEmpty())
    }

    @Test fun sameDurationStartsOnceOnReceiptAndHonoursPauseResumeAndStop() {
        for (receipt in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.AUDIO_ONLY,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT)) {
            val session = runBlocking {
                Session(this).apply {
                    tick()
                    val ready = resume.copy(startupEvidence = receipt)
                    for (held in listOf(ready.copy(isPaused = true), ready.copy(hasError = true),
                        ready.copy(isBuffering = true), ready.copy(hasEnded = true),
                        ready.copy(engineFallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED),
                        ready.copy(durationMs = 1_000L))) {
                        current = held
                        tick()
                    }
                    assertFalse(tracker.isInitialized())
                    current = ready
                    admitted = false
                    tick()
                    assertFalse(tracker.isInitialized())
                    admitted = true
                    tick()
                    tick()
                    current = ready.copy(isPaused = true)
                    tick()
                    current = ready
                    tick()
                    back()
                    tick()
                }
            }
            assertEquals(listOf(TrackerCall.START, TrackerCall.PAUSE, TrackerCall.START, TrackerCall.STOP),
                session.calls.filter { it != TrackerCall.HISTORY })
            assertEquals(1, session.calls.count { it == TrackerCall.HISTORY })
        }
    }

    @Test fun staleReceiptCannotStartOrPromoteAfterAnEngineOrSourceChange() {
        val previous = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val replacements = listOf<Session.() -> Unit>(
            { key = original.copy(revision = 1) }, { key = original.copy(outerSessionId = 2) },
            { key = original.copy(playable = movie.copy()) }, { engineMatches = false },
            { current = resume }, { owner.retire() },
        )
        for (replace in replacements) for (alreadyStarted in listOf(false, true)) {
            val session = runBlocking {
                Session(this).apply {
                    current = previous
                    if (alreadyStarted) tick()
                    replace()
                    tick(previous)
                    back(previous)
                }
            }
            val expected = if (alreadyStarted && session.owner.isActive) listOf(TrackerCall.START, TrackerCall.STOP)
                else if (alreadyStarted) listOf(TrackerCall.START) else emptyList()
            assertEquals(expected, session.calls)
            assertTrue(session.timeline.scrobbleStopProgress(false) in listOf(null, 0.0))
        }
    }

    @Test fun receiverCanStartBeforeTheLocalEngineAndKeepsItsOwnPosition() {
        val s = runBlocking {
            Session(this).apply {
                tick()
                connect()
                status(90, receipt = "unrelated")
                status(90, buffering = true)
                status(40, playing = false)
                assertFalse(tracker.isInitialized())
                status(44)
                status(44)
                status(45, playing = false)
                status(45, playing = false)
                status(46)
                status(85)
                status(99, playing = false, buffering = true)
                back()
                back()
            }
        }
        assertEquals(listOf(TrackerCall.START to 44, TrackerCall.PAUSE to 45, TrackerCall.START to 46,
            TrackerCall.STOP to 85), s.progress)
        assertEquals(1, s.calls.count { it == TrackerCall.HISTORY })
    }

    @Test fun unadmittedOrPausedOnlyReceiverNeverOpensTheTracker() {
        for (change in listOf<Session.() -> Unit>({ owner.retire() }, { engineMatches = false },
            { key = original.copy(revision = 1) }, { admitted = false }, { status(90, playing = false) })) {
            val s = runBlocking {
                Session(this).apply {
                    tick()
                    connect()
                    change()
                    if (cast.point == null) status(85)
                    back()
                }
            }
            assertFalse(s.tracker.isInitialized())
            assertTrue(s.calls.isEmpty())
        }
    }

    @Test fun handbackNeverRestartsAtTheOldLocalPositionAndWakesOnAcknowledgement() {
        for (paused in listOf(false, true)) for (acknowledge in listOf(false, true)) {
            val s = runBlocking {
                Session(this).apply {
                    current = resume.copy(positionMs = 100_000L,
                        startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
                    tick()
                    connect()
                    status(11)
                    current = current.copy(isPaused = true)
                    tick()
                    status(85, playing = !paused)
                    cast.ended(receiver)
                    val engine = Any()
                    val ticket = requireNotNull(timeline.beginLocalResume(engine, current))
                    current = current.copy(isPaused = false)
                    tick()
                    fun accept() = timeline.acknowledgeLocalResume(ticket, engine, "mount", current,
                        current.positionMs, current.durationMs, current.isBuffering)
                    assertFalse(accept())
                    if (acknowledge) {
                        current = current.copy(positionMs = 850_000L)
                        assertTrue(accept())
                    }
                    back()
                }
            }
            val expected = mutableListOf(TrackerCall.START to 10)
            if (paused) {
                expected += TrackerCall.PAUSE to 85
                if (acknowledge) expected += TrackerCall.START to 85
            }
            expected += TrackerCall.STOP to 85
            assertEquals("paused=$paused ack=$acknowledge", expected, s.progress)
            assertEquals(1, s.calls.count { it == TrackerCall.HISTORY })
        }
    }

    @Test fun relativeStepsAcrossTheEndKeepTheViewerButDoNotInventPlayback() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        val terminal = intent.copy(sourceTerminal = true)
        fun forward(from: PlayerState) = from.copy(seekRevision = from.seekRevision + 1, seekPending = true,
            seekTargetMs = from.followUpSeekMs(10_000) ?: boundedSeekBy(from.positionMs, 10_000, from.durationMs))
        for (proof in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) {
            val steps = ViewerEndSeek()
            val start = resume.copy(positionMs = 160_000L, durationMs = 185_000L, startupEvidence = proof, seekLoad = 4L)
            val first = forward(start)
            val second = forward(first)
            val third = forward(second)
            val end = third.copy(hasEnded = true)
            assertEquals(185_000L, end.seekTargetMs)
            // Intermediate commands are not receipts and cannot navigate on their own.
            steps.issued(second, third, intent)
            assertFalse(steps.reached(end, end, terminal))
            steps.issued(start, first, intent)
            steps.issued(first, second, intent)
            val short = second.copy(hasEnded = true)
            assertFalse(steps.reached(short, short, terminal))
            steps.issued(second, third, intent)
            assertTrue(steps.reached(end, end, terminal))
            assertFalse(steps.reached(short, short, terminal))
            assertFalse(end.hasPlaybackReceipt())
            assertFalse(steps.reached(end, end.copy(seekLoad = 7), terminal))
            // Changing the viewer intent or the outstanding destination breaks the chain.
            for (stale in listOf(first.copy(seekLoad = 9), first.copy(seekRevision = 7),
                first.copy(seekTargetMs = 180_000), first.copy(hasError = true), first.copy(hasEnded = true))) {
                steps.issued(start, first, intent)
                val next = forward(stale).copy(seekTargetMs = 185_000L)
                steps.issued(stale, next, intent)
                val staleEnd = next.copy(hasEnded = true)
                assertFalse(steps.reached(staleEnd, staleEnd, terminal))
            }
            steps.issued(start, first, intent.copy(viewerIntentRevision = 7))
            steps.issued(first, second, intent)
            steps.issued(second, third, intent)
            assertFalse(steps.reached(end, end, terminal))
        }
    }

    @Test fun aSettledFirstStepAndPlayingFromOutsideTheLastThreeSecondsBothReachTheNextEpisode() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        for (proof in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) {
            val steps = ViewerEndSeek()
            val start = resume.copy(positionMs = 170_000L, durationMs = 185_000L, startupEvidence = proof, seekLoad = 4L)
            val pending = start.copy(seekRevision = 1, seekPending = true, seekTargetMs = 180_000)
            steps.issued(start, pending, intent)
            val landed = pending.copy(seekPending = false, seekLandingMs = 180_000L, positionMs = 180_400L)
            val second = landed.copy(seekRevision = 2, seekPending = true,
                seekTargetMs = boundedSeekBy(landed.positionMs, 10_000, landed.durationMs))
            steps.issued(landed, second, intent)
            val end = second.copy(hasEnded = true)
            assertTrue(steps.reached(end, end, intent.copy(sourceTerminal = true)))

            val near = pending.copy(seekTargetMs = 181_999L)
            steps.issued(start.copy(positionMs = 172_000L), near, intent)
            val final = near.copy(seekPending = false, seekLandingMs = 181_999L, positionMs = 184_500L, hasEnded = true)
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                {}, mountedState = { final })
            assertTrue(timeline.admitsEnd(final))
            assertTrue(final.stillEnded(final))
            assertFalse(isJunkPlayerEof(final.positionMs, final.durationMs, movie))
            assertFalse(steps.reached(final, final, intent.copy(sourceTerminal = true)))
        }
    }

    @Test fun aJumpToNextCountsOnlyThePointAlreadySeenFromNinetyFivePercent() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        for (proof in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) for (start in listOf(30_000L, 949_999L, 950_000L, 960_000L))
        for (landed in listOf(false, true)) {
            val steps = ViewerEndSeek()
            val before = resume.copy(startupEvidence = proof, positionMs = start, seekLoad = 3L, seekRevision = 1L)
            val first = before.copy(seekPending = true, seekTargetMs = 990_000L, seekRevision = 2L)
            steps.issued(before, first, intent)
            val middle = if (landed) first.copy(seekPending = false, positionMs = 990_000L, seekLandingMs = 990_000L) else first
            steps.observe(middle)
            val last = first.copy(seekRevision = 3L, seekTargetMs = before.durationMs)
            steps.issued(middle, last, intent)
            val end = last.copy(hasEnded = true)
            assertTrue(steps.reached(end, end, intent))
            var live = end.copy(seekLoad = 4L)
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { writes += it }, mountedState = { live }).also { it.viewerEndSeek = steps }
            timeline.finishRequestedEnd(end)
            live = end
            timeline.protectStory(before.durationMs, 995.0)
            timeline.finishRequestedEnd(end)
            assertTrue(writes.isEmpty())
            timeline.protectStory(before.durationMs, 900.0)
            timeline.finishRequestedEnd(end)
            timeline.finishRequestedEnd(end)
            if (start >= 950_000L) assertEquals(listOf(PlayerProgressSnapshot("mount", start, before.durationMs)), writes)
            else assertTrue(writes.isEmpty())
        }
    }

    @Test fun pauseAndPlayBetweenEndSeeksDoNotTurnTheFirstLandingIntoWatchedTime() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        val resumed = intent.copy(viewerIntentRevision = 10L)
        for (proof in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) {
            val steps = ViewerEndSeek()
            val before = resume.copy(startupEvidence = proof, positionMs = 30_000L, seekLoad = 3L, seekRevision = 1L)
            val first = before.copy(seekPending = true, seekTargetMs = 998_000L, seekRevision = 2L)
            steps.issued(before, first, intent)
            val middle = first.copy(seekPending = false, positionMs = 998_000L, seekLandingMs = 998_000L)
            steps.observe(middle.copy(isPaused = true))
            steps.observe(middle)
            assertTrue(steps.holdsProgress(middle))
            val last = first.copy(seekRevision = 3L, seekTargetMs = before.durationMs)
            steps.issued(middle, last, resumed)
            val end = last.copy(hasEnded = true)
            assertFalse(steps.reached(end, end, intent))
            assertTrue(steps.reached(end, end, resumed))
            assertEquals(null, steps.playedBeforeJump(end))
        }
    }

    @Test fun onlyTheViewerCommandToDurationMayNavigateFromAnUnsettledClockAtActualEof() {
        for (proof in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) {
            val command = ViewerEndSeek()
            val before = resume.copy(positionMs = 12_000L, startupEvidence = proof, seekLoad = 4L, seekRevision = 4L)
            val pending = before.copy(seekPending = true, seekRevision = 5L, seekTargetMs = before.durationMs)
            val end = pending.copy(hasEnded = true)
            val intent = PlaybackIntentState(viewerIntentRevision = 8L)
            val terminal = intent.copy(sourceTerminal = true)
            assertFalse(command.reached(end, end, terminal))
            command.issued(before, pending, intent)
            assertFalse(command.reached(pending, pending, intent))
            assertTrue(isJunkPlayerEof(end.positionMs, end.durationMs, movie))
            assertTrue(command.reached(end, end, terminal))
            assertFalse(command.reached(end, end, terminal.copy(userWantsPlay = false)))
            assertFalse(command.reached(end, end, terminal.copy(viewerIntentRevision = 10L)))
            assertFalse(command.reached(end, end, terminal.copy(blockers = setOf(PlaybackBlocker.BACKGROUND))))
            assertFalse(command.reached(end, end.copy(durationMs = end.durationMs + 1), terminal))
            for (stale in listOf(end.copy(hasError = true), end.copy(hasEnded = false), end.copy(seekLoad = 6),
                end.copy(durationMs = end.durationMs + 3_001), end.copy(seekRevision = 6), end.copy(seekTargetMs = 900_000L),
                end.copy(seekPending = false, seekTargetMs = null))) {
                assertFalse(command.reached(end, stale, terminal))
                assertFalse(command.reached(stale, stale, terminal))
            }
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { writes += it }, mountedState = { end })
            assertTrue(timeline.admitsEnd(end))
            timeline.exit(end, movie, viewerExit = true)
            assertTrue(writes.isEmpty())
            command.issued(pending, pending, intent)
            assertTrue(command.reached(end, end, terminal))
            val landed = pending.copy(seekPending = false, seekLandingMs = pending.durationMs,
                positionMs = pending.durationMs)
            command.issued(landed, landed, intent)
            assertTrue(command.holdsProgress(landed))
            assertTrue(command.reached(landed.copy(hasEnded = true), landed.copy(hasEnded = true), terminal))
            command.issued(before, before, intent) // An unrelated revision is never our active request.
            assertFalse(command.reached(end, end, terminal))
            command.issued(before, pending.copy(seekTargetMs = before.durationMs - 1), intent)
            assertFalse(command.reached(end, end, terminal))
            command.issued(before.copy(startupEvidence = PlaybackStartupEvidence.AWAITING), pending, intent)
            assertFalse(command.reached(end, end, terminal))
        }
    }

    @Test fun anEndJumpSurvivesOnlyGrowthThatLeavesItsRequestedFrameInsideTheRealEndWindow() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        val terminal = intent.copy(sourceTerminal = true)
        for (engine in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) for (onIssue in listOf(false, true))
            for (landed in listOf(false, true)) for (growth in listOf(1L, 30L, 90L, 3_000L, 3_001L, -1L)) {
                val before = resume.copy(positionMs = 12_000L, startupEvidence = engine, seekLoad = 4L, seekRevision = 4L)
                val target = before.durationMs
                val actual = before.durationMs + growth
                val pending = before.copy(seekPending = true, seekTargetMs = target, seekRevision = 5L,
                    durationMs = if (onIssue) actual else before.durationMs)
                val command = ViewerEndSeek()
                command.issued(before, pending, intent)
                val end = pending.copy(durationMs = actual, hasEnded = true, seekPending = !landed,
                    seekTargetMs = target.takeUnless { landed }, seekLandingMs = target.takeIf { landed },
                    positionMs = if (landed) target else before.positionMs)
                val accepted = growth in 1L..3_000L
                assertEquals(accepted, command.reached(end, end, terminal))
                assertFalse(command.reached(end, end.copy(durationMs = actual + 1L), terminal))
                assertFalse(command.reached(end, end.copy(seekLoad = 5L), terminal))
                assertFalse(command.reached(end, end.copy(seekRevision = 6L), terminal))
                assertFalse(command.reached(end, end, terminal.copy(userWantsPlay = false)))
                if (accepted) {
                    val writes = mutableListOf<PlayerProgressSnapshot>()
                    val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                        { writes += it }, mountedState = { end }).also { it.viewerEndSeek = command }
                    assertTrue(timeline.admitsEnd(end))
                    timeline.finish(end.positionMs, end.durationMs)
                    timeline.exit(end, movie)
                    assertTrue(writes.isEmpty())
                }
            }
        val before = resume.copy(positionMs = 12_000L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val jump = before.copy(seekPending = true, seekTargetMs = before.durationMs - 2_999L, seekRevision = 1L)
        val command = ViewerEndSeek()
        command.issued(before, jump, intent)
        val end = jump.copy(durationMs = before.durationMs + 2L, hasEnded = true)
        assertFalse(command.reached(end, end, terminal))
    }

    @Test fun aRealEndInTheLastThreeSecondsMayAdvanceWithoutCreditingPendingOrSettledViewerJumps() {
        val intent = PlaybackIntentState(viewerIntentRevision = 8L)
        val terminal = intent.copy(sourceTerminal = true)
        for (engine in listOf(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) for (settled in listOf(false, true))
            for (remaining in listOf(0L, 100L, 500L, 1_000L, 2_000L, 3_000L)) {
                val command = ViewerEndSeek()
                val before = resume.copy(positionMs = 12_000L, startupEvidence = engine, seekLoad = 4, seekRevision = 4)
                val target = before.durationMs - remaining
                var live = before.copy(seekPending = true, seekRevision = 5, seekTargetMs = target)
                val writes = mutableListOf<PlayerProgressSnapshot>()
                val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                    { writes += it }, mountedState = { live }).also { it.viewerEndSeek = command }
                command.issued(before, live, intent)
                command.observe(live)
                if (settled) {
                    live = live.copy(seekPending = false, positionMs = target, seekLandingMs = target,
                        seekTargetMs = target.takeIf { engine == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME })
                    command.observe(live)
                    live = live.copy(positionMs = before.durationMs)
                    command.observe(live)
                    assertTrue(command.holdsProgress(live))
                    timeline.local(live.positionMs, live.durationMs)
                    timeline.exit(live, movie, viewerExit = true)
                }
                assertFalse(timeline.admitsEnd(live))
                live = live.copy(hasEnded = true)
                command.observe(live)
                assertTrue(timeline.admitsEnd(live))
                assertTrue(command.reached(live, live, terminal))
                assertFalse(command.reached(live, live.copy(seekRevision = 6), terminal))
                assertFalse(command.reached(live, live.copy(seekLoad = 9), terminal))
                assertFalse(command.reached(live, live.copy(durationMs = live.durationMs + 1), terminal))
                assertFalse(command.reached(live, live, terminal.copy(userWantsPlay = false)))
                timeline.finish(live.positionMs, live.durationMs)
                timeline.exit(live, movie)
                assertTrue(writes.isEmpty())
                assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
            }
    }

    @Test fun aRealPlayingPictureAfterEitherDirectionRestoresOrdinaryCompletion() {
        val intent = PlaybackIntentState()
        for (from in listOf(12_000L, 999_800L)) {
            val before = resume.copy(positionMs = from, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
                seekRevision = 2, seekLoad = 2)
            val steps = ViewerEndSeek()
            var live = before.copy(seekPending = true, seekRevision = 3, seekTargetMs = 999_000L)
            steps.issued(before, live, intent)
            // A keyframe seek lands early enough to play five seconds before the actual end.
            live = live.copy(positionMs = 994_000L, seekTargetMs = null, seekPending = false, seekLandingMs = 994_000L)
            steps.observe(live)
            steps.observe(live.copy(positionMs = 999_050L, isBuffering = true))
            steps.observe(live.copy(positionMs = 999_050L, isPaused = true))
            steps.observe(live.copy(positionMs = 998_999L))
            assertTrue(steps.holdsProgress(live))
            live = live.copy(positionMs = 999_000L)
            steps.observe(live)
            assertFalse(steps.holdsProgress(live))
            live = live.copy(hasEnded = true, positionMs = live.durationMs)
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { writes += it }, mountedState = { live }).also { it.viewerEndSeek = steps }
            assertTrue(timeline.admitsEnd(live))
            assertFalse(steps.reached(live, live, intent))
            timeline.finish(live.positionMs, live.durationMs)
            assertEquals(live.durationMs, writes.single().historyDurationMs)
        }
    }

    @Test fun anAlreadySettledViewerCommandStaysBoundToItsCurrentEnd() {
        val intent = PlaybackIntentState()
        val before = resume.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val landed = before.copy(positionMs = 999_990L, seekRevision = 1, seekLandingMs = 999_990L)
        val command = ViewerEndSeek()
        command.issued(before, landed, intent)
        val end = landed.copy(hasEnded = true)
        assertTrue(command.reached(end, end, intent))
        assertFalse(command.reached(end, end.copy(seekLandingMs = null), intent))
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
            mountedState = { end }).also { it.viewerEndSeek = command }
        assertFalse(timeline.admitsEnd(end.copy(durationMs = end.durationMs - 1)))
        assertFalse(timeline.admitsEnd(end.copy(hasError = true)))
        assertTrue(timeline.admitsEnd(end))
    }

    @Test fun anUnownedOrEarlierPendingJumpCannotStandInForTheEnd() {
        val before = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val intent = PlaybackIntentState()
        for (remaining in listOf(100L, 1_001L, 3_000L, 3_001L)) {
            val end = before.copy(hasEnded = true, seekRevision = 1, seekPending = true, seekTargetMs = before.durationMs - remaining)
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
                mountedState = { end })
            assertFalse(timeline.admitsEnd(end))
            val command = ViewerEndSeek()
            command.issued(before, end.copy(hasEnded = false), intent)
            timeline.viewerEndSeek = command
            assertEquals(remaining <= 3_000L, timeline.admitsEnd(end))
            assertEquals(remaining <= 3_000L, command.reached(end, end, intent))
        }
    }

    @Test fun confirmedCreditsCommandCanNavigateWithoutUsingItsOldMpvClockAsAWatch() {
        val credits = SkipSegment(SkipSegment.Kind.CREDITS, 890.0, 1000.0)
        val before = resume.copy(positionMs = 900_000L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        var live = before.copy(hasEnded = true, seekPending = true, seekTargetMs = before.durationMs, seekRevision = 1)
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
            mountedState = { live })
        assertTrue(timeline.admitsEnd(live))
        val markers = SkipTimeline(listOf(credits), 0.0)
        assertTrue(isJunkPlayerEof(live.positionMs, live.durationMs, movie))
        assertFalse(timeline.completedCreditsSkip(live, markers, false))
        timeline.issuedSkip(before, live, credits)
        assertTrue(timeline.completedCreditsSkip(live, markers, false))
        assertFalse(timeline.completedCreditsSkip(live, markers, true))
        assertFalse(timeline.completedCreditsSkip(live, markers.copy(protectedUntil = 970.0), false))
        assertFalse(timeline.completedCreditsSkip(live, markers.copy(segments = emptyList()), false))
        live = live.copy(seekRevision = 2)
        assertFalse(timeline.completedCreditsSkip(live, markers, false))
        timeline.finish(live.positionMs, live.durationMs)
        assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
    }

    @Test fun seekingStraightToEndDoesNotCertifyTheRequestedTime() {
        var live = resume.copy(positionMs = 1_000_000L, hasEnded = true, seekRevision = 1, seekPending = true,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
            mountedState = { live })
        assertFalse(timeline.admitsEnd(live))
        live = live.copy(seekTargetMs = 300_000L)
        assertFalse(timeline.admitsEnd(live))
        live = live.copy(seekTargetMs = live.durationMs)
        assertTrue(timeline.admitsEnd(live))
        timeline.finish(live.positionMs, live.durationMs)
        assertEquals(0.0, timeline.scrobbleStopProgress(false)!!, 0.0)
        val ended = live.copy(seekPending = false)
        live = ended.copy(hasEnded = false, seekRevision = 2, positionMs = 300_000L)
        assertFalse(timeline.admitsEnd(ended))
        live = ended.copy(seekRevision = 2)
        assertFalse(timeline.admitsEnd(ended))
        assertTrue(timeline.admitsEnd(live))
        timeline.finish(live.positionMs, live.durationMs)
        assertEquals(100.0, timeline.scrobbleStopProgress(false)!!, 0.0)
    }

    @Test fun aViewerSeekSupersedesTheCastReturnOnlyAfterTheLocalClockSettles() {
        val s = runBlocking {
            Session(this).apply {
                current = resume.copy(positionMs = 100_000L, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
                connect()
                status(30)
                cast.ended(receiver)
                val engine = Any()
                val ticket = requireNotNull(timeline.beginLocalResume(engine, current))
                current = current.copy(positionMs = 300_000L, seekRevision = 1, seekPending = true)
                fun accept(sample: PlayerState) = timeline.acknowledgeLocalResume(ticket, engine, "mount", sample,
                    sample.positionMs, sample.durationMs, sample.isBuffering)
                ticket.issued(current)
                val first = current.copy(seekPending = false)
                assertFalse(accept(current))
                current = first.copy(positionMs = 600_000L)
                assertFalse(accept(current))
                current = current.copy(seekLoad = 2, seekRevision = 3)
                assertFalse(accept(current))
                current = first.copy(seekPending = true)
                current = current.copy(positionMs = 600_000L, seekRevision = 2)
                assertFalse(accept(current))
                current = current.copy(seekPending = false)
                assertFalse(accept(first))
                assertTrue(accept(current))
                timeline.local(current.positionMs, current.durationMs)
                back()
            }
        }
        assertEquals(60.0, s.timeline.scrobbleStopProgress(false)!!, 0.0)
    }

    @Test fun aHandbackStillUsesItsConfirmedLandingWhenPlaybackOutrunsTheCollector() {
        for (immediateExit in listOf(true, false)) runBlocking {
            Session(this).apply {
                current = resume.copy(positionMs = 100_000L, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
                connect()
                status(30)
                cast.ended(receiver)
                val engine = Any()
                val ticket = requireNotNull(timeline.beginLocalResume(engine, current))
                current = current.copy(positionMs = 300_000L, seekRevision = 1, seekPending = true, seekTargetMs = 300_000L)
                ticket.issued(current)
                current = current.copy(positionMs = 304_000L, seekPending = false, seekLandingMs = 302_100L)
                if (!immediateExit) assertTrue(timeline.acknowledgeLocalResume(ticket, engine, "mount", current,
                    current.positionMs, current.durationMs, current.isBuffering))
                back()
                assertEquals(30.4, timeline.scrobbleStopProgress(false)!!, 0.001)
            }
        }
    }

    @Test fun staleReceiverUpdatesCannotPromoteAnOutgoingTracker() {
        val s = runBlocking {
            Session(this).apply {
                tick()
                connect()
                status(11)
                key = original.copy(revision = 1)
                status(85)
                back()
            }
        }
        assertEquals(listOf(TrackerCall.START to 11, TrackerCall.STOP to 11), s.progress)
        assertFalse(TrackerCall.HISTORY in s.calls)
    }

    @Test fun matchingPositionBeforeLocalStartupStillKeepsTheConfirmedReceiverClock() {
        val s = runBlocking {
            Session(this).apply {
                tick()
                connect()
                status(85)
                cast.ended(receiver)
                val engine = Any()
                val ticket = requireNotNull(timeline.beginLocalResume(engine, current))
                current = current.copy(isPaused = true)
                assertFalse(timeline.acknowledgeLocalResume(ticket, engine, "mount", current,
                    current.positionMs, current.durationMs, current.isBuffering))
                back()
            }
        }
        assertEquals(listOf(TrackerCall.START to 85, TrackerCall.STOP to 85), s.progress)
        assertEquals(1, s.calls.count { it == TrackerCall.HISTORY })
    }

    @Test fun backDuringARebufferCanOnlyKeepTheExactPresentedReceipt() {
        val ready = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val waiting = ready.copy(isBuffering = true)
        for (last in listOf(waiting, waiting.copy(positionMs = 960_000), waiting.copy(durationMs = 990_000),
            waiting.copy(startupEvidence = PlaybackStartupEvidence.AWAITING), waiting.copy(hasError = true))) {
            val s = runBlocking {
                Session(this).apply {
                    current = ready
                    tick()
                    current = last
                    tick()
                    back()
                }
            }
            assertEquals(if (last == waiting) 85 else 0, s.progress.last().second)
            assertEquals(last == waiting, TrackerCall.HISTORY in s.calls)
        }
    }

    @Test fun remoteProgressRemainsAuthoritativeBeforeLocalStartup() {
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {})
        timeline.remote(CastConfirmedProgress("mount", 440_000L, 1_000_000L), true, null)
        timeline.exit(resume, movie, viewerExit = true)
        timeline.close()
        assertEquals(44.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
    }

    @Test fun exitingDuringAStoryKeepsTheRealResumePointUntilConfirmedEnd() {
        val samples = mutableListOf<PlayerProgressSnapshot>()
        val ready = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            positionMs = 960_000L, isBuffering = false)
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
            { samples.add(it) }, mountedState = { ready })
        timeline.protectStory(1_000_000L, Double.POSITIVE_INFINITY)
        timeline.exit(ready, movie, viewerExit = true)
        assertTrue(samples.last().resumeOnly)
        assertEquals(960_000L, samples.last().positionMs)
        assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
        timeline.finish(ready.positionMs, ready.durationMs)
        assertFalse(samples.last().resumeOnly)
        assertEquals(96.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
    }

    @Test fun storyProtectionCannotOutliveItsCutOrTheFinalStory() {
        for ((duration, until, held) in listOf(Triple(1_000_000L, 965.0, true),
                Triple(1_000_000L, 960.0, false), Triple(995_000L, 965.0, false))) {
            val samples = mutableListOf<PlayerProgressSnapshot>()
            val ready = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                positionMs = 960_000L, isBuffering = false)
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { samples.add(it) }, mountedState = { ready })
            timeline.protectStory(duration, until)
            timeline.exit(ready, movie, viewerExit = true)
            assertEquals(held, samples.last().resumeOnly)
        }
    }

    @Test fun castingBeforeTheLastSceneOnlyRecordsAResumePoint() {
        val samples = mutableListOf<PlayerProgressSnapshot>()
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
            { samples.add(it) })
        timeline.protectStory(1_000_000L, 970.0)
        timeline.remote(CastConfirmedProgress("mount", 960_000L, 1_000_000L), true, null)
        assertTrue(samples.last().resumeOnly)
        assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
        timeline.remote(CastConfirmedProgress("mount", 980_000L, 1_000_000L), true, null)
        assertFalse(samples.last().resumeOnly)
        assertEquals(98.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
    }

    @Test fun storyAtTheEndDoesNotDiscardEarlyTrackerResumePoints() {
        for (cast in listOf(true, false)) {
            val ready = resume.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                positionMs = 600_000L, isBuffering = false)
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {},
                mountedState = { ready })
            timeline.protectStory(1_000_000L, 970.0)
            if (cast) timeline.remote(CastConfirmedProgress("mount", 600_000L, 1_000_000L), true, null)
            else timeline.exit(ready, movie, viewerExit = true)
            assertEquals(60.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
        }
    }

    @Test fun anAdmittedReceiverCanRoundTheDurationButCannotMissTheStory() {
        for (receiverDuration in listOf(999_999L, 1_000_001L)) {
            val samples = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { samples.add(it) })
            timeline.protectStory(1_000_000L, 970.0)
            timeline.remote(CastConfirmedProgress("mount", 960_000L, receiverDuration), true, null)
            assertTrue(samples.single().resumeOnly)
            assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
            timeline.remote(CastConfirmedProgress("mount", 975_000L, receiverDuration), true, null)
            assertFalse(samples.last().resumeOnly)
            assertTrue(requireNotNull(timeline.scrobbleStopProgress(false)) > 97.0)
        }
    }
}
