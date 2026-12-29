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

/** Replay both shells' progress ticks, including wall time while paused and the phone countdown. */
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
            if (pauseLeft > 0L) {
                // A sleeping device emits no progress ticks.
                advanceTimeBy(pauseLeft)
                runCurrent()
                pauseLeft = 0L
            }
            slot.retireExpiringSelection(EPISODE, position, durationMs)
            if (policy.isReady(target) && !slot.hasReady(EPISODE)) policy.warmFailed(target, testScheduler.currentTime)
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
            if (pauseLeft == 0L) position += TICK_MS
        }
        val freshAtEnd = slot.hasReady(EPISODE)
        advanceTimeBy(UP_NEXT_COUNTDOWN_MS)
        runCurrent()
        val afterCountdown = freshAtEnd && slot.hasReady(EPISODE)
        val reopened = policy.isReady(target) && !afterCountdown && policy.warmFailed(target, testScheduler.currentTime)
        return Outcome(readyAtRemaining, freshAtEnd, afterCountdown, reopened)
    }

    @Test
    fun suspendedDeviceDoesNotGrantExtraLifetimeToAnOldLink() = runTest {
        var elapsed = 500L
        val slot = PreparedEpisodeSlot<Unit>({ true }, nowMs = { 0L }, selectionNowMs = { elapsed })
        val ticket = slot.begin(Unit)
        assertTrue(slot.prepare(ticket, EPISODE, TimedPreparation(0L), { it.first().streams.first() }))
        elapsed += PreparedEpisodeSlot.FRESHNESS_MS - 1
        assertTrue(slot.hasReady(EPISODE))
        assertTrue(slot.peekSettled(EPISODE, 1L) == null)
        elapsed++
        assertFalse(slot.hasReady(EPISODE))
        assertFalse(slot.accepts(ticket))
        assertTrue(slot.claim(EPISODE) == null)
    }

    @Test
    fun atOneTimesSpeedTheFortyPercentValueStaysFreshThroughTheEndOfFileAdvance() = runTest {
        val outcome = replay()
        assertEquals("one value, prepared at 40 percent, lasts to the end", 1, outcome.readyAtRemainingMs.size)
        assertTrue("27 minutes before the end", outcome.readyAtRemainingMs.single() > 1_600_000L)
        assertTrue(outcome.freshAtEnd)
        assertTrue("TV hands off at once; phone counts down 6 s", outcome.freshAfterUpNextCountdown)
    }

    @Test
    fun anHourLongEpisodeReplacesItsExpiredValueInTheSixMinuteWindow() = runTest {
        val outcome = replay(durationMs = HOUR_MS)
        assertEquals("the 40 percent value, then the refresh near the credits", 2, outcome.readyAtRemainingMs.size)
        assertTrue("the 40 percent value is 36 minutes from the end", outcome.readyAtRemainingMs.first() > 2_100_000L)
        assertTrue("the 5s selection completes just inside the 6 min window $outcome",
            outcome.readyAtRemainingMs.last() in 353_000L..360_000L)
        assertTrue(outcome.freshAtEnd)
        assertTrue(outcome.freshAfterUpNextCountdown)
    }

    @Test
    fun anAboutToExpireSelectionIsReplacedBeforeSpendingTheOnlyVideoRead() = runTest {
        for (minutes in listOf(50L, 52L, 58L)) {
            val result = replay(durationMs = minutes * 60_000)
            assertEquals("minutes=$minutes: $result", 2, result.readyAtRemainingMs.size)
            assertEquals("minutes=$minutes: $result", 356_000L, result.readyAtRemainingMs.last())
            assertTrue(result.freshAfterUpNextCountdown)
        }
    }

    @Test
    fun aWantedAddonSettlingAtTwentySecondsStillEndsFreshAtTheEnd() = runTest {
        val outcome = replay(preparationMs = 20_000L, attemptTimeoutMs = NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS)
        assertEquals(1, outcome.readyAtRemainingMs.size)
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
    fun pausesInTheLastMinuteStillLeaveTimeForThePhoneCountdown() = runTest {
        for (pause in listOf(20_000L, 30_000L, 120_000L)) {
            val outcome = replay(pauseAtRemainingMs = 60_000L, pauseMs = pause)
            assertEquals(1, outcome.readyAtRemainingMs.size)
            assertTrue(outcome.freshAtEnd)
            assertTrue(outcome.freshAfterUpNextCountdown)
        }
    }

    @Test
    fun aLongPauseAfterTheSixMinuteRefreshReplacesTheExpiredLeaseOnceOnResume() = runTest {
        val outcome = replay(durationMs = HOUR_MS, pauseAtRemainingMs = 40_000L, pauseMs = 1_900_000L)
        assertTrue("a stale six-minute replacement should be renewed on resume: $outcome", outcome.freshAtEnd)
        assertTrue(outcome.freshAfterUpNextCountdown)
        assertFalse(outcome.reopenedAfterEnd)
        assertEquals(3, outcome.readyAtRemainingMs.size)
        assertTrue(outcome.readyAtRemainingMs.last() in 30_000L..40_000L)
    }

    private companion object {
        const val EPISODE = "episode-2"
        const val EPISODE_MS = 2_700_000L
        const val HOUR_MS = 3_600_000L
        const val TICK_MS = 1_000L
        const val UP_NEXT_COUNTDOWN_MS = 6_000L
    }
}
