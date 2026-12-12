package com.vortx.android.player

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Pure scheduling state for next-episode preparation.
 *
 * Player progress can arrive several times per second. A failed preload therefore needs bounded retry
 * state rather than returning to an idle shape that launches again on every tick.
 */
internal class NextEpisodePreloadPolicy {
    data class Target(
        val episodeId: String,
        val generation: Long,
    )

    enum class AttemptKind {
        REGULAR,
        NEAR_CREDITS,
    }

    data class Attempt(
        val target: Target,
        val sequence: Long,
        val kind: AttemptKind,
        val startedAtMs: Long,
        val deadlineMs: Long,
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

    private var nextSequence = 0L
    private var replacingExpiredValue = false

    fun evaluate(
        requestedTarget: Target,
        positionMs: Long,
        durationMs: Long,
        nowMs: Long,
        attemptTimeoutMs: Long = ATTEMPT_TIMEOUT_MS,
    ): Attempt? {
        if (target != requestedTarget) reset(requestedTarget)
        if (ready || !isCommitted(positionMs, durationMs)) return null

        activeAttempt?.let { active ->
            if (
                isNearCredits(positionMs, durationMs) &&
                active.kind == AttemptKind.REGULAR &&
                !nearCreditsAttempted
            ) {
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

        if (regularAttempts == 0) return launchRegular(nowMs, attemptTimeoutMs)

        // A successful regular pick expires after 120s of wall time. Refresh a little later
        // than a failed attempt, leaving room for a pause and the phone's Up Next countdown.
        if (replacingExpiredValue && durationMs > 0 && durationMs - positionMs > REFRESH_REMAINING_MS) return null
        if (isNearCredits(positionMs, durationMs) && !nearCreditsAttempted) {
            nearCreditsAttempted = true
            nextRetryAtMs = null
            regularAttempts = MAX_REGULAR_ATTEMPTS
            return launch(AttemptKind.NEAR_CREDITS, nowMs, attemptTimeoutMs)
        }

        val retryAt = nextRetryAtMs
        if (regularAttempts >= MAX_REGULAR_ATTEMPTS || retryAt == null || nowMs < retryAt) return null
        return launchRegular(nowMs, attemptTimeoutMs)
    }

    fun complete(attempt: Attempt, success: Boolean, nowMs: Long): Completion {
        if (target != attempt.target || activeAttempt != attempt) return Completion.STALE
        activeAttempt = null
        if (success) {
            ready = true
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
    fun warmFailed(requestedTarget: Target): Boolean {
        if (target != requestedTarget || !ready || activeAttempt != null || nearCreditsAttempted) return false
        ready = false
        replacingExpiredValue = true
        regularAttempts = MAX_REGULAR_ATTEMPTS
        nextRetryAtMs = null
        return true
    }

    fun accepts(attempt: Attempt): Boolean = target == attempt.target && activeAttempt == attempt

    fun isReady(requestedTarget: Target): Boolean = target == requestedTarget && ready

    fun invalidate() {
        target = null
        activeAttempt = null
        ready = false
        regularAttempts = 0
        nearCreditsAttempted = false
        nextRetryAtMs = null
        nextSequence = 0L
        replacingExpiredValue = false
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
    }

    private fun launchRegular(nowMs: Long, attemptTimeoutMs: Long): Attempt {
        regularAttempts += 1
        nextRetryAtMs = null
        return launch(AttemptKind.REGULAR, nowMs, attemptTimeoutMs)
    }

    private fun launch(kind: AttemptKind, nowMs: Long, attemptTimeoutMs: Long): Attempt {
        val currentTarget = requireNotNull(target)
        nextSequence += 1L
        return Attempt(
            target = currentTarget,
            sequence = nextSequence,
            kind = kind,
            startedAtMs = nowMs,
            deadlineMs = saturatedAdd(nowMs, attemptTimeoutMs.coerceAtLeast(0L)),
        ).also { activeAttempt = it }
    }

    companion object {
        const val DURATIONLESS_START_MS = 120_000L
        const val NEAR_CREDITS_REMAINING_MS = 100_000L
        const val REFRESH_REMAINING_MS = 70_000L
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

        fun isCommitted(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                positionMs >= durationMs / 2L + durationMs % 2L
            } else {
                positionMs >= DURATIONLESS_START_MS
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
    private data class Lease(val id: Long, val target: NextEpisodePreloadPolicy.Target)

    private var nextId = 0L
    private var active: Lease? = null
    private var activeJob: Job? = null
    private val lock = Any()

    fun launch(
        target: NextEpisodePreloadPolicy.Target,
        prepare: suspend () -> Boolean,
        onComplete: (Boolean) -> Unit,
        timeoutMs: Long = NextEpisodePreloadPolicy.ATTEMPT_TIMEOUT_MS,
    ) = synchronized(lock) {
        activeJob?.cancel()
        val lease = Lease(++nextId, target)
        active = lease
        val admittedAt = nowMs()
        val job = scope.launch(start = CoroutineStart.LAZY) {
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
        job.start()
    }

    fun cancel() = synchronized(lock) {
        nextId += 1L
        active = null
        activeJob?.cancel()
        activeJob = null
    }

    private fun isCurrent(lease: Lease): Boolean = synchronized(lock) { active == lease }
}
