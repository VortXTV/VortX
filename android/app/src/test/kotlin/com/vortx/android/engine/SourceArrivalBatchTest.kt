package com.vortx.android.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class SourceArrivalBatchTest {
    private fun leg(index: Int, resource: VortxResourceRequest.Resource) = NativeProviderLeg(
        VortxResourceRequest(resource, "series", "episode"), VortxResourceAddon("p$index", "https://p$index.invalid", "{}"))
    private fun page(leg: NativeProviderLeg) = VortxResourceSnapshot(
        "owner", leg.addon.id, 1, leg.request,
        listOf(VortxResourceGroup(leg.addon.id, "ready",
            if (leg.request.resource == VortxResourceRequest.Resource.STREAM) """{"streams":[{"url":"https://direct.invalid/clip"}]}"""
            else """{"meta":null}""", null)), mapOf(leg.addon.id to leg.addon.transportUrl))

    @Test fun queuedRepliesShareProjectionWithoutDelayingTheFirstStreamOrLosingFinalOrder() = runTest {
        val metadata = VortxResourceRequest.Resource.META
        val streams = VortxResourceRequest.Resource.STREAM
        val legs = List(8) { leg(it, metadata) } + List(8) { leg(it, streams) }
        val receipts = mutableListOf<NativeProviderUpdate>()
        var firstRow = -1L
        var allRows = -1L
        collectNativeProviderBatch(legs, load = {
            if (it.request.resource == streams && it.addon.id == "p2") error("Unavailable")
            page(it)
        }) { update ->
            receipts += update
            delay(15) // model the same per-publication display work on both paths
            if (firstRow < 0 && update.pages.any { it.request.resource == streams }) firstRow = testScheduler.currentTime
            if (update.resourceSettled(streams, 8)) allRows = testScheduler.currentTime
        }
        val last = receipts.last()
        assertEquals(16, last.settled)
        assertEquals(legs.filterNot { it.request.resource == streams && it.addon.id == "p2" }
            .map { it.request to it.addon.id }, last.pages.map { it.request to it.requestId })
        assertTrue(last.resourceSettled(metadata, 8))
        assertFalse(last.pending)
        println("16 queued legs: first row $firstRow ms, all rows $allRows ms, ${receipts.size} projections")
        assertTrue("first row took $firstRow ms", firstRow <= 45)
        assertTrue("selection took $allRows ms", allRows <= 90)
    }

    @Test fun anAdvanceStartsTheWatchedStreamWithoutMovingMetadataOrPickerSlots() = runTest {
        val meta = VortxResourceRequest.Resource.META
        val stream = VortxResourceRequest.Resource.STREAM
        for (background in listOf(false, true)) {
            val legs = List(9) { leg(it, meta) } + List(9) { leg(it, stream) }
            val wanted = legs.last().addon
            val admission = NativeProviderAdmission()
            val streamOrder = mutableListOf<String>()
            val metaOrder = mutableListOf<String>()
            val started = testScheduler.currentTime
            var first = -1L
            var peak = 0
            var active = 0
            var last: NativeProviderUpdate? = null
            collectNativeProviderBatch(legs, advanceStream = wanted, load = { leg ->
                admission.run(leg.request.resource, background) {
                    if (leg.request.resource == stream) {
                        streamOrder += leg.addon.id
                        peak = maxOf(peak, ++active)
                        try { delay(if (leg.addon === wanted) 120L else 30_000L) } finally { active-- }
                    } else {
                        metaOrder += leg.addon.id
                        delay(1)
                    }
                    page(leg)
                }
            }) { update ->
                if (first < 0 && update.pages.any { it.request.resource == stream && it.requestId == wanted.id }) {
                    first = testScheduler.currentTime - started
                    assertTrue(update.pending && update.resourceSettled(meta, 9))
                }
                last = update
            }
            assertEquals(120L, first)
            assertEquals((0..8).map { "p$it" }, metaOrder)
            assertEquals(listOf(wanted.id) + metaOrder.dropLast(1), streamOrder)
            assertEquals(if (background) 7 else 8, peak)
            assertEquals(0, active)
            val final = requireNotNull(last)
            assertEquals(legs.map { it.request to it.addon.id }, final.pages.map { it.request to it.requestId })
            assertFalse(final.pending)
        }
    }

    @Test fun aSingleFastReplyDoesNotWaitForBatchPeersOrAnExtraTimer() = runTest {
        val slow = CompletableDeferred<Unit>()
        val legs = List(3) { leg(it, VortxResourceRequest.Resource.STREAM) }
        val receipts = mutableListOf<NativeProviderUpdate>()
        val task = launch {
            collectNativeProviderBatch(legs, load = {
                if (it.addon.id != "p1") slow.await()
                page(it)
            }) { receipts += it }
        }
        runCurrent()
        assertEquals("p1", receipts.single().pages.single().requestId)
        assertEquals(0L, testScheduler.currentTime)
        assertFalse(task.isCompleted)
        slow.complete(Unit)
        task.join()
        assertEquals(listOf("p0", "p1", "p2"), receipts.last().pages.map { it.requestId })
    }
}
