package com.vortx.android.debrid

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import okio.ByteString.Companion.encodeUtf8
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.roundToInt

/**
 * One look at a TorBox usenet job while a viewer waits for it: what TorBox is doing, how far along it is and how long
 * TorBox expects it to take. Values TorBox leaves out stay null, so a screen shows only what is known. Mirrors the
 * Apple `TorBoxUsenetProgress`.
 */
internal class TorBoxUsenetProgress private constructor(
    val stage: Stage,
    /** From 0 to 1, when TorBox reports it. */
    val fraction: Double?,
    /** Seconds TorBox expects the job to take, when it gives a usable value. */
    val secondsRemaining: Int?,
) {
    enum class Stage {
        /** Waiting for a TorBox slot, fetching the NZB, or paused. */
        QUEUED,
        DOWNLOADING,
        /** Verifying, repairing, extracting or listing the files. */
        FINISHING,
        READY,
        FAILED,
    }

    val percent: Int? get() = fraction?.let { floor(it * 100).toInt() }

    override fun equals(other: Any?): Boolean = other is TorBoxUsenetProgress &&
        other.stage == stage && java.util.Objects.equals(other.fraction, fraction) &&
        other.secondsRemaining == secondsRemaining

    override fun hashCode(): Int = listOf(stage, fraction, secondsRemaining).hashCode()

    override fun toString(): String = "TorBoxUsenetProgress($stage, percent=$percent, seconds=$secondsRemaining)"

    companion object {
        /** A week: TorBox reports a huge ETA when it cannot tell, which no screen should show. */
        const val LONGEST_USEFUL_ETA = 7 * 24 * 60 * 60

        private val FAILURE_STATES = setOf("error", "cancelled", "missing", "reported missing", "expired")
        private val QUEUED_STATES = setOf("queued", "fetching", "paused", "pending", "metadl", "checkingresumedata")
        private val FINISHING_STATES =
            setOf("verifying", "repairing", "extracting", "processing", "uploading", "moving", "completed", "cached")

        fun of(stage: Stage, fraction: Double?, secondsRemaining: Int?) = TorBoxUsenetProgress(
            stage,
            // Canonicalize negative zero so equal progress also has the same hash.
            fraction?.takeIf { it.isFinite() }?.let { maxOf(0.0, minOf(it, 1.0)) },
            secondsRemaining?.takeIf { it in 1..LONGEST_USEFUL_ETA },
        )

        /**
         * Reads TorBox's `download_state`, `progress` (0 to 1) and `eta` (seconds). [ready] is the resolver's own
         * verdict: finished, present and with files listed.
         */
        fun observe(state: String?, progress: Double?, eta: Double?, ready: Boolean): TorBoxUsenetProgress {
            if (ready) return of(Stage.READY, 1.0, null)
            val seconds = eta?.takeIf { it.isFinite() && abs(it) < Int.MAX_VALUE }?.roundToInt()
            return of(stage(state, progress), progress, seconds)
        }

        /** True for the states TorBox never leaves: every `failed (<reason>)`, missing articles, a removed job. */
        fun isTerminalFailure(state: String?): Boolean {
            val value = normalized(state) ?: return false
            return value.startsWith("failed") || value in FAILURE_STATES
        }

        private fun stage(state: String?, progress: Double?): Stage {
            if (isTerminalFailure(state)) return Stage.FAILED
            val value = normalized(state)
            return when {
                value in QUEUED_STATES -> Stage.QUEUED
                value == "downloading" -> Stage.DOWNLOADING
                value in FINISHING_STATES -> Stage.FINISHING
                (progress ?: 0.0) > 0 -> Stage.DOWNLOADING
                else -> Stage.QUEUED
            }
        }

        private fun normalized(state: String?): String? = state?.trim()?.lowercase()?.ifEmpty { null }
    }
}

/**
 * Back on the detail page: stops one viewer's wait without touching the TorBox job, which keeps downloading in the
 * account so the next play of the same release continues it.
 */
internal class TorBoxUsenetWaitToken {
    private val lock = Any()
    private var stopped = false
    private var nextHandler = 0L
    private val handlers = LinkedHashMap<Long, () -> Unit>()

    val isStopped: Boolean get() = synchronized(lock) { stopped }

    fun stop() {
        val pending = synchronized(lock) {
            if (stopped) return
            stopped = true
            handlers.values.toList().also { handlers.clear() }
        }
        pending.forEach { it() }
    }

    /** Runs [handler] once when the wait is stopped, at once when it already is. The returned id removes it. */
    fun onStop(handler: () -> Unit): Long? {
        val id = synchronized(lock) {
            if (stopped) null else (++nextHandler).also { handlers[it] = handler }
        }
        if (id == null) handler()
        return id
    }

    fun removeHandler(id: Long?) {
        if (id == null) return
        synchronized(lock) { handlers.remove(id) }
    }
}

/**
 * How a play waits for an uncached TorBox NZB instead of giving up after half a minute. Unattended picks never pass
 * one, so automatic play, next episode and recovery keep their short bounded check. Mirrors the Apple
 * `TorBoxUsenetWait`.
 */
internal class TorBoxUsenetWait(
    val token: TorBoxUsenetWaitToken = TorBoxUsenetWaitToken(),
    val limitMs: Long = STANDARD_LIMIT_MS,
    val schedule: Schedule = Schedule.STANDARD,
    val onUpdate: (Update) -> Unit,
) {
    /**
     * Quick looks first, so a job that is nearly done plays at once, then TorBox's own update pace (it refreshes live
     * usenet jobs every five seconds).
     */
    data class Schedule(
        val earlyMs: Long,
        val earlyCount: Int,
        val laterMs: Long,
        /** How long a wait rides out failed looks (no connection, a busy or failing TorBox) before it stops looking. */
        val offlineGraceMs: Long = 60_000,
    ) {
        /** The pause before the next look, after [observations] looks. */
        fun pauseAfter(observations: Int): Long = if (observations < earlyCount.coerceAtLeast(1)) earlyMs else laterMs

        companion object {
            val STANDARD = Schedule(earlyMs = 3_000, earlyCount = 10, laterMs = 5_000)
        }
    }

    sealed interface Update {
        /** What TorBox reported on its latest look. */
        data class Progress(val progress: TorBoxUsenetProgress) : Update

        /** The ready callback: the play link is ready, once per wait. */
        data object Ready : Update

        /** The limit passed. TorBox keeps going; the last progress is attached when there was one. */
        data class StillPreparing(val last: TorBoxUsenetProgress?) : Update

        /** TorBox could not finish the download. */
        data object Failed : Update

        /**
         * The wait ended without a verdict from TorBox: it was never asked, the connection failed before TorBox held
         * a job, the account changed, or the play was cancelled. A screen forgets a wait still showing.
         */
        data object Ended : Update
    }

    companion object {
        /** The owner's choice: wait up to ten minutes. TorBox keeps the job after that. */
        const val STANDARD_LIMIT_MS = 600_000L

        /**
         * The release a wait belongs to: the NZB's own hash when the source carried one, else the md5 of its link
         * (TorBox's wire format). Used only for provider lookups, never for integrity or authentication.
         */
        fun key(nzbUrl: String, knownHash: String?): String =
            knownHash?.lowercase() ?: nzbUrl.encodeUtf8().md5().hex()
    }
}

/**
 * Live TorBox usenet waits for the detail screens, by account and release. A source row shows the progress while the
 * viewer waits, then the wait's final word: ready to play, still preparing, stopped or failed. A final word stays until
 * the row plays or clears it, so a viewer who comes back to the page still sees it. Back stops the looks, so a job that
 * finishes after Back is not announced here; selecting the source again finds it ready on TorBox and plays at once.
 * Each wait belongs to the account that began it ([ownerTag]): no other account sees it, and an account change, a
 * wait under another account or a TorBox key change forgets the rest. Process memory only: never persisted, synced or
 * logged. Mirrors the Apple `TorBoxUsenetWaitBoard`.
 */
internal class TorBoxUsenetWaitBoard {
    sealed interface Status {
        /** Waiting, with TorBox's latest progress once it has reported. */
        data class Waiting(val progress: TorBoxUsenetProgress?) : Status

        /** Ready: offer to play now. */
        data object Ready : Status

        /** The wait limit passed; TorBox keeps going. */
        data class StillPreparing(val last: TorBoxUsenetProgress?) : Status

        /** The viewer stopped waiting; TorBox keeps going. */
        data object Stopped : Status

        /** TorBox could not finish the download. */
        data object Failed : Status
    }

    private class Entry(val owner: String, val token: TorBoxUsenetWaitToken, val status: Status)

    private val lock = Any()
    private val state = MutableStateFlow<Map<String, Entry>>(emptyMap())

    /** Every release's status for [owner], for a screen to collect. */
    fun statuses(owner: String): Flow<Map<String, Status>> = state
        .map { entries -> entries.filterValues { it.owner == owner }.mapValues { it.value.status } }
        .distinctUntilChanged()

    /** The release's status for [owner], null when that account has no wait for it. */
    fun status(key: String, owner: String): Status? = state.value[key]?.takeIf { it.owner == owner }?.status

    fun isWaiting(key: String, owner: String): Boolean = status(key, owner) is Status.Waiting

    /** True while [token]'s wait is the one kept for [key], so an older play never touches a newer wait. */
    fun holds(key: String, token: TorBoxUsenetWaitToken): Boolean = state.value[key]?.token === token

    /**
     * Starts waiting for one release on [owner]'s behalf and returns the wait to hand to the resolver. A wait already
     * running for the same release is replaced: one wait per release on this device. One account uses a device at a
     * time, so a wait under another account forgets the earlier account's waits.
     */
    fun begin(
        key: String,
        owner: String,
        limitMs: Long = TorBoxUsenetWait.STANDARD_LIMIT_MS,
        schedule: TorBoxUsenetWait.Schedule = TorBoxUsenetWait.Schedule.STANDARD,
    ): TorBoxUsenetWait {
        val token = TorBoxUsenetWaitToken()
        val forgotten = synchronized(lock) {
            val current = state.value
            val dropped = current.filter { (release, entry) -> release == key || entry.owner != owner }
            state.value = current - dropped.keys + (key to Entry(owner, token, Status.Waiting(null)))
            dropped.values.map { it.token }
        }
        forgotten.forEach { it.stop() }
        return TorBoxUsenetWait(token, limitMs, schedule) { update -> apply(update, key, token) }
    }

    /**
     * Back: stop waiting for this release. TorBox keeps the job. Only a wait still running stops: a final word such as
     * ready stays.
     */
    fun stop(key: String, owner: String) {
        val token = synchronized(lock) {
            val entry = state.value[key]?.takeIf { it.owner == owner && it.status is Status.Waiting } ?: return
            state.value = state.value + (key to Entry(owner, entry.token, Status.Stopped))
            entry.token
        }
        token.stop()
    }

    /** Forget a release once it played or the viewer dismissed its offer. A running wait is stopped first. */
    fun clear(key: String, owner: String) {
        val token = synchronized(lock) {
            val entry = state.value[key]?.takeIf { it.owner == owner } ?: return
            state.value = state.value - key
            entry.token
        }
        token.stop()
    }

    /** A TorBox key change: stop and forget every wait. */
    fun clearAll() = forgetAll().forEach { it.stop() }

    /**
     * An account change: forget every wait without stopping it here. The resolver fences each look by account, so a
     * wait under the old account ends at its next look, and nothing it sends afterwards reaches the board. Returns the
     * forgotten waits' tokens.
     */
    fun forgetAll(): List<TorBoxUsenetWaitToken> = synchronized(lock) {
        state.value.values.map { it.token }.also { state.value = emptyMap() }
    }

    /**
     * Applies one update from the current, unstopped wait for [key]. Only a waiting row moves on: a final word stays,
     * and a wait that ended without one is forgotten.
     */
    private fun apply(update: TorBoxUsenetWait.Update, key: String, token: TorBoxUsenetWaitToken) {
        synchronized(lock) {
            val entry = state.value[key]
            if (entry == null || entry.token !== token || token.isStopped || entry.status !is Status.Waiting) return
            val next = when (update) {
                is TorBoxUsenetWait.Update.Progress -> Status.Waiting(update.progress)
                TorBoxUsenetWait.Update.Ready -> Status.Ready
                is TorBoxUsenetWait.Update.StillPreparing -> Status.StillPreparing(update.last)
                TorBoxUsenetWait.Update.Failed -> Status.Failed
                TorBoxUsenetWait.Update.Ended -> null
            }
            state.value = if (next == null) state.value - key
            else state.value + (key to Entry(entry.owner, token, next))
        }
    }

    companion object {
        val shared = TorBoxUsenetWaitBoard()

        /** The owner a wait belongs to: the account, and its current sign-in, that the debrid keys are bound to. */
        fun ownerTag(owner: DebridOwnerToken): String = "${owner.identity}#${owner.generation}"
    }
}
