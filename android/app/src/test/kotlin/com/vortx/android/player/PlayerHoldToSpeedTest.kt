package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Press and hold the picture to play faster, and the mouse wheel to seek, on an Android phone or tablet: the pure
 * decisions behind the gestures in PlayerGestures.kt. The web player makes the same choices (playerControls.ts).
 */
class PlayerHoldToSpeedTest {

    // ---- when a hold starts ----

    @Test fun `a hold waits at least as long as the web player, and longer when the device asks for longer`() {
        assertEquals(450L, PlayerHoldMath.MIN_HOLD_DELAY_MS)
        assertEquals(450L, PlayerHoldMath.holdDelayMs(systemLongPressMs = 400L))
        assertEquals("the accessibility touch and hold delay wins", 1_500L, PlayerHoldMath.holdDelayMs(1_500L))
    }

    @Test fun `a press that wanders past the dead zone is left to the seek and level drags`() {
        assertFalse(PlayerHoldMath.leftDeadZone(dx = 0f, dy = 0f, slopPx = 24f))
        assertFalse("a small wobble keeps the hold coming", PlayerHoldMath.leftDeadZone(dx = 10f, dy = -10f, slopPx = 24f))
        assertFalse("exactly on the edge still counts as inside", PlayerHoldMath.leftDeadZone(dx = 24f, dy = 0f, slopPx = 24f))
        assertTrue(PlayerHoldMath.leftDeadZone(dx = 18f, dy = 18f, slopPx = 24f))
        assertTrue(PlayerHoldMath.leftDeadZone(dx = 0f, dy = -30f, slopPx = 24f))
    }

    @Test fun `a hold plays at the chosen speed when it is faster than the speed playing now`() {
        assertEquals(2.0, PlayerHoldMath.holdSpeedFor(allowed = true, touchExploration = false, holdSpeed = 2.0, playingSpeed = 1f))
        assertEquals(3.0, PlayerHoldMath.holdSpeedFor(allowed = true, touchExploration = false, holdSpeed = 3.0, playingSpeed = 1.5f))
    }

    @Test fun `no hold when it is not allowed, under TalkBack, or when it would not play faster`() {
        assertNull(PlayerHoldMath.holdSpeedFor(allowed = false, touchExploration = false, holdSpeed = 2.0, playingSpeed = 1f))
        assertNull("TalkBack explores by touch, so a held finger is not a hold",
            PlayerHoldMath.holdSpeedFor(allowed = true, touchExploration = true, holdSpeed = 2.0, playingSpeed = 1f))
        assertNull("already at the hold speed", PlayerHoldMath.holdSpeedFor(allowed = true, touchExploration = false, holdSpeed = 2.0, playingSpeed = 2f))
        assertNull("a hold never slows the picture down",
            PlayerHoldMath.holdSpeedFor(allowed = true, touchExploration = false, holdSpeed = 1.5, playingSpeed = 2f))
    }

    // ---- the wheel ----

    @Test fun `one wheel notch up seeks forward and one notch down seeks back`() {
        assertEquals(PlayerWheelMath.Step(total = 0f, step = 1), PlayerWheelMath.step(total = 0f, delta = -1f))
        assertEquals(PlayerWheelMath.Step(total = 0f, step = -1), PlayerWheelMath.step(total = 0f, delta = 1f))
    }

    @Test fun `small trackpad movements add up to one step`() {
        val first = PlayerWheelMath.step(total = 0f, delta = -0.4f)
        assertEquals(0, first.step)
        val second = PlayerWheelMath.step(first.total, delta = -0.4f)
        assertEquals(0, second.step)
        assertEquals(-0.8f, second.total, 0.0001f)
        assertEquals(PlayerWheelMath.Step(total = 0f, step = 1), PlayerWheelMath.step(second.total, delta = -0.4f))
    }

    @Test fun `a fast fling takes one step per event and a change of direction starts over`() {
        assertEquals(PlayerWheelMath.Step(total = 0f, step = 1), PlayerWheelMath.step(total = 0f, delta = -6f))
        val turned = PlayerWheelMath.step(total = -0.8f, delta = 0.5f)
        assertEquals("the build up the other way is dropped", PlayerWheelMath.Step(total = 0.5f, step = 0), turned)
    }
}
