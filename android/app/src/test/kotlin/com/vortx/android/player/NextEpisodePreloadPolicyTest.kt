package com.vortx.android.player

import com.vortx.android.player.NextEpisodePreloadPolicy.AttemptKind
import com.vortx.android.player.NextEpisodePreloadPolicy.Completion
import com.vortx.android.player.NextEpisodePreloadPolicy.Retained
import com.vortx.android.player.NextEpisodePreloadPolicy.Target
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NextEpisodePreloadPolicyTest {
    private val first = Target("tt123:1:2", generation = 1L)
    private val DURATION = 3_000_000L

    @Test
    fun `first attempt waits for forty percent or two durationless minutes`() {
        val policy = NextEpisodePreloadPolicy()

        assertNull(policy.evaluate(first, positionMs = 399_999L, durationMs = 1_000_000L, nowMs = 0L))
        assertEquals(
            AttemptKind.REGULAR,
            policy.evaluate(first, positionMs = 400_000L, durationMs = 1_000_000L, nowMs = 1L)?.kind,
        )

        policy.invalidate()
        assertNull(policy.evaluate(first, positionMs = 119_999L, durationMs = 0L, nowMs = 2L))
        assertEquals(
            AttemptKind.REGULAR,
            policy.evaluate(first, positionMs = 120_000L, durationMs = 0L, nowMs = 3L)?.kind,
        )
    }

    @Test
    fun `progress ticks cannot duplicate an active attempt`() {
        val policy = NextEpisodePreloadPolicy()
        val active = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 100L))

        repeat(100) { tick ->
            assertNull(policy.evaluate(first, 200_000L + tick, 400_000L, nowMs = 101L + tick))
        }

        assertTrue(policy.accepts(active))
        assertEquals(1, policy.regularAttempts)
    }

    @Test
    fun `failed attempts retry only after twenty and sixty seconds`() {
        val policy = NextEpisodePreloadPolicy()
        val firstAttempt = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 0L))

        assertEquals(Completion.RETRY_SCHEDULED, policy.complete(firstAttempt, success = false, nowMs = 1_000L))
        assertNull(policy.evaluate(first, 210_000L, 400_000L, nowMs = 20_999L))
        val second = requireNotNull(policy.evaluate(first, 210_000L, 400_000L, nowMs = 21_000L))
        assertEquals(2, second.sequence)

        assertEquals(Completion.RETRY_SCHEDULED, policy.complete(second, success = false, nowMs = 22_000L))
        assertNull(policy.evaluate(first, 140_000L, 400_000L, nowMs = 81_999L))
        val third = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 82_000L))
        assertEquals(3, third.sequence)
        assertEquals(AttemptKind.REGULAR, third.kind)

        assertEquals(Completion.EXHAUSTED, policy.complete(third, success = false, nowMs = 83_000L))
        assertNull(policy.evaluate(first, 299_999L, 400_000L, nowMs = Long.MAX_VALUE))
        assertEquals(
            AttemptKind.NEAR_CREDITS,
            policy.evaluate(first, 300_000L, 400_000L, nowMs = Long.MAX_VALUE)?.kind,
        )
    }

    @Test
    fun `timed out regular attempt follows the same retry schedule`() {
        val policy = NextEpisodePreloadPolicy()
        val timedOut = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 1_000L))

        assertNull(policy.evaluate(first, 210_000L, 400_000L, nowMs = timedOut.deadlineMs - 1L))
        val retry = requireNotNull(policy.evaluate(first, 210_000L, 400_000L, nowMs = timedOut.deadlineMs))

        assertEquals(AttemptKind.REGULAR, retry.kind)
        assertEquals(2, retry.sequence)
    }

    @Test
    fun `credits preempt a regular attempt exactly once`() {
        val policy = NextEpisodePreloadPolicy()
        val regular = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 0L))

        val credits = requireNotNull(policy.evaluate(first, 301_000L, 400_000L, nowMs = 1_000L))

        assertEquals(AttemptKind.NEAR_CREDITS, credits.kind)
        assertEquals(2, credits.sequence)
        assertEquals(Completion.STALE, policy.complete(regular, success = true, nowMs = 1_001L))
        assertEquals(Completion.EXHAUSTED, policy.complete(credits, success = false, nowMs = 1_002L))
        assertNull(policy.evaluate(first, 399_000L, 400_000L, nowMs = Long.MAX_VALUE))
        assertTrue(policy.nearCreditsAttempted)
    }

    @Test
    fun `a lookup first started inside the credits keeps its original network request`() {
        val policy = NextEpisodePreloadPolicy()
        val firstTick = requireNotNull(policy.evaluate(first, 2_971_000L, DURATION, nowMs = 0L))
        assertNull("resuming in the last 29 seconds must not cancel a slow add-on",
            policy.evaluate(first, 2_976_000L, DURATION, nowMs = 5_000L))
        assertEquals(Completion.READY, policy.complete(firstTick, success = true, nowMs = 8_000L))
        assertTrue(policy.isReady(first))
    }

    @Test
    fun `an active add-on settling across the credits threshold is not restarted`() {
        for (duration in listOf(DURATION, 0L)) {
            val policy = NextEpisodePreloadPolicy()
            val beforeCredits = if (duration == 0L) 296_000L else duration - 104_000L
            val attempt = requireNotNull(policy.evaluate(first, beforeCredits, duration, nowMs = 0L))
            assertNull(policy.evaluate(first, beforeCredits + 5_000L, duration, nowMs = 5_000L))
            assertEquals(Completion.READY, policy.complete(attempt, success = true, nowMs = 8_000L))
        }
    }

    @Test
    fun `late dimensions and an unfinished viewer check cannot spend retries`() {
        val policy = NextEpisodePreloadPolicy()
        repeat(25) {
            assertNull(policy.evaluate(first, 2_901_000L + it * 1_000L, DURATION, it * 1_000L,
                readyForLookup = { false }))
        }
        assertEquals(0, policy.regularAttempts)
        assertFalse(policy.nearCreditsAttempted)
        val admitted = requireNotNull(policy.evaluate(first, 2_927_000L, DURATION, 26_000L,
            readyForLookup = { true }))
        assertEquals(1L, admitted.sequence)
        assertEquals(Completion.READY, policy.complete(admitted, true, 30_000L))
    }

    @Test
    fun `a sleeping player can recover one expired replacement without a retry loop`() {
        val policy = readyAt(1_200_000L, DURATION, 0L)
        assertTrue(policy.warmFailed(first, 1_805_000L))
        val replacement = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, 1_820_000L))
        assertEquals(Completion.READY, policy.complete(replacement, true, 1_824_000L))
        assertFalse("a transient loss cannot reopen a fresh replacement", policy.warmFailed(first, 1_900_000L))
        assertTrue(policy.warmFailed(first, 3_720_000L))
        val final = requireNotNull(policy.evaluate(first, 2_960_000L, DURATION, 3_720_000L))
        assertEquals(Completion.READY, policy.complete(final, true, 3_723_000L))
        assertFalse("budget survives further long pauses", policy.warmFailed(first, 6_000_000L))
        assertNull(policy.evaluate(first, 2_985_000L, DURATION, 6_000_000L))
    }

    @Test
    fun `successful completion suppresses later ticks and stale completions`() {
        val policy = NextEpisodePreloadPolicy()
        val attempt = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 0L))

        assertEquals(Completion.READY, policy.complete(attempt, success = true, nowMs = 1L))
        assertTrue(policy.isReady(first))
        assertNull(policy.evaluate(first, 399_000L, 400_000L, nowMs = 2L))
        assertEquals(Completion.STALE, policy.complete(attempt, success = false, nowMs = 3L))
    }

    @Test
    fun `target generation change invalidates old work and restarts sequence`() {
        val policy = NextEpisodePreloadPolicy()
        val old = requireNotNull(policy.evaluate(first, 200_000L, 400_000L, nowMs = 0L))
        val replacement = first.copy(generation = 2L)
        val current = requireNotNull(policy.evaluate(replacement, 200_000L, 400_000L, nowMs = 1L))

        assertNotEquals(old.target, current.target)
        assertEquals(1, current.sequence)
        assertEquals(Completion.STALE, policy.complete(old, success = true, nowMs = 2L))
        assertTrue(policy.accepts(current))
    }

    @Test
    fun `an expired selection gets one replacement when six minutes remain`() {
        val policy = NextEpisodePreloadPolicy()
        val regular = requireNotNull(policy.evaluate(first, 1_200_000L, DURATION, nowMs = 0L))
        assertEquals(Completion.READY, policy.complete(regular, success = true, nowMs = 1L))
        assertTrue(policy.warmFailed(first, nowMs = 2L))
        assertFalse(policy.isReady(first))
        assertNull(policy.evaluate(first, 2_250_000L, DURATION, nowMs = 2L))
        assertNull(policy.evaluate(first, 2_639_999L, DURATION, nowMs = 3L))
        val credits = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, nowMs = 4L))

        assertEquals(AttemptKind.NEAR_CREDITS, credits.kind)
        assertFalse(policy.warmFailed(first, nowMs = 4L))
    }

    @Test
    fun `durationless credits window opens at five minutes`() {
        val policy = NextEpisodePreloadPolicy()
        val regular = requireNotNull(policy.evaluate(first, 120_000L, 0L, nowMs = 0L))
        assertEquals(Completion.RETRY_SCHEDULED, policy.complete(regular, success = false, nowMs = 1L))

        assertNull(policy.evaluate(first, 299_999L, 0L, nowMs = 2L))
        assertEquals(
            AttemptKind.NEAR_CREDITS,
            policy.evaluate(first, 300_000L, 0L, nowMs = 3L)?.kind,
        )
    }

    @Test
    fun `the forty percent gate rounds up and never overflows`() {
        assertFalse(NextEpisodePreloadPolicy.isCommitted(400_000L, 1_000_002L))
        assertTrue(NextEpisodePreloadPolicy.isCommitted(400_001L, 1_000_002L))
        assertFalse(NextEpisodePreloadPolicy.isCommitted(119_999L, 480_000L))
        assertTrue(NextEpisodePreloadPolicy.isCommitted(120_000L, 480_000L))
        assertFalse(NextEpisodePreloadPolicy.isCommitted(0L, 300_000L))
        val huge = Long.MAX_VALUE
        assertFalse(NextEpisodePreloadPolicy.isCommitted(huge / 5L * 2L - 1L, huge))
        assertTrue(NextEpisodePreloadPolicy.isCommitted(huge / 5L * 2L + 1L, huge))
    }

    @Test
    fun `a ready link the slot probes is re-warmed at six minutes remaining and refreshed in the last 150 s`() {
        val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 10_000L)

        assertNull(policy.evaluate(first, 2_639_999L, DURATION, nowMs = 900_000L, retained = Retained.TRANSPORT))
        assertFalse(policy.isTransportSettled(first, Retained.TRANSPORT))
        val rewarm = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, nowMs = 1_000_000L,
            retained = Retained.TRANSPORT))
        assertEquals(AttemptKind.REWARM, rewarm.kind)
        assertEquals(NextEpisodePreloadPolicy.REWARM_TIMEOUT_MS, rewarm.deadlineMs - rewarm.startedAtMs)
        assertNull("one re-warm runs at a time", policy.evaluate(first, 2_650_000L, DURATION, nowMs = 1_001_000L,
            retained = Retained.TRANSPORT))
        assertFalse("a running re-warm may still change the link", policy.isTransportSettled(first, Retained.TRANSPORT))
        assertFalse("the value stays ready while it runs", policy.warmFailed(first, nowMs = 1_001_000L))
        assertEquals(Completion.READY, policy.complete(rewarm, success = true, nowMs = 1_002_000L))
        assertTrue(policy.isReady(first))

        assertNull(policy.evaluate(first, 2_849_999L, DURATION, nowMs = 1_600_000L, retained = Retained.TRANSPORT))
        assertFalse("the refresh is still to come", policy.isTransportSettled(first, Retained.TRANSPORT))
        val refresh = requireNotNull(policy.evaluate(first, 2_850_000L, DURATION, nowMs = 1_601_000L,
            retained = Retained.TRANSPORT))
        assertEquals(AttemptKind.REWARM, refresh.kind)
        assertEquals(Completion.READY, policy.complete(refresh, success = true, nowMs = 1_602_000L))
        assertTrue(policy.isTransportSettled(first, Retained.TRANSPORT))
        for (position in listOf(2_900_000L, 2_950_000L, 2_999_000L)) {
            assertNull(policy.evaluate(first, position, DURATION, nowMs = Long.MAX_VALUE, retained = Retained.TRANSPORT))
        }
    }

    @Test
    fun `a value that became ready moments ago is already the fresh link each window wants`() {
        val policy = readyAt(positionMs = 2_650_000L, durationMs = DURATION, nowMs = 1_000_000L)

        assertNull(policy.evaluate(first, 2_660_000L, DURATION, nowMs = 1_119_999L, retained = Retained.TRANSPORT))
        assertNull("the window decided once", policy.evaluate(first, 2_700_000L, DURATION, nowMs = 1_300_000L,
            retained = Retained.TRANSPORT))
        assertNotNull("the refresh in the last 150 s still runs", policy.evaluate(first, 2_850_000L, DURATION,
            nowMs = 1_800_000L, retained = Retained.TRANSPORT))
    }

    @Test
    fun `a raw torrent is warmed again at six minutes remaining and once more near the credits`() {
        val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 0L)

        val rewarm = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, nowMs = 1_000_000L,
            retained = Retained.RAW_TORRENT))
        assertEquals(Completion.READY, policy.complete(rewarm, success = true, nowMs = 1_001_000L))
        assertNull("no transport refresh for a torrent", policy.evaluate(first, 2_850_000L, DURATION,
            nowMs = 1_600_000L, retained = Retained.RAW_TORRENT))
        assertTrue("its link never changes", policy.isTransportSettled(first, Retained.RAW_TORRENT))
        val keepWarm = requireNotNull(policy.evaluate(first, 2_900_000L, DURATION, nowMs = 1_650_000L,
            retained = Retained.RAW_TORRENT))
        assertEquals(AttemptKind.REWARM, keepWarm.kind)
        assertEquals(Completion.READY, policy.complete(keepWarm, success = true, nowMs = 1_651_000L))
        assertNull(policy.evaluate(first, 2_950_000L, DURATION, nowMs = Long.MAX_VALUE, retained = Retained.RAW_TORRENT))
    }

    @Test
    fun `a debrid or unprobed value is never warmed again`() {
        val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 0L)

        for (position in 1_200_000L until DURATION step 10_000L) {
            assertNull(policy.evaluate(first, position, DURATION, nowMs = position, retained = Retained.NONE))
        }
        assertTrue(policy.isTransportSettled(first, Retained.NONE))
        assertTrue(policy.isReady(first))
    }

    @Test
    fun `a seek into the credits runs one re-warm for every window it lands in`() {
        for (retained in listOf(Retained.TRANSPORT, Retained.RAW_TORRENT)) {
            val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 0L)
            val rewarm = requireNotNull(policy.evaluate(first, 2_920_000L, DURATION, nowMs = 1_000_000L,
                retained = retained))
            assertEquals(Completion.READY, policy.complete(rewarm, success = true, nowMs = 1_001_000L))
            assertNull(retained.name, policy.evaluate(first, 2_930_000L, DURATION, nowMs = 1_500_000L, retained = retained))
            assertTrue(retained.name, policy.isTransportSettled(first, retained))
        }
    }

    @Test
    fun `a vanished link is replaced once while there is still time to buffer video`() {
        val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 0L)
        val rewarm = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, nowMs = 1_000_000L,
            retained = Retained.TRANSPORT))

        assertEquals(Completion.EXHAUSTED, policy.complete(rewarm, success = false, nowMs = 1_001_000L))
        // The slot dropped the value, so the host's freshness check reopens the credits attempt.
        assertTrue(policy.warmFailed(first, nowMs = 1_100_000L))
        val replacement = requireNotNull(policy.evaluate(first, 2_641_000L, DURATION, nowMs = 1_100_000L))
        assertEquals(AttemptKind.NEAR_CREDITS, replacement.kind)
        assertEquals(Completion.READY, policy.complete(replacement, success = true, nowMs = 1_101_000L))
        assertFalse(policy.warmFailed(first, nowMs = 1_102_000L))
        assertNull(policy.evaluate(first, 2_930_000L, DURATION, nowMs = 1_200_000L))
    }

    @Test
    fun `a re-warm past its deadline frees the policy without a second one`() {
        val policy = readyAt(positionMs = 1_200_000L, durationMs = DURATION, nowMs = 0L)
        val rewarm = requireNotNull(policy.evaluate(first, 2_640_000L, DURATION, nowMs = 1_000_000L,
            retained = Retained.TRANSPORT))

        assertNull(policy.evaluate(first, 2_650_000L, DURATION, nowMs = rewarm.deadlineMs, retained = Retained.TRANSPORT))
        assertTrue(policy.isTransportSettled(first, Retained.NONE))
        assertEquals(Completion.STALE, policy.complete(rewarm, success = true, nowMs = rewarm.deadlineMs + 1L))
    }

    @Test
    fun `only a known positive time left within six minutes admits video`() {
        val gate = NextEpisodePreloadPolicy.Companion::isTransportRewarmEligible
        assertFalse(gate(2_250_000L, DURATION))
        assertFalse(gate(2_639_999L, DURATION))
        assertTrue(gate(2_640_000L, DURATION))
        assertTrue(gate(2_640_001L, DURATION))
        assertTrue(gate(120_000L, 480_000L))
        assertTrue(gate(1L, 150_000L))
        assertFalse(gate(0L, 280_000L))
        assertFalse(gate(300_000L, 0L))
        assertFalse(gate(1L, -1L))
        assertFalse(gate(-1L, 1L))
        assertFalse(gate(DURATION, DURATION))
        assertFalse(gate(Long.MAX_VALUE, 1L))
        assertFalse(gate(Long.MIN_VALUE, Long.MAX_VALUE))
        assertTrue(gate(Long.MAX_VALUE - 1L, Long.MAX_VALUE))
    }

    @Test
    fun `a durationless link can refresh without preloading any video`() {
        val policy = readyAt(positionMs = 120_000L, durationMs = 0L, nowMs = 0L)
        assertNull(policy.evaluate(first, 240_000L, 0L, nowMs = 200_001L, retained = Retained.TRANSPORT))
        assertNull(policy.evaluate(first, 299_999L, 0L, nowMs = 400_000L, retained = Retained.TRANSPORT))
        assertNotNull(policy.evaluate(first, 300_000L, 0L, nowMs = 400_001L, retained = Retained.TRANSPORT))
        assertFalse(policy.transportRewarmSettled)
        assertEquals(100_000L, NextEpisodePreloadPolicy.NEAR_CREDITS_REMAINING_MS)
        assertEquals(120_000L, NextEpisodePreloadPolicy.DURATIONLESS_START_MS)
    }

    private fun readyAt(positionMs: Long, durationMs: Long, nowMs: Long): NextEpisodePreloadPolicy {
        val policy = NextEpisodePreloadPolicy()
        val attempt = requireNotNull(policy.evaluate(first, positionMs, durationMs, nowMs))
        assertEquals(Completion.READY, policy.complete(attempt, success = true, nowMs = nowMs))
        return policy
    }

    @Test
    fun `invalid progress cannot schedule work`() {
        val policy = NextEpisodePreloadPolicy()

        assertNull(policy.evaluate(first, -1L, 100_000L, nowMs = 0L))
        assertNull(policy.evaluate(first, 60_000L, -1L, nowMs = 1L))
    }
}
