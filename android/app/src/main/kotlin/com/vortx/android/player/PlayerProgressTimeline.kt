package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.integrations.PlaybackScrobbler
import com.vortx.android.integrations.TrackerPosition
import com.vortx.android.model.Playable
import com.vortx.android.model.cwItemIsFinished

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
internal fun PlayerState.hasPlaybackReceipt(): Boolean {
    if (isBuffering || hasError || hasEnded || engineFallbackReason != null) return false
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
    private val mountedState: (PlayerState) -> PlayerState? = { it },
) {
    private var remote: PlayerProgressSnapshot? = null
    private var remoteActive = false
    private var awaitingLocalResume: Long? = null
    private var remoteProtected = false
    private var closed = false
    private var lastPublished: PlayerProgressSnapshot? = null
    private var confirmedLocal: PlayerProgressSnapshot? = null
    private var resumeGeneration = 0L
    internal class LocalResumeTicket internal constructor(
        val owner: String, val engine: Any, val generation: Long, val baseline: Any, val targetMs: Long,
    )
    var localResumeTicket: LocalResumeTicket? = null
        private set

    fun remote(point: CastConfirmedProgress?, active: Boolean, resumePositionMs: Long?) {
        if (closed || point?.owner?.let { it != owner } == true) return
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
        if (point != null) remote = PlayerProgressSnapshot(owner, point.positionMs, point.durationMs)
        remoteActive = active
        if (active) {
            remoteProtected = true
            localResumeTicket = null
        } else if (remoteProtected && remote != null) awaitingLocalResume = resumePositionMs
        else if (remote == null) remoteProtected = false
        flushRemote()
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
            !valid(positionMs, durationMs) || kotlin.math.abs(positionMs - ticket.targetMs) > 2_000L) return false
        remoteProtected = false
        awaitingLocalResume = null
        localResumeTicket = null
        local(positionMs, durationMs)
        return true
    }
    fun local(positionMs: Long, durationMs: Long, buffering: Boolean = false) {
        // Periodic samples cannot acknowledge a seek: the real engine/generation receipt above does.
        if (closed || remoteActive || remoteProtected || buffering) return
        // A cut can arrive after a legitimate tick has already crossed the watched threshold.
        val resumeOnly = durationMs > 0L && cwItemIsFinished("series", positionMs.toFloat() / durationMs, 0, 0)
        publish(PlayerProgressSnapshot(owner, positionMs, durationMs, resumeOnly))
    }
    fun finish(positionMs: Long, durationMs: Long) {
        if (remoteProtected) flushRemote() else publish(PlayerProgressSnapshot(owner, positionMs, durationMs), confirmed = true)
    }
    fun exit(state: PlayerState, playable: Playable, viewerExit: Boolean = false) {
        if (remoteProtected) return flushRemote()
        if (confirmedLocal != null || state.isRejectedPlayerEnd(playable)) return
        val current = if (viewerExit) mountedState(state) ?: return else state
        if (current.isRejectedPlayerEnd(playable)) return
        if (viewerExit && current.hasPlaybackReceipt()) finish(current.positionMs, current.durationMs)
        else local(current.positionMs, current.durationMs)
    }

    /** Re-read the mounted engine before opening either tracker. A delayed UI event is only a trigger. */
    fun updateTracker(observed: PlayerState, tracker: Lazy<PlaybackScrobbler?>) {
        if (closed || originalPlaybackOwner?.isActive != true || !admitted()) return
        val state = mountedState(observed) ?: return
        if (!state.hasPlaybackReceipt() || !valid(state.positionMs, state.durationMs)) return
        val point = TrackerPosition(state.positionMs, state.durationMs)
        if (!state.isPaused) tracker.value?.start(point)
        else if (tracker.isInitialized()) tracker.value?.pause(point)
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
        return if (rejected || point == null || point.durationMs <= 0L) TrackerPosition(0, 0)
        else TrackerPosition(point.positionMs, point.durationMs)
    }
    fun close() { closed = true; localResumeTicket = null }
}
