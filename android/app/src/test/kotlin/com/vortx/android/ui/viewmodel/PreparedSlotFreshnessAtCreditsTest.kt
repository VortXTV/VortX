package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.SourcePreparationAdoption
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.NextEpisodePreloadPolicy
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Characterization, not a behavior change: does an end-of-file advance find the prepared slot inside its 120 s
 * freshness window? This replays the shells' per-second tick (warmFailed when the slot went stale, then
 * evaluate, then prepare) against the real policy and slot on a 45 minute episode. The value prepared at the 50%
 * commit always expires long before the end; the one near-credits attempt at 100 s remaining re-prepares it, so
 * at 1x the advance finds a value about 100 s old minus the preparation time. It goes stale when the viewer
 * pauses for roughly 20 s or more inside the last 100 s (less on phone, whose Up Next countdown adds 6 s), and
 * the policy cannot reopen a second near-credits attempt, so that advance resolves cold.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class PreparedSlotFreshnessAtCreditsTest {
    private class TimedPreparation(private val selectionAfterMs: Long) : SourcePreparation {
        override val owner = ContinueWatchingOwner("native", "account", "profile", true, 1)
        private val source = StreamSource("prepared", "Aggregator", "Prepared 1080p", url = "https://fixture.invalid/next")
        override val groups = listOf(StreamGroup("Aggregator", listOf(source)))
        private var current = true
        override fun isCurrent() = current
        override fun updates(): Flow<StreamLoadUpdate> = flow {
            emit(StreamLoadUpdate(emptyList(), 0, 1, terminal = false, selectionReady = false))
            delay(selectionAfterMs)
            emit(StreamLoadUpdate(groups, 1, 1, terminal = true))
        }
        override suspend fun resolve(source: StreamSource): Result<Playable> =
            Result.success(Playable("https://fixture.invalid/next", "Prepared"))
        override fun adopt(): SourcePreparationAdoption? = null
        override fun close() { current = false }
    }

    private data class Outcome(
        val readyAtRemainingMs: List<Long>,
        val freshAtEnd: Boolean,
        val freshAfterUpNextCountdown: Boolean,
        val reopenedAfterEnd: Boolean,
    )

    private fun TestScope.replay(
        durationMs: Long = EPISODE_MS,
        preparationMs: Long = 5_000L,
        attemptTimeoutMs: Long = NextEpisodePreloadPolicy.ATTEMPT_TIMEOUT_MS,
        pauseAtRemainingMs: Long? = null,
        pauseMs: Long = 0L,
    ): Outcome {
        val slot = PreparedEpisodeSlot<Unit>(isAuthorityCurrent = { true }, nowMs = { testScheduler.currentTime })
        val policy = NextEpisodePreloadPolicy()
        val target = NextEpisodePreloadPolicy.Target(EPISODE, 1L)
        val readyAtRemaining = mutableListOf<Long>()
        var position = 0L
        var pauseLeft = 0L
        var paused = false
        while (position < durationMs) {
            if (policy.isReady(target) && !slot.hasReady(EPISODE)) policy.warmFailed(target)
            policy.evaluate(target, position, durationMs, testScheduler.currentTime, attemptTimeoutMs)?.let { attempt ->
                launch {
                    val ok = slot.prepare(slot.begin(Unit), EPISODE, TimedPreparation(preparationMs),
                        choose = { it.first().streams.first() }, timeoutMs = attemptTimeoutMs,
                        selectionTimeoutMs = NextEpisodePreloadPolicy.selectionWindowMs(attemptTimeoutMs))
                    if (policy.complete(attempt, ok, testScheduler.currentTime) == NextEpisodePreloadPolicy.Completion.READY) {
                        readyAtRemaining += durationMs - position
                    }
                }
            }
            advanceTimeBy(TICK_MS)
            runCurrent()
            if (!paused && pauseAtRemainingMs != null && durationMs - position <= pauseAtRemainingMs) {
                paused = true
                pauseLeft = pauseMs
            }
            if (pauseLeft > 0L) pauseLeft -= TICK_MS else position += TICK_MS
        }
        val freshAtEnd = slot.hasReady(EPISODE)
        advanceTimeBy(UP_NEXT_COUNTDOWN_MS)
        runCurrent()
        val afterCountdown = freshAtEnd && slot.hasReady(EPISODE)
        val reopened = policy.isReady(target) && !afterCountdown && policy.warmFailed(target)
        return Outcome(readyAtRemaining, freshAtEnd, afterCountdown, reopened)
    }

    @Test
    fun atOneTimesSpeedTheNearCreditsAttemptLeavesAFreshValueForTheEndOfFileAdvance() = runTest {
        val outcome = replay()
        assertEquals("the 50% value, then the near-credits re-preparation", 2, outcome.readyAtRemainingMs.size)
        assertTrue("the 50% value is far older than 120 s at the end", outcome.readyAtRemainingMs.first() > 1_000_000L)
        assertTrue("the second value is under 100 s old at the end", outcome.readyAtRemainingMs.last() <= 100_000L)
        assertTrue(outcome.freshAtEnd)
        assertTrue("TV hands off at once; phone counts down 6 s", outcome.freshAfterUpNextCountdown)
    }

    @Test
    fun aWantedAddonSettlingAtTwentySecondsStillEndsFreshAtTheEnd() = runTest {
        val outcome = replay(preparationMs = 20_000L, attemptTimeoutMs = NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS)
        assertEquals(2, outcome.readyAtRemainingMs.size)
        assertTrue(outcome.freshAtEnd)
        assertTrue(outcome.freshAfterUpNextCountdown)
    }

    @Test
    fun aShortPauseInTheCreditsStaysFreshOnBothShells() = runTest {
        val outcome = replay(pauseAtRemainingMs = 60_000L, pauseMs = 10_000L)
        assertTrue(outcome.freshAtEnd)
        assertTrue(outcome.freshAfterUpNextCountdown)
    }

    @Test
    fun aPauseOfTwentySecondsKeepsTvFreshButExpiresDuringThePhoneCountdown() = runTest {
        val outcome = replay(pauseAtRemainingMs = 60_000L, pauseMs = 20_000L)
        assertTrue(outcome.freshAtEnd)
        assertFalse(outcome.freshAfterUpNextCountdown)
        assertFalse("only one near-credits attempt exists: the advance resolves cold", outcome.reopenedAfterEnd)
    }

    @Test
    fun aPauseOfThirtySecondsInTheCreditsLeavesTheAdvanceCold() = runTest {
        val outcome = replay(pauseAtRemainingMs = 60_000L, pauseMs = 30_000L)
        assertFalse(outcome.freshAtEnd)
        assertFalse(outcome.freshAfterUpNextCountdown)
        assertFalse(outcome.reopenedAfterEnd)
    }

    private companion object {
        const val EPISODE = "episode-2"
        const val EPISODE_MS = 2_700_000L
        const val TICK_MS = 1_000L
        const val UP_NEXT_COUNTDOWN_MS = 6_000L
    }
}
