package com.vortx.android.ui.tv

import com.vortx.android.debrid.TorBoxWaitAction
import com.vortx.android.debrid.TorBoxWaitPhase
import com.vortx.android.debrid.TorBoxWaitRow
import com.vortx.android.debrid.TorBoxWaitTone
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Where a TorBox wait shows on the TV source list, and when the remote moves to its Stop waiting button. */
class TvTorBoxWaitPlacementTest {
    private val best = TvTorBoxWaitPlacement.BEST_ROW
    private val depth = "Indexer|nzb-1"

    @Test fun withoutAPressTheBestRowCarriesItsReleaseAndOtherRowsCarryTheirOwn() {
        assertTrue(TvTorBoxWaitPlacement.shows(best, "r", anchor = null, fallback = true))
        assertFalse("a depth row the best row covers stays plain",
            TvTorBoxWaitPlacement.shows(depth, "r", anchor = null, fallback = false))
        assertTrue(TvTorBoxWaitPlacement.shows(depth, "other", anchor = TvTorBoxWaitAnchor(best, "r"), fallback = true))
    }

    @Test fun thePressedRowCarriesTheWaitEvenWhenTheBestRowPlaysTheSameRelease() {
        val pressedDepth = TvTorBoxWaitAnchor(depth, "r")
        assertTrue(TvTorBoxWaitPlacement.shows(depth, "r", pressedDepth, fallback = false))
        assertFalse("one strip per release", TvTorBoxWaitPlacement.shows(best, "r", pressedDepth, fallback = true))
        val pressedBest = TvTorBoxWaitAnchor(best, "r")
        assertTrue(TvTorBoxWaitPlacement.shows(best, "r", pressedBest, fallback = true))
        assertFalse(TvTorBoxWaitPlacement.shows(depth, "r", pressedBest, fallback = false))
        assertFalse("a second row listing the same NZB stays plain",
            TvTorBoxWaitPlacement.shows("Other|nzb-1", "r", pressedDepth, fallback = true))
    }

    @Test fun theRemoteMovesToStopWaitingOncePerWaitHoweverOftenTheRowComesBack() {
        val focus = TvTorBoxWaitFocus()
        assertFalse("a final word never takes focus", focus.claim("r", waiting = false))
        assertTrue("a wait that begins takes focus", focus.claim("r", waiting = true))
        assertFalse("its row scrolled away and back leaves the viewer's focus alone", focus.claim("r", waiting = true))
        focus.settle(mapOf("r" to row(waiting = true)))
        assertFalse("still the same wait", focus.claim("r", waiting = true))
        focus.settle(mapOf("r" to row(waiting = false)))
        assertTrue("the next wait for the release takes focus again", focus.claim("r", waiting = true))
        focus.settle(emptyMap())
        assertTrue("so does a wait after the row went away", focus.claim("r", waiting = true))
    }

    private fun row(waiting: Boolean) = TorBoxWaitRow(
        phase = if (waiting) TorBoxWaitPhase.DOWNLOADING else TorBoxWaitPhase.STOPPED,
        tone = if (waiting) TorBoxWaitTone.WORKING else TorBoxWaitTone.INFO,
        headline = "", detail = null, spoken = "", percent = null, fraction = null,
        actions = listOf(if (waiting) TorBoxWaitAction.STOP_WAITING else TorBoxWaitAction.DISMISS),
    )
}
