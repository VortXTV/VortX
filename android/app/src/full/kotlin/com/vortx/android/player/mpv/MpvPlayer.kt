package com.vortx.android.player.mpv

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.SystemClock
import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.player.withPlaybackError
import com.vortx.android.trailer.TrailerPictureProgress
import com.vortx.android.player.warm.PreparedTransportFallback
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import com.vortx.android.model.Playable
import com.vortx.android.model.ExternalSubtitle
import com.vortx.android.communityjs.CommunityJsUrlPolicy
import com.vortx.android.engine.DeadlinePublicDns
import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.player.AudioOutputMode
import com.vortx.android.player.AudioOutputReading
import com.vortx.android.player.currentSoundRules
import com.vortx.android.player.mpvAudioReading
import com.vortx.android.player.matchesPlaybackInfo
import com.vortx.android.player.hasEpisodeInputClock
import com.vortx.android.player.hasPlaybackReceipt
import com.vortx.android.player.stillEnded
import com.vortx.android.player.BingeHandoffMark
import com.vortx.android.player.BingeHandoffTrace
import com.vortx.android.player.BingePrefetchArmGate
import com.vortx.android.player.BingePrefetchArmRecord
import com.vortx.android.player.BingePrefetchConfig
import com.vortx.android.player.BingePrefetchLabel
import com.vortx.android.player.MpvDemuxerCacheState
import com.vortx.android.player.MpvEofDedupe
import com.vortx.android.player.MpvPrefetchCommandSink
import com.vortx.android.player.MpvPrefetchHandoff
import com.vortx.android.player.MpvPrefetchReplaceOutcome
import com.vortx.android.player.freshPlayerStateForLoad
import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.player.LoadTimingOwner
import com.vortx.android.player.PlayerLoadTimingLedger
import com.vortx.android.player.DiskCacheSetting
import com.vortx.android.player.EngineFallbackReason
import com.vortx.android.player.EngineFailureCoordinator
import com.vortx.android.player.EngineFailureResolution
import com.vortx.android.player.PerformanceMode
import com.vortx.android.player.PlayerChapter
import com.vortx.android.player.PlayerEngine
import com.vortx.android.player.CaptionReadingSource
import com.vortx.android.player.acceptsReadingLanguage
import com.vortx.android.player.NativePicture
import com.vortx.android.player.PictureRenderer
import com.vortx.android.player.PictureValues
import com.vortx.android.player.SceneOutput
import com.vortx.android.player.SceneSound
import com.vortx.android.player.SceneWords
import com.vortx.android.player.DownloadCaptionRenderer
import com.vortx.android.player.StreamSubtitleRenderer
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlaybackMeter
import com.vortx.android.player.PlaybackMeterSource
import com.vortx.android.player.PlaybackSeekReceipt
import com.vortx.android.player.boundedSeekBy
import com.vortx.android.player.followUpSeekMs
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.ReplayCaption
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.MpvStartupSample
import com.vortx.android.player.StartupSampleBudget
import com.vortx.android.player.mpvStartupEvidence
import com.vortx.android.player.settledStartupEvidence
import com.vortx.android.player.withAdmittedStartupRead
import com.vortx.android.player.PlaybackOverride
import com.vortx.android.player.SessionAudioPreset
import com.vortx.android.player.SessionAudioPresetAvailability
import com.vortx.android.player.SessionAudioPresetSession
import com.vortx.android.player.SessionAudioRouteRequest
import com.vortx.android.player.SubtitleStyle
import com.vortx.android.player.PlayerAddonSubtitleSource
import com.vortx.android.player.PlayerSubtitleSelection
import com.vortx.android.player.PlayerExternalSubtitleSelectionResult
import com.vortx.android.player.PlayerSubtitleMountResult
import com.vortx.android.player.PlayerSubtitleTimingEvent
import com.vortx.android.player.SubtitleReferenceRetention
import com.vortx.android.player.SubtitleReferenceSnapshot
import com.vortx.android.player.SubtitleTimingEventGate
import com.vortx.android.player.episodeOpeningLanguage
import com.vortx.android.player.permitsAutomaticAttempt
import com.vortx.android.player.SubtitleTimingVerdict
import com.vortx.android.player.subtitles.SubtitleAlignmentFile
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.player.SubtitleSelectionAuthority
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.VideoScaleMode
import com.vortx.android.player.normalizedExternalSubtitles
import com.vortx.android.player.recoverNativeFailure
import com.vortx.android.player.requestEngineFallback
import com.vortx.android.player.tuning.AdaptiveTuning
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.Proxy
import java.net.URI
import java.net.InetAddress
import java.net.UnknownHostException
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONException

/// The libmpv [PlayerEngine] (PRIMARY player, `full` flavor only). Owns one [MPVLib] for its lifetime,
/// renders into an Android [SurfaceView] (the Android analogue of Apple's Metal `wid` layer), applies
/// [MpvConfig.baseOptions] BEFORE `init`, then `loadfile`s the stream. State the chrome needs
/// (position / duration / paused / tracks) is republished from mpv property observers into [state].
///
/// This is the Android mirror of `app/Sources/Player/MPVMetalViewController.swift`: same option set
/// (via [MpvConfig]), same observed properties (`time-pos` / `duration` / `pause` / `track-list`), same
/// per-file header handling (`http-header-fields`), same external-subtitle mount (`sub-add`).
///
/// Fail-soft: constructed only through [com.vortx.android.player.MpvEngineFactory], which returns
/// null when [MPVLib.create] fails; runtime engine failures publish [EngineFallbackReason], which
/// the caller reads to demote to ExoPlayer. mpv callbacks arrive on a native worker thread, so [state]
/// is updated with a plain volatile write to a [MutableStateFlow] (thread-safe).
class MpvPlayer private constructor(
    private val mpv: MPVLib,
    private val appContext: Context,
    caBundlePath: String,
) : PlayerEngine, DownloadCaptionRenderer, StreamSubtitleRenderer, CaptionReadingSource, SceneOutput, PlaybackMeterSource, PictureRenderer {

    private val soundRules = currentSoundRules(appContext)
    @Volatile private var volumeRejected = false
    private val sessionAudioPreset = SessionAudioPresetSession()
    private val seekReceipt = PlaybackSeekReceipt()
    private var pendingSeekCheck: Job? = null
    private val _state = MutableStateFlow(PlayerState(sessionAudioPreset = sessionAudioPreset.state))
    override val state: StateFlow<PlayerState> = _state.asStateFlow()
    override val subtitleDelayAvailable: Boolean = true
    override val canCheckSubtitleTiming: Boolean = true
    override val audioDelayAvailable: Boolean = true
    override val audioOutputModeAvailable: Boolean = true
    override val secondarySubtitleAvailable: Boolean get() = !downloadedCaptions.active
    override val hardwareDecodingAvailable: Boolean = true
    override val hdrToneMapAvailable: Boolean = true

    /// The live primary / secondary subtitle track ids, read from mpv (`sid` / `secondary-sid`). Both read
    /// -1 when their slot is off (mpv reports the property as `no`, which [MPVLib.getPropertyInt] surfaces
    /// as null). The chrome uses [primarySubtitleId] to key the primary checkmark once a second subtitle
    /// makes mpv flag BOTH tracks `selected`. Mirrors Apple `primarySubtitleID` / `secondarySubtitleID`.
    override val primarySubtitleId: Int get() =
        // A hidden primary is held selected for a free On, but it is Off to the chrome.
        if (mpv.getPropertyString(PROP_SUB_VISIBILITY) == "no") -1 else mpv.getPropertyInt(PROP_SID) ?: -1
    override val secondarySubtitleId: Int get() = mpv.getPropertyInt(PROP_SECONDARY_SID) ?: -1

    /// True once real playback happened for the current file. This controls connecting/buffering and
    /// deferred-resume behavior only. It must never infer terminal reason: a midstream decoder or network
    /// error can happen after playback started and is not EOF.
    @Volatile
    private var playbackStarted: Boolean = false

    /// One reopen of the add-on link when a prepared final URL fails before its first frame (Apple
    /// `PreparedTransportFallback`). Owner = the load generation. [finalTransportStarted] is set by this load's
    /// START_FILE, so the previous file's END_FILE (queued before it on a replacement) can never spend it.
    private val finalTransportFallback = PreparedTransportFallback<Long>()
    @Volatile private var finalTransportStarted = false
    @Volatile private var finalTransportOrigin: Playable? = null

    /// Typed, idempotent terminal state for the current source, guarded by [MpvTerminalGate]'s single
    /// lock together with teardown + UI publication. Since W1-B the seam delivers the REAL
    /// mpv_event_end_file payload, so EOF/ERROR/STOP/QUIT/REDIRECT are native facts; UNKNOWN remains
    /// reachable only for reason codes a future libmpv might add, and fails safe (error, no advance).
    /// The former eof-reached flag heuristic is GONE: it was a global, non-source-scoped property that
    /// could stale-race across source generations; with real reasons there is nothing left to infer. Its one
    /// remaining read is source-scoped: a file kept open by the next episode's prefetch arm sends no END_FILE,
    /// so eof-reached ends exactly that armed load generation once ([synthesizeKeptOpenEof]).
    private val failureCoordinator = EngineFailureCoordinator<EngineTerminalVerdict>()
    // Read/written ONLY by publication callbacks under MpvTerminalGate's own lock. Pending verdicts
    // retain this original source generation; never rename old EOF using a later host load counter.
    private var terminalSourceGeneration = 0L
    private val terminalGate = MpvTerminalGate { hasEnded, hasError, isBuffering, terminal ->
        if (terminal) {
            val mounted = playingIdentity
            if (hasEnded && !hasError && mounted != null && !_state.value.reachedMpvEnd(mounted) &&
                recheckEnd(mounted, _state.value)) return@MpvTerminalGate
            val current = _state.value
            val rejectedEnd = hasEnded && !current.canPublishMpvEnd(mounted)
            val verdict = EngineTerminalVerdict(hasEnded && !rejectedEnd, hasError || rejectedEnd,
                isBuffering, terminalSourceGeneration)
            val finished = hasEnded && !hasError && current.reachedMpvEnd(mounted)
            applyFailureResolution(failureCoordinator.onTerminal(verdict, endOfFile = finished))
        } else {
            // Source reset runs under the terminal gate's lock, preserving one global lock order:
            // terminal gate -> failure coordinator. Old async opportunity completions then become no-ops.
            terminalSourceGeneration = subtitleLoadGeneration.get()
            failureCoordinator.reset()
            _state.update {
                it.copy(hasEnded = hasEnded, hasError = hasError, isBuffering = isBuffering)
            }
        }
    }

    private fun recheckEnd(mounted: Playable, before: PlayerState): Boolean {
        if (mounted.playbackContext?.isSeriesEpisode != true || mounted.isLive || mounted.isTrailer ||
            mounted.privateSession != null || mounted.headers.keys.any { it.trim().equals("Range", ignoreCase = true) } ||
            before.isPaused || !before.hasEpisodeInputClock() || !before.hasPlaybackReceipt() ||
            before.positionMs < 10_000L || terminalSourceGeneration != subtitleLoadGeneration.get()) return false
        val generation = terminalSourceGeneration
        val revision = before.seekRevision.takeUnless { it == before.seekLoad }
        // A declared closing segment with complete input is the page's decision.
        if (!before.durationEstimated && before.durationMs > 0L && metadataLoadIdentity.readToEnd(generation, revision)) return false
        val previous = endCheck
        if (previous != null) {
            if (previous.confirms(before, mounted.expectedDurationMs, durationEvidence.missingTail,
                    durationEvidence.readAllBytes || metadataLoadIdentity.readToEnd(generation, revision, requireFinalPacket = true))) {
                _state.update { if (it.seekLoad == before.seekLoad && it.seekRevision == before.seekRevision)
                    it.copy(durationMs = before.positionMs, durationEstimated = false) else it }
            }
            return false
        }
        // A clean but premature EOF is also how a severed HTTP request can end. Reopen once,
        // on the owning thread, without changing releases or interpreting it as lost audio.
        val check = MpvEndCheck(before.positionMs, if (before.durationEstimated) 0L else before.durationMs)
        failureCoordinator.reset()
        return mainHandler.post {
            if (released.get() || originalPlaybackOwner?.isActive != true ||
                subtitleLoadGeneration.get() != generation || playingIdentity !== mounted) return@post
            val live = _state.value
            if (live.hasError || live.hasEnded || live.engineFallbackReason != null ||
                live.seekLoad != before.seekLoad || live.seekRevision != before.seekRevision) return@post
            DiagnosticsLog.log("binge", "checking interrupted episode at ${before.positionMs / 1000}s")
            load(mounted.copy(startPositionMs = check.resumeMs), check)
        }
    }

    private fun applyFailureResolution(resolution: EngineFailureResolution<EngineTerminalVerdict>) {
        // A naturally waking runtime-policy job can obtain its coordinator resolution after release's
        // CAS but before its cancellation is observed. Teardown owns the terminal state from that CAS,
        // so reject the late publication at this single shared sink.
        if (!shouldPublishMpvFailureResolution(released.get())) return
        when (resolution) {
            EngineFailureResolution.None -> Unit
            is EngineFailureResolution.CommitTerminal -> applySubtitleRetirement(
                subtitleRetirements.onTerminal(resolution.terminal.sourceGeneration, resolution.terminal))
            is EngineFailureResolution.Demote -> {
                _state.update { it.requestEngineFallback(resolution.reason) }
                Log.e(TAG, "libmpv ${resolution.reason}; requesting Media3 fallback")
            }
        }
    }

    @Volatile
    private var hasLoadedSource: Boolean = false

    /// The resume position (ms) to seek to ONCE the pipeline is warm, or 0 for none. A pre-first-frame
    /// absolute seek on a cold libmpv pipeline arms mpv's cache-emptying hold and wedges video output
    /// (a blank frame + a frozen timer), so [load] stashes the resume here instead of seeking inline and
    /// [consumePendingResumeSeek] applies it at the first rendered frame. Volatile: written on [load] and
    /// read/cleared on the mpv event thread. Mirrors Apple `pendingLibmpvResumeSeek`
    /// (app/Sources/PlayerScreen.swift:1845 stash -> :1654 first-frame apply).
    @Volatile
    private var pendingResumeSeekMs: Long = 0L

    private val runtimePolicyScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    /** A whole-handle failure remains valid across source resets, never across engine/owner rebinding. */
    private fun applySubtitleRetirement(resolution: MpvSubtitleRetirementGate.Resolution<EngineTerminalVerdict>) {
        synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner?.isActive != true) return
            when (resolution) {
                MpvSubtitleRetirementGate.Resolution.None -> Unit
                MpvSubtitleRetirementGate.Resolution.HandleUnavailable -> _state.update {
                    it.requestEngineFallback(EngineFallbackReason.SUBTITLE_RETIREMENT_UNCONFIRMED)
                }
                is MpvSubtitleRetirementGate.Resolution.Terminal -> {
                    if (subtitleRetirements.isUsable && subtitleLoadGeneration.get() == resolution.generation) _state.update {
                        it.copy(hasEnded = resolution.verdict.hasEnded, hasError = resolution.verdict.hasError,
                            isBuffering = resolution.verdict.isBuffering)
                    }
                }
            }
        }
    }

    private val subtitleLoadScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val subtitleLoadGeneration = AtomicLong()
    private val subtitleGenerationGate = Any()
    private val subtitleRetirements = MpvSubtitleRetirementGate<EngineTerminalVerdict>()
    private val automaticSubtitleAlignment = MpvAutomaticSubtitleAlignment {
        val ticket = subtitleRetirements.beginRetirement()
        val completion: (com.vortx.android.player.mpv.seam.MpvReferenceClose) -> Unit = { close ->
            if (ticket != null) applySubtitleRetirement(subtitleRetirements.complete(ticket,
                close == com.vortx.android.player.mpv.seam.MpvReferenceClose.TEARDOWN_REQUESTED))
        }
        completion
    }
    // Bounded owned raw fallbacks, never deleted by a different request or a cache-wide sweep.
    // The byte counter covers BOTH the legacy alignment files and canonical add-on SRT files.
    // It is metadata supplied before this gate; no filesystem call occurs while the gate is held.
    private val alignmentFiles = mutableListOf<File>()
    private var alignmentFileBytes = 0L

    // Subtitle timing seam (design 5.5 and 5.7): one mount ledger, one event gate and one kept reference per
    // load. The ledger is replaced under subtitleGenerationGate; every sub-add goes through subtitleMounts.
    @Volatile private var subtitleMounts = MpvSubtitleMounts(newMountLedger())
    private val timingEvents = MutableSharedFlow<PlayerSubtitleTimingEvent>(
        extraBufferCapacity = 32, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val timingGate = SubtitleTimingEventGate { timingEvents.tryEmit(it) }
    private val referenceRetention = SubtitleReferenceRetention()
    private val replay by lazy {
        MpvReplay(mpv::getPropertyString, mpv::setPropertyString, mpv::command, subtitleGenerationGate)
    }
    private val subtitlePort = object : MpvSubtitlePort {
        override fun command(args: Array<String>) { replay.end(); mpv.command(args) }
        override fun setProperty(name: String, value: String) { replay.end(); mpv.setPropertyString(name, value) }
        override fun trackList(): String? = mpv.getPropertyString(PROP_TRACK_LIST)
        override fun sid(): Int? = mpv.getPropertyInt(PROP_SID)
    }

    private fun newMountLedger() = SubtitleMountLedger(MAX_RETAINED_SUBTITLE_FILES, MAX_RETAINED_SUBTITLE_BYTES)

    /** The verdict sink and reference keeper for one automatic attempt of [request]. */
    private fun timingReport(request: PlayerSubtitleSelection): (SubtitleTimingVerdict?) -> Unit =
        { verdict -> if (verdict != null) timingGate.verdict(request, verdict) }

    private fun referenceKeeper(request: PlayerSubtitleSelection): (SubtitleReferenceSnapshot) -> Unit =
        { snapshot -> (request.sourceContext as? Long)?.let { referenceRetention.retain(snapshot, it) } }
    private class PreparedAddonSubtitle(
        val file: File,
        val byteCount: Long,
        val alignmentBytes: ByteArray?,
        val stillCurrent: () -> Boolean,
    )
    // All mutation/retirement and final local-file/native property admission use the EXISTING gate.
    // The receipt helper itself performs no IO/callback and holds no lock across a native call.
    private val subtitleSelections = SubtitleSelectionAuthority()
    @Volatile private var downloadClock: MpvDownloadCaptionClock? = null
    private val downloadedCaptions = MpvDownloadCaptionOverlay()
    private var originalPlaybackOwner: PlaybackOwnerToken? = null

    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    override fun completedEpisodeInput(playable: Playable, end: PlayerState): Boolean = synchronized(subtitleGenerationGate) {
        val mounted = playingIdentity ?: return@synchronized false
        !released.get() && originalPlaybackOwner?.isActive == true && playable.mountIdentity != null &&
            playable.mountIdentity === mounted.mountIdentity && mounted.url == playable.url && end.stillEnded(_state.value) &&
            metadataLoadIdentity.readToEnd(subtitleLoadGeneration.get(), end.seekRevision.takeUnless { it == end.seekLoad })
    }

    @Volatile private var endCheck: MpvEndCheck? = null
    private var durationEvidence = MpvDurationEvidence()
    private var lastFileCheckMs = 0L

    // Only the file-size and final packet of this seek can replace the estimate.
    // No position or seek receipt is synthesized when the decoder never lands.
    private fun measurePendingSeek(current: PlayerState) {
        val mounted = playingIdentity ?: return
        if (!current.durationEstimated || !current.seekPending || current.seekTargetMs == null ||
            current.isPaused || current.hasError || current.hasEnded || current.engineFallbackReason != null ||
            mounted.isLive || mounted.isTrailer || mounted.privateSession != null ||
            mounted.headers.keys.any { it.trim().equals("Range", ignoreCase = true) } ||
            released.get() || originalPlaybackOwner?.isActive != true) return
        val duration = try {
            metadataLoadIdentity.pendingSeekDuration(subtitleLoadGeneration.get(), current.seekRevision,
                ::currentPlayingEntryID, mpv::getPropertyString)
        } catch (_: RuntimeException) { null } ?: return
        durationEvidence.confirmMeasuredDuration(duration)
        _state.update {
            if (it.seekLoad == current.seekLoad && it.seekRevision == current.seekRevision && it.seekPending)
                it.copy(durationMs = duration, durationEstimated = false, seekTargetMs = it.seekTargetMs?.coerceAtMost(duration))
            else it
        }
    }

    // Called only on the active native clock. No additional requests, streams or observers.
    private fun observeEpisodeInput() {
        val current = _state.value
        if (durationEvidence.awaitingBytes && current.seekRevision == endCheck?.seekRevision && !current.seekPending)
            durationEvidence.readTo(mpv.getPropertyString("stream-pos")?.toLongOrNull())
        val provisional = durationEvidence.provisionalMs
        if (current.durationEstimated && current.seekPending) {
            measurePendingSeek(current)
            return
        }
        val nearEnd = if (provisional > 0L) provisional - current.positionMs in -1_000L..30_000L
            else current.durationMs >= 600_000L && current.durationMs - current.positionMs in 0L..30_000L
        if (!nearEnd || current.isPaused || !current.hasEpisodeInputClock() || !current.hasPlaybackReceipt() ||
            released.get() || originalPlaybackOwner?.isActive != true) return
        val mounted = playingIdentity ?: return
        if ((provisional == 0L && mounted.playbackContext?.isSeriesEpisode != true) || mounted.isLive || mounted.isTrailer ||
            mounted.headers.keys.any { it.trim().equals("Range", ignoreCase = true) }) return
        val now = SystemClock.elapsedRealtime()
        // Even at 4x, sample the last two seconds more than once.
        val interval = if (provisional > 0L && provisional - current.positionMs <= 3_000L) 100L else 500L
        if (now - lastFileCheckMs < interval) return
        lastFileCheckMs = now
        try {
            val generation = subtitleLoadGeneration.get()
            metadataLoadIdentity.observeFileEnd(generation, ::currentPlayingEntryID, mpv::getPropertyString)
            if (provisional > 0L) {
                val revision = current.seekRevision.takeUnless { it == current.seekLoad }
                val complete = metadataLoadIdentity.readToEnd(generation, revision, requireFinalPacket = true)
                durationEvidence.confirmEnd(current.positionMs, complete)?.let { duration ->
                    _state.update { it.copy(durationMs = maxOf(duration, endCheck?.statedMs ?: 0L), durationEstimated = false) }
                }
            }
        } catch (_: RuntimeException) {
            // An unavailable counter cannot interrupt playback or supply a file-end witness.
        }
    }

    override fun opensFinalTransport(playable: Playable): Boolean = prefetchTarget(playable) != playable.url

    // The next episode's prefetch handoff (BingePrefetchHandoff.kt). Owned by [prefetchLock], which never takes
    // another of this player's locks while held. A load generation is the handoff's owner of one file.
    private val prefetchLock = Any()
    private val prefetchHandoff = MpvPrefetchHandoff<Long>(BingePrefetchConfig.CAP_BYTES)
    private val eofDedupe = MpvEofDedupe<Long>()
    private val keptOpenPosition = MpvKeptOpenPositionPolicy()
    private var prefetchRecord: BingePrefetchArmRecord? = null
    private var prefetchVerdict: Pair<Long, MpvPrefetchReplaceOutcome>? = null
    private var prefetchCacheSampledAt = 0L
    private var prefetchRefusalLogged: Long? = null
    private var requestedDemuxerMaxBytes: Long? = null
    /** This core was built with `cache-on-disk` armed (set once in init): the byte cap cannot bound a prefetch. */
    private val diskCacheArmed: Boolean
    /** The playable whose per-file request identity is set now; the prefetch opens with exactly that identity. */
    @Volatile private var playingIdentity: Playable? = null
    private var lastLoadedUrl: String? = null

    private val prefetchCommands = object : MpvPrefetchCommandSink {
        override fun setPrefetchOption(name: String, value: String): Boolean = runCatching {
            mpv.setPropertyString(name, value)
            mpv.getPropertyString(name) == value
        }.getOrDefault(false)

        override fun appendPrefetchEntry(url: String): Long? = runCatching {
            val before = mpv.getPropertyInt("playlist-count") ?: return null
            // argv form, so a signed URL's commas and colons stay one argument.
            mpv.command(arrayOf("loadfile", url, "append"))
            val index = before
            if (mpv.getPropertyInt("playlist-count") != before + 1) return null
            if (mpv.getPropertyString("playlist/$index/filename") != url) return null
            mpv.getPropertyString("playlist/$index/id")?.toLongOrNull()
        }.getOrNull()

        override fun removePrefetchEntry(id: Long): Boolean = runCatching {
            val count = mpv.getPropertyInt("playlist-count") ?: return false
            val index = (0 until count).firstOrNull { mpv.getPropertyString("playlist/$it/id")?.toLongOrNull() == id }
                ?: return false
            mpv.command(arrayOf("playlist-remove", index.toString()))
            true
        }.getOrDefault(false)
    }

    override val supportsNextEpisodePrefetch: Boolean = true

    override fun armNextEpisodePrefetch(next: Playable): Boolean {
        val playing = playingIdentity
        if (!BingePrefetchArmGate.engineAdmits(released.get(), playbackStarted, playing?.url, next.url)) return false
        if (playing == null) return false
        val owner = subtitleLoadGeneration.get()
        val target = loadTarget(next)
        val line = synchronized(prefetchLock) {
            if (!prefetchHandoff.canArm(owner)) return false
            val described = "host=${com.vortx.android.player.PlayerLoadDiagnostics.hostOf(target) ?: "-"} " +
                "url=${DiagnosticRedaction.token("url", target)}"
            when (val outcome = prefetchHandoff.arm(owner, target, prefetchRequestIdentityMatches(playing, next),
                diskCacheArmed = diskCacheArmed, sink = prefetchCommands)) {
                is MpvPrefetchHandoff.ArmOutcome.Armed -> {
                    prefetchRecord = BingePrefetchArmRecord(next.watchPartyVideoId, next.url, target,
                        resolvedAtMs = if (target != next.url) next.transportResolvedAtMs else null)
                    prefetchCacheSampledAt = 0L
                    "prefetch armed token=$owner entry=${outcome.entryId} final=${target != next.url} $described"
                }
                is MpvPrefetchHandoff.ArmOutcome.Refused -> {
                    if (outcome.reason == "armed" || outcome.reason == "once" || prefetchRefusalLogged == owner) return false
                    prefetchRefusalLogged = owner
                    "prefetch refused token=$owner reason=${outcome.reason} $described"
                }
            }
        }
        DiagnosticsLog.log("binge", line)
        return line.startsWith("prefetch armed")
    }

    override fun disarmNextEpisodePrefetch(reason: String) {
        val bounded = synchronized(prefetchLock) {
            if (!prefetchHandoff.disarm(null, prefetchCommands)) return
            prefetchHandoff.prefetchedUrl != null
        }
        DiagnosticsLog.log("binge", "prefetch disarmed reason=$reason bounded=${if (bounded) "Y" else "N"}")
    }

    override fun adoptsNextEpisodePrefetch(next: Playable): Boolean {
        val playing = playingIdentity ?: return false
        if (released.get() || !prefetchRequestIdentityMatches(playing, next)) return false
        return synchronized(prefetchLock) {
            val record = prefetchRecord ?: return@synchronized false
            val reusable = prefetchHandoff.armed?.url ?: prefetchHandoff.prefetchedUrl
            record.adopts(next.watchPartyVideoId, next.url, reusable, transportNowMs())
        }
    }

    /**
     * What [load] opens: the frozen armed URL while mpv can still adopt its open and it is fresh, for the armed
     * episode and link, else [loadTarget].
     */
    private fun prefetchTarget(playable: Playable): String {
        return synchronized(prefetchLock) {
            val reusable = prefetchHandoff.armed?.url ?: prefetchHandoff.prefetchedUrl
            prefetchRecord?.target(playable.watchPartyVideoId, playable.url, reusable, transportNowMs()) {
                loadTarget(playable)
            }
        } ?: loadTarget(playable)
    }

    /** The prepared transport clock ([com.vortx.android.player.warm.PreparedTransportPolicy], DetailViewModel). */
    private fun transportNowMs(): Long = System.nanoTime() / 1_000_000L

    /** At most once a second while armed: once the demuxer read the playing file to its end, mpv starts the
     *  prefetch, and the global cap drops to the prefetch cap so the two demuxers stay bounded. */
    private fun observePrefetchCache() {
        val owner = subtitleLoadGeneration.get()
        val now = SystemClock.elapsedRealtime()
        val lowered = synchronized(prefetchLock) {
            if (!prefetchHandoff.keepsOpen(owner) || prefetchHandoff.capLowered ||
                now - prefetchCacheSampledAt < PREFETCH_CACHE_SAMPLE_MS) return
            prefetchCacheSampledAt = now
            val atEof = MpvDemuxerCacheState.atEof(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))
            prefetchHandoff.observeCache(owner, atEof) == MpvPrefetchHandoff.CapChange.LOWER
        }
        if (!lowered) return
        reapplyDemuxerMaxBytes()
        DiagnosticsLog.log("binge", "prefetch started token=$owner cap=${BingePrefetchConfig.CAP_BYTES}")
    }

    /** A seek while the cap is held: the handoff decides whether it left the cached range. If it did, the playing
     *  demuxer reads again while the started prefetch keeps reading, so the two share the cap. The next cache
     *  sample at its end lowers it again while armed. */
    private fun seekLeavesPrefetchCache(targetSeconds: Double) {
        val shared = synchronized(prefetchLock) {
            if (!prefetchHandoff.capLowered) return
            prefetchHandoff.observeSeek(targetSeconds,
                MpvDemuxerCacheState.seekableStart(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))) != null
        }
        if (!shared) return
        reapplyDemuxerMaxBytes()
        DiagnosticsLog.log("binge", "prefetch cap shared for a seek out of cache")
    }

    // Check ownership and publish in the same transaction as load/release. A replacement clears
    // the clock before issuing loadfile, while callbacks from the previous file may still be queued.
    private inline fun withPlaybackClock(event: () -> Unit): Boolean = synchronized(subtitleGenerationGate) {
        if (!metadataLoadIdentity.acceptsClock(subtitleLoadGeneration.get()) { currentPlayingEntryID() }) return false
        event()
        true
    }

    // Called under withPlaybackClock. A queued flag can predate a cache refill, or a new wait.
    // A restart has no flag of its own and has already handled its seek receipt.
    private fun applyCacheSignal(reported: Boolean? = null) {
        val state = _state.value
        if (released.get() || originalPlaybackOwner?.isActive != true ||
            state.hasError || state.hasEnded || state.engineFallbackReason != null) return
        val waiting = mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) ?: reported ?: false
        videoStartupProbe.cachePaused(waiting)
        if (waiting) resetMotionSamples()
        else if (reported != null && state.seekPending) settleSeek()
        // An idle false at startup cannot retire the initial connecting indicator.
        if (waiting || playbackStarted) _state.update {
            // A surface or audio failure can supersede the native read while it is in flight.
            if (it.hasError || it.hasEnded || it.engineFallbackReason != null) it
            else it.copy(isBuffering = waiting)
        }
    }

    private fun issueSeek(milliseconds: Long, relative: Boolean) {
        videoStartupProbe.retire()
        withPlaybackClock {
            synchronized(prefetchLock) {
                val state = _state.value
                // Read the saved cursor and the last accepted command together under the load gate.
                val absolute = state.mpvAbsoluteSeekMs(milliseconds, relative, pendingResumeSeekMs)
                val nativeRelative = absolute == null
                val target = if (nativeRelative) {
                    mpv.getPropertyDouble(PROP_TIME_POS)?.takeIf { it.isFinite() && it >= 0.0 }
                        ?.let { boundedSeekBy((it * 1000).toLong(), milliseconds, state.durationMs) }
                } else absolute
                val tail = durationEvidence.tailSeekMs(state, target) {
                    MpvDemuxerCacheState.atEof(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))
                }
                if (mpv.seek(tail ?: absolute ?: milliseconds, nativeRelative && tail == null)) {
                    pendingResumeSeekMs = 0L // An accepted control can precede the first playback restart.
                    resetMotionSamples()
                    keptOpenPosition.commandAccepted()
                    val revision = seekReceipt.begin()
                    _state.update { it.copy(seekRevision = revision, seekPending = true,
                        seekTargetMs = target, seekLandingMs = null) }
                    pendingSeekCheck?.cancel()
                    pendingSeekCheck = runtimePolicyScope.launch {
                        delay(4_000L)
                        withPlaybackClock {
                            if (released.get() || originalPlaybackOwner?.isActive != true ||
                                _state.value.seekRevision != revision || mpv.getPropertyBoolean("seeking") != false)
                                return@withPlaybackClock
                            val current = _state.value
                            if (seekReceipt.expireMpvSeek(current, revision) !== current) {
                                synchronized(prefetchLock) { keptOpenPosition.reset() }
                                _state.update { seekReceipt.expireMpvSeek(it, revision) }
                            }
                        }
                    }
                }
            }
        }
    }

    // Called under withPlaybackClock. The event payload can predate the seek or cache refill.
    private fun settleSeek(): Boolean {
        if (!seekReceipt.needsMpvClock(_state.value) || !transportSettled() ||
            mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) != false) return false
        val clock = mpv.getPropertyDouble(PROP_TIME_POS) ?: return false
        if (!deliversKeptOpenPosition(clock)) return false
        val position = (clock * 1000).toLong()
        metadataLoadIdentity.settledSeek(subtitleLoadGeneration.get(), _state.value.seekRevision)
        _state.update { it.copy(positionMs = position, seekPending = false, seekTargetMs = null, seekLandingMs = position) }
        return true
    }

    private fun transportSettled(): Boolean =
        mpv.getPropertyBoolean("seeking") == false && mpv.getPropertyBoolean(PROP_EOF_REACHED) == false

    private fun deliversKeptOpenPosition(seconds: Double): Boolean = synchronized(prefetchLock) {
        if (!keptOpenPosition.validPosition(seconds)) return false
        if (prefetchHandoff.armed == null) return true
        if (!prefetchHandoff.keepsOpen(subtitleLoadGeneration.get())) return false
        keptOpenPosition.delivers(seconds, mpv.getPropertyDouble(PROP_DURATION), transportSettled(),
            knownDurationMs = _state.value.durationMs)
    }

    /** The armed file is kept open at its end, so mpv sends no END_FILE eof for it: a set eof-reached is its one end. */
    private fun synthesizeKeptOpenEof(eofReached: Boolean) {
        val owner = subtitleLoadGeneration.get()
        val claimed = synchronized(prefetchLock) {
            eofDedupe.keptOpenEnd(eofReached, keptOpenOwner = prefetchHandoff.armed?.owner, owner = owner)
        }
        if (!claimed || released.get()) return
        DiagnosticsLog.log("binge", "prefetch kept-open end token=$owner")
        terminalGate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF))
    }

    /** mpv started the appended entry itself (an error end, which keep-open does not hold): remove it, so nothing
     *  plays that the app did not load. The app's own error handling continues for the old file. */
    private fun removeUnexpectedPrefetchAdvance(entryID: Long): Boolean {
        val removed = synchronized(prefetchLock) {
            val id = prefetchHandoff.unexpectedAdvance(entryID) ?: return false
            prefetchCommands.removePrefetchEntry(id)
            prefetchCommands.setPrefetchOption("keep-open", "no")
            prefetchCommands.setPrefetchOption("prefetch-playlist", "no")
            prefetchRecord = null
            id
        }
        DiagnosticsLog.log("binge", "prefetch entry started by mpv; removed entry=$removed")
        return true
    }

    /** FILE_LOADED of the advanced file: whether its open was the prefetch, on the handoff line and the log. */
    private fun notePrefetchVerdict(owner: LoadTimingOwner) {
        val outcome = synchronized(prefetchLock) {
            val verdict = prefetchVerdict?.takeIf { it.first == owner.generation } ?: return
            prefetchVerdict = null
            verdict.second
        }
        val label = BingePrefetchLabel.label(outcome, owner.elapsedMs)
        BingeHandoffTrace.recorder.notePrefetch(label, owner.url, owner.mount)
        DiagnosticsLog.log("binge", "prefetch verdict token=${owner.generation} prefetch=${label.wire} open=${owner.elapsedMs}ms")
    }

    private fun reapplyDemuxerMaxBytes() {
        synchronized(prefetchLock) { requestedDemuxerMaxBytes }?.let(::applyReadAheadCap)
    }

    override fun bindPlaybackOwner(original: PlaybackOwnerToken): Boolean =
        synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner != null) return@synchronized false
            originalPlaybackOwner = original
            mpv.bindOriginalOwner(original.nativeLiveness) && original.isActive
        }
    // Clock and metadata admission share the load transaction under subtitleGenerationGate.
    private val metadataLoadIdentity = MpvMetadataLoadIdentity()
    private val bufferingRecovery = MpvBufferingRecovery()

    private fun resetMotionSamples() {
        startupSample = null
        bufferingRecovery.reset()
    }

    private var startupSampleBudget = StartupSampleBudget()
    @Volatile private var videoInBackground = false
    // The delayed observation must not wait on subtitleGenerationGate: synchronous native calls hold it.
    private val videoStartupProbe = MpvVideoStartupProbe(runtimePolicyScope, current = { generation ->
        val media = playingIdentity
        if (released.get() || originalPlaybackOwner?.isActive != true || subtitleLoadGeneration.get() != generation ||
            videoInBackground || playbackStarted || media?.isVideoStartupProbeSource() != true) null else _state.value
    }, report = { line -> DiagnosticsLog.probe("player") { line } })
    private var startupSample: Pair<MpvMetadataLoadIdentity.Read, MpvStartupSample>? = null
    // Same engine/session across loadfile; publication is null until this exact loaded entry is checked.
    private var audioPresetReconciledRead: MpvMetadataLoadIdentity.Read? = null
    private val pendingAudioOutputMode = SessionAudioRouteRequest<AudioOutputMode>()
    private val released = AtomicBoolean(false)
    private val audioHealthLock = Any()
    private var audioHealthJob: Job? = null
    @Volatile private var audioRecoveryAttempted = false
    @Volatile private var audioFileLoadedGeneration = 0L
    // `FILE_LOADED` can arrive before mpv has published the file's track-list. Keep the observation
    // separate from PlayerState's currently visible tracks so an early empty snapshot cannot silently
    // declare a real audio-bearing stream healthy. Access is serialized with audio-health scheduling.
    private var audioTrackListObservedGeneration = 0L
    private var audioTrackListHasAudio = false
    private var pausedClampJob: Job? = null
    private var memoryRecoveryJob: Job? = null
    private var normalReadAheadBytes: Long? = null
    private var activeReadAheadBytes: Long? = null
    private var pausedCacheClamped = false
    private var memoryShedConsumed = false
    private var memoryShedActive = false
    private var memoryShedPositionMs = 0L

    /** Release timing of each load: loadfile issued, START_FILE and FILE_LOADED open stats. */
    private val loadTimingLedger = PlayerLoadTimingLedger()

    // Capture the issuing mount before native reads or track refresh can cross a load or retirement.
    private fun currentLoadTimingLocked(): LoadTimingOwner? {
        val generation = subtitleLoadGeneration.get()
        // Use no recovery read here. Diagnostics must never restore a clock after queue overflow.
        if (released.get() || !metadataLoadIdentity.acceptsClock(generation)) return null
        return loadTimingLedger.currentOwner(generation)
    }

    // FILE_LOADED and the command result can arrive in either order. Require both, once per generation.
    private fun probeLoadedVideoLocked() {
        val generation = subtitleLoadGeneration.get()
        if (metadataLoadIdentity.ownsLoadedEvent(generation) && DiagnosticsLog.probeEnabled) {
            videoStartupProbe.loaded(generation)
        }
    }

    private val observer = object : MPVLib.EventObserver {
        override fun eventProperty(name: String) {
            // Format-less "changed" signal. track-list has no scalar value, so re-read it here.
            if (name == PROP_TRACK_LIST) refreshTracks()
        }

        override fun eventProperty(name: String, value: Long) {
            // No Long-format properties observed today; kept for contract completeness.
        }

        override fun eventProperty(name: String, value: Double) {
            when (name) {
                PROP_TIME_POS -> {
                    val accepted = withPlaybackClock {
                        if (!deliversKeptOpenPosition(value)) return
                        val settled = settleSeek()
                        if (value > 0.0) {
                            playbackStarted = true
                            // RESUME WATCHDOG: an admitted position can substitute for a missed restart.
                            consumePendingResumeSeek()
                        }
                        if (!settled) {
                            val state = _state.value
                            val recovered = state.isBuffering && bufferingRecovery.moving(state, SystemClock.elapsedRealtime()) {
                                if (!released.get() && originalPlaybackOwner?.isActive == true &&
                                    mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) == false &&
                                    mpv.getPropertyBoolean(PROP_PAUSE) == false && transportSettled())
                                    mpv.getPropertyDouble(PROP_TIME_POS)
                                else null
                            }
                            _state.update { it.copy(positionMs = (value * 1000).toLong(),
                                isBuffering = it.isBuffering && !recovered) }
                        }
                        observeEpisodeInput()
                    }
                    if (!accepted) return
                    sampleStartupPresentation() // Read fresh native facts; never trust this unowned event value.
                    observePrefetchCache()
                }
                PROP_DURATION -> withPlaybackClock {
                    if (value.isFinite()) {
                        val sample = (value * 1000).toLong()
                        durationEvidence.observe(sample, _state.value.positionMs)
                        _state.update {
                            durationEvidence.publishDuration(it, sample, playingIdentity?.expectedDurationMs ?: 0L,
                                endCheck?.statedMs ?: 0L)
                        }
                        if (durationEvidence.provisionalMs > 0L) observeEpisodeInput()
                    }
                }
                // `demuxer-cache-time` is the ABSOLUTE timestamp (seconds) of the end of the forward cache,
                // i.e. how far ahead of the playhead the demuxer has loaded. Feeds the scrubber's buffered
                // band, the mpv analogue of ExoPlayer's `bufferedPosition`. A negative sentinel (no cache
                // info) leaves the last value untouched so the band never flickers to 0 mid-play.
                PROP_DEMUXER_CACHE_TIME ->
                    if (value >= 0.0) {
                        _state.update { it.copy(bufferedPositionMs = (value * 1000).toLong().coerceAtLeast(0L)) }
                        if (_state.value.durationEstimated && _state.value.seekPending)
                            withPlaybackClock { measurePendingSeek(_state.value) }
                    }
            }
        }

        override fun eventProperty(name: String, value: Boolean) {
            when (name) {
                PROP_PAUSE -> {
                    if (value) videoStartupProbe.retire()
                    if (value) synchronized(subtitleGenerationGate) { resetMotionSamples() }
                    _state.update { it.copy(isPaused = value) }
                    pausedStateChanged(value)
                }
                PROP_PAUSED_FOR_CACHE -> withPlaybackClock { applyCacheSignal(value) }
                PROP_SUB_VISIBILITY -> refreshTracks(rearmHealth = false)
                PROP_EOF_REACHED -> {
                    if (value) withPlaybackClock { measurePendingSeek(_state.value) }
                    synthesizeKeptOpenEof(eofReached = value)
                }
            }
        }

        override fun eventProperty(name: String, value: String) {
            if (name == "video-params/gamma" || name == "video-out-params/gamma") {
                refreshTracks(rearmHealth = false)
            }
        }

        override fun eventTerminal(event: MpvTerminalEvent) {
            videoStartupProbe.retire()
            synchronized(subtitleGenerationGate) {
                val redirect = event.redirect
                if (event.reason == MpvTerminalReason.REDIRECT && redirect != null) {
                    metadataLoadIdentity.redirected(redirect.parentID, redirect.firstID, redirect.count)
                } else {
                    if (event.reason == MpvTerminalReason.EOF) measurePendingSeek(_state.value)
                    metadataLoadIdentity.ended(eof = event.reason == MpvTerminalReason.EOF)
                }
                resetMotionSamples()
                sessionAudioPreset.loading()
                audioPresetReconciledRead = null
                _state.update { it.copy(metadata = com.vortx.android.player.PlaybackMetadata(),
                    sessionAudioPreset = sessionAudioPreset.state) }
            }
            // The gate drops the callback entirely when teardown won the race, when a duplicate
            // arrives after the first terminal, or inside the replacement-suppression window; it
            // publishes under its lock only for a state-changing verdict.
            val origin = finalTransportOrigin
            if (finalTransportFallback.takeFallback(subtitleLoadGeneration.get(), playbackStarted,
                    errorEnd = event.reason == MpvTerminalReason.ERROR, opensFinal = origin != null,
                    fileStarted = finalTransportStarted) && origin != null) {
                // The prepared final URL did not open: reopen the add-on link once, before any error is shown.
                DiagnosticsLog.log("binge", "final transport open failed; reopening the add-on link")
                val failedGeneration = subtitleLoadGeneration.get()
                mainHandler.post {
                    if (!released.get() && subtitleLoadGeneration.get() == failedGeneration && finalTransportOrigin === origin) {
                        load(origin.copy(transportUrl = null))
                    }
                }
                return
            }
            // The kept-open file's end was already synthesized from eof-reached: its later real END_FILE eof
            // (after a disarm turned keep-open off) is the same end and counts once.
            if (synchronized(prefetchLock) { eofDedupe.swallowsTerminal(event.reason == MpvTerminalReason.EOF, subtitleLoadGeneration.get()) }) return
            val applied = terminalGate.onTerminal(event)
            if (applied?.nativeError != null) {
                Log.e(TAG, "mpv terminal ${applied.reason}; native error=${applied.nativeError}")
            }
        }

        override fun eventStartFile(entryID: Long) {
            videoStartupProbe.retire()
            val unexpectedPrefetch = removeUnexpectedPrefetchAdvance(entryID)
            val start = synchronized(subtitleGenerationGate) {
                metadataLoadIdentity.started(if (unexpectedPrefetch) -1L else entryID)
                resetMotionSamples()
                sessionAudioPreset.loading()
                audioPresetReconciledRead = null
                _state.update { it.copy(metadata = com.vortx.android.player.PlaybackMetadata(),
                    sessionAudioPreset = sessionAudioPreset.state) }
                if (unexpectedPrefetch || released.get()) null else loadTimingLedger.startFile(entryID, subtitleLoadGeneration.get())
            }
            start?.let { (line, owner) ->
                if (owner != null) BingeHandoffTrace.recorder.mark(BingeHandoffMark.START_FILE, owner.url, owner.mount)
                DiagnosticsLog.log("player", line)
            }
        }

        override fun event(id: Int) {
            videoStartupProbe.event(id)
            when (id) {
                MPVLib.Event.START_FILE -> {
                    terminalGate.onSourceStarted()
                    finalTransportStarted = true
                }
                MPVLib.Event.SEEK -> withPlaybackClock {
                    pendingSeekCheck?.cancel()
                    val current = _state.value
                    metadataLoadIdentity.seek(current.seekRevision.takeIf { current.seekPending })
                    measurePendingSeek(current)
                    resetMotionSamples()
                    seekReceipt.moving(_state.value)
                    synchronized(prefetchLock) { keptOpenPosition.observeSeek() }
                }
                MPVLib.Event.PLAYBACK_RESTART -> {
                    val accepted = withPlaybackClock {
                        synchronized(prefetchLock) {
                            if (keptOpenPosition.awaitingRestart) keptOpenPosition.observeRestart(transportSettled())
                        }
                        seekReceipt.mpvRestart(_state.value)
                        settleSeek()
                        // The pipeline is warm enough for the deferred resume seek.
                        playbackStarted = true
                        consumePendingResumeSeek()
                        applyCacheSignal()
                    }
                    if (!accepted) return
                    // PLAYBACK_RESTART is reinitialization, not first pixels. It only requests a fresh sample.
                    sampleStartupPresentation()
                    scheduleAudioOutputHealthCheck()
                }
                MPVLib.Event.FILE_LOADED -> {
                    val owner = synchronized(subtitleGenerationGate) {
                        metadataLoadIdentity.loaded()
                        val generation = subtitleLoadGeneration.get()
                        metadataLoadIdentity.capture(generation, currentPlayingEntryID())?.let { read ->
                            val size = if (endCheck != null) mpv.getPropertyString("file-size")?.toLongOrNull() else null
                            val sample = mpv.getPropertyDouble(PROP_DURATION)?.takeIf { it.isFinite() && it > 0.0 }
                            val provisional = readAheadDuration(sample, mpv.getPropertyDouble(PROP_DEMUXER_CACHE_TIME),
                                mpv::getPropertyString)
                            if (metadataLoadIdentity.accepts(read, generation, currentPlayingEntryID())) {
                                if (provisional != null) durationEvidence = provisional
                                durationEvidence.opened(size)
                                if (provisional != null) {
                                    _state.update { durationEvidence.publishDuration(it, 0L,
                                        playingIdentity?.expectedDurationMs ?: 0L, endCheck?.statedMs ?: 0L) }
                                } else if (sample != null) durationEvidence.loadedDuration((sample * 1000).toLong())
                            }
                        }
                        probeLoadedVideoLocked()
                        reconcileSessionAudioPresetLocked()
                        currentLoadTimingLocked()
                    }
                    synchronized(audioHealthLock) {
                        audioFileLoadedGeneration = subtitleLoadGeneration.get()
                        audioTrackListObservedGeneration = 0L
                        audioTrackListHasAudio = false
                    }
                    refreshTracks()
                    scheduleAudioOutputHealthCheck(replaceExisting = true)
                    // The demuxer mpv chose, the time from loadfile and the byte-level seeks the open needed.
                    if (owner != null) {
                        val line = owner.openStats(mpv.getPropertyString(PROP_FILE_FORMAT), mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))
                        BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADED, owner.url, owner.mount)
                        DiagnosticsLog.log("player", line)
                        notePrefetchVerdict(owner)
                    }
                }
                MPVLib.Event.VIDEO_RECONFIG -> refreshTracks()
                MPVLib.Event.AUDIO_RECONFIG -> {
                    val owner = synchronized(subtitleGenerationGate) { currentLoadTimingLocked() }
                    refreshTracks(rearmHealth = false)
                    scheduleAudioOutputHealthCheck()
                    // The handoff's audio point: a reconfigure that leaves an audio output open.
                    if (owner != null && mpv.getPropertyString(PROP_CURRENT_AO) != null) {
                        BingeHandoffTrace.recorder.mark(BingeHandoffMark.AUDIO, owner.url, owner.mount)
                    }
                }
                MPVLib.Event.QUEUE_OVERFLOW -> synchronized(subtitleGenerationGate) {
                    synchronized(prefetchLock) { keptOpenPosition.reset() }
                    metadataLoadIdentity.queueOverflow()
                    resetMotionSamples()
                    sessionAudioPreset.loading()
                    audioPresetReconciledRead = null
                    _state.update { it.copy(metadata = com.vortx.android.player.PlaybackMetadata(),
                        sessionAudioPreset = sessionAudioPreset.state) }
                }
            }
        }
    }

    init {
        // Apply the shared option set BEFORE init (mpv options are pre-init, exactly like the Swift side
        // sets them before mpv_initialize). Then initialize + observe + register the observer.
        for ((name, value) in MpvConfig.baseOptions) {
            mpv.setOptionString(name, value)
        }
        // Persisted player-settings applied pre-init (mirrors Apple applying SubtitleStyle/AudioOutputMode
        // options and the disk-cache toggle during setupMpv). All default to a no-op / today's behavior:
        // SubtitleStyle -> Modern defaults, AudioOutputMode -> Auto, DiskCacheSetting -> OFF (empty list).
        val diskCache = MpvConfig.diskCacheOptions(appContext)
        for ((name, value) in diskCache) {
            mpv.setOptionString(name, value)
        }
        diskCacheArmed = BingePrefetchConfig.diskCacheArmed(diskCache)
        for ((name, value) in SubtitleStyle.current(appContext).mpvOptions()) {
            mpv.setOptionString(name, value)
        }
        // Route-aware: the live output route decides the channel layout / bitstream so a multichannel
        // (5.1/Atmos) stream is never forced onto a stereo-only sink as silence (the Apple silence guard).
        for ((name, value) in AudioOutputMode.current(appContext).mpvOptions(appContext, soundRules.decode)) {
            mpv.setOptionString(name, value)
        }
        // HDR -> SDR tone-map policy (Apple `stremiox.hdrToneMapMode`): pin the output transfer/primaries to
        // SDR when forcing, else leave them on auto for HDR passthrough. Applied pre-init here and live via
        // [applyHdrToneMap]. mpv-only; the ExoPlayer engine leaves HDR/DV to the panel.
        for ((name, value) in MpvConfig.hdrOutputOptions(
            com.vortx.android.player.extras.HdrToneMapSetting.forceSDR(appContext),
        )) {
            mpv.setOptionString(name, value)
        }
        val upscaling = TrackPreferencesStore(
            appContext,
            PerformanceMode.isConstrainedDevice(appContext),
        ).videoUpscaling
        // Anime4K needs its bundled GLSL chain extracted to disk before its options mean anything: its
        // `mpvOptions` set bilinear scalers precisely BECAUSE the neural shaders do the upscaling. If the
        // chain cannot be armed (assets missing / IO failure), skip this preset entirely and fall back to the
        // plain baseline rather than applying bilinear-with-no-shaders, which would look WORSE than Standard.
        val shaderChain = Anime4KShaders.glslShadersOption(appContext, upscaling.glslShaderFileNames)
        if (upscaling.glslShaderFileNames.isEmpty() || shaderChain != null) {
            for ((name, value) in upscaling.mpvOptions) {
                mpv.setOptionString(name, value)
            }
            shaderChain?.let { mpv.setOptionString("glsl-shaders", it) }
        }
        // A capped player starts at silence. If the option or readback fails, create() destroys this
        // handle and the caller builds the platform player before any media can be opened.
        if (soundRules.ceiling < 100) check(mpv.setOptionString(PROP_VOLUME, "0") >= 0)
        // Apply the trust policy last and fail closed if this packaged libmpv rejects any part of it.
        // create() catches the exception, destroys this libmpv instance, and returns null so the router
        // can use the platform player rather than continue with unknown certificate behavior.
        for ((name, value) in MpvConfig.requiredSecurityOptions(caBundlePath)) {
            requireMpvSecurityOption(name, mpv.setOptionString(name, value))
        }
        mpv.init()
        if (soundRules.ceiling < 100) check(soundRules.confirmsVolume(0.0, mpv.getPropertyDouble(PROP_VOLUME)))

        mpv.observeProperty(PROP_TIME_POS, MPVLib.Format.DOUBLE)
        mpv.observeProperty(PROP_DURATION, MPVLib.Format.DOUBLE)
        mpv.observeProperty(PROP_PAUSE, MPVLib.Format.FLAG)
        mpv.observeProperty(PROP_PAUSED_FOR_CACHE, MPVLib.Format.FLAG)
        mpv.observeProperty(PROP_DEMUXER_CACHE_TIME, MPVLib.Format.DOUBLE)
        mpv.observeProperty(PROP_TRACK_LIST, MPVLib.Format.NONE)
        // Subtitle Off/On is a visibility switch, which track-list does not report: republish the selection.
        mpv.observeProperty(PROP_SUB_VISIBILITY, MPVLib.Format.FLAG)
        // Read only for a file kept open by the next episode's prefetch arm; every other end is END_FILE's.
        mpv.observeProperty(PROP_EOF_REACHED, MPVLib.Format.FLAG)
        mpv.observeProperty("video-params/gamma", MPVLib.Format.STRING)
        mpv.observeProperty("video-out-params/gamma", MPVLib.Format.STRING)
        mpv.addObserver(observer)
    }

    override fun load(playable: Playable) = load(playable, null)

    private fun load(playable: Playable, check: MpvEndCheck?) {
        if (volumeRejected || released.get() || originalPlaybackOwner?.isActive != true) return
        var retireAlignment: (() -> Unit)? = null
        val (loadGeneration, initialSubtitleSelection) = synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner?.isActive != true) return
            picture.apply(PictureValues())
            sceneSound.release()
            downloadedCaptions.sceneMask.value = null
            replay.end()
            retireAlignment = automaticSubtitleAlignment.takeRetirement()
            val generation = subtitleLoadGeneration.incrementAndGet()
            videoStartupProbe.retire()
            downloadClock = null
            downloadedCaptions.clear()
            if (!subtitleRetirements.beginSource(generation)) return
            val original = subtitleSelections.beginSource(generation) ?: return
            synchronized(prefetchLock) { keptOpenPosition.reset() }
            metadataLoadIdentity.begin(generation)
            durationEvidence = MpvDurationEvidence()
            endCheck = check
            lastFileCheckMs = 0L
            videoStartupProbe.cachePaused(false)
            // Stash before callbacks can race the command return. Only this entry's first real
            // position or restart will apply it, after the cold pipeline is ready to seek.
            pendingResumeSeekMs = playable.startPositionMs.coerceAtLeast(0L)
            subtitleMounts = MpvSubtitleMounts(newMountLedger())
            timingGate.reset()
            referenceRetention.load(generation)
            startupSampleBudget = StartupSampleBudget()
            resetMotionSamples()
            sessionAudioPreset.loading()
            audioPresetReconciledRead = null
            // A new file on a live player (the next episode on a carried engine) starts from a fresh state, as a
            // new engine would: no position, duration, tracks or end left from the previous file.
            val newFile = lastLoadedUrl != null && lastLoadedUrl != playable.url
            lastLoadedUrl = playable.url
            pendingSeekCheck?.cancel()
            val revision = seekReceipt.reset()
            _state.update {
                (if (newFile) freshPlayerStateForLoad().copy(isPaused = it.isPaused) else it).copy(
                    positionMs = 0L, durationMs = 0L, durationEstimated = false, seekLoad = revision, seekRevision = revision,
                    seekPending = false, seekTargetMs = null, seekLandingMs = null,
                    metadata = com.vortx.android.player.PlaybackMetadata(),
                    sessionAudioPreset = sessionAudioPreset.state, startupEvidence = PlaybackStartupEvidence.AWAITING)
            }
            generation to original
        }
        retireAlignment?.invoke()
        // Reset terminal classification and invalidate the previous source's opportunity tokens before
        // cancelling its jobs. Their finally blocks may run immediately; completion must be a no-op for
        // this new source generation.
        if (hasLoadedSource) {
            terminalGate.beginReplacementLoad()
        } else {
            terminalGate.beginFirstLoad()
        }
        // A replacement never retains work started for its predecessor. The final command is also gated
        // below, covering a job that completed its copy at exactly the same time as this cancellation.
        subtitleLoadScope.coroutineContext.cancelChildren()
        synchronized(audioHealthLock) {
            audioHealthJob?.cancel()
            audioHealthJob = null
            audioRecoveryAttempted = false
            audioFileLoadedGeneration = 0L
            audioTrackListObservedGeneration = 0L
            audioTrackListHasAudio = false
        }
        // For a replacement the gate above armed its suppression window: mpv queues the OLD source's
        // END_FILE before the NEW source's START_FILE on this client's event queue, so exactly that span
        // is where a stale old-source terminal must be dropped. START_FILE closes the window.
        hasLoadedSource = true
        playbackStarted = false
        finalTransportStarted = false

        // Every file starts from the known network-identity baseline. This player instance is reused across
        // `loadfile replace`, so conditional SET-only writes would leak a prior source's Referer / custom UA
        // into a later source that omitted them. Apply the reset first, then this file's values, all as runtime
        // properties because mpv is already initialized.
        for ((name, value) in streamHttpPropertyWrites(playable)) {
            mpv.setPropertyString(name, value)
        }
        playingIdentity = playable
        synchronized(subtitleGenerationGate) {
            if (released.get() || subtitleLoadGeneration.get() != loadGeneration) return
        }

        // Device-scaled forward cache cap, applied per file as a property (the Apple loadFile split).
        //   - Disk cache ON: hand mpv the large, free-disk-clamped budget so the on-disk cache actually
        //     fills (the cache-on-disk/cache-dir options are already armed pre-init). Recomputed per file
        //     so it always reflects CURRENT free space (DiskCacheSetting's UNLIMITED safety).
        //   - Disk cache OFF: a LOCAL (torrent/loopback) stream buffers in the streaming server's own
        //     cache, so keep mpv's read-ahead tight; a remote debrid/CDN link keeps the larger buffer for
        //     network resilience; a constrained device stays tight even for remote (PerformanceMode hook).
        val reduced = PerformanceMode.isReduced(appContext)
        val diskCache = DiskCacheSetting.diskCacheEnabled(appContext)
        // Local == torrent/loopback/trailer/reduced: all keep the tight flat read-ahead (a trailer is a
        // short clip; a torrent/loopback buffers in the streaming server's own cache; a reduced device
        // stays clear of jetsam). Mirrors Apple loadFile's local vs remote split.
        val localStream = playable.isTorrent || playable.viaStreamingServer || playable.isTrailer || reduced
        // The capable remote debrid/CDN path is the ONE that takes the adaptive buffer.
        val remoteAdaptive = !diskCache && !localStream
        val plan = if (remoteAdaptive) {
            AdaptiveTuning.currentPlan(appContext, AdaptiveTuning.measuredLink(appContext, playable))
        } else null
        val readAhead = when {
            diskCache -> DiskCacheSetting.resolvedMaxBytes(appContext, reduced)
            plan == null -> READ_AHEAD_LOCAL_BYTES
            // Remote debrid/CDN on a capable device: size the forward read-ahead to the device RAM tier
            // scaled by the buffer-intent + measured-link plan, clamped by free disk and floored at the
            // conservative flat cap. Behind the buffer-tuning flag; OFF keeps the flat cap.
            else -> AdaptiveTuning.mpvRemoteReadAheadBytes(appContext, plan)
        }
        resetRuntimeCachePolicy(readAhead)
        applyReadAheadCap(readAhead)

        // On the capable remote path, also match the forward read-ahead SECONDS and cache window to the
        // adaptive plan (the mpv half of feeding the plan into demuxer-readahead-secs / cache-secs). The
        // local / disk-cache paths keep the base-option values from [MpvConfig].
        if (plan != null) {
            mpv.setPropertyString(OPT_DEMUXER_READAHEAD_SECS, plan.mpvReadaheadSecs.toString())
            mpv.setPropertyString(OPT_CACHE_SECS, plan.mpvCacheSecs.toString())
        }

        // Record this stream so the adaptive tuner can measure its host in the background for the NEXT play
        // (opt-in + unmetered gated inside noteStream). Fail-soft.
        if (!playable.communityJsTransport && playable.playbackLease !is NextVideoPlayback) {
            AdaptiveTuning.noteStream(appContext, playable.url, playable.headers)
        }

        // Associate adaptive trailer audio BEFORE loading its video. An immediate audio-add after loadfile
        // races file initialization and may attach to the outgoing file (or no file). Always clear first,
        // including ordinary streams, so a previous trailer's audio cannot leak into the next title.
        // argv append preserves a signed URL's colons/commas without path-list re-parsing, matching Apple.
        mpv.command(arrayOf("change-list", "audio-files", "clr", ""))
        playable.audioUrl?.let { audio ->
            mpv.command(arrayOf("change-list", "audio-files", "append", audio))
        }

        // loadfile as an argv array so a URL containing mpv's list/escape chars is one argument.
        var opened: String? = null
        val initialDelay = delayOnLoad?.invoke()
        val issuedLine = synchronized(subtitleGenerationGate) {
            if (released.get() || subtitleLoadGeneration.get() != loadGeneration) return
            // `sub-visibility` is deliberately NOT written here. Off keeps the track selected and hides it, and mpv
            // keeps `sid` and `sub-visibility` across `loadfile`, exactly as an Off `sid=no` used to survive. A reload
            // of the same source (the add-on link's one reopen, a carried engine before its decision lands) does not
            // run the subtitle decision again, so a reset here would draw the hidden track. A new file therefore
            // starts visible only when no Off is held; every path that brings a subtitle writes visibility itself:
            // the load decision, a viewer's pick, and an added file's `sub-add select` (Apple b62a940d1).
            // Stamped before the command: START_FILE and FILE_LOADED can arrive before it returns. A trailer
            // reloads often and is not narrated.
            // A prepared final URL is opened in place of the add-on link; the add-on link stays the identity.
            val target = prefetchTarget(playable)
            if (!NextVideoPlayback.permitsOpen(playable)) {
                _state.update { it.withPlaybackError().copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE) }
                return
            }
            opened = target
            if (target != playable.url) {
                finalTransportOrigin = playable
                finalTransportFallback.arm(loadGeneration)
            } else {
                finalTransportOrigin = null
                finalTransportFallback.clear()
            }
            if (playable.isTrailer) loadTimingLedger.clear() else {
                loadTimingLedger.begin(loadGeneration, playable.url, playable.startPositionMs, openedUrl = target, mount = playable.mountIdentity)
                BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADFILE, playable.url, playable.mountIdentity)
            }
            val previousEntryID = mpv.getPropertyString("playlist/0/id")?.toLongOrNull()
            val previousKnown = previousEntryID != null || mpv.getPropertyInt("playlist-count") == 0
            if (initialDelay != null) setAudioDelay(initialDelay)
            val metadataEntryID = mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())
            // The replace leaves a single entry. If the command result was malformed, only a
            // demonstrably different native entry can still authorise playback clock events.
            val clockFallback = if (metadataEntryID == null && previousKnown && mpv.getPropertyInt("playlist-count") == 1) {
                mpv.getPropertyString("playlist/0/id")?.toLongOrNull()?.takeIf { it != previousEntryID }
            } else null
            metadataLoadIdentity.commandReturned(loadGeneration, metadataEntryID, clockFallback)
            probeLoadedVideoLocked()
            val admission = playable.downloadedPlaybackAdmission
            if (admission != null && admission.ownerToken === originalPlaybackOwner && admission.ownerToken.isActive &&
                target == playable.url && target.startsWith("file:") && metadataEntryID != null && metadataEntryID >= 0) {
                downloadClock = MpvDownloadCaptionClock(admission, MpvMetadataLoadIdentity.Read(loadGeneration, metadataEntryID))
            }
            reconcileSessionAudioPresetLocked()
            loadTimingLedger.issued(metadataEntryID, clockFallback)
        }
        issuedLine?.let { line -> DiagnosticsLog.log("player", line) }
        // The replace already adopted or abandoned the prefetch: only now do keep-open and the playlist prefetch
        // go off, and this file's own cap (written clamped above while a prefetch was bounded) comes back.
        val target = opened ?: return
        val replaced = synchronized(prefetchLock) {
            val outcome = prefetchHandoff.completeReplace(target, prefetchCommands)
            prefetchRecord = null
            prefetchVerdict = if (outcome == MpvPrefetchReplaceOutcome.NotArmed) null else loadGeneration to outcome
            outcome
        }
        if (replaced != MpvPrefetchReplaceOutcome.NotArmed) {
            reapplyDemuxerMaxBytes()
            DiagnosticsLog.log("binge", "prefetch replace token=$loadGeneration outcome=$replaced")
        }
        // START/FILE_LOADED can precede command return. Reconcile both arrival orders without
        // republishing tracks, rearming audio health, or issuing another native load command.
        refreshTracks(rearmHealth = false, metadataOnly = true)
        if (playable.isTrailer) observeTrailerPicture(loadGeneration)

        // WHY audit 07.5: never hand an untrusted remote subtitle URL to mpv. Download under the same
        // 8 MiB / 20s bounds as Apple, then mount only the local cache file. Failure never affects playback.
        for (sub in MpvExternalSubtitleTransport.normalizedTracks(playable)) {
            mountExternalSubtitle(sub, loadGeneration, initialSubtitleSelection)
        }
    }

    /** With an active picture mpv's time-pos follows video. Check for advancing audio separately.
     * The load scope cancels on replacement. The gate also fences an observation already in flight. */
    private fun observeTrailerPicture(generation: Long) {
        subtitleLoadScope.launch {
            val progress = TrailerPictureProgress(preview = false, playable = playingIdentity)
            var revision: Long? = null
            while (isActive) {
                delay(1_000L)
                synchronized(subtitleGenerationGate) {
                    if (released.get() || originalPlaybackOwner?.isActive != true ||
                        subtitleLoadGeneration.get() != generation) return@launch
                    val state = _state.value
                    if (state.hasEnded || state.hasError) return@launch
                    if (revision != state.seekRevision) progress.interrupted()
                    revision = state.seekRevision
                    if (!playbackStarted || videoInBackground || state.isPaused || state.isBuffering || state.seekPending) {
                        progress.interrupted()
                        return@synchronized
                    }
                    val read = metadataLoadIdentity.capture(generation, currentPlayingEntryID())
                    if (read == null || !transportSettled() || mpv.getPropertyBoolean(PROP_PAUSE) != false ||
                        mpv.getPropertyBoolean(PROP_PAUSED_FOR_CACHE) != false) {
                        progress.interrupted()
                        return@synchronized
                    }
                    val audio = if (mpv.getPropertyString("aid")?.toIntOrNull() != null)
                        mpv.getPropertyDouble("audio-pts")?.takeIf { it.isFinite() } else null
                    val video = if (mpv.getPropertyBoolean("vo-configured") == true &&
                        mpv.getPropertyString("vid")?.toIntOrNull() != null)
                        mpv.getPropertyDouble(PROP_TIME_POS)?.takeIf { it.isFinite() } else null
                    if (!metadataLoadIdentity.accepts(read, generation, currentPlayingEntryID())) {
                        progress.interrupted()
                        return@synchronized
                    }
                    val action = progress.sampleMpv(SystemClock.elapsedRealtime(), audio, video, state.durationMs)
                    if (action == TrailerPictureProgress.Action.RECOVER && canReplay(state.seekLoad)) {
                        issueSeek(progress.resumeMs, relative = false)
                    } else if (action == TrailerPictureProgress.Action.STOP || action == TrailerPictureProgress.Action.RECOVER) {
                        pause()
                        _state.update { it.withPlaybackError().copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE) }
                        return@launch
                    }
                }
            }
        }
    }

    /// Apply the deferred resume seek once the pipeline is warm (first frame rendered, or the first
    /// position advance as the watchdog). The pending value is cleared BEFORE the seek so the two trigger
    /// signals (PLAYBACK_RESTART + the first `time-pos` advance) can never double-apply it. Both run on the
    /// mpv event thread under the load gate. A no-op for a non-resume load. Mirrors Apple
    /// consuming `pendingLibmpvResumeSeek` at the FIRST FRAME.
    private fun consumePendingResumeSeek() {
        val target = pendingResumeSeekMs
        if (target <= 0L) return
        pendingResumeSeekMs = 0L
        // RESUME ADMISSION (Apple PlayerScreen.swift:1812 `resumeSeconds > 5, resumeSeconds < d - 10`):
        // only honour a resume past a >5s floor and clear of the last 10s, so a barely-started or
        // all-but-finished title starts over instead of snapping to a position 5s from the credits. The
        // duration is known by the first frame; when it is not yet, only the floor applies (the tail guard
        // is gated on a positive duration), which the later position advance never re-triggers.
        if (target <= RESUME_FLOOR_MS) return
        val durationMs = _state.value.let { if (it.durationEstimated) 0L else it.durationMs }
        val check = endCheck
        if (check == null && durationMs > 0L && target >= durationMs - RESUME_TAIL_GUARD_MS) return
        issueSeek(target, relative = false)
        if (check != null) check.seekRevision = _state.value.takeIf { it.seekPending && it.seekTargetMs == target }?.seekRevision
    }

    /** WHY audit 05.3: mpv keeps filling its forward cache while paused. Mirror Apple's delayed 48 MiB
     * clamp, but use the requested 10s Android grace, then restore this file's current tuned budget. */
    @Synchronized
    private fun pausedStateChanged(paused: Boolean) {
        pausedClampJob?.cancel()
        pausedClampJob = null
        if (paused) {
            val active = activeReadAheadBytes ?: return
            if (pausedCacheClamped || active <= PAUSED_CACHE_CLAMP_BYTES) return
            pausedClampJob = runtimePolicyScope.launch {
                delay(PAUSED_CACHE_CLAMP_GRACE_MS)
                applyPausedCacheClamp()
            }
        } else if (pausedCacheClamped) {
            pausedCacheClamped = false
            activeReadAheadBytes?.let(::applyReadAheadCap)
            Log.i(TAG, "paused cache clamp released")
        }
    }

    @Synchronized
    private fun applyPausedCacheClamp() {
        if (!_state.value.isPaused || pausedCacheClamped) return
        val active = activeReadAheadBytes ?: return
        if (active <= PAUSED_CACHE_CLAMP_BYTES) return
        pausedCacheClamped = true
        applyReadAheadCap(PAUSED_CACHE_CLAMP_BYTES)
        Log.i(TAG, "paused cache clamped to 48MiB after 10s")
    }

    @Synchronized
    private fun resetRuntimeCachePolicy(normalBytes: Long) {
        pausedClampJob?.cancel()
        memoryRecoveryJob?.cancel()
        pausedClampJob = null
        memoryRecoveryJob = null
        normalReadAheadBytes = normalBytes
        activeReadAheadBytes = normalBytes
        pausedCacheClamped = false
        memoryShedConsumed = false
        memoryShedActive = false
        memoryShedPositionMs = 0L
    }

    private fun applyReadAheadCap(bytes: Long) {
        // While a started prefetch can be reading, no write (memory shed, pause clamp, their restores) exceeds
        // the prefetch cap; the requested value comes back once the handoff ends.
        val value = synchronized(prefetchLock) {
            requestedDemuxerMaxBytes = bytes
            prefetchHandoff.clamp(bytes)
        }.toString()
        // The second property is present on newer mpv cache backends. Older builds may reject it, so each
        // write is independent and fail-soft while demuxer-max-bytes remains the authoritative cap.
        runCatching { mpv.setPropertyString(OPT_DEMUXER_MAX_BYTES, value) }
        runCatching { mpv.setPropertyString(OPT_DEMUXER_MAX_BYTES_CACHE, value) }
    }

    private val picture = NativePicture(mpv::getPropertyInt) { name, value ->
        mpv.setPropertyString(name, value.toString())
    }
    override val nativePictureColour = true
    override fun setPictureValues(load: Long, first: Int, second: Int, third: Int): Boolean =
        synchronized(subtitleGenerationGate) {
            if (released.get() || load != _state.value.seekLoad) return@synchronized false
            val values = PictureValues(first, second, third)
            if (values != PictureValues() && !canReplay(load)) return@synchronized false
            picture.apply(values)
        }

    override fun canReplay(load: Long): Boolean = synchronized(subtitleGenerationGate) {
        !released.get() && originalPlaybackOwner?.isActive == true && load == _state.value.seekLoad &&
            metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID()) != null &&
            mpv.getPropertyBoolean("seekable") == true && mpv.getPropertyBoolean(PROP_EOF_REACHED) == false
    }

    override fun canStepFrame(backward: Boolean): Boolean = synchronized(subtitleGenerationGate) {
        val state = _state.value
        state.isPaused && !state.seekPending && !state.isBuffering && canReplay(state.seekLoad) && replay.canStep(backward)
    }

    override fun stepFrame(backward: Boolean): Boolean = synchronized(subtitleGenerationGate) {
        canStepFrame(backward) && replay.step(backward)
    }

    override val hasTemporarySubtitle: Boolean get() = synchronized(subtitleGenerationGate) { replay.active }

    override fun replaySubtitleTracks(): List<PlayerTrack> = synchronized(subtitleGenerationGate) {
        if (downloadedCaptions.active || !canReplay(_state.value.seekLoad)) return@synchronized emptyList()
        val id = replay.hiddenId() ?: return@synchronized emptyList()
        _state.value.subtitleTracks.filter { it.id == id && !it.selected }
    }

    override fun showReplaySubtitle(track: PlayerTrack, request: PlayerSubtitleSelection): ReplayCaption? =
        synchronized(subtitleGenerationGate) {
            if (track !in replaySubtitleTracks()) return@synchronized null
            replay.show(track.id) { isSubtitleSelectionCurrentLocked(request) && !downloadedCaptions.active }
        }

    override fun castSubtitleKey(trackId: Int): String? = synchronized(subtitleGenerationGate) {
        if (replay.active) null else mountedSubtitleKey(trackId)
    }

    override fun play() { if (!volumeRejected) mpv.setPropertyString(PROP_PAUSE, "no") }
    override fun pause() {
        videoStartupProbe.retire()
        mpv.setPropertyString(PROP_PAUSE, "yes")
    }
    override fun togglePause() {
        videoStartupProbe.retire()
        val paused = mpv.getPropertyString(PROP_PAUSE) == "yes"
        mpv.setPropertyString(PROP_PAUSE, if (paused) "no" else "yes")
    }

    override fun seekTo(positionMs: Long) {
        seekLeavesPrefetchCache(positionMs.coerceAtLeast(0L) / 1000.0)
        issueSeek(positionMs.coerceAtLeast(0L), relative = false)
    }

    override fun seekBy(deltaMs: Long) {
        val state = _state.value
        val destination = state.mpvAbsoluteSeekMs(deltaMs, true, pendingResumeSeekMs)
            ?: boundedSeekBy(state.positionMs, deltaMs, state.durationMs)
        seekLeavesPrefetchCache(destination / 1000.0)
        issueSeek(deltaMs, relative = true)
    }

    override fun setPictureZoom(scale: Float) {
        if (released.get() || !scale.isFinite() || scale !in 1f..3f) return
        mpv.setPropertyString("video-zoom", kotlin.math.log2(scale.toDouble()).toString())
    }

    override fun setPlaybackSpeed(speed: Float) {
        // A held picture restores the viewer's speed when the finger lifts, which can land just after the
        // player closed this engine; a released mpv handle must not be touched.
        if (released.get()) return
        mpv.setPropertyString(PROP_SPEED, speed.toString())
    }

    override fun selectAudioTrack(id: Int) {
        if (released.get() || originalPlaybackOwner?.isActive != true || state.value.audioTracks.none { it.id == id }) return
        mpv.setPropertyString(PROP_AID, id.toString())
    }

    override fun selectSubtitleTrack(id: Int?) {
        val original = beginSubtitleSelection() ?: return
        selectSubtitleTrack(id, original)
    }

    override fun addExternalSubtitle(url: String) {
        val original = beginSubtitleSelection() ?: return
        addExternalSubtitle(url, original)
    }

    override fun beginSubtitleSelection(): PlayerSubtitleSelection? {
        val captured = synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner?.isActive != true) return null
            replay.end()
            val request = subtitleSelections.beginChoice() ?: return null
            downloadedCaptions.clear()
            request to automaticSubtitleAlignment.takeRetirement()
        }
        captured.second()
        return captured.first
    }
    override fun captureSubtitleSelection(): PlayerSubtitleSelection? = synchronized(subtitleGenerationGate) {
        if (released.get() || originalPlaybackOwner?.isActive != true) null else subtitleSelections.capture()
    }
    override fun isSubtitleSelectionCurrent(request: PlayerSubtitleSelection): Boolean =
        synchronized(subtitleGenerationGate) { isSubtitleSelectionCurrentLocked(request) }

    override fun isSubtitlePreparationCurrent(request: PlayerSubtitleSelection): Boolean =
        synchronized(subtitleGenerationGate) { isSubtitleSelectionCurrentLocked(request) }

    private fun isSubtitleSelectionCurrentLocked(request: PlayerSubtitleSelection): Boolean =
        !released.get() && originalPlaybackOwner?.isActive == true && subtitleSelections.isCurrent(request) &&
            request.sourceContext == subtitleLoadGeneration.get()

    override val hasUnlistedPrimarySubtitle: Boolean get() = downloadedCaptions.active

    // Read the already timed, plain primary subtitle only for the original loaded playlist entry.
    override suspend fun readingText(selection: PlayerSubtitleSelection): String? = withContext(Dispatchers.IO) {
        synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(selection)) return@synchronized null
            if (downloadedCaptions.active) return@synchronized downloadedCaptions.readingText()
            val load = subtitleLoadGeneration.get()
            val entry = metadataLoadIdentity.capture(load, currentPlayingEntryID()) ?: return@synchronized null
            val track = primarySubtitleId
            val lang = state.value.subtitleTracks.firstOrNull { it.id == track }?.lang
            if (track < 0 || !acceptsReadingLanguage(lang)) return@synchronized null
            mpv.getPropertyString("sub-text")?.takeIf {
                it.isNotBlank() && track == primarySubtitleId && isSubtitleSelectionCurrentLocked(selection) &&
                    metadataLoadIdentity.accepts(entry, load, currentPlayingEntryID())
            }
        }
    }


    override fun downloadLoad(playable: Playable): Any? = synchronized(subtitleGenerationGate) {
        val admission = playable.downloadedPlaybackAdmission ?: return@synchronized null
        if (released.get() || originalPlaybackOwner !== admission.ownerToken || !admission.ownerToken.isActive ||
            playable.url != lastLoadedUrl) return@synchronized null
        downloadClock?.takeIf {
            it.accepts(admission, metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID()))
        }
    }

    override fun retainsDownloadLoad(load: Any) = !released.get() && downloadClock === load

    override fun setCaptionTransportHeight(height: Int) = downloadedCaptions.setTransportHeight(height)

    /** Hide the held native track without changing sid or writing a file. Off retires the same choice. */
    @androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])
    @OptIn(androidx.media3.common.util.UnstableApi::class)
    override fun selectDownloadCaption(source: PlayerAddonSubtitleSource, request: PlayerSubtitleSelection):
        PlayerExternalSubtitleSelectionResult = synchronized(subtitleGenerationGate) {
        val clock = downloadClock ?: return@synchronized PlayerExternalSubtitleSelectionResult.FAILED
        if (!source.identityUrl.endsWith(".${ViewerSubtitleFile.IDENTITY_DOMAIN}/")) {
            return@synchronized PlayerExternalSubtitleSelectionResult.FAILED
        }
        val snapshot = source.snapshotIfCurrent() ?: return@synchronized PlayerExternalSubtitleSelectionResult.SUPERSEDED
        fun current() = downloadClock === clock && isSubtitleSelectionCurrentLocked(request) && snapshot.isCurrent()
        fun ownsEntry() = current() &&
            clock.owns(metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID()))
        fun available() = ownsEntry() && mpv.getPropertyString(PROP_SECONDARY_SID) == "no"
        fun hidden() = mpv.getPropertyString(PROP_SUB_VISIBILITY) == "no"
        fun retained() = synchronized(subtitleGenerationGate) { available() && hidden() }
        fun frame(): MpvDownloadCaptionClock.Frame? = synchronized(subtitleGenerationGate) {
            if (!retained()) null else clock.sample(::current, mpv::getPropertyDouble)?.takeIf { ownsEntry() }
        }
        if (!ownsEntry()) return@synchronized PlayerExternalSubtitleSelectionResult.SUPERSEDED
        if (!clock.activate(::available, mpv::getPropertyDouble,
                { mpv.setPropertyString(PROP_SUB_VISIBILITY, "no") }, ::hidden)) {
            return@synchronized PlayerExternalSubtitleSelectionResult.FAILED
        }
        downloadedCaptions.mount(snapshot.presentation, ::retained, ::frame)
        PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
    }

    /// Viewer picks: null (or a negative id) is Off, any other id is shown.
    override fun selectSubtitleTrack(id: Int?, request: PlayerSubtitleSelection): Boolean =
        applySubtitleDecision(id, visible = id != null && id >= 0, request = request)

    /// Writing `sid` mid-play makes mpv run a demuxer refresh-seek that throws away and re-reads the forward
    /// cache: turning an embedded subtitle on wiped the preloaded range and stalled playback. Off and turning the
    /// held track back on flip only `sub-visibility`; `sid` is written only when a DIFFERENT track is chosen.
    /// With `visible = false` a load-time decision holds the track ready but hidden. Apple `setSubtitleTrack(_:visible:)`.
    override fun applySubtitleDecision(track: Int?, visible: Boolean, request: PlayerSubtitleSelection): Boolean =
        synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request)) return@synchronized false
            if (track != null && track >= 0 &&
                (track == secondarySubtitleId || state.value.subtitleTracks.none { it.id == track })) return@synchronized false
            replay.end()
            downloadedCaptions.clear()
            for ((name, value) in mpvPrimarySubtitleWrites(mpv.getPropertyInt(PROP_SID), track, visible)) {
                mpv.setPropertyString(name, value)
            }
            true
        }

    override fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection): Boolean {
        // Extract the generation from the ORIGINAL pre-IO receipt, never the latest mutable load.
        val generation = synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request)) return false
            request.sourceContext as? Long ?: return false
        }
        mountExternalSubtitle(ExternalSubtitle(url = url), generation, request)
        return true
    }

    override suspend fun selectExternalSubtitleAutomatically(
        url: String,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String?,
    ): PlayerExternalSubtitleSelectionResult {
        val mountKey = subtitleKey ?: SubtitleTimingMemory.addonSubtitleKey(url)
            ?: return PlayerExternalSubtitleSelectionResult.FAILED
        val start = synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request)) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
            automaticSubtitleAlignment.begin(request)
        }
        start.second()
        val attempt = start.first
        var result = PlayerExternalSubtitleSelectionResult.FAILED
        val opportunity = failureCoordinator.beginOpportunity()
        var mounted = false
        var limited = false
        var owned: SubtitleAlignmentFile? = null
        var ownedBytes: ByteArray? = null
        try {
            val selectedId = withContext(Dispatchers.IO) {
                if (!isSubtitleSelectionCurrent(request) || !automaticSubtitleAlignment.isCurrent(attempt)) return@withContext null
                val local = boundedSubtitleFile(ExternalSubtitle(url = url)) ?: return@withContext null
                currentCoroutineContext().ensureActive()
                val file = try { local.inputStream().use { SubtitleAlignmentFile.freeze(it, appContext.cacheDir) } }
                    catch (_: java.io.IOException) { null }
                    catch (_: SecurityException) { null }
                    ?: return@withContext null
                owned = file
                val bytes = file.bytes
                ownedBytes = bytes
                currentCoroutineContext().ensureActive()
                synchronized(subtitleGenerationGate) {
                    if (!isSubtitleSelectionCurrentLocked(request) || !automaticSubtitleAlignment.isCurrent(attempt))
                        return@synchronized null
                    val mount = subtitleMounts.mount(subtitlePort, mountKey, SubtitleMountBase.Original,
                        file.file.absolutePath, bytes.size.toLong()) {
                        retainAlignmentFileLocked(file.file, bytes.size.toLong()).also { mounted = it }
                    }
                    mountedTrack(mount, request).also { limited = mount == MpvSubtitleMounts.Result.Full }
                }
            }
            if (selectedId == null) {
                result = when {
                    !isSubtitleSelectionCurrent(request) -> PlayerExternalSubtitleSelectionResult.SUPERSEDED
                    limited -> PlayerExternalSubtitleSelectionResult.LIMIT
                    !mounted && addExternalSubtitle(url, request) -> {
                        // The raw file could not be frozen for checking; it is drawn as delivered.
                        timingGate.mounted(request)
                        timingGate.verdict(request, SubtitleTimingVerdict.PlayerCannot)
                        PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
                    }
                    else -> PlayerExternalSubtitleSelectionResult.FAILED
                }
                return result
            }
            val originalBytes = ownedBytes ?: return PlayerExternalSubtitleSelectionResult.FAILED
            // The timing machine asked for no check of this mount: the file stays as delivered (design S1).
            if (!permitsAutomaticAttempt(subtitleTimingStateReader?.invoke())) {
                result = PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
                return result
            }
            result = withContext(Dispatchers.IO) {
                automaticSubtitleAlignment.alignMounted(attempt, originalBytes, language, selectedId,
                    cleanupScope = subtitleLoadScope,
                    current = { isSubtitleSelectionCurrent(request) },
                    report = timingReport(request),
                    retain = referenceKeeper(request),
                    trackList = { mpv.getPropertyString(PROP_TRACK_LIST) },
                    openOriginal = {
                        synchronized(subtitleGenerationGate) {
                            if (!isSubtitleSelectionCurrentLocked(request) || !automaticSubtitleAlignment.isCurrent(attempt)) null
                            else currentPlayingEntryID()?.let(mpv::openSubtitleReference)
                        }
                    })
            }
            return result
        } finally {
            if (result != PlayerExternalSubtitleSelectionResult.ALIGNED) automaticSubtitleAlignment.discard(attempt)
            applyFailureResolution(failureCoordinator.completeOpportunity(opportunity,
                if (result == PlayerExternalSubtitleSelectionResult.NEEDS_STOP)
                    EngineFallbackReason.SUBTITLE_RETIREMENT_UNCONFIRMED else null))
            // A mounted raw file remains the native fallback even when matching is unavailable.
            if (!mounted) owned?.file?.delete()
        }
    }

    /**
     * Mount only the producer's canonical cue SRT. The source URL is identity, never a fetch target here:
     * acquisition, redirect policy, decoding and cue validation already belong to PlayerAddonSubtitleSource.
     * The exact immutable snapshot and original engine/manual receipt must both survive every async boundary.
     */
    override suspend fun selectAddonSubtitle(
        source: PlayerAddonSubtitleSource,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String?,
    ): PlayerExternalSubtitleSelectionResult {
        if (!source.isCurrent()) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        val mountKey = subtitleKey ?: SubtitleTimingMemory.addonSubtitleKey(source.identityUrl)
            ?: return PlayerExternalSubtitleSelectionResult.FAILED
        val start = synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request) || !source.isCurrent())
                return PlayerExternalSubtitleSelectionResult.SUPERSEDED
            automaticSubtitleAlignment.begin(request)
        }
        start.second()
        val attempt = start.first
        val opportunity = failureCoordinator.beginOpportunity()
        var result = PlayerExternalSubtitleSelectionResult.FAILED
        var preparedFile: File? = null
        var retained = false
        var limited = false
        try {
            val prepared = withContext(Dispatchers.IO) {
                currentCoroutineContext().ensureActive()
                if (!isSubtitlePreparationCurrent(request) || !automaticSubtitleAlignment.isCurrent(attempt) ||
                    !source.isCurrent()) return@withContext null
                val identity = source.identityUrl
                if (identity.isEmpty()) return@withContext null
                val snapshot = source.snapshotIfCurrent() ?: return@withContext null
                val canonical = try { snapshot.canonicalSrtBytes() }
                    catch (_: RuntimeException) { return@withContext null }
                if (canonical.size.toLong() !in 1L..MAX_EXTERNAL_SUBTITLE_BYTES ||
                    !source.isCurrent() || !snapshot.isCurrent()) return@withContext null
                val alignment = try { snapshot.alignmentSrtBytes() }
                    catch (_: RuntimeException) { null }
                // The engine reads the canonical SRT of a WebVTT, ASS or decoded non-UTF-8 file too (task K4);
                // it is exactly the file mounted below. Over the alignment size it is not eligible.
                val boundedAlignment = (alignment ?: canonical).takeIf { it.size in 1..SubtitleAlignmentFile.MAX_BYTES }
                currentCoroutineContext().ensureActive()
                if (!isSubtitlePreparationCurrent(request) || !automaticSubtitleAlignment.isCurrent(attempt) ||
                    source.identityUrl != identity || !source.isCurrent() || !snapshot.isCurrent()) return@withContext null
                val file = writeCanonicalAddonSubtitle(canonical) ?: return@withContext null
                // Publish cleanup ownership before the next cancellation point. withContext has prompt
                // cancellation on return, so the outer finally must see a file whose value is discarded.
                preparedFile = file
                currentCoroutineContext().ensureActive()
                val stillCurrent = {
                    source.identityUrl == identity && source.isCurrent() && snapshot.isCurrent()
                }
                if (!isSubtitlePreparationCurrent(request) || !automaticSubtitleAlignment.isCurrent(attempt) ||
                    !stillCurrent()) return@withContext null
                PreparedAddonSubtitle(file, canonical.size.toLong(), boundedAlignment, stillCurrent)
            }
            if (prepared == null) {
                result = if (!isSubtitlePreparationCurrent(request) ||
                    !automaticSubtitleAlignment.isCurrent(attempt) || !source.isCurrent()) {
                    PlayerExternalSubtitleSelectionResult.SUPERSEDED
                } else {
                    PlayerExternalSubtitleSelectionResult.FAILED
                }
                return result
            }
            val selectedId = synchronized(subtitleGenerationGate) {
                if (!isSubtitleSelectionCurrentLocked(request) || !automaticSubtitleAlignment.isCurrent(attempt) ||
                    !prepared.stillCurrent()) return@synchronized null
                val mount = subtitleMounts.mount(subtitlePort, mountKey, SubtitleMountBase.Original,
                    prepared.file.absolutePath, prepared.byteCount) {
                    retainAlignmentFileLocked(prepared.file, prepared.byteCount).also { retained = it }
                }
                mountedTrack(mount, request).also { limited = mount == MpvSubtitleMounts.Result.Full }
            }
            if (selectedId == null) {
                result = if (!isSubtitlePreparationCurrent(request) ||
                    !automaticSubtitleAlignment.isCurrent(attempt) || !prepared.stillCurrent()) {
                    PlayerExternalSubtitleSelectionResult.SUPERSEDED
                } else if (limited) {
                    PlayerExternalSubtitleSelectionResult.LIMIT
                } else {
                    PlayerExternalSubtitleSelectionResult.FAILED
                }
                return result
            }
            if (!isSubtitlePreparationCurrent(request) || !automaticSubtitleAlignment.isCurrent(attempt) ||
                !prepared.stillCurrent()) {
                result = PlayerExternalSubtitleSelectionResult.SUPERSEDED
                return result
            }
            val originalSrt = prepared.alignmentBytes
            if (originalSrt == null) {
                timingGate.verdict(request, SubtitleTimingVerdict.NotEligible)
                result = PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
                return result
            }
            // The timing machine asked for no check of this mount: the file stays as delivered (design S1).
            if (!permitsAutomaticAttempt(subtitleTimingStateReader?.invoke())) {
                result = PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
                return result
            }
            result = withContext(Dispatchers.IO) {
                automaticSubtitleAlignment.alignMounted(attempt, originalSrt, language, selectedId,
                    cleanupScope = subtitleLoadScope,
                    current = { isSubtitlePreparationCurrent(request) && prepared.stillCurrent() },
                    report = timingReport(request),
                    retain = referenceKeeper(request),
                    trackList = { mpv.getPropertyString(PROP_TRACK_LIST) },
                    openOriginal = {
                        synchronized(subtitleGenerationGate) {
                            if (!isSubtitleSelectionCurrentLocked(request) ||
                                !automaticSubtitleAlignment.isCurrent(attempt) || !prepared.stillCurrent()) null
                            else currentPlayingEntryID()?.let(mpv::openSubtitleReference)
                        }
                    })
            }
            return result
        } finally {
            if (result != PlayerExternalSubtitleSelectionResult.ALIGNED) automaticSubtitleAlignment.discard(attempt)
            applyFailureResolution(failureCoordinator.completeOpportunity(opportunity,
                if (result == PlayerExternalSubtitleSelectionResult.NEEDS_STOP)
                    EngineFallbackReason.SUBTITLE_RETIREMENT_UNCONFIRMED else null))
            // A file admitted to native may be in use even when selected-id proof failed. Retain it until
            // mpv.destroy returns; only a never-admitted candidate is safe to unlink here.
            if (!retained) preparedFile?.delete()
        }
    }

    /** Call only under subtitleGenerationGate: the selected track of a raw mount, announced as mounted. */
    private fun mountedTrack(mount: MpvSubtitleMounts.Result, request: PlayerSubtitleSelection): Int? {
        val trackId = when (mount) {
            is MpvSubtitleMounts.Result.Mounted -> mount.trackId
            is MpvSubtitleMounts.Result.Reselected -> mount.trackId
            MpvSubtitleMounts.Result.Full, MpvSubtitleMounts.Result.Failed -> return null
        }
        timingGate.mounted(request)
        return trackId
    }

    /**
     * A prepared timing variant (engine corrected or retimed) goes through the same canonical file path as an
     * add-on subtitle, with no automatic attempt: it is the result of one. A variant already mounted in this load
     * is selected again and writes no file.
     */
    override suspend fun mountPreparedSubtitle(
        srt: ByteArray,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String,
        base: SubtitleMountBase,
    ): PlayerSubtitleMountResult =
        mountPreparedStreamSubtitle(srt, language, request, subtitleKey, base, { true }, { true })

    override suspend fun mountPreparedStreamSubtitle(
        srt: ByteArray,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String,
        base: SubtitleMountBase,
        permitsUse: () -> Boolean,
        retainsDisplay: () -> Boolean,
    ): PlayerSubtitleMountResult {
        synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request) || !permitsUse()) return PlayerSubtitleMountResult.SUPERSEDED
            if (subtitleMounts.reselect(subtitlePort, subtitleKey, base) != null) return PlayerSubtitleMountResult.RESELECTED
        }
        var preparedFile: File? = null
        var retained = false
        try {
            val file = withContext(Dispatchers.IO) {
                if (!permitsUse()) return@withContext null
                // Cancellation can discard the return value before the caller receives it.
                writeCanonicalAddonSubtitle(srt)?.also { preparedFile = it }
            } ?: return if (permitsUse()) PlayerSubtitleMountResult.FAILED else PlayerSubtitleMountResult.SUPERSEDED
            currentCoroutineContext().ensureActive()
            return synchronized(subtitleGenerationGate) {
                if (!isSubtitleSelectionCurrentLocked(request) || !permitsUse() || !retainsDisplay()) {
                    return@synchronized PlayerSubtitleMountResult.SUPERSEDED
                }
                val byteCount = srt.size.toLong()
                when (subtitleMounts.mount(subtitlePort, subtitleKey, base, file.absolutePath, byteCount) {
                    retainAlignmentFileLocked(file, byteCount).also { retained = it }
                }) {
                    is MpvSubtitleMounts.Result.Mounted -> PlayerSubtitleMountResult.MOUNTED
                    is MpvSubtitleMounts.Result.Reselected -> PlayerSubtitleMountResult.RESELECTED
                    MpvSubtitleMounts.Result.Full -> PlayerSubtitleMountResult.FULL
                    MpvSubtitleMounts.Result.Failed -> PlayerSubtitleMountResult.FAILED
                }
            }
        } finally {
            // A file admitted to native stays until teardown; only a never-admitted file is unlinked here.
            if (!retained) preparedFile?.delete()
        }
    }

    override fun reselectMountedSubtitle(subtitleKey: String, base: SubtitleMountBase, request: PlayerSubtitleSelection): Boolean =
        synchronized(subtitleGenerationGate) {
            isSubtitleSelectionCurrentLocked(request) && subtitleMounts.reselect(subtitlePort, subtitleKey, base) != null
        }

    override fun mountedSubtitleKey(trackId: Int): String? =
        synchronized(subtitleGenerationGate) { subtitleMounts.ledger.trackKeys()[trackId]?.subtitleKey }

    /** Call only under subtitleGenerationGate. Pure metadata accounting; performs no filesystem work. */
    private fun retainAlignmentFileLocked(file: File, byteCount: Long): Boolean {
        if (byteCount !in 1L..MAX_EXTERNAL_SUBTITLE_BYTES ||
            alignmentFiles.size >= MAX_RETAINED_SUBTITLE_FILES ||
            alignmentFileBytes > MAX_RETAINED_SUBTITLE_BYTES - byteCount) return false
        alignmentFiles.add(file)
        alignmentFileBytes += byteCount
        return true
    }

    /** Unique private .srt owned by this player. The caller runs this only on Dispatchers.IO. */
    private fun writeCanonicalAddonSubtitle(bytes: ByteArray): File? {
        if (bytes.size.toLong() !in 1L..MAX_EXTERNAL_SUBTITLE_BYTES) return null
        val target = try { File.createTempFile("vortx-addon-sub-", ".srt", appContext.cacheDir) }
            catch (_: IOException) { return null }
            catch (_: SecurityException) { return null }
        var complete = false
        try {
            target.outputStream().use { it.write(bytes) }
            if (!target.setReadOnly()) return null
            complete = true
            return target
        } catch (_: IOException) {
            return null
        } catch (_: SecurityException) {
            return null
        } finally {
            if (!complete) target.delete()
        }
    }

    private fun mountExternalSubtitle(source: ExternalSubtitle, generation: Long, original: PlayerSubtitleSelection) {
        subtitleLoadScope.launch {
            if (!isSubtitleSelectionCurrent(original)) return@launch
            val local = boundedSubtitleFile(source)
            if (local == null) {
                Log.w(TAG, "external subtitle skipped: bounded fetch failed")
                return@launch
            }
            synchronized(subtitleGenerationGate) {
                if (!isSubtitleSelectionCurrentLocked(original) ||
                    !MpvExternalSubtitleTransport.shouldMount(generation, subtitleLoadGeneration.get())) {
                    return@launch
                }
                // Final already-local command shares the same boundary as Off/manual revocation,
                // source replacement and retirement. No host fetch/copy/cancel/destroy/join occurs
                // under it. The local native command can still do file IO or wait on the MPV core.
                // The load's mount ledger is asked first: a file already mounted is selected again.
                val key = SubtitleTimingMemory.addonSubtitleKey(source.url) ?: return@launch
                // A same-load check can reattach a cached sidecar after an explicit Off.
                val visible = endCheck == null || mpv.getPropertyString(PROP_SUB_VISIBILITY) != "no"
                if (subtitleMounts.mount(subtitlePort, key, SubtitleMountBase.Original, local.absolutePath,
                        local.length(), visible = visible) { true } == MpvSubtitleMounts.Result.Full) {
                    Log.w(TAG, "external subtitle skipped: no room in this load")
                }
            }
        }
    }

    private suspend fun boundedSubtitleFile(source: ExternalSubtitle): File? {
        MpvExternalSubtitleTransport.localFileFor(source.url)?.let { local ->
            return local.takeIf { it.isFile && it.length() in 1..MAX_EXTERNAL_SUBTITLE_BYTES }
        }
        if (MpvExternalSubtitleTransport.isContentUri(source.url)) {
            return boundedContentSubtitleFile(source.url)
        }
        val request = MpvExternalSubtitleTransport.requestFor(source) ?: return null
        val uri = request.uri
        val digest = MpvExternalSubtitleTransport.cacheKey(request)
        val extension = uri.path?.substringAfterLast('.', "")
            ?.lowercase()?.takeIf { it in SUBTITLE_EXTENSIONS } ?: "srt"
        val target = File(appContext.cacheDir, "vortx-extsub-$digest.$extension")
        if (target.isFile && target.length() in 1..MAX_EXTERNAL_SUBTITLE_BYTES) return target

        var temp: File? = null
        return try {
            var current = request
            val deadlineNanos = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(EXTERNAL_SUBTITLE_TIMEOUT_MS.toLong())
            repeat(MpvExternalSubtitleTransport.MAX_REDIRECTS + 1) { hop ->
                currentCoroutineContext().ensureActive()
                val remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNanos - System.nanoTime()).coerceAtLeast(1L)
                val client = MpvExternalSubtitleTransport.protectedClient(remainingMs)
                val httpUrl = current.uri.toString().toHttpUrlOrNull() ?: return null
                val response = client.awaitResponse(
                    Request.Builder().url(httpUrl).get().apply {
                        current.headers.forEach { (name, value) -> header(name, value) }
                    }.build(),
                    remainingMs,
                )
                response.use { currentResponse ->
                    val code = currentResponse.code
                    if (code in 300..399) {
                        val redirect = MpvExternalSubtitleTransport.redirectFor(
                            current = current,
                            location = currentResponse.header("Location"),
                            hop = hop,
                        ) ?: return null
                        current = redirect
                        return@repeat
                    }
                    if (code !in 200..299 || currentResponse.body?.contentLength()?.let { it > MAX_EXTERNAL_SUBTITLE_BYTES } == true) return null
                    temp = File.createTempFile("vortx-extsub-", ".$extension", appContext.cacheDir)
                    val complete = currentResponse.body?.byteStream()?.use { input ->
                        temp!!.outputStream().use outputUse@{ output ->
                            val buffer = ByteArray(16 * 1024)
                            var total = 0L
                            while (true) {
                                currentCoroutineContext().ensureActive()
                                val read = input.read(buffer)
                                if (read < 0) break
                                total += read
                                if (total > MAX_EXTERNAL_SUBTITLE_BYTES) return@outputUse false
                                output.write(buffer, 0, read)
                            }
                            total > 0
                        }
                    } ?: false
                    if (!complete) return null
                    if (temp!!.renameTo(target)) {
                        temp = null
                        return target
                    }
                    if (target.isFile && target.length() in 1..MAX_EXTERNAL_SUBTITLE_BYTES) return target
                    return null
                }
            }
            null
        } catch (error: Throwable) {
            MpvExternalSubtitleTransport.rethrowIfFatal(error)
            null
        } finally {
            temp?.delete()
        }
    }

    private suspend fun boundedContentSubtitleFile(source: String): File? {
        val uri = runCatching { android.net.Uri.parse(source) }.getOrNull() ?: return null
        val extension = uri.lastPathSegment?.substringAfterLast('.', "")
            ?.lowercase()?.takeIf { it in SUBTITLE_EXTENSIONS } ?: "srt"
        val target = File(appContext.cacheDir, "vortx-extsub-content-${MpvExternalSubtitleTransport.localCacheKey(source)}.$extension")
        if (target.isFile && target.length() in 1..MAX_EXTERNAL_SUBTITLE_BYTES) return target
        var temp: File? = null
        return try {
            temp = File.createTempFile("vortx-extsub-", ".$extension", appContext.cacheDir)
            val complete = copyBoundedContentSubtitle(
                openInput = { appContext.contentResolver.openInputStream(uri) },
                target = temp!!,
                maxBytes = MAX_EXTERNAL_SUBTITLE_BYTES,
                timeoutMs = EXTERNAL_SUBTITLE_TIMEOUT_MS.toLong(),
            )
            if (!complete) return null
            if (temp!!.renameTo(target)) {
                temp = null
                target
            } else {
                target.takeIf { it.isFile && it.length() in 1..MAX_EXTERNAL_SUBTITLE_BYTES }
            }
        } catch (error: Throwable) {
            MpvExternalSubtitleTransport.rethrowIfFatal(error)
            null
        } finally {
            temp?.delete()
        }
    }

    override fun subtitleDelayReceipt(): PlayerSubtitleSelection? =
        if (downloadedCaptions.active) captureSubtitleSelection() else beginSubtitleSelection()

    override fun setSubtitleDelay(seconds: Double) {
        val original = subtitleDelayReceipt() ?: return
        setSubtitleDelay(seconds, original)
    }

    override fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection): Boolean =
        synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(request)) return@synchronized false
            mpv.setPropertyString(PROP_SUB_DELAY, seconds.toString())
            true
        }

    override val subtitleTimingEvents: SharedFlow<PlayerSubtitleTimingEvent> = timingEvents.asSharedFlow()

    override val retainedSubtitleReference: SubtitleReferenceSnapshot?
        get() = referenceRetention.snapshot(subtitleLoadGeneration.get())

    /** Exactly 0, confirmed by reading it back; no selection is begun or revoked. */
    override suspend fun resetSubtitleDelay(): Boolean = synchronized(subtitleGenerationGate) {
        if (released.get()) return@synchronized false
        mpv.setPropertyString(PROP_SUB_DELAY, "0")
        mpv.getPropertyDouble(PROP_SUB_DELAY) == 0.0
    }

    /// Select / clear the SECOND simultaneous subtitle track via mpv `secondary-sid`. A negative / null id
    /// clears it (`no`). Setting it makes mpv flag the second track `selected` in `track-list`, which
    /// republishes [PlayerState.subtitleTracks] so the chrome re-reads [secondarySubtitleId]. Mirrors Apple
    /// `setSecondarySubtitleTrack`.
    override fun setSecondarySubtitleTrack(id: Int?) {
        if (downloadedCaptions.active) return
        val original = beginSubtitleSelection() ?: return
        synchronized(subtitleGenerationGate) {
            if (!isSubtitleSelectionCurrentLocked(original)) return
            if (id != null && id >= 0 && (id == primarySubtitleId || state.value.subtitleTracks.none { it.id == id })) return
            // A hidden primary still holds its track, and mpv refuses one track in both slots: release it first.
            if (id != null && id >= 0 && mpv.getPropertyString(PROP_SUB_VISIBILITY) == "no" &&
                mpv.getPropertyInt(PROP_SID) == id) {
                mpv.setPropertyString(PROP_SID, "no")
            }
            mpv.setPropertyString(PROP_SECONDARY_SID, id?.takeIf { it >= 0 }?.toString() ?: "no")
        }
    }

    /// Force hardware (`mediacodec`, the DV/HDR passthrough default) or software (`no`) decode via mpv
    /// `hwdec`. Software is the escape hatch for a device whose hardware codec emits green / garbled frames;
    /// hardware stays the default. Mirrors Apple `setHardwareDecoding`.
    override fun setHardwareDecoding(hardware: Boolean) {
        videoStartupProbe.hardwareRequested(hardware)
        mpv.setPropertyString(PROP_HWDEC, if (hardware) MpvConfig.HWDEC else "no")
    }

    // Read the open AO itself, never the audio-spdif option or decoded input. A route may have
    // fallen back to stereo without changing either the saved mode or the selected audio track.
    override suspend fun readAudioOutput(routeChangedAtMs: Long, mediaDeviceId: Int?): AudioOutputReading? =
        withContext(Dispatchers.IO) {
            synchronized(subtitleGenerationGate) {
                if (released.get() || originalPlaybackOwner?.isActive != true) return@synchronized null
                val generation = subtitleLoadGeneration.get()
                val read = metadataLoadIdentity.capture(generation, currentPlayingEntryID()) ?: return@synchronized null
                val aid = mpv.getPropertyString(PROP_AID)?.toIntOrNull() ?: return@synchronized null
                if (aid != _state.value.audioTracks.singleOrNull { it.selected }?.id) return@synchronized null
                val ao = mpv.getPropertyString(PROP_CURRENT_AO)
                val format = mpv.getPropertyString("audio-out-params/format")
                val channels = mpv.getPropertyInt(PROP_AUDIO_OUTPUT_CHANNEL_COUNT)
                val sampleRate = mpv.getPropertyInt("audio-out-params/samplerate")
                val layout = mpv.getPropertyString("audio-out-params/hr-channels")
                val delay = mpv.getPropertyDouble(PROP_AUDIO_DELAY)
                if (!audioOutputCheckActive(generation) || originalPlaybackOwner?.isActive != true ||
                    !metadataLoadIdentity.accepts(read, subtitleLoadGeneration.get(), currentPlayingEntryID()) ||
                    aid != mpv.getPropertyString(PROP_AID)?.toIntOrNull() || ao != mpv.getPropertyString(PROP_CURRENT_AO) ||
                    format != mpv.getPropertyString("audio-out-params/format") ||
                    channels != mpv.getPropertyInt(PROP_AUDIO_OUTPUT_CHANNEL_COUNT) ||
                    sampleRate != mpv.getPropertyInt("audio-out-params/samplerate") ||
                    layout != mpv.getPropertyString("audio-out-params/hr-channels")) return@synchronized null
                mpvAudioReading(ao, format, channels, delay, sampleRate, layout)
            }
        }

    @Volatile private var delayOnLoad: (() -> Double)? = null
    override fun setAudioDelayOnLoad(read: () -> Double) {
        synchronized(subtitleGenerationGate) {
            if (!released.get() && originalPlaybackOwner?.isActive == true) delayOnLoad = read
        }
    }

    override fun setAudioDelay(seconds: Double) {
        synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner?.isActive != true || !seconds.isFinite()) return
            mpv.setPropertyString(PROP_AUDIO_DELAY, seconds.toString())
        }
    }

    private val sceneSound = SceneSound()

    override fun sceneMute(load: Long): (() -> Unit)? = synchronized(subtitleGenerationGate) {
        if (!canReplay(load) || mpv.getPropertyBoolean(PROP_MUTE) != false) return@synchronized null
        sceneSound.take(
            start = {
                mpv.setPropertyString(PROP_MUTE, "yes")
                mpv.getPropertyBoolean(PROP_MUTE) == true
            },
            restore = {
                if (!released.get() && mpv.getPropertyBoolean(PROP_MUTE) == true) mpv.setPropertyString(PROP_MUTE, "no")
            },
        )
    }

    override fun sceneWords(load: Long, words: Set<String>): (() -> Unit)? = synchronized(subtitleGenerationGate) {
        if (words.isEmpty() || !canReplay(load)) return@synchronized null
        val requested = SceneWords(words)
        downloadedCaptions.sceneMask.value = requested
        return@synchronized { downloadedCaptions.sceneMask.compareAndSet(requested, null) }
    }

    override fun setVolume(volume0to100: Double) = synchronized(subtitleGenerationGate) {
        if (volumeRejected || released.get() || originalPlaybackOwner?.isActive != true) return@synchronized
        sceneSound.release()
        val requested = soundRules.limit(volume0to100)
        mpv.setPropertyString(PROP_VOLUME, requested.toString())
        // A property setter has no status. Retire the whole handle on an unconfirmed capped write,
        // including the one before load. Neither the next unmute nor a carried episode can reopen it.
        if (soundRules.ceiling < 100 && !soundRules.confirmsVolume(requested, mpv.getPropertyDouble(PROP_VOLUME))) {
            volumeRejected = true
            mpv.setPropertyString(PROP_MUTE, "yes")
            mpv.setPropertyString(PROP_PAUSE, "yes")
            _state.update { it.requestEngineFallback(EngineFallbackReason.AUDIO_OUTPUT_FAILED) }
        }
    }

    override fun setMuted(muted: Boolean) {
        if (volumeRejected) return
        sceneSound.release()
        mpv.setPropertyString(PROP_MUTE, if (muted) "yes" else "no")
    }

    private val authoredCaptions = MpvCaptionOverride(
        entry = {
            if (released.get() || originalPlaybackOwner?.isActive != true) null
            else metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID())
        },
        read = mpv::getPropertyString,
        write = mpv::setPropertyString,
    )

    override fun captionOverride(): PlaybackOverride? =
        synchronized(subtitleGenerationGate) { authoredCaptions.offer() }

    override fun toggleCaptionOverride(shown: PlaybackOverride): Boolean =
        synchronized(subtitleGenerationGate) { authoredCaptions.toggle(shown) }

    private var captionPortrait = false

    // Surface changes do not reload the track or change the authored-style override.
    private fun placeCaptionPair(style: SubtitleStyle) {
        val position = style.forOrientation(captionPortrait).adjustments.position
        mpv.setPropertyString("sub-pos", position.mpv)
        mpv.setPropertyString("secondary-sub-pos", if (position == com.vortx.android.player.CaptionPosition.TOP) "100" else "0")
    }

    /// Re-apply the persisted subtitle appearance live (mpv `sub-*` properties). The same values are set as
    /// options pre-init; this overwrites them for a live Settings change. Mirrors Apple `applySubtitleStyle`.
    override fun applySubtitleStyle() {
        val style = SubtitleStyle.current(appContext)
        downloadedCaptions.restyle(style)
        for ((name, value) in style.mpvOptions()) {
            if (captionPortrait && (name == "sub-pos" || name == "secondary-sub-pos")) continue
            mpv.setPropertyString(name, value)
        }
        if (captionPortrait) placeCaptionPair(style)
    }

    /// Apply the device audio-output mode live. `audio-channels` / `audio-spdif` are best-effort mid-file
    /// (mpv may only fully honor them on the next AO (re)open); applied as options pre-init for the reliable
    /// path. Mirrors Apple `setAudioOutputMode`.
    override fun setAudioOutputMode(mode: AudioOutputMode) {
        val accepted = synchronized(subtitleGenerationGate) {
            if (released.get()) return@synchronized false
            if (metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID()) == null) {
                // Init/route callbacks can precede load command return or FILE_LOADED. Keep only
                // the latest automatic request; recompute the actual route when it can be applied.
                pendingAudioOutputMode.defer(mode)
                return@synchronized false
            }
            applyAudioOutputModeLocked(mode)
        }
        if (accepted) scheduleAudioOutputHealthCheck()
    }

    override fun trySetAudioOutputMode(mode: AudioOutputMode): Boolean {
        val accepted = synchronized(subtitleGenerationGate) {
            if (released.get()) false else applyAudioOutputModeLocked(mode)
        }
        if (accepted) scheduleAudioOutputHealthCheck()
        return accepted
    }

    /** Live route properties are sampled here, never captured in a deferred request. */
    private fun applyAudioOutputModeLocked(mode: AudioOutputMode): Boolean {
        val properties = mode.mpvLiveProperties(appContext, soundRules.decode)
        val bitstream = properties.any { it.first == "audio-spdif" && it.second.isNotEmpty() }
        // Cleanup is mandatory even for an unknown selection; never persist or arm bitstream first.
        if (bitstream && !applySessionAudioPresetLocked(SessionAudioPreset.NORMAL)) return false
        for ((name, value) in properties) mpv.setPropertyString(name, value)
        // A newer explicit/live submission supersedes an older deferred automatic route, even if
        // subsequent readback refuses acceptance. Do not replay the old mode after a partial change.
        pendingAudioOutputMode.clear()
        audioPresetReconciledRead = null
        if (!reconcileSessionAudioPresetLocked()) return false
        if (released.get()) return false
        return true
    }

    override fun setSessionAudioPreset(preset: SessionAudioPreset): Boolean = synchronized(subtitleGenerationGate) {
        if (released.get() || !sessionAudioPreset.state.canSelect(preset)) return@synchronized false
        applySessionAudioPresetLocked(preset)
    }

    /** Call only under subtitleGenerationGate; no IO/suspension, no preferences or watched mutations. */
    private fun applySessionAudioPresetLocked(preset: SessionAudioPreset): Boolean {
        val generation = subtitleLoadGeneration.get()
        val read = if (released.get()) null else metadataLoadIdentity.capture(generation, currentPlayingEntryID())
        if (read == null) {
            sessionAudioPreset.loading()
            publishSessionAudioPresetLocked()
            return false
        }
        val spdif = mpv.getPropertyString("audio-spdif")
        if (preset != SessionAudioPreset.NORMAL && (spdif == null || spdif.isNotEmpty())) {
            sessionAudioPreset.refuse(if (spdif == null) SessionAudioPresetAvailability.SAFETY_UNAVAILABLE
                else SessionAudioPresetAvailability.PASSTHROUGH)
            publishSessionAudioPresetLocked()
            return false
        }
        val receipt = mpv.setSessionAudioPreset(preset.nativeValue, read.entryID)
        // The native transaction checks INT64 entry identity too; callback/release admission is separate.
        if (released.get() || !metadataLoadIdentity.accepts(read, subtitleLoadGeneration.get(), currentPlayingEntryID())) {
            sessionAudioPreset.loading()
            publishSessionAudioPresetLocked()
            return false
        }
        val accepted = sessionAudioPreset.receive(preset, receipt, !spdif.isNullOrEmpty())
        publishSessionAudioPresetLocked()
        return accepted
    }

    /** Both FILE_LOADED/command-return arrival orders meet here, once per admitted read; no retry loop. */
    private fun reconcileSessionAudioPresetLocked(): Boolean {
        if (released.get()) return false
        val read = metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID()) ?: return false
        // Only an admitted entry can drain this one-shot request. Both load-event/command-return
        // orders meet here; take retires it before applying, so a failure cannot create a retry loop.
        pendingAudioOutputMode.take()?.let { return applyAudioOutputModeLocked(it) }
        if (audioPresetReconciledRead == read) return false // no fresh receipt; never infer success from state
        audioPresetReconciledRead = read
        return applySessionAudioPresetLocked(sessionAudioPreset.wanted)
    }

    private fun publishSessionAudioPresetLocked() {
        if (!released.get()) _state.update { it.copy(sessionAudioPreset = sessionAudioPreset.state) }
    }

    /// Re-read `stremiox.hdrToneMapMode` and apply the SDR-force (or HDR-passthrough) target-trc/target-prim
    /// live, so an in-player mode switch takes effect on the current frame. Mirrors Apple `setVideoSize`-style
    /// live property application for the tone-map decision.
    override fun applyHdrToneMap() {
        for ((name, value) in MpvConfig.hdrOutputOptions(
            com.vortx.android.player.extras.HdrToneMapSetting.forceSDR(appContext),
        )) {
            mpv.setPropertyString(name, value)
        }
    }

    /// The container's chapters, read from mpv's `chapter-list` (count + per-index title/time). Empty when
    /// the file carries no chapters. Mirrors Apple `chapters()`.
    override fun chapters(): List<PlayerChapter> {
        val count = mpv.getPropertyInt(PROP_CHAPTER_COUNT) ?: return emptyList()
        val out = ArrayList<PlayerChapter>(count)
        for (i in 0 until count) {
            val timeSec = mpv.getPropertyDouble("chapter-list/$i/time") ?: continue
            val title = mpv.getPropertyString("chapter-list/$i/title")?.takeIf { it.isNotEmpty() }
                ?: "Chapter ${i + 1}"
            out += PlayerChapter(title = title, startMs = (timeSec * 1000).toLong().coerceAtLeast(0L))
        }
        return out
    }

    /// A label -> value list of live playback stats read off mpv properties (the Android analogue of Apple
    /// `playbackStats()`). Absent/blank properties are dropped so the overlay shows only what mpv knows.
    override fun playbackStats(): List<Pair<String, String>> {
        val stats = mutableListOf<Pair<String, String>>()
        val w = mpv.getPropertyInt("video-params/w") ?: mpv.getPropertyInt("width")
        val h = mpv.getPropertyInt("video-params/h") ?: mpv.getPropertyInt("height")
        if (w != null && h != null && w > 0 && h > 0) stats += "Resolution" to "${w}x$h"
        mpv.getPropertyString("video-codec")?.takeIf { it.isNotEmpty() }?.let { stats += "Video codec" to it }
        mpv.getPropertyString("hwdec-current")?.takeIf { it.isNotEmpty() && it != "no" }
            ?.let { stats += "Hardware decode" to it }
        mpv.getPropertyDouble("container-fps")?.takeIf { it > 0 }
            ?.let { stats += "Frame rate" to String.format("%.3f fps", it) }
        mpv.getPropertyString("audio-codec")?.takeIf { it.isNotEmpty() }?.let { stats += "Audio codec" to it }
        if (isMpvPcmInput(mpv.getPropertyString("audio-params/format"))) {
            mpv.getPropertyString("audio-params/hr-channels")?.takeIf { it.isNotEmpty() }
                ?.let { stats += "Channels" to it }
        }
        mpv.getPropertyString(PROP_CURRENT_AO)?.takeIf { it.isNotBlank() && it != "null" }
            ?.let { stats += "Audio output" to it }
        // Performance rows (the on-screen equivalent of a stats overlay): how many decoded frames mpv had to
        // drop to keep sync, and how many seconds of forward buffer the demuxer is holding ahead of the
        // playhead. Both surface a struggling device or a starving link at a glance. Mirrors the Apple
        // player's frame-drop / cache readout.
        mpv.getPropertyInt("frame-drop-count")?.takeIf { it >= 0 }
            ?.let { stats += "Dropped frames" to it.toString() }
        mpv.getPropertyDouble("demuxer-cache-duration")?.takeIf { it >= 0 }
            ?.let { stats += "Buffer ahead" to String.format("%.1fs", it) }
        return stats
    }

    override fun openPlaybackMeter(): PlaybackMeter {
        val initial = _state.value
        var entry: MpvMetadataLoadIdentity.Read? = null
        return PlaybackMeter(read = {
            withContext(Dispatchers.IO) {
                val read = synchronized(subtitleGenerationGate) {
                    if (released.get() || originalPlaybackOwner?.isActive != true) return@withContext null
                    metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID())
                } ?: return@withContext null
                if (entry != null && entry != read) return@withContext null
                entry = read
                readMpvMeter(initial, active = {
                    synchronized(subtitleGenerationGate) {
                        val now = _state.value
                        !released.get() && originalPlaybackOwner?.isActive == true && !now.seekPending &&
                            initial.seekRevision == now.seekRevision && initial.matchesPlaybackInfo(now) &&
                            metadataLoadIdentity.accepts(read, subtitleLoadGeneration.get(), currentPlayingEntryID())
                    }
                }, mpv::getPropertyString, mpv::getPropertyInt, mpv::getPropertyDouble)
            }
        })
    }

    override suspend fun readPlaybackInfo(): List<Pair<String, String>>? = withContext(Dispatchers.IO) {
        val state = _state.value
        val read = synchronized(subtitleGenerationGate) {
            if (released.get() || originalPlaybackOwner?.isActive != true) return@withContext null
            metadataLoadIdentity.capture(subtitleLoadGeneration.get(), currentPlayingEntryID())
        } ?: return@withContext null
        readMpvPlaybackInfo(state, active = {
            synchronized(subtitleGenerationGate) {
                !released.get() && originalPlaybackOwner?.isActive == true && state.matchesPlaybackInfo(_state.value) &&
                    metadataLoadIdentity.accepts(read, subtitleLoadGeneration.get(), currentPlayingEntryID())
            }
        }, mpv::getPropertyString, mpv::getPropertyInt, mpv::getPropertyDouble)
    }

    /// Only the two size reads the binge quality check needs. Every native read is leased by the seam's handle
    /// gate, so a read racing [release] returns null instead of touching a destroyed handle.
    override fun decodedVideoSize(): Pair<Int, Int>? {
        val w = mpv.getPropertyInt("video-params/w") ?: mpv.getPropertyInt("width") ?: return null
        val h = mpv.getPropertyInt("video-params/h") ?: mpv.getPropertyInt("height") ?: return null
        return if (w > 0 && h > 0) w to h else null
    }

    /// Each mpv property read is a synchronous native call; keep the first-frame poll off the main thread.
    override val decodedSizeDispatcher: CoroutineDispatcher get() = Dispatchers.IO

    /// Source frame rate + pixel size for the Match-Frame-Rate display switch, from mpv's demuxer
    /// properties. Null until the container rate is known (a beat after the first frames), which is the
    /// signal [com.vortx.android.player.AfrController] polls for. Thread-safe: mpv property reads are.
    override fun videoFrameProfile(): com.vortx.android.player.VideoFrameProfile? {
        val fps = mpv.getPropertyDouble("container-fps")?.takeIf { it > 0 } ?: return null
        val w = (mpv.getPropertyInt("video-params/w") ?: mpv.getPropertyInt("width") ?: 0).coerceAtLeast(0)
        val h = (mpv.getPropertyInt("video-params/h") ?: mpv.getPropertyInt("height") ?: 0).coerceAtLeast(0)
        return com.vortx.android.player.VideoFrameProfile(fps, w, h)
    }

    /** WHY audit 05.4: per-load sizing alone cannot react to Android runtime pressure. Shed exactly one
     * DeviceMemoryTier rung per file, then restore once after sustained healthy playback. */
    @Synchronized
    override fun onTrimMemory(level: Int) {
        if (memoryShedConsumed) return
        val normal = normalReadAheadBytes ?: return
        val target = AdaptiveTuning.oneStepDownReadAheadBytes(appContext, normal)
        if (target >= normal) return

        memoryShedConsumed = true
        memoryShedActive = true
        memoryShedPositionMs = _state.value.positionMs
        activeReadAheadBytes = target
        if (!pausedCacheClamped) applyReadAheadCap(target)
        Log.i(TAG, "memory pressure level=$level shed read-ahead to ${target / BYTES_PER_MIB}MiB")
        memoryRecoveryJob = runtimePolicyScope.launch { awaitHealthyPlaybackAndRecover() }
    }

    private suspend fun awaitHealthyPlaybackAndRecover() {
        var healthyMs = 0L
        var progressed = false
        while (runtimePolicyScope.isActive) {
            delay(MEMORY_RECOVERY_SAMPLE_MS)
            val state = _state.value
            if (state.positionMs > memoryShedPositionMs) progressed = true
            val healthy = progressed && !state.isPaused && !state.isBuffering &&
                !state.hasError && !state.hasEnded
            healthyMs = if (healthy) healthyMs + MEMORY_RECOVERY_SAMPLE_MS else 0L
            if (healthyMs >= MEMORY_RECOVERY_HEALTHY_MS) {
                restoreMemoryShedOnce()
                return
            }
        }
    }

    @Synchronized
    private fun restoreMemoryShedOnce() {
        if (!memoryShedActive) return
        val normal = normalReadAheadBytes ?: return
        memoryShedActive = false
        activeReadAheadBytes = normal
        if (!pausedCacheClamped) applyReadAheadCap(normal)
        Log.i(TAG, "memory pressure recovery restored read-ahead to ${normal / BYTES_PER_MIB}MiB")
    }

    override fun onEnterBackground() {
        videoInBackground = true
        videoStartupProbe.retire()
        // Drop video decode off-screen either way (matches Apple enterBackground: `vid=no`), which saves
        // power while backgrounded. Pause the audio too ONLY when "keep playing in the background" is off.
        val pauseInBackground = !com.vortx.android.player.extras.KeepPlayingBackgroundSetting.isEnabled(appContext)
        if (pauseInBackground) pause()
        mpv.setPropertyString(PROP_VID, "no")
        synchronized(subtitleGenerationGate) {
            _state.update { it.copy(metadata = it.metadata.copy(dolbyVision = null)) }
        }
    }

    override fun onEnterForeground() {
        mpv.setPropertyString(PROP_VID, "auto")
        synchronized(subtitleGenerationGate) {
            if (videoInBackground) {
                startupSample = null
                startupSampleBudget.resumeForeground()
                videoInBackground = false
            }
        }
    }

    /// Grab the current frame as JPEG, downscaled to at most [maxWidth] wide. The libmpv half of the
    /// community-trickplay capture pipeline; mirrors the INTENT of Apple's Metal-blit
    /// `MPVMetalViewController.captureFrameJPEGData`, by a necessarily different mechanism.
    ///
    /// MECHANISM, and why it is not the Apple one. Apple blits mpv's rendered Metal texture straight out
    /// of the VO. The Android JNI seam offers no equivalent: [MPVLib.command] returns Unit (it wraps
    /// `mpv_command`, not `mpv_command_ret`), so mpv's `screenshot-raw` -- the only command that hands
    /// pixel data BACK to the caller -- cannot deliver its `mpv_node` result through this artifact. The
    /// reachable route is therefore `screenshot-to-file`, which writes the frame to a path we choose and
    /// we then read back. Flag `video` takes the decoded video frame WITHOUT OSD or subtitles, which is
    /// exactly what a scrub thumbnail wants (subtitles burned into a shared community sheet would be a
    /// bug, since the pool is language-agnostic).
    ///
    /// SAFETY GATE. [MpvConfig.HWDEC] is plain
    /// `mediacodec` (surface-direct), deliberately NOT `mediacodec-copy`, because the direct path is what
    /// carries HDR/DV to the panel. Surface-direct mediacodec hands decoded frames to the Android Surface
    /// without staging them in CPU-addressable memory. Entering mpv's synchronous screenshot command on
    /// that path is driver-dependent and can terminate the process rather than return an error. The guard
    /// below therefore permits only software or explicit copy-back decode. We do NOT switch normal playback
    /// to `mediacodec-copy`: that would trade the DV mandate for the preview mandate.
    ///
    /// Fail-soft on every step; never throws. The temp file is always cleaned up.
    override suspend fun captureFrameJpeg(maxWidth: Int): ByteArray? = withContext(Dispatchers.IO) {
        if (!canSafelyCaptureMpvFrame(mpv.getPropertyString(PROP_HWDEC_CURRENT))) {
            return@withContext null
        }
        // Write into the app cache dir: mpv needs a real filesystem path it can open for writing, and the
        // frame is transient (it is re-encoded below and the file is deleted in the same call).
        val file = File(appContext.cacheDir, "vortx-tp-grab-${UUID.randomUUID()}.jpg")
        try {
            // mpv guesses the encoder from the extension (.jpg -> JPEG), so pin the quality knob first.
            // This is the full-resolution intermediate; the real downscale happens on decode below.
            mpv.setPropertyString(PROP_SCREENSHOT_JPEG_QUALITY, SCREENSHOT_INTERMEDIATE_QUALITY)
            // argv form (never a joined string) so a path containing mpv's list/escape chars stays one
            // argument, the same reason `loadfile` above uses the array form.
            mpv.command(arrayOf("screenshot-to-file", file.absolutePath, "video"))
            // `command` wraps the synchronous `mpv_command`, but it returns Unit so mpv's status code is
            // not observable here: the file's own existence + size IS the success signal. A VO that never
            // serviced the grab (or a surface-direct frame mpv could not read) leaves no file, or an empty
            // one -> null, and the caller simply skips this capture tick.
            if (!file.exists() || file.length() !in 1L..16L * 1024 * 1024) return@withContext null
            currentCoroutineContext().ensureActive()

            // Decode DOWNSCALED. inSampleSize keeps a 4K grab from ever being fully realised in memory:
            // this runs on a jetsam-bound device alongside mpv's own decode buffers, so a full-size ARGB
            // bitmap (4K = ~33 MB) is exactly the allocation to avoid. Two passes: bounds-only to learn
            // the real size, then a subsampled decode.
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.absolutePath, bounds)
            val srcWidth = bounds.outWidth
            if (srcWidth !in 1..16_384 || bounds.outHeight !in 1..16_384 ||
                srcWidth.toLong() * bounds.outHeight > 64L * 1024 * 1024) return@withContext null
            val edge = maxOf(srcWidth, bounds.outHeight)
            val opts = BitmapFactory.Options().apply {
                inSampleSize = sampleSizeFor(edge, maxWidth)
            }
            val decoded = BitmapFactory.decodeFile(file.absolutePath, opts) ?: return@withContext null

            // inSampleSize only halves, so the subsampled bitmap is >= maxWidth; scale the remainder
            // exactly. Never upscale a frame that is already narrower than maxWidth.
            val decodedEdge = maxOf(decoded.width, decoded.height)
            val scaled = if (decodedEdge > maxWidth) {
                fun shrink(dimension: Int) = (dimension.toDouble() * maxWidth / decodedEdge).toInt().coerceAtLeast(1)
                Bitmap.createScaledBitmap(decoded, shrink(decoded.width), shrink(decoded.height), true)
                    .also { if (it !== decoded) decoded.recycle() }
            } else {
                decoded
            }

            val out = ByteArrayOutputStream()
            val ok = scaled.compress(Bitmap.CompressFormat.JPEG, CAPTURE_JPEG_QUALITY, out)
            scaled.recycle()
            if (ok) out.toByteArray() else null
        } catch (_: IOException) {
            null
        } finally {
            runCatching { file.delete() }
        }
    }

    /// Largest power-of-two subsample that still leaves the frame at least [maxWidth] wide, so the exact
    /// scale afterwards only ever shrinks. Mirrors the standard Android decode-bounds idiom.
    private fun sampleSizeFor(srcWidth: Int, maxWidth: Int): Int {
        if (maxWidth <= 0) return 1
        var sample = 1
        while (srcWidth / (sample * 2) >= maxWidth) sample *= 2
        return sample
    }

    /**
     * Verify that an audio-bearing file opened a real AO. One failure gets a decoded-stereo reopen;
     * a second failure enters the normal bad-source path instead of leaving a silent video running.
     */
    private fun scheduleAudioOutputHealthCheck(replaceExisting: Boolean = false) {
        val generation = subtitleLoadGeneration.get()
        synchronized(audioHealthLock) {
            if (released.get() || audioFileLoadedGeneration != generation) return
            if (audioHealthJob?.isActive == true) {
                if (!replaceExisting) return
            }
            audioHealthJob = runtimePolicyScope.launchMpvAudioCheck(
                audioHealthJob, failureCoordinator, ::applyFailureResolution,
            ) { opportunity -> verifyAudioOutput(generation, opportunity) }
        }
    }

    private suspend fun verifyAudioOutput(generation: Long, opportunity: Long) {
        var fallbackReason: EngineFallbackReason? = null
        try {
            delay(AUDIO_OUTPUT_SETTLE_MS)
            if (!audioOutputCheckActive(generation)) return

            var trackListAction = audioTrackListHealthAction(generation, timedOut = false)
            if (trackListAction == MpvAudioTrackListHealthAction.PENDING_TRACK_LIST) {
                delay(AUDIO_TRACK_LIST_WAIT_MS)
                if (!audioOutputCheckActive(generation)) return
                // The property notification may have been unavailable or malformed. Re-read once,
                // without replacing/cancelling the health job that owns this bounded opportunity.
                refreshTracks(rearmHealth = false)
                if (!audioOutputCheckActive(generation)) return
                trackListAction = audioTrackListHealthAction(generation, timedOut = true)
            }
            if (trackListAction == MpvAudioTrackListHealthAction.UNAVAILABLE) {
                fallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED
                return
            }
            if (trackListAction != MpvAudioTrackListHealthAction.CHECK_AUDIO_OUTPUT) return

            val initialAction = mpvAudioOutputHealthAction(
                hasAudioTrack = true,
                currentAo = mpv.getPropertyString(PROP_CURRENT_AO),
                outputChannelCount = mpv.getPropertyInt(PROP_AUDIO_OUTPUT_CHANNEL_COUNT),
                recoveryAttempted = audioRecoveryAttempted,
            )
            if (initialAction == MpvAudioOutputHealthAction.NONE) return
            if (initialAction == MpvAudioOutputHealthAction.FAIL_SOURCE) {
                fallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED
                return
            }

            synchronized(audioHealthLock) {
                if (!audioOutputCheckActive(generation) || audioRecoveryAttempted) return
                audioRecoveryAttempted = true
            }
            Log.w(TAG, "libmpv opened no audio output; retrying decoded stereo")
            for ((name, value) in safeMpvAudioRecoveryProperties()) {
                if (!audioOutputCheckActive(generation)) return
                mpv.setPropertyString(name, value)
            }

            delay(AUDIO_OUTPUT_RECOVERY_MS)
            if (!audioOutputCheckActive(generation)) return
            if (audioTrackListHealthAction(generation, timedOut = true) !=
                MpvAudioTrackListHealthAction.CHECK_AUDIO_OUTPUT
            ) return
            val recoveredAction = mpvAudioOutputHealthAction(
                hasAudioTrack = true,
                currentAo = mpv.getPropertyString(PROP_CURRENT_AO),
                outputChannelCount = mpv.getPropertyInt(PROP_AUDIO_OUTPUT_CHANNEL_COUNT),
                recoveryAttempted = true,
            )
            if (recoveredAction == MpvAudioOutputHealthAction.FAIL_SOURCE) {
                fallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED
            }
        } finally {
            applyFailureResolution(
                failureCoordinator.completeOpportunity(opportunity, fallbackReason),
            )
        }
    }

    private fun audioOutputCheckActive(generation: Long): Boolean {
        val state = _state.value
        return !released.get() && subtitleLoadGeneration.get() == generation &&
            audioFileLoadedGeneration == generation && !failureCoordinator.audioChecksRetired &&
            !state.hasError && !state.hasEnded
    }

    private fun audioTrackListHealthAction(
        generation: Long,
        timedOut: Boolean,
    ): MpvAudioTrackListHealthAction = synchronized(audioHealthLock) {
        val observed = audioTrackListObservedGeneration == generation
        mpvAudioTrackListHealthAction(
            trackListObserved = observed,
            hasAudioTrack = observed && audioTrackListHasAudio,
            timedOut = timedOut,
        )
    }

    override fun release() {
        var retireAlignment: (() -> Unit)? = null
        synchronized(subtitleGenerationGate) {
            // Retirement and load-owned publication share one monitor. A callback cannot pass a final
            // released check then publish after a concurrent release has claimed this instance.
            if (!released.compareAndSet(false, true)) return
            delayOnLoad = null
            sceneSound.release()
            downloadedCaptions.sceneMask.value = null
            videoStartupProbe.retire()
            retireAlignment = automaticSubtitleAlignment.takeRetirement()
            subtitleSelections.retire()
            downloadClock = null
            downloadedCaptions.clear()
            subtitleRetirements.retire()
            subtitleLoadGeneration.incrementAndGet()
            metadataLoadIdentity.retire()
            timingGate.reset()
            referenceRetention.load(null)
            resetMotionSamples()
            sessionAudioPreset.reset()
            pendingAudioOutputMode.clear()
            audioPresetReconciledRead = null
            _state.update { it.copy(metadata = com.vortx.android.player.PlaybackMetadata(),
                sessionAudioPreset = sessionAudioPreset.state, startupEvidence = PlaybackStartupEvidence.UNAVAILABLE) }
        }
        retireAlignment?.invoke()
        // Retire every held terminal/opportunity before cancellation. A cancelled audio-health coroutine
        // runs its `finally` and may complete its old opportunity immediately; after reset that completion
        // is a no-op instead of publishing an EOF/error while teardown owns the player.
        terminalGate.release()
        failureCoordinator.reset()
        synchronized(audioHealthLock) {
            audioHealthJob?.cancel()
            audioHealthJob = null
            audioFileLoadedGeneration = 0L
            audioTrackListObservedGeneration = 0L
            audioTrackListHasAudio = false
        }
        subtitleLoadScope.cancel()
        runtimePolicyScope.cancel()
        mpv.removeObserver(observer)
        // The core goes, and every started prefetch with it.
        synchronized(prefetchLock) {
            prefetchHandoff.reset()
            keptOpenPosition.reset()
            prefetchRecord = null
            prefetchVerdict = null
        }
        // Native destruction owns final cleanup of any still-attached surface. SurfaceHolder may deliver
        // surfaceDestroyed before or after this call; both paths are idempotent at the seam.
        // Retained subtitle files are deliberately collected only AFTER destroy returns successfully.
        // If native destruction throws, execution never reaches their unlink and native references win.
        mpv.destroy()
        val retiredFiles = synchronized(subtitleGenerationGate) {
            alignmentFiles.toList().also {
                alignmentFiles.clear()
                alignmentFileBytes = 0L
            }
        }
        retiredFiles.forEach { it.delete() }
        // A finished title must not leave a large on-disk cache behind (DiskCacheSetting's second owner
        // guardrail: the cache is wiped on a genuine playback exit). No-op when the disk cache is OFF.
        if (DiskCacheSetting.diskCacheEnabled(appContext)) {
            DiskCacheSetting.clearCache(appContext)
        }
    }

    /// Re-read `track-list` (a JSON array of track objects) and republish the audio + subtitle tracks.
    /// Called on file-loaded / video-reconfig / track-list change, mirroring the Apple track observer.
    private fun refreshTracks(rearmHealth: Boolean = true, metadataOnly: Boolean = false) {
        val generation = subtitleLoadGeneration.get()
        val metadataRead = synchronized(subtitleGenerationGate) {
            if (released.get() || subtitleLoadGeneration.get() != generation) null
            else metadataLoadIdentity.capture(generation, currentPlayingEntryID())
        }
        val selectedAudioID = mpv.getPropertyString("aid")?.toIntOrNull()
        val selectedVideoID = if (metadataRead != null) mpv.getPropertyString(PROP_VID)?.toIntOrNull() else null
        val snapshot = parseMpvTrackSnapshot(mpv.getPropertyString(PROP_TRACK_LIST), selectedVideoID)
            ?.presentingPrimarySubtitle(mpv.getPropertyInt(PROP_SID), mpv.getPropertyString(PROP_SUB_VISIBILITY) != "no")
            ?.hidingMountedVariants(subtitleMounts.ledger)
            ?: run {
            synchronized(subtitleGenerationGate) {
                if (!released.get() && subtitleLoadGeneration.get() == generation) {
                    _state.update { it.copy(metadata = com.vortx.android.player.PlaybackMetadata()) }
                }
            }
            return
        }
        synchronized(subtitleGenerationGate) {
            if (released.get() || subtitleLoadGeneration.get() != generation) return
            val selected = snapshot.audio.singleOrNull { it.selected && it.id == selectedAudioID }
            val observed = if (metadataRead == null) com.vortx.android.player.PlaybackMetadata()
                else com.vortx.android.player.PlaybackMetadata(
                width = mpv.getPropertyInt("video-params/w") ?: 0,
                height = mpv.getPropertyInt("video-params/h") ?: 0,
                dynamicRange = com.vortx.android.player.PlaybackMetadata.mpvRange(
                    mpv.getPropertyString("video-params/gamma")),
                filterOutputRange = mpv.getPropertyString("video-out-params/gamma")?.let {
                    com.vortx.android.player.PlaybackMetadata.mpvRange(it)
                },
                audioSelected = selected != null, audioLanguage = selected?.lang, audioTrackId = selected?.id,
                audioCodec = if (selected != null) mpv.getPropertyString("audio-codec-name") else null,
                audioChannels = if (selected != null)
                    mpvDecodedAudioChannels(mpv::getPropertyString, mpv::getPropertyInt) else 0,
                dolbyVision = snapshot.dolbyVision?.takeIf {
                    selectedVideoID == mpv.getPropertyString(PROP_VID)?.toIntOrNull()
                })
            val admitted = if (metadataRead != null && metadataLoadIdentity.accepts(
                    metadataRead, generation, currentPlayingEntryID())) {
                videoStartupProbe.tracks(generation, snapshot.selectedH264)
                observed
            } else com.vortx.android.player.PlaybackMetadata()
            // Selection can change between independent libmpv property reads. Retain video facts but
            // omit audio rather than combine the old language with the new track's codec/channels.
            val metadata = if (selectedAudioID == mpv.getPropertyString("aid")?.toIntOrNull()) admitted
                else admitted.copy(audioSelected = false, audioLanguage = null, audioTrackId = null,
                    audioCodec = null, audioChannels = 0)
            _state.update {
                if (metadataOnly) it.copy(metadata = metadata)
                else it.copy(audioTracks = snapshot.audio, subtitleTracks = snapshot.subtitles, metadata = metadata)
            }
            if (!metadataOnly) trackListUpdated(snapshot.audio.isNotEmpty(), rearmHealth)
        }
    }

    /** Bounded and callback-triggered. Configured output plus advancing clock is not a pixel receipt. */
    private fun sampleStartupPresentation() = synchronized(subtitleGenerationGate) {
        val state = _state.value
        if (released.get() || state.startupEvidence != PlaybackStartupEvidence.AWAITING ||
            !startupSampleBudget.take(SystemClock.elapsedRealtime(), playing = !state.isPaused && !state.isBuffering,
                background = videoInBackground))
            return@synchronized
        val generation = subtitleLoadGeneration.get()
        val read = metadataLoadIdentity.capture(generation, currentPlayingEntryID())
        val sample = withAdmittedStartupRead(read,
            accepts = { !released.get() && metadataLoadIdentity.accepts(it, subtitleLoadGeneration.get(), currentPlayingEntryID()) },
            sample = ::readStartupSample) ?: run { startupSample = null; return@synchronized }
        if (released.get() || videoInBackground) { startupSample = null; return@synchronized }
        val previous = startupSample?.takeIf { it.first == read }?.second
        startupSample = requireNotNull(read) to sample
        val evidence = mpvStartupEvidence(previous, sample, startupSampleBudget.intervalMs) ?: return@synchronized
        _state.update {
            if (released.get() || !metadataLoadIdentity.accepts(read, subtitleLoadGeneration.get(), currentPlayingEntryID())) it
            else it.copy(startupEvidence = settledStartupEvidence(it.startupEvidence, evidence))
        }
    }

    /** Unlike the Chrome parser, unknown types/IDs/selection cannot become an authoritative no-video list. */
    private fun readStartupSample(): MpvStartupSample? {
        val aid = mpv.getPropertyString("aid") ?: return null
        val vid = mpv.getPropertyString("vid") ?: return null
        val audioID = aid.toIntOrNull()
        val videoID = vid.toIntOrNull()
        var hasVideo = false
        var selectedVideo = false
        var selectedAudio = false
        try {
            val raw = mpv.getPropertyString(PROP_TRACK_LIST) ?: return null
            if (raw.length > 256 * 1024) return null
            val tracks = JSONArray(raw)
            if (tracks.length() > 1024) return null
            for (index in 0 until tracks.length()) {
                val track = tracks.getJSONObject(index)
                val type = track.opt("type") as? String ?: return null
                if (type != "audio" && type != "video" && type != "sub") return null
                val rawID = track.opt("id") as? Number ?: return null
                val id = rawID.toLong()
                if (id !in 0..Int.MAX_VALUE.toLong() || rawID.toDouble() != id.toDouble()) return null
                val selected = when (val raw = track.opt("selected")) {
                    null -> false
                    is Boolean -> raw
                    else -> return null
                }
                if (type == "video") {
                    hasVideo = true
                    if (selected && id != videoID?.toLong()) return null
                    selectedVideo = selectedVideo || selected
                }
                if (type == "audio" && selected) {
                    if (id != audioID?.toLong()) return null
                    selectedAudio = true
                }
            }
        } catch (_: JSONException) { return null }
        fun flag(name: String): Boolean? = when (mpv.getPropertyString(name)) {
            "yes" -> true
            "no" -> false
            else -> null
        }
        val clock = mpv.getPropertyDouble(PROP_TIME_POS) ?: return null
        val audioClock = mpv.getPropertyDouble("audio-pts")
        if (flag(PROP_PAUSE) != false) return null
        val seeking = flag("seeking") ?: return null
        val cache = flag(PROP_PAUSED_FOR_CACHE) ?: return null
        val width = mpv.getPropertyInt("video-out-params/w") ?: 0
        val height = mpv.getPropertyInt("video-out-params/h") ?: 0
        if (aid != mpv.getPropertyString("aid") || vid != mpv.getPropertyString("vid")) return null
        return MpvStartupSample(clock, audioClock, hasVideo, selectedVideo, selectedAudio, width, height, seeking, cache)
    }

    /** Keep INT64 identity intact; getPropertyInt narrows through JNI jint. No path/URL inference. */
    private fun currentPlayingEntryID(): Long? {
        val index = mpv.getPropertyString("playlist-playing-pos")?.toIntOrNull()
            ?.takeIf { it >= 0 } ?: return null
        return mpv.getPropertyString("playlist/$index/id")?.toLongOrNull()?.takeIf { it >= 0L }
    }

    /**
     * A valid track-list read is the boundary between "not available yet" and a real no-audio file.
     * Only the first audio-bearing transition rearms health work, preventing repeated property changes
     * from creating recovery loops. The generation fence drops a late old-source notification.
     */
    private fun trackListUpdated(hasAudioTrack: Boolean, rearmHealth: Boolean = true) {
        val generation = subtitleLoadGeneration.get()
        val shouldRearm = synchronized(audioHealthLock) {
            if (released.get() || audioFileLoadedGeneration != generation) return
            val firstObservation = audioTrackListObservedGeneration != generation
            val hadAudioTrack = audioTrackListHasAudio
            val rearm = shouldRearmMpvAudioHealthForTrackList(
                loadedGeneration = audioFileLoadedGeneration,
                callbackGeneration = generation,
                trackListPreviouslyObserved = !firstObservation,
                trackListPreviouslyHadAudio = hadAudioTrack,
                hasAudioTrack = hasAudioTrack,
            )
            audioTrackListObservedGeneration = generation
            audioTrackListHasAudio = audioTrackListHasAudio || hasAudioTrack
            rearm
        }
        // An empty first snapshot resolves the pending state in the existing bounded check. A later
        // audio-bearing update must rearm, even if that bounded check already accepted no audio.
        if (shouldRearm && rearmHealth) scheduleAudioOutputHealthCheck(replaceExisting = true)
    }

    @Composable
    override fun VideoSurface(modifier: Modifier, emberArgb: Int, scaleMode: VideoScaleMode) {
        // Host a SurfaceView; attach the Surface to mpv on surfaceCreated, detach on destroyed. This is
        // the Android analogue of Apple pinning the Metal layer as mpv's wid.
        AndroidView(
            modifier = modifier,
            factory = { ctx ->
                SurfaceView(ctx).apply {
                    // Hold the screen awake while the surface is attached (keep-screen-on during playback).
                    keepScreenOn = true
                    holder.addCallback(object : SurfaceHolder.Callback {
                        override fun surfaceCreated(holder: SurfaceHolder) {
                            val opportunity = failureCoordinator.beginOpportunity()
                            val reason = attachMpvSurfaceOrFallback { mpv.attachSurface(holder.surface) }
                            applyFailureResolution(
                                failureCoordinator.completeOpportunity(opportunity, reason),
                            )
                        }

                        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                            // mpv does NOT read dimensions off the attached Surface: its Android GL
                            // context sizes the render viewport from the `android-surface-size`
                            // property (the mpv-android/jdtech contract). The framework guarantees this
                            // callback fires at least once after surfaceCreated with the real size, and
                            // again on every resize (the portrait<->landscape rotation). Without this
                            // write mpv keeps a stale/zero viewport and the frame renders at the wrong
                            // aspect; this IS the aspect-ratio fix, not an optimization.
                            mpv.setPropertyString(PROP_ANDROID_SURFACE_SIZE, "${width}x$height")
                            if (width > 0 && height > 0 && captionPortrait != (height > width)) {
                                captionPortrait = height > width
                                placeCaptionPair(SubtitleStyle.current(appContext))
                            }
                        }

                        override fun surfaceDestroyed(holder: SurfaceHolder) {
                            videoStartupProbe.retire()
                            runCatching { mpv.detachSurface() }
                        }
                    })
                }
            },
            // Aspect / zoom / stretch: FIT keeps the whole frame (keepaspect on, panscan 0), ZOOM crops to
            // fill keeping aspect (panscan 1), STRETCH distorts to fill (keepaspect off). Re-applied on
            // recompose so the chrome's aspect sheet takes effect without rebuilding the surface.
            update = {
                when (scaleMode) {
                    VideoScaleMode.STRETCH -> {
                        mpv.setPropertyString(PROP_KEEPASPECT, "no")
                        mpv.setPropertyString(PROP_PANSCAN, "0.0")
                    }
                    VideoScaleMode.ZOOM -> {
                        mpv.setPropertyString(PROP_KEEPASPECT, "yes")
                        mpv.setPropertyString(PROP_PANSCAN, "1.0")
                    }
                    VideoScaleMode.FIT -> {
                        mpv.setPropertyString(PROP_KEEPASPECT, "yes")
                        mpv.setPropertyString(PROP_PANSCAN, "0.0")
                    }
                }
            },
        )
        downloadedCaptions.Surface(modifier, scaleMode == VideoScaleMode.FIT, ::decodedVideoSize)
    }

    companion object {
        private const val TAG = "VortxMpvPlayer"
        private const val BYTES_PER_MIB = 1024L * 1024
        private const val PAUSED_CACHE_CLAMP_BYTES = 48L * BYTES_PER_MIB
        private const val PAUSED_CACHE_CLAMP_GRACE_MS = 10_000L
        private const val MEMORY_RECOVERY_HEALTHY_MS = 30_000L
        private const val MEMORY_RECOVERY_SAMPLE_MS = 1_000L
        private const val MAX_EXTERNAL_SUBTITLE_BYTES = 8L * BYTES_PER_MIB
        private const val MAX_RETAINED_SUBTITLE_FILES = SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES
        private const val MAX_RETAINED_SUBTITLE_BYTES = 32L * BYTES_PER_MIB
        private const val EXTERNAL_SUBTITLE_TIMEOUT_MS = 20_000
        private val SUBTITLE_EXTENSIONS = setOf("srt", "vtt", "ass", "ssa", "sub", "smi")

        // Matroska without a header length can report the newest buffered timestamp
        // as duration. A cut connection can also exhaust the cache before the last byte.
        internal fun readAheadDuration(sample: Double?, cacheTime: Double?,
                                       property: (String) -> String?): MpvDurationEvidence? {
            if (sample != null && (cacheTime == null || !cacheTime.isFinite() || cacheTime < 0.0 ||
                    kotlin.math.abs(cacheTime - sample) > 1.0)) return null
            if (property(PROP_FILE_FORMAT)?.substringBefore(',')?.trim()?.lowercase() !in
                setOf("matroska", "mkv", "webm")) return null
            if (sample != null && MpvDemuxerCacheState.atEof(property(PROP_DEMUXER_CACHE_STATE))) {
                val size = property("file-size")?.toLongOrNull()
                val offset = property("stream-pos")?.toLongOrNull()
                // The last packet can precede a short index, as in MpvMetadataLoadIdentity.
                if (size != null && size > 0L && offset != null && offset in (size - size / 1_000L)..size) return null
            }
            // A positive duration event may already have preceded FILE_LOADED.
            return MpvDurationEvidence().apply {
                noDeclaredLength()
                if (sample != null) observe((sample * 1000).toLong(), 0L)
            }
        }

        // Observed property names (Apple MPVMetalViewController parity).
        private const val PROP_TIME_POS = "time-pos"
        private const val PROP_DURATION = "duration"
        private const val PROP_PAUSE = "pause"
        private const val PROP_PAUSED_FOR_CACHE = "paused-for-cache"
        private const val PROP_DEMUXER_CACHE_TIME = "demuxer-cache-time"
        private const val PROP_FILE_FORMAT = "file-format"
        private const val PROP_DEMUXER_CACHE_STATE = "demuxer-cache-state"
        private const val PROP_TRACK_LIST = "track-list"

        // Runtime property names.
        private const val PROP_AID = "aid"
        private const val PROP_SID = "sid"
        private const val PROP_SUB_VISIBILITY = "sub-visibility"
        private const val PROP_EOF_REACHED = "eof-reached"
        /** The next episode's prefetch reads the demuxer cache state at most once a second while armed. */
        private const val PREFETCH_CACHE_SAMPLE_MS = 1_000L
        private const val PROP_SECONDARY_SID = "secondary-sid"
        private const val PROP_SUB_DELAY = "sub-delay"
        private const val PROP_AUDIO_DELAY = "audio-delay"
        private const val PROP_HWDEC = "hwdec"
        private const val PROP_HWDEC_CURRENT = "hwdec-current"
        private const val PROP_CURRENT_AO = "current-ao"
        private const val PROP_AUDIO_OUTPUT_CHANNEL_COUNT = "audio-out-params/channel-count"
        private const val PROP_VID = "vid"
        private const val PROP_SPEED = "speed"
        private const val PROP_PANSCAN = "panscan"
        private const val PROP_KEEPASPECT = "keepaspect"
        /// The Android GL context's viewport size, written on every surfaceChanged (mpv-android contract).
        private const val PROP_ANDROID_SURFACE_SIZE = "android-surface-size"
        private const val PROP_VOLUME = "volume"
        private const val PROP_MUTE = "mute"
        // Per-file User-Agent override (the trailer UA/URL lockstep); the base UA is a pre-init option.
        private const val PROP_USER_AGENT = "user-agent"
        private const val PROP_CHAPTER_COUNT = "chapter-list/count"
        private const val PROP_SCREENSHOT_JPEG_QUALITY = "screenshot-jpeg-quality"
        private const val OPT_HTTP_HEADER_FIELDS = "http-header-fields"
        private const val OPT_DEMUXER_MAX_BYTES = "demuxer-max-bytes"
        private const val OPT_DEMUXER_MAX_BYTES_CACHE = "demuxer-max-bytes-cache"
        // Per-file adaptive read-ahead SECONDS + cache window on the capable remote path (the base values
        // are pre-init options in [MpvConfig]; these override them from the adaptive plan).
        private const val OPT_DEMUXER_READAHEAD_SECS = "demuxer-readahead-secs"
        private const val OPT_CACHE_SECS = "cache-secs"

        /// Quality of mpv's full-resolution INTERMEDIATE grab. High on purpose: it is re-encoded below at
        /// [CAPTURE_JPEG_QUALITY] after downscaling, and compressing twice at the final quality would
        /// stack artifacts. The file is deleted in the same call, so its size never matters on disk.
        private const val SCREENSHOT_INTERMEDIATE_QUALITY = "90"
        private const val AUDIO_OUTPUT_SETTLE_MS = 2_500L
        private const val AUDIO_TRACK_LIST_WAIT_MS = 2_500L
        private const val AUDIO_OUTPUT_RECOVERY_MS = 2_500L

        /// Final tile quality, 0.7 == Apple's `kCGImageDestinationLossyCompressionQuality: 0.7` on both of
        /// its capture paths. Kept identical so an Android-contributed tile matches an Apple one.
        private const val CAPTURE_JPEG_QUALITY = 70

        /// Resume admission bounds (Apple `resumeSeconds > 5, resumeSeconds < d - 10`): resume only past a
        /// 5s floor and clear of the last 10s, so a barely-started or all-but-finished title starts over.
        private const val RESUME_FLOOR_MS = 5_000L
        private const val RESUME_TAIL_GUARD_MS = 10_000L

        // Per-file read-ahead: local torrent/loopback vs remote debrid/CDN (mirrors Apple loadFile).
        // LOCAL stays a conservative flat cap (a torrent/loopback stream buffers in the streaming server's
        // own cache, so mpv's read-ahead is kept tight). The REMOTE path is now sized per load by the
        // adaptive tuner (device RAM tier + buffer intent + measured link), see
        // [com.vortx.android.player.tuning.AdaptiveTuning.mpvRemoteReadAheadBytes].
        private const val READ_AHEAD_LOCAL_BYTES = 96L * BYTES_PER_MIB

        /// Runtime HTTP-property writes for one file, in application order. The first two writes always clear
        /// the previous file's identity; later writes apply only this file's headers / trailer-bound UA.
        /// Kept pure and internal so hostile transition tests can prove a reused engine never carries stale
        /// network identity without constructing the native mpv handle.
        /// The URL libmpv opens: a prepared final URL only for a headerless link with no bound user agent (the
        /// probe that captured it sent exactly this engine's identity), else the add-on link.
        internal fun loadTarget(playable: Playable): String =
            playable.transportUrl?.takeIf {
                it.isNotBlank() && playable.headers.isEmpty() && playable.userAgent == null &&
                    NextVideoPlayback.permitsTransport(playable)
            }
                ?: playable.url

        /**
         * A prefetch opens with the request identity that is set while the playing file plays, so [next] may be
         * prefetched only when its own per-file writes would set exactly that identity.
         */
        internal fun prefetchRequestIdentityMatches(playing: Playable, next: Playable): Boolean =
            streamHttpPropertyWrites(playing) == streamHttpPropertyWrites(next)

        internal fun streamHttpPropertyWrites(playable: Playable): List<Pair<String, String>> = buildList {
            add(OPT_HTTP_HEADER_FIELDS to "")
            add(PROP_USER_AGENT to MpvConfig.USER_AGENT)
            if (playable.headers.isNotEmpty()) {
                val fields = playable.headers.entries.joinToString(",") { "${it.key}: ${it.value}" }
                add(OPT_HTTP_HEADER_FIELDS to fields)
            }
            playable.userAgent?.let { ua ->
                add(PROP_USER_AGENT to ua)
                // A client-resolved trailer's UA applies to both googlevideo legs. Do not also replay an
                // unrelated add-on header map against those URLs.
                add(OPT_HTTP_HEADER_FIELDS to "")
            }
        }

        /// Build an [MpvPlayer], applying config + init. Returns null if [MPVLib.create] has a recoverable
        /// native linkage or initialization failure, so [com.vortx.android.player.MpvEngineFactory]
        /// can fall back to ExoPlayer. Process-fatal failures and cancellation propagate.
        fun create(context: Context): MpvPlayer? {
            val appContext = context.applicationContext
            if (!MpvConfig.ensureSystemTrustStoreObserver(appContext)) return null
            val caBundlePath = MpvConfig.provisionSystemCaBundle(appContext) ?: return null
            val lib = recoverNativeFailure("native-create") {
                MPVLib.create(appContext)
            } ?: return null
            return recoverNativeFailure("mpv-init") {
                MpvPlayer(lib, appContext, caBundlePath)
            } ?: run {
                recoverNativeFailure("mpv-init") {
                    lib.destroy()
                    Unit
                }
                null
            }
        }
    }
}

internal fun <T> CoroutineScope.launchMpvAudioCheck(
    previous: Job?,
    coordinator: EngineFailureCoordinator<T>,
    publish: (EngineFailureResolution<T>) -> Unit,
    verify: suspend (Long) -> Unit,
): Job? {
    // Reserve before cancelling the old check. A late reconfigure cannot reopen a finished file.
    val opportunity = coordinator.beginAudioCheck() ?: return null
    previous?.cancel()
    val job = launch { if (!coordinator.audioChecksRetired) verify(opportunity) }
    job.invokeOnCompletion { cause ->
        // A cancelled launch can skip verifyAudioOutput's finally entirely. Once entered, its
        // verdict wins and completing that token again (also after a source reset) is a no-op.
        if (cause != null) {
            val resolution = coordinator.completeOpportunity(opportunity)
            if (resolution !== EngineFailureResolution.None) publish(resolution)
        }
    }
    return job
}

/** Before the first picture the native clock can still be zero. After a press, the pending
 * command takes precedence over the saved cursor. Only ordinary playing seeks stay relative. */
internal fun PlayerState.mpvAbsoluteSeekMs(milliseconds: Long, relative: Boolean, resumeMs: Long): Long? = when {
    !relative -> milliseconds
    seekPending && seekTargetMs != null -> followUpSeekMs(milliseconds)
    resumeMs > 0L -> boundedSeekBy(resumeMs, milliseconds, durationMs)
    else -> null
}

private data class EngineTerminalVerdict(
    val hasEnded: Boolean,
    val hasError: Boolean,
    val isBuffering: Boolean,
    val sourceGeneration: Long,
)

/** Fatal-aware surface attach seam: expected runtime failures demote; process-fatal failures propagate. */
internal fun attachMpvSurfaceOrFallback(attach: () -> Unit): EngineFallbackReason? {
    val attached = recoverNativeFailure("mpv-init") {
        attach()
        true
    } ?: false
    return if (attached) null else EngineFallbackReason.SURFACE_ATTACH_FAILED
}

/**
 * Sidecar-only HTTP admission and cache identity. This deliberately remains separate from mpv's stream
 * properties: a subtitle credential must never be replayed against the video URL or written to libmpv.
 */
internal object MpvExternalSubtitleTransport {
    const val MAX_REDIRECTS = 5
    private const val MAX_HEADER_COUNT = 32
    private const val MAX_HEADER_BYTES = 8 * 1024
    private val HEADER_TOKEN = Regex("[!#$%&'*+.^_`|~0-9A-Za-z-]+")
    private val FORBIDDEN_HEADERS = setOf(
        "host", "content-length", "transfer-encoding", "connection", "keep-alive", "te",
        "trailer", "upgrade", "proxy-authorization", "proxy-connection",
    )

    internal data class Request(
        val uri: URI,
        val headers: Map<String, String>,
    )

    fun normalizedTracks(playable: Playable): List<ExternalSubtitle> =
        normalizedExternalSubtitles(playable).distinct()

    /** Schemeless and file references are offline media, never candidates for the remote HTTP transport. */
    fun localFileFor(source: String): File? {
        val uri = runCatching { URI(source) }.getOrNull()
        return when {
            uri?.scheme == null -> File(source)
            uri.scheme.equals("file", ignoreCase = true) -> runCatching { File(uri) }.getOrNull()
            else -> null
        }
    }

    fun isContentUri(source: String): Boolean = runCatching { URI(source).scheme.equals("content", ignoreCase = true) }
        .getOrDefault(false)

    fun localCacheKey(source: String): String = MessageDigest.getInstance("SHA-256")
        .digest(source.toByteArray(Charsets.UTF_8))
        .joinToString("") { "%02x".format(it) }

    /** The public DNS result supplied to OkHttp is also the only address it may connect to. */
    fun protectedClient(timeoutMs: Long, dns: Dns = publicDns(timeoutMs)): OkHttpClient =
        OkHttpClient.Builder()
            .proxy(Proxy.NO_PROXY)
            .dns(dns)
            .followRedirects(false)
            .followSslRedirects(false)
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .callTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .build()

    /** Validate injected resolver answers too, so tests and future callers cannot bypass the DNS policy. */
    fun publicDns(
        timeoutMs: Long,
        resolver: (String) -> List<InetAddress> = PublicAddressPolicy::requirePublic,
    ): Dns = DeadlinePublicDns(timeoutMs) { host ->
        val addresses = resolver(host)
        if (addresses.isEmpty() || addresses.any(PublicAddressPolicy::isBlocked)) {
            throw UnknownHostException("Sidecar DNS returned a non-public address")
        }
        addresses
    }

    fun requestFor(subtitle: ExternalSubtitle): Request? {
        val uri = runCatching { URI(subtitle.url) }.getOrNull() ?: return null
        if (!CommunityJsUrlPolicy.isPublicHttpsUrl(subtitle.url) || uri.host.isNullOrBlank()) return null
        return Request(uri = uri, headers = sanitizeHeaders(subtitle.headers))
    }

    /** Only request identity headers that provider sidecars commonly require are admitted. */
    fun sanitizeHeaders(headers: Map<String, String>): Map<String, String> {
        if (headers.size > MAX_HEADER_COUNT) return emptyMap()
        var byteCount = 0
        val accepted = mutableListOf<Pair<String, String>>()
        for ((rawName, rawValue) in headers) {
            val name = rawName.trim()
            val value = rawValue.trim()
            val lowerName = name.lowercase()
            if (!HEADER_TOKEN.matches(name) || value.any(::isControl) || lowerName in FORBIDDEN_HEADERS) continue
            if (lowerName !in setOf("authorization", "referer", "user-agent") && !lowerName.startsWith("x-")) continue
            byteCount += name.toByteArray(Charsets.UTF_8).size + value.toByteArray(Charsets.UTF_8).size
            if (byteCount > MAX_HEADER_BYTES) return emptyMap()
            accepted += name to value
        }
        return accepted.sortedWith(compareBy<Pair<String, String>>({ it.first.lowercase() }, { it.second }))
            .toMap(LinkedHashMap())
    }

    fun cacheKey(request: Request): String {
        val digest = MessageDigest.getInstance("SHA-256")
        fun update(value: String) {
            val bytes = value.toByteArray(Charsets.UTF_8)
            digest.update(java.nio.ByteBuffer.allocate(Int.SIZE_BYTES).putInt(bytes.size).array())
            digest.update(bytes)
        }
        update(request.uri.toString())
        request.headers.entries.sortedWith(compareBy({ it.key.lowercase() }, { it.value })).forEach { (name, value) ->
            update(name)
            update(value)
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    fun redirectFor(current: Request, location: String?, hop: Int): Request? {
        if (hop >= MAX_REDIRECTS || location.isNullOrBlank() || location.any(::isControl)) return null
        val next = runCatching { current.uri.resolve(location) }.getOrNull() ?: return null
        if (!CommunityJsUrlPolicy.isPublicHttpsUrl(next.toString()) || next.host.isNullOrBlank()) return null
        return Request(
            uri = next,
            headers = if (sameOrigin(current.uri, next)) current.headers else emptyMap(),
        )
    }

    fun shouldMount(expectedGeneration: Long, currentGeneration: Long): Boolean =
        expectedGeneration == currentGeneration

    fun rethrowIfFatal(error: Throwable) {
        when (error) {
            is kotlinx.coroutines.CancellationException,
            is VirtualMachineError,
            is ThreadDeath -> throw error
        }
    }

    private fun sameOrigin(first: URI, second: URI): Boolean =
        first.scheme.equals(second.scheme, ignoreCase = true) &&
            first.host.equals(second.host, ignoreCase = true) &&
            effectivePort(first) == effectivePort(second)

    private fun effectivePort(uri: URI): Int = when {
        uri.port >= 0 -> uri.port
        uri.scheme.equals("https", ignoreCase = true) -> 443
        else -> -1
    }

    private fun isControl(character: Char): Boolean = character.code < 32 || character.code == 127
}

private suspend fun OkHttpClient.awaitResponse(request: Request, timeoutMs: Long): Response =
    suspendCancellableCoroutine { continuation ->
        val call = newCall(request)
        call.timeout().timeout(timeoutMs, TimeUnit.MILLISECONDS)
        val completed = AtomicBoolean(false)
        fun complete(result: Result<Response>) {
            if (completed.compareAndSet(false, true)) continuation.resumeWith(result)
        }
        continuation.invokeOnCancellation {
            completed.set(true)
            call.cancel()
        }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                complete(Result.failure(e))
            }

            override fun onResponse(call: Call, response: Response) {
                if (completed.compareAndSet(false, true)) {
                    // A cancellation may win after this callback receives ownership but before the
                    // suspended caller can enter its response.use block. Bind cleanup to resume itself
                    // so that race closes this exact response rather than leaking its socket/body.
                    continuation.resume(response) { _, delivered, _ -> delivered.close() }
                } else {
                    response.close()
                }
            }
        })
    }

/**
 * ContentResolver streams are provider-owned and can block outside coroutine cancellation. Keep that work
 * on one interruptible worker, then make cancellation and the cumulative deadline close the live stream.
 * Aborting also unlinks the temporary target immediately, so a hostile provider that ignores both close and
 * interrupt cannot leave a partial sidecar behind after the caller has timed out or moved on.
 */
internal suspend fun copyBoundedContentSubtitle(
    openInput: () -> InputStream?,
    target: File,
    maxBytes: Long,
    timeoutMs: Long,
): Boolean = suspendCancellableCoroutine { continuation ->
    val input = AtomicReference<InputStream?>()
    val future = AtomicReference<Future<*>?>()
    val completed = AtomicBoolean(false)
    val aborted = AtomicBoolean(false)
    val ioLock = Any()
    lateinit var deadline: ScheduledFuture<*>

    fun abort() {
        aborted.set(true)
        synchronized(ioLock) {
            runCatching { input.getAndSet(null)?.close() }
            target.delete()
        }
        future.get()?.cancel(true)
    }

    fun complete(result: Result<Boolean>): Boolean {
        if (completed.compareAndSet(false, true)) {
            deadline.cancel(false)
            continuation.resumeWith(result)
            return true
        }
        return false
    }

    continuation.invokeOnCancellation { abort() }
    deadline = CONTENT_COPY_DEADLINES.schedule(
        {
            if (completed.compareAndSet(false, true)) {
                abort()
                continuation.resumeWith(Result.failure(TimeoutException("content subtitle transfer exceeded deadline")))
            }
        },
        timeoutMs.coerceAtLeast(1L),
        TimeUnit.MILLISECONDS,
    )
    val worker = CONTENT_COPY_WORKER.submit {
        var success = false
        try {
            val opened = openInput() ?: run {
                complete(Result.success(false))
                return@submit
            }
            val output = synchronized(ioLock) {
                if (aborted.get()) {
                    runCatching { opened.close() }
                    null
                } else {
                    input.set(opened)
                    target.outputStream()
                }
            } ?: run {
                complete(Result.success(false))
                return@submit
            }
            opened.use { stream ->
                output.use outputUse@{ output ->
                    val buffer = ByteArray(16 * 1024)
                    var total = 0L
                    while (true) {
                        if (Thread.currentThread().isInterrupted) return@outputUse false
                        val read = stream.read(buffer)
                        if (read < 0) break
                        total += read
                        if (total > maxBytes) return@outputUse false
                        output.write(buffer, 0, read)
                    }
                    total > 0
                }
            }.also { success = it }
            complete(Result.success(success))
        } catch (error: Throwable) {
            complete(Result.failure(error))
        } finally {
            runCatching { input.getAndSet(null)?.close() }
            if (!success) target.delete()
        }
    }
    future.set(worker)
    if (aborted.get()) worker.cancel(true)
}

private val CONTENT_COPY_WORKER = Executors.newSingleThreadExecutor { runnable ->
    Thread(runnable, "vortx-content-subtitle-copy").apply { isDaemon = true }
}

private val CONTENT_COPY_DEADLINES = Executors.newSingleThreadScheduledExecutor { runnable ->
    Thread(runnable, "vortx-content-subtitle-deadline").apply { isDaemon = true }
}

internal fun requireMpvSecurityOption(name: String, result: Int) {
    check(result >= 0) {
        "required libmpv security option rejected: $name ($result)"
    }
}
