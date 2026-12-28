package com.vortx.android.cast

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import com.google.android.gms.cast.CastDevice
import com.google.android.gms.cast.MediaSeekOptions
import com.google.android.gms.cast.MediaStatus
import com.google.android.gms.cast.framework.CastContext
import com.google.android.gms.cast.framework.CastSession
import com.google.android.gms.cast.framework.CastState
import com.google.android.gms.cast.framework.CastStateListener
import com.google.android.gms.cast.framework.SessionManagerListener
import com.google.android.gms.cast.framework.media.RemoteMediaClient
import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.player.canReportPlayerProgress
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

internal fun CastDevice.canSendVideo() = CastEligibility.canSendVideo(
    audioOut = hasCapability(CastDevice.CAPABILITY_AUDIO_OUT),
    videoOut = hasCapability(CastDevice.CAPABILITY_VIDEO_OUT),
)

/** Main-thread SDK adapter. Session ordering and all media/history proof live in the tested coordinator. */
class CastManager(appContext: Context) {
    private val castContext: CastContext? =
        @Suppress("DEPRECATION")
        runCatching { CastContext.getSharedInstance(appContext) }.getOrNull()
    val isEnabled: Boolean get() = castContext != null
    private val _state = MutableStateFlow(CastPlaybackState())
    val state: StateFlow<CastPlaybackState> = _state.asStateFlow()
    private var timelineListener: (CastTimelineUpdate) -> Unit = {}
    private val coordinator = CastSessionCoordinator(validProgress = { pos, dur ->
        nowPlaying?.let { canReportPlayerProgress(it, pos, dur) } == true
    }) { timelineListener(it) }
    private val receiver = CastReceiverControls()
    private var selectionOwner: String? = null
    private var nowPlaying: Playable? = null
    private val preparationScope = CoroutineScope(Dispatchers.Main.immediate)
    private var preparation: Pair<CastSessionCoordinator.LoadTicket, Job>? = null
    // The accepted endpoint can differ from the local history identity after a permitted redirect.
    private var receiverURL: String? = null
    private var positionProvider: () -> Long = { 0L }
    private var localIntentProvider: () -> Any? = { null }
    private var localSeekProvider: () -> CastSeekStamp? = { null }
    private var autoplayProvider: () -> Boolean = { false }
    private var selectionIsCurrent: () -> Boolean = { false }
    private var transferReady: () -> Boolean = { false }
    private var observedVideo: () -> Boolean = { false }
    private var observed: CastSessionCoordinator.Binding? = null
    private var callback: RemoteMediaClient.Callback? = null
    private var attached = false
    private var preservingExit = false
    private var statusRequestInFlight = false
    private var lastStatusRequestMs = Long.MIN_VALUE
    private val handler = Handler(Looper.getMainLooper())
    private val context = appContext.applicationContext

    init {
        coordinator.onFailure = ::explain
    }

    private fun explain(owner: String, failure: CastFailure) {
        if (!attached || preservingExit || selectionOwner != owner || !selectionIsCurrent()) return
        val message = when (failure) {
            CastFailure.CONNECTION -> R.string.cast_connection_failed
            CastFailure.PERMISSION -> R.string.cast_permission_denied
            CastFailure.LOCAL_SEEK -> R.string.cast_wait_for_seek
            CastFailure.PAUSED_START -> R.string.cast_paused_start_failed
            CastFailure.MEDIA -> R.string.cast_media_failed
            CastFailure.AUDIO_ONLY -> R.string.cast_audio_only_receiver
            CastFailure.TIMEOUT -> R.string.cast_receiver_timeout
            CastFailure.SOURCE_TIMEOUT -> R.string.cast_source_timeout
            CastFailure.DISCONNECTED -> R.string.cast_session_lost
            CastFailure.CAPTION -> R.string.cast_caption_changed
        }
        Toast.makeText(context, message, Toast.LENGTH_LONG).show()
    }

    private val clock = object : Runnable {
        override fun run() {
            if (!attached) return
            handle(coordinator.tick(selectionIsCurrent(), now()))
            syncCallback()
            publish()
            requestStatus()
            handler.postDelayed(this, 1_000L)
        }
    }
    private val sessions = object : SessionManagerListener<CastSession> {
        override fun onSessionStarting(session: CastSession) {
            val route = session.castDevice?.deviceId ?: return
            coordinator.starting(session, route, now())
        }
        override fun onSessionStarted(session: CastSession, sessionId: String) {
            val client = session.remoteMediaClient ?: return
            if (session !== castContext?.sessionManager?.currentCastSession) return
            val route = session.castDevice?.deviceId ?: return
            val ticket = coordinator.started(session, client, route, now(), castContext?.sessionManager?.currentCastSession)
            syncCallback()
            if (ticket != null) load(ticket)
            publish()
        }
        override fun onSessionResuming(session: CastSession, sessionId: String) {
            val client = session.remoteMediaClient
            val route = session.castDevice?.deviceId
            if (route == null) {
                // A missing SDK device grants no replacement identity. Bound suspension can still
                // begin for this exact already-owned session without adopting a different route.
                coordinator.binding?.takeIf { it.session === session }?.let {
                    coordinator.suspended(it.session, it.client, now())
                }
                syncCallback(); publish()
                return
            }
            if (client == null) {
                // CAF may clear the SDK client before the lifecycle callback. The retained owned
                // binding still starts the original suspension bound; it grants no replacement proof.
                coordinator.binding?.takeIf { it.route == route }?.let {
                    coordinator.suspended(it.session, it.client, now())
                }
                syncCallback(); publish()
                return
            }
            coordinator.resuming(session, client, route, now())
            syncCallback(); publish(); requestStatus()
        }
        override fun onSessionResumed(session: CastSession, wasSuspended: Boolean) {
            val client = session.remoteMediaClient ?: return
            if (session !== castContext?.sessionManager?.currentCastSession) return
            val route = session.castDevice?.deviceId ?: return
            val ticket = coordinator.resumed(session, client, route, now(), castContext?.sessionManager?.currentCastSession)
            syncCallback()
            if (ticket != null) load(ticket)
            publish(); requestStatus()
        }
        override fun onSessionSuspended(session: CastSession, reason: Int) {
            val client = session.remoteMediaClient ?: coordinator.binding?.takeIf { it.session === session }?.client ?: return
            coordinator.suspended(session, client, now())
            syncCallback(); publish()
        }
        override fun onSessionStartFailed(session: CastSession, error: Int) = ended(session, failed = true)
        override fun onSessionResumeFailed(session: CastSession, error: Int) = ended(session, failed = true)
        override fun onSessionEnding(session: CastSession) = Unit
        override fun onSessionEnded(session: CastSession, error: Int) = ended(session, failed = error != 0)
    }
    private val availability = CastStateListener { applyAvailability(it) }
    private fun now() = SystemClock.elapsedRealtime()
    private fun ended(session: CastSession, failed: Boolean) {
        coordinator.ended(session, failed)
        syncCallback(); publish()
        castContext?.let { applyAvailability(it.castState) }
    }
    fun attach() {
        val context = castContext ?: return
        if (attached) return
        attached = true
        context.sessionManager.addSessionManagerListener(sessions, CastSession::class.java)
        context.addCastStateListener(availability)
        applyAvailability(context.castState)
        context.sessionManager.currentCastSession?.let { session ->
            val route = session.castDevice?.deviceId ?: return@let
            session.remoteMediaClient?.let { coordinator.observe(session, it, route) }
        }
        syncCallback()
        handler.post(clock)
    }
    fun detach() {
        attached = false
        handler.removeCallbacks(clock)
        castContext?.sessionManager?.removeSessionManagerListener(sessions, CastSession::class.java)
        castContext?.removeCastStateListener(availability)
        coordinator.detach()
        removeCallback()
        publish()
    }
    internal fun setNowPlaying(owner: String, playable: Playable?, positionProvider: () -> Long,
        autoplayProvider: () -> Boolean, localIntentProvider: () -> Any, localSeekProvider: () -> CastSeekStamp?,
        isCurrent: () -> Boolean, transferReady: () -> Boolean, observedVideo: () -> Boolean,
        timeline: (CastConfirmedProgress?, Boolean, Long?) -> Unit) {
        val next = owner.takeIf { playable != null }
        handle(coordinator.select(next))
        if (selectionOwner != next) preservingExit = false
        selectionOwner = next
        nowPlaying = playable
        this.positionProvider = positionProvider
        this.autoplayProvider = autoplayProvider
        this.localIntentProvider = localIntentProvider
        this.localSeekProvider = localSeekProvider
        selectionIsCurrent = isCurrent
        this.transferReady = transferReady
        this.observedVideo = observedVideo
        timelineListener = { timeline(it.point, it.remoteActive, it.resumePositionMs) }
        syncCallback(); publish()
    }
    /** The device comes from the selected route's extras, not from ambient connectivity. */
    internal fun requestCast(owner: String, device: CastDevice?, alreadySelected: Boolean,
        caption: CastCaptionApproval?, selectRoute: () -> Unit) {
        val playable = nowPlaying ?: return
        if (selectionOwner != owner || !attached || preservingExit || !selectionIsCurrent() ||
            !CastEligibility.isCastable(playable)) return
        fun refuse(reason: CastFailure) {
            coordinator.refuseChoice(owner, reason)
            publish() // Cancels preparation of the superseded ticket, preserving confirmed media.
        }
        val deviceId = device?.deviceId
        if (device == null || deviceId.isNullOrBlank()) return refuse(CastFailure.CONNECTION)
        if (!device.canSendVideo()) return refuse(CastFailure.AUDIO_ONLY)
        if (caption != null && CastEligibility.permittedCaption(playable, caption.currentKey()) == null) {
            return refuse(CastFailure.CAPTION)
        }
        val session = castContext?.sessionManager?.currentCastSession
        if (alreadySelected && session?.castDevice?.deviceId == deviceId && ownsCurrentMedia()) return
        if (!coordinator.chooseRoute(owner, deviceId, now(), caption)) return
        if (alreadySelected) {
            val client = session?.remoteMediaClient
            if (session == null || client == null || session.castDevice?.deviceId != deviceId) {
                coordinator.routeFailed(owner, deviceId)
            } else {
                coordinator.starting(session, deviceId, now())
                val ticket = coordinator.started(session, client, deviceId, now(), session)
                syncCallback()
                if (ticket != null) load(ticket)
            }
        } else {
            runCatching(selectRoute).onFailure { coordinator.routeFailed(owner, deviceId, it) }
        }
        publish()
    }
    /** Runs before the host exit flag: authorized Back preserves; an already-revoked owner stops exactly. */
    fun leavePlayer(owner: String) {
        if (selectionOwner != owner) return
        val admitted = selectionIsCurrent()
        preservingExit = admitted
        handle(coordinator.prepareExit(owner, admitted))
        if (admitted) removeCallback() else syncCallback()
        publish()
    }
    internal fun takeHandback(owner: String): CastHandback? = coordinator.takeResume(owner)
    fun confirmedProgress(owner: String): CastConfirmedProgress? = coordinator.confirmed(owner)
    // A receiver may revoke a command after the last published UI snapshot.
    private fun playbackClient(): RemoteMediaClient? {
        if (!coordinator.canTogglePlayback || !ownsCurrentMedia()) return null
        return client()?.takeIf { it.mediaStatus?.isMediaCommandSupported(MediaStatus.COMMAND_PAUSE) == true }
    }
    fun play() { playbackClient()?.play() }
    fun pause() { playbackClient()?.pause() }
    fun togglePause() {
        playbackClient()?.let { if (coordinator.isPaused) it.play() else it.pause() }
    }
    fun seekTo(positionMs: Long) {
        if (!ownsCurrentMedia()) return
        val remote = client() ?: return
        if (remote.mediaStatus?.isMediaCommandSupported(MediaStatus.COMMAND_SEEK) != true) return
        val target = coordinator.seek(positionMs, now()) ?: return
        remote.seek(MediaSeekOptions.Builder().setPosition(target).build())
        publish(); requestStatus()
    }
    fun seekBy(deltaMs: Long) {
        coordinator.relativeTarget(deltaMs)?.let(::seekTo)
    }
    fun stopCasting() {
        val owned = ownsCurrentMedia()
        handle(coordinator.retire(stopReceiver = !owned))
        publish()
        if (owned) castContext?.sessionManager?.endCurrentSession(true)
    }
    private fun client(): RemoteMediaClient? = coordinator.binding?.client as? RemoteMediaClient
    private fun ownsCurrentMedia(): Boolean {
        val binding = coordinator.binding ?: return false
        val session = binding.session as? CastSession ?: return false
        val status = client()?.mediaStatus ?: return false
        val info = status.mediaInfo ?: return false
        return !preservingExit && selectionIsCurrent() && coordinator.canControl &&
            session === castContext?.sessionManager?.currentCastSession && session.remoteMediaClient === binding.client &&
            session.castDevice?.deviceId == binding.route &&
            info.customData?.opt(CastMediaRequest.LOAD_ID_KEY) == coordinator.loadId &&
            receiverOwnsContent(receiverURL, info.contentId, info.contentUrl, status.isPlayingAd)
    }
    private fun receiverFrame(status: MediaStatus? = client()?.mediaStatus): ReceiverFrame? {
        val binding = coordinator.binding ?: return null
        val session = binding.session as? CastSession ?: return null
        val owner = coordinator.currentOwner ?: return null
        val load = coordinator.loadId ?: return null
        val playable = nowPlaying ?: return null
        if (!attached || observed !== binding || status == null || selectionOwner != owner ||
            !ownsCurrentMedia() || !session.isConnected || !playable.providerIsCurrent() ||
            !CastEligibility.isCastable(playable)) return null
        val sessionId = session.sessionId ?: return null
        val endpoint = receiverURL ?: return null
        return runCatching { status.receiverFrame(binding, owner, load, sessionId, endpoint) }.getOrNull()
    }

    /** Send only the chosen receiver's complete ID set. No LOAD, local track edit or new link. */
    internal fun changeReceiverTrack(owner: String, choice: CastReceiverChoice) {
        if (owner != selectionOwner) return
        val target = client() ?: return
        val change = receiver.begin(choice, receiverFrame(), now()) ?: return publish()
        runCatching {
            target.setActiveMediaTracks(change.desired.toLongArray()).setResultCallback { result ->
                receiver.result(change, result.status.isSuccess, receiverFrame(), now())
                publish()
            }
        }.onFailure { receiver.result(change, false, receiverFrame(), now()) }
        publish()
    }

    private fun load(ticket: CastSessionCoordinator.LoadTicket) {
        val playable = nowPlaying ?: return
        val client = ticket.binding.client as? RemoteMediaClient ?: return
        fun admitted(): Boolean {
            val session = castContext?.sessionManager?.currentCastSession ?: return false
            val device = session.castDevice ?: return false
            return now() < ticket.deadline &&
                attached && !preservingExit && ticket.owner == selectionOwner && nowPlaying === playable &&
                session === ticket.binding.session && session.isConnected &&
                session.remoteMediaClient === client && device.deviceId == ticket.binding.route &&
                selectionIsCurrent() && coordinator.checkOutput(ticket, device.canSendVideo()) &&
                transferReady() && playable.providerIsCurrent() && CastEligibility.isCastable(playable)
        }
        preparation?.second?.cancel()
        val job = preparationScope.launch(start = CoroutineStart.LAZY) {
            val id = UUID.randomUUID().toString()
            try {
                val destination = CastMediaProbe.resolve(playable, ::admitted,
                    observedVideo = admitted() && observedVideo(),
                    onTimeout = { coordinator.reject(ticket, CastFailure.SOURCE_TIMEOUT) })
                val captionKey = ticket.caption?.currentKey()
                if (!admitted() || destination == null) {
                    coordinator.reject(ticket, if (now() >= ticket.deadline) CastFailure.TIMEOUT else CastFailure.MEDIA)
                    return@launch
                }
                if (ticket.caption != null && CastEligibility.permittedCaption(playable, captionKey) == null) {
                    coordinator.reject(ticket, CastFailure.CAPTION)
                    return@launch
                }
                // Capture position and intent together after all asynchronous preparation.
                val localIntent = localIntentProvider()
                val localSeek = localSeekProvider()
                if (localSeek == null) {
                    coordinator.reject(ticket, CastFailure.LOCAL_SEEK)
                    return@launch
                }
                // Compare command identity and explicit seeks, never a normally advancing playhead.
                val sameEngine = transferReady
                val localStart = CastLocalStart(autoplayProvider()) {
                    sameEngine() && localIntentProvider() === localIntent && localSeekProvider() == localSeek
                }
                val start = positionProvider().coerceIn(0L, CastSessionCoordinator.MAX_POSITION_MS)
                val request = CastMediaRequest.build(playable, start, id, captionKey, localStart.autoplay, destination)
                if (ticket.caption?.currentKey() != captionKey) {
                    coordinator.reject(ticket, CastFailure.CAPTION)
                    return@launch
                }
                if (!admitted() || !coordinator.begin(ticket, id, now(), destination.url,
                        if (playable.isLive) null else localIntent, isLive = playable.isLive, localStart = localStart)) {
                    coordinator.reject(ticket, CastFailure.CONNECTION)
                    return@launch
                }
                receiverURL = destination.url
                client.load(request).setResultCallback { result ->
                    if (!result.status.isSuccess) {
                        handle(coordinator.failLoad(ticket.binding, id))
                        publish()
                    }
                }
                requestStatus()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                coordinator.reject(ticket, CastFailure.MEDIA)
                handle(coordinator.failLoad(ticket.binding, id))
            } finally {
                if (preparation?.first === ticket) preparation = null
                publish()
            }
        }
        preparation = ticket to job
        job.start()
    }
    private fun handle(stop: CastSessionCoordinator.Stop?) {
        if (stop == null) return
        val session = stop.binding.session as? CastSession ?: return
        val client = stop.binding.client as? RemoteMediaClient ?: return
        val status = client.mediaStatus ?: return
        val info = status.mediaInfo ?: return
        if (session === castContext?.sessionManager?.currentCastSession && session.remoteMediaClient === client &&
            session.castDevice?.deviceId == stop.binding.route &&
            stop.claim(coordinator.binding, info.customData?.opt(CastMediaRequest.LOAD_ID_KEY) as? String,
                info.contentId, info.contentUrl, status.isPlayingAd)) {
            client.stop()
        }
    }
    private fun syncCallback() {
        if (preservingExit) { removeCallback(); return }
        val current = coordinator.binding
        if (current?.epoch == observed?.epoch && current?.client === observed?.client && current?.session === observed?.session) return
        removeCallback()
        val binding = current ?: return
        val client = binding.client as? RemoteMediaClient ?: return
        observed = binding
        val listener = object : RemoteMediaClient.Callback() {
            override fun onStatusUpdated() {
                if (preservingExit || observed !== binding) return
                // CAF may replace its current session/client before lifecycle callbacks catch up.
                // An old SDK callback must not publish progress for that retired connection.
                val session = binding.session as? CastSession ?: return
                if (session !== castContext?.sessionManager?.currentCastSession || session.remoteMediaClient !== client ||
                    session.castDevice?.deviceId != binding.route) return
                val receivedAt = now()
                handle(coordinator.tick(selectionIsCurrent(), receivedAt))
                val status = client.mediaStatus
                if (status == null || status.isPlayingAd) {
                    receiver.clear()
                    publish()
                    return
                }
                val info = status.mediaInfo
                val receipt = info?.customData?.opt(CastMediaRequest.LOAD_ID_KEY) as? String
                // A late echo for a retired load must still reach its one-shot STOP handler.
                if (receipt != null && receipt == coordinator.loadId &&
                    !receiverOwnsContent(receiverURL, info?.contentId, info?.contentUrl, status.isPlayingAd)) {
                    coordinator.retire(stopReceiver = false)
                    receiver.clear()
                    publish()
                    return
                }
                handle(coordinator.freshStatus(binding, CastSessionCoordinator.Status(
                    receipt = receipt,
                    positionMs = status.streamPosition,
                    supportsPause = status.isMediaCommandSupported(MediaStatus.COMMAND_PAUSE),
                    supportsSeek = status.isMediaCommandSupported(MediaStatus.COMMAND_SEEK),
                    durationMs = status.mediaInfo?.streamDuration ?: 0L,
                    playing = status.playerState == MediaStatus.PLAYER_STATE_PLAYING,
                    paused = status.playerState == MediaStatus.PLAYER_STATE_PAUSED,
                    buffering = status.playerState == MediaStatus.PLAYER_STATE_BUFFERING,
                    failed = status.playerState == MediaStatus.PLAYER_STATE_IDLE &&
                        status.idleReason == MediaStatus.IDLE_REASON_ERROR,
                    output = CastVideoOutput.read(session.castDevice?.canSendVideo() == true, info?.contentType,
                        status.videoInfo?.width ?: 0, status.videoInfo?.height ?: 0),
                    activeCaptionKey = if (coordinator.awaitingCaption) status.activeCaptionKey() else null,
                ), receivedAt))
                receiver.status(receiverFrame(status), receivedAt)
                publish()
            }
            override fun onMetadataUpdated() {
                if (preservingExit || observed !== binding) return
                receiver.revalidate(receiverFrame(), now())
                publish()
            }
        }
        callback = listener
        client.registerCallback(listener)
        // Registering/binding and request completion never call freshStatus. Only a received status does.
    }
    private fun removeCallback() {
        val client = observed?.client as? RemoteMediaClient
        callback?.let { client?.unregisterCallback(it) }
        receiver.clear()
        callback = null; observed = null
        statusRequestInFlight = false
        lastStatusRequestMs = Long.MIN_VALUE
    }
    private fun requestStatus() {
        if (preservingExit || coordinator.loadId == null || statusRequestInFlight) return
        val binding = observed ?: return
        val client = binding.client as? RemoteMediaClient ?: return
        val time = now()
        if (lastStatusRequestMs != Long.MIN_VALUE && time - lastStatusRequestMs < 1_000L) return
        lastStatusRequestMs = time
        statusRequestInFlight = true
        runCatching { client.requestStatus() }.onSuccess { pending ->
            pending.setResultCallback { if (observed === binding) statusRequestInFlight = false }
        }.onFailure { if (observed === binding) statusRequestInFlight = false }
    }
    private fun publish() {
        preparation?.let { (ticket, job) ->
            if (!coordinator.preparing(ticket)) {
                preparation = null
                job.cancel()
            }
        }
        if (coordinator.loadId == null) receiverURL = null
        val point = coordinator.point
        receiver.expire(now())
        val controls = attached && coordinator.canControl && ownsCurrentMedia()
        if (receiver.panel != null && !controls) receiver.clear()
        _state.value = _state.value.copy(owner = coordinator.currentOwner, isConnected = coordinator.isOwned,
            receiver = receiver.panel, videoReported = coordinator.videoReported,
            canTogglePlayback = controls && coordinator.canTogglePlayback, canSeek = controls && coordinator.canSeek,
            deviceName = (coordinator.binding?.session as? CastSession)?.castDevice?.friendlyName,
            isPlaying = coordinator.isPlaying, isPaused = coordinator.isPaused, isBuffering = coordinator.isBuffering,
            positionMs = point?.positionMs ?: 0L, durationMs = point?.durationMs ?: 0L)
    }
    private fun applyAvailability(state: Int) {
        val value = when (state) {
            CastState.NO_DEVICES_AVAILABLE -> CastAvailability.NO_DEVICES
            CastState.NOT_CONNECTED -> CastAvailability.AVAILABLE
            CastState.CONNECTING -> CastAvailability.CONNECTING
            CastState.CONNECTED -> CastAvailability.CONNECTED
            else -> CastAvailability.UNAVAILABLE
        }
        _state.value = _state.value.copy(availability = value)
    }
}

@Composable
fun rememberCastManager(): CastManager {
    val context = LocalContext.current
    val manager = remember(context) { CastManager(context.applicationContext) }
    DisposableEffect(manager) {
        manager.attach()
        onDispose { manager.detach() }
    }
    return manager
}
