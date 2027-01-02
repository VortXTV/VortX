package com.vortx.android.trickplay

import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerPlaybackSessionKey
import com.vortx.android.player.PreviewTimeline
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class TrickplaySessionConcurrencyTest {

    private fun request(series: Boolean): TrickplayPublication.Request {
        val identity = if (series) TrickplayPublication.SourceIdentity(true, "tt1234567", null, 1, 3)
            else TrickplayPublication.SourceIdentity(false, "tt1234567", null, null, null)
        val bucket = CommunityTrickplay.durationBucket(3_438.464)
        return requireNotNull(TrickplayPublication<String>().configure(identity, 1L, bucket))
    }

    private fun lookupKey(series: Boolean, seconds: Int): String = requireNotNull(
        CommunityTrickplay.contentKey("tt1234567", if (series) 1 else null, if (series) 3 else null, seconds.toDouble())
    )

    @Test fun exactFirstThenSixAtATimeUpToBothEdgesAndNeverAcrossTitles() = runTest {
        for ((series, limit) in listOf(true to 150, false to 300)) {
            val request = request(series)
            val exact = lookupKey(series, 3_430)
            val expected = (10..limit step 10).flatMap { delta ->
                listOf(lookupKey(series, 3_430 + delta), lookupKey(series, 3_430 - delta))
            }
            val calls = mutableListOf<String>()
            var busy = 0
            var peak = 0
            val hit = nearestPreviewMetadata(request, exact, { true }) { key ->
                calls += key
                busy++
                peak = maxOf(peak, busy)
                delay(1)
                busy--
                PreviewMetadata(404)
            }
            assertNull(hit)
            assertEquals(exact, calls.first())
            assertEquals(expected.chunked(6).map { it.toSet() }, calls.drop(1).chunked(6).map { it.toSet() })
            assertEquals(if (series) 31 else 61, calls.size)
            assertEquals(6, peak)
            assertEquals(3_430, request.durationBucket)
            assertNull(nearestPreviewMetadata(request, lookupKey(!series, 3_430), { true }) { error("wrong video") })
        }
    }

    @Test fun nearestMetadataWinsEvenWhenAFartherReplyFinishesFirst() = runTest {
        val request = request(true)
        val exact = lookupKey(true, 3_430)
        val best = byteArrayOf(1)
        var calls = 0
        assertSame(best, nearestPreviewMetadata(request, exact, { true }) { key ->
            calls++
            assertEquals(exact, key)
            PreviewMetadata(200, best)
        })
        assertEquals(1, calls)
        calls = 0
        val chosen = nearestPreviewMetadata(request, exact, { true }) { key ->
            calls++
            when (key) {
                lookupKey(true, 3_420) -> {
                    delay(20)
                    PreviewMetadata(200, best)
                }
                lookupKey(true, 3_460) -> PreviewMetadata(200, byteArrayOf(2))
                else -> PreviewMetadata(404)
            }
        }
        assertSame(best, chosen)
        assertEquals(7, calls)
        assertEquals(3_430, request.durationBucket)
    }

    @Test fun nearerPictureSurvivesAnUnrelatedFailureButNeverAnOwnershipChange() = runTest {
        val request = request(true)
        val exact = lookupKey(true, 3_430)
        val picture = byteArrayOf(3)
        for (revoke in listOf(false, true)) {
            var mounted = true
            var calls = 0
            val hit = nearestPreviewMetadata(request, exact, { mounted }) { key ->
                calls++
                when (key) {
                    lookupKey(true, 3_420) -> PreviewMetadata(200, picture)
                    lookupKey(true, 3_410) -> throw java.io.IOException()
                    lookupKey(true, 3_460) -> {
                        mounted = !revoke
                        PreviewMetadata(503)
                    }
                    else -> PreviewMetadata(404)
                }
            }
            if (revoke) assertNull(hit) else assertSame(picture, hit)
            assertEquals(7, calls)
        }
    }

    @Test fun errorsOrOwnershipLossNeverStartAnotherWave() = runTest {
        val request = request(true)
        val exact = lookupKey(true, 3_430)
        for (code in listOf(0, 200, 302, 401, 403, 410, 429, 503)) {
            var calls = 0
            assertNull(nearestPreviewMetadata(request, exact, { true }) {
                calls++
                PreviewMetadata(code)
            })
            assertEquals(1, calls)
        }
        var calls = 0
        assertNull(nearestPreviewMetadata(request, exact, { true }) { key ->
            calls++
            PreviewMetadata(if (key == lookupKey(true, 3_410)) 403 else 404)
        })
        assertEquals(7, calls)
        var mounted = true
        assertNull(nearestPreviewMetadata(request, exact, { mounted }) {
            mounted = false
            PreviewMetadata(404)
        })
        assertNull(nearestPreviewMetadata(request, exact, { mounted }) { error("detached") })
    }

    @Test fun durationJitterCannotMintAnotherDownloadBudget() {
        val budget = CommunityPreviewBudget(CommunityPreviewBudget.Load())
        val keys = List(8) { index ->
            val seconds = (180_000 + index % 2) / 1_000.0
            requireNotNull(CommunityTrickplay.contentKey("tt1234567", 1, 3, seconds))
        }
        assertEquals(1, keys.distinct().size)
        assertEquals(2, keys.count { budget.admit(it) })
        assertFalse(budget.admit("new duration bucket"))
        val otherLoad = CommunityPreviewBudget(CommunityPreviewBudget.Load())
        assertTrue(otherLoad.admit(keys.first()))
        otherLoad.settle(keys.first())
        assertFalse(otherLoad.admit(keys.first()))
        assertTrue(otherLoad.admit("new duration bucket"))
    }

    @Test fun aSettledLookupStaysSettledAcrossTimelineCorrectionsOnTheSameLoad() {
        val ref = MediaRef(isSeries = true, imdb = "tt1234567", season = 1, episode = 3)
        val source = PlayerPlaybackSessionKey(1, Playable(url = "unused", title = "HDR", mediaRef = ref), 1)
        val renderer = Any()
        val viewer = Any()
        var timeline = PreviewTimeline(source, renderer, viewer, 7, 3_601_000)
        val outcomes = mutableListOf<Boolean>()
        val keys = mutableSetOf<String>()
        val starts = CommunityPreviewBudget.Load()
        val newSession = { CommunityPreviewBudget(starts) }
        var session = newSession()
        // Corrections move between buckets. A settled hit or miss belongs to the first clock.
        for (ms in listOf(3_601_000L, 3_601_001, 3_751_000, 3_604_001, 3_601_000, 3_601_001, 3_451_000)) {
            val next = timeline.follow(source, renderer, viewer, 7, ms)
            if (next !== timeline) session = newSession()
            timeline = next
            val key = requireNotNull(CommunityTrickplay.contentKey("tt1234567", 1, 3, timeline.durationMs / 1_000.0))
            keys += key
            val started = session.admit(key)
            outcomes += started
            if (started) session.settle(key)
        }
        assertEquals(1, keys.size)
        assertEquals(listOf(true, false, false, false, false, false, false), outcomes)
        assertTrue(newSession().admit("another bucket"))
        assertFalse(newSession().admit("third bucket"))
        assertTrue(CommunityPreviewBudget(CommunityPreviewBudget.Load()).admit(keys.single()))
    }

    @Test fun optOutDuringDetachedFlushSurvivesImmediateReenableUntilAllUploadsDrain() {
        var master = true
        var observing = true
        val permissions = TrickplayPermissions({ true }, { master }, { master })
        val drain = TrickplayObserverDrain { observing = false }
        val queued = CompletableDeferred<Unit>()
        val active = CompletableDeferred<Unit>()
        val deferred = CompletableDeferred<Unit>()
        drain.trackUpload(active)
        drain.seal(queued)
        queued.complete(Unit)
        assertTrue(observing)
        drain.trackUpload(deferred)
        active.complete(Unit)
        assertTrue(observing)
        master = false
        if (observing) assertFalse(permissions.canUpload())
        master = true
        assertFalse(permissions.canUpload())
        deferred.cancel()
        assertFalse(observing)
    }

    @Test fun consentObserverIsReleasedEvenWhenTeardownAndPushFinishedBeforeRegistration() {
        var releases = 0
        val drain = TrickplayObserverDrain { releases++ }
        drain.trackUpload(CompletableDeferred(Unit))
        assertEquals(0, releases)
        drain.seal(CompletableDeferred(Unit))
        assertEquals(1, releases)
    }

    @Test
    fun `teardown waits for issued frame admission and closes the queue`() = runBlocking {
        val workerScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val queue = TrickplayAdmissionQueue(workerScope)
            val admissionStarted = CompletableDeferred<Unit>()
            val releaseAdmission = CompletableDeferred<Unit>()
            val retainedRevisions = mutableListOf<Long>()
            var finalSnapshot = emptyList<Long>()

            assertNotNull(
                queue.enqueue {
                    admissionStarted.complete(Unit)
                    releaseAdmission.await()
                    retainedRevisions += 1L
                },
            )
            withTimeout(2_000L) { admissionStarted.await() }

            val teardown = queue.closeAndEnqueue { finalSnapshot = retainedRevisions.toList() }

            assertNotNull(teardown)
            assertFalse(requireNotNull(teardown).isCompleted)
            assertNull(queue.enqueue { retainedRevisions += 2L })
            assertNull(queue.closeAndEnqueue { finalSnapshot = listOf(2L) })

            releaseAdmission.complete(Unit)
            withTimeout(2_000L) { teardown.join() }

            assertEquals(listOf(1L), finalSnapshot)
            assertEquals(listOf(1L), retainedRevisions)
        } finally {
            workerScope.cancel()
        }
    }

    @Test
    fun `cancellation still completes the latch and launches deferred work as a fresh job`() = runBlocking {
        val workerScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val uploadStarted = CompletableDeferred<Unit>()
            val completionStarted = CompletableDeferred<Unit>()
            val completionGate = Mutex(locked = true)
            val drained = CompletableDeferred<String>()
            val activeUpload = workerScope.launch {
                try {
                    uploadStarted.complete(Unit)
                    awaitCancellation()
                } finally {
                    completeAndLaunchNextUpload(
                        complete = {
                            completionStarted.complete(Unit)
                            completionGate.withLock { "final-snapshot" }
                        },
                        launchNext = { next -> workerScope.launch { drained.complete(next) } },
                    )
                }
            }

            withTimeout(2_000L) { uploadStarted.await() }
            activeUpload.cancel()
            withTimeout(2_000L) { completionStarted.await() }
            assertFalse(activeUpload.isCompleted)

            completionGate.unlock()
            withTimeout(2_000L) { activeUpload.join() }

            assertEquals("final-snapshot", withTimeout(2_000L) { drained.await() })
        } finally {
            workerScope.cancel()
        }
    }
}
