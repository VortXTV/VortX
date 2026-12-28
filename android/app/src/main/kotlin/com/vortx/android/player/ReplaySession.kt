package com.vortx.android.player

import com.vortx.android.skip.AutoSkipCountdownState
import com.vortx.android.skip.AutoSkipKinds
import com.vortx.android.skip.SkipSegment
import kotlin.math.abs
import kotlin.math.roundToLong

internal enum class ReplayAction { START, END, CLEAR, SUBTITLES, MUTE, REWIND, BACKWARD, FORWARD }

internal val SkipSegment.isReplayTail: Boolean
    get() = kind == SkipSegment.Kind.CREDITS || kind == SkipSegment.Kind.PREVIEW

/** Only a resolved automatic skip owns its span. A protected scene after that span stays repeatable. */
internal fun replayAutomaticTails(
    segments: List<SkipSegment>, waitingForMarkers: Boolean, delaySeconds: Int,
    kinds: AutoSkipKinds, countdown: AutoSkipCountdownState,
): List<LongRange> {
    if (waitingForMarkers) return emptyList()
    return segments.mapNotNull {
        if (!it.isReplayTail || it.automaticDelaySeconds(delaySeconds, kinds) <= 0.0 || countdown.isSuppressed(it)) null
        else (it.start * 1000).roundToLong() until (it.end * 1000).roundToLong()
    }
}

/** All times are media times except nowMs, the monotonic deadline for an unconfirmed command. */
internal data class ReplayClock(
    val positionMs: Long,
    val durationMs: Long,
    val revision: Long,
    val targetMs: Long? = null,
    val landingMs: Long? = null,
    val seeking: Boolean = false,
    val paused: Boolean = false,
    val busy: Boolean = false,
    val scrubbing: Boolean = false,
    val nowMs: Long = 0,
    val automaticTails: List<LongRange> = emptyList(),
) {
    val ready get() = !seeking && !busy && !scrubbing && positionMs in 0 until durationMs
    val atEnd get() = durationMs - positionMs <= 2_000L
    fun allowsLoop(start: Long, end: Long) = durationMs - end > 2_000L &&
        automaticTails.none { start <= it.last && end >= it.first }
}

/** Only the original engine may reverse a temporary change. A manual pick revokes it synchronously. */
class ReplayCaption internal constructor(
    internal val current: () -> Boolean,
    internal val restore: () -> Unit,
)

/** Called under the player's subtitle lock (or on its application looper). Old releases cannot retire a new hold. */
internal class ReplayCaptionOwner(private val gate: Any = Any()) {
    private class Hold(val restore: () -> Unit)
    private var held: Hold? = null
    val active get() = held != null

    fun hold(current: () -> Boolean, restore: () -> Unit): ReplayCaption {
        check(!active)
        val own = Hold(restore)
        held = own
        return ReplayCaption(
            current = { synchronized(gate) { held === own && current() } },
            restore = { synchronized(gate) { if (held === own) end() } },
        )
    }

    fun end() {
        val prior = held
        held = null
        prior?.restore?.invoke()
    }
}

internal data class ReplayCommands(
    val seek: (Long) -> Long?,
    val captions: () -> ReplayCaption?,
    val step: ((backward: Boolean) -> Boolean)? = null,
    val toggleRewind: (() -> Boolean)? = null,
)

/** Main-thread only, one instance per mounted source and engine load. Never persisted. */
internal class ReplaySession {
    var startMs: Long? = null
        private set
    var endMs: Long? = null
        private set
    var captionsOnMute = false
        private set

    private var closed = false
    private var revision: Long? = null
    private var pending: Return? = null
    private var caption: ReplayCaption? = null
    private var untilMs: Long? = null
    private var muted = false
    private data class Return(val target: Long, val issuedMs: Long)
    private data class Rewind(
        val origin: Long, val target: Long, val until: Long, val duration: Long, val deadline: Long,
        val borrow: (() -> ReplayCaption?)?,
    )
    private var rewind: Rewind? = null
    private var failed = false
    internal data class Status(
        val startMs: Long?, val endMs: Long?, val captionsOnMute: Boolean,
        val followClock: Boolean, val pending: Boolean, val closed: Boolean, val failed: Boolean,
        val rewindUntilMs: Long?, val rewindDeadlineMs: Long?,
    ) {
        val active get() = followClock || captionsOnMute || rewindUntilMs != null
    }

    val status get() = Status(startMs, endMs, captionsOnMute,
        endMs != null || untilMs != null || pending != null, pending != null, closed, failed,
        rewind?.until, rewind?.takeIf { it.borrow != null }?.deadline)

    fun enabled(action: ReplayAction, clock: ReplayClock): Boolean {
        if (closed) return false
        if (action == ReplayAction.CLEAR) return startMs != null
        if (action == ReplayAction.MUTE || action == ReplayAction.REWIND) return true
        if (!clock.ready || pending != null) return false
        val start = startMs
        return when (action) {
            ReplayAction.START -> clock.durationMs - clock.positionMs > 4_000L &&
                clock.allowsLoop(clock.positionMs, clock.positionMs + 2_000L)
            ReplayAction.END -> start != null && endMs == null && clock.positionMs - start >= 2_000L &&
                clock.allowsLoop(start, clock.positionMs)
            ReplayAction.SUBTITLES -> clock.positionMs > 0L
            ReplayAction.BACKWARD -> clock.paused && clock.positionMs > 0L
            ReplayAction.FORWARD -> clock.paused && !clock.atEnd
        }
    }

    fun pick(action: ReplayAction, clock: ReplayClock, commands: ReplayCommands): Boolean {
        if (!enabled(action, clock)) return false
        failed = false
        when (action) {
            ReplayAction.START -> {
                startMs = clock.positionMs
                endMs = null
                revision = clock.revision
            }
            ReplayAction.END -> {
                cancelRewind()
                endMs = clock.positionMs
                // A repeat cannot run beyond B to complete an earlier caption replay.
                if ((untilMs ?: 0) > clock.positionMs) finishReplay()
                return seek(requireNotNull(startMs), clock, commands)
            }
            ReplayAction.CLEAR -> clearLoop()
            ReplayAction.SUBTITLES -> {
                if (!acquire(commands)) return false
                untilMs = maxOf(untilMs ?: 0, rewind?.until ?: 0, clock.positionMs)
                rewind = null
                val target = (clock.positionMs - 10_000L).coerceAtLeast(0)
                checkRange(clock.positionMs)
                checkRange(target)
                return seek(target, clock, commands)
            }
            ReplayAction.MUTE -> {
                captionsOnMute = !captionsOnMute
                if (!captionsOnMute) {
                    muted = false
                    if (untilMs == null && rewind == null) restore()
                }
            }
            ReplayAction.REWIND -> return commands.toggleRewind?.invoke() == true
            ReplayAction.BACKWARD, ReplayAction.FORWARD ->
                return commands.step?.invoke(action == ReplayAction.BACKWARD) == true
        }
        return true
    }

    /** Observe an accepted viewer command. Never issue a second seek or infer one from progress. */
    fun userSeek(before: ReplayClock, accepted: Long, target: Long?, borrow: () -> ReplayCaption?) {
        if (closed || accepted == before.revision || target == null) return
        val prior = rewind?.takeIf { revision == before.revision && it.duration == before.durationMs }
        // Relative taps accumulate against the outstanding destination, not the old playhead.
        val origin = if (before.seeking || before.busy) {
            if (prior?.borrow == null || before.targetMs != prior.target) return
            prior.target
        } else before.positionMs
        if (origin !in 0 until before.durationMs || target < 0 || origin - target !in 1_000L..30_000L) return
        val until = maxOf(origin, prior?.until ?: 0L, untilMs?.takeIf { revision == before.revision } ?: 0L)
        pending = null
        untilMs = null
        revision = accepted
        // A paused clock may already be past B. Never loop before the saved return point.
        checkRange(until)
        checkRange(target)
        rewind = Rewind(origin, target, until, before.durationMs, before.nowMs + 15_000L, borrow)
    }

    fun cancelRewind() {
        if (rewind == null) return
        rewind = null
        if (untilMs == null && !muted) restore()
    }

    private fun advanceRewind(clock: ReplayClock) {
        val request = rewind ?: return
        if (clock.durationMs != request.duration || clock.targetMs?.let { it != request.target } == true)
            return cancelRewind()
        val borrow = request.borrow
        if (borrow != null) {
            if (clock.nowMs >= request.deadline) return cancelRewind()
            if (clock.seeking || clock.busy || clock.scrubbing) return
            val landing = clock.landingMs ?: return cancelRewind()
            // Media3 can confirm a buffered seek with two moving polls. Native seeks clear the target.
            val matched = abs(landing - request.target) <= 1_000L ||
                clock.targetMs == request.target && landing - request.target in 0L..5_000L
            if (!matched || landing < 0 || request.origin - landing !in 1_000L..30_000L) return cancelRewind()
            if (!clock.ready || clock.positionMs >= request.origin) return
            if (caption == null) caption = borrow() ?: return cancelRewind()
            rewind = request.copy(borrow = null)
        }
        if (clock.ready && clock.positionMs >= request.until) cancelRewind()
    }

    fun advance(clock: ReplayClock, playerMuted: Boolean, commands: ReplayCommands) {
        if (closed) return
        if (caption?.current?.invoke() == false) {
            rewind = null
            untilMs = null
            restore()
        }
        // An explicit Off stays off until a fresh mute edge. Never retry a missing track on every tick.
        val hold = playerMuted && captionsOnMute
        if (muted != hold) {
            muted = hold
            if (hold) acquire(commands) else if (untilMs == null && rewind == null) restore()
        }
        if (revision != null && revision != clock.revision) {
            // Another command (including MediaSession, chapter or gesture) supersedes our return.
            pending = null
            finishReplay()
            (clock.targetMs ?: clock.landingMs)?.let(::checkRange)
        }
        revision = clock.revision
        advanceRewind(clock)
        // Recheck the whole interval when a late marker arrives, even just after landing at A.
        startMs?.let { if (!clock.allowsLoop(it, endMs ?: (it + 2_000L))) clearLoop() }
        val returning = pending
        if (returning != null) {
            val landing = clock.landingMs
            // A buffered Media3 seek can be proved by two moving polls. Its first clock can
            // be several seconds past the target at high speed, but it must still precede B.
            val verifiedPoll = clock.targetMs == returning.target && landing != null &&
                landing - returning.target in 0L..5_000L && landing < (endMs ?: Long.MAX_VALUE)
            if (!clock.seeking && !verifiedPoll && (landing == null || abs(landing - returning.target) > 1_000L)) {
                failReturn()
                return
            }
            // A restart can precede a queued clock sample from B or the pre-rewind position.
            // Wait for the new clock before repeating or restoring the hidden subtitle.
            val oldCaptionClock = untilMs?.let { landing != null && it - landing > 1_000L && clock.positionMs >= it } == true
            if (clock.seeking || oldCaptionClock || endMs?.let { clock.positionMs >= it } == true) {
                if (clock.nowMs - returning.issuedMs >= 15_000L) failReturn()
                return
            }
            pending = null
        }
        if (!clock.ready) return
        if (clock.positionMs >= (untilMs ?: Long.MAX_VALUE)) finishReplay()
        val start = startMs ?: return
        val end = endMs ?: return
        if (!clock.allowsLoop(start, clock.positionMs)) {
            clearLoop()
        } else if (!clock.paused && clock.positionMs >= end) {
            seek(start, clock, commands)
        }
    }

    private fun seek(target: Long, clock: ReplayClock, commands: ReplayCommands): Boolean {
        val accepted = commands.seek(target)
        if (accepted == null || accepted == clock.revision) {
            failReturn()
            return false
        }
        revision = accepted
        pending = Return(target, clock.nowMs)
        return true
    }

    private fun acquire(commands: ReplayCommands): Boolean {
        if (caption?.current?.invoke() == true) return true
        restore()
        caption = commands.captions()
        return caption != null
    }

    private fun checkRange(target: Long) {
        val end = endMs ?: return
        if (target < requireNotNull(startMs) || target >= end) clearLoop()
    }

    private fun clearLoop() {
        if (untilMs == null) pending = null
        startMs = null
        endMs = null
    }

    private fun failReturn() {
        failed = !closed
        pending = null
        clearLoop()
        finishReplay()
    }

    private fun finishReplay() {
        rewind = null
        untilMs = null
        if (!muted) restore()
    }

    private fun restore() {
        val previous = caption
        caption = null
        previous?.restore?.invoke()
    }

    fun cancel() {
        captionsOnMute = false
        muted = false
        pending = null
        clearLoop()
        finishReplay()
    }

    fun close() {
        closed = true
        cancel()
    }
}
