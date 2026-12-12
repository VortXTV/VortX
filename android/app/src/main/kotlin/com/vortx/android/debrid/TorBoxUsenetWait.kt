package com.vortx.android.debrid

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.security.MessageDigest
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
        other.stage == stage && other.fraction == fraction && other.secondsRemaining == secondsRemaining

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
            fraction?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0),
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
    data class Schedule(val earlyMs: Long, val earlyCount: Int, val laterMs: Long) {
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
    }

    companion object {
        /** The owner's choice: wait up to ten minutes. TorBox keeps the job after that. */
        const val STANDARD_LIMIT_MS = 600_000L

        /**
         * The release a wait belongs to: the NZB's own hash when the source carried one, else the md5 of its link
         * (TorBox's usenet key). The same key the resolver looks the job up by.
         */
        fun key(nzbUrl: String, knownHash: String?): String =
            knownHash?.lowercase() ?: MessageDigest.getInstance("MD5").digest(nzbUrl.toByteArray(Charsets.UTF_8))
                .joinToString("") { "%02x".format(it) }
    }
}

/**
 * Live TorBox usenet waits for the detail screens, by release. A source row shows the progress, and offers to play
 * once the job is ready, even after the viewer left the page and came back. Process memory only: never persisted,
 * synced or logged. Mirrors the Apple `TorBoxUsenetWaitBoard`.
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

    private val lock = Any()
    private val tokens = HashMap<String, TorBoxUsenetWaitToken>()
    private val state = MutableStateFlow<Map<String, Status>>(emptyMap())

    /** Every live release's status, for a screen to collect. */
    val statuses: StateFlow<Map<String, Status>> = state.asStateFlow()

    fun status(key: String): Status? = state.value[key]

    fun isWaiting(key: String): Boolean = status(key) is Status.Waiting

    /**
     * Starts waiting for one release and returns the wait to hand to the resolver. A wait already running for the
     * same release is replaced: one wait per release on this device.
     */
    fun begin(
        key: String,
        limitMs: Long = TorBoxUsenetWait.STANDARD_LIMIT_MS,
        schedule: TorBoxUsenetWait.Schedule = TorBoxUsenetWait.Schedule.STANDARD,
    ): TorBoxUsenetWait {
        val token = TorBoxUsenetWaitToken()
        val earlier = synchronized(lock) {
            tokens.put(key, token).also { publish(key, Status.Waiting(null)) }
        }
        earlier?.stop()
        return TorBoxUsenetWait(token, limitMs, schedule) { update -> apply(update, key, token) }
    }

    /** Back: stop waiting for this release. TorBox keeps the job. */
    fun stop(key: String) {
        val token = synchronized(lock) {
            tokens[key]?.also { publish(key, Status.Stopped) }
        } ?: return
        token.stop()
    }

    /** Forget a release once it played or the viewer dismissed its offer. A running wait is stopped first. */
    fun clear(key: String) {
        val token = synchronized(lock) {
            tokens.remove(key).also { publish(key, null) }
        }
        token?.stop()
    }

    private fun apply(update: TorBoxUsenetWait.Update, key: String, token: TorBoxUsenetWaitToken) {
        synchronized(lock) {
            if (tokens[key] !== token || token.isStopped) return
            val next = when (update) {
                is TorBoxUsenetWait.Update.Progress ->
                    // A ready offer is final for this wait: no later line takes it away.
                    if (status(key) == Status.Ready) return else Status.Waiting(update.progress)
                TorBoxUsenetWait.Update.Ready -> Status.Ready
                is TorBoxUsenetWait.Update.StillPreparing -> Status.StillPreparing(update.last)
                TorBoxUsenetWait.Update.Failed -> Status.Failed
            }
            publish(key, next)
        }
    }

    private fun publish(key: String, status: Status?) {
        val current = state.value
        state.value = if (status == null) current - key else current + (key to status)
    }

    companion object {
        val shared = TorBoxUsenetWaitBoard()
    }
}
