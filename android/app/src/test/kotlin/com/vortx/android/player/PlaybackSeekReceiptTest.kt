package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackSeekReceiptTest {
    private val receipt = PlaybackSeekReceipt()

    @Test fun relativeBurstsStopAtTheEdgesAndReleaseTheCursorWhenPlaybackLands() {
        val first = PlayerState(positionMs = 170_000, durationMs = 200_000)
        assertNull(first.followUpSeekMs(10_000))
        val inFlight = first.copy(seekPending = true, seekTargetMs = 180_000)
        assertEquals(190_000L, inFlight.followUpSeekMs(10_000))
        assertEquals(200_000L, inFlight.followUpSeekMs(Long.MAX_VALUE))
        assertEquals(0L, inFlight.followUpSeekMs(Long.MIN_VALUE))
        assertEquals(170_000L, inFlight.followUpSeekMs(-10_000))
        assertNull(inFlight.copy(seekPending = false).followUpSeekMs(10_000))
        assertNull(inFlight.copy(seekTargetMs = null).followUpSeekMs(-10_000))
        assertEquals(Long.MAX_VALUE, boundedSeekBy(Long.MAX_VALUE - 1, 10_000, 0))
    }
    private fun command(target: Long? = null) = PlayerState(seekRevision = receipt.begin(target), seekPending = true)

    @Test fun media3RequiresRenderOrReadyAfterMotionAndTheCurrentDestination() {
        val first = command(960_000)
        assertFalse(receipt.media3Ready(first, 960_000))
        receipt.moving(first)
        assertTrue(receipt.media3Ready(first, 960_000))
        val second = command(300_000)
        assertFalse(receipt.media3Ready(first, 960_000, rendered = true))
        receipt.moving(first)
        assertFalse(receipt.media3Ready(second, 300_000))
        assertFalse(receipt.media3Ready(second, 960_000, rendered = true))
        assertTrue(receipt.media3Ready(second, 300_000, rendered = true))
        receipt.reset()
        assertFalse(receipt.media3Ready(second, 300_000, rendered = true))
    }

    @Test fun alreadyBufferedPlaybackNeedsRealClockMovementAndCannotInheritTheEarlierPoll() {
        val prior = command(310_000)
        assertFalse(receipt.media3Ready(prior, 310_000, poll = true))
        val next = command(310_000)
        assertFalse(receipt.media3Ready(next, 960_000, poll = true))
        assertFalse(receipt.media3Ready(next, 961_000, poll = true))
        assertFalse(receipt.media3Ready(next, 310_001, poll = true))
        assertFalse(receipt.media3Ready(next, 310_001, poll = true))
        assertTrue(receipt.media3Ready(next, 310_330, poll = true))
        assertTrue(receipt.landingMs == 310_001L)
        assertFalse(receipt.media3Ready(next.copy(seekPending = false), 310_440, poll = true))
    }

    @Test fun twoSpeedPollsCanProveTheCommandEvenAfterTwoSeconds() {
        val current = command(300_000)
        assertFalse(receipt.media3Ready(current, 302_100, poll = true))
        assertTrue(receipt.media3Ready(current, 304_100, poll = true))
        assertTrue(receipt.landingMs == 302_100L)
    }

    @Test fun missingMpvSeekExpiresOnlyItsOwnUnacknowledgedCommandAndNeverCreatesALanding() {
        val first = command().copy(seekTargetMs = 900_000L)
        val now = command().copy(positionMs = 23_000L, seekTargetMs = 780_000L)
        assertEquals(now, receipt.expireMpvSeek(now, first.seekRevision))
        assertEquals(first, receipt.expireMpvSeek(first, first.seekRevision))
        for (failed in listOf(now.copy(hasError = true), now.copy(hasEnded = true)))
            assertEquals(failed, receipt.expireMpvSeek(failed, now.seekRevision))
        val expired = receipt.expireMpvSeek(now, now.seekRevision)
        assertFalse(expired.seekPending)
        assertEquals(now.positionMs, expired.positionMs)
        assertNull(expired.seekLandingMs)
        assertNull(expired.seekTargetMs)
        receipt.moving(expired)
        receipt.mpvRestart(expired)
        assertFalse(receipt.needsMpvClock(expired))
        val cached = command()
        receipt.moving(cached)
        assertEquals(cached, receipt.expireMpvSeek(cached, cached.seekRevision))
        receipt.mpvRestart(cached)
        assertTrue(receipt.needsMpvClock(cached))
        val replaced = command()
        receipt.reset()
        assertEquals(replaced, receipt.expireMpvSeek(replaced, replaced.seekRevision))
    }

    @Test fun mpvCannotConsumeAStartOrSupersededRestartAndCanWaitForCacheAfterRestart() {
        val first = command()
        receipt.mpvRestart(first)
        assertFalse(receipt.needsMpvClock(first))
        receipt.moving(first)
        assertFalse(receipt.needsMpvClock(first))
        val second = command()
        receipt.mpvRestart(first)
        receipt.mpvRestart(second)
        assertFalse(receipt.needsMpvClock(second))
        receipt.moving(second)
        receipt.mpvRestart(second)
        assertTrue(receipt.needsMpvClock(second))
        assertFalse(receipt.needsMpvClock(second.copy(seekPending = false)))
        receipt.moving(second)
        assertFalse(receipt.needsMpvClock(second))
        receipt.mpvRestart(second)
        receipt.reset()
        assertFalse(receipt.needsMpvClock(second))
    }
}
