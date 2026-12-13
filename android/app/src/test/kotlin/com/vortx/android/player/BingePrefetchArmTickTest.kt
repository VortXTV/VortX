package com.vortx.android.player

import com.vortx.android.model.Playable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

/** One arm tick of the Android player: when the host reads the prepared next episode, and what gets armed. */
class BingePrefetchArmTickTest {
    private val next = Playable("https://debrid.invalid/e17.mkv", "E17", transportUrl = "https://cdn.invalid/e17.mkv")

    private fun tick(
        enabled: Boolean = true,
        supports: Boolean = true,
        live: Boolean = false,
        positionMs: Long = 1_300_000L,
        durationMs: Long = 1_400_000L,
        advances: Boolean = true,
        advanceInFlight: Boolean = false,
        prepared: Playable? = next,
    ) = BingePrefetchArmTick.nextToArm(enabled, supports, live, positionMs, durationMs, advances, advanceInFlight, prepared)

    @Test fun `the host reads the value only in the window with the switch on, held past the end`() {
        val on: (String, Boolean) -> Boolean = { key, _ -> key == BingePrefetchConfig.REMOTE_CONFIG_KEY }
        val off: (String, Boolean) -> Boolean = { _, baked -> baked }
        assertEquals(100_000L + BingePrefetchConfig.ADVANCE_MARGIN_MS, BingePrefetchConfig.holdMs(1_300_000L, 1_400_000L, on))
        assertNull("baked off on Android", BingePrefetchConfig.holdMs(1_300_000L, 1_400_000L, off))
        assertNull(BingePrefetchConfig.holdMs(1_000_000L, 1_400_000L, on))
        assertNull(BingePrefetchConfig.holdMs(0L, 0L, on))
    }

    @Test fun `in the last 150 s the settled value is armed`() {
        assertSame(next, tick())
    }

    @Test fun `every gate input holds`() {
        assertNull(tick(enabled = false))
        assertNull(tick(supports = false))
        assertNull(tick(live = true))
        assertNull(tick(positionMs = 1_000_000L))
        assertNull(tick(durationMs = 0L))
        assertNull(tick(advances = false))
        assertNull(tick(advanceInFlight = true))
        assertNull(tick(prepared = null))
    }

    @Test fun `a local or non-http value is never armed`() {
        assertNull(tick(prepared = Playable("http://127.0.0.1:11470/e17", "E17")))
        assertNull(tick(prepared = Playable("magnet:?xt=urn:btih:0", "E17")))
    }

    @Test fun `the gate judges the URL the advance opens`() {
        val local = Playable("https://debrid.invalid/e17.mkv", "E17", transportUrl = "http://localhost:8080/e17")
        assertNull(tick(prepared = local))
        assertSame(next, tick())
    }
}
