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
