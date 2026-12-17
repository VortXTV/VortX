package com.vortx.android.player

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackSeekReceiptTest {
    private val receipt = PlaybackSeekReceipt()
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
