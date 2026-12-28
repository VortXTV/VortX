package com.vortx.android.trailer

import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class TrailerIdleTest {
    @Test fun wakeRearmsTheFullDelayAndDisposalAlwaysRestoresTheOverlay() = runTest {
        val input = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
        var idle = false
        val monitor = launch { observeTrailerIdle(input) { idle = it } }
        advanceTimeBy(4_999)
        assertFalse(idle)
        input.emit(Unit)
        runCurrent()
        advanceTimeBy(4_999)
        assertFalse(idle)
        advanceTimeBy(1)
        runCurrent()
        assertTrue(idle)
        input.emit(Unit)
        runCurrent()
        assertFalse(idle)
        advanceTimeBy(5_000)
        runCurrent()
        assertTrue(idle)
        monitor.cancelAndJoin()
        assertFalse(idle)
    }

    @Test fun visibleAdvancingVideoCanExpandSilentlyAndOnlyIdlePlaybackMayUnmute() {
        assertEquals(0f, previewVolume(playing = true, idle = false, hasAudio = true, sound = true, muted = false, volume = 40.0))
        assertEquals(0.4f, previewVolume(true, true, true, true, false, 40.0))
        assertEquals(0f, previewVolume(false, true, true, true, false, 40.0))
        assertEquals(0f, previewVolume(true, true, false, true, false, 40.0))
        assertEquals(0f, previewVolume(true, true, true, false, false, 40.0))
        assertEquals(0f, previewVolume(true, true, true, true, true, 40.0))
        assertEquals(0f, previewVolume(true, true, true, true, false, Double.NaN))
        assertEquals(0f, previewVolume(true, true, true, true, false, 0.0))
    }

    @Test fun firstSelectAndBackWakeWithoutActivatingCoveredControlsAndDirectionStillMoves() {
        val input = PreviewWake()
        var wakes = 0
        input.wake = { wakes++ }
        assertTrue(input.consume(android.view.KeyEvent.KEYCODE_DPAD_CENTER, 42, down = true))
        input.wake = null
        assertTrue(input.consume(android.view.KeyEvent.KEYCODE_DPAD_CENTER, 42, down = true))
        assertTrue(input.consume(android.view.KeyEvent.KEYCODE_DPAD_CENTER, 42, down = false))
        assertFalse(input.consume(android.view.KeyEvent.KEYCODE_DPAD_CENTER, 43, down = true))
        input.wake = { wakes++ }
        assertFalse(input.consume(android.view.KeyEvent.KEYCODE_DPAD_RIGHT, 44, down = true))
        assertTrue(input.consume(android.view.KeyEvent.KEYCODE_BACK, 45, down = true))
        assertEquals(3, wakes)
    }

    @Test fun bothHostsUseThePlayerSignalAndLeaveNavigationIntact() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("MainActivity", "ui/tv/TvActivity")) {
            val input = source(path).substringAfter("override fun onUserInteraction() {").substringBefore("}")
            assertTrue(path, "super.onUserInteraction()" in input && "previewInput.tryEmit(Unit)" in input)
        }
        assertTrue("trailerOverlay(chrome)" in source("ui/tv/TvAmbientHero"))
        val surface = source("ui/tv/TvHeroAmbientTrailer")
        assertTrue("previewVolume(" in surface)
        assertTrue("PlayerView.switchTargetView(" in surface)
        assertTrue("AspectRatioFrameLayout.RESIZE_MODE_FIT" in surface)
        assertFalse("audibleTrailer(" in surface)
        val phone = source("ui/screens/HomeScreen")
        assertTrue("trailerOverlay(chrome)" in phone && "chrome.playing" in phone)
        assertFalse("Keep Resume and the pager at full contrast", "padding(VortXTheme.spacing.edge).trailerOverlay(chrome)" in phone)
        assertTrue("Text and artwork may dim", "Column(Modifier.trailerOverlay(chrome))" in phone)
        val trailer = source("ui/tv/TvHeroAmbientTrailer")
        for (signal in listOf("player.isPlaying", "C.TRACK_TYPE_AUDIO", "player.volume",
                "Player.REPEAT_MODE_OFF", "Player.STATE_ENDED", "observeTrailerIdle", "AccessibilityManager")) {
            assertTrue(signal, signal in trailer)
        }
    }
}
