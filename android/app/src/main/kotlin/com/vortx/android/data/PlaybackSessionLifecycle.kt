package com.vortx.android.data

import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.atomic.AtomicReference

/**
 * Orders player composition lifecycle calls without blocking the UI thread. Compose disposes the old
 * keyed effect before starting the replacement; enqueueing synchronously preserves that order even
 * though repository work runs on [scope]. Progress stays independent and carries its immutable token,
 * so a delayed tick is rejected by the repository after replacement. The [PlaybackContext] and the
 * [ContinueWatchingOwner] token handed to [begin] are each captured once: they flow into exactly one
 * [beginSession] invocation and are then owned by the bound session, so later shell, profile, or
 * engine state changes can never retarget the session's identity or owner.
 */
class PlaybackSessionLifecycle internal constructor(
    private val scope: CoroutineScope,
    private val beginSession: suspend (PlaybackContext?, ContinueWatchingOwner?) -> PlaybackSessionToken?,
    private val reportSession: suspend (PlaybackSessionToken, Long, Long) -> Unit,
    private val endSession: suspend (PlaybackSessionToken, Long, Long) -> DurableWatchedPlaybackReceipt?,
    private val nanoClock: () -> Long = System::nanoTime,
    private val ownerIsCurrent: suspend (ContinueWatchingOwner) -> Boolean = { true },
    private val onSaveUnconfirmed: () -> Unit = {},
) {
    constructor(repository: CatalogRepository, scope: CoroutineScope, onSaveUnconfirmed: () -> Unit = {}) : this(
        scope = scope,
        onSaveUnconfirmed = onSaveUnconfirmed,
        // Comparing a live owner may reconstruct the account. Do it only on a rejection, off the UI thread.
        ownerIsCurrent = { expected -> withContext(Dispatchers.IO) { repository.continueWatchingOwner() == expected } },
        beginSession = { context, ownerToken ->
            repository.beginPlaybackSession(context, ownerToken).getOrNull()
        },
        reportSession = { token, positionMs, durationMs ->
            repository.reportProgress(token, positionMs, durationMs).getOrThrow()
        },
        endSession = { token, positionMs, durationMs ->
            repository.endPlaybackSessionWithDurableWatchReceipt(token, positionMs, durationMs).getOrThrow()
        },
    )

    internal class Report(val at: Long, val warned: Boolean = false, val retry: Boolean = false)

    internal class Binding(val token: PlaybackSessionToken, val owner: ContinueWatchingOwner?) {
        val lastReport = AtomicReference<Report?>(null)
    }

    class Handle internal constructor() {
        internal val active = AtomicReference<Binding?>(null)
    }

    private val orderLock = Any()
    private var lifecycleTail: Job? = null

    fun newHandle(): Handle = Handle()

    fun begin(
        handle: Handle,
        context: PlaybackContext? = null,
        ownerToken: ContinueWatchingOwner? = null,
    ) {
        enqueue {
            handle.active.set(beginSession(context, ownerToken)?.let { Binding(it, ownerToken) })
        }
    }

    /**
     * Each report is a full native transaction that re-seals the whole account checkpoint, so the
     * player's 5 s ticks reach the engine at most every [REPORT_INTERVAL_NANOS] (the Apple cadence).
     * After rejection, allow the next fresh 5 s sample without replaying a stale position.
     * A new session reports at once, and [end] still records the final position.
     */
    fun report(handle: Handle, positionMs: Long, durationMs: Long) {
        val active = handle.active.get() ?: return
        val now = nanoClock()
        val last = active.lastReport.get()
        val interval = if (last?.retry == true) RETRY_INTERVAL_NANOS else REPORT_INTERVAL_NANOS
        if (last != null && now - last.at < interval) return
        val attempt = Report(now, warned = last?.warned == true)
        if (!active.lastReport.compareAndSet(last, attempt)) return
        scope.launch {
            try {
                reportSession(active.token, positionMs, durationMs)
                if (attempt.warned) active.lastReport.compareAndSet(attempt, Report(now))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Recheck after the owner lookup. An ended or replaced session cannot reopen the gate.
                if (active.owner != null && !ownerIsCurrent(active.owner)) return@launch
                if (handle.active.get() === active &&
                    active.lastReport.compareAndSet(attempt, Report(now, warned = true, retry = true)) &&
                    !attempt.warned) onSaveUnconfirmed()
            }
        }
    }

    fun end(
        handle: Handle,
        positionMs: Long,
        durationMs: Long,
        onDurableWatch: (DurableWatchedPlaybackReceipt) -> Unit = {},
    ) {
        enqueue {
            val active = handle.active.getAndSet(null) ?: return@enqueue
            val receipt = try {
                endSession(active.token, positionMs, durationMs)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if ((positionMs > 0 || durationMs > 0) && active.lastReport.get()?.warned != true &&
                    (active.owner == null || ownerIsCurrent(active.owner))) onSaveUnconfirmed()
                null
            }
            receipt?.let(onDurableWatch)
        }
    }

    private fun enqueue(block: suspend () -> Unit) {
        synchronized(orderLock) {
            val predecessor = lifecycleTail
            lifecycleTail = scope.launch(start = CoroutineStart.LAZY) {
                predecessor?.join()
                block()
            }.also { it.start() }
        }
    }

    private companion object {
        const val RETRY_INTERVAL_NANOS = 5_000_000_000L
        const val REPORT_INTERVAL_NANOS = 20_000_000_000L
    }
}
