package com.vortx.android.trailer

import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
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

    @Test fun onlyAdvancingVideoWithAnAudibleSelectedSoundtrackQualifies() {
        assertTrue(audibleTrailer(true, true, true, 0.3f))
        assertFalse(audibleTrailer(false, true, true, 1f))
        assertFalse(audibleTrailer(true, false, true, 1f))
        assertFalse(audibleTrailer(true, true, false, 1f))
        assertFalse(audibleTrailer(true, true, true, 0f))
        assertFalse(audibleTrailer(true, true, true, Float.NaN))
    }

    @Test fun bothHostsUseThePlayerSignalAndLeaveNavigationIntact() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("MainActivity", "ui/tv/TvActivity")) {
            val input = source(path).substringAfter("override fun onUserInteraction() {").substringBefore("}")
            assertTrue(path, "super.onUserInteraction()" in input && "previewInput.tryEmit(Unit)" in input)
        }
        assertTrue("trailerOverlay(chrome)" in source("ui/tv/TvAmbientHero"))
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
