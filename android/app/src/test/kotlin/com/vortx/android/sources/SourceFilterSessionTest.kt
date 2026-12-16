package com.vortx.android.sources

import com.vortx.android.debrid.LibrarySourceCheck
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.components.LibrarySourceSelection
import com.vortx.android.ui.components.SourceFilterRows
import com.vortx.android.ui.components.SourceFilterSession
import com.vortx.android.ui.components.SourceFilterWork
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class SourceFilterSessionTest {
    private val rows = List(96) { n ->
        StreamSource("same", "Add-on", if (n % 2 == 0) "Kestrel 2160p HDR10 HEVC #$n" else "Egret 720p AVC #$n",
            isTorrent = true, infoHash = (n+1).toString(16).padStart(40, '0'),
            accountConfirmedCacheRevision = if (n == 0) 17L else null)
    }
    private val groups = listOf(StreamGroup("first", rows), StreamGroup("empty", emptyList()))
    private val first = SourceQuickFilters(search = SourceSearchQuery("kes"))

    @Test fun allClearAndCacheOnlyAreImmediateWithoutStartingTextOrFormatWork() {
        val worker = SourceFilterSession(groups, { error("Unrequested search facts") })
        assertSame(groups, worker.immediate(SourceQuickFilters(), 17))
        assertSame(groups, worker.immediate(first.copy(search = SourceSearchQuery("  ... ")), 17))
        val cache = SourceQuickFilters(cache = SourceCacheFacet.CONFIRMED)
        assertSame(rows[0], worker.immediate(cache, 17)!!.first().streams.single())
        assertTrue(worker.immediate(cache, 18)!!.first().streams.isEmpty())
        assertNull(worker.immediate(first, 17))
        assertNull(worker.immediate(SourceQuickFilters(codec = SourceCodecFacet.HEVC), 17))
        assertNull(worker.immediate(SourceQuickFilters(range = SourceRangeFacet.HDR10), 17))
    }

    @Test fun expensiveReadsLeaveTheCallerAndReturnOnlyExactOrderedRows() = runBlocking {
        val caller = Thread.currentThread()
        val reads = AtomicInteger()
        val worker = SourceFilterSession(groups, {
            assertNotSame(caller, Thread.currentThread())
            reads.incrementAndGet()
            listOf("Dolby Vision")
        })
        val result = worker.resolve(first.copy(search = SourceSearchQuery("DV kes"), codec = SourceCodecFacet.HEVC), 17)
        assertEquals(listOf("first","empty"), result.map { it.addon })
        assertSame(groups.last(), result.last())
        assertEquals(48, result.first().streams.size)
        result.first().streams.forEachIndexed { n, source -> assertSame(rows[n * 2], source) }
        val found = worker.resolve(first.copy(search = SourceSearchQuery("egret")), 17)
        assertSame(rows[1], found.first().streams.first())
        assertEquals(rows.size, reads.get())
    }

    @Test fun cancellationStopsAtTheNextRowAndTheNextQueryReusesCompletedDocuments() = runBlocking {
        val entered = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val reads = AtomicInteger()
        val worker = SourceFilterSession(groups, {
            if (reads.incrementAndGet() == 1) {
                entered.complete(Unit)
                check(release.await(3, TimeUnit.SECONDS))
            }
            emptyList()
        })
        var stale = false
        val previous = launch(Dispatchers.Default) {
            worker.resolve(first, 17)
            stale = true
        }
        try {
            withTimeout(3000) { entered.await() }
            previous.cancel()
            assertSame(groups, worker.immediate(SourceQuickFilters(), 17))
        } finally {
            release.countDown()
        }
        previous.join()
        assertFalse(stale)
        assertEquals(1, reads.get())
        assertSame(rows[1], worker.resolve(first.copy(search = SourceSearchQuery("eg")), 17).first().streams.first())
        assertEquals(rows.size, reads.get())
    }

    @Test fun retiringTheViewerDuringParsingNeverPublishesOrReachesAnotherRow() = runBlocking {
        val reads = AtomicInteger()
        val worker = SourceFilterSession(groups, { reads.incrementAndGet(); emptyList() }, { reads.get() == 0 })
        assertTrue(runCatching { worker.resolve(first, 17) }.exceptionOrNull() is CancellationException)
        assertEquals(1, reads.get())
        val last = listOf(StreamGroup("last", listOf(rows[0])))
        var valid = true
        val retiring = SourceFilterSession(last, { valid = false; emptyList() }, { valid })
        assertTrue(runCatching { retiring.resolve(first, 17) }.exceptionOrNull() is CancellationException)
    }

    @Test fun aDecorationReadsOnlyTheReplacedSourceAndNeverReusesAResultOrAnOldAddOnName() = runBlocking {
        val reads = AtomicInteger()
        val work = SourceFilterWork()
        fun session(input: List<StreamGroup>, owner: SourceFilterWork = work) = SourceFilterSession(
            input, { reads.incrementAndGet(); listOf("4K") }, work = owner,
        )
        val old = session(groups)
        old.resolve(first, 17)
        assertEquals(96, reads.get())
        val decorated = markAccountConfirmedCache(groups, setOf(rows.first().infoHash!!, rows[2].infoHash!!), 17L)
        val next = session(decorated)
        val filtered = next.resolve(first.copy(cache = SourceCacheFacet.CONFIRMED), 17)
        assertEquals(2, filtered.first().streams.size)
        assertSame(decorated.first().streams[2], filtered.first().streams.last())
        assertEquals(97, reads.get())
        val renamed = listOf(decorated.first().copy(addon = "new name"))
        val otherName = session(renamed)
        assertTrue(otherName.resolve(first.copy(search = SourceSearchQuery("first")), 17).first().streams.isEmpty())
        assertEquals(193, reads.get())
        session(renamed, SourceFilterWork()).resolve(first, 17)
        assertEquals(289, reads.get())
        java.lang.ref.Reference.reachabilityFence(old)
        java.lang.ref.Reference.reachabilityFence(next)
    }

    @Test fun pendingSearchKeepsTheLibraryKeyOnlyForTheExactSameOrderedMembers() = runBlocking {
        val worker = SourceFilterSession(groups, { emptyList() })
        val selection = LibrarySourceSelection()
        val firstPass = worker.resolve(first, 17)
        val ready = checkNotNull(selection.project(firstPass))
        selection.commit(ready)
        assertSame(ready, selection.project(null))
        val same = worker.resolve(first.copy(search = SourceSearchQuery("kes 2160p")), 17)
        assertNotSame(firstPass.first(), same.first())
        assertSame(ready, selection.project(same))
        assertSame(firstPass, ready.groups)
        val identicalCopies = same.map { it.copy(streams = it.streams.map { row -> row.copy() }) }
        assertEquals(same, identicalCopies)
        assertNotSame(ready, selection.project(identicalCopies))
        assertNotSame(ready, selection.project(same.reversed()))
        assertNotSame(ready, selection.project(same.map { it.copy(streams = it.streams.reversed()) }))
        assertNotSame(ready, selection.project(same.map { it.copy(base = "changed") }))
        // An abandoned recomposition cannot steal the preceding check. Nor can a new owner inherit it.
        assertSame(ready, selection.project(null))
        assertNull(LibrarySourceSelection().project(null))
        val different = checkNotNull(selection.project(worker.resolve(first.copy(search = SourceSearchQuery("eg")), 17)))
        assertNotSame(ready, different)
        selection.commit(different)
        assertSame(different, selection.project(null))
        assertNotSame(ready, selection.project(same))
        val empty = checkNotNull(selection.project(emptyList()))
        assertNotSame(different, empty)
        selection.commit(empty)
        assertSame(empty, selection.project(null))
    }

    @Test fun pendingLocalWorkPreservesOneInFlightLibraryReadAndNeverExtendsItsExpiry() = runBlocking {
        val row = rows[0].copy(filename = "Kestrel.mkv", videoSize = 1000L, fileIdx = 2)
        val initial = listOf(StreamGroup("first", listOf(row)))
        val selection = LibrarySourceSelection()
        val lease = checkNotNull(selection.project(initial))
        selection.commit(lease)
        val resume = CompletableDeferred<Unit>()
        var reads = 0
        val check = LibrarySourceCheck(listOf(row), { selection.project(null) === lease }) { requested, _ ->
            reads++
            resume.await()
            requested
        }
        val inFlight = async(start = CoroutineStart.UNDISPATCHED) { check.matches { true } }
        assertEquals(1, reads)
        assertSame(lease, selection.project(null))
        assertFalse(inFlight.isCompleted)
        val worker = SourceFilterSession(initial, { emptyList() })
        val same = checkNotNull(selection.project(worker.resolve(first, 17)))
        selection.commit(same)
        resume.complete(Unit)
        assertSame(row, inFlight.await()!!.single())
        assertEquals(1, reads)
        assertTrue(check.valid(50L, 15_049L))
        assertFalse(check.valid(50L, 15_050L))
        selection.commit(checkNotNull(selection.project(emptyList())))
        assertFalse(check.valid(50L, 51L))
    }

    @Test fun rebuildingTheOuterListRetainsTheIndexButEqualCopiesAndReorderingRetireIt() {
        val initial = SourceFilterRows(groups)
        assertEquals(initial, SourceFilterRows(groups.filter { true }))
        assertEquals(initial.hashCode(), SourceFilterRows(groups.toList()).hashCode())
        val replacement = groups.map { it.copy(streams = it.streams.map { row -> row.copy() }) }
        assertEquals(groups, replacement)
        assertNotEquals(initial, SourceFilterRows(replacement))
        assertNotEquals(initial, SourceFilterRows(groups.reversed()))
    }
}
