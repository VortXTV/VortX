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
 *
 * Preparation starts at 40 percent. A ready value keeps for thirty minutes ([PreparedEpisodeSlot]), so it is
 * warmed again in place ([AttemptKind.REWARM]) rather than prepared again: once at 75 percent (or in the last
 * three minutes), once more in the last 150 s when its final link may change, and once in the credits when it is
 * a raw torrent. Only a value that got a warm when it became ready is warmed again ([Retained]); a debrid link
 * never is. Apple `PreparedEpisodeAttemptPolicy`.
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

    fun evaluate(
        requestedTarget: Target,
        positionMs: Long,
        durationMs: Long,
        nowMs: Long,
        attemptTimeoutMs: Long = ATTEMPT_TIMEOUT_MS,
        retained: Retained = Retained.NONE,
    ): Attempt? {
        if (target != requestedTarget) reset(requestedTarget)
        if (!isCommitted(positionMs, durationMs)) return null
        if (ready) return rewarmIfDue(positionMs, durationMs, nowMs, retained)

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

        // A successful regular pick expires after thirty minutes of wall time, or its link is found gone. Refresh a
        // little later than a failed attempt, leaving room for a pause and the phone's Up Next countdown.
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

    /**
     * The ready value's link cannot change again before the advance: no attempt or re-warm runs, the 75 percent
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
        readyAtMs = null
        transportRewarmSettled = false
        torrentKeepWarmSettled = false
        transportRefreshSettled = false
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

        /** The same window as Apple: the last quarter, or the last three minutes, or four minutes in without a duration. */
        const val TRANSPORT_REWARM_REMAINING_MS = 180_000L
        const val DURATIONLESS_TRANSPORT_REWARM_MS = 240_000L
        /** A probed link is refreshed once this close to the end, so the final URL the advance opens is minutes old. */
        const val TRANSPORT_REFRESH_REMAINING_MS = 150_000L
        /** A value that became ready (or was warmed) this recently is already fresh for a re-warm window. */
        const val TRANSPORT_REWARM_MIN_AGE_MS = 120_000L
        /** A re-warm is one bounded read; the probe itself gives up after 8 s. */
        const val REWARM_TIMEOUT_MS = 15_000L

        /** 40 percent, rounded up, in whole milliseconds with no overflow; two minutes without a duration. */
        fun isCommitted(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                positionMs >= durationMs / 5L * 2L + (durationMs % 5L * 2L + 4L) / 5L
            } else {
                positionMs >= DURATIONLESS_START_MS
            }
        }

        /** 75 percent (rounded up) or the last three minutes; four minutes in without a duration. */
        fun isTransportRewarmEligible(positionMs: Long, durationMs: Long): Boolean {
            if (positionMs < 0L || durationMs < 0L) return false
            return if (durationMs > 0L) {
                positionMs >= durationMs / 4L * 3L + (durationMs % 4L * 3L + 3L) / 4L ||
                    durationMs - positionMs <= TRANSPORT_REWARM_REMAINING_MS
            } else {
                positionMs >= DURATIONLESS_TRANSPORT_REWARM_MS
            }
        }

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
