package com.vortx.android.player

import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The engine an accepted advance parks for the next mount (PlayerScreen's carry): which engine is parked, which
 * one the next mount takes, and the playback state it starts from. The new mount shows 1.0x, 0 s and Hardware,
 * so a carried engine must not keep the previous episode's speed, audio delay or decoder.
 */
class BingePrefetchCarryTest {
    private class RecordingEngine(
        override val audioDelayAvailable: Boolean = true,
        override val hardwareDecodingAvailable: Boolean = true,
    ) : PlayerEngine {
        override val state = MutableStateFlow(PlayerState())
        val actions = mutableListOf<String>()
        override fun load(playable: com.vortx.android.model.Playable) { actions += "load" }
        override fun play() = Unit
        override fun pause() = Unit
        override fun togglePause() = Unit
        override fun seekTo(positionMs: Long) = Unit
        override fun setPlaybackSpeed(speed: Float) { actions += "speed $speed" }
        override fun setAudioDelay(seconds: Double) { actions += "audio-delay $seconds" }
        override fun setHardwareDecoding(hardware: Boolean) { actions += "hwdec $hardware" }
        override fun selectAudioTrack(id: Int) = Unit
        override fun selectSubtitleTrack(id: Int?) = Unit
        override fun addExternalSubtitle(url: String) = Unit
        override fun setSubtitleDelay(seconds: Double) = Unit
        override fun onEnterBackground() = Unit
        override fun onEnterForeground() = Unit
        override fun release() { actions += "release" }
        @androidx.compose.runtime.Composable
        override fun VideoSurface(
            modifier: androidx.compose.ui.Modifier,
            emberArgb: Int,
            scaleMode: VideoScaleMode,
        ) = Unit
    }

    @Test fun `a carried engine starts from the new mount's defaults`() {
        val engine = RecordingEngine()
        BingePrefetchCarry.resetPlaybackState(engine)
        assertEquals(listOf("speed 1.0", "audio-delay 0.0", "hwdec true"), engine.actions)
    }

    @Test fun `controls the engine does not offer are left alone`() {
        val engine = RecordingEngine(audioDelayAvailable = false, hardwareDecodingAvailable = false)
        BingePrefetchCarry.resetPlaybackState(engine)
        assertEquals(listOf("speed 1.0"), engine.actions)
    }

    @Test fun `the next mount takes the parked engine only on its route, without a resume, admitted, adopting`() {
        var asked = 0
        fun takes(route: Boolean = true, resumeAt: Long = -1L, admitted: Boolean = true, adopts: Boolean = true) =
            BingePrefetchCarry.takes(routeMatches = route, resumeAtMs = resumeAt, admitted = admitted) { asked++; adopts }
        assertTrue(takes())
        assertFalse(takes(route = false))
        assertFalse("an engine switch resume builds its own engine", takes(resumeAt = 0L))
        assertFalse(takes(resumeAt = 42_000L))
        assertFalse(takes(admitted = false))
        assertFalse(takes(adopts = false))
        assertEquals("the engine is asked only when everything else holds", 2, asked)
    }

    @Test fun `only an engine that already opens the accepted episode is parked`() {
        var detached = 0
        assertFalse(BingePrefetchCarry.parks(adopts = false) { detached++; true })
        assertEquals("the holder keeps an engine that does not adopt", 0, detached)
        assertFalse("an engine another owner holds is not parked", BingePrefetchCarry.parks(adopts = true) { false })
        assertTrue(BingePrefetchCarry.parks(adopts = true) { detached++; true })
        assertEquals(1, detached)
    }
}
