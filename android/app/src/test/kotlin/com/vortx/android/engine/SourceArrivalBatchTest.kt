package com.vortx.android.engine

import com.vortx.android.ui.viewmodel.EpisodeResolutionBudget
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeoutOrNull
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

    @Test fun transientFailureOfTheWatchedListingGetsOneRetryBeforeAnotherTeamCanWin() = runTest {
        val stream = VortxResourceRequest.Resource.STREAM
        for (type in listOf("movie", "series")) for (code in listOf(500, 503, 599, 403, 404, 429)) {
            val watched = leg(1, stream).let { it.copy(request = it.request.copy(type = type), watchedEpisode = true) }
            val other = leg(2, stream)
            assertEquals(50_000L, watched.budgetMs)
            assertEquals(40_000L, other.budgetMs)
            var calls = 0
            val started = testScheduler.currentTime
            val replies = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(watched, other), advanceStream = watched.addon, load = { item ->
                if (item === other) {
                    delay(200)
                    page(item)
                } else if (++calls == 1) {
                    delay(100)
                    page(item).copy(groups = listOf(VortxResourceGroup("p1", "error", null, "http", code)))
                } else {
                    delay(700)
                    page(item)
                }
            }) { replies += it }
            val retry = code >= 500
            assertEquals("$type $code", if (retry) 2 else 1, calls)
            assertEquals(retry, replies.first().waitingForWatchedEpisode)
            assertEquals(if (retry) 1_800L else 200L, testScheduler.currentTime - started)
            assertEquals(listOf("p1", "p2"), replies.last().pages.map { it.requestId })
            assertEquals(if (retry) "ready" else "error", replies.last().pages.first().groups.single().status)
        }
    }

    @Test fun aShortOutageHoldsTheWatchedListingThroughOneThreeAndSixSeconds() = runTest {
        val stream = VortxResourceRequest.Resource.STREAM
        for (type in listOf("movie", "series")) for (recovers in listOf(true, false)) {
            val watched = leg(1, stream).let { it.copy(request = it.request.copy(type = type), watchedEpisode = true) }
            val other = leg(2, stream)
            val started = testScheduler.currentTime
            val asks = mutableListOf<Long>()
            val replies = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(other, watched), advanceStream = watched.addon, load = { item ->
                if (item === other) {
                    delay(50L)
                    page(item)
                } else {
                    val age = testScheduler.currentTime - started
                    asks += age
                    if (recovers && age >= 5_000L) page(item)
                    else page(item).copy(groups = listOf(VortxResourceGroup("p1", "error", null, "http", 503)))
                }
            }) { replies += it }
            assertEquals(listOf(0L, 1_000L, 4_000L, 10_000L), asks)
            assertEquals(listOf(true, false), replies.map { it.waitingForWatchedEpisode })
            assertEquals(if (recovers) "ready" else "error", replies.last().pages.last().groups.single().status)
        }
    }

    @Test fun aSecondUnavailableReplyCannotRestartTheBudgetOrWidenAnOrdinaryLookup() = runTest {
        val stream = VortxResourceRequest.Resource.STREAM
        for (watched in listOf(true, false)) {
            val start = testScheduler.currentTime
            var calls = 0
            val leg = leg(1, stream).copy(watchedEpisode = watched)
            val receipts = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(leg), advanceStream = leg.addon, load = { item ->
                delay(if (++calls == 1) 10_000L else 60_000L)
                page(item).copy(groups = listOf(VortxResourceGroup("p1", "error", null, "http", 502)))
            }) { receipts += it }
            assertEquals(if (watched) 2 else 1, calls)
            assertEquals(if (watched) 50_000L else 10_000L, testScheduler.currentTime - start)
            assertFalse(receipts.single().pending)
        }
    }

    @Test fun aHedgedMovieAcceptsOnlyTheWinningIdentifier() = runTest {
        val preferred = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "movie", "tt700001")
        val fallback = preferred.copy(id = "tmdb:123")
        val watched = NativeProviderLeg(preferred, leg(1, preferred.resource).addon, fallback, watchedEpisode = true)
        var seen = 0
        var result: VortxResourceSnapshot? = null
        collectNativeProviderBatch(listOf(watched), advanceStream = watched.addon, load = { item ->
            when {
                item.request == fallback -> { delay(20_000); page(item) }
                ++seen == 1 -> { delay(18_000); page(item).copy(singleEmptyStream = true) }
                else -> { delay(2_000); page(item) }
            }
        }) { result = it.pages.singleOrNull() }
        assertEquals(2, seen)
        assertEquals(27_000L, testScheduler.currentTime)
        assertEquals(preferred, result?.request)
        assertEquals(preferred, watched.servedRequest)
    }

    @Test fun coldNextKeepsTheOriginalWatchedReadWhenItsPeerIsRefusedOrSilent() = runTest {
        val watched = leg(1, VortxResourceRequest.Resource.STREAM).copy(watchedEpisode = true)
        val good = page(watched)
        for (silent in listOf(false, true)) {
            val start = testScheduler.currentTime
            val budget = EpisodeResolutionBudget(nowMs = { testScheduler.currentTime },
                sourceMs = EpisodeResolutionBudget.WANTED_ADDON_SOURCE_MS)
            var calls = 0
            var refreshes = 0
            val pages = budget.collectRanked(advance = true, watchedDirect = true, isCurrent = { true },
                refresh = { refreshes++; true }) { remaining ->
                val replies = mutableListOf<VortxResourceSnapshot>()
                withTimeoutOrNull(remaining()) {
                    collectNativeProviderBatch(listOf(watched), advanceStream = watched.addon, load = {
                        val first = ++calls == 1
                        delay(if (first) 32_000L else if (silent) 60_000L else 1_000L)
                        if (first) good else good.copy(groups = listOf(VortxResourceGroup("p1", "error", null, "http", 429)))
                    }) { update -> replies += update.pages.filter { it.groups.single().status == "ready" } }
                }
                replies
            }
            assertEquals(listOf(good), pages)
            assertEquals(0, refreshes)
            assertEquals(2, calls)
            assertEquals(32_000L, testScheduler.currentTime - start)
        }
    }

    @Test fun aWatchedInstallationGetsOneSettlementAcrossTwoReadsAndAnUnrelatedFastReply() = runTest {
        val stream = VortxResourceRequest.Resource.STREAM
        val other = leg(0, stream)
        val watched = leg(1, stream).copy(watchedEpisode = true)
        for ((original, second, expected) in listOf(
            Triple(10_000L, 0L, 10_000L), Triple(30_000L, 14_000L, 30_000L),
            Triple(39_000L, 2_000L, 27_000L), Triple(100_000L, 100_000L, 50_000L),
        )) {
            val start = testScheduler.currentTime
            val calls = mutableListOf<Long>()
            var rival = 0
            var open = 0
            val updates = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(other, watched), advanceStream = watched.addon, load = { leg ->
                if (leg === other) {
                    rival++
                    delay(1_000)
                } else {
                    calls += testScheduler.currentTime - start
                    try {
                        open++
                        delay(if (calls.size == 1) original else second)
                    } finally { open-- }
                }
                page(leg)
            }) { updates += it }
            assertEquals(if (original < 25_000) listOf(0L) else listOf(0L, 25_000L), calls)
            assertEquals(expected, testScheduler.currentTime - start)
            assertEquals(1, rival)
            assertEquals(0, open)
            assertEquals(listOf(1, 2), updates.map { it.settled })
            assertEquals(listOf(true, false), updates.map { it.waitingForWatchedEpisode })
            assertEquals(if (expected < 50_000L) listOf("p0", "p1") else listOf("p0"),
                updates.last().pages.map { it.requestId })
        }
    }

    @Test fun aLateEmptyWatchedReplyStillSettlesIfTheOtherReadNeverDelivers() = runTest {
        val watched = leg(1, VortxResourceRequest.Resource.STREAM).copy(watchedEpisode = true)
        val empty = page(watched).copy(groups = listOf(VortxResourceGroup("p1", "ready", """{"streams":[]}""", null)),
            singleEmptyStream = true)
        for (silent in listOf(false, true)) {
            val start = testScheduler.currentTime
            var calls = 0
            val replies = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(watched), advanceStream = watched.addon, load = {
                if (++calls == 1) {
                    delay(if (silent) 60_000L else 32_000L)
                    error("Unavailable")
                }
                delay(2_000L)
                empty
            }) { replies += it }
            assertEquals(empty, replies.single().pages.single())
            assertEquals(if (silent) 50_000L else 32_000L, testScheduler.currentTime - start)
        }
    }

    @Test fun onlyANonemptyWatchedReplyCanCancelTheOtherRead() = runTest {
        val watched = leg(1, VortxResourceRequest.Resource.STREAM).copy(watchedEpisode = true)
        val good = page(watched)
        val empty = good.copy(groups = listOf(good.groups.single().copy(contentJson = """{"streams":[]}""")),
            singleEmptyStream = true)
        val refused = good.copy(groups = listOf(VortxResourceGroup("p1", "error", null, "http", 429)))
        for (early in listOf(empty, refused)) for (firstIsEarly in listOf(true, false)) {
            val start = testScheduler.currentTime
            var calls = 0
            val replies = mutableListOf<NativeProviderUpdate>()
            collectNativeProviderBatch(listOf(watched), advanceStream = watched.addon, load = {
                val first = ++calls == 1
                val arrivesEarly = first == firstIsEarly
                val at = if (arrivesEarly) 27_000L else 35_000L
                delay(at - (testScheduler.currentTime - start))
                if (arrivesEarly) early else good
            }) { replies += it }
            assertEquals(2, calls)
            assertEquals(good, replies.single().pages.single())
            assertEquals(35_000L, testScheduler.currentTime - start)
        }
    }

    @Test fun aFailedSecondReadCannotDisplaceTheFirstAndRetiringThePressStopsBoth() = runTest {
        val watched = leg(1, VortxResourceRequest.Resource.STREAM).copy(watchedEpisode = true)
        for (leave in listOf(false, true)) {
            val start = testScheduler.currentTime
            var calls = 0
            var active = 0
            val replies = mutableListOf<NativeProviderUpdate>()
            val task = launch {
                collectNativeProviderBatch(listOf(watched), advanceStream = watched.addon, load = { leg ->
                    val first = ++calls == 1
                    active++
                    try {
                        delay(if (first) 35_000 else 2_000)
                        if (!first) error("Unavailable")
                        page(leg)
                    } finally { active-- }
                }) { replies += it }
            }
            testScheduler.advanceTimeBy(26_000)
            assertEquals(2, active)
            if (leave) task.cancel()
            task.join()
            assertEquals(2, calls)
            assertEquals(0, active)
            if (leave) assertTrue(replies.isEmpty()) else {
                assertEquals(35_000L, testScheduler.currentTime - start)
                assertEquals("p1", replies.single().pages.single().requestId)
            }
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
