package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.cast.CastSeekStamp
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
    return hasStartupReceipt()
}

private fun PlayerState.hasStartupReceipt() =
    when (startupEvidence) {
        PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT,
        PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.AUDIO_ONLY -> true
        PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.UNAVAILABLE -> false
    }

internal fun PlayerPlaybackSessionKey.ownsPlaybackReceipt(current: PlayerPlaybackSessionKey, engineMatches: Boolean) =
    engineMatches && outerSessionId == current.outerSessionId && revision == current.revision && playable === current.playable

/** One opening seek per physical decoder load. Only measured telemetry can confirm it. */
internal class ManualEpisodeResume(private val targetMs: Long) {
    var protecting = true
        private set
    private var engineToken: Any? = null
    private var load = 0L
    private var attempted = false
    private var issuedRevision: Long? = null
    private var viewerTarget: Long? = null
    private var abandonedRevision: Long? = null
    private enum class Opening { MANUAL, ENGINE, FOLLOWER, RECEIVER }
    private var opening = Opening.MANUAL
    val passive get() = opening != Opening.MANUAL
    val followingOnly get() = protecting && opening == Opening.FOLLOWER && viewerTarget == null
    val pending get() = protecting && !passive && viewerTarget == null
    val protectedPositionMs get() = (viewerTarget ?: targetMs).takeIf { protecting }

    fun retire() { protecting = false }

    companion object {
        // Continue Watching already asks the decoder to seek. A follower waits for the host.
        fun protectOnly(targetMs: Long) = ManualEpisodeResume(targetMs).apply { opening = Opening.FOLLOWER }
        fun engineStart(targetMs: Long) = ManualEpisodeResume(targetMs).apply { opening = Opening.ENGINE }
    }

    fun canCast(state: PlayerState) = state.hasPlaybackReceipt() && state.seekLoad == load &&
        state.seekRevision == abandonedRevision && viewerTarget == null

    fun receiverPosition(positionMs: Long) {
        // A confirmed Cast transfer takes over transport, even below the protected saved spot.
        if (positionMs >= targetMs) retire() else opening = Opening.RECEIVER
    }

    // The player can render a stale opening frame before a deferred or requested jump lands.
    // While a decoder command is pending, the engine itself steps from its target.
    fun deferredSeekBy(state: PlayerState, deltaMs: Long): Long? {
        if (!protecting || state.seekPending) return null
        val cursor = viewerTarget ?: targetMs.takeIf { pending && !attempted && abandonedRevision == null }
        return cursor?.let { boundedSeekBy(it, deltaMs, state.durationMs) }
    }

    // Record an accepted viewer command synchronously, even before the first duration or frame.
    fun viewerSeek(before: PlayerState, after: PlayerState, target: Long) {
        if (!protecting || before.seekLoad != after.seekLoad || before.seekRevision == after.seekRevision) return
        abandonedRevision = null
        viewerTarget = after.seekTargetMs ?: target.coerceAtLeast(0L)
    }

    private fun PlayerState.landedAt(target: Long): Boolean {
        val landing = seekLandingMs ?: return false
        return (positionMs > 0L || target == 0L) && (kotlin.math.abs(positionMs - target) <= 2_000L ||
            kotlin.math.abs(landing - target) <= 2_000L && positionMs >= target)
    }

    fun observe(token: Any, state: PlayerState, seek: (Long) -> PlayerState) {
        if (!protecting) return
        if (engineToken !== token || load != state.seekLoad) {
            engineToken = token
            load = state.seekLoad
            attempted = false
            issuedRevision = null
            abandonedRevision = null
        }
        if (passive && viewerTarget == null) {
            if (!state.hasPlaybackReceipt() || state.durationMs <= 0L) return
            if (state.positionMs >= targetMs || opening == Opening.ENGINE &&
                (!state.durationEstimated && targetMs >= state.durationMs - 10_000L || state.landedAt(targetMs))) retire()
            else if (!followingOnly) abandonedRevision = state.seekRevision
            return
        }
        if (state.seekRevision != state.seekLoad && state.seekRevision != issuedRevision) {
            // A viewer's own accepted seek, including a rewind to zero, supersedes this jump.
            viewerTarget = state.seekTargetMs ?: viewerTarget
            if (state.hasPlaybackReceipt()) {
                // An opening restart near zero can race the viewer's command. Keep the requested
                // cursor until the measured clock reaches it or the original saved position.
                val requested = viewerTarget
                if (state.positionMs >= targetMs || requested != null && state.landedAt(requested)) retire()
                else if (state.seekLandingMs == null) {
                    viewerTarget = null // No SEEK arrived. Keep the saved point until natural catch-up.
                    abandonedRevision = state.seekRevision
                }
            }
            return
        }
        if (!state.hasPlaybackReceipt() || state.durationMs <= 0L) return
        val override = viewerTarget
        if (override != null) {
            if (kotlin.math.abs(state.positionMs - override) <= 2_000L || state.positionMs >= override) retire()
        } else if (state.seekRevision != state.seekLoad) {
            if (state.positionMs >= targetMs || state.landedAt(targetMs)) retire()
            else abandonedRevision = state.seekRevision
        } else if (!state.durationEstimated && targetMs >= state.durationMs - 10_000L || state.positionMs >= targetMs) {
            // The file is already over at this point, or normal playback has reached it.
            retire()
        } else if (!attempted) {
            attempted = true
            val issued = seek(targetMs)
            if (issued.seekLoad == state.seekLoad && issued.seekRevision > state.seekRevision)
                issuedRevision = issued.seekRevision
        } else {
            // A refused command never entered the seek state. Wait for a fresh usable sample.
            abandonedRevision = state.seekRevision
        }
    }
}

internal fun Playable.openingResumeProtection(): ManualEpisodeResume? =
    startPositionMs.takeIf { it > 5_000L && !isTrailer && !isLive && privateSession == null }
        ?.let { ManualEpisodeResume.engineStart(it) }

// Reading the last packets can extend the reported duration during a viewer jump.
// Its original target must still belong to the closing window on both clocks.
private fun endSeekLengthGrew(target: Long, previous: Long, current: Long) =
    current > previous && target.isEndSeekTarget(previous) && target.isEndSeekTarget(current)

/** Scoped to one mounted engine. An explicit jump can navigate at a real EOF without
 * turning the requested destination, or the last frame before it, into watched time. */
internal class ViewerEndSeek {
    private data class Request(
        val load: Long, val revision: Long, val duration: Long, val target: Long, val intent: Long, val playedMs: Long,
        val estimated: Boolean,
    ) {
        fun destination(state: PlayerState) = if (estimated && !state.durationEstimated)
            target.coerceAtMost(state.durationMs) else target

        fun matches(state: PlayerState) =
            state.seekLoad == load && state.seekRevision == revision &&
                (state.durationMs == duration || estimated && state.durationMs > 0L ||
                    endSeekLengthGrew(target, duration, state.durationMs)) &&
                !state.hasError && state.engineFallbackReason == null &&
                (if (state.seekPending) state.seekTargetMs == destination(state)
                else state.seekLandingMs != null && (state.seekTargetMs == null || state.seekTargetMs == destination(state)))
    }
    private var request: Request? = null

    fun issued(before: PlayerState, after: PlayerState, intent: PlaybackIntentState) {
        // Another button press can supersede a seek before the renderer settles. Carry forward
        // only our own uninterrupted chain, never an opening resume or an automatic skip.
        // A rejected repeat can leave the accepted seek pending or just landed.
        // It cannot withdraw that command or turn the landing into a watched frame.
        // Pause and play change intent, not the viewed position before a held end seek.
        // A new accepted command records its own intent for navigation below.
        val chain = request?.takeIf { it.matches(before) &&
            (it.intent == intent.viewerIntentRevision || it.target.isEndSeekTarget(it.duration)) }
        if (chain != null && chain.matches(after)) return
        val fromViewer = before.hasPlaybackReceipt() || (!before.hasEnded && before.seekPending && chain != null)
        val target = after.seekTargetMs ?: after.seekLandingMs
        request = if (fromViewer && before.durationMs > 0L &&
            before.seekLoad == after.seekLoad && after.seekRevision > before.seekRevision &&
            (after.seekPending || after.seekLandingMs != null) && target != null && target in 0L..after.durationMs &&
            (after.durationMs == before.durationMs || before.durationEstimated ||
                endSeekLengthGrew(target, before.durationMs, after.durationMs)) &&
            !after.hasError && after.engineFallbackReason == null)
            Request(after.seekLoad, after.seekRevision, after.durationMs, target, intent.viewerIntentRevision,
                chain?.playedMs ?: before.positionMs, after.durationEstimated)
        else null
    }

    // A seek can land several frames before EOF. Only sustained playback after the
    // landing restores ordinary progress, even when Next can already use the real EOF.
    fun observe(state: PlayerState) {
        val issued = request ?: return
        val landed = state.seekLandingMs ?: return
        if (issued.matches(state) && state.hasPlaybackReceipt() && !state.isPaused && state.positionMs - landed >= 5_000L)
            request = null
    }

    fun holdsProgress(state: PlayerState): Boolean {
        val issued = request ?: return false
        return issued.destination(state).isEndSeekTarget(state.durationMs) && issued.matches(state)
    }

    // A run of forward presses has just one known viewing point, before the first press.
    fun playedBeforeJump(end: PlayerState): Long? =
        request?.playedMs?.takeIf { holdsProgress(end) && it in (end.durationMs - end.durationMs / 20)..end.durationMs }

    fun reached(end: PlayerState, current: PlayerState, intent: PlaybackIntentState): Boolean {
        val issued = request ?: return false
        return intent.userWantsPlay && intent.blockers.isEmpty() && intent.viewerIntentRevision == issued.intent &&
            holdsProgress(end) && issued.matches(current) && end.stillEnded(current)
    }
}

/** Shared by the production Cast callback, local tick and final-dispose/intentional-exit paths. */
internal class PlayerProgressTimeline(
    private val owner: String,
    private val originalPlaybackOwner: PlaybackOwnerToken?,
    private val admitted: () -> Boolean,
    private val valid: (Long, Long) -> Boolean,
    private val emit: (PlayerProgressSnapshot) -> Unit,
    private val mountedState: (() -> PlayerState?)? = null,
) {
    var episodeResume: ManualEpisodeResume? = null
    var viewerEndSeek: ViewerEndSeek? = null

    // Cast asks for this both at LOAD and at the receiver's first acknowledgment.
    fun localCastStart(stamp: CastSeekStamp?): CastSeekStamp? {
        val opening = episodeResume?.takeIf { it.protecting } ?: return stamp
        val live = mountedState?.invoke() ?: return null
        return stamp?.takeIf { !closed && originalPlaybackOwner?.isActive == true && admitted() &&
            valid(live.positionMs, live.durationMs) && it.engineRevision == live.seekRevision && opening.canCast(live) }
    }

    fun resumeEpisode(sample: PlayerState, token: Any, seek: (Long) -> PlayerState) {
        val opening = episodeResume?.takeIf { it.protecting } ?: return
        if (closed || remoteActive || remoteProtected || originalPlaybackOwner?.isActive != true ||
            mountedState?.invoke() !== sample || !admitted() || !valid(sample.positionMs, sample.durationMs)) return
        opening.observe(token, sample, seek)
    }

    // Only an admitted control for this file takes over an outstanding personal resume.
    // Even a heartbeat already in sync is authoritative, and leaving must not replay the jump.
    fun followHostClock(sample: PlayerState) {
        if (!closed && !remoteActive && !remoteProtected && originalPlaybackOwner?.isActive == true &&
            mountedState?.invoke() === sample && !sample.hasEnded && !sample.hasError && admitted()) episodeResume?.retire()
    }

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
        if (point != null && episodeResume?.protecting == true && originalPlaybackOwner?.isActive == true &&
            admitted() && valid(point.positionMs, point.durationMs)) episodeResume?.receiverPosition(point.positionMs)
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
        if (closed || episodeResume?.protecting == true || !admitted() || !valid(point.positionMs, point.durationMs)) return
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
        if (mountedState != null) {
            val live = mountedState() ?: return
            if (!live.hasStartupReceipt() || live.seekPending || viewerEndSeek?.holdsProgress(live) == true ||
                live.durationEstimated && !live.hasPlaybackReceipt() && !sameRebuffer(live) ||
                live.positionMs != positionMs || live.durationMs != durationMs) return
        }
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
        if (!state.hasEnded || state.durationEstimated) return false
        val live = if (mountedState != null) mountedState() ?: return false else state
        if (!live.hasEnded || live.hasError || state.hasError || live.engineFallbackReason != null ||
            state.engineFallbackReason != null || live.durationMs != state.durationMs ||
            live.seekLoad != state.seekLoad || live.seekRevision != state.seekRevision) return false
        // Skip Credits can seek straight to EOF without a READY frame. A current terminal still
        // drives sleep and Next. It cannot certify the masked progress in finish() below.
        return !live.seekPending || state.stillEnded(live) &&
            (live.seekTargetMs == live.durationMs || viewerEndSeek?.holdsProgress(live) == true)
    }
    fun finishRequestedEnd(state: PlayerState) {
        if (remoteActive || remoteProtected || originalPlaybackOwner?.isActive != true || !admitsEnd(state)) return
        val played = viewerEndSeek?.playedBeforeJump(state) ?: return
        if (!wouldFinishStory(played, state.durationMs))
            publish(PlayerProgressSnapshot(owner, played, state.durationMs), confirmed = true)
    }
    fun finish(positionMs: Long, durationMs: Long) {
        if (remoteProtected) return flushRemote()
        if (mountedState != null) {
            val live = mountedState() ?: return
            if (live.durationEstimated || live.seekPending || viewerEndSeek?.holdsProgress(live) == true) return
        }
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
        if (!current.hasStartupReceipt() || current.seekPending || current.isRejectedPlayerEnd(playable)) return
        if (viewerExit && !current.durationEstimated && !wouldFinishStory(current.positionMs, current.durationMs) &&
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
        if (state.durationEstimated || !state.hasPlaybackReceipt() || viewerEndSeek?.holdsProgress(state) == true) return
        track(!state.isPaused, state.positionMs, state.durationMs)
    }

    private fun track(playing: Boolean, positionMs: Long, durationMs: Long) {
        val session = tracker ?: return
        if (closed || episodeResume?.protecting == true || originalPlaybackOwner?.isActive != true ||
            !admitted() || !valid(positionMs, durationMs)) return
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
