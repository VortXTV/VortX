package com.vortx.android.trickplay

import com.vortx.android.model.SubtitleRequestMetadata
import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import com.vortx.android.player.SceneAction
import com.vortx.android.player.SceneRange
import com.vortx.android.player.SeekPreviewSettings
import kotlinx.coroutines.test.runTest
import com.vortx.android.skip.SkipTimeline
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SparseScrubPlaybackTest {
    @get:Rule val temp = TemporaryFolder()
    private val shield = PreviewShield(900_000L, SkipTimeline(emptyList(), 0.0), emptyList(), false, false)
    private val density = PreviewDensity.DENSE

    @Test fun draggingAcrossGapsUsesTheClosestFrameOnEitherSideWithoutMovingPlayback() {
        val cache = LocalTrickplayFrameCache()
        val first = byteArrayOf(1)
        val second = byteArrayOf(2)
        cache.store(90_000, first)
        cache.store(410_000, second)
        fun frame(at: Long) = cache.previewAt(at, shield, playedMs = 1, density)?.jpeg
        assertSame(first, frame(0))
        assertSame(first, frame(250_000))
        assertSame(second, frame(250_001))
        assertSame(second, frame(899_999))
        cache.store(251_000, first)
        assertSame(first, frame(250_001))
        assertNull(frame(-1))
        assertNull(frame(900_000))
    }

    @Test fun remountUsesBothNeighboursButNeverCallsAGapAnExistingCapture() {
        val directory = temp.newFolder()
        fun mount(duration: Long) = requireNotNull(SavedScrubFrames.forReplay(directory, "p", "tt1234567:1:1",
            duration, SubtitleRequestMetadata("a", "0123456789abcdef", 100L)))
        val first = byteArrayOf(3)
        val second = byteArrayOf(4)
        mount(898_000).save(90_000, first) { true }
        mount(902_000).save(410_000, second) { true }
        mount(903_000).save(250_001, byteArrayOf(5)) { true }
        val disk = mount(shield.duration)
        assertArrayEquals(first, disk.read(0, shield, 1, density))
        assertArrayEquals(first, disk.read(250_000, shield, 1, density))
        assertArrayEquals(second, disk.read(250_001, shield, 1, density))
        assertNull(disk.read(250_001, shield, 1, density, sameInstant = true))
        assertArrayEquals(second, disk.read(410_000, shield, 1, density, sameInstant = true))
        assertNull(disk.read(0, shield, 1, PreviewDensity.OFF))
    }

    @Test fun aBackwardsSeekCanFinishReadingTheSameLoadsLocalPreview() = runTest {
        var position = 300_000L
        assertEquals("frame", SeekPreviewSettings().readAt(264_000L, shield, { position }) {
            position = 260_000L
            "frame"
        })
        assertNull(SeekPreviewSettings().readAt(230_000L, shield, { position.takeIf { it >= 0 } }) {
            position = -1L
            "retired"
        })
    }

    @Test fun aHiddenSceneCannotBeCrossedByANearerFrame() {
        val protected = shield.copy(scenes = listOf(SceneRange(249_000, 250_000, SceneAction.SKIP)))
        val cache = LocalTrickplayFrameCache()
        val earlier = byteArrayOf(6)
        cache.store(90_000, earlier)
        cache.store(252_000, byteArrayOf(7))
        assertSame(earlier, cache.previewAt(248_000, protected, 0, density)?.jpeg)
        assertNull(cache.previewAt(249_200, protected, 0, density))
        assertNull(cache.previewAt(249_200, shield.copy(scenes = null), 0, density))
    }
}
