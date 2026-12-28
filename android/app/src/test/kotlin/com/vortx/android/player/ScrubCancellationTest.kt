package com.vortx.android.player

import com.vortx.android.player.extras.ScrubDrag
import org.junit.Assert.*
import org.junit.Test

class ScrubCancellationTest {
    @Test fun cancellingDropsThePreviewWithoutSeekingOrPublishing() {
        var preview: Float? = null
        val seeks = mutableListOf<Float>()
        var cancellations = 0
        val drag = ScrubDrag(
            preview = { preview = it },
            commit = { seeks.add(it); preview = null },
            cancelPreview = { cancellations++; preview = null },
        )
        drag.cancel()
        drag.move(80f, 100)
        assertEquals(0.8f, preview)
        drag.cancel()
        drag.end()
        drag.cancel()
        assertNull(preview)
        assertEquals(1, cancellations)
        assertTrue(seeks.isEmpty())

        drag.move(20f, 100)
        drag.move(65f, 100)
        drag.end()
        drag.cancel()
        drag.end()
        assertEquals(listOf(0.65f), seeks)
        assertEquals(1, cancellations)
    }

    @Test fun invalidGeometryCannotCommitTheLastValidPosition() {
        val seeks = mutableListOf<Float>()
        val drag = ScrubDrag({}, { seeks.add(it) }, {})
        drag.move(85f, 100)
        drag.move(20f, 0)
        drag.end()
        drag.move(Float.NaN, 100)
        drag.end()
        assertTrue(seeks.isEmpty())
        drag.move(-7f, 100)
        drag.end()
        drag.move(107f, 100)
        drag.end()
        assertEquals(listOf(0f, 1f), seeks)
    }

    @Test fun cancelledDragAndPointerDisposalHaveNoPathToTheSeekPublisher() {
        fun source(relative: String): String {
            val path = "src/main/kotlin/com/vortx/android/player/$relative.kt"
            return listOf(path, "app/$path", "android/app/$path").map { java.io.File(it) }.first { it.isFile }.readText()
        }
        val gesture = source("extras/SeekBarStyle").substringAfter("fun StyledScrubber(").substringBefore("val remoteFocus")
        assertEquals(2, gesture.split(".pointerInput(scrubOwner)").size - 1)
        assertTrue(gesture.contains("key(scrubOwner) { rememberUpdatedState(onScrubEnd) }"))
        assertTrue(source("PlayerScreen").contains("scrubOwner = remember(playbackSessionKey, engine)"))
        assertTrue(gesture.contains("onDragCancel = drag::cancel"))
        assertTrue(gesture.substringAfter("finally {", "").contains("drag.cancel()"))
        assertTrue(gesture.contains("onDragEnd = drag::end"))
        val bar = source("PlayerChrome").substringAfter("StyledScrubber(").substringBefore("PlayerTimeLabelButton(")
        assertTrue(bar.contains("onScrubCancel = { scrubbing = false }"))
        assertTrue(bar.contains("onScrubEnd = {"))
        assertTrue(bar.substringAfter("onScrubEnd = {").contains("onScrubCommit((it * duration).toLong())"))
        assertFalse(bar.substringBefore("onScrubEnd = {").contains("onScrubCommit("))
    }
}
