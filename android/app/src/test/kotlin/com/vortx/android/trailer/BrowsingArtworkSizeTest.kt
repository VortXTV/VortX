package com.vortx.android.trailer

import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.Snapshot
import coil3.size.Size
import coil3.size.SizeResolver
import com.vortx.android.ui.components.BrowsingArtworkSize
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class BrowsingArtworkSizeTest {
    @Test fun newImagesWaitToReadTheFinalSizeWhenEitherAxisIsStillMoving() = runTest {
        for (lightweight in listOf(false, true)) {
            val horizontal = mutableStateOf(true)
            val vertical = mutableStateOf(true)
            val measurements = mutableListOf<Int>()
            val requests = mutableListOf<Int>()
            val rolling: (() -> Boolean)? = if (lightweight) ({ horizontal.value || vertical.value }) else null
            repeat(30) { row ->
                val measured = object : SizeResolver {
                    override suspend fun size(): Size {
                        measurements += row
                        return Size(if (vertical.value) 128 else 332, 120)
                    }
                }
                val resolver = BrowsingArtworkSize(measured, 1_280, rolling)
                val request = launch {
                    val size = resolver.size()
                    assertEquals(if (lightweight) Size(320, 320) else Size(128, 128), size)
                    requests += row
                }
                advanceTimeBy(20)
                if (row < 29) request.cancelAndJoin()
            }
            horizontal.value = false
            Snapshot.sendApplyNotifications()
            runCurrent()
            val inMotion = requests.size
            val sizesInMotion = measurements.size
            vertical.value = false
            Snapshot.sendApplyNotifications()
            runCurrent()
            println("lightweight=$lightweight, measured while moving=$sizesInMotion, requests while moving=$inMotion, total=${requests.size}")
            assertEquals(if (lightweight) 0 else 30, inMotion)
            assertEquals(if (lightweight) 0 else 30, sizesInMotion)
            assertEquals(if (lightweight) listOf(29) else (0..29).toList(), requests)
            assertEquals(requests, measurements)
        }
    }

    @Test fun realCoilSizeResolverUsesItsMeasuredTargetAndOnlyCompletesForSurvivingRows() = runTest {
        val moving = mutableStateOf(true)
        val resolver = BrowsingArtworkSize(SizeResolver(Size(332, 225)), 1_280) { moving.value }
        val retired = async { resolver.size() }
        val visible = async { resolver.size() }
        runCurrent()
        assertFalse(retired.isCompleted)
        assertFalse(visible.isCompleted)
        retired.cancelAndJoin()
        moving.value = false
        Snapshot.sendApplyNotifications()
        runCurrent()
        assertEquals(Size(320, 320), visible.await())
        assertEquals(Size(960, 960), BrowsingArtworkSize(SizeResolver(Size(4_096, 2_160)), 960, null).size())
        assertEquals(Size(1_280, 1_280), BrowsingArtworkSize(SizeResolver(Size.ORIGINAL), 1_280, null).size())
    }
}
