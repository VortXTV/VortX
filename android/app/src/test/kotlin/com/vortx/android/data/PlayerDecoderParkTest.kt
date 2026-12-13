package com.vortx.android.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

/**
 * A decoder parked between two generations of one mount (the next episode's prefetch carry) stays counted as
 * bound, goes only to the generation it was parked for, and never outlives the mount.
 */
class PlayerDecoderParkTest {
    private class Decoder { var releases = 0 }

    @Test fun `the parked decoder goes to exactly its generation and stays bound`() {
        val gate = PlayerResourceReleaseGate()
        var fired = 0
        gate.registerReleaseCallback("e16") { fired += 1 }
        gate.decoderBound()
        val decoder = Decoder()
        gate.park("e17", decoder) { decoder.releases += 1 }
        assertSame(decoder, gate.claimParked("e17"))
        assertNull("claimed once", gate.claimParked("e17"))
        gate.sessionDisposed()
        assertEquals("still bound after the claim", 0, fired)
        gate.decoderReleased()
        assertEquals(1, fired)
        assertEquals(0, decoder.releases)
    }

    @Test fun `a claim for another generation releases the parked decoder`() {
        val gate = PlayerResourceReleaseGate()
        gate.decoderBound()
        val decoder = Decoder()
        gate.park("e17", decoder) { decoder.releases += 1 }
        assertNull(gate.claimParked("e18"))
        assertEquals(1, decoder.releases)
        var fired = 0
        gate.registerReleaseCallback("e16") { fired += 1 }
        gate.sessionDisposed()
        assertEquals("the stale decoder was accounted released", 1, fired)
    }

    @Test fun `a mount that goes away first releases the unclaimed decoder, then fires`() {
        val gate = PlayerResourceReleaseGate()
        var fired = 0
        gate.registerReleaseCallback("e16") { fired += 1 }
        gate.decoderBound()
        val decoder = Decoder()
        gate.park("e17", decoder) { decoder.releases += 1 }
        gate.sessionDisposed()
        assertEquals(1, decoder.releases)
        assertEquals(1, fired)
        assertNull(gate.claimParked("e17"))
    }

    @Test fun `parking on a disposed mount or over an older park releases at once`() {
        val gate = PlayerResourceReleaseGate()
        gate.decoderBound()
        gate.decoderBound()
        val older = Decoder()
        val newer = Decoder()
        gate.park("e17", older) { older.releases += 1 }
        gate.park("e17", newer) { newer.releases += 1 }
        assertEquals(1, older.releases)
        var fired = 0
        gate.registerReleaseCallback("e16") { fired += 1 }
        gate.sessionDisposed()
        assertEquals(1, newer.releases)
        assertEquals(1, fired)
        val late = Decoder()
        gate.park("e18", late) { late.releases += 1 }
        assertEquals(1, late.releases)
        assertNull(gate.claimParked("e18"))
    }
}
