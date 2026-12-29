package com.vortx.android.player

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Pure scheduling state for next-episode preparation.
 *
 * Player progress can arrive several times per second. A failed preload therefore needs bounded retry
 * state rather than returning to an idle shape that launches again on every tick.
 *
 * Rank from 40 percent, or earlier if there are already six minutes or less to go.
 * Recheck retained links in that window and again in the last 150 seconds. Raw
 * torrents keep their credits warm. Video bytes have a separate per-pick owner.
 */
internal class NextEpisodePreloadPolicy {
    data class Target(
        val episodeId: String,
        val generation: Long,
    )

    enum class AttemptKind {
        REGULAR,
        NEAR_CREDITS,
        /** The same ready value warmed again in place; it never resolves again. */
        REWARM,
    }

    /** The warm a ready value got when it became ready, so the only one it may get again. */
    enum class Retained {
        /** No warm, or a debrid link: never warmed again. */
        NONE,
        /** A raw torrent, warmed through the streaming server. */
        RAW_TORRENT,
        /** A link the slot probed for its final URL. */
        TRANSPORT,
    }

    data class Attempt(
        val target: Target,
        val sequence: Long,
        val kind: AttemptKind,
        val startedAtMs: Long,
        val deadlineMs: Long,
        val coversCredits: Boolean,
    )

    enum class Completion {
        READY,
        RETRY_SCHEDULED,
        EXHAUSTED,
        STALE,
    }

    var target: Target? = null
        private set
    var activeAttempt: Attempt? = null
        private set
    var ready: Boolean = false
        private set
    var regularAttempts: Int = 0
        private set
    var nearCreditsAttempted: Boolean = false
        private set
    var nextRetryAtMs: Long? = null
        private set
    /** When the ready value last became ready or was warmed again, on the policy clock. */
    var readyAtMs: Long? = null
        private set
    var transportRewarmSettled: Boolean = false
        private set
    var torrentKeepWarmSettled: Boolean = false
        private set
    var transportRefreshSettled: Boolean = false
        private set

    private var nextSequence = 0L
    private var replacingExpiredValue = false
    private var resumedAfterExpiry = false

    fun evaluate(
        requestedTarget: Target,
        positionMs: Long,
        durationMs: Long,
        nowMs: Long,
        attemptTimeoutMs: Long = ATTEMPT_TIMEOUT_MS,
        retained: Retained = Retained.NONE,
        readyForLookup: () -> Boolean = { true },
    ): Attempt? {
        if (target != requestedTarget) reset(requestedTarget)
        if (!isCommitted(positionMs, durationMs)) return null
        if (ready) return rewarmIfDue(positionMs, durationMs, nowMs, retained)

        val inCredits = isNearCredits(positionMs, durationMs)
        activeAttempt?.let { active ->
            // A seek far ahead can interrupt an old lookup. If playback could reach
            // the credits inside the request's own budget, let that reply arrive.
            if (inCredits && active.kind == AttemptKind.REGULAR && !active.coversCredits && !nearCreditsAttempted) {
                if (!readyForLookup()) return null
                activeAttempt = null
                nearCreditsAttempted = true
                nextRetryAtMs = null
                regularAttempts = MAX_REGULAR_ATTEMPTS
                return launch(AttemptKind.NEAR_CREDITS, nowMs, attemptTimeoutMs)
            }
            if (nowMs < active.deadlineMs) return null
            activeAttempt = null
            if (active.kind == AttemptKind.NEAR_CREDITS) {
                nextRetryAtMs = null
                return null
            }
            nextRetryAtMs = nowMs
        }

        // Ask the host for live playback evidence only when a lookup is due. A late
        // picture size or audio decision never spends a provider attempt.
        val replaceNow = replacingExpiredValue && isTransportRewarmEligible(positionMs, durationMs)
        val urgent = regularAttempts > 0 && (replaceNow || inCredits) && !nearCreditsAttempted
        val retryAt = nextRetryAtMs
        if (regularAttempts > 0 && !urgent &&
            (regularAttempts >= MAX_REGULAR_ATTEMPTS || retryAt == null || nowMs < retryAt)) return null
        if (!readyForLookup()) return null
        if (urgent) {
            nearCreditsAttempted = true
            nextRetryAtMs = null
            regularAttempts = MAX_REGULAR_ATTEMPTS
            return launch(AttemptKind.NEAR_CREDITS, nowMs, attemptTimeoutMs)
        }

        regularAttempts++
        nextRetryAtMs = null
        val positionAtDeadline = saturatedAdd(positionMs, attemptTimeoutMs.coerceAtLeast(0L))
        return launch(AttemptKind.REGULAR, nowMs, attemptTimeoutMs, isNearCredits(positionAtDeadline, durationMs))
    }

    fun complete(attempt: Attempt, success: Boolean, nowMs: Long): Completion {
        if (target != attempt.target || activeAttempt != attempt) return Completion.STALE
        activeAttempt = null
        if (success) {
            ready = true
            readyAtMs = nowMs
            nextRetryAtMs = null
            return Completion.READY
        }
        if (attempt.kind != AttemptKind.REGULAR || regularAttempts >= MAX_REGULAR_ATTEMPTS) {
            nextRetryAtMs = null
            return Completion.EXHAUSTED
        }
        val delay = RETRY_DELAYS_MS.getOrNull(regularAttempts - 1)
        if (delay == null) {
            nextRetryAtMs = null
            return Completion.EXHAUSTED
        }
        nextRetryAtMs = saturatedAdd(nowMs, delay)
        return Completion.RETRY_SCHEDULED
    }

    /**
     * A prepared URL can expire before credits. Reopen only the final credits attempt, without reviving
     * the regular retry schedule.
     */
    fun warmFailed(requestedTarget: Target, nowMs: Long): Boolean {
        if (target != requestedTarget || !ready || activeAttempt != null) return false
        if (nearCreditsAttempted) {
            // An hour-long episode may already have replaced its 40% pick. Allow a
            // single fresh lookup if a long pause also aged out that replacement.
            val at = readyAtMs ?: return false
            if (resumedAfterExpiry || nowMs < at || nowMs - at < MINIMUM_EXPIRY_AGE_MS) return false
            resumedAfterExpiry = true
            nearCreditsAttempted = false
        }
        ready = false
        replacingExpiredValue = true
        regularAttempts = MAX_REGULAR_ATTEMPTS
        nextRetryAtMs = null
        return true
    }

    fun accepts(attempt: Attempt): Boolean = target == attempt.target && activeAttempt == attempt

    fun isReady(requestedTarget: Target): Boolean = target == requestedTarget && ready

    /**
     * The ready value's link cannot change again before the advance: no attempt or re-warm runs, the six minute
     * window has been decided and, for a probed link, so has its refresh in the last 150 s. The prefetch arm waits
     * for this, so the link it freezes is the one the advance opens.
     */
    fun isTransportSettled(requestedTarget: Target, retained: Retained): Boolean =
        target == requestedTarget && ready && activeAttempt == null && transportRewarmSettled &&
            (retained != Retained.TRANSPORT || transportRefreshSettled)

    /**
     * Each re-warm window is decided by its first evaluation. A value ready (or warmed) moments ago is already the
     * fresh link the window wants, so it is not warmed twice in a row; a raw torrent's credits warm always runs, as
     * its peers idle once a warm read ends.
     */
    private fun rewarmIfDue(positionMs: Long, durationMs: Long, nowMs: Long, retained: Retained): Attempt? {
        activeAttempt?.let { active ->
            if (nowMs < active.deadlineMs) return null
            activeAttempt = null
        }
        val keepsTorrentWarm = retained == Retained.RAW_TORRENT && !torrentKeepWarmSettled &&
            isNearCredits(positionMs, durationMs)
        val refreshesTransport = retained == Retained.TRANSPORT && !transportRefreshSettled &&
            isTransportRefreshWindow(positionMs, durationMs)
        val warmedMomentsAgo = readyAtMs?.let { nowMs - it < TRANSPORT_REWARM_MIN_AGE_MS } ?: false
        if (!transportRewarmSettled && isTransportRewarmEligible(positionMs, durationMs)) {
            transportRewarmSettled = true
            if (refreshesTransport) transportRefreshSettled = true
            if (retained == Retained.NONE || warmedMomentsAgo) return null
            // Reached first inside the credits (a seek), this one re-warm is also the credits warm or the refresh.
            if (keepsTorrentWarm) torrentKeepWarmSettled = true
            return launch(AttemptKind.REWARM, nowMs, REWARM_TIMEOUT_MS)
        }
        if (keepsTorrentWarm) {
            torrentKeepWarmSettled = true
            return launch(AttemptKind.REWARM, nowMs, REWARM_TIMEOUT_MS)
        }
        if (refreshesTransport) {
            transportRefreshSettled = true
            if (warmedMomentsAgo) return null
            return launch(AttemptKind.REWARM, nowMs, REWARM_TIMEOUT_MS)
        }
        return null
    }

    fun invalidate() {
        target = null
        activeAttempt = null
        ready = false
        regularAttempts = 0
        nearCreditsAttempted = false
        nextRetryAtMs = null
        nextSequence = 0L
        replacingExpiredValue = false
        clearRewarmState()
    }

    private fun reset(requestedTarget: Target) {
        target = requestedTarget
        activeAttempt = null
        ready = false
        regularAttempts = 0
        nearCreditsAttempted = false
        nextRetryAtMs = null
        nextSequence = 0L
        replacingExpiredValue = false
        clearRewarmState()
    }

    private fun clearRewarmState() {
        resumedAfterExpiry = false
        readyAtMs = null
        transportRewarmSettled = false
        torrentKeepWarmSettled = false
        transportRefreshSettled = false
    }

    private fun launch(kind: AttemptKind, nowMs: Long, attemptTimeoutMs: Long, coversCredits: Boolean = false): Attempt {
        val currentTarget = requireNotNull(target)
        nextSequence += 1L
        return Attempt(
            target = currentTarget,
            sequence = nextSequence,
            kind = kind,
            startedAtMs = nowMs,
            deadlineMs = saturatedAdd(nowMs, attemptTimeoutMs.coerceAtLeast(0L)),
            coversCredits = coversCredits,
        ).also { activeAttempt = it }
    }

    companion object {
        const val DURATIONLESS_START_MS = 120_000L
        const val NEAR_CREDITS_REMAINING_MS = 100_000L
        const val DURATIONLESS_NEAR_CREDITS_MS = 300_000L
        const val MAX_REGULAR_ATTEMPTS = 3
        const val ATTEMPT_TIMEOUT_MS = 15_000L
        // Android selects only once every installed add-on's stream leg settles, so an aggregator answering in
        // 16 to 36 s failed every 15 s attempt and the advance resolved cold. With a remembered (wanted) add-on
        // the attempt takes Apple's 50 s bound: selection may wait until 10 s before the end, which stays
        // reserved for resolving the pick. Without one the attempt keeps 15 s.
        const val WANTED_ADDON_ATTEMPT_TIMEOUT_MS = 50_000L
        const val WANTED_ADDON_RESOLUTION_RESERVE_MS = 10_000L

        fun attemptTimeoutMs(hasWantedAddon: Boolean): Long =
            if (hasWantedAddon) WANTED_ADDON_ATTEMPT_TIMEOUT_MS else ATTEMPT_TIMEOUT_MS

        fun selectionWindowMs(attemptTimeoutMs: Long): Long =
            if (attemptTimeoutMs > ATTEMPT_TIMEOUT_MS) attemptTimeoutMs - WANTED_ADDON_RESOLUTION_RESERVE_MS
            else attemptTimeoutMs
        val RETRY_DELAYS_MS = listOf(20_000L, 60_000L)

        private const val VIDEO_REMAINING_MS = 6 * 60_000L
        const val SELECTION_FRESHNESS_MS = 30 * 60_000L
        const val ADVANCE_MARGIN_MS = 15_000L
        private const val MINIMUM_EXPIRY_AGE_MS = SELECTION_FRESHNESS_MS - VIDEO_REMAINING_MS - ADVANCE_MARGIN_MS
        const val TRANSPORT_REFRESH_REMAINING_MS = 150_000L
        /** A value that became ready (or was warmed) this recently is already fresh for a re-warm window. */
        const val TRANSPORT_REWARM_MIN_AGE_MS = 120_000L
        /** A re-warm is one bounded read; the probe itself gives up after 8 s. */
        const val REWARM_TIMEOUT_MS = 15_000L

        /** 40 percent, rounded up, in whole milliseconds with no overflow; two minutes without a duration. */
        fun isCommitted(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                isTransportRewarmEligible(positionMs, durationMs) ||
                    positionMs >= durationMs / 5L * 2L + (durationMs % 5L * 2L + 4L) / 5L
            } else {
                positionMs >= DURATIONLESS_START_MS
            }
        }

        /** Playback time remaining, independent of the length of the episode. */
        fun isTransportRewarmEligible(positionMs: Long, durationMs: Long): Boolean =
            positionMs > 0 && positionMs < durationMs && durationMs - positionMs <= VIDEO_REMAINING_MS

        /** The last 150 s, or the five minute credits gate without a duration. */
        fun isTransportRefreshWindow(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                durationMs - positionMs <= TRANSPORT_REFRESH_REMAINING_MS
            } else {
                positionMs >= DURATIONLESS_NEAR_CREDITS_MS
            }
        }

        fun isNearCredits(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                durationMs - positionMs <= NEAR_CREDITS_REMAINING_MS
            } else {
                positionMs >= DURATIONLESS_NEAR_CREDITS_MS
            }
        }

        private fun saturatedAdd(value: Long, increment: Long): Long =
            if (value > Long.MAX_VALUE - increment) Long.MAX_VALUE else value + increment
    }
}

/**
 * One mounted playback owner for cancellable next-episode source preparation.
 *
 * [NextEpisodePreloadPolicy] decides when preparation is admitted; this owner gives its suspended
 * network work a lifecycle. Replacing a target or disposing the mounted player cancels the actual
 * coroutine, rather than merely rejecting its eventual result. A completion is accepted only while
 * its exact lease owns the task, so a resolver that catches cancellation cannot mark a newer target ready.
 */
internal class NextEpisodePreloadTaskOwner(
    private val scope: CoroutineScope,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private data class Lease(
        val id: Long,
        val target: NextEpisodePreloadPolicy.Target,
        val attempt: NextEpisodePreloadPolicy.Attempt?,
    ) {
        var waiters = 0
        var pauseRequested = false
    }

    private var nextId = 0L
    private var active: Lease? = null
    private var activeJob: Job? = null
    private val lock = Any()

    fun launch(
        target: NextEpisodePreloadPolicy.Target,
        prepare: suspend () -> Boolean,
        onComplete: (Boolean) -> Unit,
        timeoutMs: Long = NextEpisodePreloadPolicy.ATTEMPT_TIMEOUT_MS,
        attempt: NextEpisodePreloadPolicy.Attempt? = null,
    ): Boolean {
        val previous: Job?
        val job: Job
        synchronized(lock) {
            previous = activeJob
            val lease = Lease(++nextId, target, attempt)
            active = lease
            val admittedAt = nowMs()
            job = scope.launch(start = CoroutineStart.LAZY) {
                val prepared = try {
                    val remaining = (timeoutMs - (nowMs() - admittedAt).coerceAtLeast(0L)).coerceAtLeast(0L)
                    withTimeoutOrNull(remaining) { prepare() } == true
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Throwable) {
                    false
                }
                if (isCurrent(lease)) onComplete(prepared)
            }
            activeJob = job
            job.invokeOnCompletion {
                synchronized(lock) {
                    if (active == lease) {
                        active = null
                        activeJob = null
                    }
                }
            }
        }
        // Immediate dispatchers may run cancellation handlers or preparation inline.
        previous?.cancel()
        return job.start()
    }

    /**
     * Give only the exact incoming preparation a short chance to publish. A failed producer wakes
     * the switch too. Never join transport refreshes or make a ready slot wait on its optional probe.
     * A newer lease, even a completed one for the same episode, owns its own cancellation.
     */
    suspend fun handoff(
        policy: NextEpisodePreloadPolicy,
        target: NextEpisodePreloadPolicy.Target,
        publication: Deferred<Unit>?,
        remainingMs: Long,
        current: () -> Boolean,
    ): Boolean {
        currentCoroutineContext().ensureActive()
        if (!current()) return false
        val (revision, lease, job) = synchronized(lock) { Triple(nextId, active, activeJob) }
        val attempt = lease?.attempt
        val observed = policy.activeAttempt
        if (observed != null && observed.target.generation != target.generation) return false
        if (lease != null && (lease.target.generation != target.generation ||
                observed != null && observed !== attempt)) return false
        var joined: Lease? = null
        try {
            if (publication != null && !publication.isCompleted && job != null && job.isActive &&
                lease != null && lease.target == target && attempt != null && attempt === observed &&
                attempt.target == target && attempt.kind != NextEpisodePreloadPolicy.AttemptKind.REWARM &&
                !policy.isReady(target)) {
                val waitMs = minOf(350L, remainingMs, attempt.deadlineMs - nowMs())
                if (waitMs > 0) {
                    synchronized(lock) {
                        lease.waiters++
                        joined = lease
                    }
                    withTimeoutOrNull(waitMs) {
                        select<Unit> {
                            publication.onAwait { }
                            job.onJoin { }
                        }
                    }
                }
            }
            currentCoroutineContext().ensureActive()
            if (!current()) return false
            val retired = synchronized(lock) {
                if (nextId != revision || policy.activeAttempt != null && policy.activeAttempt !== observed) return false
                policy.invalidate()
                retire()
            }
            retired?.cancel()
            return true
        } finally {
            // A withdrawn Play Next makes only its own lookup speculative again. A
            // successful handoff or a replacement has already retired this lease.
            joined?.let { held ->
                val retired = synchronized(lock) {
                    held.waiters--
                    if (held.pauseRequested && held.waiters == 0 && active === held) {
                        retireSpeculation(held, policy)
                    } else null
                }
                retired?.cancel()
            }
        }
    }

    /** Called on the player dispatcher. A pending Next has first claim on its lookup.
     * Keep the attempt budget so network flapping cannot manufacture new requests. */
    fun pauseSpeculation(policy: NextEpisodePreloadPolicy) {
        val retired = synchronized(lock) {
            val lease = active ?: return
            if (lease.waiters > 0) {
                lease.pauseRequested = true
                return
            }
            retireSpeculation(lease, policy)
        }
        retired?.cancel()
    }

    private fun retireSpeculation(lease: Lease, policy: NextEpisodePreloadPolicy): Job? {
        lease.attempt?.let { policy.complete(it, false, nowMs()) }
        return retire()
    }

    fun cancel() {
        val retired = synchronized(lock) { retire() }
        retired?.cancel()
    }

    private fun retire(): Job? {
        nextId += 1L
        active = null
        return activeJob.also { activeJob = null }
    }

    private fun isCurrent(lease: Lease): Boolean = synchronized(lock) { active == lease }
}
