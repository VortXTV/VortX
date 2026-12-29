package com.vortx.android.player.mpv

import com.vortx.android.player.EngineFallbackReason
import com.vortx.android.player.PlayerState
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MpvBufferingRecoveryTest {
    private val waiting = PlayerState(isBuffering = true)
    private val recovery = MpvBufferingRecovery()

    @Test fun `a missed restart or refill needs two live moving clocks and never a single timestamp`() {
        assertFalse(recovery.moving(waiting, 0) { 0.25 })
        assertTrue(recovery.moving(waiting, 250) { 0.5 })
        assertFalse(recovery.moving(waiting, 500) { 0.75 })
        assertTrue(recovery.moving(waiting, 750) { 1.0 })
    }

    @Test fun `true buffering seek jumps stale reads and stationary clocks keep the indicator`() {
        for (bad in listOf(null, -1.0, Double.NaN, Double.POSITIVE_INFINITY)) {
            recovery.reset()
            assertFalse(recovery.moving(waiting, 0) { 10.0 })
            assertFalse(recovery.moving(waiting, 300) { bad })
            assertFalse(recovery.moving(waiting, 600) { 10.6 })
        }
        assertFalse(recovery.moving(waiting, 900) { 10.6 })
        assertFalse(recovery.moving(waiting, 1_200) { 10.4 })
        assertFalse(recovery.moving(waiting, 1_500) { 53.0 })
        assertFalse(recovery.moving(waiting, 9_000) { 53.4 })
        recovery.reset()
        assertFalse(recovery.moving(waiting, 9_300) { 53.7 })
        assertTrue(recovery.moving(waiting, 9_600) { 54.0 })
    }

    @Test fun `no extra native reads during normal playback or while presentation is blocked`() {
        for (state in listOf(PlayerState(), waiting.copy(isPaused = true), waiting.copy(seekPending = true),
            waiting.copy(hasError = true), waiting.copy(hasEnded = true),
            waiting.copy(engineFallbackReason = EngineFallbackReason.SURFACE_ATTACH_FAILED))) {
            recovery.reset()
            assertFalse(recovery.moving(waiting, 0) { 6.0 })
            assertFalse(recovery.moving(state, 200) { error("unnecessary native read") })
            assertFalse(recovery.moving(waiting, 400) { 6.4 })
        }
        recovery.reset()
        var reads = 0
        repeat(1_000) { now ->
            assertFalse(recovery.moving(waiting, now.toLong()) { reads++; null })
        }
        assertEquals(5, reads)
    }

    @Test fun `cache events and recovery use the load clock before touching shared player state`() {
        val source = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        val position = source.substringAfter("PROP_TIME_POS ->").substringBefore("PROP_DURATION ->")
        val cache = source.substringAfter("PROP_PAUSED_FOR_CACHE ->").substringBefore("PROP_SUB_VISIBILITY ->")
        assertTrue(position.indexOf("bufferingRecovery.moving") > position.indexOf("deliversKeptOpenPosition"))
        assertTrue(position.contains("mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) == false"))
        assertTrue(position.contains("transportSettled()"))
        assertTrue(position.contains("mpv.getPropertyDouble(PROP_TIME_POS)"))
        assertTrue(cache.contains("withPlaybackClock { applyCacheSignal(value) }"))
        val update = source.substringAfter("private fun applyCacheSignal(").substringBefore("private fun issueSeek(")
        val dispatch = update.substringAfter("_state.update {", "")
        assertTrue(dispatch.contains("hasError") && dispatch.contains("hasEnded") && dispatch.contains("engineFallbackReason"))
        assertTrue(update.contains("mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) ?: reported"))
        assertTrue(update.contains("resetMotionSamples()"))
        val restart = source.substringAfter("MPVLib.Event.PLAYBACK_RESTART ->").substringBefore("MPVLib.Event.FILE_LOADED ->")
        assertTrue(restart.contains("applyCacheSignal()"))
        assertTrue(source.substringAfter("metadataLoadIdentity.begin(generation)").substringBefore("generation to original")
            .contains("resetMotionSamples()"))
    }
}
