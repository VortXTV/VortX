package com.vortx.android.cast

import com.vortx.android.player.PlayerState
import com.vortx.android.player.boundedSeekBy
import java.security.MessageDigest

private fun castContentDigest(url: String) = MessageDigest.getInstance("SHA-256").digest(url.toByteArray())

/** In-memory media proof. The owner is an opaque mounted selection, never an account or source URL. */
data class CastConfirmedProgress(val owner: String, val positionMs: Long, val durationMs: Long, val playing: Boolean? = null)

/** Receiver transport and clock from one accepted LOAD. The local command token stays on this device. */
internal class CastHandback(val owner: String, val positionMs: Long, val wantsPlay: Boolean, val localIntentAtLoad: Any?)
internal data class CastTimelineUpdate(val point: CastConfirmedProgress?, val remoteActive: Boolean, val resumePositionMs: Long?)

internal enum class CastFailure { CONNECTION, MEDIA, TIMEOUT, DISCONNECTED, CAPTION, AUDIO_ONLY, PERMISSION, LOCAL_SEEK, PAUSED_START, SOURCE_TIMEOUT }

/** Dimensions are optional. Legacy playlist MIME types do not establish an audio-only stream. */
internal enum class CastVideoOutput {
    AUDIO_ONLY, UNREPORTED, VIDEO;

    companion object {
        fun read(canSendVideo: Boolean, contentType: String?, width: Int, height: Int): CastVideoOutput {
            if (!canSendVideo) return AUDIO_ONLY
            val mime = contentType?.substringBefore(';')?.trim()?.lowercase()
            if (mime?.startsWith("audio/") == true && mime != "audio/x-mpegurl" && mime != "audio/mpegurl") {
                return AUDIO_ONLY
            }
            return if (width > 0 && height > 0) VIDEO else UNREPORTED
        }
    }
}

/** PiP can issue and finish an engine seek between two Cast callbacks without touching the screen. */
internal data class CastSeekStamp(val screenRevision: Long, val engineRevision: Long)

internal fun PlayerState.castSeekStamp(screenRevision: Long): CastSeekStamp? =
    if (seekPending) null else CastSeekStamp(screenRevision, seekRevision)

/** Local authority captured at LOAD, held only until the receiver accepts or rejects the transfer. */
internal class CastLocalStart(val autoplay: Boolean, val unchanged: () -> Boolean)

/** Short-lived consent for one selected track. The key is opaque and never sent to the receiver. */
internal class CastCaptionApproval(private val key: String, private val stillSelected: () -> Boolean) {
    fun currentKey(): String? = key.takeIf { runCatching(stillSelected).getOrDefault(false) }
}

/** The real adapter delegates session ordering, receiver-status admission and retirement to this class. */
internal class CastSessionCoordinator(
    private val validProgress: (Long, Long) -> Boolean = { _, duration -> duration > 0L },
    private val timeline: (CastTimelineUpdate) -> Unit,
) {
    var onFailure: (String, CastFailure) -> Unit = { _, _ -> }
    private fun report(failure: CastFailure) {
        if (!leaving) owner?.let { onFailure(it, failure) }
    }

    data class Binding(val session: Any, val client: Any, val route: String, val epoch: Long) {
        fun same(other: Binding?): Boolean = other != null && session === other.session && client === other.client && route == other.route && epoch == other.epoch
    }
    class Stop(val binding: Binding, val loadId: String, private val content: ByteArray) {
        var issued = false
            private set
        fun claim(current: Binding?, receipt: String?, contentId: String?, contentUrl: String?, ad: Boolean): Boolean {
            if (issued || !binding.same(current) || receipt != loadId || contentId.isNullOrBlank() || ad ||
                !contentUrl.isNullOrBlank() && contentUrl != contentId ||
                !MessageDigest.isEqual(content, castContentDigest(contentId))) return false
            issued = true
            return true
        }
    }
    private data class LateStop(val stop: Stop, val expires: Long)
    class LoadTicket internal constructor(val owner: String, val binding: Binding, val caption: CastCaptionApproval?, val deadline: Long)
    data class Status(val receipt: String?, val positionMs: Long, val durationMs: Long,
        val playing: Boolean, val paused: Boolean, val buffering: Boolean, val failed: Boolean = false,
        val activeCaptionKey: String? = null, val output: CastVideoOutput = CastVideoOutput.UNREPORTED,
        val supportsPause: Boolean = false, val supportsSeek: Boolean = false)
    private data class Grant(val owner: String, val route: String, val deadline: Long,
        val caption: CastCaptionApproval?, var session: Any? = null)
    private data class Resume(val deadline: Long, var ready: Boolean = false, var proof: Status? = null)
    private data class Load(val owner: String, val id: String, var binding: Binding,
        var deadline: Long?, val content: ByteArray, val localIntentAtLoad: Any?, val isLive: Boolean,
        var confirmed: Boolean = false, var point: CastConfirmedProgress? = null,
        var playing: Boolean = false, var paused: Boolean = false, var buffering: Boolean = true,
        var resume: Resume? = null, var seekTarget: Long? = null, var seekDeadline: Long? = null,
        var pendingCaption: CastCaptionApproval? = null, var videoReported: Boolean = false,
        var localStart: CastLocalStart? = null, var supportsPause: Boolean = false, var supportsSeek: Boolean = false)
    private var owner: String? = null
    private var grant: Grant? = null
    private var ticket: LoadTicket? = null
    private var load: Load? = null
    // A delayed LOAD may first echo after timeout. Keep only a one-shot cleanup receipt, never its
    // selection, captions, status or timeline. A retry on this receiver gets an independent UUID.
    private val lateStops = mutableListOf<LateStop>()
    private fun expireStops(now: Long) {
        lateStops.removeAll { now >= it.expires || !it.stop.binding.same(binding) }
    }
    private var nextEpoch = 0L
    private var leaving = false
    private var retiredPoint: CastConfirmedProgress? = null
    private var pendingHandback: CastHandback? = null
    var binding: Binding? = null
        private set
    val currentOwner: String? get() = load?.owner
    val loadId: String? get() = load?.id
    val awaitingCaption: Boolean get() = load?.pendingCaption != null
    val isOwned: Boolean get() = load?.confirmed == true
    val canControl: Boolean get() = !leaving && isOwned && load?.resume == null
    val canTogglePlayback: Boolean get() = canControl && load?.supportsPause == true
    val canSeek: Boolean get() = canControl && load?.supportsSeek == true && point != null
    val videoReported: Boolean get() = canControl && load?.videoReported == true
    val isPlaying: Boolean get() = canControl && load?.playing == true && load?.seekTarget == null
    val isPaused: Boolean get() = load?.paused == true
    val isBuffering: Boolean get() = load?.let { it.buffering || it.resume != null || it.seekTarget != null } == true
    val point: CastConfirmedProgress? get() = load?.point

    fun select(next: String?): Stop? {
        if (owner == next) return null
        val stop = retire(stopReceiver = true)
        owner = next
        pendingHandback = null
        leaving = false
        grant = null
        ticket = null
        return stop
    }
    fun observe(session: Any, client: Any, route: String) {
        if (binding?.let { it.session === session && it.client === client && it.route == route } == true) return
        // A pending choice is valid only for the original SDK binding.
        ticket = null
        if (load != null) retire(stopReceiver = false)
        lateStops.clear()
        binding = Binding(session, client, route, ++nextEpoch)
    }
    fun chooseRoute(requestOwner: String, route: String, now: Long, caption: CastCaptionApproval? = null): Boolean {
        if (leaving || owner != requestOwner || route.isBlank()) return false
        retire(stopReceiver = false)
        ticket = null
        grant = Grant(requestOwner, route, now + LOAD_TIMEOUT_MS, caption)
        return true
    }
    // A later selection supersedes an unissued request, even if the new route cannot play video.
    fun refuseChoice(requestOwner: String, failure: CastFailure) {
        if (leaving || owner != requestOwner) return
        grant = null
        ticket = null
        report(failure)
    }
    fun routeFailed(requestOwner: String, route: String, cause: Throwable? = null) {
        if (owner != requestOwner || grant?.route != route) return
        grant = null
        report(if (cause is SecurityException) CastFailure.PERMISSION else CastFailure.CONNECTION)
    }
    fun starting(session: Any, route: String, now: Long) {
        val pending = grant ?: return
        if (pending.owner != owner || pending.route != route || now >= pending.deadline) return
        if (pending.session == null) pending.session = session
    }
    fun started(session: Any, client: Any, route: String, now: Long, currentSession: Any?): LoadTicket? {
        if (session !== currentSession) return null
        val pending = grant
        val requested = !leaving && pending != null && pending.owner == owner && pending.route == route &&
            pending.session === session && now < pending.deadline
        // Late outgoing/foreign callbacks may not retarget a different explicitly chosen successor.
        if (!requested && pending != null) return null
        observe(session, client, route)
        if (pending == null) return null
        grant = null
        return LoadTicket(requireNotNull(owner), requireNotNull(binding), pending.caption, pending.deadline).also { ticket = it }
    }
    fun preparing(request: LoadTicket): Boolean =
        !leaving && ticket === request && owner == request.owner && request.binding.same(binding)

    fun checkOutput(request: LoadTicket, canSendVideo: Boolean): Boolean {
        if (!preparing(request)) return false
        if (!canSendVideo) reject(request, CastFailure.AUDIO_ONLY)
        return canSendVideo
    }

    fun reject(request: LoadTicket, reason: CastFailure) {
        if (!preparing(request)) return
        ticket = null
        report(reason)
    }

    fun begin(request: LoadTicket, id: String, now: Long, content: String,
        localIntentAtLoad: Any? = null, isLive: Boolean = false, localStart: CastLocalStart? = null): Boolean {
        if (content.isBlank() || localStart?.unchanged?.invoke() == false) return false
        if (!preparing(request) || now >= request.deadline || id.isBlank()) return false
        ticket = null
        load = Load(request.owner, id, request.binding, now + LOAD_TIMEOUT_MS, castContentDigest(content),
            localIntentAtLoad = localIntentAtLoad, isLive = isLive, pendingCaption = request.caption, localStart = localStart)
        return true
    }
    fun failLoad(source: Binding, id: String, reason: CastFailure = CastFailure.MEDIA): Stop? {
        val active = load ?: return null
        if (active.confirmed || active.id != id || !source.same(active.binding) || !source.same(binding)) return null
        report(reason)
        return retire(stopReceiver = true)
    }
    fun ended(session: Any, failed: Boolean = false) {
        if (grant?.session === session || ticket?.binding?.session === session) report(CastFailure.CONNECTION)
        if (load?.binding?.session === session) {
            if (!isOwned || failed) report(if (isOwned) CastFailure.DISCONNECTED else CastFailure.CONNECTION)
            retire(stopReceiver = false)
        }
        if (binding?.session === session) { binding = null; lateStops.clear() }
        if (grant?.session === session) grant = null
        if (ticket?.binding?.session === session) ticket = null
    }
    fun suspended(session: Any, client: Any, now: Long) {
        ticket?.takeIf { it.binding.session === session && it.binding.client === client }?.let {
            reject(it, CastFailure.CONNECTION)
        }
        val active = load ?: return
        if (active.binding.session !== session || active.binding.client !== client) return
        if (!active.confirmed) {
            if (active.pendingCaption != null) {
                report(CastFailure.CAPTION)
                retire(stopReceiver = true)
            }
            return
        }
        startResume(active, now)
        // A real suspension retires readiness and any status from before this callback.
        active.resume?.ready = false
        active.resume?.proof = null
    }
    private fun startResume(active: Load, now: Long) {
        if (active.resume != null) return // Repeated SDK callbacks never extend the first suspension's bound.
        active.resume = Resume(now + RECONNECT_TIMEOUT_MS)
        active.playing = false
        active.binding = active.binding.copy(epoch = ++nextEpoch)
        binding = active.binding
        timeline(CastTimelineUpdate(active.point, remoteActive = true, resumePositionMs = null))
    }
    fun resuming(session: Any, client: Any, route: String, now: Long) {
        starting(session, route, now)
        val active = load ?: return
        if (!active.confirmed || route != active.binding.route) return
        startResume(active, now)
        if (now >= requireNotNull(active.resume).deadline) { report(CastFailure.DISCONNECTED); retire(false); return }
        // willResume grants no readiness, including for a repeated or replacement pair.
        // resumed calls this same preparation, then grants readiness for its actual callback.
        active.resume?.ready = false
        if (active.binding.session !== session || active.binding.client !== client) {
            active.binding = Binding(session, client, route, ++nextEpoch)
            binding = active.binding
            active.resume?.proof = null
        }
    }
    fun resumed(session: Any, client: Any, route: String, now: Long, currentSession: Any?): LoadTicket? {
        if (session !== currentSession) return null
        val pending = grant
        if (pending != null) {
            starting(session, route, now)
            return started(session, client, route, now, currentSession)
        }
        if (load?.binding?.route?.let { it != route } == true) {
            retire(stopReceiver = false)
            observe(session, client, route)
            return null
        }
        resuming(session, client, route, now)
        val active = load ?: return null
        val attempt = active.resume ?: return null
        if (active.binding.session !== session || active.binding.client !== client) return null
        attempt.ready = true
        attempt.proof?.let { applyStatus(active, it) }
        return null
    }
    /** Only RemoteMediaClient.onStatusUpdated calls this. Cached reads and progress/timer ticks cannot. */
    fun freshStatus(source: Binding, status: Status, now: Long): Stop? {
        if (leaving || !source.same(binding)) return null
        expireStops(now)
        val retired = lateStops.firstOrNull { it.stop.loadId == status.receipt }
        if (retired != null) {
            // A duplicate echo must not displace a current retry or trigger a second STOP.
            return retired.stop.takeIf { !it.issued && !status.failed &&
                (status.playing || status.paused || status.buffering) }
        }
        val active = load ?: return null
        if (!source.same(active.binding)) return null
        // Until first acceptance the phone owns playback. A newer command wins without a handback.
        if (active.localStart?.unchanged?.invoke() == false) return retire(stopReceiver = true)
        if (active.resume?.let { now >= it.deadline } == true) { report(CastFailure.DISCONNECTED); retire(false); return null }
        if (status.receipt == active.id && status.failed) {
            report(CastFailure.MEDIA)
            retire(stopReceiver = false)
            return null
        }
        if (status.receipt != active.id || !(status.playing || status.paused || status.buffering)) {
            // LOAD is asynchronous. Old-media/idle updates before the first UUID echo are not a
            // rejection of this request; keep its bounded pending state without granting authority.
            if (active.confirmed) retire(stopReceiver = false)
            return null
        }
        // Only the current binding and matching media can reject this load. Never
        // advance history or accept a handback position from the audio-only status.
        if (status.output == CastVideoOutput.AUDIO_ONLY) {
            report(CastFailure.AUDIO_ONLY)
            return retire(stopReceiver = true)
        }
        // A buffering receiver can still reject LOAD. Local playback owns the timeline until acceptance.
        if (!active.confirmed && (status.buffering || active.deadline?.let { now >= it } == true)) return null
        if (active.localStart?.autoplay == false && status.playing) {
            return failLoad(source, active.id, CastFailure.PAUSED_START)
        }
        // Receiver LOAD success alone cannot confirm text playback. Retain the approval only
        // through first acceptance so subsequent receiver-side track changes remain possible.
        active.pendingCaption?.let { approval ->
            val expected = approval.currentKey()
            if (expected == null || status.activeCaptionKey != expected) {
                return failLoad(source, active.id, if (expected == null) CastFailure.CAPTION else CastFailure.MEDIA)
            }
            active.pendingCaption = null
        }
        val attempt = active.resume
        if (attempt != null && !attempt.ready) { attempt.proof = status; return null }
        applyStatus(active, status)
        return null
    }
    private fun applyStatus(active: Load, status: Status) {
        if (status.receipt != active.id) return
        active.resume = null
        if (!active.confirmed) pendingHandback = null
        active.confirmed = true
        active.localStart = null
        active.supportsPause = status.supportsPause
        active.supportsSeek = status.supportsSeek
        active.videoReported = status.output == CastVideoOutput.VIDEO
        active.playing = status.playing
        active.paused = status.paused
        active.buffering = status.buffering
        if (status.playing || status.paused) active.deadline = null
        val target = active.seekTarget
        if (!status.buffering && status.playing != status.paused &&
            status.positionMs in 0L..MAX_POSITION_MS && status.durationMs in 1L..MAX_POSITION_MS &&
            (active.isLive || status.positionMs <= status.durationMs) && validProgress(status.positionMs, status.durationMs) &&
            (target == null || kotlin.math.abs(status.positionMs - target) <= SEEK_TOLERANCE_MS)) {
            active.point = CastConfirmedProgress(active.owner, status.positionMs, status.durationMs, status.playing)
            active.seekTarget = null
            active.seekDeadline = null
        }
        // Always forward the last CONFIRMED point. A pause/exit between periodic ticks must save it;
        // neither an approximate clock nor an unconfirmed seek target can promote watched state.
        timeline(CastTimelineUpdate(active.point, remoteActive = true, resumePositionMs = null))
    }
    fun relativeTarget(deltaMs: Long): Long? {
        val active = load ?: return null
        val point = active.point ?: return null
        if (!canSeek) return null
        return boundedSeekBy(active.seekTarget ?: point.positionMs, deltaMs, point.durationMs)
    }
    fun seek(target: Long, now: Long): Long? {
        val active = load ?: return null
        if (!canSeek || target !in 0L..MAX_POSITION_MS) return null
        val duration = active.point?.durationMs ?: 0L
        val accepted = if (duration > 0L) target.coerceAtMost(duration) else target
        active.seekTarget = accepted
        active.seekDeadline = now + RECONNECT_TIMEOUT_MS
        return accepted
    }
    fun tick(admitted: Boolean, now: Long): Stop? {
        expireStops(now)
        if (leaving) return null
        if (!admitted) {
            grant = null; ticket = null
            return retire(stopReceiver = true)
        }
        ticket?.takeIf { now >= it.deadline }?.let { reject(it, CastFailure.TIMEOUT) }
        if (grant?.let { now >= it.deadline } == true) {
            grant = null
            report(CastFailure.TIMEOUT)
        }
        val active = load ?: return null
        if (active.localStart?.unchanged?.invoke() == false) return retire(stopReceiver = true)
        if (active.pendingCaption?.let { it.currentKey() == null } == true) {
            return failLoad(active.binding, active.id, CastFailure.CAPTION)
        }
        if (active.resume?.let { now >= it.deadline } == true) {
            report(CastFailure.DISCONNECTED)
            return retire(stopReceiver = false)
        }
        if (active.deadline?.let { now >= it } == true || active.seekDeadline?.let { now >= it } == true) {
            report(CastFailure.TIMEOUT)
            return retire(stopReceiver = true)
        }
        return null
    }
    fun retire(stopReceiver: Boolean): Stop? {
        ticket = null
        val active = load ?: return null
        val stop = if (stopReceiver) Stop(active.binding, active.id, active.content) else null
        val deadline = active.deadline
        if (stop != null && !active.confirmed && deadline != null) {
            if (lateStops.size == MAX_LATE_STOPS) lateStops.removeAt(0)
            lateStops += LateStop(stop, deadline + LOAD_TIMEOUT_MS)
        }
        active.point?.let { point ->
            retiredPoint = point
            pendingHandback = point.playing?.let { CastHandback(point.owner, point.positionMs, it, active.localIntentAtLoad) }
        }
        load = null
        if (active.confirmed) timeline(CastTimelineUpdate(active.point, remoteActive = false, resumePositionMs = active.point?.positionMs))
        return stop
    }
    /** The real host exit hook validates the original owner before choosing continuation or revocation. */
    fun prepareExit(requestOwner: String, admitted: Boolean): Stop? {
        if (owner != requestOwner) return null
        if (admitted) {
            val stop = if (isOwned) null else retire(stopReceiver = true)
            leavePlayer(requestOwner)
            return stop
        }
        // A 100 ms owner cleanup may beat the 1 s Cast clock. It must revoke synchronously and must
        // never enter the continuation exemption that ignores later denied-admission ticks.
        grant = null; ticket = null
        return retire(stopReceiver = true)
    }
    /** Runs synchronously before the player invalidates its own exit/writeback gate. */
    fun leavePlayer(requestOwner: String) {
        if (owner != requestOwner) return
        leaving = true
        grant = null; ticket = null
        retire(stopReceiver = false)
    }
    fun detach() { leaving = true; grant = null; ticket = null; retire(false); binding = null; lateStops.clear() }
    fun confirmed(requestOwner: String): CastConfirmedProgress? =
        (load?.point ?: retiredPoint)?.takeIf { it.owner == requestOwner }
    fun takeResume(requestOwner: String): CastHandback? =
        pendingHandback?.takeIf { it.owner == requestOwner }?.also { pendingHandback = null }

    companion object {
        private const val MAX_LATE_STOPS = 4
        const val LOAD_TIMEOUT_MS = 60_000L
        const val RECONNECT_TIMEOUT_MS = 15_000L
        const val MAX_POSITION_MS = 7L * 24L * 60L * 60L * 1000L
        const val SEEK_TOLERANCE_MS = 2_000L
    }
}
