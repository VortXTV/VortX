package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.integrations.PlaybackScrobbler
import com.vortx.android.integrations.TrackerCall
import com.vortx.android.integrations.TrackerRoute
import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerTrackerTimingTest {
    private val movie = Playable("https://fixture.invalid/movie", "Movie")
    private val resume = PlayerState(positionMs = 850_000L, durationMs = 1_000_000L,
        startupEvidence = PlaybackStartupEvidence.AWAITING)

    @Test fun backingOutOfAnUnstartedResumeNeverConfirmsAWatch() {
        for (startup in listOf(PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.UNAVAILABLE))
            for (buffering in listOf(false, true)) {
                val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {})
                timeline.exit(resume.copy(startupEvidence = startup, isBuffering = buffering), movie, viewerExit = true)
                timeline.close()
                assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
            }
    }

    private inner class Session(scope: CoroutineScope) {
        val calls = mutableListOf<TrackerCall>()
        val original = PlayerPlaybackSessionKey(1, movie, 0)
        var key = original
        var engineMatches = true
        var admitted = true
        var current = resume
        val owner = PlaybackOwnerToken()
        val timeline = PlayerProgressTimeline("mount", owner, { admitted },
            { position, duration -> canReportPlayerProgress(movie, position, duration) }, {},
            mountedState = { current.takeIf { original.ownsPlaybackReceipt(key, engineMatches) } })
        private val route = TrackerRoute({ true }) { action, _, permit ->
            if (permit.approve() && permit()) calls += action
            201
        }
        val tracker = lazy { PlaybackScrobbler(scope, MediaRef(false, tmdb = 7), route, route) }
        fun tick(observed: PlayerState = current) = timeline.updateTracker(observed, tracker)
        fun back(observed: PlayerState = current) {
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

    @Test fun remoteProgressRemainsAuthoritativeBeforeLocalStartup() {
        val timeline = PlayerProgressTimeline("mount", PlaybackOwnerToken(), { true }, { _, _ -> true }, {})
        timeline.remote(CastConfirmedProgress("mount", 440_000L, 1_000_000L), true, null)
        timeline.exit(resume, movie, viewerExit = true)
        timeline.close()
        assertEquals(44.0, requireNotNull(timeline.scrobbleStopProgress(false)), 0.0)
    }
}
