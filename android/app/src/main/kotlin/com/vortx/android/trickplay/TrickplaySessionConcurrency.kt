package com.vortx.android.trickplay

import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Settled keys belong to the sheet session. Timeline corrections share the native load's cap. */
internal class CommunityPreviewBudget(private val starts: Load) {
    class Load {
        private var count = 0

        @Synchronized fun tryStart(): Boolean {
            if (count >= 2) return false
            count++
            return true
        }
    }

    private val settled = mutableSetOf<String>()

    @Synchronized fun admit(key: String): Boolean = key !in settled && starts.tryStart()

    @Synchronized fun settle(key: String) { settled += key }
}

/** The queue owns the first lease. A push registers any deferred successor before it completes. */
internal class TrickplayObserverDrain(private val release: () -> Unit) {
    private val leases = AtomicInteger(1)

    fun trackUpload(job: Job) {
        leases.incrementAndGet()
        job.invokeOnCompletion { releaseOne() }
    }

    fun seal(teardown: Job) {
        teardown.invokeOnCompletion { releaseOne() }
    }

    private fun releaseOne() {
        if (leases.decrementAndGet() == 0) release()
    }
}

/**
 * Serializes frame admission without putting sheet builds or network uploads on the serial lane.
 * Closing and enqueueing teardown happen under the same monitor as frame registration, so teardown
 * observes every frame call that won the race before close and rejects every frame call after it.
 */
internal class TrickplayAdmissionQueue(private val scope: CoroutineScope) {
    private val monitor = Any()
    private var tail: Job? = null
    private var closed = false

    fun enqueue(block: suspend () -> Unit): Job? = synchronized(monitor) {
        if (closed) null else enqueueLocked(block)
    }

    fun closeAndEnqueue(block: suspend () -> Unit): Job? = synchronized(monitor) {
        if (closed) return@synchronized null
        closed = true
        enqueueLocked(block)
    }

    private fun enqueueLocked(block: suspend () -> Unit): Job {
        val predecessor = tail
        val queued = scope.launch(start = CoroutineStart.LAZY) {
            predecessor?.join()
            block()
        }
        tail = queued
        queued.start()
        return queued
    }
}

/**
 * Clears upload ownership even when the active upload coroutine is cancelled, then hands any deferred
 * upload to a fresh job supplied by the session scope. The completion callback may suspend on its mutex.
 */
internal suspend fun <T> completeAndLaunchNextUpload(
    complete: suspend () -> T?,
    launchNext: (T) -> Unit,
) {
    withContext(NonCancellable) {
        complete()?.let(launchNext)
    }
}
