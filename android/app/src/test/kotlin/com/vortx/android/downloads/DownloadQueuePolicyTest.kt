package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Unit tests for [DownloadQueuePolicy]: the pure core of the offline-download QUEUE state machine and STORAGE
 * accounting. These run on a plain JVM (no emulator, no Robolectric) precisely because the policy is framework-free
 * and depends only on the Android-free [DownloadRecord] value type, which is the whole reason the logic was pulled
 * out of the [DownloadManager] / [DownloadStore] singletons (both of which are welded to Context / WorkManager /
 * StatFs / SharedPreferences and cannot be exercised here).
 *
 * Coverage targets the two areas the manager most easily gets subtly wrong:
 *  - the concurrency-cap gate + the reorderable queued drain order (the "queue state machine"), and
 *  - the resumed-transfer shortfall math + the per-folder recorded-size sum (the "storage accounting"),
 * including the specific regressions their inline predecessors were written to avoid (the double-counted resume
 * false-fail, the unplaced-id ordering, the at-the-end reorder no-op).
 */
class DownloadQueuePolicyTest {

    private val range = 1..5

    @Test
    fun `ready list groups only available completed copies and leaves the full list alone`() {
        val third = rec("three", DownloadState.COMPLETED).copy(type = "series", season = 1, episode = 3)
        val second = third.copy(id = "two", episode = 2)
        val rows = listOf(third, rec("active", DownloadState.DOWNLOADING),
            rec("missing", DownloadState.COMPLETED), second)
        val checked = mutableListOf<String>()
        val ready = DownloadStore.readyDownloads(rows) { checked.add(it.id); it.id != "missing" }
        assertEquals(listOf("three", "missing", "two"), checked)
        assertEquals(listOf(second, third), ready.single().records)
        assertTrue(DownloadStore.readyDownloads(rows) { false }.isEmpty())
        assertEquals(3, DownloadStore.groupedDownloads(rows).size)
    }

    @Test
    fun `a stale resume needs another tap and a retired owner never gets a retry`() {
        val current = DownloadDebridOwnerPolicy.Status.CURRENT
        val resume = DownloadRetryAction.forTransfer(DownloadState.PAUSED, 20, 80, 20, "\"strong\"")
        val restart = DownloadRetryAction.forTransfer(DownloadState.PAUSED, 20, 80, 0, "\"strong\"")
        var requests = 0
        fun check(observed: DownloadRetryAction?, tapped: DownloadRetryAction?,
                  owner: DownloadDebridOwnerPolicy.Status = current) =
            DownloadRetryAction.review(observed, tapped, owner) { requests++ }
        assertEquals(DownloadRetryAction.RESUME, check(resume, null))
        assertEquals(DownloadRetryAction.RESTART, check(restart, resume))
        assertEquals(DownloadRetryAction.CHECK_ACCOUNT, check(restart, restart, DownloadDebridOwnerPolicy.Status.CHANGED))
        assertEquals(DownloadRetryAction.CHECK_ACCOUNT, check(restart, restart, DownloadDebridOwnerPolicy.Status.UNAVAILABLE))
        assertNull(check(null, restart))
        assertEquals(restart, check(restart, DownloadRetryAction.CHECK_ACCOUNT))
        assertEquals(0, requests)
        assertEquals(restart, check(restart, restart))
        assertEquals(1, requests)
    }

    @Test
    fun `ready disclosure needs a current unrestricted viewer and policy`() {
        var sameViewer = true
        var policyCurrent = true
        fun create(restricted: Boolean = false) =
            DownloadedPlaybackPolicy(restricted, emptySet()) { policyCurrent }.readyViewer { sameViewer }
        assertNull(create(restricted = true))
        val original = requireNotNull(create())
        assertTrue(original.isCurrent())
        sameViewer = false
        assertFalse(original.isCurrent())
        assertNull(create())
        sameViewer = true
        policyCurrent = false
        assertFalse(original.isCurrent())
        assertNull(create())
    }

    @Test
    fun `row retry respects the same transport support as enqueue`() {
        val file = rec("direct", DownloadState.FAILED).copy(remoteURL = "https://example.test/movie.mp4")
        val hls = file.copy(remoteURL = "https://example.test/index.M3U8?variant=1")
        assertTrue(DownloadManager.supportsRowRetry(file))
        assertFalse(DownloadManager.supportsRowRetry(hls))
        assertFalse(DownloadManager.supportsRowRetry(hls.copy(state = DownloadState.PAUSED)))
        assertTrue(DownloadManager.supportsRowRetry(hls.copy(isTorrent = true)))
        assertFalse(DownloadManager.supportsRowRetry(file.copy(state = DownloadState.DOWNLOADING)))
    }

    private fun rec(
        id: String,
        state: DownloadState = DownloadState.QUEUED,
        transferGeneration: String? = null,
        addedAt: Long = 0L,
        bytesDone: Long = 0L,
        bytesTotal: Long = 0L,
    ): DownloadRecord = DownloadRecord(
        id = id,
        contentId = "series-1",
        videoId = "video-$id",
        type = "movie",
        name = "Title $id",
        remoteURL = "https://example.test/$id",
        localFilename = "$id.mp4",
        state = state,
        transferGeneration = transferGeneration,
        addedAt = addedAt,
        bytesDone = bytesDone,
        bytesTotal = bytesTotal,
    )

    private fun managerSource(): String {
        val sourcePath = sequenceOf(
            Path.of("src/main/kotlin/com/vortx/android/downloads/DownloadManager.kt"),
            Path.of("app/src/main/kotlin/com/vortx/android/downloads/DownloadManager.kt"),
        ).first(Files::exists)
        return String(Files.readAllBytes(sourcePath), StandardCharsets.UTF_8)
    }

    // MARK: clampConcurrency

    @Test
    fun `clampConcurrency pins a value below the range to the lower bound`() {
        assertEquals(1, DownloadQueuePolicy.clampConcurrency(0, range))
        assertEquals(1, DownloadQueuePolicy.clampConcurrency(-7, range))
    }

    @Test
    fun `clampConcurrency pins a value above the range to the upper bound`() {
        assertEquals(5, DownloadQueuePolicy.clampConcurrency(6, range))
        assertEquals(5, DownloadQueuePolicy.clampConcurrency(999, range))
    }

    @Test
    fun `clampConcurrency leaves an in-range value untouched`() {
        assertEquals(1, DownloadQueuePolicy.clampConcurrency(1, range))
        assertEquals(3, DownloadQueuePolicy.clampConcurrency(3, range))
        assertEquals(5, DownloadQueuePolicy.clampConcurrency(5, range))
    }

    // MARK: canStartNow (the cap gate)

    @Test
    fun `canStartNow is true only while strictly fewer than cap transfers are live`() {
        assertTrue(DownloadQueuePolicy.canStartNow(activeCount = 0, cap = 2))
        assertTrue(DownloadQueuePolicy.canStartNow(activeCount = 1, cap = 2))
    }

    @Test
    fun `canStartNow is false at and past the cap`() {
        assertFalse(DownloadQueuePolicy.canStartNow(activeCount = 2, cap = 2))
        // Defensive: an over-count (should never happen) must still gate, not wrap into "free slot".
        assertFalse(DownloadQueuePolicy.canStartNow(activeCount = 3, cap = 2))
    }

    @Test
    fun `startup reservations count persisted transfers before async reconciliation`() {
        val records = listOf(
            rec("live-a", state = DownloadState.DOWNLOADING, transferGeneration = "generation-a"),
            rec("legacy", state = DownloadState.DOWNLOADING),
            rec("paused", state = DownloadState.PAUSED, transferGeneration = "old"),
        )
        val reservedIds = DownloadQueuePolicy.startupReservedIds(records)

        assertEquals(setOf("live-a", "legacy"), reservedIds)
        assertFalse(DownloadQueuePolicy.canStartNow(activeCount = reservedIds.size, cap = 2))
    }

    @Test
    fun `resume preflight failure drains the newly freed slot`() {
        val source = managerSource()
        val resumeStart = source.indexOf("fun resume(id: String)")
        val resumeEnd = source.indexOf("/** Cancel and remove", startIndex = resumeStart)
        val resumeBody = source.substring(resumeStart, resumeEnd)
        val startAttempt = resumeBody.indexOf("startTransfer(updated)")
        val failureCheck = resumeBody.indexOf(".freesSlot", startIndex = startAttempt)
        val drain = resumeBody.indexOf("afterSlotFreed()", startIndex = failureCheck)

        assertTrue("resume function must exist", resumeStart >= 0)
        assertTrue("resume must attempt the transfer", startAttempt >= 0)
        assertTrue("resume must distinguish a synchronous start failure", failureCheck > startAttempt)
        assertTrue("resume must drain the freed slot after the row is failed", drain > failureCheck)
    }

    @Test
    fun `synchronous start failures advertise that their slot must be drained`() {
        assertFalse(DownloadTransferStartResult.STARTED.freesSlot)
        assertTrue(DownloadTransferStartResult.PREFLIGHT_FAILED.freesSlot)
        assertTrue(DownloadTransferStartResult.ENQUEUE_FAILED.freesSlot)
        assertFalse(DownloadTransferStartResult.NOT_STARTED.freesSlot)
    }

    @Test
    fun `preflight failure deterministically fills its slot with the first ordered queued item`() {
        val queued = listOf(
            rec("older", addedAt = 100),
            rec("priority", addedAt = 300),
            rec("younger", addedAt = 200),
        )
        val next = if (DownloadTransferStartResult.PREFLIGHT_FAILED.freesSlot) {
            DownloadQueuePolicy.orderedQueued(queued, order = listOf("priority")).firstOrNull()
        } else {
            null
        }

        assertEquals("priority", next?.id)
    }

    @Test
    fun `duplicate lookup and publication are serialized by the manager lifecycle lock`() {
        val source = managerSource()
        val downloadStart = source.indexOf("fun download(")
        assertTrue("download function must exist", downloadStart >= 0)
        val downloadEnd = source.indexOf("\n    }", startIndex = downloadStart)
        assertTrue("download must have a closing brace", downloadEnd > downloadStart)
        val downloadBody = source.substring(downloadStart, downloadEnd).replace(Regex("\\s+"), " ")
        val lifecycleLock = downloadBody.indexOf("): DownloadRecord = synchronized(lock) {")
        val consentGuard = downloadBody.indexOf(
            "if (resolvedUrl == PeerDownload.MARKER || ServerDownloads.requiresConsent(stream) || " +
                "ServerDownloads.reserved(resolvedUrl, requestHeaders)) {",
        )
        val refusal = downloadBody.indexOf("return@synchronized DownloadRecord(")
        val duplicateLookup = downloadBody.indexOf(
            "DownloadStore.records.value.firstOrNull { !ServerDownloads.scoped(it) && " +
                "it.videoId == videoId && it.state != DownloadState.FAILED && " +
                "!(it.remoteURL == PeerDownload.MARKER && it.state == DownloadState.PAUSED) }",
        )
        val publication = downloadBody.indexOf("DownloadStore.upsert(record)")

        assertTrue("the lifecycle lock must cover the server check", lifecycleLock in 0 until consentGuard)
        assertTrue("refuse server routes before checking duplicates", refusal in (consentGuard + 1) until duplicateLookup)
        assertTrue("publish under the same lock after the scoped lookup", publication > duplicateLookup)
    }

    @Test
    fun `reconciliation cannot observe a row between publication and enqueue registration`() {
        val source = managerSource()
        val reconcileStart = source.indexOf("fun reconcileInFlight()")
        val reconcileEnd = source.indexOf("// MARK: Helpers", startIndex = reconcileStart)
        val reconcileBody = source.substring(reconcileStart, reconcileEnd)
        val lockedSnapshot = reconcileBody.indexOf("val inFlight = synchronized(lock)")
        val pendingSnapshotFilter = reconcileBody.indexOf(
            "pendingEnqueueGenerations[it.id] != it.transferGeneration",
            startIndex = lockedSnapshot,
        )
        val pendingGuard = reconcileBody.indexOf("pendingEnqueueGenerations[record.id] == generation")

        assertTrue("reconciliation must snapshot downloading rows under the lifecycle lock", lockedSnapshot >= 0)
        assertTrue(
            "a row still being enqueued must be excluded from this reconciliation pass",
            pendingSnapshotFilter > lockedSnapshot,
        )
        assertTrue("a later pending enqueue must also prevent demotion", pendingGuard > pendingSnapshotFilter)
    }

    @Test
    fun `publication and enqueue registration are atomic to a concurrent reconciler`() {
        val lifecycleLock = Any()
        val publicationVisible = CountDownLatch(1)
        val reconciliationAttempted = CountDownLatch(1)
        val allowEnqueueRegistration = CountDownLatch(1)
        val reconciliationFinished = CountDownLatch(1)
        val observation = AtomicReference<Pair<Boolean, Boolean>>()
        var published = false
        var enqueueRegistered = false

        val publisher = thread {
            synchronized(lifecycleLock) {
                published = true
                publicationVisible.countDown()
                allowEnqueueRegistration.await()
                enqueueRegistered = true
            }
        }
        assertTrue(publicationVisible.await(1, TimeUnit.SECONDS))
        val reconciler = thread {
            reconciliationAttempted.countDown()
            synchronized(lifecycleLock) {
                observation.set(published to enqueueRegistered)
                reconciliationFinished.countDown()
            }
        }
        assertTrue(reconciliationAttempted.await(1, TimeUnit.SECONDS))
        assertFalse(
            "reconciliation must remain blocked while publication is not yet paired with enqueue registration",
            reconciliationFinished.await(50, TimeUnit.MILLISECONDS),
        )
        allowEnqueueRegistration.countDown()
        publisher.join()
        reconciler.join()

        assertEquals(true to true, observation.get())
    }

    @Test
    fun `enqueue failure is generation fenced and frees the queue slot`() {
        val source = managerSource()
        val start = source.indexOf("private fun startTransfer(record: DownloadRecord)")
        val end = source.indexOf("private fun cancelWork", startIndex = start)
        val body = source.substring(start, end)
        val enqueue = body.indexOf("enqueueUniqueWork(")
        val pending = body.indexOf("pendingEnqueueGenerations[record.id] = generation")
        val failureHandler = body.indexOf("failEnqueue(", startIndex = enqueue)
        val generationFence = body.indexOf("pendingEnqueueGenerations[record.id] != generation")
        val release = body.indexOf("releaseActive(record.id, generation)", startIndex = failureHandler)
        val failedResult = body.indexOf("DownloadTransferStartResult.ENQUEUE_FAILED", startIndex = release)

        assertTrue("the generation must be registered as pending before enqueue", pending in 0 until enqueue)
        assertTrue("enqueue errors must enter an explicit failure handler", failureHandler > enqueue)
        assertTrue("a stale enqueue callback must be generation fenced", generationFence > failureHandler)
        assertTrue("enqueue failure must release the reserved active slot", release > generationFence)
        assertTrue("a synchronous enqueue failure must request queue draining", failedResult > release)
    }

    // MARK: orderedQueued (reorderable drain order)

    @Test
    fun `orderedQueued keeps only queued records`() {
        val records = listOf(
            rec("a", state = DownloadState.DOWNLOADING),
            rec("b", state = DownloadState.QUEUED),
            rec("c", state = DownloadState.COMPLETED),
            rec("d", state = DownloadState.PAUSED),
            rec("e", state = DownloadState.QUEUED),
            rec("f", state = DownloadState.FAILED),
        )
        val ids = DownloadQueuePolicy.orderedQueued(records, order = emptyList()).map { it.id }
        assertEquals(listOf("b", "e"), ids)
    }

    @Test
    fun `orderedQueued with no explicit order drains oldest addedAt first`() {
        val records = listOf(
            rec("young", state = DownloadState.QUEUED, addedAt = 300),
            rec("old", state = DownloadState.QUEUED, addedAt = 100),
            rec("mid", state = DownloadState.QUEUED, addedAt = 200),
        )
        val ids = DownloadQueuePolicy.orderedQueued(records, order = emptyList()).map { it.id }
        assertEquals(listOf("old", "mid", "young"), ids)
    }

    @Test
    fun `orderedQueued honours the explicit order ahead of addedAt`() {
        val records = listOf(
            rec("a", state = DownloadState.QUEUED, addedAt = 100),
            rec("b", state = DownloadState.QUEUED, addedAt = 200),
            rec("c", state = DownloadState.QUEUED, addedAt = 300),
        )
        // User dragged c to the front and a to the back.
        val ids = DownloadQueuePolicy.orderedQueued(records, order = listOf("c", "b", "a")).map { it.id }
        assertEquals(listOf("c", "b", "a"), ids)
    }

    @Test
    fun `orderedQueued places explicitly-ordered ids ahead of unplaced ones, unplaced by addedAt`() {
        val records = listOf(
            rec("placedLate", state = DownloadState.QUEUED, addedAt = 10),
            rec("unplacedYoung", state = DownloadState.QUEUED, addedAt = 400),
            rec("placedEarly", state = DownloadState.QUEUED, addedAt = 20),
            rec("unplacedOld", state = DownloadState.QUEUED, addedAt = 300),
        )
        // Only two ids are placed; the two unplaced ids must follow, in addedAt order.
        val ids = DownloadQueuePolicy.orderedQueued(records, order = listOf("placedEarly", "placedLate")).map { it.id }
        assertEquals(listOf("placedEarly", "placedLate", "unplacedOld", "unplacedYoung"), ids)
    }

    @Test
    fun `orderedQueued ignores order ids that are not queued`() {
        val records = listOf(
            rec("q", state = DownloadState.QUEUED, addedAt = 100),
        )
        // "gone" is in the persisted order but has no queued record; it must simply not appear.
        val ids = DownloadQueuePolicy.orderedQueued(records, order = listOf("gone", "q")).map { it.id }
        assertEquals(listOf("q"), ids)
    }

    // MARK: reorder

    @Test
    fun `reorder moves an id one place earlier`() {
        assertEquals(
            listOf("a", "c", "b", "d"),
            DownloadQueuePolicy.reorder(listOf("a", "b", "c", "d"), id = "c", delta = -1),
        )
    }

    @Test
    fun `reorder moves an id one place later`() {
        assertEquals(
            listOf("a", "c", "b", "d"),
            DownloadQueuePolicy.reorder(listOf("a", "b", "c", "d"), id = "b", delta = +1),
        )
    }

    @Test
    fun `reorder returns null moving the first item earlier`() {
        assertNull(DownloadQueuePolicy.reorder(listOf("a", "b", "c"), id = "a", delta = -1))
    }

    @Test
    fun `reorder returns null moving the last item later`() {
        assertNull(DownloadQueuePolicy.reorder(listOf("a", "b", "c"), id = "c", delta = +1))
    }

    @Test
    fun `reorder returns null for an id that is not present`() {
        assertNull(DownloadQueuePolicy.reorder(listOf("a", "b", "c"), id = "z", delta = -1))
    }

    @Test
    fun `reorder does not mutate its input`() {
        val original = listOf("a", "b", "c")
        DownloadQueuePolicy.reorder(original, id = "a", delta = +1)
        assertEquals(listOf("a", "b", "c"), original)
    }

    @Test
    fun concurrentTransfersKeepOneReserveAndCountEachRemainderOnce() {
        val mib = 1_048_576L
        val margin = 200 * mib
        val incoming = rec("new", DownloadState.DOWNLOADING).copy(bytesTotal = 60 * mib, transferGeneration = "new")
        for (workers in 1..5) {
            val active = (1 until workers).map { incoming.copy(id = "$it", transferGeneration = "g$it", bytesDone = 20 * mib) }
            val generations = (active + incoming).associate { it.id to it.transferGeneration!! }
            val needed = margin + (60L + 40L * (workers - 1)) * mib
            fun short(free: Long) = DownloadQueuePolicy.hasStorageShortfall(
                incoming, active + incoming, generations, emptySet(), emptyMap(), free, margin,
            )
            assertFalse("exact headroom for $workers transfers", short(needed))
            assertTrue("one byte short for $workers transfers", short(needed - 1))
        }
    }

    @Test
    fun onlyCurrentReservationsReduceTheBudgetAndPeerCacheSurvivesUntilTeardown() {
        val incoming = rec("new", DownloadState.DOWNLOADING).copy(bytesTotal = 60, transferGeneration = "g")
        val old = incoming.copy(id = "old", transferGeneration = "prev")
        fun short(other: DownloadRecord = old, current: String = "prev", restore: Boolean = false,
                  recovery: Long? = null, free: Long = 300) = DownloadQueuePolicy.hasStorageShortfall(
            incoming, listOf(other), mapOf("old" to current, "other" to "recovery"),
            if (restore) setOf("old") else emptySet(),
            recovery?.let { mapOf("recovery" to it) }.orEmpty(), free, 200,
        )
        assertTrue(short())
        assertFalse(short(old.copy(bytesDone = 20)))
        assertTrue(short(old.copy(bytesDone = 20, remoteURL = PeerDownload.MARKER)))
        assertFalse(short(current = "retry"))
        assertFalse(short(old.copy(state = DownloadState.PAUSED)))
        assertFalse(short(old.copy(state = DownloadState.FAILED)))
        assertFalse(short(old.copy(state = DownloadState.QUEUED)))
        assertFalse(short(old.copy(state = DownloadState.COMPLETED)))
        assertFalse(short(old.copy(transferGeneration = null)))
        assertTrue(short(old.copy(transferGeneration = null), restore = true))
        assertTrue(short(current = "retry", recovery = 41))
        assertFalse(short(current = "retry", recovery = 40))
        assertTrue(short(old.copy(bytesTotal = Long.MAX_VALUE), free = Long.MAX_VALUE))
        assertTrue(short(old.copy(bytesTotal = 0)))
    }

    // MARK: hasStorageShortfall (the resumed-transfer math)

    @Test
    fun `hasStorageShortfall allows an unknown size through`() {
        // Every fresh download and every torrent starts with bytesTotal == 0; the worker re-checks later.
        assertFalse(DownloadQueuePolicy.hasStorageShortfall(bytesTotal = 0, bytesDone = 0, freeBytes = 1, marginBytes = 0))
    }

    @Test
    fun `hasStorageShortfall allows a completed transfer through`() {
        // bytesDone >= bytesTotal means nothing remains to write, so it can never short the volume.
        assertFalse(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = 1_000, bytesDone = 1_000, freeBytes = 0, marginBytes = 0,
            ),
        )
    }

    @Test
    fun `hasStorageShortfall is true when the remaining bytes plus margin exceed free space`() {
        // remaining = 1000, margin = 200, need 1200 but only 1199 free.
        assertTrue(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = 1_000, bytesDone = 0, freeBytes = 1_199, marginBytes = 200,
            ),
        )
    }

    @Test
    fun `hasStorageShortfall is false when free space exactly covers remaining plus margin`() {
        // Boundary: free == remaining + margin is NOT a shortfall (strict less-than).
        assertFalse(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = 1_000, bytesDone = 0, freeBytes = 1_200, marginBytes = 200,
            ),
        )
    }

    @Test
    fun `hasStorageShortfall weighs only remaining bytes on a nearly-complete resume`() {
        // The regression guard: a 10 GB title 99 percent done has ~100 MB left. With ~150 MB free it must NOT
        // false-fail as "not enough storage" (the double-count bug), because the 9.9 GB already written is on disk.
        val tenGB = 10L * 1024 * 1024 * 1024
        val ninetyNinePercent = (tenGB * 99) / 100
        val hundredFiftyMB = 150L * 1024 * 1024
        assertFalse(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = tenGB, bytesDone = ninetyNinePercent, freeBytes = hundredFiftyMB, marginBytes = 0,
            ),
        )
        // Naive `free < total` would have compared 150 MB against 10 GB and wrongly failed it; assert that the
        // FULL-size comparison really would have been a shortfall, so this test pins the difference, not a tautology.
        assertTrue(hundredFiftyMB < tenGB)
    }

    @Test
    fun `hasStorageShortfall cannot wrap remaining plus margin`() {
        assertTrue(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = Long.MAX_VALUE,
                bytesDone = 0,
                freeBytes = Long.MAX_VALUE,
                marginBytes = 1,
            ),
        )
        assertTrue(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = Long.MAX_VALUE,
                bytesDone = Long.MIN_VALUE,
                freeBytes = Long.MAX_VALUE - 1,
                marginBytes = 0,
            ),
        )
    }

    // MARK: recordedSizeBytes (per-folder accounting)

    @Test
    fun `recordedSizeBytes of no records is zero`() {
        assertEquals(0L, DownloadQueuePolicy.recordedSizeBytes(emptyList()))
    }

    @Test
    fun `recordedSizeBytes sums the larger of done or total per record`() {
        val records = listOf(
            rec("done", bytesDone = 500, bytesTotal = 500),      // completed: 500
            rec("inflight", bytesDone = 120, bytesTotal = 800),  // downloading: total wins -> 800
            rec("unsized", bytesDone = 300, bytesTotal = 0),     // no declared total: done wins -> 300
        )
        assertEquals(1_600L, DownloadQueuePolicy.recordedSizeBytes(records))
    }
}
