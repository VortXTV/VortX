package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.integrations.PlaybackScrobbler
import com.vortx.android.integrations.TrackerPosition
import com.vortx.android.model.Playable
import com.vortx.android.model.cwItemIsFinished
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipTimeline

/** Ephemeral mounted timeline identity. This is not a persisted account/schema field. */
data class PlayerProgressSnapshot(
    val owner: String,
    val positionMs: Long,
    val durationMs: Long,
    internal val resumeOnly: Boolean = false,
) {
    // Unknown duration persists the real resume point without granting a watch on report or disposal.
    internal val historyDurationMs: Long get() = if (resumeOnly) 0L else durationMs
}

/** The phone and TV final caches retain the same owner-qualified pair delivered by the real player. */
internal class PlaybackProgressCache(
    private val sessions: com.vortx.android.data.PlaybackSessionLifecycle,
    private val handle: com.vortx.android.data.PlaybackSessionLifecycle.Handle,
) {
    var snapshot: PlayerProgressSnapshot? = null
        private set
    val positionMs: Long get() = snapshot?.positionMs ?: 0L
    val durationMs: Long get() = snapshot?.durationMs ?: 0L
    fun report(point: PlayerProgressSnapshot) {
        snapshot = point
        sessions.report(handle, point.positionMs, point.historyDurationMs)
    }
    fun end(onDurableWatch: (com.vortx.android.data.DurableWatchedPlaybackReceipt) -> Unit = {}) {
        sessions.end(handle, positionMs, snapshot?.historyDurationMs ?: 0L, onDurableWatch)
    }
}

/** A resume position and playWhenReady can both arrive before the renderer. */
internal fun PlayerState.hasPlaybackReceipt() = !isBuffering && hasPresentedSource()

private fun PlayerState.hasPresentedSource(): Boolean {
    if (seekPending || hasError || hasEnded || engineFallbackReason != null) return false
    return when (startupEvidence) {
        PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT,
        PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.AUDIO_ONLY -> true
        PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.UNAVAILABLE -> false
    }
}

internal fun PlayerPlaybackSessionKey.ownsPlaybackReceipt(current: PlayerPlaybackSessionKey, engineMatches: Boolean) =
    engineMatches && outerSessionId == current.outerSessionId && revision == current.revision && playable === current.playable

/** Shared by the production Cast callback, local tick and final-dispose/intentional-exit paths. */
internal class PlayerProgressTimeline(
    private val owner: String,
    private val originalPlaybackOwner: PlaybackOwnerToken?,
    private val admitted: () -> Boolean,
    private val valid: (Long, Long) -> Boolean,
    private val emit: (PlayerProgressSnapshot) -> Unit,
    private val mountedState: (() -> PlayerState?)? = null,
) {
    private var remote: PlayerProgressSnapshot? = null
    private var remoteActive = false
    private var awaitingLocalResume: Long? = null
    private var remoteProtected = false
    private var closed = false
    private var lastPublished: PlayerProgressSnapshot? = null
    private var confirmedLocal: PlayerProgressSnapshot? = null
    private var presented: PlayerState? = null
    private var storyDurationMs = 0L
    private var storyEndSeconds = 0.0

    // Scoped to this source revision. A different cut cannot inherit the current release's story.
    fun protectStory(durationMs: Long, until: Double) {
        storyDurationMs = durationMs
        storyEndSeconds = until
    }
    // A receipt from this exact Cast load can round duration differently. Its position may hold
    // completion for the mounted story, but it never supplies targets to the local seek policy.
    private fun beforeReceiverStoryEnd(positionMs: Long) =
        storyDurationMs > 0 && positionMs / 1000.0 < storyEndSeconds

    private fun wouldFinishStory(positionMs: Long, durationMs: Long, receiver: Boolean = false) =
        (receiver || durationMs == storyDurationMs) && beforeReceiverStoryEnd(positionMs) &&
            TrackerPosition(positionMs, durationMs).watched

    private var receiverReceipt: CastConfirmedProgress? = null
    var tracker: Lazy<PlaybackScrobbler?>? = null
    private var resumeGeneration = 0L
    internal class LocalResumeTicket internal constructor(
        val owner: String, val engine: Any, val generation: Long, val baseline: Any, val targetMs: Long,
    ) {
        var issuedRevision: Long? = null
            private set

        fun issued(state: PlayerState) {
            if (baseline is PlayerState && state.seekLoad == baseline.seekLoad && state.seekRevision > baseline.seekRevision)
                issuedRevision = state.seekRevision
        }
    }
    var localResumeTicket: LocalResumeTicket? = null
        private set

    fun remote(point: CastConfirmedProgress?, active: Boolean, resumePositionMs: Long?) {
        if (closed || point?.owner?.let { it != owner } == true) return
        if (mountedState != null && mountedState() == null) return
        if (!active && point == null) {
            // An unconfirmed LOAD has no remote history to flush. Do not replay an earlier Cast
            // snapshot over resumed local history or erase its still-pending handback receipt.
            remoteActive = false
            if (remote == null) {
                remoteProtected = false
                awaitingLocalResume = null
                localResumeTicket = null
            }
            return
        }
        if (active && !remoteActive && point == null) remote = null
        if (point != null) remote = PlayerProgressSnapshot(owner, point.positionMs, point.durationMs,
            resumeOnly = beforeReceiverStoryEnd(point.positionMs) && point.durationMs > 0 &&
                cwItemIsFinished("series", point.positionMs.toFloat() / point.durationMs, 0, 0))
        remoteActive = active
        if (active) {
            presented = null
            remoteProtected = true
            localResumeTicket = null
        } else if (remoteProtected && remote != null) awaitingLocalResume = resumePositionMs
        else if (remote == null) remoteProtected = false
        flushRemote()
        // Suspension, buffering and unconfirmed seeks replay the same object for history only.
        if (active && point != null && point !== receiverReceipt) {
            receiverReceipt = point
            val playing = point.playing ?: return
            if (remote == lastPublished && mountedState?.invoke() != null)
                track(playing, point.positionMs, point.durationMs)
        }
    }
    private fun flushRemote() { remote?.let(::publish) }
    private fun publish(point: PlayerProgressSnapshot, confirmed: Boolean = false) {
        if (closed || !admitted() || !valid(point.positionMs, point.durationMs)) return
        confirmedLocal = point.takeIf { confirmed }
        // The terminal callback, an explicit exit and disposal can all see the same mounted point.
        // A promotion at the same position is distinct because resumeOnly changes.
        if (lastPublished == point) return
        lastPublished = point
        emit(point)
    }
    /** Capture the actual engine's pre-seek state, before issuing the returned-point seek. */
    fun beginLocalResume(engine: Any, baseline: Any): LocalResumeTicket? {
        val target = awaitingLocalResume ?: return null
        if (closed || remoteActive || !remoteProtected || !admitted()) return null
        return LocalResumeTicket(owner, engine, ++resumeGeneration, baseline, target).also { localResumeTicket = it }
    }
    /** Called on each real engine StateFlow emission, independently of the five-second history loop. */
    fun acknowledgeLocalResume(ticket: LocalResumeTicket, engine: Any, mountedOwner: String,
        sample: Any, positionMs: Long, durationMs: Long, buffering: Boolean): Boolean {
        if (closed || remoteActive || !remoteProtected || localResumeTicket !== ticket ||
            ticket.generation != resumeGeneration || ticket.owner != owner || mountedOwner != owner ||
            ticket.engine !== engine || sample === ticket.baseline || buffering || !admitted() ||
            !valid(positionMs, durationMs)) return false
        var target = ticket.targetMs
        if (mountedState != null) {
            val live = mountedState() ?: return false
            if (ticket.baseline is PlayerState && ticket.baseline.seekLoad != live.seekLoad) return false
            if (sample is PlayerState) {
                if (sample.seekPending || sample.seekLoad != live.seekLoad || sample.seekRevision != live.seekRevision) return false
                // A second accepted seek can replace the receiver target before the first one presents.
                // Clock drift alone cannot, even after a BUFFERING or playback-intent change.
                val issued = ticket.issuedRevision
                if (issued != null) {
                    // Media3 can establish a requested target by a pair of moving polls at high speed.
                    // MPV does not confirm an exact destination, so require its measured landing.
                    val landed = live.seekLandingMs?.let {
                        live.seekTargetMs == ticket.targetMs || kotlin.math.abs(it - ticket.targetMs) <= 2_000L
                    } == true
                    if (sample.seekRevision > issued || (sample.seekRevision == issued && landed)) target = live.positionMs
                }
            }
            if (!live.hasPlaybackReceipt() || live.durationMs != durationMs ||
                kotlin.math.abs(live.positionMs - target) > 2_000L) return false
        }
        if (kotlin.math.abs(positionMs - target) > 2_000L) return false
        remoteProtected = false
        awaitingLocalResume = null
        localResumeTicket = null
        local(positionMs, durationMs)
        // The player may already be unpaused. A matching seek need not change any Compose key.
        updateTracker()
        return true
    }
    fun local(positionMs: Long, durationMs: Long, buffering: Boolean = false) {
        // Periodic samples cannot acknowledge a seek: the real engine/generation receipt above does.
        if (closed || remoteActive || remoteProtected || buffering) return
        if (mountedState != null && mountedState()?.seekPending != false) return
        // A cut can arrive after a legitimate tick has already crossed the watched threshold.
        val resumeOnly = durationMs > 0L && cwItemIsFinished("series", positionMs.toFloat() / durationMs, 0, 0)
        publish(PlayerProgressSnapshot(owner, positionMs, durationMs, resumeOnly))
    }
    private var creditsSeek: Pair<Long, SkipSegment>? = null

    fun issuedSkip(before: PlayerState, after: PlayerState, segment: SkipSegment) {
        creditsSeek = if (segment.kind == SkipSegment.Kind.CREDITS && before.seekLoad == after.seekLoad &&
            !before.hasEnded && after.seekRevision > before.seekRevision && after.seekPending &&
            after.durationMs > 0 && after.seekTargetMs == after.durationMs &&
            before.positionMs / 1000.0 >= segment.start && before.positionMs / 1000.0 < segment.end)
            after.seekRevision to segment else null
    }

    /** MPV can report EOF without a final time-pos. This command can navigate, never grant progress. */
    fun completedCreditsSkip(state: PlayerState, markers: SkipTimeline, pending: Boolean): Boolean {
        val (revision, segment) = creditsSeek ?: return false
        return !pending && state.seekPending && state.seekRevision == revision && state.seekTargetMs == state.durationMs &&
            segment in markers.segments && !markers.holdsAdvance(state.positionMs) && admitsEnd(state)
    }

    fun admitsEnd(state: PlayerState): Boolean {
        if (!state.hasEnded) return false
        val live = if (mountedState != null) mountedState() ?: return false else state
        if (!live.hasEnded || live.seekLoad != state.seekLoad || live.seekRevision != state.seekRevision) return false
        // Skip Credits can seek straight to EOF without a READY frame. A current terminal still
        // drives sleep and Next. It cannot certify the masked progress in finish() below.
        return !live.seekPending || (live.durationMs > 0 && (live.seekTargetMs ?: -1) >= live.durationMs)
    }
    fun finish(positionMs: Long, durationMs: Long) {
        if (remoteProtected) return flushRemote()
        if (mountedState != null && mountedState()?.seekPending != false) return
        publish(PlayerProgressSnapshot(owner, positionMs, durationMs), confirmed = true)
    }
    fun exit(state: PlayerState, playable: Playable, viewerExit: Boolean = false) {
        if (playable.privateSession != null) return
        // Back can beat collection of the latest settled handback sample.
        localResumeTicket?.let { ticket ->
            val live = mountedState?.invoke()
            if (live != null && !live.isRejectedPlayerEnd(playable))
                acknowledgeLocalResume(ticket, ticket.engine, owner, live, live.positionMs, live.durationMs, live.isBuffering)
        }
        if (remoteProtected) return flushRemote()
        if (confirmedLocal != null || state.isRejectedPlayerEnd(playable)) return
        val current = if (mountedState != null) mountedState() ?: return else state
        if (current.seekPending || current.isRejectedPlayerEnd(playable)) return
        if (viewerExit && !wouldFinishStory(current.positionMs, current.durationMs) &&
            (current.hasPlaybackReceipt() || sameRebuffer(current)))
            finish(current.positionMs, current.durationMs)
        else local(current.positionMs, current.durationMs)
    }

    /** A rebuffer may retain the exact point already presented. A different seek target cannot. */
    private fun sameRebuffer(state: PlayerState): Boolean {
        val prior = presented ?: return false
        return state.isBuffering && state.hasPresentedSource() && state.startupEvidence == prior.startupEvidence &&
            state.seekRevision == prior.seekRevision && state.positionMs == prior.positionMs && state.durationMs == prior.durationMs
    }

    fun observePresentation(state: PlayerState, rejected: Boolean) {
        if (closed || remoteProtected || rejected) presented = null
        else if (state.hasPlaybackReceipt()) presented = state
        else if (!sameRebuffer(state)) presented = null
    }

    /** A delayed UI event is only a trigger. Never start from a Cast-induced pause or the old local clock. */
    fun updateTracker() {
        if (closed || remoteProtected || remoteActive) return
        val state = mountedState?.invoke() ?: return
        if (!state.hasPlaybackReceipt()) return
        track(!state.isPaused, state.positionMs, state.durationMs)
    }

    private fun track(playing: Boolean, positionMs: Long, durationMs: Long) {
        val session = tracker ?: return
        if (closed || originalPlaybackOwner?.isActive != true || !admitted() || !valid(positionMs, durationMs)) return
        val point = TrackerPosition(positionMs, durationMs)
        if (playing) session.value?.start(point)
        else if (session.isInitialized()) session.value?.pause(point)
    }

    fun retryPositionMs(state: PlayerState, playable: Playable, admittedPositionMs: Long? = null): Long {
        val current = (admittedPositionMs ?: state.positionMs).coerceAtLeast(0L)
        if (!state.isRejectedPlayerEnd(playable)) return current
        // The admitted local clock can include a seek after the last history tick. Only a confirmed
        // receiver still owning this timeline can override it, including during Cast handback.
        return lastPublished?.takeIf { admittedPositionMs == null || (remoteProtected && remote == it) }
            ?.positionMs ?: current
    }
    fun scrobbleStopProgress(rejected: Boolean): Double? = scrobbleStopPoint(rejected)?.percent
    fun scrobbleStopPoint(rejected: Boolean): TrackerPosition? {
        // A real Back closes timeline admission before disposal. Only an owner change revokes this token.
        if (originalPlaybackOwner?.isActive != true) return null
        val point = if (remoteProtected) remote?.takeIf { it == lastPublished } else confirmedLocal
        return if (rejected || point == null || point.durationMs <= 0L ||
            (remoteProtected && (point.resumeOnly || wouldFinishStory(point.positionMs, point.durationMs, receiver = true)))) TrackerPosition(0, 0)
        else TrackerPosition(point.positionMs, point.durationMs)
    }
    fun close() { closed = true; localResumeTicket = null }
}
