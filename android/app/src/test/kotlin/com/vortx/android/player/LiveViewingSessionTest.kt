package com.vortx.android.player

import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PlaybackSessionToken
import com.vortx.android.model.Playable
import com.vortx.android.ui.tv.TvPlaybackHistorySession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.yield
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class LiveViewingSessionTest {
    private val confirmed = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
    private val utc = 20_000L * 86_400_000L

    @Test fun aForegroundClockFlushesOnPauseAndCloseAndNeverBridgesSuppressedSamples() = runTest {
        var count = 0L
        var visible = true
        val saved = mutableListOf<Long>()
        val stream = flow {
            for (step in 0..10) {
                count = step * 1_000L
                visible = step !in 5..7
                emit(confirmed.copy(positionMs = count, isPaused = step == 2))
            }
        }
        collectLiveViewing(stream, { visible }, { count }, { utc + count }) {
            saved += it.getValue(20_000L)
            true
        }
        assertEquals(4_000L, saved.sum())
        assertEquals(1_000L, saved.first())
    }

    @Test fun aRevokedOrFailedWriteCannotBeRetriedByAnotherTickOrByDisposal() = runTest {
        var step = 0L
        var writes = 0
        val stream = flow {
            repeat(50) {
                step = it * 1_000L
                emit(confirmed.copy(positionMs = step))
            }
        }
        collectLiveViewing(stream, { true }, { step }, { utc + step }) {
            writes++
            false
        }
        assertEquals(1, writes)
        assertTrue(step < 49_000)
    }

    @Test fun cancellationFlushesCompletedIntervalsOnlyOnceAndStillPropagates() = runTest {
        var step = 0L
        var saved = 0L
        val stream = flow {
            repeat(4) {
                step = it * 1_000L
                emit(confirmed.copy(positionMs = step))
            }
            throw CancellationException("end")
        }
        try {
            collectLiveViewing(stream, { true }, { step }, { utc + step }) {
                saved += it.values.sum()
                true
            }
            fail("Cancellation was swallowed")
        } catch (_: CancellationException) {
            assertEquals(3_000L, saved)
        }
    }

    private val station = Playable("https://example.invalid/live", "Live", isLive = true)

    @Test fun evenALiveRewindWindowWithAFeatureLengthDurationCannotEnterResumeHistory() {
        assertFalse(canReportPlayerProgress(station, 200_000, 3_600_000))
        assertTrue(canReportPlayerProgress(station.copy(isLive = false), 200_000, 3_600_000))
    }

    @Test fun tvNeverBeginsOrCompletesALiveHistorySessionEvenWithADuration() = runTest {
        val writes = mutableListOf<String>()
        val sessions = PlaybackSessionLifecycle(this,
            beginSession = { _, _ -> writes += "begin"; PlaybackSessionToken(1L) },
            reportSession = { _, _, _ -> writes += "report" },
            endSession = { _, _, _ -> writes += "end"; null })
        suspend fun play(file: Playable) {
            val host = TvPlaybackHistorySession(PlayerEpisodeHistoryIdentity(file), sessions, null)
            host.begin()
            yield()
            host.report(995_000L, 1_000_000L)
            yield()
            host.end()
            yield()
        }
        play(station)
        assertTrue(writes.isEmpty())
        play(station.copy(isLive = false))
        assertEquals(listOf("begin", "report", "end"), writes)
    }
}
