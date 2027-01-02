package com.vortx.android.player

import com.vortx.android.mediaserver.serverAccessEnded
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.serverPlaybackIssue
import com.vortx.android.mediaserver.serverSegmentReader
import com.vortx.android.mediaserver.ServerSegmentReader

import android.app.Activity
import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.engine.EpisodeAudioReceipt
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.acceptsEpisodeMain
import com.vortx.android.iptv.LivePlayerChannels
import com.vortx.android.ui.components.rememberLiveBackupAction
import com.vortx.android.ui.components.rememberLiveRecording
import com.vortx.android.iptv.isGuideChannel
import android.content.ActivityNotFoundException
import android.content.ComponentCallbacks2
import android.content.ContentResolver
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.provider.OpenableColumns
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent as AndroidKeyEvent
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.media3.common.util.UnstableApi
import com.vortx.android.BuildConfig
import com.vortx.android.party.PartyPlayerFrame
import com.vortx.android.party.WatchPartySidebar
import com.vortx.android.party.watchPartySidebar
import com.vortx.android.party.WatchPartyBeta
import com.vortx.android.party.WatchPartyButton
import com.vortx.android.party.WatchPartyChat
import com.vortx.android.party.WatchPartyClientSession
import com.vortx.android.party.WatchPartyOwnerStamp
import com.vortx.android.party.WatchPartyPanel
import com.vortx.android.party.WatchPartyPhone
import com.vortx.android.party.WatchPartyPlayer
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.party.WatchPartyWaiting
import com.vortx.android.party.partyProfileLifetime
import com.vortx.android.party.phoneSeekTarget
import com.vortx.android.party.WatchPartyWire
import com.vortx.android.party.partyPlaybackLabel
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.components.ReadRevision
import com.vortx.android.ui.components.ReadWindowHistory
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.cast.CastButton
import com.vortx.android.cast.CastEligibility
import com.vortx.android.cast.CastOverlay
import com.vortx.android.cast.CastRouteChooserSheet
import com.vortx.android.cast.castSeekStamp
import com.vortx.android.cast.rememberCastManager
import com.vortx.android.data.PlayerResourceReleaseGate
import com.vortx.android.downloads.DownloadedSeasonBoundaryRefreshFence
import com.vortx.android.downloads.isDownloadedPlaybackAdmissionCurrent
import com.vortx.android.downloads.refreshMountedDownloadSeasonBoundaries
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.trailer.ManualTrailerOffer
import com.vortx.android.trailer.manualTrailerDelivery
import com.vortx.android.trailer.refusedTrailerOffer
import com.vortx.android.trailer.shouldCloseFailedTrailer
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.forTitle
import com.vortx.android.moat.MoatConsent
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteMonitor
import com.vortx.android.player.extras.KeepPlayingBackgroundSetting
import com.vortx.android.player.subtitles.ReferenceOutcome
import com.vortx.android.player.subtitles.SubtitleAlignmentWork
import com.vortx.android.player.subtitles.SubtitleCandidateFallback
import com.vortx.android.player.subtitles.SubtitlePoolClient
import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleFileImport
import com.vortx.android.player.subtitles.isSeasonCaptionKey
import com.vortx.android.player.subtitles.SubtitleEarTool
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingRecord
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.TimedCue
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.player.subtitles.runAutomaticPooledSubtitleSelection
import com.vortx.android.player.subtitles.subtitlePoolPlaybackQuery
import com.vortx.android.player.warm.NextVideoPublication
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.singularity.SourceIndexLifecycle
import com.vortx.android.skip.AutoSkipCountdownDecision
import com.vortx.android.skip.AutoSkipCountdownPolicy
import com.vortx.android.skip.AutoSkipCountdownState
import com.vortx.android.skip.IntroPromptTiming
import com.vortx.android.skip.MpvChapter
import com.vortx.android.skip.TitleSkipChoices
import com.vortx.android.skip.TitleSkipPlan
import com.vortx.android.skip.plan
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipSegments
import com.vortx.android.skip.SkipTimeline
import com.vortx.android.skip.SkipTimestampService
import com.vortx.android.skip.mountedSkipIdentity
import com.vortx.android.skip.presentedAt
import com.vortx.android.trickplay.TrickplaySession
import com.vortx.android.ui.theme.vortxGlassProminent
import com.vortx.android.ui.theme.vortxPlayerGlass
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt
import kotlin.math.roundToLong

/// Fullscreen player. It no longer owns a specific engine: [PlayerEngineRouter] picks the engine for
/// this [playable] (libmpv PRIMARY, ExoPlayer for Dolby Vision / Atmos passthrough and as the fail-soft
/// fallback), and this screen drives whichever engine came back through the engine-agnostic
/// [PlayerEngine] seam. The [PlayerChrome] renders [PlayerState] and calls transport methods, so it never
/// knows which engine is live.
///
/// Fail-soft: the router already demotes to ExoPlayer when [MpvEngineFactory] returns null (mpv init
/// failed, or the `play` flavor). This screen adds the SECOND safety net: if the chosen mpv engine
/// reports a hard surface-attach failure at render time, it rebuilds on the ExoPlayer engine so a broken
/// mpv surface degrades to Media3 instead of a black frame.
///
/// Dolby Vision / Atmos: NOT hand-decoded here. The ExoPlayer engine's DefaultRenderersFactory does the
/// DV -> HEVC/AVC/AV1 codec fallback and its DefaultAudioSink negotiates Atmos passthrough; that is why
/// the router routes those streams there. Badges describe observed active media, not the filename,
/// configured engine, or display/output capabilities.
// Two opt-in annotations, deliberately: kotlin.OptIn satisfies the Kotlin compiler's own experimental-API
// check; androidx.annotation.OptIn is the separate one Android Lint's UnsafeOptInUsageError looks for
// (the lint-config baseline surfaced this -- ExoPlayerEngine(context) below, inside an inline `remember`
// lambda, was flagged even though it's lexically inside this function).
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
@Composable
fun PlayerScreen(
    playable: Playable,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    /** The chosen accent, so the scrubber, volume, spinners and HUD follow Appearance like the rest of the app. */
    emberAccent: Color = VortXTheme.colors.accent,
    engineOverride: PlayerEngineRouter.Override = PlayerEngineRouter.Override.AUTO,
    /// Live position/duration (ms) callback for progress writeback. The host wires it to the engine so
    /// Continue Watching updates; a no-op by default keeps the screen usable in isolation.
    onProgress: (PlayerProgressSnapshot) -> Unit = {},
    onMoviePresentation: ((Any, PlayerState?) -> Unit)? = null,
    /** Fired once only after this screen's final decoder and every bound playback lease are released. */
    onResourcesReleased: () -> Unit = {},
    /// Called when the source fails unrecoverably: the host returns to the ranked source list. Defaults
    /// to [onBack] (return to the detail page, which shows the sources).
    onError: () -> Unit = onBack,
    /// Called once when playback reaches the natural END of the stream (never for a user back-out).
    /// Defaults to [onBack] so a host without an auto-advance flow keeps the old exit-to-detail
    /// behavior; the phone shell wires it to the series Up Next auto-advance instead.
    onEnded: () -> Unit = onBack,
    /** Dedicated continuation for an admitted local file. Never dispatches into a streaming route. */
    onDownloadedNaturalEnd: (suspend (Playable, DownloadedNaturalEndAdmission) -> Boolean)? = null,
    /** Optional upcoming-title queue. True means this exact natural completion accepted a queued route. */
    onQueueNaturalEnd: (() -> Boolean)? = null,
    queueCount: Int = 0,
    onShowQueue: (() -> Unit)? = null,
    liveChannels: LivePlayerChannels? = null,
    /// Called ONCE when the live source is judged BAD -- the engine's own hasError, the stall
    /// watchdog, or the runtime-mismatch verdict below (a file implausibly shorter than the title's
    /// expected runtime, e.g. a ~10s junk file standing in for a removed episode). The host is
    /// expected to auto-retry the next ranked source (the phone shell's bad-source ladder) WITHOUT
    /// bouncing the viewer out. Null (the default) keeps the pre-existing behavior exactly: the
    /// error overlay with its manual "Choose another source" action (the TV shell today).
    onSourceFailed: ((positionMs: Long, renewable: Playable?, nearEnd: Boolean, resumePending: Boolean) -> Unit)? = null,
    resumePendingEpisode: Boolean = false,
    episodeRecoveryPending: Boolean = false,
    /// Ranked alternates and best-per-resolution choices for the in-player Sources / Quality sheets.
    /// Leave unset for trailers, downloads and ad-hoc links.
    sourceOptions: PlayerSourceMenu = PlayerSourceMenu.Empty,
    qualityOptions: Lazy<List<Pair<String, StreamSource>>>? = null,
    /// Current-season episodes for the in-player EPISODES picker (series only). Empty keeps the control
    /// hidden. Picking one switches in place via [onSwitchEpisode].
    episodeOptions: List<Episode> = emptyList(),
    browseHost: PlayerBrowseHost? = null,
    currentSource: StreamSource? = null,
    watchPartyRoom: WatchPartyRoom? = null,
    partySource: (Playable) -> StreamSource? = { null },
    /// Resolve a replacement without tearing down the healthy engine. Resolution is side-effect-free; the
    /// returned commit seam runs only after this host accepts the exact session/request authority.
    onSwitchSource: (suspend (source: StreamSource, playAdmission: (() -> Boolean)?, automatic: Boolean) -> Result<PlayerSourceSwitchResolution>)? = null,
    /// Resolve the chosen episode's best source without tearing down the healthy engine, exactly like
    /// [onSwitchSource]. Null keeps the episode picker inert (no resolver wired).
    onSwitchEpisode: (suspend (episodeId: String, playAdmission: (() -> Boolean)?, automatic: Boolean,
        advance: Boolean, confirmedEnglish: ((Playable) -> Boolean)?, resumeRequested: () -> Boolean,
        requestCurrent: () -> Boolean) -> Result<PlayerSourceSwitchResolution>)? = null,
    /// Fired when an episode switch is ACCEPTED, so the host can advance its own history identity (a new
    /// engine playback session for the new episode) even when the replacement Playable is value-equal.
    onEpisodeSwitched: (Playable, acceptedRevision: Long, automatic: Boolean) -> Unit = { _, _, _ -> },
    /// A confirmed change into or out of a server file has its own playback context and progress clock.
    onServerSourceSwitched: (Playable, acceptedRevision: Long) -> Unit = { _, _ -> },
    episodeHandoffRequest: PlayerEpisodeHandoffRequest? = null,
    episodeEnd: EpisodeEndSession? = null,
    onEpisodeHandoffQueued: (sequence: Long) -> Unit = {},
    onAudioIntentChanged: (PlaybackAudioIntent) -> Unit = {},
    onSourcePresented: (Playable, String, ((Playable) -> String?)?, (Playable, Episode) -> Boolean,
        ((Playable) -> String?)?) -> Unit = { _, _, _, _, _ -> },
    onBingeDimensions: (Playable, Int, Int) -> Unit = { _, _, _ -> },
    automaticSwitches: (List<StreamSource>) -> List<StreamSource> = { emptyList() },
    onEpisodeSources: (String) -> Unit = {},
    /// Fired periodically while playback rolls with the live (positionMs, durationMs), so the host can drive
    /// its next-episode PRELOAD policy (warm the next episode's source before the current one ends). Default
    /// no-op keeps the screen usable in isolation; the phone shell wires it to [NextEpisodePreloadPolicy].
    /// It returns the prepared next episode exactly as its advance would open it, read without claiming it and
    /// only once it stays settled for [BingePrefetchConfig.holdMs], for the engine's prefetch arm; null when this
    /// end would not take the in-player advance (a queue, no episode resolver) or nothing is settled. The return
    /// rides this hook because the composable body sits at the JVM's 64 KiB method limit: a new parameter costs
    /// more than the remaining room.
    /// Only a non-null playingVideo admits the separate, six-minute video read.
    onWarmNext: (positionMs: Long, durationMs: Long, playingVideo: Playable?) -> Playable? = { _, _, _ -> null },
    /// How many episodes auto-advanced back-to-back (with no interaction) to reach THIS playback, so the
    /// binge boundary of the "Still watching?" guard can fire. The host counts the streak across the
    /// auto-advance chain and resets it on any manual play. 0 (the default) never trips the binge boundary.
    /// Mirrors Apple `consecutiveAutoAdvances` (PlayerScreen.swift:2064).
    autoAdvanceCount: Int = 0,
    /// Fired once when the binge boundary raised the "Still watching?" prompt, so the host resets its
    /// auto-advance streak (Apple's `noteInteraction` clears `consecutiveAutoAdvances` on Continue).
    onBingePrompted: () -> Unit = {},
    /// TV-ONLY opt-ins (all default off/null, so the phone host's player is byte-for-byte unchanged).
    /// [shareLink] adds the per-stream "QR for your phone" row. [isTvPlayer] turns on the 10-foot player
    /// additions: the preferred-audio/subtitle-language + forced-policy pickers in the audio/subtitle sheets
    /// (forwarded to [PlayerChrome]) and the hidden-chrome D-pad skip pill (Select skips the segment, Back
    /// dismisses the pill without leaving the player).
    shareLink: String? = null,
    isTvPlayer: Boolean = false,
    /// Report a confirmed refusal to the original host just before the normal error exit.
    onTrailerRefused: ((ManualTrailerOffer) -> Unit)? = null,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    // The hosting Activity + AudioManager, resolved once: the gesture layer (window brightness,
    // stream volume), the audio-focus request, and PiP all hang off these two handles.
    val hostActivity = remember(context) { context.findActivity() }
    val audioManager = remember(context) { context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager }
    val currentOnBack by rememberUpdatedState(onBack)
    val currentOnSourcePresented by rememberUpdatedState(onSourcePresented)
    val currentOnProgress by rememberUpdatedState(onProgress)
    val currentOnError by rememberUpdatedState(onError)
    val currentOnEnded by rememberUpdatedState(onEnded)
    val currentOnDownloadedNaturalEnd by rememberUpdatedState(onDownloadedNaturalEnd)
    val currentOnQueueNaturalEnd by rememberUpdatedState(onQueueNaturalEnd)
    val currentOnSourceFailed by rememberUpdatedState(onSourceFailed)
    val currentOnSwitchSource by rememberUpdatedState(onSwitchSource)
    val currentAutomaticSwitches by rememberUpdatedState(automaticSwitches)
    val currentOnEpisodeSources by rememberUpdatedState(onEpisodeSources)
    val currentOnSwitchEpisode by rememberUpdatedState(onSwitchEpisode)
    val currentOnEpisodeSwitched by rememberUpdatedState(onEpisodeSwitched)
    val currentOnServerSourceSwitched by rememberUpdatedState(onServerSourceSwitched)
    val currentOnEpisodeHandoffQueued by rememberUpdatedState(onEpisodeHandoffQueued)
    val currentOnAudioIntentChanged by rememberUpdatedState(onAudioIntentChanged)
    val currentOnWarmNext by rememberUpdatedState(onWarmNext)
    val sourceSwitchCoordinator = remember { PlayerSourceSwitchCoordinator() }
    val outerPlaybackSessionId = remember(playable) { sourceSwitchCoordinator.replaceOuterSession() }
    // EOF/error received from the outgoing engine while a source replacement resolves must remain
    // quarantined even if that resolver later fails and exposes the old revision again.
    val sourceTerminalFence = remember(outerPlaybackSessionId) { PlayerTerminalFence() }
    // Every exit surface, including system Back while the engine is still connecting, funnels through
    // this one idempotent route. The outer shell still owns navigation state, but it must not receive a
    // second Back while the first callback is waiting for composition to remove this player.
    var playerExitRequested by remember(outerPlaybackSessionId) { mutableStateOf(false) }
    val downloadBoundaryFence = remember(outerPlaybackSessionId) { DownloadedSeasonBoundaryRefreshFence() }
    // Orientation belongs to this PLAYER MOUNT, not a source retry or an Up Next replacement. Those
    // operations change [outerPlaybackSessionId] while the same fullscreen composition remains active.
    // Re-keying this value would erase the pre-player orientation and make a later exit restore the
    // generic UNSPECIFIED fallback instead of the host's actual prior request.
    var playerPreviousOrientation by remember { mutableStateOf<Int?>(null) }
    fun restorePlayerWindow() {
        val activity = hostActivity ?: return
        activity.window?.let { window ->
            WindowInsetsControllerCompat(window, window.decorView)
                .show(WindowInsetsCompat.Type.systemBars())
        }
        activity.requestedOrientation = playerPreviousOrientation
            ?: ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        clearWindowBrightness(activity)
    }
    var addonSubtitlePreparationJob by remember(outerPlaybackSessionId) { mutableStateOf<Job?>(null) }
    var addonSubtitlePreparationCancelled by remember(outerPlaybackSessionId) { mutableStateOf<AtomicBoolean?>(null) }
    fun cancelAddonSubtitlePreparation() {
        addonSubtitlePreparationCancelled?.set(true)
        addonSubtitlePreparationCancelled = null
        addonSubtitlePreparationJob?.cancel()
        addonSubtitlePreparationJob = null
    }
    val preparePlayerExit = remember { AtomicReference<((Boolean) -> Unit)?>(null) }
    fun exitPlayer() {
        if (playerExitRequested) return
        sourceSwitchCoordinator.invalidateIfCurrent(outerPlaybackSessionId)
        downloadBoundaryFence.invalidate()
        cancelAddonSubtitlePreparation()
        // Preserve/flush an owned receiver synchronously, before invalidating its original history gate.
        preparePlayerExit.getAndSet(null)?.invoke(true)
        playerExitRequested = true
        // Restore synchronously as well as from DisposableEffect. This prevents the browse shell from
        // drawing one or more frames in player landscape while navigation is committing.
        restorePlayerWindow()
        currentOnBack()
    }
    fun retirePlayer() {
        // Consume the same exit hook without a viewer confirmation before sharing Back navigation.
        preparePlayerExit.getAndSet(null)?.invoke(false)
        exitPlayer()
    }
    BackHandler(enabled = !playerExitRequested) { exitPlayer() }
    DisposableEffect(sourceSwitchCoordinator, outerPlaybackSessionId) {
        onDispose {
            downloadBoundaryFence.invalidate()
            sourceSwitchCoordinator.invalidateIfCurrent(outerPlaybackSessionId)
        }
    }

    // The shell's [playable] is the initial mount (and still changes for the established retry / Up Next
    // flows). A viewer's Sources/Quality pick stays INSIDE this player: keep the old engine alive while the
    // replacement resolves, then accept it atomically. [sessionKey] re-keys every source-owned effect even
    // when two rows resolve to one URL; a failed resolve leaves both the engine and key unchanged.
    val switchHost = rememberPlayerSwitchHost(outerPlaybackSessionId, playable, currentSource, resumePendingEpisode)
    var sourceSwitchState by switchHost
    val mountedSource = sourceSwitchState
    val currentPlayable = mountedSource.playable
    val playbackSessionKey = mountedSource.sessionKey
    val partyVideoId = currentPlayable.playbackContext?.videoId ?: currentPlayable.watchPartyVideoId
    val partyTitleToken = remember(partyVideoId) { partyVideoId?.let(WatchPartyWire::titleToken) }
    val partyPlayback = !currentPlayable.isTrailer && !currentPlayable.isLive &&
        currentPlayable.downloadedPlaybackAdmission == null && partyTitleToken != null
    fun partyFollower() = partyPlayback && watchPartyRoom?.session?.state?.value?.followingHost == true
    fun pauseWhenBackgrounded() = playable.privateSession != null || !KeepPlayingBackgroundSetting.isEnabled(context)
    // Source/episode replacements are still the same viewing session. Keep the viewer's explicit
    // play/pause decision across their accepted revision; otherwise a paused viewer selecting a new
    // source gets a fresh default-"play" controller and the replacement starts unexpectedly.
    val playbackIntent = remember(outerPlaybackSessionId) {
        val background = !lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        val pauseInBackground = pauseWhenBackgrounded()
        PlaybackIntentController(
            PlaybackIntentState(
                userWantsPlay = !partyFollower(),
                blockers = if (background && pauseInBackground) {
                    setOf(PlaybackBlocker.BACKGROUND)
                } else {
                    emptySet()
                },
            ),
        )
    }
    // Explicit user controls publish through the current room only; remote/automatic effects do not recurse.
    val partyPublisher = remember(playbackSessionKey) {
        java.util.concurrent.atomic.AtomicReference<((String, Long) -> Unit)?>(null)
    }
    // A successful inner replacement gets a fresh source terminal verdict while retaining the intent
    // above. Initial playback is harmless (the controller starts non-terminal); failed sources remain
    // terminal until an accepted replacement changes [playbackSessionKey].
    LaunchedEffect(playbackSessionKey) {
        playbackIntent.beginReplacementSource(followingHost = partyFollower())
    }
    // Focus ownership exists before any engine construction, load, or bind. It is source-session scoped,
    // so an mpv -> Media3 replacement inherits the same blocker and never opens an unowned playback gap.
    val audioFocusAuthority = remember(playbackIntent) {
        AudioFocusIntentAuthority(playbackIntent)
    }
    val audioFocusGeneration = remember(audioFocusAuthority, playbackSessionKey) {
        audioFocusAuthority.beginRequest()
    }
    DisposableEffect(audioFocusAuthority, audioFocusGeneration, audioManager) {
        val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
            if (change == AudioManager.AUDIOFOCUS_GAIN) {
                audioFocusAuthority.onGrantedOrGained(audioFocusGeneration)
            } else {
                audioFocusAuthority.onDeniedDelayedOrLost(audioFocusGeneration)
            }
        }
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build(),
            )
            .setOnAudioFocusChangeListener(focusListener)
            .build()
        if (audioManager == null) {
            audioFocusAuthority.onGrantedOrGained(audioFocusGeneration)
        } else if (audioManager.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            audioFocusAuthority.onGrantedOrGained(audioFocusGeneration)
        }
        onDispose {
            audioManager?.abandonAudioFocusRequest(request)
            audioFocusAuthority.abandon(audioFocusGeneration)
        }
    }
    val subtitleContentKey = remember(playbackSessionKey) {
        if (currentPlayable.privateSession == null) subtitleOffsetContentKey(currentPlayable.mediaRef) else null
    }

    // LOCAL SESSION BINDING (audit AND-DL-01): a local file play (an offline download) arrives with an
    // immutable [PlaybackContext] bound by [DownloadRecord.localPlayable] -- owner/profile, content +
    // video ids, type, season/episode, title/poster, resume identity, provenance -- and a mediaRef
    // derived from THAT context, so every identity consumer below (scrobble, add-on subtitles, skip
    // segments, trickplay keys, auto-skip memory) binds to the downloaded title itself. What a local
    // session must NEVER do is feed host callbacks that resolve identity from AMBIENT state: the
    // shell's detail ViewModel may still hold a previously streamed title A when downloaded B plays,
    // and B's end/failure/preload ticks would then advance or retry A. So for a local session this
    // screen offers a continuation only through the admitted download itself and keeps the streaming
    // preload and bad-source-retry paths dormant. Other local files exit at natural end.
    val isLocalSession = isLocalFilePlayback(currentPlayable)
    val admission = rememberPlayerAdmission(playbackSessionKey, currentPlayable, isLocalSession)

    // Chrome-owned view state (not engine state): the aspect/zoom mode passed to the surface, and the
    // current playback speed reflected in the speed control. The aspect mode is seeded from the persisted
    // choice (Apple `stremiox.videoSize`) rather than always Fit, so the viewer's last pick is restored on
    // every title instead of snapping back. Read per session so a change made mid-session sticks next time.
    val liveEdits = rememberLiveHudEdits(playbackSessionKey, liveChannels?.hud)
    var scaleMode by remember(playbackSessionKey) {
        mutableStateOf(com.vortx.android.player.extras.AspectRatioSetting.current(context))
    }
    var speed by remember(playbackSessionKey) { mutableStateOf(1.0f) }
    val controlSheet = remember(playbackSessionKey) { PlayerSheetState() }
    val showSkipEditor = controlSheet.value == ControlSheet.SKIP_EDITOR
    // Subtitle timing (design S1): one machine per playback, driven by the player's timing events through the
    // host. The viewer's own timing is saved per subtitle file and profile; the per-title value of earlier
    // versions is only read, once, when its title's first subtitle is mounted.
    val subtitleTiming = remember(playbackSessionKey) { SubtitleTimingSession(savedManualSeconds = null) }
    val subtitleTimingPorts = remember(playbackSessionKey) { SubtitleTimingPortHolder() }
    // The quiet check of other subtitles after a confident mismatch (design S4) runs here and ends with the player.
    val subtitleCandidateScope = rememberCoroutineScope()
    val subtitleTimingHost = remember(playbackSessionKey) {
        PlayerSubtitleTimingHost(subtitleTiming, subtitleTimingPorts, candidateScope = subtitleCandidateScope)
    }
    val subtitleTimingUi by subtitleTimingHost.ui.collectAsStateWithLifecycle()
    // The viewer's seeks, for the hand timing tools (design S3): a seek drops the line tool's anchor and
    // cancels a half-done ear tool. Delivered in order on the main thread.
    val subtitleTimingSeeks = remember(playbackSessionKey) {
        MutableSharedFlow<Long>(extraBufferCapacity = 16, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    }
    val subtitleTimingMemory = remember(playbackSessionKey) {
        SubtitleTimingMemory(
            context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, Context.MODE_PRIVATE),
            com.vortx.android.profile.ProfileStore.sharedOrNull()?.activeProfileId
                ?: com.vortx.android.profile.UserProfile.OWNER_ID,
        )
    }
    DisposableEffect(subtitleTiming) { onDispose { subtitleTiming.retire() } }
    DisposableEffect(subtitleTimingHost) { onDispose { subtitleTimingHost.close() } }
    // Capture BEFORE the original manager/UI/account/profile proof; never adopt a successor epoch.
    val originalOwnerCandidate = remember {
        playable.privateSession?.owner ?: playable.downloadedPlaybackAdmission?.ownerToken ?: PlaybackOwnerEpoch.capture()
    }
    val subtitleApplication = context.applicationContext as? VortXApplication
    val subtitleSyncManager = subtitleApplication?.syncManager
    val subtitleAccountAdmission = remember(playbackSessionKey) {
        subtitleSyncManager?.captureLocalLibraryMutationAdmission()
    }
    val subtitleProfileRevision = remember(playbackSessionKey) { ContinueWatchingOwnerGate.serialized { it } }
    // Deliberately ONCE per mounted player, not per source/episode/engine fallback. A changed owner
    // exits this mount and must create a fresh engine; no async completion may adopt a new owner.
    val originalPlaybackOwner = remember {
        val original = originalOwnerCandidate
        if (original == null || subtitleApplication?.syncManager !== subtitleSyncManager) null else {
            com.vortx.android.profile.ProfileStore.shared.capturePlaybackOwner(
                original,
                subtitleProfileRevision,
                allowLocalOnly = subtitleSyncManager == null ||
                    subtitleSyncManager.sessionUiState.value == com.vortx.android.sync.VortXSyncManager.SessionUiState.SignedOut,
                accountRequired = subtitleSyncManager != null,
                accountAdmission = subtitleAccountAdmission,
            )
        }
    }
    val currentSubtitleSessionKey by rememberUpdatedState(playbackSessionKey)
    val trackViewer = remember {
        if (playable.privateSession != null) null else
            com.vortx.android.sources.TrackViewer.current(subtitleApplication)?.takeIf { it.epoch === originalPlaybackOwner }
    }
    val playerAuthority = if (subtitleApplication != null && trackViewer != null)
        rememberPlayerAuthority(subtitleApplication, trackViewer) else null
    fun withCurrentSubtitleOwnerState(action: () -> Boolean): Boolean {
        val original = originalPlaybackOwner ?: return false
        if (!original.isActive) return false
        if (subtitleApplication?.syncManager !== subtitleSyncManager) return false
        return ContinueWatchingOwnerGate.serialized {
            val validateAndMutateState: () -> Boolean = {
                // The original revision authenticates initial capture only. Routine same-owner
                // CW/settings refreshes may advance it; the permanent token now fences the real
                // owner writers. Never recapture a fresh revision/token after async work.
                currentSubtitleSessionKey == playbackSessionKey &&
                    !playerExitRequested && original.isActive && action()
            }
            if (subtitleSyncManager == null) validateAndMutateState() else subtitleAccountAdmission?.invoke(validateAndMutateState) == true
        }
    }
    fun withCurrentSubtitleOwner(action: () -> Boolean): Boolean {
        // Native/property actions execute OUTSIDE account/profile monitors. Revocation cannot
        // renew this instance: its final gate and native handle retain the original owner cell.
        return withCurrentSubtitleOwnerState { true } && originalPlaybackOwner?.isActive == true && action()
    }
    var audioOutputMode by remember(playbackSessionKey) { mutableStateOf(AudioOutputMode.current(context)) }
    // Hardware/software decode (mpv-only). Defaults to hardware (mediacodec, the DV/HDR passthrough path);
    // Software is the escape hatch for green / garbled frames. Host-tracked so the checkmark stays reactive.
    var hardwareDecoding by remember(playbackSessionKey) { mutableStateOf(true) }
    // Sleep timer: a timed auto-pause (minutes) or a stop at the end of the current episode. Both reset on a
    // new stream (keyed on the playback session). See the timer effect and the end-of-stream gate below.
    var sleepMinutes by remember(playbackSessionKey) { mutableStateOf<Int?>(null) }
    var sleepAtEpisodeEnd by remember(playbackSessionKey) { mutableStateOf(false) }

    // SEEK STEP (Apple `stremiox.seekStep`): the ms step every discrete relative seek uses -- the transport
    // +/- buttons, the double-tap gesture, the TV remote FF/RW keys, and the hidden-chrome D-pad nudge.
    // Read once per session; a change takes effect on the next play, like Apple's @AppStorage.
    val legacyStep = remember(playbackSessionKey) { SeekStepSetting.current(context) }
    val steps = remember(playbackSessionKey) { PlayerInputSettings.steps(context) }
    val seekStepMs = steps.stepMs(true, legacyStep)
    val backStepMs = steps.stepMs(false, legacyStep)
    val seekStepSeconds = (seekStepMs / 1000L).toInt()
    val controllerEnabled = remember(playbackSessionKey) { PlayerInputSettings.controllerEnabled(context) }

    // DEFAULT VOLUME + MUTE (Apple `stremiox.playerVolume` / `stremiox.playerMuted`), host-tracked so the
    // in-player slider stays reactive. Applied to the live engine at load (below); the slider / mute button
    // and the swipe gesture write through here and persist, so the level rides the same key Apple uses.
    val privateSound = playable.privateSession != null || currentPlayable.privateSession != null
    val delayViewer = remember(privateSound) { if (privateSound) null else CaptionViewer.current(context) }
    val isolatedDelay = privateSound || currentPlayable.isLive || currentPlayable.isTrailer
    val playerDelay = remember(originalPlaybackOwner, delayViewer, playbackSessionKey.takeIf { isolatedDelay }) {
        PlayerDelay()
    }
    val delayItem = remember(playbackSessionKey) { playbackSessionKey.delayItem() }
    val outputDelay = remember(playerDelay, delayItem) {
        newOutputDelaySession(context, delayViewer, currentPlayable.isLive, privateSound, playerDelay)
    }
    val audioDelaySeconds = outputDelay.reading.seconds
    val soundRules = remember(originalPlaybackOwner) { currentSoundRules(context) }
    val nightSession = remember(outerPlaybackSessionId, currentPlayable.mediaRef ?: playbackSessionKey.revision) {
        NightSoundSession()
    }
    var playerVolume by remember(playbackSessionKey) {
        mutableStateOf(soundRules.limit(PlayerVolumeSettings.volume(context)))
    }
    var playerMuted by remember(playbackSessionKey) { mutableStateOf(PlayerVolumeSettings.muted(context)) }
    fun applyInitialSound(target: PlayerEngine) {
        // Before the first possible play, including a carried episode or a fallback engine.
        target.setVolume(playerVolume)
        target.setMuted(admission.initialMute(playerMuted))
        if (target.audioDelayAvailable) target.setAudioDelayOnLoad(outputDelay::beforeLoad)
    }

    // STILL WATCHING (Apple `vortx.stillWatchingPrompt` / `vortx.stillWatchingAfterEpisodes`). The prompt is
    // up (playback paused, awaiting Continue / Stop); the idle deadline is pushed forward on every
    // interaction. Read once per session, like Apple's @AppStorage.
    val stillWatchingEnabled = remember(playbackSessionKey) { StillWatchingSettings.promptEnabled(context) }
    val stillWatchingAfterEpisodes = remember(playbackSessionKey) { StillWatchingSettings.afterEpisodes(context) }
    var stillWatchingPrompt by remember(playbackSessionKey) { mutableStateOf(false) }
    // Wall-clock (elapsedRealtime) idle deadline, a single-element holder so re-arming it never itself
    // recomposes. Mirrors Apple's `idleDeadline`.
    val idleDeadline = remember(playbackSessionKey) {
        longArrayOf(SystemClock.elapsedRealtime() + StillWatchingSettings.IDLE_TIMEOUT_MS)
    }

    // HIDDEN-CHROME D-PAD SEEK NUDGE: while the chrome is hidden, Left/Right does a small seek and shows a
    // floating time pill (not the whole transport bar). [seekNudgeTargetMs] is the predicted target the pill
    // shows; [seekNudgeTick] re-arms its auto-hide. Mirrors Apple's `hiddenSeek` floating-time affordance.
    var seekNudgeTargetMs by remember(playbackSessionKey) { mutableStateOf<Long?>(null) }
    var seekNudgeTick by remember(playbackSessionKey) { mutableStateOf(0) }

    // CONTROLS AUTO-HIDE. The chrome (top scrim + title + transport bar) previously had no visibility
    // state at all, so it was drawn permanently over the video. Now: visible on entry, auto-hidden after
    // [CONTROLS_AUTO_HIDE_MS] of playback, re-shown (with the timer reset) by any interaction -- a tap on
    // bare video toggles it, the double-tap seek re-shows it, every transport/track action re-arms it, and
    // on TV any D-pad press while hidden re-reveals (consumed, so a blind press never fires an invisible
    // control). The error overlay and the selection sheets are NOT gated (see PlayerChrome).
    var controlsVisible by remember(playbackSessionKey) { mutableStateOf(true) }
    // Monotonic interaction counter: bumping it restarts the auto-hide countdown without toggling
    // visibility (the timer effect keys on it).
    var controlsInteractionTick by remember(playbackSessionKey) { mutableStateOf(0) }
    fun showControls() {
        controlsVisible = true
        controlsInteractionTick++
    }

    // PLAYER LOCK (touch-lock). Engaged from the chrome's lock control: the chrome hides and every
    // tap/double-tap/key is swallowed so nothing mid-film seeks or pauses by accident (handing the
    // phone over, pocketing it, a sprawled thumb). The ONLY interactive surface while locked is a
    // small glass "Tap to unlock" affordance that a bare tap reveals (auto-hidden again after
    // [UNLOCK_HINT_AUTO_HIDE_MS]); unlocking restores the normal chrome. Hardware Back deliberately
    // keeps meaning "leave the player": the lock guards against accidental TOUCH, and trapping the
    // viewer inside a locked player would be worse than any accidental exit.
    var controlsLocked by remember(playbackSessionKey) { mutableStateOf(false) }
    var unlockHintVisible by remember(playbackSessionKey) { mutableStateOf(false) }
    var unlockHintTick by remember(playbackSessionKey) { mutableStateOf(0) }
    fun revealUnlockHint() {
        unlockHintVisible = true
        unlockHintTick++
    }

    // Force-to-ExoPlayer latch: flipped when the mpv engine reports a surface failure, so the remember
    // key changes and the engine is rebuilt on ExoPlayer. Keyed alongside the playback session so a
    // switched stream starts fresh.
    var forceExoPlayer by remember(playbackSessionKey) { mutableStateOf(false) }

    // IN-PLAYER ENGINE SWITCH (mpv <-> ExoPlayer). The viewer's tri-state preference (auto / mpv /
    // ExoPlayer), initialized from the host's [engineOverride] and re-picked from the Player Engine sheet.
    // Changing it rekeys the engine build below so the engine rebuilds on the chosen player. Distinct from
    // [forceExoPlayer], which is the involuntary surface-fail demotion.
    fun explainServerPlayer(requested: PlayerEngineRouter.Override) {
        if (requested == PlayerEngineRouter.Override.MPV &&
            currentPlayable.playbackLease is com.vortx.android.mediaserver.MediaServerPlayback) {
            android.widget.Toast.makeText(context, "Server playback uses Media3 to keep your server login private.",
                android.widget.Toast.LENGTH_LONG).show()
        }
    }
    LaunchedEffect(playbackSessionKey) { explainServerPlayer(engineOverride) }
    var enginePreference by remember(playbackSessionKey) {
        mutableStateOf(
            PlayerLaunchPolicy.effectivePreference(
                requested = engineOverride,
                playable = currentPlayable,
                mpvAvailable = MpvEngineFactory.isBundled,
            ),
        )
    }
    // Position (ms) to resume at on the NEXT rebuild caused by a USER engine switch, so the swap continues
    // where the film is rather than restarting at the source's resume point (that is the surface-fail
    // path's behavior, which is left unchanged). -1 = no user switch pending. A plain array, not Compose
    // state, so writing it never itself triggers recomposition; the paired [enginePreference] flip does.
    val engineSwitchResumeMs = remember(playbackSessionKey) { longArrayOf(-1L) }

    // ENGINE, built OFF the composition thread. The old `remember { ... .also { it.load() } }` ran the
    // whole build synchronously in composition: for the libmpv route that is System.loadLibrary +
    // native context create + mpv_initialize + the full option apply on the MAIN thread -- jank (and an
    // ANR window) at every open. Now the route is decided first (pure logic), and:
    //   - the mpv route builds + loads on a background dispatcher (the mpv handle is thread-safe by
    //     contract; its callbacks already arrive on native worker threads);
    //   - the ExoPlayer route stays on the main thread, REQUIRED: Media3 binds the player to the
    //     constructing thread's looper and throws on cross-thread access, and Exo's own build is light.
    // Until the engine lands, the composition shows the connecting state below (the same spinner the
    // chrome shows pre-first-frame), never a dead black frame.
    //
    // Ownership is race-free via [engineHolder]: the built engine is set inside the build block (no
    // suspension point between create and set), and every release path -- the keyed dispose below, the
    // lifecycle ON_DESTROY, and the "composition left while still building" tail -- claims it with ONE
    // atomic getAndSet(null), so exactly one release ever runs no matter how teardown races the build.
    val engineHolder = remember(playbackSessionKey, forceExoPlayer, enginePreference) { AtomicReference<PlayerEngine?>(null) }
    // This gate deliberately spans source and episode replacements inside one mounted player. Each
    // generation registers its immutable host callback below; a release from an old generation must
    // never be forwarded through a latest-value callback to the new generation's reclaim coordinator.
    val resourceReleaseGate = remember(outerPlaybackSessionId) {
        PlayerResourceReleaseGate()
    }
    DisposableEffect(resourceReleaseGate, playbackSessionKey) {
        resourceReleaseGate.registerReleaseCallback(playbackSessionKey, onResourcesReleased)
        onDispose { }
    }
    // These must exist during connecting/initial construction, BEFORE the engine-null early return.
    DisposableEffect(outerPlaybackSessionId) {
        onDispose { resourceReleaseGate.sessionDisposed() }
    }
    val videoPublication = remember(outerPlaybackSessionId) { NextVideoPublication() }
    DisposableEffect(videoPublication) {
        onDispose { videoPublication.close() }
    }
    DisposableEffect(currentPlayable.playbackLease) {
        videoPublication.bound(currentPlayable)
        currentPlayable.playbackLease?.let { resourceReleaseGate.leaseBound() }
        onDispose {
            runCatching { currentPlayable.playbackLease?.close() }
            resourceReleaseGate.leaseReleased()
        }
    }
    fun releaseBoundEngine() {
        engineHolder.getAndSet(null)?.let { engine ->
            playbackIntent.unbind(engine)
            engine.release()
            resourceReleaseGate.decoderReleased()
        }
    }
    // No owner writer invokes player/native teardown. Poll only an atomic one-way cell, then use
    // the existing exact holder/release gate OUTSIDE account/profile/native-owner monitors.
    // Native lease/final subtitle admission is denied immediately, not after this cleanup poll.
    LaunchedEffect(originalPlaybackOwner, engineHolder) {
        while (originalPlaybackOwner?.isActive == true) delay(100L)
        releaseBoundEngine()
        retirePlayer()
    }
    var builtEngine by remember(playbackSessionKey, forceExoPlayer, enginePreference) { mutableStateOf<PlayerEngine?>(null) }
    // A new file must still satisfy its policy proof when it reaches the decoder. An engine
    // switch on an already mounted file retains that file's original playback-owner gate.
    var downloadedFileMounted by remember(playbackSessionKey) { mutableStateOf(false) }
    // The Downloads list can unmount as soon as playback opens. Own this work in the actual player.
    LaunchedEffect(playbackSessionKey, downloadedFileMounted) {
        val admission = currentPlayable.downloadedPlaybackAdmission ?: return@LaunchedEffect
        if (currentPlayable.privateSession != null || !downloadedFileMounted || playerExitRequested ||
            admission.seasonBoundaryLaunchFile == null ||
            originalPlaybackOwner !== admission.ownerToken || !admission.ownerToken.isActive
        ) return@LaunchedEffect
        val request = downloadBoundaryFence.begin()
        refreshMountedDownloadSeasonBoundaries(context, currentPlayable,
            routeGenerationCurrent = {
                downloadBoundaryFence.isCurrent(request) && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)
            },
            routeCurrentOnMain = {
                !playerExitRequested && sourceSwitchState.sessionKey == playbackSessionKey && admission.ownerToken.isActive
            })
    }
    LaunchedEffect(playbackSessionKey, forceExoPlayer, enginePreference) {
        // A follower must be paused before even the first bind. No permanent room blocker
        // is installed here; a fresh host command (or a local Play after leaving) can resume.
        if (partyFollower()) playbackIntent.userPause()
        val original = originalPlaybackOwner
        val smbPlayback = currentPlayable.playbackLease as? com.vortx.android.network.NetworkShareSmbRelay.Playback
        val downloadId = currentPlayable.downloadedPlaybackAdmission?.recordId
        if (downloadId != null && !resourceReleaseGate.retainDownload(downloadId)) {
            retirePlayer()
            return@LaunchedEffect
        }
        val needsDownloadAdmission = currentPlayable.downloadedPlaybackAdmission != null && !downloadedFileMounted
        fun downloadAdmissionCurrent() =
            isActive && currentPlayable.privateSession?.alive != false && smbPlayback?.isCurrent() != false &&
                (!needsDownloadAdmission || isDownloadedPlaybackAdmissionCurrent(currentPlayable)) &&
                com.vortx.android.player.warm.NextVideoPlayback.permitsOpen(currentPlayable)
        val wantsMpv = !forceExoPlayer &&
            PlayerEngineRouter.choose(currentPlayable, enginePreference) == PlayerEngineRouter.Engine.MPV
        if (wantsMpv && liveEdits != null && !privateSound && original?.isActive == true) {
            val station = liveChannels?.hud?.checkedView(currentPlayable, delayOnly = true)
            if (station != null && station.current()) {
                liveEdits.restore(station.saved, true).delayMs?.let { outputDelay.setStation(it / 1000.0) }
            }
        }
        if (!downloadAdmissionCurrent()) {
            retirePlayer()
            return@LaunchedEffect
        }
        if (original == null || !original.isActive || smbPlayback?.mount() == false ||
            !resourceReleaseGate.beginConstruction()) {
            retirePlayer()
            return@LaunchedEffect
        }
        var published = false
        try {
        // Reserve BEFORE factory dispatch; disposal cannot reclaim a local source while a
        // non-cancellable constructor is still running with no published engine holder.
        // A user engine switch resumes at the live position; every other rebuild loads the source at its
        // own resume point. Consume the pending resume once so a later surface-fail rebuild is unaffected.
        val resumeAt = engineSwitchResumeMs[0]
        engineSwitchResumeMs[0] = -1L
        val playableForEngine = mountedSource.forEngine(resumeAt)
        // BINGE PREFETCH CARRY (BingePrefetchHandoff.kt): the accepted advance parked the engine that already
        // opens this episode (its prefetch arm). Only exactly this key, route and playable take it, still bound
        // and still owned by this mount; anything else is released here and this key builds its own engine.
        val carried = (resourceReleaseGate.claimParked(playbackSessionKey) as? PlayerEngine)?.let {
            if (BingePrefetchCarry.takes(routeMatches = (it !is ExoPlayerEngine) == wantsMpv, resumeAtMs = resumeAt,
                    admitted = downloadAdmissionCurrent()) { it.adoptsNextEpisodePrefetch(currentPlayable) }) it else {
                it.release()
                resourceReleaseGate.decoderReleased()
                null
            }
        }
        val engine: PlayerEngine = if (carried != null) {
            engineHolder.set(carried)
            val loadCarried = {
                // The carried engine still holds the previous episode's speed, audio delay and decoder; this mount
                // starts with fresh controls and resolves the new output delay before loadfile.
                BingePrefetchCarry.resetPlaybackState(carried)
                applyInitialSound(carried)
                prepareAndLoadEngine(
                    carried,
                    playableForEngine,
                    lifecycleStarted = {
                        lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                    },
                    pausePlaybackInBackground = ::pauseWhenBackgrounded,
                    playbackIntent = playbackIntent,
                    mayStart = ::downloadAdmissionCurrent,
                ) {
                    if (carried.audioOutputModeAvailable) carried.setAudioOutputMode(audioOutputMode)
                }
            }
            // libmpv loads off the main thread, as its build does; Media3 stays on its own looper.
            val loaded = if (wantsMpv) withContext(Dispatchers.Default + NonCancellable) { loadCarried() } else loadCarried()
            if (!loaded) {
                retirePlayer()
                return@LaunchedEffect
            }
            carried
        } else if (wantsMpv) {
            // NonCancellable: a half-initialized native mpv context must never be abandoned mid-build
            // (cancellation would leak it un-releasable); the block always completes, and the isActive
            // check below hands a build that lost its composition straight to release.
            withContext(Dispatchers.Default + NonCancellable) {
                MpvEngineFactory.create(context)?.also {
                    if (!downloadAdmissionCurrent() || !it.bindPlaybackOwner(original)) {
                        it.release()
                        return@withContext null
                    }
                    if (!resourceReleaseGate.decoderBound()) {
                        it.release()
                        return@withContext null
                    }
                    engineHolder.set(it)
                    applyInitialSound(it)
                    val loaded = prepareAndLoadEngine(
                        it,
                        playableForEngine,
                        lifecycleStarted = {
                            lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                        },
                        pausePlaybackInBackground = ::pauseWhenBackgrounded,
                        playbackIntent = playbackIntent,
                        mayStart = ::downloadAdmissionCurrent,
                    ) {
                        if (it.audioOutputModeAvailable) it.setAudioOutputMode(audioOutputMode)
                    }
                    if (!loaded) {
                        releaseBoundEngine()
                        return@withContext null
                    }
                }
            } ?: run {
                if (!original.isActive || !downloadAdmissionCurrent()) {
                    retirePlayer()
                    return@LaunchedEffect
                }
                ExoPlayerEngine(context, playableForEngine).also {
                if (!downloadAdmissionCurrent() || !it.bindPlaybackOwner(original)) {
                    it.release()
                    retirePlayer()
                    return@LaunchedEffect
                }
                // Fail-soft fallback (mpv unavailable), on the main thread per the Media3 contract.
                if (!resourceReleaseGate.decoderBound()) {
                    it.release()
                    retirePlayer()
                    return@LaunchedEffect
                }
                engineHolder.set(it)
                applyInitialSound(it)
                val loaded = prepareAndLoadEngine(
                    it,
                    playableForEngine,
                    lifecycleStarted = {
                        lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                    },
                    pausePlaybackInBackground = ::pauseWhenBackgrounded,
                    playbackIntent = playbackIntent,
                    mayStart = ::downloadAdmissionCurrent,
                )
                if (!loaded) {
                    retirePlayer()
                    return@LaunchedEffect
                }
                }
            }
        } else {
            ExoPlayerEngine(context, playableForEngine).also {
                if (!downloadAdmissionCurrent() || !it.bindPlaybackOwner(original)) {
                    it.release()
                    retirePlayer()
                    return@LaunchedEffect
                }
                if (!resourceReleaseGate.decoderBound()) {
                    it.release()
                    retirePlayer()
                    return@LaunchedEffect
                }
                engineHolder.set(it)
                applyInitialSound(it)
                val loaded = prepareAndLoadEngine(
                    it,
                    playableForEngine,
                    lifecycleStarted = {
                        lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                    },
                    pausePlaybackInBackground = ::pauseWhenBackgrounded,
                    playbackIntent = playbackIntent,
                    mayStart = ::downloadAdmissionCurrent,
                )
                if (!loaded) {
                    retirePlayer()
                    return@LaunchedEffect
                }
            }
        }
        if (!isActive || !original.isActive) {
            // The player left composition while the engine was still initializing; the dispose below
            // may already have run (and found the holder empty), so this tail owns the release.
            releaseBoundEngine()
            if (isActive) retirePlayer()
            return@LaunchedEffect
        }
        // withContext above may have returned after ON_STOP. This is the final main-thread publication
        // gate: re-sample lifecycle now, apply resources + transport intent, then expose the engine.
        reconcileAndPublishEngine(
            engine = engine,
            lifecycleStarted = {
                lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
            },
            pausePlaybackInBackground = ::pauseWhenBackgrounded,
            playbackIntent = playbackIntent,
            refreshAudioRoute = {
                if (engine.audioOutputModeAvailable) engine.setAudioOutputMode(audioOutputMode)
            },
            mayStart = { original.isActive && downloadAdmissionCurrent() },
            publish = {
                if (original.isActive && downloadAdmissionCurrent()) {
                    builtEngine = it
                    published = true
                    if (needsDownloadAdmission) downloadedFileMounted = true
                } else {
                    releaseBoundEngine()
                    retirePlayer()
                }
            },
        )
        if (!published && isActive && engineHolder.get() === engine) retirePlayer()
        } finally {
            // Also runs on setup failure and prompt cancellation when withContext returns.
            // Keep the reservation until the exact holder has been released or registered live.
            try {
                if (!published || !isActive || !original.isActive) releaseBoundEngine()
            } finally {
                resourceReleaseGate.endConstruction()
            }
        }
    }
    DisposableEffect(playbackSessionKey, forceExoPlayer, enginePreference) {
        onDispose { releaseBoundEngine() }
    }

    // PLAYER ORIENTATION LOCK + IMMERSIVE MODE. A video player presents landscape: request sensor
    // landscape on the hosting Activity while this screen is in composition, and restore the PRIOR
    // request on exit so the browse shell keeps its own orientation freedom (the player is the ONLY
    // surface locked; the app is not). The manifest's configChanges=orientation|screenSize means this
    // flip resizes the surface in place instead of recreating the Activity, so the engine survives the
    // rotation. Alongside it, hide the system bars (swipe reveals them transiently) for a true
    // fullscreen frame, restored on exit. On Android TV both calls are harmless no-ops (the panel is
    // already landscape and TVs show no bars). Keyed on Unit: enter/exit of the player, not per engine.
    DisposableEffect(Unit) {
        val activity = hostActivity
        val previousOrientation = activity?.requestedOrientation
            ?: ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        if (playerPreviousOrientation == null) playerPreviousOrientation = previousOrientation
        activity?.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        val insetsController = activity?.window?.let { w ->
            WindowInsetsControllerCompat(w, w.decorView).apply {
                systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                hide(WindowInsetsCompat.Type.systemBars())
            }
        }
        onDispose {
            insetsController?.show(WindowInsetsCompat.Type.systemBars())
            restorePlayerWindow()
        }
    }

    // Engine still initializing (the off-main build above): hold the fullscreen frame with the same
    // centered spinner + "Connecting" the chrome shows pre-first-frame, so the open is one continuous
    // loading state instead of a blank flash. Hardware/gesture Back still works (the host's BackHandler
    // wraps this screen). Deliberately AFTER the orientation/immersive effect so the connecting frame is
    // already landscape + edge-to-edge.
    val engine = builtEngine
    val advisories = com.vortx.android.advisories.rememberPlayerAdvisories()
    val gamepad = rememberPlayerGamepadInput(hostActivity, controllerEnabled)
    val playbackKeys = remember(hostActivity) { PlaybackKeyInput() }
    DisposableEffect(playbackSessionKey, engine) {
        onDispose { cancelAddonSubtitlePreparation() }
    }
    // A player that can replace what it draws after the mount reads the timing state first (design S1).
    DisposableEffect(engine, subtitleTiming) {
        engine?.subtitleTimingStateReader = { subtitleTiming.timingState }
        onDispose { engine?.subtitleTimingStateReader = null }
    }
    // One deadline per physical attempt, spanning null -> built publication. Key collection by the
    // actual engine so a replacement cannot consume a retained settled value from its predecessor.
    val startupWindow = remember(engineHolder, subtitleProfileRevision) { StartupCoverWindow(SystemClock.elapsedRealtime()) }
    val playerState = key(engine) {
        if (engine == null) PlayerState(startupEvidence = PlaybackStartupEvidence.AWAITING)
        else engine.state.collectAsStateWithLifecycle().value
    }
    val problem = rememberPlaybackProblem(engineHolder, originalPlaybackOwner, engine, isTvPlayer, controlSheet,
        enabled = !playerExitRequested && !controlsLocked,
        privatePlayback = playable.privateSession != null || currentPlayable.privateSession != null)
    if (engine == null) {
        ConnectingPlayer(modifier, gamepad, controllerEnabled, startupWindow, subtitleProfileRevision,
            playerExitRequested, hostActivity, currentPlayable, emberAccent, problem)
        return
    }

    // What subtitle timing may do with this engine now. Media3 shifts only the overlay it draws external
    // subtitles on, never a track of the file, and cannot check timing (design S1): it shows original timing.
    fun subtitleTimingCapabilities(): SubtitleTimingCapabilities {
        return SubtitleTimingCapabilities(
            settingOn = TrackPreferencesStore(context).autoSubtitleTiming,
            communityGate = com.vortx.android.config.RemoteConfig.isFeatureOn(SubtitleTimingContract.REMOTE_GATE,
                com.vortx.android.config.RemoteConfigDefaults.FEATURE_SUBTITLE_SYNC),
            playerCanCheck = engine.canCheckSubtitleTiming,
            embeddedDelay = engine.embeddedSubtitleDelayAvailable,
            externalDelay = engine.externalSubtitleDelayAvailable,
        )
    }

    var routeChangedAtMs by remember(engine) { mutableStateOf(0L) }
    // Held outside the effect so the watchdog / trickplay samplers below can read the settle window;
    // same atomic-holder pattern as engineHolder (no recomposition on AFR state).
    val afrHolder = remember { AtomicReference<AfrController?>(null) }

    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindEngineLifecycleEffects() {
        // Drive the engine against the host lifecycle: drop decode / pause when backgrounded, resume when it
        // returns, release on destroy. Matches the Apple player's enterBackground/enterForeground.
        DisposableEffect(lifecycleOwner, engine) {
            val observer = LifecycleEventObserver { _, event ->
                when (event) {
                    Lifecycle.Event.ON_STOP -> {
                        playbackIntent.setBlocked(
                            PlaybackBlocker.BACKGROUND,
                            pauseWhenBackgrounded(),
                        )
                        engine.onEnterBackground()
                    }
                    Lifecycle.Event.ON_START -> if (playbackIntent.isBound(engine)) {
                        if (engine.audioOutputModeAvailable) engine.setAudioOutputMode(audioOutputMode)
                        engine.onEnterForeground()
                        playbackIntent.setBlocked(PlaybackBlocker.BACKGROUND, false)
                        playbackIntent.reapplyIfBound(engine, pauseOnly = true)
                    }
                    // Release through the holder's single atomic claim, so a destroy-then-dispose pair can
                    // never double-release the same native engine.
                    Lifecycle.Event.ON_DESTROY -> releaseBoundEngine()
                    else -> Unit
                }
            }
            lifecycleOwner.lifecycle.addObserver(observer)
            onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
        }

        // WHY audit 05.4: player-scoped runtime pressure must reach the live engine, not only the next load.
        // UI_HIDDEN alone is not pressure; RUNNING_LOW/CRITICAL and background pressure levels shed once.
        DisposableEffect(context, engine) {
            val appContext = context.applicationContext
            val callbacks = object : ComponentCallbacks2 {
                override fun onTrimMemory(level: Int) {
                    if (
                        level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW ||
                        level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
                        level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND
                    ) {
                        engine.onTrimMemory(level)
                    }
                }

                override fun onLowMemory() {
                    engine.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL)
                }

                override fun onConfigurationChanged(newConfig: Configuration) = Unit
            }
            appContext.registerComponentCallbacks(callbacks)
            onDispose { appContext.unregisterComponentCallbacks(callbacks) }
        }

        // REAPPLY THE AUDIO POLICY WHEN THE ROUTE CHANGES MID-PLAY (audit 08.1). The policy ran at init and
        // explicit picks only, so plugging in or dropping BT/WiFi/headphones kept the stale output mode until
        // the next manual action. The monitor coalesces device add/remove + BECOMING_NOISY bursts into one
        // callback; we re-run the same engine seam the picker uses, which re-reads the current route.
        DisposableEffect(lifecycleOwner, engine) {
            val routeMonitor = AudioRouteMonitor(context, onRouteInvalidated = {
                engine.invalidateVolumeBoost()
                routeChangedAtMs = SystemClock.elapsedRealtime()
            }) {
                if (playbackIntent.isBound(engine)) {
                    if (engine.audioOutputModeAvailable) engine.setAudioOutputMode(audioOutputMode)
                    if (engine.audioDelayAvailable && !privateSound && originalPlaybackOwner?.isActive == true) {
                        outputDelay.refresh(engine)
                    }
                    playbackIntent.reapplyIfBound(engine, pauseOnly = true)
                }
            }
            lifecycleOwner.lifecycle.addObserver(routeMonitor)
            onDispose {
                lifecycleOwner.lifecycle.removeObserver(routeMonitor)
                routeMonitor.stop()
            }
        }

        // MATCH FRAME RATE (AFR). When enabled, switch the display mode to match the source's frame rate once
        // the engine reports it, and revert on player exit. The controller polls the live engine for the rate
        // and is a fail-soft no-op on a panel that exposes no matching mode (phones), so this single hook is
        // safe on every device. Keyed on the engine so a source/engine switch re-matches for the new stream.
        // Mirrors the Apple TV HDRDisplayMode Match-Frame-Rate path; same preference key across all apps.
        DisposableEffect(engine, hostActivity, playbackSessionKey, isTvPlayer) {
            val activity = hostActivity
            val controller = if (activity != null && MatchFrameRateSetting.isEnabled(context)) {
                val afr = if (isTvPlayer && !currentPlayable.isLive) {
                    val displayLoad = engine.displayLoad()
                    AfrController(activity, playbackIntent) {
                        engineHolder.get() === engine && playbackIntent.isBound(engine) &&
                            displayLoad != null && engine.displayLoad() == displayLoad &&
                            sourceSwitchState.sessionKey == playbackSessionKey && !playerExitRequested &&
                            originalPlaybackOwner?.isActive == true
                    }
                } else AfrController(activity)
                afr.also { it.start(engine) }
            } else {
                null
            }
            afrHolder.set(controller)
            onDispose { controller?.stop(); afrHolder.set(null) }
        }
    }
    BindEngineLifecycleEffects()

    val latestState by rememberUpdatedState(playerState)

    // Automatic skip is a position-driven, media-scoped state machine. The state is keyed by the
    // stable title/episode identity (not the source session or URL), so a same-media source failover
    // retains cancel/completed memory while a new episode gets a clean lifecycle. Every transport seek
    // below goes through the local choke point, which invalidates a pending countdown before moving the
    // playhead. The policy itself is pure and never owns a wall-clock timer.
    val autoSkipIdentity = autoSkipMediaIdentity(currentPlayable)
    var autoSkipCountdown by remember(autoSkipIdentity) {
        mutableStateOf(AutoSkipCountdownState())
    }
    var autoSkipDecision by remember(autoSkipIdentity) {
        mutableStateOf<AutoSkipCountdownDecision>(AutoSkipCountdownDecision.Idle)
    }
    val skipStore = remember(autoSkipIdentity) { TrackPreferencesStore(context.applicationContext) }
    var autoSkipKinds by remember(skipStore) { mutableStateOf(skipStore.autoSkipKinds) }
    var autoSkipDelaySeconds by remember(autoSkipIdentity) {
        mutableStateOf(PlaybackBehaviorSettings.autoSkipDelaySeconds(context.applicationContext))
    }
    // A pending user seek supersedes a held tap before the engine reports its new position.
    // Timing corrections and delay preference changes are independent of transport seeks.
    var skipSeekRevision by remember(playbackSessionKey, engine) { mutableStateOf(0L) }

    // The overlay can disappear before a seek. Keep only the revision history here.
    // The visible buffering overlay alone owns the sampler and the displayed facts.
    val readWindowHistory = remember(engine, currentPlayable.torrentObservation) {
        ReadWindowHistory(ReadRevision(0L, engine.state.value.seekLoad))
    }
    fun readRevision(): ReadRevision? {
        val state = engine.state.value
        return if (state.seekPending) null else ReadRevision(skipSeekRevision, state.seekRevision)
    }
    if (currentPlayable.torrentObservation != null) {
        LaunchedEffect(readWindowHistory, skipSeekRevision, playerState.seekRevision, playerState.seekPending) {
            readWindowHistory.observe(readRevision(), SystemClock.elapsedRealtime())
        }
    }
    var activeDownloadedEnd by remember(playbackSessionKey, engine) {
        mutableStateOf<DownloadedNaturalEndAdmission?>(null)
    }
    var downloadedEndRevision by remember(playbackSessionKey, engine) { mutableStateOf(0L) }

    fun invalidateDownloadedEnd() {
        val admission = activeDownloadedEnd ?: return
        admission.retire()
        activeDownloadedEnd = null
        downloadedEndRevision += 1
    }

    fun invalidateAutoSkipPending(positionMs: Long = latestState.positionMs) {
        val next = autoSkipCountdown.detachedCopy()
        AutoSkipCountdownPolicy.invalidatePending(next, positionMs)
        autoSkipCountdown = next
        autoSkipDecision = AutoSkipCountdownDecision.Idle
    }

    fun seekLocalTo(positionMs: Long) {
        invalidateDownloadedEnd()
        invalidateAutoSkipPending(engine.state.value.positionMs)
        skipSeekRevision++
        engine.seekTo(positionMs)
        subtitleTimingSeeks.tryEmit(positionMs)
    }

    val viewerEndSeek = remember(playbackSessionKey, engine) { ViewerEndSeek() }
    val rewindInput = remember(playbackSessionKey, engine) { RewindInput() }
    fun userSeekLocalBy(deltaMs: Long) {
        invalidateDownloadedEnd()
        val state = engine.state.value
        invalidateAutoSkipPending(state.positionMs)
        skipSeekRevision++
        val deferred = mountedSource.episodeResume?.deferredSeekBy(state, deltaMs)
        if (deferred != null) {
            if (deltaMs < 0) rewindInput.manual { engine.seekTo(deferred) } else engine.seekTo(deferred)
        } else if (deltaMs < 0) rewindInput.manual { engine.seekBy(deltaMs) } else engine.seekBy(deltaMs)
        val after = engine.state.value
        viewerEndSeek.issued(state, after, playbackIntent.snapshot())
        if (after.seekRevision == state.seekRevision) return
        val predicted = (after.seekTargetMs ?: deferred ?: after.seekLandingMs
            ?: boundedSeekBy(state.positionMs, deltaMs, state.durationMs)).coerceIn(0L, 86_400_000L)
        mountedSource.episodeResume?.viewerSeek(state, after, predicted)
        subtitleTimingSeeks.tryEmit(predicted)
        partyPublisher.get()?.invoke("seek", predicted)
    }
    fun userSeekLocalTo(positionMs: Long) {
        val before = engine.state.value
        seekLocalTo(positionMs)
        val after = engine.state.value
        viewerEndSeek.issued(before, after, playbackIntent.snapshot())
        mountedSource.episodeResume?.viewerSeek(before, after, positionMs)
        partyPublisher.get()?.invoke("seek", positionMs)
    }
    fun userSetPlaying(playing: Boolean) {
        if (playing) invalidateDownloadedEnd()
        if (playing) playbackIntent.userPlay() else playbackIntent.userPause()
        partyPublisher.get()?.invoke(if (playing) "play" else "pause", engine.state.value.positionMs)
    }
    fun userTogglePlayback() {
        userSetPlaying(playbackIntent.snapshot().playOnToggle(engine.state.value.isPaused))
    }

    fun setPlayerSpeed(value: Float) {
        showControls()
        speed = value
        engine.setPlaybackSpeed(value)
    }

    val pictureZoom = remember(engine, playbackSessionKey, sourceSwitchState.revision, lifecycleOwner) {
        val revision = sourceSwitchState.revision
        PlayerPictureZoom(current = {
            sourceSwitchState.revision == revision &&
            engineHolder.get() === engine && originalPlaybackOwner?.isActive == true &&
                sourceSwitchState.sessionKey == playbackSessionKey && !sourceSwitchState.isSwitching &&
                !playerExitRequested && lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        }, apply = engine::setPictureZoom)
    }
    DisposableEffect(pictureZoom) {
        onDispose { pictureZoom.retire() }
    }

    fun setPlayerScaleMode(mode: VideoScaleMode) {
        pictureZoom.reset()
        showControls()
        scaleMode = mode
        if (currentPlayable.isLive) liveEdits?.fit(mode)
        else com.vortx.android.player.extras.AspectRatioSetting.setCurrent(context, mode)
    }

    // A source/session or engine replacement invalidates queued work but deliberately keeps the stable
    // media's cancelled/completed sets. Switching is also fenced before the new source is accepted.
    LaunchedEffect(playbackSessionKey, engine, forceExoPlayer, enginePreference) {
        invalidateAutoSkipPending(engine.state.value.positionMs)
    }
    LaunchedEffect(sourceSwitchState.isSwitching) {
        if (sourceSwitchState.isSwitching) invalidateAutoSkipPending(engine.state.value.positionMs)
    }

    val sceneGuard = remember(engine, playbackSessionKey, playerState.seekLoad) { SceneGuard(playerState.seekRevision) }
    val liveSceneGuard by rememberUpdatedState(sceneGuard)
    DisposableEffect(sceneGuard) { onDispose { sceneGuard.close() } }

    // Set the live volume from the slider / swipe (0..100), persist it, and un-mute on any raise above 0
    // (moving the control is an intent to hear audio). Mirrors Apple `setPlayerVolume`.
    fun setPlayerVolume(v: Double) {
        liveSceneGuard.manualSound()
        val clamped = soundRules.limit(v)
        playerVolume = clamped
        engine.setVolume(clamped)
        if (!privateSound) PlayerVolumeSettings.setVolume(context, clamped)
        if (clamped > 0.0 && playerMuted) {
            playerMuted = false
            engine.setMuted(admission.verifyingDecoder)
            if (!privateSound) PlayerVolumeSettings.setMuted(context, false)
        }
    }
    // Unmuting a silent level restores only as far as the viewer's player limit.
    fun togglePlayerMute() {
        val next = !playerMuted && !liveSceneGuard.muting
        liveSceneGuard.manualSound()
        playerMuted = next
        engine.setMuted(next || admission.verifyingDecoder)
        if (!privateSound) PlayerVolumeSettings.setMuted(context, next)
        if (!next && playerVolume <= 0.0) {
            playerVolume = soundRules.ceiling.toDouble()
            engine.setVolume(playerVolume)
            if (!privateSound) PlayerVolumeSettings.setVolume(context, playerVolume)
        }
    }

    // STILL WATCHING re-arm: every interaction (any showControls / D-pad / transport action bumps
    // [controlsInteractionTick]) pushes the idle deadline forward, so an attended session never trips the
    // prompt. Mirrors Apple `noteInteraction`.
    LaunchedEffect(controlsInteractionTick) {
        idleDeadline[0] = SystemClock.elapsedRealtime() + StillWatchingSettings.IDLE_TIMEOUT_MS
    }
    // BINGE BOUNDARY: this playback was reached by N back-to-back auto-advances with no interaction, so
    // pause and ask instead of rolling on. Runs once at mount; the host resets its streak via
    // [onBingePrompted]. Mirrors Apple presenting the prompt at the binge boundary (PlayerScreen.swift:2065).
    LaunchedEffect(playbackSessionKey) {
        if (StillWatchingPolicy.shouldPromptOnBinge(stillWatchingEnabled, autoAdvanceCount, stillWatchingAfterEpisodes)) {
            onBingePrompted()
            playbackIntent.setBlocked(PlaybackBlocker.STILL_WATCHING, true)
            stillWatchingPrompt = true
        }
    }
    // Keying the resolver job by the exact authority cancels it when the outer playback session or request
    // changes. The token check below is the authoritative defense if a resolver ignores cancellation.
    val awaitingQuality by admission.pending
    val pendingSourceSwitch = sourceSwitchState.pendingSwitch
    LaunchedEffect(pendingSourceSwitch?.authority) {
        val pending = pendingSourceSwitch ?: return@LaunchedEffect
        cancelAddonSubtitlePreparation()
        val resolver = currentOnSwitchSource
        val playAdmission: (() -> Boolean)? = if (pending.automatic) null else {
            { sourceSwitchCoordinator.isCurrent(pending.authority) && pending.providerGesture?.invoke() == true }
        }
        resolveAndApplyPlayerSourceSwitch(
            coordinator = sourceSwitchCoordinator,
            pending = pending,
            resolver = { source ->
                if (pending.automatic && source !in currentAutomaticSwitches(listOf(source))) {
                    Result.failure(IllegalStateException("Choose another source to continue."))
                } else {
                    resolver?.invoke(source, playAdmission, pending.automatic) ?: Result.failure(IllegalStateException())
                }
            },
            currentState = { sourceSwitchState },
            latestPositionMs = { admission.position.positionMs },
            publishState = { replacement, acknowledgePublished ->
                val previous = sourceSwitchState
                // Keep the old frame alive while resolving, then cut its audio at the linearized
                // accepted replacement boundary. An already-paused viewer remains paused.
                if (replacement.revision > sourceSwitchState.revision) {
                    downloadBoundaryFence.invalidate()
                    playbackIntent.unbind(engine)
                    engine.pause()
                    videoPublication.publish(replacement.playable)
                }
                sourceSwitchState = replacement
                acknowledgePublished()
                ServerSwitchHistory.publish(previous, replacement, currentOnServerSourceSwitched)
            },
        )
    }
    // In-player EPISODE switch resolver: same coordinator/authority machinery as the source switch, but
    // the accepted episode starts from the top and notifies the host so it opens a fresh history session.
    LaunchedEffect(outerPlaybackSessionId, episodeHandoffRequest?.sequence) {
        val request = episodeHandoffRequest ?: return@LaunchedEffect
        if (playerExitRequested) return@LaunchedEffect
        if (episodeEnd != null && !episodeEnd.accepts(request.episode)) {
            currentOnEpisodeHandoffQueued(request.sequence)
            if (episodeEnd.terminal?.invoke() == true) retirePlayer()
            return@LaunchedEffect
        }
        sourceSwitchCoordinator.beginEpisodeRequest(sourceSwitchState, request.episode, fromEnd = true)?.let { authority ->
            cancelAddonSubtitlePreparation()
            sourceTerminalFence.reopenManualRetry(sourceSwitchState.revision)
            sourceSwitchState = beginPlayerEpisodeSwitch(sourceSwitchState, request.episode, authority, request.automatic,
                providerGesture = request.providerGesture, advance = true)
        }
        // Drain a superseded offer as well, without touching the resolver that won.
        currentOnEpisodeHandoffQueued(request.sequence)
    }
    val episodeAudio = remember(playbackSessionKey) {
        if (!isLocalSession && currentPlayable.privateSession == null && currentPlayable.watchPartyVideoId != null &&
            currentPlayable.playbackContext?.isSeriesEpisode == true &&
            WatchedRelease.observeEpisodeAudio(sourceSwitchState.currentSource, currentPlayable.episodeTitle))
            EpisodeAudioReceipt(currentPlayable) else null
    }
    val pendingEpisodeSwitch = sourceSwitchState.pendingEpisodeSwitch
    LaunchedEffect(pendingEpisodeSwitch?.authority) {
        val pending = pendingEpisodeSwitch ?: return@LaunchedEffect
        val resolver = currentOnSwitchEpisode
        val outgoingRevision = sourceSwitchState.revision
        val playAdmission: (() -> Boolean)? = if (pending.automaticResolution || pending.providerGesture == null) null else {
            { sourceSwitchCoordinator.isCurrent(pending.authority) && pending.providerGesture?.invoke() == true }
        }
        resolveAndApplyPlayerEpisodeSwitch(
            coordinator = sourceSwitchCoordinator,
            pending = pending,
            resolver = { episode ->
                val confirmedEnglish: ((Playable) -> Boolean)? = if (pending.advance && !pending.retry &&
                    !isLocalSession && currentPlayable.privateSession == null) { mounted ->
                    !playerExitRequested && sourceSwitchCoordinator.isCurrent(pending.authority) &&
                        sourceSwitchState.pendingEpisodeSwitch === pending && engineHolder.get() === engine &&
                        sourceSwitchState.playable === currentPlayable && episodeAudio?.acceptsCurrent(mounted) == true
                } else null
                resolver?.invoke(episode.id, playAdmission, pending.automaticResolution, pending.advance, confirmedEnglish, pending::resumeRequested) {
                    !playerExitRequested && !sourceSwitchState.playable.serverAccessEnded() &&
                        sourceSwitchCoordinator.isCurrent(pending.authority) &&
                        sourceSwitchState.pendingEpisodeSwitch === pending && sourceSwitchState.revision == outgoingRevision
                } ?: Result.failure(IllegalStateException())
            },
            currentState = { sourceSwitchState },
            followingHost = ::partyFollower,
            publishState = { accepted, acknowledgePublished ->
                val previous = sourceSwitchState
                if (accepted.revision > previous.revision) {
                    downloadBoundaryFence.invalidate()
                    playbackIntent.unbind(engine)
                    engine.pause()
                    videoPublication.publish(accepted.playable)
                }
                // The engine already opens exactly this episode (its prefetch arm): park it for the new key BEFORE
                // the key changes, so the old key's release finds an empty holder and never destroys the open.
                acceptedEpisodeReplacement(previous, accepted)?.let {
                    if (BingePrefetchCarry.parks(engine.adoptsNextEpisodePrefetch(it.playable)) {
                        engineHolder.compareAndSet(engine, null)
                    }) {
                        resourceReleaseGate.park(accepted.sessionKey, engine) { engine.release() }
                    }
                }
                sourceSwitchState = accepted
                acknowledgePublished()
                if (!playerExitRequested && pending.deniedAdvance(previous, accepted) &&
                    sourceSwitchCoordinator.isCurrent(pending.authority)) {
                    currentOnEpisodeSources(pending.episode.id)
                }
                acceptedEpisodeReplacement(previous, accepted)?.let { replacement ->
                    replacement.playable.mountIdentity?.let { mount ->
                        BingeHandoffTrace.recorder.bind(replacement.playable.url,
                            if (engine.opensFinalTransport(replacement.playable)) BingeHandoffTransport.FINAL else BingeHandoffTransport.ADDON,
                            mount)
                    }
                    currentOnEpisodeSwitched(replacement.playable, replacement.revision, pending.automatic)
                }
            },
        )
    }
    var chapters by remember(engine, playbackSessionKey) { mutableStateOf<List<PlayerChapter>>(emptyList()) }
    LaunchedEffect(engine, playbackSessionKey, playerState.durationMs > 0L) {
        if (playerState.durationMs <= 0L || chapters.isNotEmpty()) return@LaunchedEffect
        repeat(CHAPTER_READ_ATTEMPTS) { attempt ->
            val loaded = normalizePlayerChapters(engine.chapters())
            if (loaded.isNotEmpty()) {
                chapters = loaded
                return@LaunchedEffect
            }
            if (attempt + 1 < CHAPTER_READ_ATTEMPTS) delay(CHAPTER_READ_RETRY_MS)
        }
    }

    // Re-apply player-local controls when the live engine instance changes during a fail-soft demotion.
    // The new engine advertises its capabilities, so unsupported offsets remain honest no-ops.
    LaunchedEffect(engine) {
        // A replacement engine is a new load for subtitle timing: it draws no delay, attempt or correction of
        // the old one, and the viewer's saved timing comes back with the next mount (design 5.3, rule 6).
        subtitleTimingHost.load(subtitleTimingCapabilities())
        if (engine.audioOutputModeAvailable) {
            engine.setAudioOutputMode(audioOutputMode)
        }
        // Carry a chosen software-decode escape hatch across a fail-soft demotion / engine switch; the new
        // engine advertises whether it supports the toggle, so a rebuild to ExoPlayer is a safe no-op.
        if (engine.hardwareDecodingAvailable && !hardwareDecoding) {
            engine.setHardwareDecoding(false)
        }
    }

    // Every transport and history path uses the mounted source/episode owner, not receiver connectivity.
    val castManager = rememberCastManager()
    val castState by castManager.state.collectAsStateWithLifecycle()
    val castOwner = remember(playbackSessionKey) { java.util.UUID.randomUUID().toString() }
    val currentCastOwner by rememberUpdatedState(castOwner)
    val castOwned = castState.isConnected && castState.owner == castOwner

    var partyPanelOwner by remember(watchPartyRoom, engine, playbackSessionKey, sourceSwitchState.revision, subtitleSyncManager) {
        mutableStateOf<WatchPartyOwnerStamp?>(null)
    }
    val partyPanelOpen = partyPanelOwner != null
    val partySession = watchPartyRoom?.session
    val partyUi = partySession?.state?.collectAsStateWithLifecycle()?.value
    var castChooserOpen by remember(playbackSessionKey) { mutableStateOf(false) }
    val observedSeek = skipSeekRevision
    val observedSpeed = speed
    val watchRepeated = !isLocalSession && !currentPlayable.isLive && !currentPlayable.isTrailer &&
        !currentPlayable.isTorrent && !currentPlayable.viaStreamingServer &&
        (currentPlayable.url.startsWith("https://", true) || currentPlayable.url.startsWith("http://", true)) &&
        sourceSwitchState.currentSource != null && !sourceSwitchState.isSwitching && !playerExitRequested &&
        !castOwned && !castChooserOpen && !stillWatchingPrompt && canObserveLocalBuffering(partyUi?.phase, partyPanelOpen) &&
        controlSheet.value == ControlSheet.NONE &&
        !showSkipEditor && playerState.canSampleRepeatedBuffering()
    val window = remember(engine, playbackSessionKey, watchRepeated, skipSeekRevision, playerState.seekLoad,
        playerState.seekRevision, speed) { if (watchRepeated) RepeatedBufferingWindow() else null }
    val stallError = rememberPlaybackStall(engine, playbackSessionKey, playerState, afrHolder, window, speed,
        intent = { playbackIntent.snapshot() },
        onRepeated = { sample ->
            // Reuse the existing owner-fenced, position-aware retry ladder. A forced pick keeps playing.
            if (engineHolder.get() !== engine || sourceSwitchState.sessionKey != playbackSessionKey ||
                sourceSwitchState.isSwitching || playerExitRequested || !currentPlayable.providerIsCurrent() ||
                !engine.state.value.confirmsStarvation(sample) || observedSeek != skipSeekRevision || observedSpeed != speed ||
                showSkipEditor || castChooserOpen || stillWatchingPrompt || controlSheet.value != ControlSheet.NONE ||
                !canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) ||
                castManager.state.value.let { it.isConnected && it.owner == castOwner }) {
                null
            } else if (!currentPlayable.userForcedSource && currentOnSourceFailed != null) {
                DiagnosticsLog.log("playback", "repeated buffering with very little progress")
                true
            } else {
                android.widget.Toast.makeText(context, "This source keeps buffering. Try another in Sources.",
                    android.widget.Toast.LENGTH_LONG).show()
                false
            }
        },
    )
    // RUNTIME-MISMATCH = BAD SOURCE (the trust fix). "The file ended" must not mean "the episode was
    // watched": a removed/not-in-debrid episode often resolves to a ~10s junk/sample file that plays
    // cleanly to EOF, which used to mark the episode watched and auto-advance past it. The ground
    // truth is [Playable.expectedDurationMs] (the catalog metadata runtime, attached at resolve
    // time); the file's own demuxed duration is compared against it via [isJunkDuration]:
    //   - EARLY: the moment the engine reports a real duration (available once demuxed, well before
    //     the junk finishes playing), an implausibly short file is condemned on the spot -- the 10s
    //     ideally never really plays. The engine is paused so the junk can't keep rolling (and can't
    //     reach EOF) while the host swaps sources.
    //   - EOF BACKSTOP: the last playhead must reach the final tail of the actual file. A plausible
    //     duration alone cannot prove that the decoder played to the end.
    // With no expected runtime (ad-hoc plays, downloads) the check keeps a two-minute minimum for
    // unverified runtimes. Live streams and trailers are exempt.
    // The verdict is terminal for this file by construction (metadata and the demuxed length cannot
    // change), so unlike [stallError] it never self-clears. A [Playable.userForcedSource] play (the
    // viewer's own pick off the manual fallback) is exempt from the VERDICT -- their warned, explicit
    // choice must play -- while the never-poison writeback gates below stay in force regardless.
    var runtimeMismatch by remember(playbackSessionKey) { mutableStateOf(false) }
    var qualityMismatch by remember(playbackSessionKey) { mutableStateOf(false) }
    val knownAudioMismatch by admission.audioFailure
    LaunchedEffect(playerState.durationMs, playerState.durationEstimated, playbackSessionKey) {
        if (runtimeMismatch || currentPlayable.userForcedSource) return@LaunchedEffect
        val sample = latestState
        val fileMs = sample.durationMs
        if (sample.durationEstimated || fileMs <= 0L) return@LaunchedEffect
        if (isJunkDuration(fileMs, currentPlayable)) runtimeMismatch = true
    }
    // Stop the condemned file immediately: pausing keeps it from playing (or EOF-ing) under the
    // error surface while the host's retry ladder resolves the next source. Only the mismatch pauses
    // here -- an engine error is already dead, and a stall verdict may still self-heal (see the
    // watchdog above), so neither is touched (the #76 semantics stay exactly as they were).
    LaunchedEffect(runtimeMismatch) {
        if (runtimeMismatch) playbackIntent.setSourceTerminal(true)
    }

    // mpv publishes a terminal only after its synchronized demotion opportunities resolve. Therefore the
    // UI consumes a definitive engine verdict with no timer and never starts the source ladder for an
    // old engine that requested same-source Media3 fallback.
    LaunchedEffect(
        engine,
        playerState.engineFallbackReason,
    ) {
        if (shouldDemoteEngine(playerState.engineFallbackReason, alreadyDemoted = forceExoPlayer)) {
            // Never reopen a refused delivery on the other engine at its old start position.
            if (currentPlayable.isTrailer && currentPlayable.manualTrailerDelivery()?.refused() == true) return@LaunchedEffect
            playbackIntent.setSourceTerminal(false)
            engineSwitchResumeMs[0] = mountedSource.retryPosition(playerState.positionMs)
            episodeAudio?.beforeEngineFallback()
            forceExoPlayer = true
        }
    }
    // The one committed error verdict everything downstream renders and gates on.
    val effectiveError = playerState.hasError || stallError || runtimeMismatch || knownAudioMismatch || qualityMismatch
    BingeHandoffFrameEffect(currentPlayable.url, currentPlayable.mountIdentity, playerState.startupEvidence)
    LaunchedEffect(playerState.hasEnded, effectiveError) {
        playbackIntent.setSourceTerminal(playerState.hasEnded || effectiveError)
    }
    // Which failure class ended this source, for the diagnostic log (no title, URL or source name).
    LaunchedEffect(playbackSessionKey, effectiveError) {
        if (!effectiveError || currentPlayable.privateSession != null) return@LaunchedEffect
        val reason = when {
            playerState.hasError -> "engine_error"
            stallError -> "stall"
            runtimeMismatch -> "runtime_mismatch"
            qualityMismatch -> "quality_mismatch"
            else -> "audio_mismatch"
        }
        DiagnosticsLog.log("playback", "source_failed reason=$reason engine=${engine?.javaClass?.simpleName ?: "none"} " +
            "position_s=${playerState.positionMs / 1000} local=$isLocalSession")
    }

    // STILL WATCHING idle guard: a single long-lived poll re-checks the deadline; when the session looks
    // unattended AND is actually playing (never paused / buffering / errored / already-prompting), pause and
    // raise the prompt. Mirrors Apple `startIdleWatch` / `maybePromptStillWatching`.
    LaunchedEffect(playbackSessionKey) {
        while (true) {
            delay(StillWatchingSettings.IDLE_POLL_MS)
            val s = latestState
            val shouldPrompt = StillWatchingPolicy.shouldPromptOnIdle(
                enabled = stillWatchingEnabled,
                alreadyPrompting = stillWatchingPrompt,
                // A duration or a non-zero position both prove real playback started (mpv/ExoPlayer publish
                // one or the other once the first frame lands).
                hasStartedPlaying = s.durationMs > 0L || s.positionMs > 0L,
                isPaused = s.isPaused,
                isBuffering = s.isBuffering,
                hasError = effectiveError,
                nowMs = SystemClock.elapsedRealtime(),
                idleDeadlineMs = idleDeadline[0],
            )
            if (shouldPrompt) {
                playbackIntent.setBlocked(PlaybackBlocker.STILL_WATCHING, true)
                stillWatchingPrompt = true
            }
        }
    }

    val progressTimeline = remember(castOwner) {
        PlayerProgressTimeline(castOwner, originalPlaybackOwner,
            admitted = { currentPlayable.privateSession == null && currentCastOwner == castOwner && withCurrentSubtitleOwnerState { true } &&
                !currentPlayable.serverAccessEnded() && ServerSwitchHistory.admits(playbackSessionKey,
                    sourceSwitchState.sessionKey, engineHolder.get() === engine, engine.state.value.startupEvidence) },
            valid = { pos, dur -> !awaitingQuality && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch &&
                (canReportPlayerProgress(currentPlayable, pos, dur) || engine.state.value.let { live ->
                    live.durationEstimated && live.positionMs == pos && live.durationMs == dur &&
                        live.canReportLocalProgress(currentPlayable)
                }) },
            emit = { currentOnProgress(it) },
            mountedState = {
                if (playbackSessionKey.ownsPlaybackReceipt(sourceSwitchState.sessionKey, engineHolder.get() === engine))
                    engine.state.value else null
            }).also {
                it.episodeResume = mountedSource.episodeResume
                it.viewerEndSeek = viewerEndSeek
            }
    }
    val streamCastable = CastEligibility.isCastable(currentPlayable)
    var castReturnPending by remember(castOwner) { mutableStateOf(false) }
    // The receiver can confirm and disconnect while the lifecycle collector is stopped or
    // before the next frame. Transfer transport in the same callback as its confirmed clock.
    fun handleCastTransport(active: Boolean) {
        if (preparePlayerExit.get() == null || currentCastOwner != castOwner ||
            sourceSwitchState.sessionKey != playbackSessionKey || engineHolder.get() !== engine ||
            !playbackIntent.isBound(engine)) return
        // A failed switch keeps this decoder. Retain its blocker and receipt together until
        // the outcome is known. A replacement gets a new owner, and a new Cast supersedes this one.
        castReturnPending = !active && sourceSwitchState.isSwitching
        if (castReturnPending || active == (PlaybackBlocker.CAST in playbackIntent.snapshot().blockers)) return
        if (active) {
            invalidateAutoSkipPending(engine.state.value.positionMs)
            playbackIntent.setBlocked(PlaybackBlocker.CAST, true)
        } else {
            val handback = castManager.takeHandback(castOwner)
            if (handback != null && withCurrentSubtitleOwnerState { true } && currentPlayable.providerIsCurrent()) {
                val ticket = progressTimeline.beginLocalResume(engine, engine.state.value)
                seekLocalTo(handback.positionMs)
                ticket?.issued(engine.state.value)
                playbackIntent.finishCast(engine, handback.localIntentAtLoad, handback.wantsPlay)
            } else {
                playbackIntent.setBlocked(PlaybackBlocker.CAST, false)
            }
        }
    }

    LaunchedEffect(castManager, castOwner, currentPlayable, streamCastable, engine, playbackIntent) {
        if (currentPlayable.privateSession != null) return@LaunchedEffect
        castManager.setNowPlaying(owner = castOwner,
            playable = if (streamCastable) currentPlayable else null,
            positionProvider = { engine.state.value.positionMs.coerceAtLeast(0L) },
            localIntentProvider = playbackIntent::localIntentToken,
            localSeekProvider = { progressTimeline.localCastStart(engine.state.value.castSeekStamp(skipSeekRevision)) },
            autoplayProvider = { playbackIntent.snapshot().shouldPlay && !engine.state.value.isPaused && !engine.state.value.hasEnded },
            isCurrent = { currentCastOwner == castOwner && sourceSwitchState.sessionKey == playbackSessionKey &&
                withCurrentSubtitleOwnerState { true } && currentPlayable.providerIsCurrent() && CastEligibility.isCastable(currentPlayable) },
            transferReady = { !playerExitRequested && !sourceSwitchState.isSwitching &&
                engineHolder.get() === engine && playbackIntent.isBound(engine) },
            observedVideo = {
                val active = engine.state.value
                active.startupEvidence != PlaybackStartupEvidence.AUDIO_ONLY &&
                    (active.startupEvidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
                        active.metadata.width > 0 && active.metadata.height > 0)
            },
            timeline = { point, active, resume ->
                progressTimeline.remote(point, active, resume)
                handleCastTransport(active)
            })
        // Rebinding a mounted decoder during an existing remote session has no new status edge.
        val current = castManager.state.value
        if (current.isConnected && current.owner == castOwner) handleCastTransport(true)
    }
    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindResumeEffects() {
        LaunchedEffect(castReturnPending, sourceSwitchState.isSwitching, castOwner, engine) {
            if (castReturnPending && !sourceSwitchState.isSwitching) {
                val current = castManager.state.value
                handleCastTransport(current.isConnected && current.owner == castOwner)
            }
        }
        val latestFailure by rememberUpdatedState(effectiveError)
        DisposableEffect(castManager, castOwner, progressTimeline, playbackIntent, engine) {
            val beforeExit: (Boolean) -> Unit = { viewerExit ->
                castManager.leavePlayer(castOwner)
                progressTimeline.exit(engine.state.value, currentPlayable, viewerExit && !latestFailure)
                progressTimeline.close()
            }
            preparePlayerExit.set(beforeExit)
            onDispose {
                // An exit consumed this hook already. Releasing CAST then would wake the outgoing decoder.
                if (preparePlayerExit.compareAndSet(beforeExit, null)) {
                    playbackIntent.setBlocked(PlaybackBlocker.CAST, false)
                }
            }
        }
        // Seek acceptance is a current-engine telemetry event, not a throttled history tick. The ticket
        // captures the mounted generation and exact pre-seek state; stale/buffering/old-engine samples fail.
        LaunchedEffect(progressTimeline, engine, castOwner, awaitingQuality) {
            engine.state.collect { sample ->
                viewerEndSeek.observe(sample)
                if (!playerExitRequested && !sourceSwitchState.isSwitching &&
                    (!partyFollower() || mountedSource.episodeResume?.passive == true) &&
                    builtEngine === engine && engineHolder.get() === engine && currentCastOwner == castOwner) {
                    progressTimeline.resumeEpisode(sample, engineHolder) { target ->
                        engine.seekTo(target)
                        engine.state.value
                    }
                }
                val ticket = progressTimeline.localResumeTicket ?: return@collect
                if (builtEngine !== engine || engineHolder.get() !== engine || currentCastOwner != castOwner) return@collect
                if (sample.isRejectedPlayerEnd(currentPlayable)) return@collect
                progressTimeline.acknowledgeLocalResume(ticket, engine, castOwner, sample,
                    sample.positionMs, sample.durationMs, sample.isBuffering)
            }
        }
    }
    BindResumeEffects()

    // The shell retains the room. Only this exact engine and source revision may control playback.
    // Android has no activeLoadToken: this uses the real engine identity + source session/revision.
    val partyGeneration = remember(watchPartyRoom, engine, playbackSessionKey, sourceSwitchState.revision) {
        java.util.UUID.randomUUID().toString()
    }
    val currentPartyOwner by rememberUpdatedState(newValue = {
        val auth = if (watchPartyRoom != null && watchPartyRoom.eligible() &&
            WatchPartyBeta.allowed(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, RemoteConfig::isFeatureOn))
            subtitleSyncManager?.captureWatchPartyAuth() else null
        val lifetime = auth?.let { partyProfileLifetime(it.accountId, it.profileId) }
        if (auth == null || lifetime == null || partyTitleToken == null ||
            currentPlayable.isTrailer || currentPlayable.isLive || currentPlayable.downloadedPlaybackAdmission != null ||
            !currentPlayable.providerIsCurrent() || currentPlayable.serverAccessEnded() ||
            playerExitRequested || castOwned || sourceSwitchState.isSwitching || effectiveError ||
            speed != 1.0f || engine.state.value.durationMs <= 0L || engine.state.value.hasEnded || engine.state.value.hasError ||
            !lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) ||
            builtEngine !== engine || engineHolder.get() !== engine || !withCurrentSubtitleOwnerState { true }
        ) null else WatchPartyOwnerStamp(partyGeneration, playbackSessionKey.outerSessionId, sourceSwitchState.revision,
            partyTitleToken, auth.accountId, auth.profileId, auth.ownerEpoch, lifetime)
    })
    val applyPartyControl by rememberUpdatedState<(WatchPartyWire.Control,
        com.vortx.android.party.WatchPartyApplyPermit, com.vortx.android.party.WatchPartyClientPolicy) -> Boolean>(
        newValue = { control, permit, policy ->
            // Consume once as STATE under the existing real account/profile admission. Native calls
            // remain outside owner monitors and retain the engine's original one-way liveness cell.
            val captured = currentPartyOwner()
            val consumed = captured != null && withCurrentSubtitleOwnerState {
                policy.consume(permit, captured, SystemClock.elapsedRealtime())
            }
            consumed && currentPartyOwner() == captured && withCurrentSubtitleOwner {
                val current = engine.state.value
                if (current.hasEnded || current.hasError || control.mediaId != partyTitleToken) false else {
                    // A later point in a longer cut is a valid room message. Consume it
                    // without ending this episode, changing play intent or losing the room.
                    val timing = partySession?.localTiming?.value
                    val adjustment = control.adjustment(current.positionMs, current.durationMs, timing)
                        ?: return@withCurrentSubtitleOwner true
                    // Still Watching blocks play separately. Leave progress alone until the next attended heartbeat.
                    if (!stillWatchingPrompt) {
                        progressTimeline.followHostClock(current)
                        adjustment.seekToMs?.let(::seekLocalTo)
                        partySession?.timingApplied(permit.owner, timing)
                    }
                    when (control.action) {
                        "play" -> playbackIntent.userPlay()
                        "pause" -> playbackIntent.userPause()
                    }
                    true
                }
            }
        },
    )
    val captureCurrentPartyLeaderControl by rememberUpdatedState(newValue = {
        val current = currentPartyOwner()
        val state = engine.state.value
        if (current == null || state.durationMs <= 0L || state.hasEnded || state.hasError) null
        else WatchPartyWire.Control(
            if (state.isPaused || state.isBuffering || !playbackIntent.snapshot().shouldPlay) "pause" else "play",
            current.titleToken, state.positionMs.coerceIn(0L, 86_400_000L),
            watchPartyRoom?.playbackSelection(currentPlayable.playbackContext, partySource(currentPlayable)))
    })
    // A TV entering through a secondary player route still has a read-only chat role.
    val television = remember(context, isTvPlayer) {
        isTvPlayer || (context.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_TYPE_MASK) ==
            android.content.res.Configuration.UI_MODE_TYPE_TELEVISION ||
            context.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_LEANBACK)
    }
    // Chat and pairing require an unlocked foreground player outside picture-in-picture.
    val currentChatAccess by rememberUpdatedState<(WatchPartyOwnerStamp) -> WatchPartyChat.Access?>(
        newValue = { owner ->
            val lifetime = partyProfileLifetime(owner.accountId, owner.profileId)
            if (!lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) ||
                hostActivity?.isInPictureInPictureMode != false || lifetime == null || lifetime !== owner.profileLifetime) null
            else WatchPartyChat.Access(if (television) WatchPartyChat.Device.TV else WatchPartyChat.Device.PHONE, lifetime)
        },
    )
    // Dispatch only after the session consumed an authenticated command on the original host socket.
    // This reuses the player's local intent and seek paths, including publication to the other viewers.
    val applyPhoneCommand by rememberUpdatedState<(WatchPartyOwnerStamp, String) -> Boolean>(
        newValue = { original, command ->
            !partyPanelOpen && !controlsLocked && !stillWatchingPrompt && !showSkipEditor && !castChooserOpen &&
                controlSheet.value == ControlSheet.NONE && subtitleTimingUi.ear == null &&
                currentPartyOwner() == original && currentChatAccess(original) != null &&
                !currentPlayable.serverAccessEnded() && partyPublisher.get() != null && withCurrentSubtitleOwner {
                    val current = engine.state.value
                    val intent = playbackIntent.snapshot()
                    if (current.hasEnded || current.hasError || current.durationMs <= 0 ||
                        current.positionMs !in 0 until current.durationMs || intent.sourceTerminal || intent.blockers.isNotEmpty() ||
                        engineHolder.get() !== engine || original.titleToken != partyTitleToken) false
                    else {
                        when (command) {
                            "play", "pause" -> userSetPlaying(command == "play")
                            else -> {
                                val target = phoneSeekTarget(command, current.positionMs, current.durationMs)
                                    ?: return@withCurrentSubtitleOwner false
                                userSeekLocalTo(target)
                            }
                        }
                        showControls()
                        true
                    }
                }
        },
    )
    val partyPlayer = remember(partyGeneration, partySession, playbackIntent) {
        WatchPartyPlayer(
            owner = { currentPartyOwner() },
            snapshot = { captureCurrentPartyLeaderControl() },
            apply = { control, permit, policy -> applyPartyControl(control, permit, policy) },
            phone = { original, command -> applyPhoneCommand(original, command) },
            waiting = { waiting ->
                if (waiting) playbackIntent.userPause()
                playbackIntent.setBlocked(PlaybackBlocker.WATCH_PARTY, waiting)
            },
        )
    }
    // Preserve the timer across engine changes. Revoke a follower even when it is already paused,
    // before a host heartbeat can resume it. End-of-episode sleep remains at the end-of-stream gate.
    val currentSleepParty by rememberUpdatedState(partySession)
    LaunchedEffect(sleepMinutes, playbackSessionKey) {
        val minutes = sleepMinutes ?: return@LaunchedEffect
        delay(minutes * 60_000L)
        val retiredFollower = currentSleepParty?.retireFollowerForSleep() == true
        if (retiredFollower || !latestState.isPaused) playbackIntent.userPause()
        sleepMinutes = null
    }

    val partyButtonFocus = remember { FocusRequester() }
    var restorePartyFocus by remember(partySession) { mutableStateOf(false) }
    LaunchedEffect(partyPanelOpen, restorePartyFocus) {
        if (!partyPanelOpen && restorePartyFocus) {
            restorePartyFocus = false
            androidx.compose.runtime.withFrameNanos { }
            runCatching { partyButtonFocus.requestFocus() }
        }
    }
    BindWatchPartyPlayer(partySession, partyPlayer, partyPublisher,
        enabled = partyPlayback,
        switching = sourceSwitchState.isSwitching || playerExitRequested || effectiveError || castOwned)

    fun evidenceActive() = !playerExitRequested && !castOwned && !effectiveError && !sourceSwitchState.isSwitching &&
        sourceSwitchState.sessionKey == playbackSessionKey && originalPlaybackOwner?.isActive == true &&
        builtEngine === engine && engineHolder.get() === engine &&
        !engine.state.value.hasError && !engine.state.value.hasEnded && engine.state.value.engineFallbackReason == null

    var gestureHud by remember(playbackSessionKey) { mutableStateOf<PlayerGestureHud?>(null) }
    // Keep the presentation effects in a separate method from the large player composition.
    @Composable
    fun rememberPicturePresentation(): PlayerPipHandle {
        DisposableEffect(lifecycleOwner, partySession, controlSheet) {
            val observer = LifecycleEventObserver { _, event ->
                if (event == Lifecycle.Event.ON_PAUSE) {
                    if (controlSheet.value == ControlSheet.BROWSE) controlSheet.value = ControlSheet.NONE
                    partyPanelOwner = null
                    partySession?.cancelConnecting()
                    partySession?.pauseChat()
                }
            }
            lifecycleOwner.lifecycle.addObserver(observer)
            onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
        }
        // Both compact presentations retain this exact source, engine, owner and local intent.
        val pip = rememberPlayerPip(
            engine, playbackSessionKey, playerState, playerAuthority, controlSheet, route = { routeChangedAtMs },
            solo = { canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) },
            local = { !castManager.state.value.isConnected && !castChooserOpen },
            current = {
                evidenceActive() && !stillWatchingPrompt && !controlsLocked && !awaitingQuality &&
                    sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                    sourceSwitchState.playable === currentPlayable && playbackIntent.isBound(engine) &&
                    currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                    withCurrentSubtitleOwnerState { true }
            },
            onToggleUserPlayback = ::userTogglePlayback, onSeek = ::userSeekLocalBy, onClose = ::exitPlayer,
        )
        // Crossing the PiP boundary: entering drops the chrome + any live gesture HUD (dead pixels in
        // the small window); expanding back restores the controls so the viewer lands oriented.
        LaunchedEffect(pip.isInPip) {
            if (pip.isInPip) {
                partySession?.pauseChat()
                if (controlSheet.value == ControlSheet.INFO) controlSheet.value = ControlSheet.NONE
                invalidateAutoSkipPending(engine.state.value.positionMs)
                controlsVisible = false
                gestureHud = null
            } else {
                showControls()
            }
        }
        return pip
    }
    val pip = rememberPicturePresentation()
    val showStartupCover = rememberStartupCoverWindow(startupWindow, subtitleProfileRevision,
        playerState.startupEvidence, allowed = !effectiveError && !playerExitRequested && !playerState.hasEnded && !pip.isInPip)
    // The fallback scan only reads the immutable handoff snapshot. Keep it off the first
    // frame and the main thread, and let an immediate menu open use that same snapshot.
    if (qualityOptions != null && currentOnSwitchSource != null && playerState.startupEvidence.canPrepareQualityMenu &&
        !playerExitRequested && !effectiveError && !castOwned && !playerState.hasEnded && !pip.isInPip
    ) {
        LaunchedEffect(playbackSessionKey, qualityOptions) {
            if (!qualityOptions.isInitialized()) withContext(Dispatchers.Default) { qualityOptions.value }
        }
    }
    val startupArtwork = rememberPlayerStartupArtwork(currentPlayable, startupWindow, subtitleProfileRevision,
        enabled = showStartupCover)
    // A local eligibility check only. Focusing or showing player controls must never probe the service.
    val partyEntryOwner = if ((controlsVisible || partyPanelOpen) && !controlsLocked && !pip.isInPip &&
        partySession != null) currentPartyOwner() else null
    // The chat toggle outlives chrome auto-hide but never outlives the consenting member.
    val sidebar = watchPartySidebar(watchPartyRoom, television) {
        !pip.isInPip && !partyPanelOpen && !controlsLocked && !showStartupCover && !stillWatchingPrompt &&
            !showSkipEditor && !castChooserOpen && controlSheet.value == ControlSheet.NONE &&
            subtitleTimingUi.ear == null && currentPartyOwner()?.let { currentChatAccess(it) } != null
    }
    val sidebarToggleFocus = remember { FocusRequester() }
    var sidebarFocused by remember(sidebar?.view?.ticket) { mutableStateOf(false) }
    LaunchedEffect(partyPanelOwner, partyEntryOwner) {
        if (partyPanelOwner != partyEntryOwner) partyPanelOwner = null
    }
    // No marker request on mount, focus or source change. A new file, engine, duration or viewer
    // retires both the one-playback permission and its server-only prompt boundaries.
    val serverReader = currentPlayable.serverSegmentReader(playerState.durationMs)?.takeIf {
        sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && !playerExitRequested &&
            builtEngine === engine && engineHolder.get() === engine && !sourceSwitchState.isSwitching &&
            !playerState.hasEnded && !effectiveError && !castOwned && withCurrentSubtitleOwnerState { true }
    }
    val currentServerReader by rememberUpdatedState(serverReader)
    var markerChoice by remember(playbackSessionKey, engine, serverReader) {
        mutableStateOf(ServerSegmentReader.Choice())
    }
    fun serverReaderCurrent(): Boolean = serverReader != null && currentServerReader === serverReader &&
        sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && !playerExitRequested &&
        sourceSwitchState.sessionKey == playbackSessionKey &&
        currentPlayable.serverSegmentReader(engine.state.value.durationMs) === serverReader &&
        builtEngine === engine && engineHolder.get() === engine && !sourceSwitchState.isSwitching &&
        !engine.state.value.hasEnded && !engine.state.value.hasError && !castOwned &&
        withCurrentSubtitleOwnerState { true }

    fun recoveryNext(requestedEnd: PlayerState? = null): Episode? {
        if (isLocalSession || currentOnSwitchEpisode == null || playerExitRequested || awaitingQuality ||
            knownAudioMismatch || qualityMismatch || sourceSwitchState.isSwitching ||
            sourceSwitchState.sessionKey != playbackSessionKey || sourceSwitchState.playable !== currentPlayable ||
            !sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) || originalPlaybackOwner?.isActive != true ||
            engineHolder.get() !== engine || !currentPlayable.providerIsCurrent() || currentPlayable.serverAccessEnded() ||
            sleepAtEpisodeEnd || controlsLocked || pip.isInPip || stillWatchingPrompt || castChooserOpen ||
            castManager.state.value.isConnected || !canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) ||
            stallError && requestedEnd != null) return null
        val live = engine.state.value
        if (requestedEnd == null) {
            if (!live.canOfferRecoveryNext(currentPlayable, stallError, admission.position.positionMs)) return null
        } else if (!viewerEndSeek.reached(requestedEnd, live, playbackIntent.snapshot())) return null
        return episodeEnd?.next()
    }

    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindSourceRecovery() {
        // BAD-SOURCE DISPATCH: hand the verdict to the host's auto-retry ladder exactly once per source.
        // Every bad-source class funnels through here -- a dead link (hasError), a silent stall
        // (stallError), a wrong/junk file (runtimeMismatch) -- so the ladder is the single recovery
        // path. With no [onSourceFailed] wired this is inert and the chrome's error overlay + manual
        // "Choose another source" behavior stays available.
        // A LOCAL session never feeds the ladder: the host's resolver belongs to whatever title its
        // detail surface holds, which for a download play can be a DIFFERENT streamed title -- retrying
        // it would resolve and play foreign sources over this session's file (AND-DL-01). The error
        // overlay remains the recovery surface.
        var sourceFailureDispatched by remember(playbackSessionKey) { mutableStateOf(false) }
        val reportRefusal by rememberUpdatedState(onTrailerRefused)
        LaunchedEffect(playbackSessionKey, effectiveError, sourceSwitchState.isSwitching, playerExitRequested,
            currentPlayable.isTrailer && playerState.hasEnded,
            currentPlayable.isTrailer && playerState.engineFallbackReason != null) {
            // A refused trailer can end without an engine error. Close only this mounted delivery,
            // before the ordinary end path, and never dispatch the feature's source resolver.
            if (currentPlayable.isTrailer) {
                val live = engine.state.value
                val failed = live.hasError || stallError || runtimeMismatch || knownAudioMismatch || qualityMismatch ||
                    live.engineFallbackReason != null && currentPlayable.manualTrailerDelivery()?.refused() == true
                if (currentPlayable.shouldCloseFailedTrailer(live.hasEnded, failed, live.positionMs, live.durationMs) &&
                    !sourceFailureDispatched && !playerExitRequested &&
                    !sourceSwitchState.isSwitching && !castOwned && engineHolder.get() === engine &&
                    sourceSwitchState.playable === currentPlayable && originalPlaybackOwner?.isActive == true &&
                    sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)) {
                    sourceFailureDispatched = true
                    val offer = currentPlayable.refusedTrailerOffer(live.hasEnded, failed)
                    if (offer != null && reportRefusal != null) reportRefusal?.invoke(offer)
                    else android.widget.Toast.makeText(context, R.string.card_trailer_unavailable, android.widget.Toast.LENGTH_SHORT).show()
                    currentOnError()
                }
                return@LaunchedEffect
            }
            if (
                !effectiveError || knownAudioMismatch || qualityMismatch || sourceFailureDispatched || isLocalSession ||
                    sourceTerminalFence.suppress(
                        revision = sourceSwitchState.revision,
                        replacementPending = sourceSwitchState.isSwitching,
                        terminal = effectiveError,
                    ) ||
                    playerExitRequested
            ) return@LaunchedEffect
            if (currentPlayable.serverPlaybackIssue()?.stopRetry == true || currentPlayable.serverAccessEnded()) return@LaunchedEffect
            val ownsFailure = !castOwned && !partyFollower() && engineHolder.get() === engine &&
                sourceSwitchState.playable === currentPlayable &&
                sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && originalPlaybackOwner?.isActive == true
            if (!ownsFailure && mountedSource.episodeResume?.protecting == true) return@LaunchedEffect
            if (ownsFailure) sourceOptions.observations?.failed(currentPlayable, runtimeMismatch, stallError)
            // Try a failed delivery once. A clean early EOF cannot be repaired by renewing its link.
            val nearEnd = recoveryNext() != null
            if (episodeStopAction(nearEnd, runtimeMismatch, currentPlayable.userForcedSource) != EpisodeStopAction.REFRESH ||
                nearEnd && !ownsFailure) return@LaunchedEffect
            // A wrong-length file will still be wrong after a link refresh. Only the failing
            // local decoder can authorize replacing its own delivery, including before first frame.
            val dispatch = currentOnSourceFailed?.let { failed ->
                val renewable = if (ownsFailure && !runtimeMismatch && (stallError || latestState.hasError)) currentPlayable else null
                { positionMs: Long -> failed(mountedSource.retryPosition(positionMs), renewable, nearEnd,
                    mountedSource.episodeResume?.pending == true) }
            } ?: return@LaunchedEffect
            if (currentPlayable.privateSession != null || pip.isInPip) return@LaunchedEffect
            sourceFailureDispatched = true
            if (!awaitingQuality && latestState.isRejectedPlayerEnd(currentPlayable)) {
                dispatch(progressTimeline.retryPositionMs(latestState, currentPlayable, admission.position.positionMs))
            } else {
                dispatch(admission.position.positionMs)
            }
        }
    }
    BindSourceRecovery()

    // The auto-hide countdown: runs only while the controls are up and playback is actually rolling.
    // Paused, buffering, or errored playback keeps the controls on screen (hiding them over a stall or a
    // dead frame would look like a hang); any state flip or interaction tick restarts the countdown.
    // On TV, let the viewer finish using a control sheet before restarting the countdown.
    val tvControlSheetOpen = isTvPlayer && controlSheet.value != ControlSheet.NONE
    val controlsAutoHideMs = if (isTvPlayer) TV_CONTROLS_AUTO_HIDE_MS else CONTROLS_AUTO_HIDE_MS
    LaunchedEffect(
        controlsVisible, controlsInteractionTick, playerState.isPaused, playerState.isBuffering,
        effectiveError, tvControlSheetOpen, controlsAutoHideMs, partyPanelOpen, sidebarFocused,
    ) {
        if (partyPanelOpen || (isTvPlayer && sidebarFocused)) return@LaunchedEffect
        if (!controlsVisible || playerState.isPaused || playerState.isBuffering || effectiveError || tvControlSheetOpen) {
            return@LaunchedEffect
        }
        delay(controlsAutoHideMs)
        controlsVisible = false
    }

    // The unlock affordance's own auto-hide: while locked, the small "Tap to unlock" pill stays up a
    // couple of seconds after each reveal (any tap/key re-reveals + re-arms via [unlockHintTick]),
    // then drops back to clean full-screen video.
    LaunchedEffect(controlsLocked, unlockHintVisible, unlockHintTick) {
        if (!controlsLocked || !unlockHintVisible) return@LaunchedEffect
        delay(UNLOCK_HINT_AUTO_HIDE_MS)
        unlockHintVisible = false
    }

    // The hidden-chrome D-pad seek pill auto-hides shortly after each nudge; a fresh nudge re-arms it via
    // [seekNudgeTick]. Kept brief -- the pill is a quick confirmation, not persistent chrome.
    LaunchedEffect(seekNudgeTick) {
        if (seekNudgeTargetMs == null) return@LaunchedEffect
        delay(SEEK_NUDGE_PILL_AUTO_HIDE_MS)
        seekNudgeTargetMs = null
    }

    // Look up enabled subtitle add-ons for this loaded title. Opening the subtitle sheet
    // can retry a failed provider once for this load, while keeping the rows already found.
    // The results list in the chrome's subtitle sheet under the embedded tracks; picking one mounts
    // it on the live engine. Each engine selects the exact requested file; the UI never guesses
    // identity from inventory count/order, which can change when unrelated sidecars finish.
    val trackSetup = remember(playbackSessionKey) {
        val store = TrackPreferencesStore(context, PerformanceMode.isConstrainedDevice(context))
        store.current to store.matchAudioSub
    }
    val titleTracks = remember(playbackSessionKey, playerState.audioTracks) {
        trackSetup.first.forTitle(currentPlayable, trackSetup.second, playerState.audioTracks)
    }
    val (trackPreferences, matchAudioSub) = titleTracks
    val preferAddonSubtitles = remember(playbackSessionKey) { TrackPreferencesStore(context).prefersAddonSubtitles }
    // Per-series subtitle memory (Apple SeriesSubtitleMemory): the next episode follows the viewer's last explicit
    // On/Off for this show. Series only; a movie keeps the global policy.
    val seriesSubtitleMemory = remember { com.vortx.android.sources.SeriesSubtitleMemory(context) }
    val subtitleSeriesKey = remember(playbackSessionKey) { seriesSubtitleKey(currentPlayable) }
    fun subtitleLoadDecision(audio: List<PlayerTrack>, subtitles: List<PlayerTrack>) = SeriesSubtitleContinuity.decide(
        audio, subtitles, trackPreferences, subtitleSeriesKey?.let(seriesSubtitleMemory::choice),
        preferAddonSubtitles, matchAudioSub)
    // The add-on/community auto path for this load, or null when it must not run. A remembered Off never fetches,
    // and a remembered language this file lacks is fetched in exactly that language despite the policy veto.
    fun automaticExternalSubtitleLanguages(audio: List<PlayerTrack>, subtitles: List<PlayerTrack>): List<String>? =
        SeriesSubtitleContinuity.externalLanguages(subtitleLoadDecision(audio, subtitles).external,
            { TrackSelector.wantsExternalSubtitle(audio, subtitles, trackPreferences, preferAddonSubtitles, matchAudioSub) },
            trackPreferences.subtitleLanguages)
    /** Explicit viewer picks only; automatic selections never reach this. */
    fun rememberSeriesSubtitle(language: String?, kind: com.vortx.android.sources.SeriesSubtitleChoice.Kind?,
                               forced: Boolean = false, forcedInstallation: String? = null) {
        val series = subtitleSeriesKey ?: return
        if (kind == null) seriesSubtitleMemory.recordOff(series)
        else seriesSubtitleMemory.recordOn(series, language, kind, forced, forcedInstallation)
    }
    var streamSubtitles by remember(playbackSessionKey, engine) { mutableStateOf<List<AddonSubtitle>>(emptyList()) }
    var addonSubtitles by remember(playbackSessionKey, engine) { mutableStateOf<List<AddonSubtitle>>(emptyList()) }
    // The viewer's own subtitle files (design S6), in app memory only. They outlive an engine or source change of
    // the same title and are gone when the title or episode changes or the player closes; nothing is stored.
    var ownSubtitleFiles by remember(outerPlaybackSessionId, subtitleContentKey ?: playbackSessionKey) {
        mutableStateOf<List<ViewerSubtitleFile.Result.Loaded>>(emptyList())
    }
    var addonLookupSettled by remember(playbackSessionKey, engine) { mutableStateOf(false) }
    var trackSelectionPhases by remember(playbackSessionKey, engine) { mutableStateOf(TrackSelectionPhases()) }
    // Shared by phone and TV: pool IO is owned by the exact source/account/profile lifetime.
    // Freeze the first real duration/release query rather than applying a duration-0 pool offset.
    val subtitlePoolScope = rememberCoroutineScope()
    val latestSubtitleEngine by rememberUpdatedState(engine)
    val poolSignedIn = subtitleSyncManager?.isSignedIn == true
    val poolConsent = currentPlayable.privateSession == null && MoatConsent.contributeAndConsume(context)
    // Observation may advance; every request below captures an immutable epoch before its first await.
    var currentPoolEpoch by remember(playbackSessionKey, engine) { mutableStateOf(SourceIndexLifecycle.currentEpoch()) }
    val poolThin = playerState.subtitleTracks.size + addonSubtitles.size < 2
    val needsAutomaticPool = !currentPlayable.isTrailer && !currentPlayable.isLive &&
        automaticExternalSubtitleLanguages(playerState.audioTracks, playerState.subtitleTracks) != null
    val subtitlePoolQuery = remember(playbackSessionKey, playerState.durationMs > 0L) {
        val filename = runCatching { java.net.URI(currentPlayable.url).path?.substringAfterLast('/') }
            .getOrNull()?.takeIf { it.isNotBlank() }
        val releaseName = filename ?: listOfNotNull(currentPlayable.mediaRef?.title ?: currentPlayable.title,
            currentPlayable.mediaRef?.year?.toString()).joinToString(" ")
        subtitlePoolPlaybackQuery(subtitleContentKey, playerState.durationMs, releaseName)
    }
    var pooledSubtitles by remember(playbackSessionKey, engine) {
        mutableStateOf(emptyList<SubtitlePoolClient.PooledSubtitle>())
    }
    var pooledPublicationEpoch by remember(playbackSessionKey, engine) { mutableStateOf<Long?>(null) }
    var poolLoadingId by remember(playbackSessionKey, engine) { mutableStateOf<Int?>(null) }
    var poolLoadingSelection by remember(playbackSessionKey, engine) { mutableStateOf<PlayerSubtitleSelection?>(null) }
    var automaticPoolRequest by remember(playbackSessionKey, engine) { mutableStateOf<Job?>(null) }
    var poolLookupRequest by remember(playbackSessionKey, engine) { mutableStateOf<Job?>(null) }
    DisposableEffect(playbackSessionKey, engine) {
        onDispose { automaticPoolRequest?.cancel(); poolLookupRequest?.cancel() }
    }
    fun cancelAutomaticPoolSelection() {
        automaticPoolRequest?.cancel()
        poolLookupRequest?.cancel()
    }
    // The viewer's saved timing of one subtitle of this title, adopting the per-title value of earlier versions
    // the first time this title mounts a subtitle.
    fun savedSubtitleTiming(key: String): SubtitleTimingRecord? {
        val contentKey = subtitleContentKey ?: return null
        val timingKey = SubtitleTimingMemory.timingKey(subtitleContentKey, key) ?: return null
        return subtitleTimingMemory.record(timingKey) ?: subtitleTimingMemory.adoptLegacy(contentKey, timingKey)
    }
    // A track the player already shows: one of the file's own, or a subtitle file the app mounted earlier in this
    // load (picked again from its row). Null means subtitles are off. [select] is the viewer's pick: the timing
    // host runs it after the delay of the subtitle before it is reset (H6), never ahead of the mount.
    fun mountShownSubtitleTiming(track: PlayerTrack?, admit: () -> Boolean = { true }, select: () -> Unit = {}) {
        if (track == null) {
            subtitleTimingHost.subtitleOff()
            return
        }
        val mountedKey = engine.mountedSubtitleKey(track.id)
        val key = mountedKey ?: SubtitleTimingMemory.embeddedSubtitleKey(track.lang, track.title)
        val kind = when {
            mountedKey == null -> SubtitleKind.EMBEDDED
            mountedKey.startsWith(SubtitleTimingContract.SUBTITLE_KEY_POOL) -> SubtitleKind.POOL
            mountedKey.startsWith(SubtitleTimingContract.SUBTITLE_KEY_FILE) -> SubtitleKind.FILE
            else -> SubtitleKind.ADDON
        }
        subtitlePoolScope.launch {
            if (!withCurrentSubtitleOwner { latestSubtitleEngine === engine && admit() }) return@launch
            subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
            subtitleTimingHost.mount(key, kind, eligible = mountedKey != null, record = savedSubtitleTiming(key),
                request = null, admit = admit) { if (admit()) select() }
        }
    }
    fun selectPrimarySubtitle(id: Int?, admit: () -> Boolean = { true }) {
        val track = id?.takeIf { it >= 0 }?.let { picked ->
            if (picked == engine.secondarySubtitleId || isSeasonCaptionKey(engine.mountedSubtitleKey(picked))) return
            playerState.subtitleTracks.singleOrNull { it.id == picked }?.takeIf {
                engine.state.value.subtitleTracks.singleOrNull { row -> row.id == picked } == it
            } ?: return
        }
        cancelAutomaticPoolSelection()
        cancelAddonSubtitlePreparation()
        showControls()
        trackSelectionPhases = trackSelectionPhases.holdSubtitle().copy(
            subtitleChoice = TrackChoice(id ?: TrackSelector.SUBTITLE_OFF, R.string.track_reason_manual))
        rememberSeriesSubtitle(track?.regionalLanguage()?.tag, if (id == null || id < 0) null else com.vortx.android.sources.SeriesSubtitleChoice.Kind.EMBEDDED,
            forced = track?.let { it.forced || it.title.lowercase().contains("forced") } ?: false)
        if (track == null) {
            if (!engine.hasTemporarySubtitle && !engine.hasUnlistedPrimarySubtitle) {
                val current = engine.state.value
                current.subtitleTracks.singleOrNull { it.selected && it.id != engine.secondarySubtitleId }
                    ?.let { rewindInput.rememberTrack(current.seekLoad, it) }
            }
            engine.selectSubtitleTrack(id)
            mountShownSubtitleTiming(null)
            return
        }
        mountShownSubtitleTiming(track, { admit() && engine.state.value.subtitleTracks.singleOrNull { it.id == id } == track &&
            id != engine.secondarySubtitleId }) { engine.selectSubtitleTrack(id) }
    }
    fun selectPlaybackAudio(id: Int) {
        if (admission.verifyingDecoder) return
        val track = engine.state.value.audioTracks.singleOrNull { it.id == id } ?: return
        if (playerState.audioTracks.singleOrNull { it.id == id } != track) return
        showControls()
        if (sourceSwitchState.pendingSwitch?.automatic == true) {
            sourceSwitchCoordinator.beginRequest(outerPlaybackSessionId)
            sourceSwitchState = sourceSwitchState.copy(pendingSwitch = null, errorMessage = null)
        }
        cancelAutomaticPoolSelection()
        trackSelectionPhases = trackSelectionPhases.holdAudio().copy(
            audioChoice = TrackChoice(id, R.string.track_reason_manual))
        val intent = PlaybackAudioIntent.fromTrack(track)
        episodeAudio?.clear()
        admission.holdAudio(intent)
        engine.selectAudioTrack(id)
        liveEdits?.audio(track)
        if (currentPlayable.privateSession == null) currentOnAudioIntentChanged(intent)
    }

    // Keep the callbacks on the current mount. A subtitle timing operation must recheck the
    // same phone grant and track list after any suspension, before the engine sees the pick.
    SideEffect {
        partyPlayer.tv = read@{ original ->
            if (!television || partyPanelOpen || controlsLocked || stillWatchingPrompt || showSkipEditor ||
                castChooserOpen || controlSheet.value != ControlSheet.NONE || subtitleTimingUi.ear != null ||
                currentPartyOwner() != original || currentChatAccess(original)?.device != WatchPartyChat.Device.TV ||
                partyPublisher.get() == null || engineHolder.get() !== engine || poolLoadingId != null ||
                addonSubtitlePreparationJob?.isActive == true || currentPlayable.serverAccessEnded()) return@read null
            val intent = playbackIntent.snapshot()
            val current = engine.state.value
            if (intent.sourceTerminal || intent.blockers.isNotEmpty() || current.hasError || current.hasEnded ||
                current.audioTracks != playerState.audioTracks || current.subtitleTracks != playerState.subtitleTracks)
                return@read null
            phoneTVSnapshot(original.generation, engine, current) { choice, admitted ->
                withCurrentSubtitleOwner {
                    if (!admitted()) return@withCurrentSubtitleOwner false
                    when (choice) {
                        is WatchPartyPhone.Choice.Audio -> selectPlaybackAudio(choice.id)
                        is WatchPartyPhone.Choice.Subtitle -> selectPrimarySubtitle(choice.id, admitted)
                        WatchPartyPhone.Choice.Off -> selectPrimarySubtitle(null, admitted)
                    }
                    true
                }
            }
        }
    }
    DisposableEffect(playbackSessionKey, engine, currentPoolEpoch) {
        val observedEpoch = currentPoolEpoch
        val registration = SourceIndexLifecycle.onEpochInvalidated(observedEpoch) {
            subtitlePoolScope.launch {
                // Retire old work only. A fresh effect still needs the original live playback owner.
                if (currentSubtitleSessionKey == playbackSessionKey && latestSubtitleEngine === engine &&
                    currentPoolEpoch == observedEpoch) {
                    cancelAutomaticPoolSelection()
                    pooledSubtitles = emptyList()
                    pooledPublicationEpoch = null
                    currentPoolEpoch = SourceIndexLifecycle.currentEpoch()
                }
            }
        }
        onDispose { registration.close() }
    }
    fun admitCurrentSubtitleEngine(action: () -> Boolean): Boolean = withCurrentSubtitleOwner {
        latestSubtitleEngine === engine && action()
    }
    fun admitCaptionAction(action: () -> Boolean): Boolean = admitCurrentSubtitleEngine {
        engineHolder.get() === engine && action()
    }
    val captionSettings = rememberCaptionSettings().forPlayer(::admitCaptionAction)
    val subtitleStyle = captionSettings.style
    fun togglePreferredPrimarySubtitle(): Boolean =
        admitCurrentSubtitleEngine {
            // Media3 can display a protected add-on overlay absent from its track inventory.
            if (engine.hasUnlistedPrimarySubtitle) return@admitCurrentSubtitleEngine false
            val choice = TrackSelector.preferredSubtitleShortcut(
                subtitles = engine.state.value.subtitleTracks,
                preferences = trackPreferences,
                primarySubtitleId = if (engine.secondarySubtitleAvailable) engine.primarySubtitleId else null,
                secondarySubtitleId = engine.secondarySubtitleId,
            ) ?: return@admitCurrentSubtitleEngine false
            selectPrimarySubtitle(choice.takeUnless { it == TrackSelector.SUBTITLE_OFF })
            true
        }
    fun admitCurrentPoolEngine(expectedEpoch: Long, action: () -> Boolean): Boolean =
        currentPlayable.privateSession == null && SourceIndexLifecycle.currentEpoch() == expectedEpoch &&
            subtitleSyncManager?.isSignedIn == true && MoatConsent.contributeAndConsume(context) &&
            admitCurrentSubtitleEngine(action)
    suspend fun awaitSubtitleMount(mount: Job?) {
        if (mount == null) return
        try { mount.join() }
        finally { if (!currentCoroutineContext().isActive) mount.cancel() }
    }
    // The external subtitle files of this load by timing key, so the timing host can mount one again.
    val subtitleTimingFiles = remember(playbackSessionKey, engine) { ConcurrentHashMap<String, SubtitleTimingFile>() }
    // The original lines of the add-on file last fetched, kept in app memory for the hand timing tools.
    val subtitleTimingKeptLines = remember(playbackSessionKey, engine) { AtomicReference<Pair<String, List<TimedCue>>?>(null) }
    // Keep a private download's viewer file on the app overlay. Other playback uses its normal mount.
    suspend fun mountOwnSubtitleFileRaw(file: ViewerSubtitleFile.Result.Loaded, key: String,
        original: PlayerSubtitleSelection, preparationCancelled: AtomicBoolean,
        permitsUse: () -> Boolean): PlayerExternalSubtitleSelectionResult? {
        val originalOwner = originalPlaybackOwner ?: return null
        val preparationPermitsUse: () -> Boolean = {
            originalOwner.isActive && engine.isSubtitlePreparationCurrent(original) && permitsUse()
        }
        if (!preparationPermitsUse()) return null
        val source = AddonSubtitleFileClient.prepareViewerFile(file, preparationPermitsUse) { preparationCancelled.get() }
        currentCoroutineContext().ensureActive()
        if (preparationCancelled.get() || !preparationPermitsUse() ||
            !withCurrentSubtitleOwner {
                latestSubtitleEngine === engine && engine.isSubtitleSelectionCurrent(original)
            }) return null
        source ?: return PlayerExternalSubtitleSelectionResult.FAILED
        if (currentPlayable.downloadedPlaybackAdmission != null &&
            engine is DownloadCaptionRenderer && engine !is ExoPlayerEngine) {
            return engine.selectDownloadCaption(source, original)
        }
        source.snapshotIfCurrent()?.cues?.let { subtitleTimingKeptLines.set(key to it) }
        return engine.selectAddonSubtitle(source, "", original, key)
    }
    // Puts the original file of [sub] on screen for [original]: an installed add-on file through its guarded
    // client (never its raw URL), a community file from its local copy, the viewer's own file from app memory.
    // Null when the player was never asked.
    suspend fun mountAddonSubtitleRaw(sub: AddonSubtitle, key: String, original: PlayerSubtitleSelection,
        permitsUse: () -> Boolean, preparationCancelled: AtomicBoolean,
        ownFile: ViewerSubtitleFile.Result.Loaded? = null): PlayerExternalSubtitleSelectionResult? {
        if (!permitsUse() || !engine.isSubtitleSelectionCurrent(original)) return null
        if (ownFile != null) return mountOwnSubtitleFileRaw(ownFile, key, original, preparationCancelled, permitsUse)
        if (sub.originalInstalledBase == null) {
            return engine.selectExternalSubtitleAutomatically(sub.url, sub.lang, original, key)
        }
        val originalOwner = originalPlaybackOwner ?: return null
        val preparationPermitsUse: () -> Boolean = {
            originalOwner.isActive && engine.isSubtitlePreparationCurrent(original) &&
                (sub.streamAttachment == null || permitsUse())
        }
        if (!preparationPermitsUse()) return null
        val source = AddonSubtitleFileClient.fetch(
            sub,
            permitsUse = preparationPermitsUse,
            isCancelled = { preparationCancelled.get() },
            streamDisplay = permitsUse as? StreamSubtitleChoices.Selection,
        ) ?: return null
        currentCoroutineContext().ensureActive()
        if (preparationCancelled.get() || !preparationPermitsUse() ||
            !withCurrentSubtitleOwner {
                latestSubtitleEngine === engine && engine.isSubtitleSelectionCurrent(original)
            }) return null
        source.snapshotIfCurrent()?.cues?.let { subtitleTimingKeptLines.set(key to it) }
        return engine.selectAddonSubtitle(source, sub.lang, original, key)
    }
    // Every external subtitle mount goes through the timing machine (design S1): it resets the delay or
    // restores the viewer's timing, mounts the raw file, and the attempt's verdict arrives on the player's
    // event flow for this request. Nothing here reads the selection's result for timing.
    fun mountAddonSubtitle(sub: AddonSubtitle, original: PlayerSubtitleSelection,
        permitsUse: () -> Boolean = { true }, viewerFile: ViewerSubtitleFile.Result.Loaded? = null,
        restoredForced: Boolean = false): Job? {
        if (!permitsUse() || !withCurrentSubtitleOwner { engine.isSubtitleSelectionCurrent(original) }) return null
        cancelAddonSubtitlePreparation()
        // Three admitted kinds: an installed add-on's file, a community file's local copy, and the viewer's own
        // file (design S6), which is mounted from app memory under its own key and never reaches the pool.
        val ownFile = viewerFile?.takeIf { sub.id == it.subtitleKey && sub.url == it.identityUrl }
        val installedAddon = ownFile == null && sub.originalInstalledBase != null
        val syntheticPoolLocal = ownFile == null && !installedAddon && sub.id.startsWith("pool:")
        if (ownFile == null && !installedAddon && !syntheticPoolLocal) return null
        if ((installedAddon || ownFile != null) && originalPlaybackOwner == null) return null
        val kind = when {
            ownFile != null -> SubtitleKind.FILE
            syntheticPoolLocal -> SubtitleKind.POOL
            else -> SubtitleKind.ADDON
        }
        val key = when {
            ownFile != null -> ownFile.subtitleKey
            syntheticPoolLocal -> SubtitleTimingMemory.poolSubtitleKey(sub.id.removePrefix("pool:"))
            else -> StreamSubtitleChoices.timingKey(sub)
        }
        key ?: return null
        val localDownload = ownFile != null && engine is DownloadCaptionRenderer &&
            currentPlayable.downloadedPlaybackAdmission != null
        val privateOverlay = localDownload && engine !is ExoPlayerEngine
        if (!privateOverlay) subtitleTimingFiles[key] = SubtitleTimingFile(sub, permitsUse, ownFile, restoredForced)
        val preparationCancelled = AtomicBoolean(false)
        val preparation = subtitlePoolScope.launch(start = CoroutineStart.LAZY) {
            try {
                val admitMount: () -> Boolean = {
                    permitsUse() && admitCurrentSubtitleEngine { engine.isSubtitleSelectionCurrent(original) }
                }
                if (!admitMount()) return@launch
                subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                subtitleTimingHost.mount(key, kind, eligible = !privateOverlay,
                    record = if (privateOverlay) null else savedSubtitleTiming(key),
                    request = original, admit = admitMount, localDownload = localDownload) {
                    val result = mountAddonSubtitleRaw(sub, key, original, permitsUse, preparationCancelled, ownFile)
                    subtitleTimingHost.mountEnded(original, result)
                }
            } catch (cancelled: CancellationException) {
                preparationCancelled.set(true)
                throw cancelled
            } catch (_: Exception) {
                // Keep errors silent; a guarded installed-add-on fetch never falls back to its raw URL.
            } finally {
                if (addonSubtitlePreparationCancelled === preparationCancelled) {
                    addonSubtitlePreparationCancelled = null
                    addonSubtitlePreparationJob = null
                }
            }
        }
        addonSubtitlePreparationCancelled = preparationCancelled
        addonSubtitlePreparationJob = preparation
        preparation.invokeOnCompletion { cause ->
            if (cause is CancellationException) preparationCancelled.set(true)
        }
        preparation.start()
        return preparation
    }
    // An own file picked from its row (design S6): mounted like any external subtitle. Its language is unknown, so
    // the series language memory is left alone.
    fun selectOwnSubtitleFile(file: ViewerSubtitleFile.Result.Loaded, permitsUse: () -> Boolean = { true }): Job? {
        cancelAutomaticPoolSelection()
        cancelAddonSubtitlePreparation()
        showControls()
        trackSelectionPhases = trackSelectionPhases.holdSubtitle()
        val original = engine.beginSubtitleSelection() ?: return null
        return mountAddonSubtitle(file.asExternalSubtitle(), original, permitsUse, viewerFile = file)
    }
    val subtitleImports = rememberSubtitleFileImport(playbackSessionKey, engine, isTvPlayer, emberAccent)
    // A document the picker returned or the viewer dropped on the player (design S6): read once off the main thread
    // within the bound, added to this title's list and turned on. A refused file says why; a mounted one says it was
    // added, unless the timing has already said something about it. A drop that holds no subtitle file reads as null
    // and changes nothing; whatever the document holds (a drop's read grant) is given back however the work ends.
    // Import itself is memory-only. Keeping a plain SRT with an admitted download is a separate action.
    fun addOwnSubtitleFile(document: OwnSubtitleDocument) {
        val request = if (document is PickedSubtitleFile) subtitleImports.takePicker()
            else subtitleImports.start(engine.captureSubtitleSelection())
        if (request == null) {
            document.release()
            return
        }
        val resolver = context.contentResolver
        subtitlePoolScope.launch {
            fun current() = admitCaptionAction { subtitleImports.current(request, engine::isSubtitleSelectionCurrent) }
            if (!current()) return@launch
            val result = withContext(Dispatchers.IO) {
                document.read(resolver) { uri -> readOwnSubtitleFile(resolver, uri) }
            } ?: return@launch
            if (!current()) return@launch
            val file = when (result) {
                is ViewerSubtitleFile.Result.Refused -> {
                    subtitleTimingHost.notify(result.failure.notice)
                    return@launch
                }
                is ViewerSubtitleFile.Result.Loaded -> result
                is ViewerSubtitleFile.Result.Choices -> subtitleImports.choose(request, result) ?: return@launch
            }
            if (!current()) return@launch
            // A confirmed import leaves all its tracks available for switching without a second document read.
            val tracks = (result as? ViewerSubtitleFile.Result.Choices)?.tracks ?: listOf(file)
            val keys = tracks.mapTo(mutableSetOf()) { it.subtitleKey }
            ownSubtitleFiles = ownSubtitleFiles.filterNot { it.subtitleKey in keys } + tracks
            val serial = subtitleTimingHost.ui.value.noticeSerial
            val mount = selectOwnSubtitleFile(file) ?: return@launch
            awaitSubtitleMount(mount)
            val ui = subtitleTimingHost.ui.value
            if (mount.isCancelled || ui.noticeSerial != serial || !admitCurrentSubtitleEngine { true }) return@launch
            subtitleTimingHost.notify(if (ui.activeKey == file.subtitleKey) SubtitleTimingNotice.N_FILE_ADDED
                else SubtitleTimingNotice.N_FILE_UNREADABLE)
        }.invokeOnCompletion { document.release() }
    }
    // The one import a picked and a dropped file share. PlayerScreen's generated method is at the JVM size limit, so
    // the picker and the drop layer both call this single lambda instead of each capturing the import's state.
    val importOwnSubtitleFile: (OwnSubtitleDocument) -> Unit = { document -> addOwnSubtitleFile(document) }
    val openOwnSubtitle = rememberOwnSubtitlePicker(subtitleImports, importOwnSubtitleFile) {
        admitCaptionAction { subtitleImports.openPicker(engine.captureSubtitleSelection()) }
    }
    // The community shift is for an external subtitle only. The timing machine holds it for this load until a
    // state allows it (design 5.3, rule 3), so the lookup runs again only when an external subtitle appears.
    LaunchedEffect(playbackSessionKey, engine, subtitlePoolQuery, poolThin, needsAutomaticPool,
        poolSignedIn, poolConsent, currentPoolEpoch, subtitleTimingUi.communityExternalActive) {
        // An inventory refresh can run this even with a thin pool while a local file is on screen.
        if (subtitleTimingUi.localDownload || subtitleTimingHost.ui.value.localDownload) return@LaunchedEffect
        if (isSeasonCaptionKey(subtitleTimingHost.ui.value.activeKey)) return@LaunchedEffect
        val query = subtitlePoolQuery ?: return@LaunchedEffect
        val readEpoch = currentPoolEpoch
        val selection = engine.captureSubtitleSelection() ?: return@LaunchedEffect
        // The shift needs the viewer's setting and the remote gate (design 5.9). With either off, no lookup runs
        // for the shift alone and a looked-up offset is dropped.
        val shiftAllowed = subtitleTimingCapabilities().communityShiftAllowed
        if (!poolSignedIn || !poolConsent ||
            (!poolThin && !needsAutomaticPool && !(subtitleTimingUi.externalActive && shiftAllowed)) ||
            !admitCurrentPoolEngine(readEpoch) { true }) return@LaunchedEffect
        val lookup = currentCoroutineContext()[Job] ?: return@LaunchedEffect
        poolLookupRequest = lookup
        try {
            val result = SubtitlePoolClient.fetchPooled(
                contentKey = query.contentKey,
                fingerprint = query.fingerprint,
                isSignedIn = true,
                expectedEpoch = readEpoch,
            )
            currentCoroutineContext().ensureActive()
            if (subtitleTimingHost.ui.value.localDownload || !engine.isSubtitleSelectionCurrent(selection)) return@LaunchedEffect
            admitCurrentPoolEngine(readEpoch) {
                pooledSubtitles = if (poolThin || needsAutomaticPool) result.subs else emptyList()
                pooledPublicationEpoch = readEpoch
                true
            }
            // Offset and subtitle choices came from THIS captured query, not a mutable title lookup.
            val offset = result.offsetMs?.takeIf { it != 0 }
            if (shiftAllowed && offset != null && admitCurrentPoolEngine(readEpoch) { true }) {
                subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                subtitleTimingHost.communityShift(offset.toLong())
            }
        } finally {
            if (poolLookupRequest === lookup) poolLookupRequest = null
        }
    }
    fun selectPooledSubtitle(sub: SubtitlePoolClient.PooledSubtitle) {
        val readEpoch = pooledPublicationEpoch ?: return
        if (sub !in pooledSubtitles || !poolSignedIn ||
            !admitCurrentPoolEngine(readEpoch) { true }) return
        val replacingAutomatic = automaticPoolRequest != null
        cancelAutomaticPoolSelection()
        if (!replacingAutomatic && poolLoadingId != null &&
            poolLoadingSelection?.let(engine::isSubtitleSelectionCurrent) == true) return
        cancelAddonSubtitlePreparation()
        val original = engine.beginSubtitleSelection() ?: return
        showControls()
        trackSelectionPhases = trackSelectionPhases.holdSubtitle()
        poolLoadingId = sub.id
        poolLoadingSelection = original
        rememberSeriesSubtitle(sub.lang, com.vortx.android.sources.SeriesSubtitleChoice.Kind.COMMUNITY)
        subtitlePoolScope.launch {
            val job = currentCoroutineContext()[Job] ?: return@launch
            val registration = SourceIndexLifecycle.onEpochInvalidated(readEpoch) { job.cancel() }
            try {
                val local = SubtitlePoolClient.download(context, sub, isSignedIn = true, expectedEpoch = readEpoch)
                currentCoroutineContext().ensureActive()
                var mount: Job? = null
                admitCurrentPoolEngine(readEpoch) {
                    if (local != null && engine.isSubtitleSelectionCurrent(original)) {
                        mount = mountAddonSubtitle(AddonSubtitle("pool:${sub.id}", local, sub.lang, "Community"), original,
                            permitsUse = { admitCurrentPoolEngine(readEpoch) { true } })
                    }
                    true
                }
                awaitSubtitleMount(mount)
            } finally {
                registration.close()
                // An older completion/cancellation must not clear a newer choice's loading UI.
                if (poolLoadingSelection === original) {
                    poolLoadingId = null
                    poolLoadingSelection = null
                }
            }
        }
    }
    fun selectAutomaticPooledSubtitle(sub: SubtitlePoolClient.PooledSubtitle, readEpoch: Long) {
        if (automaticPoolRequest != null || !admitCurrentPoolEngine(readEpoch) { true }) return
        val original = engine.captureSubtitleSelection() ?: return
        trackSelectionPhases = trackSelectionPhases.recordPoolSelection()
        poolLoadingId = sub.id
        poolLoadingSelection = original
        val request = subtitlePoolScope.launch(start = CoroutineStart.LAZY) {
            val job = currentCoroutineContext()[Job] ?: return@launch
            val registration = SourceIndexLifecycle.onEpochInvalidated(readEpoch) { job.cancel() }
            try {
                runAutomaticPooledSubtitleSelection(
                    capture = { original },
                    permits = { receipt ->
                        trackSelectionPhases.subtitle != DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION &&
                            admitCurrentPoolEngine(readEpoch) { engine.isSubtitleSelectionCurrent(receipt) }
                    },
                    download = { SubtitlePoolClient.download(context, sub, isSignedIn = true, expectedEpoch = readEpoch) },
                    mount = { local, receipt ->
                        awaitSubtitleMount(mountAddonSubtitle(
                            AddonSubtitle("pool:${sub.id}", local, sub.lang, "Community"), receipt,
                            permitsUse = { admitCurrentPoolEngine(readEpoch) { engine.isSubtitleSelectionCurrent(receipt) } }))
                    },
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Tier-2 failure is silent and never retries as a fresh manual selection.
            } finally {
                registration.close()
                if (automaticPoolRequest === job) automaticPoolRequest = null
                if (poolLoadingSelection === original) {
                    poolLoadingId = null
                    poolLoadingSelection = null
                }
            }
        }
        automaticPoolRequest = request
        request.start()
    }
    // The timing host's player and storage calls. Native work is admitted for this playback's owner and live
    // engine and runs outside the owner monitors; only the local record write runs under them.
    val subtitleTimingPort = remember(engine, subtitleTimingHost) {
        object : PlayerSubtitleTimingPort {
            override fun admits(): Boolean = admitCurrentSubtitleEngine { true }

            override suspend fun resetDelay(): Boolean = admits() && engine.resetSubtitleDelay()

            override fun applyDelay(seconds: Double): Boolean = admitCurrentSubtitleEngine {
                // The engine names the receipt a delay is written with: an app-drawn overlay would be retired
                // by a new choice, so Media3 captures the current one.
                val receipt = engine.subtitleDelayReceipt() ?: return@admitCurrentSubtitleEngine false
                engine.setSubtitleDelay(seconds, receipt)
            }

            override suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult {
                val bytes = srt ?: return PlayerSubtitleMountResult.FAILED
                val file = subtitleTimingFiles[key] ?: return PlayerSubtitleMountResult.FAILED
                if (!admits()) return PlayerSubtitleMountResult.SUPERSEDED
                if (isSeasonCaptionKey(key) && !file.permitsUse()) return PlayerSubtitleMountResult.SUPERSEDED
                if (file.sub.streamAttachment != null) {
                    val selection = file.permitsUse as? StreamSubtitleChoices.Selection
                        ?: return PlayerSubtitleMountResult.SUPERSEDED
                    val renderer = engine as? StreamSubtitleRenderer ?: return PlayerSubtitleMountResult.FAILED
                    if (!selection()) return PlayerSubtitleMountResult.SUPERSEDED
                    val request = engine.beginSubtitleSelection() ?: return PlayerSubtitleMountResult.SUPERSEDED
                    return renderer.mountPreparedStreamSubtitle(bytes, file.sub.lang, request, key, base,
                        selection, selection::retainsDisplay)
                }
                val request = engine.beginSubtitleSelection() ?: return PlayerSubtitleMountResult.SUPERSEDED
                return engine.mountPreparedSubtitle(bytes, file.sub.lang, request, key, base)
            }

            override fun reselect(key: String, base: SubtitleMountBase): Boolean {
                val file = subtitleTimingFiles[key]
                if (isSeasonCaptionKey(key) && file?.permitsUse?.invoke() != true) return false
                if (!admits() || (file?.sub?.streamAttachment != null && !file.permitsUse())) return false
                val request = engine.beginSubtitleSelection() ?: return false
                return engine.reselectMountedSubtitle(key, base, request)
            }

            override suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean {
                val file = subtitleTimingFiles[key] ?: return false
                if (!admits() || !file.permitsUse()) return false
                val request = engine.beginSubtitleSelection() ?: return false
                bind(request)
                val result = mountAddonSubtitleRaw(file.sub, key, request, file.permitsUse, AtomicBoolean(false), file.own)
                return result?.selected == true
            }

            override fun save(key: String, record: SubtitleTimingRecord?) {
                if (key == DOWNLOAD_CAPTION_KEY) return
                val timingKey = SubtitleTimingMemory.timingKey(subtitleContentKey, key) ?: return
                withCurrentSubtitleOwnerState { subtitleTimingMemory.save(timingKey, record) }
            }

            // The original lines of the file mounted for [key]: those kept from its fetch, the viewer's own file
            // from app memory, a community file's local copy, or the installed add-on's file fetched again from
            // where it was first fetched.
            override suspend fun originalCues(key: String): List<TimedCue>? {
                subtitleTimingKeptLines.get()?.takeIf { it.first == key }?.let { return it.second }
                val file = subtitleTimingFiles[key] ?: return null
                if (!file.permitsUse()) return null
                file.own?.let { return it.cues }
                if (file.sub.originalInstalledBase == null) {
                    return withContext(Dispatchers.IO) { SubtitleKeptLines.readLocal(file.sub.url) }
                }
                val owner = originalPlaybackOwner ?: return null
                val source = AddonSubtitleFileClient.fetch(file.sub,
                    permitsUse = { owner.isActive && file.permitsUse() }, isCancelled = { false }) ?: return null
                return source.snapshotIfCurrent()?.cues?.also { subtitleTimingKeptLines.set(key to it) }
            }

            override suspend fun parsedCues(srt: ByteArray): List<TimedCue>? = SubtitleKeptLines.parseSrt(srt)

            override fun subtitleLanguage(key: String): String? = subtitleTimingFiles[key]?.sub?.lang?.takeIf { it.isNotBlank() }

            override fun candidateReference(): SubtitleReferenceSnapshot? =
                if (admits()) engine.retainedSubtitleReference else null

            // The other subtitles of this load, fetched as a pick fetches them and never mounted: an installed
            // add-on's file through the guarded add-on client, a community file through the signed pool download
            // under the same sign-in and consent gate.
            override fun candidateSources(failedKey: String): SubtitleCandidateFallback.Sources? {
                val owner = originalPlaybackOwner ?: return null
                if (isSeasonCaptionKey(failedKey)) return null
                if (!admits() || subtitleTimingFiles[failedKey]?.restoredForced == true ||
                    subtitleTimingFiles[failedKey]?.sub?.streamAttachment != null) return null
                val readEpoch = pooledPublicationEpoch?.takeIf { epoch -> admitCurrentPoolEngine(epoch) { true } }
                return SubtitleCandidateFallback.Sources(
                    addon = addonSubtitles,
                    pooled = if (readEpoch != null) pooledSubtitles else emptyList(),
                    loadAddon = { sub ->
                        AddonSubtitleFileClient.fetch(sub, permitsUse = { owner.isActive && admits() }, isCancelled = { false })
                            ?.snapshotIfCurrent()?.let { it.alignmentSrtBytes() ?: it.canonicalSrtBytes() }
                    },
                    loadPooled = { sub ->
                        readEpoch?.let { epoch ->
                            SubtitlePoolClient.download(context, sub, isSignedIn = true, expectedEpoch = epoch)
                                ?.takeIf { admitCurrentPoolEngine(epoch) { true } }
                                ?.let { local -> withContext(Dispatchers.IO) { SubtitleKeptLines.alignmentInput(local) } }
                        }
                    },
                )
            }

            override suspend fun alignCandidate(srt: ByteArray, reference: SubtitleReferenceSnapshot): ReferenceOutcome =
                if (!admits()) ReferenceOutcome.EngineUnavailable else SubtitleAlignmentWork.align(srt, reference.timings,
                    reference.facts.language, reference.facts.forced, budgetMs = SubtitleCandidateFallback.BUDGET_MS)

            override fun diagnostic(line: String) {
                if (currentPlayable.privateSession == null) DiagnosticsLog.probe("subs") { line }
            }
        }
    }
    SideEffect { subtitleTimingPorts.current = subtitleTimingPort }
    // Keep track and progress effects in separate JVM methods. Their state and keys belong to this player.
    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindTrackEffects() {
        // Pauses and resumes, with the playhead itself, and seeks drive the hand timing tools (design S3).
        LaunchedEffect(engine, subtitleTimingHost) {
            engine.state.map { it.isPaused }.distinctUntilChanged().collect { paused ->
                subtitleTimingHost.playback(paused, engine.currentPositionMs)
            }
        }
        LaunchedEffect(subtitleTimingHost) {
            subtitleTimingSeeks.collect { positionMs -> subtitleTimingHost.seeked(positionMs) }
        }
        // The player's timing events drive the machine (design S1). A picked community row stops showing
        // "Loading..." once its file is on screen; from then on the status line owns "Checking timing...".
        LaunchedEffect(engine, subtitleTimingHost) {
            engine.subtitleTimingEvents.collect { event ->
                if (!admitCurrentSubtitleEngine { true }) return@collect
                if (event is PlayerSubtitleTimingEvent.Mounted && poolLoadingSelection === event.request) {
                    poolLoadingId = null
                    poolLoadingSelection = null
                }
                subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                subtitleTimingHost.onPlayerEvent(event)
            }
        }
        // Opening the Timing page reads what the player can do now, and gives a track the player already shows a
        // timing state when nothing has mounted one yet (a file's own default track, for example).
        LaunchedEffect(engine, subtitleTimingHost, controlSheet.value == ControlSheet.SUBTITLE_SETTINGS) {
            if (controlSheet.value != ControlSheet.SUBTITLE_SETTINGS || !admitCurrentSubtitleEngine { true }) return@LaunchedEffect
            subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
            if (subtitleTimingHost.ui.value.activeKey == null && !engine.hasTemporarySubtitle) {
                latestState.subtitleTracks.firstOrNull { it.selected }?.let(::mountShownSubtitleTiming)
            }
        }
        LaunchedEffect(playbackSessionKey, engine) {
            fun admitLookup(action: () -> Boolean): Boolean = withCurrentSubtitleOwnerState {
                latestSubtitleEngine === engine && action()
            }
            try {
                if (currentPlayable.privateSession != null || currentPlayable.isTrailer) return@LaunchedEffect
                val ref = currentPlayable.mediaRef ?: return@LaunchedEffect
                val (type, videoId) = SubtitleAddonService.queryFor(ref) ?: return@LaunchedEffect
                val repo = (context.applicationContext as? VortXApplication)?.catalogRepository ?: return@LaunchedEffect
                if (!admitLookup { true }) return@LaunchedEffect
                val installed = repo.installedAddons().getOrNull().orEmpty()
                if (!admitLookup { true }) return@LaunchedEffect
                val sources = SubtitleAddonService.installedSources(installed)
                val store = TrackPreferencesStore(context, PerformanceMode.isConstrainedDevice(context))
                if (sourceSwitchState.currentSource?.streamSubtitles?.isNotEmpty() == true &&
                    com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids == false) {
                    val attached = StreamSubtitleChoices.inventory(sourceSwitchState, installed,
                        context.getString(com.vortx.android.R.string.track_tag_forced))
                    val found = TrackSelector.keepingPreferredSubtitleLanguages(attached, store.subtitlesOnlyPreferred,
                        trackPreferences.subtitleLanguages, AddonSubtitle::lang)
                    admitLookup { streamSubtitles = found; true }
                }
                if (sources.isEmpty()) return@LaunchedEffect
                val lookupContext = currentCoroutineContext()
                SubtitleAddonService.discoverForPlayback(
                    sources, type, videoId, currentPlayable.subtitleMetadata,
                    publish = { rows ->
                        lookupContext.ensureActive()
                        val found = TrackSelector.keepingPreferredSubtitleLanguages(
                            items = rows,
                            enabled = store.subtitlesOnlyPreferred,
                            preferredLanguages = trackPreferences.subtitleLanguages,
                            language = AddonSubtitle::lang,
                        )
                        admitLookup {
                            addonSubtitles = found
                            addonLookupSettled = true
                            true
                        }
                    },
                    awaitRetry = {
                        snapshotFlow { controlSheet.value }.first { it == ControlSheet.SUBTITLE }
                        lookupContext.ensureActive()
                        admitLookup { true }
                    },
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // A terminal lookup failure may use the pool, but canceled old work may not publish.
            } finally {
                currentCoroutineContext().ensureActive()
                admitLookup { addonLookupSettled = true; true }
            }
        }
        // Preference-driven auto track selection (the Android port of Apple TrackSelector). Audio and subtitle
        // inventories can arrive independently. Recheck changed formats, preserving manual and external choices.
        LaunchedEffect(playbackSessionKey, engine, playerState.audioTracks, playerState.subtitleTracks, trackSelectionPhases) {
            val audioTracks = latestState.audioTracks
            val subtitleTracks = latestState.subtitleTracks
            if (engine.state.value.audioTracks != audioTracks || engine.state.value.subtitleTracks != subtitleTracks) return@LaunchedEffect
            trackSelectionPhases = trackSelectionPhases.observing(audioTracks, subtitleTracks)
            val match = TrackSelector.suppressFullCaptions(audioTracks, trackPreferences)
            var retireAutomaticCaption = false
            if (match != null && subtitleSeriesKey?.let(seriesSubtitleMemory::choice) == null) {
                val next = trackSelectionPhases.followAudio(match)
                if (next != trackSelectionPhases) {
                    if (trackSelectionPhases.automaticAddon || trackSelectionPhases.poolAttempted) {
                        retireAutomaticCaption = true
                        automaticPoolRequest?.cancel()
                        cancelAddonSubtitlePreparation()
                    }
                    trackSelectionPhases = next
                }
            }
            val defaults = trackSelectionPhases.automaticDefaults(
                hasSelectableAudio = audioTracks.isNotEmpty(),
                hasSelectableSubtitle = subtitleTracks.isNotEmpty(),
            )
            if (defaults.isEmpty && !retireAutomaticCaption) return@LaunchedEffect
            // Inherited audio waits for its own matching inventory, independent of the subtitle default.
            if (defaults.selectAudio && admission.intent == null && admission.preferredTracks(audioTracks).isEmpty()) {
                val pick = TrackSelector.select(audioTracks, subtitleTracks, trackPreferences, matchAudioSub,
                    com.vortx.android.player.audio.AudioRoute.current(context))
                pick.audioId?.let { engine.selectAudioTrack(it) }
                val id = pick.audioId ?: audioTracks.singleOrNull { it.selected }?.id
                trackSelectionPhases = trackSelectionPhases.copy(audioChoice = id?.let { TrackChoice(it, pick.audioReason) })
            }
            // An app-drawn caption may be active without any embedded rows. Clear it on a language
            // change while leaving the subtitle phase open for a late forced track.
            if (retireAutomaticCaption && !defaults.selectSubtitle) {
                engine.captureSubtitleSelection()?.let { original ->
                    if (engine.applySubtitleDecision(null, false, original)) {
                        subtitleTimingHost.subtitleOff()
                        trackSelectionPhases = trackSelectionPhases.copy(subtitleChoice = TrackChoice(
                            TrackSelector.SUBTITLE_OFF, if (match == true) R.string.track_reason_same_audio
                            else R.string.track_reason_unmatched))
                    }
                }
            }
            if (defaults.selectSubtitle) {
                // Decided once, as this load's subtitle inventory arrives and before the forward cache fills. The
                // series memory wins over the global policy; libmpv holds the chosen track selected and switches
                // only its visibility, so a later On never reselects a demuxer stream (no rebuffer).
                val decision = subtitleLoadDecision(audioTracks, subtitleTracks)
                engine.captureSubtitleSelection()?.let { original ->
                    if (engine.applySubtitleDecision(decision.track.takeIf { it >= 0 }, decision.visible, original)) {
                        val id = if (decision.visible) decision.track else TrackSelector.SUBTITLE_OFF
                        trackSelectionPhases = trackSelectionPhases.copy(subtitleChoice = TrackChoice(id, decision.reason))
                    }
                }
                if (retireAutomaticCaption || !subtitleTimingHost.ui.value.externalActive) {
                    mountShownSubtitleTiming(decision.track.takeIf { it >= 0 && decision.visible }
                        ?.let { id -> subtitleTracks.firstOrNull { it.id == id } })
                }
                if (currentPlayable.privateSession == null) DiagnosticsLog.log("subs", "load decision source=${decision.source.label} track=${decision.track} " +
                    "visible=${decision.visible} external=${decision.external}")
            }
            trackSelectionPhases = trackSelectionPhases.apply(defaults)
        }

        MountedAudioEffect(admission, mountedSource.episodeResume, engine, playerState, trackPreferences, matchAudioSub,
            effectiveError || admission.verifyingDecoder && !evidenceActive(), playerMuted) { trackSelectionPhases.audio }
        AutomaticSourceEffects(
            switchHost, sourceSwitchCoordinator, engine, playerState, playbackIntent,
            sourceOptions.ranked, automaticSwitches, currentOnSwitchSource != null,
            admission, qualityMismatch, playerExitRequested || isLocalSession,
            cancelPreparation = ::cancelAddonSubtitlePreparation,
            onAccepted = { video, width, height ->
                admission.pendingPicture = false
                if (video.privateSession == null) onBingeDimensions(video, width, height)
            },
            onRejected = { qualityMismatch = true },
        )

        LaunchedEffect(playbackSessionKey, engine, trackSelectionPhases, addonSubtitles, playerState.audioTracks, playerState.subtitleTracks) {
            if (addonSubtitles.isEmpty() || !trackSelectionPhases.mayAttemptAddon(latestState.subtitleTracks.isNotEmpty())) {
                return@LaunchedEffect
            }
            val inventory = addonSubtitles
            val useRanking = RemoteConfig.isFeatureOn(AutomaticCaptionChoice.FEATURE, true) &&
                !currentPlayable.isLive && !currentPlayable.isTrailer && !isLocalSession &&
                currentPlayable.downloadedPlaybackAdmission == null && inventory.all { it.originalInstalledBase != null } &&
                trackViewer != null && trackViewer.retainedBy(com.vortx.android.sources.TrackViewer.current(subtitleApplication))
            val external = automaticExternalSubtitleLanguages(latestState.audioTracks, latestState.subtitleTracks)
            // This exception belongs to the installed inventory only. Pool lookup and selection retain the original policy.
            fun installedDialogue() = SeriesSubtitleContinuity.installedDialogueLanguages(
                subtitleLoadDecision(latestState.audioTracks, latestState.subtitleTracks).external,
                latestState.audioTracks, latestState.subtitleTracks, trackPreferences, matchAudioSub)
            fun forcedRequest() = subtitleLoadDecision(latestState.audioTracks, latestState.subtitleTracks).forcedInstallation
            val installation = if (useRanking) forcedRequest() else null
            val languages = when {
                installation != null -> emptyList()
                external != null -> external
                useRanking -> installedDialogue()
                else -> null
            }
            if (languages == null) {
                trackSelectionPhases = trackSelectionPhases.recordAddonAttempt()
                return@LaunchedEffect
            }
            val original = engine.captureSubtitleSelection() ?: return@LaunchedEffect
            val sub = if (useRanking) {
                val settings = TrackPreferencesStore(context, PerformanceMode.isConstrainedDevice(context))
                fun stillPreferred() = settings.current.forTitle(currentPlayable, settings.matchAudioSub, latestState.audioTracks) == titleTracks &&
                    settings.prefersAddonSubtitles == preferAddonSubtitles
                if (!stillPreferred() || !admitCaptionAction { engine.isSubtitleSelectionCurrent(original) }) return@LaunchedEffect
                val before = latestState
                val chosen = withContext(Dispatchers.Default) {
                    if (installation != null) {
                        return@withContext AutomaticCaptionChoice.rememberedForced(inventory, installation, subtitleSeriesKey,
                            trackPreferences.rejectTerms)
                    }
                    AutomaticCaptionChoice.installedDialogue(inventory, languages, trackPreferences)
                } ?: return@LaunchedEffect
                if (!trackViewer.retainedBy(com.vortx.android.sources.TrackViewer.current(subtitleApplication)) ||
                    !stillPreferred() || !admitCaptionAction { engine.isSubtitleSelectionCurrent(original) } ||
                    inventory !== addonSubtitles || before.audioTracks != latestState.audioTracks ||
                    before.subtitleTracks != latestState.subtitleTracks ||
                    !trackSelectionPhases.mayAttemptAddon(latestState.subtitleTracks.isNotEmpty()) ||
                    automaticExternalSubtitleLanguages(latestState.audioTracks, latestState.subtitleTracks) != external ||
                    forcedRequest() != installation ||
                    (external == null && installation == null && installedDialogue() != languages)) {
                    return@LaunchedEffect
                }
                if (RemoteConfig.isFeatureOn(AutomaticCaptionChoice.FEATURE, true)) {
                    chosen
                } else {
                    if (external == null) return@LaunchedEffect
                    AutomaticCaptionChoice.localDialogue(inventory, languages, trackPreferences) ?: return@LaunchedEffect
                }
            } else AutomaticCaptionChoice.localDialogue(inventory, languages, trackPreferences) ?: return@LaunchedEffect
            // Reserve before mounting: the engine publishes a new inventory for the sidecar, which recomposes
            // this effect. The reservation prevents a second automatic overlay for the same loaded engine.
            trackSelectionPhases = trackSelectionPhases.recordAddonSelection()
            mountAddonSubtitle(sub, original, restoredForced = installation != null)
        }

        // Tier 2 follows settled native/add-on decisions. Reserve once, but do not key the
        // running request to poolAttempted: its own reservation must not cancel its download.
        LaunchedEffect(playbackSessionKey, engine, subtitlePoolQuery, pooledSubtitles, pooledPublicationEpoch,
            addonLookupSettled, trackSelectionPhases.audio, trackSelectionPhases.subtitle, trackSelectionPhases.audioMatch,
            poolSignedIn, poolConsent, currentPoolEpoch) {
            if (!poolSignedIn || !poolConsent || currentPlayable.isTrailer || currentPlayable.isLive) return@LaunchedEffect
            val languages = automaticExternalSubtitleLanguages(latestState.audioTracks, latestState.subtitleTracks)
                ?: return@LaunchedEffect
            if (!trackSelectionPhases.mayAttemptPool(latestState.subtitleTracks.isNotEmpty(), addonLookupSettled,
                    AutomaticCaptionChoice.localDialogue(addonSubtitles, languages, trackPreferences) != null)) return@LaunchedEffect
            val query = subtitlePoolQuery ?: return@LaunchedEffect
            val readEpoch = pooledPublicationEpoch?.takeIf { it == currentPoolEpoch } ?: return@LaunchedEffect
            val sub = AutomaticCaptionChoice.pooledDialogue(pooledSubtitles, languages, query.contentKey) ?: return@LaunchedEffect
            selectAutomaticPooledSubtitle(sub, readEpoch)
        }

        // Apply the persisted subtitle appearance to whichever engine is live (mpv sub-* properties / ExoPlayer
        // SubtitleView style). The mpv engine also applies it pre-init; this covers the ExoPlayer path and any
        // future live Settings change once the player-settings screen lands (Round 6).
        LaunchedEffect(engine) { engine.applySubtitleStyle() }
    }
    BindTrackEffects()

    // Keep the existing title lookup and editor independent. Server evidence never enters the
    // shared cache, submit form or provider requests, including when the title has no IMDb mapping.
    val skipTitle = remember(playbackSessionKey) { currentPlayable.mountedSkipIdentity() }
    val markerDuration = playerState.durationMs
    var titleMarkers by remember(playbackSessionKey, engine, markerDuration) {
        mutableStateOf<List<SegmentCandidate>>(emptyList())
    }
    var skipLookupComplete by remember(playbackSessionKey, engine, markerDuration) { mutableStateOf(false) }
    val mayReadTitle = markerDuration > 0L && builtEngine === engine &&
        (currentPlayable.downloadedPlaybackAdmission == null || downloadedFileMounted) &&
        !playerExitRequested && !sourceSwitchState.isSwitching && !playerState.hasEnded && !effectiveError && !castOwned
    LaunchedEffect(playbackSessionKey, engine, markerDuration, mayReadTitle) {
        if (!mayReadTitle || skipLookupComplete || skipTitle == null) return@LaunchedEffect
        val mounted = sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId) ?: return@LaunchedEffect
        fun current(): Boolean {
            val state = engine.state.value
            return mounted() && sourceSwitchState.sessionKey == playbackSessionKey && !sourceSwitchState.isSwitching &&
                engineHolder.get() === engine && state.durationMs == markerDuration && !state.hasEnded && !state.hasError &&
                currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                withCurrentSubtitleOwnerState { true }
        }
        val candidates = skipTitle.loadIfCurrent(::current) { ref ->
            SkipTimestampService.init(context.applicationContext)
            SkipTimestampService.candidates(
                metaId = ref.metaId,
                season = ref.season,
                episode = ref.episode,
                durationSeconds = markerDuration / 1000.0,
                confirmedSpecial = com.vortx.android.player.extras.skipSubmissionSeason(currentPlayable) == 0,
            )
        } ?: return@LaunchedEffect
        titleMarkers = candidates
        skipLookupComplete = true
    }
    LaunchedEffect(playbackSessionKey, engine, serverReader, markerChoice) {
        val request = markerChoice
        if (!request.checking || serverReader == null || !serverReaderCurrent()) return@LaunchedEffect
        val mounted = sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId) ?: return@LaunchedEffect
        val result = request.resolve(serverReader, currentPlayable) {
            // IO sees the synchronous exit/switch fence, terminal evidence and cancellation without
            // depending on a Compose disposal or the main thread repainting the Settings sheet.
            val state = engine.state.value
            if (mounted() && engineHolder.get() === engine && originalPlaybackOwner?.isActive == true &&
                !state.hasEnded && !state.hasError) state.durationMs else 0L
        }
        if (markerChoice === request && serverReaderCurrent()) {
            markerChoice = if (mounted()) result else ServerSegmentReader.Choice()
        }
    }
    // A single terminal sample can also revise the duration. That retires old skip targets, but
    // must not promote an early end while this source’s latest timing is still unknown.
    val waitingForMarkers = ((mayReadTitle || playerState.hasEnded) && skipTitle != null && !skipLookupComplete) ||
        markerChoice.checking
    val titleSkips = rememberTitleSkipSettings(skipStore, skipTitle, currentPlayable, trackViewer, captionSettings.viewer)
    val skipPlan = rememberSkipTimeline(playbackSessionKey, titleMarkers, markerChoice.markers,
        playerState.durationMs, chapters, currentPlayable.isLive || currentPlayable.isTrailer,
        titleSkips?.choices ?: TitleSkipChoices(), waitingForMarkers)
    val skipTimeline = skipPlan.timeline
    val skipSegments = skipTimeline.segments
    SideEffect {
        progressTimeline.protectStory(markerDuration,
            if (waitingForMarkers) Double.POSITIVE_INFINITY else skipTimeline.protectedUntil)
    }
    val latestSkipSegments by rememberUpdatedState(skipSegments)

    val replay = rememberPlayerReplay(
        engine, playbackSessionKey, playerState, controlSheet, trackPreferences,
        rewindInput = rewindInput,
        rewindSettings = captionSettings.takeIf {
            playable.privateSession == null && currentPlayable.privateSession == null && captionSettings.personal
        },
        eligible = !currentPlayable.isLive && !currentPlayable.isTrailer && !castState.isConnected &&
            (currentPlayable.downloadedPlaybackAdmission == null || downloadedFileMounted) &&
            !castChooserOpen && !pip.isInPip && !controlsLocked && !stillWatchingPrompt && !showSkipEditor &&
            !awaitingQuality && canObserveLocalBuffering(partyUi?.phase, partyPanelOpen) && evidenceActive(),
        muted = playerMuted || playerVolume <= 0.0,
        automaticTails = remember(skipSegments, waitingForMarkers, autoSkipDelaySeconds, autoSkipKinds,
            autoSkipCountdown.cancelledSegments, autoSkipCountdown.completedSegments) {
            replayAutomaticTails(skipSegments, waitingForMarkers, autoSkipDelaySeconds, autoSkipKinds, autoSkipCountdown)
        },
        canIssue = {
            evidenceActive() && !pip.isInPip && !controlsLocked && !castChooserOpen && !stillWatchingPrompt &&
                !showSkipEditor && currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                !castManager.state.value.isConnected &&
                sourceSwitchState.playable === currentPlayable && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
                admitCaptionAction { true }
        },
        captionsReady = { poolLoadingId == null && addonSubtitlePreparationJob?.isActive != true &&
            (trackSelectionPhases.subtitle != DefaultTrackPhase.WAITING_FOR_INVENTORY || engine.hasUnlistedPrimarySubtitle) },
        gestureSeek = { gestureHud is PlayerGestureHud.Seek },
        wantsPlayback = { playbackIntent.snapshot().shouldPlay },
        seek = ::seekLocalTo,
    )

    val introPrompts by rememberIntroPrompts(skipStore, captionSettings.viewer, skipTimeline, waitingForMarkers)
    val sceneCare = rememberSceneCare(
        sceneGuard, engine, playerState, currentPlayable, skipTitle, trackViewer, controlSheet, authority = playerAuthority,
        eligible = playable.privateSession == null && !castState.isConnected && !castChooserOpen &&
            !pip.isInPip && !stillWatchingPrompt && !showSkipEditor && !awaitingQuality &&
            (currentPlayable.downloadedPlaybackAdmission == null || downloadedFileMounted) &&
            canObserveLocalBuffering(partyUi?.phase, partyPanelOpen) && evidenceActive(),
        transport = !controlsLocked && replay?.looping != true && replay?.scrubbing?.value != true &&
            gestureHud !is PlayerGestureHud.Seek && playbackIntent.snapshot().shouldPlay,
        audible = !playerMuted && playerVolume > 0.0,
        canIssue = {
            evidenceActive() && !pip.isInPip && !castChooserOpen && !castManager.state.value.isConnected &&
                !stillWatchingPrompt && !showSkipEditor && !awaitingQuality &&
                currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                sourceSwitchState.playable === currentPlayable && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
                withCurrentSubtitleOwnerState { true }
        },
        admitState = ::withCurrentSubtitleOwnerState,
        maySkip = { range ->
            val position = engine.state.value.positionMs
            !controlsLocked && autoSkipDecision == AutoSkipCountdownDecision.Idle &&
                introPrompts.presentedAt(latestSkipSegments, position, autoSkipDecision) == null &&
                allowSceneSkip(range, markerDuration, titleMarkers + markerChoice.markers.orEmpty() +
                    SkipSegments.chapterCandidates(chapters.map { MpvChapter(it.title, it.startMs / 1000.0) },
                        markerDuration / 1000.0), waitingForMarkers)
        },
        seek = ::seekLocalTo,
    )

    // A settings change invalidates only the in-flight countdown.
    val autoSkipPreferences = context.applicationContext
        .getSharedPreferences("vortx_settings", Context.MODE_PRIVATE)
    DisposableEffect(autoSkipPreferences, autoSkipIdentity, playbackSessionKey, engine) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { prefs, key ->
            val positionMs = engine.state.value.positionMs
            val active = activeSkipSegment(latestSkipSegments, positionMs)
            fun currentDelay(): Double = active?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds) ?: 0.0
            val previousDelay = currentDelay()
            when {
                prefs === skipStore.skipKindPrefs -> {
                    val updated = skipStore.autoSkipKinds
                    if (skipStore.canEditPriorities) autoSkipKinds = updated
                }
                key == PlaybackBehaviorSettings.AUTO_SKIP_DELAY_SECONDS_KEY ||
                    key == PlaybackBehaviorSettings.AUTO_SKIP_KEY -> {
                    autoSkipDelaySeconds = PlaybackBehaviorSettings.autoSkipDelaySeconds(context.applicationContext)
                }
                else -> return@OnSharedPreferenceChangeListener
            }
            if (currentDelay() != previousDelay) {
                invalidateAutoSkipPending(positionMs)
            }
        }
        autoSkipPreferences.registerOnSharedPreferenceChangeListener(listener)
        skipStore.skipKindPrefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            autoSkipPreferences.unregisterOnSharedPreferenceChangeListener(listener)
            skipStore.skipKindPrefs.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }

    fun skipOwner() = AutoSkipActionOwner(autoSkipIdentity, playbackSessionKey, engine,
        autoSkipCountdown.epoch, skipSeekRevision, playerState)

    fun ownsSkipAction(owner: AutoSkipActionOwner, segment: SkipSegment, fromMenu: Boolean = false): Boolean {
        val current = owner.engine.state.value
        return builtEngine === owner.engine &&
            engine === owner.engine &&
            engineHolder.get() === owner.engine &&
            playbackSessionKey == owner.sessionKey && sourceSwitchState.sessionKey == owner.sessionKey &&
            originalPlaybackOwner?.isActive == true && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
            skipSeekRevision == owner.seekRevision &&
            (!segment.serverPrompt || (!markerChoice.markers.isNullOrEmpty() && serverReaderCurrent())) &&
            autoSkipIdentity == owner.mediaId &&
            (if (fromMenu) autoSkipCountdown.canSkipFromMenu(segment) else !autoSkipCountdown.isSuppressed(segment)) &&
            partySession?.state?.value?.followingHost != true &&
            (introPrompts.at(latestSkipSegments, current.positionMs) == segment ||
                introPrompts.presentedAt(latestSkipSegments, current.positionMs, autoSkipDecision)?.segment == segment) &&
            (!introPrompts.adjusts(segment) || (owner.stillMounted(current) && skipStore.canEditPriorities)) &&
            !sourceSwitchState.isSwitching &&
            !playerExitRequested &&
            !controlsLocked &&
            !pip.isInPip &&
            !castOwned &&
            !effectiveError &&
            !current.hasEnded && !current.hasError
    }

    fun isCurrentAutoSkipAction(owner: AutoSkipActionOwner, segment: SkipSegment): Boolean =
        ownsSkipAction(owner, segment) &&
            (AutoSkipCountdownPolicy.isCurrent(autoSkipCountdown, owner.mediaId, segment, owner.epoch) ||
                // TV Back can dismiss a leading manual pill before its countdown has begun.
                (introPrompts.leads(segment, owner.engine.state.value.positionMs) &&
                    autoSkipCountdown.mediaId == owner.mediaId && autoSkipCountdown.epoch == owner.epoch))

    fun cancelAutomaticSkip(segment: SkipSegment, owner: AutoSkipActionOwner) {
        if (!isCurrentAutoSkipAction(owner, segment)) return
        val next = autoSkipCountdown.detachedCopy()
        AutoSkipCountdownPolicy.bindMedia(next, autoSkipIdentity)
        AutoSkipCountdownPolicy.cancel(next, segment)
        autoSkipCountdown = next
        autoSkipDecision = AutoSkipCountdownDecision.Idle
    }

    fun manualSkip(pressed: SkipSegment, owner: AutoSkipActionOwner, fromMenu: Boolean = false): Boolean {
        // The active file may have supplied better timing since the viewer pressed the button.
        val positionMs = owner.engine.state.value.positionMs
        val segment = SkipSegments.manualTarget(latestSkipSegments, positionMs, pressed.kind, introPrompts)
            ?: return false
        if (pressed.promptVisible != segment.promptVisible ||
            !introPrompts.acceptsCorrection(pressed, segment, positionMs) || !ownsSkipAction(owner, segment, fromMenu)) return false
        val upperBound = latestState.durationMs.takeIf { it > 0L }
        val target = (segment.end * 1000.0).roundToLong()
            .coerceAtLeast(0L)
            .let { candidate -> upperBound?.let { candidate.coerceAtMost(it) } ?: candidate }
        // A manual action is terminal for this exact segment, but it still fences any queued automatic
        // seek before the engine receives the viewer's target.
        val next = autoSkipCountdown.detachedCopy()
        AutoSkipCountdownPolicy.bindMedia(next, autoSkipIdentity)
        AutoSkipCountdownPolicy.complete(next, segment)
        AutoSkipCountdownPolicy.invalidatePending(next, latestState.positionMs)
        invalidateDownloadedEnd()
        skipSeekRevision++
        val before = engine.state.value
        engine.seekTo(target)
        mountedSource.episodeResume?.viewerSeek(before, engine.state.value, target)
        progressTimeline.issuedSkip(before, engine.state.value, segment)
        subtitleTimingSeeks.tryEmit(target)
        partyPublisher.get()?.invoke("seek", target)
        autoSkipCountdown = next
        autoSkipDecision = AutoSkipCountdownDecision.Idle
        return true
    }

    fun titleSkipMenu(): TitleSkipMenu? {
        val settings = titleSkips ?: return null
        val page = controlSheet.page
        if (!page.sheet.editingTitleSkips && page.sheet != ControlSheet.PLAYER_SETTINGS) return null
        fun current() = controlSheet.page === page && settings.current() && evidenceActive() &&
            !controlsLocked && !pip.isInPip && !castChooserOpen && !stillWatchingPrompt && !awaitingQuality &&
            currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
            sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
            playerState.acceptsTitleSkipEdit(engine.state.value,
                canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null))
        if (!current()) return null
        val active = introPrompts.at(skipSegments, playerState.positionMs)?.takeUnless {
            it.kind == SkipSegment.Kind.PREVIEW || !autoSkipCountdown.canSkipFromMenu(it)
        }
        val owner = skipOwner()
        return TitleSkipMenu(settings.series, settings.choices, skipPlan, autoSkipDelaySeconds, autoSkipKinds,
            active?.kind, settings.failed, save = { next ->
                if (page.sheet.editingTitleSkips && withCurrentSubtitleOwnerState { current() && settings.save(next) }) {
                    invalidateAutoSkipPending(engine.state.value.positionMs)
                }
            }, skip = {
                if (active != null && page.sheet == ControlSheet.TITLE_SKIPS && current() &&
                    owner.stillMounted(engine.state.value)) manualSkip(active, owner, fromMenu = true)
            })
    }

    val visiblePrompt = if (!controlSheet.value.editingTitleSkips && partyUi?.followingHost != true &&
        !controlsLocked && !pip.isInPip && !castOwned && !effectiveError &&
        !playerState.hasEnded && !sourceSwitchState.isSwitching && !playerExitRequested) {
        introPrompts.presentedAt(skipSegments, playerState.positionMs, autoSkipDecision)?.takeUnless {
            autoSkipCountdown.isSuppressed(it.segment) || playerState.seekPending && introPrompts.leads(it.segment, playerState.positionMs)
        }
    } else null
    val visibleSkip = visiblePrompt?.segment
    val visibleSkipDelay = visibleSkip?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds)
    var skipPillFocusedCancel by remember(playbackSessionKey, visibleSkip?.kind, skipSeekRevision, visibleSkipDelay) {
        mutableStateOf(visiblePrompt?.manual == false)
    }

    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindSkipCountdown() {
        val followingPartyHost = partyUi?.followingHost == true
        var skipWasFollowing by remember(autoSkipIdentity) { mutableStateOf(false) }
        // Advance only from real engine telemetry. A paused, buffering, terminal, replacing, cast, PiP,
        // locked, errored, or exiting player cannot spend countdown time. The decision is retained as Compose
        // state so its actual five-second (or user-selected) remaining value drives the visible prompt.
        LaunchedEffect(
            autoSkipIdentity,
            autoSkipDelaySeconds,
            autoSkipKinds,
            followingPartyHost,
            partyUi?.phase,
            controlSheet.value.editingTitleSkips,
            replay?.looping,
            waitingForMarkers,
            skipSegments,
            playerState.positionMs,
            playerState.isPaused,
            playerState.isBuffering,
            playerState.hasEnded,
            effectiveError,
            sourceSwitchState.isSwitching,
            castOwned,
            pip.isInPip,
            controlsLocked,
            playerExitRequested,
            engine,
        ) {
            val positionMs = latestState.positionMs.coerceAtLeast(0L)
            val activeSegment = activeSkipSegment(skipSegments, positionMs)
            val tailSegment = activeSegment?.isReplayTail == true
            val suppressAutomaticSkip = mountedSource.episodeResume?.protecting == true ||
                partySession?.state?.value?.followingHost == true ||
                !canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) ||
                controlSheet.value.editingTitleSkips ||
                (activeSegment?.kind == SkipSegment.Kind.CREDITS && episodeEnd?.holdsCredits == true) ||
                (replay?.looping == true && !tailSegment)
            if (skipWasFollowing != suppressAutomaticSkip) {
                invalidateAutoSkipPending(positionMs)
                skipWasFollowing = suppressAutomaticSkip
            }
            val awaitingSceneBoundary = waitingForMarkers && tailSegment
            val engineMounted = builtEngine === engine && engineHolder.get() === engine
            val playbackActive = engineMounted && !suppressAutomaticSkip &&
                playbackIntent.snapshot().shouldPlay &&
                !latestState.isPaused &&
                !latestState.isBuffering &&
                !latestState.hasEnded &&
                !effectiveError &&
                !sourceSwitchState.isSwitching &&
                !castOwned &&
                !pip.isInPip &&
                !controlsLocked &&
                !playerExitRequested
            val expectedMedia = autoSkipIdentity
            val expectedSession = playbackSessionKey
            val expectedEngine = engine
            // Never mutate the object currently held by Compose. The policy mutates its state in place, so
            // each telemetry sample gets a detached working copy and publishes that replacement atomically.
            val nextCountdown = autoSkipCountdown.detachedCopy()
            val decision = AutoSkipCountdownPolicy.advance(
                state = nextCountdown,
                mediaId = expectedMedia,
                segment = activeSegment,
                positionMs = positionMs,
                durationMs = latestState.durationMs.takeIf { it > 0L },
                playbackActive = playbackActive,
                delaySeconds = if (suppressAutomaticSkip || awaitingSceneBoundary) 0.0 else activeSegment?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds) ?: 0.0,
            )
            autoSkipCountdown = nextCountdown
            autoSkipDecision = decision

            if (decision is AutoSkipCountdownDecision.Skip && activeSegment != null && !activeSegment.serverPrompt) {
                // Re-check all ownership immediately before the seek. A source switch, user seek, engine
                // replacement, or cast/PiP transition may have invalidated this decision since the sample.
                val currentEngineState = expectedEngine.state.value
                val currentPositionSec = currentEngineState.positionMs.coerceAtLeast(0L) / 1000.0
                val stillCurrent = autoSkipCountdown.mediaId == expectedMedia &&
                    mountedSource.episodeResume?.protecting != true &&
                    !activeSegment.manualOnly && activeSkipSegment(latestSkipSegments, currentEngineState.positionMs) == activeSegment &&
                    partySession?.state?.value?.followingHost != true &&
                    canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
                    !controlSheet.value.editingTitleSkips && titleSkips?.current?.invoke() != false &&
                    playerState.acceptsTitleSkipEdit(currentEngineState, currentPlayable.providerIsCurrent() &&
                        !currentPlayable.serverAccessEnded()) &&
                    AutoSkipCountdownPolicy.isCurrent(
                        state = autoSkipCountdown,
                        mediaId = expectedMedia,
                        segment = activeSegment,
                        epoch = decision.epoch,
                    ) &&
                    playbackSessionKey == expectedSession && sourceSwitchState.sessionKey == expectedSession &&
                    originalPlaybackOwner?.isActive == true && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                    builtEngine === expectedEngine &&
                    engineHolder.get() === expectedEngine &&
                    playbackIntent.snapshot().shouldPlay &&
                    !currentEngineState.isPaused &&
                    !currentEngineState.isBuffering &&
                    !currentEngineState.hasEnded &&
                    currentPositionSec >= activeSegment.start &&
                    currentPositionSec < activeSegment.end &&
                    !effectiveError &&
                    !sourceSwitchState.isSwitching &&
                    !castOwned &&
                    !pip.isInPip &&
                    !controlsLocked &&
                    !playerExitRequested &&
                    engineMounted &&
                    playbackActive
                if (stillCurrent) {
                    skipSeekRevision++
                    expectedEngine.seekTo(decision.targetPositionMs)
                    progressTimeline.issuedSkip(currentEngineState, expectedEngine.state.value, activeSegment)
                    val committedCountdown = autoSkipCountdown.detachedCopy()
                    if (
                        AutoSkipCountdownPolicy.completeIfCurrent(
                            state = committedCountdown,
                            segment = activeSegment,
                            epoch = decision.epoch,
                        )
                    ) {
                        autoSkipCountdown = committedCountdown
                        autoSkipDecision = AutoSkipCountdownDecision.Idle
                        skipPillFocusedCancel = false
                    }
                }
            }
        }
    }
    BindSkipCountdown()

    val trickplayCapture = rememberPlaybackPicture(
        playbackSessionKey, engine, playerState, trackViewer, sourceSwitchCoordinator,
        privateSession = currentPlayable.privateSession != null,
        eligible = evidenceActive() && !runtimeMismatch && !castChooserOpen && !pip.isInPip &&
            !stillWatchingPrompt && !showSkipEditor && !awaitingQuality &&
            (currentPlayable.downloadedPlaybackAdmission == null || downloadedFileMounted) &&
            canObserveLocalBuffering(partyUi?.phase, partyPanelOpen),
        timeline = skipTimeline, scenes = sceneCare.previewRanges, waiting = waitingForMarkers,
        create = { TrickplaySession(context, originalPlaybackOwner, trackViewer) },
        canIssue = {
            evidenceActive() && afrHolder.get()?.isSettling() != true && !castManager.state.value.isConnected &&
                currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                sourceSwitchState.playable === currentPlayable && withCurrentSubtitleOwnerState { true }
        },
    )

    fun requestEpisodeSwitch(episode: Episode, advance: Boolean = false) {
        val resolver = currentOnSwitchEpisode
        val currentRef = sourceSwitchState.playable.mediaRef
        if (
            resolver != null && !playerExitRequested && sourceSwitchState.sessionKey == playbackSessionKey &&
            !(currentRef?.isSeries == true && currentRef.season == episode.season && currentRef.episode == episode.episode)
        ) {
            sourceSwitchCoordinator.beginEpisodeRequest(sourceSwitchState, episode, fromDrawer = !advance)?.let { authority ->
                cancelAddonSubtitlePreparation()
                sourceTerminalFence.reopenManualRetry(sourceSwitchState.revision)
                sourceSwitchState = beginPlayerEpisodeSwitch(sourceSwitchState, episode, authority, advance = advance)
            }
        }
    }

    fun playManualNext(episode: Episode) = requestEpisodeSwitch(episode, advance = true)

    // When playback reaches its natural end, hand the ended signal to the host: the phone shell's Up
    // Next auto-advance for a series episode with a successor, or a plain return to the detail page
    // otherwise ([onEnded] defaults to [onBack]). GATED on ended-and-not-errored: a failed source must
    // surface the error overlay, never fire the next-episode auto-advance (the audit's wrong-auto-
    // advance defect). The mpv engine now keeps hasEnded/hasError mutually exclusive at the source;
    // this is the belt-and-suspenders at the dispatch seam, and it also covers the watchdog's verdict.
    //
    // Both engines must pass the file-length and playhead checks before any end callback can advance
    // the episode. A truncated file goes through the existing runtime-mismatch recovery path.
    var queueCompletionAttempted by remember(playbackSessionKey) { mutableStateOf(false) }
    var downloadedCompletionAttempted by remember(playbackSessionKey, engine) { mutableStateOf(false) }
    @Composable
    @androidx.compose.runtime.NonRestartableComposable
    fun BindProgressEffects() {
        val closing = remember(playbackSessionKey, engine) { EpisodeClosingFrames() }
        val autoplay = episodeEnd != null && episodeEndOptions(captionSettings.viewer).first.autoplay
        SideEffect { closing.observe(playerState, effectiveError, SystemClock.elapsedRealtime()) }
        BindEpisodeEnd(episodeEnd, playerState, engine, skipTimeline, waitingForMarkers, isTvPlayer,
            remaining = visiblePrompt?.remainingSeconds,
            keep = { visibleSkip?.let { cancelAutomaticSkip(it, skipOwner()) } },
            skip = visibleSkip?.takeIf { it.kind == SkipSegment.Kind.CREDITS && it.promptVisible }?.let { marker ->
                val owner = skipOwner()
                val issue: () -> Unit = { manualSkip(marker, owner) }
                issue
            }, canInteract = {
                (!isLocalSession || playerState.hasEnded && currentPlayable.downloadedPlaybackAdmission != null) &&
                    !awaitingQuality && !effectiveError && !playerExitRequested &&
                    !sourceSwitchState.isSwitching && sourceSwitchState.sessionKey == playbackSessionKey &&
                    originalPlaybackOwner?.isActive == true && engineHolder.get() === engine &&
                    !sleepAtEpisodeEnd && !controlsLocked && !pip.isInPip && !stillWatchingPrompt &&
                    !castManager.state.value.isConnected && !castChooserOpen && !showSkipEditor &&
                    controlSheet.value == ControlSheet.NONE && subtitleTimingUi.ear == null && replay?.looping != true &&
                    canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
                    currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded()
            }, play = ::playManualNext, sources = currentOnEpisodeSources, pause = ::userTogglePlayback)
        val offerPostPlay = rememberPostPlay(playbackSessionKey, currentPlayable, browseHost, isTvPlayer, eligible = {
            val final = engine.state.value
            final.hasEnded && !final.hasError && final.durationMs > 0 && !final.seekPending &&
                !isJunkEof(final.positionMs, final.durationMs, currentPlayable) &&
                sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && !sourceSwitchState.isSwitching &&
                sourceSwitchState.sessionKey == playbackSessionKey && engineHolder.get() === engine &&
                originalPlaybackOwner?.isActive == true && !playerExitRequested && !effectiveError &&
                currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded() &&
                !controlsLocked && !pip.isInPip && !stillWatchingPrompt && !showSkipEditor &&
                controlSheet.value == ControlSheet.NONE && subtitleTimingUi.ear == null &&
                !castManager.state.value.isConnected && !castChooserOpen &&
                canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
                lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        }, exit = ::retirePlayer, engine = engine, coordinator = sourceSwitchCoordinator)
        LaunchedEffect(
            playbackSessionKey, playerState.hasEnded, sourceSwitchState.isSwitching, playerExitRequested,
            downloadedEndRevision, engine.takeIf { isLocalSession }, awaitingQuality, playerState.seekRevision, playerState.seekPending,
            isLocalSession && (playerState.hasError || stallError || runtimeMismatch || knownAudioMismatch || qualityMismatch),
            isLocalSession && sleepAtEpisodeEnd,
            isLocalSession && isDownloadedNaturalCompletion(currentPlayable, playerState),
        ) {
            if (!playerState.hasEnded && episodeEnd?.terminal != null) {
                sourceSwitchCoordinator.withdrawEpisodeHandoff(outerPlaybackSessionId)
                episodeEnd.replay()
            }
            if (isLocalSession && !playerState.hasEnded) downloadedCompletionAttempted = false
            val s = latestState
            if (
                !playerState.hasEnded || awaitingQuality || s.hasError || stallError || runtimeMismatch || knownAudioMismatch || qualityMismatch ||
                    sourceTerminalFence.suppress(
                        revision = sourceSwitchState.revision,
                        replacementPending = sourceSwitchState.isSwitching,
                        terminal = playerState.hasEnded,
                    ) ||
                    playerExitRequested
            ) return@LaunchedEffect
            if (currentPlayable.shouldCloseFailedTrailer(s.hasEnded, false, s.positionMs, s.durationMs)) return@LaunchedEffect
            if (currentPlayable.serverAccessEnded() || !progressTimeline.admitsEnd(s)) return@LaunchedEffect
            val requestedEnd = queueCount == 0 && !currentPlayable.userForcedSource &&
                episodeEnd?.watchingCredits == false && !episodeEnd.holdsCredits && replay?.looping != true &&
                !waitingForMarkers && !skipTimeline.holdsAdvance(s.durationMs) && recoveryNext(s) != null
            val lateCredits = queueCount == 0 && episodeEnd?.watchingCredits == false &&
                (skipTimeline.canHandoffLateCredits(s, closing.last, currentPlayable, waitingForMarkers) ||
                    !episodeEnd.holdsCredits && closing.canHandoff(s, currentPlayable, skipTimeline, waitingForMarkers,
                        autoplay, SystemClock.elapsedRealtime()) { engine.completedEpisodeInput(currentPlayable, s) }) &&
                recoveryNext() != null
            if (isJunkDuration(s.durationMs, currentPlayable) || isJunkEof(s.positionMs, s.durationMs, currentPlayable) ||
                skipTimeline.endsBeforeStory(s.positionMs, s.durationMs, pending = waitingForMarkers)) {
                if (!lateCredits && (isJunkDuration(s.durationMs, currentPlayable) ||
                    !requestedEnd && !progressTimeline.completedCreditsSkip(s, skipTimeline, waitingForMarkers))) {
                    // Without proof, a forced rejected file offers manual recovery or a return to details.
                    engine.disarmNextEpisodePrefetch("junk")
                    if (episodeStopAction(recoveryNext() != null, true, currentPlayable.userForcedSource) ==
                        EpisodeStopAction.RETIRE) retirePlayer() else runtimeMismatch = true
                    return@LaunchedEffect
                }
            }
            if (currentPlayable.privateSession != null) {
                retirePlayer()
                return@LaunchedEffect
            }
            // Queue and episode callbacks can retire the owner before disposal can confirm the last tick.
            if (!lateCredits && !requestedEnd) progressTimeline.finish(s.positionMs, s.durationMs)
            else if (requestedEnd) progressTimeline.finishRequestedEnd(s)
            // An explicit system window is permission for this source alone.
            if (pip.isInPip) {
                engine.disarmNextEpisodePrefetch("picture")
                retirePlayer()
                return@LaunchedEffect
            }
            // Sleep timer set to "End of episode": this one finished, so STOP here (leave the player) rather
            // than auto-advancing to the next episode. Mirrors the Apple sleepAtEpisodeEnd branch.
            if (sleepAtEpisodeEnd) {
                sleepAtEpisodeEnd = false
                engine.disarmNextEpisodePrefetch("sleep")
                retirePlayer()
                return@LaunchedEffect
            }
            if (isLocalSession) {
                if (downloadedCompletionAttempted) return@LaunchedEffect
                downloadedCompletionAttempted = true
                val onLocalEnd = currentOnDownloadedNaturalEnd
                if (currentPlayable.downloadedPlaybackAdmission == null || onLocalEnd == null ||
                    !isDownloadedNaturalCompletion(currentPlayable, s)) {
                    retirePlayer()
                    return@LaunchedEffect
                }
                val admission = DownloadedNaturalEndAdmission {
                    !playerExitRequested && !sourceSwitchState.isSwitching && !sleepAtEpisodeEnd &&
                        sourceSwitchState.sessionKey == playbackSessionKey && engineHolder.get() === engine &&
                        originalPlaybackOwner?.isActive == true && !stallError && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch &&
                        isDownloadedNaturalCompletion(currentPlayable, engine.state.value)
                }
                activeDownloadedEnd = admission
                try {
                    if (admission.isCurrent() && onLocalEnd(currentPlayable, admission)) return@LaunchedEffect
                    currentCoroutineContext().ensureActive()
                    if (admission.isCurrent()) retirePlayer()
                } finally {
                    admission.retire()
                    if (activeDownloadedEnd === admission) activeDownloadedEnd = null
                }
                return@LaunchedEffect
            }
            // The queue never inherits the manual-forced-source exemption. Ordinary series Up Next keeps
            // its existing behavior, while a queued title requires this original non-junk natural end.
            if (!queueCompletionAttempted && !currentPlayable.isTrailer && !currentPlayable.userForcedSource &&
                !isJunkEof(s.positionMs, s.durationMs, currentPlayable)
            ) {
                queueCompletionAttempted = true
                if (currentOnQueueNaturalEnd?.invoke() == true) {
                    engine.disarmNextEpisodePrefetch("queue")
                    return@LaunchedEffect
                }
            }
            if (sourceSwitchState.sessionKey != playbackSessionKey || !progressTimeline.admitsEnd(s)) return@LaunchedEffect
            if (offerPostPlay(s)) {
                engine.disarmNextEpisodePrefetch("postPlay")
                return@LaunchedEffect
            }
            if (episodeEnd?.watchingCredits == true) {
                engine.disarmNextEpisodePrefetch("credits")
                retirePlayer()
                return@LaunchedEffect
            }
            if (!sourceSwitchCoordinator.offerEpisodeHandoff(outerPlaybackSessionId)) return@LaunchedEffect
            episodeEnd?.capture(s, engine, sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)) {
                !playerExitRequested && !sleepAtEpisodeEnd && engineHolder.get() === engine &&
                    sourceSwitchState.sessionKey == playbackSessionKey && !sourceSwitchState.isSwitching &&
                    originalPlaybackOwner?.isActive == true && currentPlayable.providerIsCurrent() &&
                    !currentPlayable.serverAccessEnded() && progressTimeline.admitsEnd(engine.state.value)
            }
            BingeHandoffTrace.recorder.armAtEof()
            currentOnEnded()
        }

        // Periodic progress writeback while playing, so Continue Watching updates live. The engine's state
        // position advances ~1s on both engines (mpv's time-pos observer, ExoPlayer's position ticker), so a
        // throttled read here is accurate; the host debounces the engine dispatch.
        //
        // NEVER-POISON GATE: a junk-length file must not attribute progress to the real episode -- a tick
        // of (pos~=10s, dur~=10s) reads as a NEAR-END ratio and the repo's end-of-session write would mark
        // the episode WATCHED off it. Gated on the [runtimeMismatch] verdict AND the synchronous
        // [isJunkDuration] read of the same snapshot, so even the first tick after the duration lands can
        // never race the verdict state and slip a poisoned ratio through. A genuine mid-play error is NOT
        // gated (a real 30-minute watch that then dies still deserves its resume point).
        LaunchedEffect(engine, episodeEnd) {
            val preload = episodeEnd?.preload
            if (preload != null) launch {
                engine.state.map { it.nextEpisodeWindow() }.distinctUntilChanged().collect { window ->
                    if (window != NextEpisodeWindow.WAITING) preload.wake()
                }
            }
            val network = (context.applicationContext as? VortXApplication)?.networkUse?.state
            if (network != null) launch {
                network.map { it.online }.distinctUntilChanged().collect { online ->
                    if (online) {
                        preload?.wake()
                    } else if (!sourceSwitchState.isSwitching && !playerExitRequested && engineHolder.get() === engine) {
                        engine.disarmNextEpisodePrefetch("offline")
                    }
                }
            }
            var reportAt = SystemClock.elapsedRealtime() + PROGRESS_REPORT_MS
            while (true) {
                val report = if (preload == null) {
                    delay(PROGRESS_REPORT_MS)
                    true
                } else preload.awaitReport(reportAt) { SystemClock.elapsedRealtime() }
                if (report) reportAt = SystemClock.elapsedRealtime() + PROGRESS_REPORT_MS
                val s = engine.state.value
                if (!s.isPaused && !awaitingQuality && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch &&
                    !s.hasEnded && s.canReportLocalProgress(currentPlayable)) {
                    if (currentPlayable.serverAccessEnded()) continue
                    if (s.seekPending) continue
                    if (report) progressTimeline.local(s.positionMs, s.durationMs, buffering = s.isBuffering)
                    // A resumed engine can report a position in the credits before its first frame.
                    // Don't spend both preparation attempts while this mount still lacks playback evidence.
                    if (!s.hasPlaybackReceipt()) continue
                    if (s.durationEstimated) continue
                    // PLR-8: drive the host's next-episode preload with the live position/duration. The host
                    // decides (via its policy) when to warm; a movie / trailer / no-successor host no-ops.
                    // A LOCAL session never drives it: warming resolves through the host's detail ViewModel,
                    // which for a download play can belong to an earlier streamed title (AND-DL-01).
                    val castOwned = castManager.state.value.let { it.isConnected && it.owner == castOwner }
                    if (network?.value?.online == true && !isLocalSession && !castOwned && !sourceSwitchState.isSwitching && !playerExitRequested &&
                        episodeEnd?.watchingCredits != true && !currentPlayable.serverAccessEnded()) {
                        val playingVideo = currentPlayable.takeIf {
                            !s.isBuffering && !s.hasError && !sleepAtEpisodeEnd && !partyFollower() &&
                                !stillWatchingPrompt && !it.isTrailer && !it.isLive && !isJunkDuration(s.durationMs, it)
                        }
                        val prepared = currentOnWarmNext(s.positionMs, s.durationMs, playingVideo)
                        // NEXT EPISODE PREFETCH (BingePrefetchHandoff.kt): in the last 150 s, let the engine open the
                        // prepared next episode ahead of the advance, once per file. The advance input mirrors the
                        // end-of-episode branch; the host's value already accounts for the queue and the resolver.
                        BingePrefetchArmTick.nextToArm(
                            enabled = BingePrefetchConfig.isEnabled(RemoteConfig::isFeatureOn),
                            engineSupports = engine.supportsNextEpisodePrefetch,
                            live = currentPlayable.isLive,
                            positionMs = s.positionMs,
                            durationMs = s.durationMs,
                            autoplayAdvances = BingePrefetchArmTick.autoplayAdvances(
                                sleepAtEpisodeEnd = sleepAtEpisodeEnd, localSession = isLocalSession,
                                trailer = currentPlayable.isTrailer, castOwned = castOwned,
                                runtimeMismatch = runtimeMismatch, knownAudioMismatch = knownAudioMismatch,
                                qualityMismatch = qualityMismatch, hasError = s.hasError,
                            ),
                            advanceInFlight = sourceSwitchState.isSwitching || playerExitRequested,
                            prepared = prepared,
                        )?.let(engine::armNextEpisodePrefetch)
                    }
                }
            }
        }

        // Save-on-exit also runs on engine replacement. Preserve resume without confirming a watch.
        DisposableEffect(engine) {
            onDispose { progressTimeline.exit(engine.state.value, currentPlayable) }
        }

        if (onMoviePresentation != null && currentPlayable.privateSession == null && playable.privateSession == null) {
            val source = remember(playbackSessionKey, engine) { Any() }
            SideEffect {
                val mounted = !castOwned && !playerExitRequested && !sourceSwitchState.isSwitching &&
                    !awaitingQuality && !stallError && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch &&
                    originalPlaybackOwner?.isActive == true && currentPlayable.playbackContext == playable.playbackContext &&
                    playbackSessionKey.ownsPlaybackReceipt(sourceSwitchState.sessionKey, engineHolder.get() === engine)
                onMoviePresentation(source, playerState.takeIf { mounted })
            }
        }
        PlaybackScrobbleEffect(playbackSessionKey, currentPlayable, playerState, progressTimeline, trackViewer,
            awaitingQuality || runtimeMismatch || knownAudioMismatch || qualityMismatch)
    }
    BindProgressEffects()

    // TV re-reveal path: when the chrome hides, its focusable buttons leave composition and D-pad input
    // would dead-end. Parking focus on the root box lets the next key press land in [onKeyEvent] below,
    // which consumes it and re-shows the controls (Back/Escape excepted, so Back still exits the player).
    val rootFocus = remember { FocusRequester() }
    fun keyboardOverlayOpen() = controlSheet.value != ControlSheet.NONE || showSkipEditor || partyPanelOpen ||
        castChooserOpen || castOwned || stillWatchingPrompt || subtitleTimingUi.ear != null
    val overlayOpen = keyboardOverlayOpen()

    // Keep media-session setup outside the large player composition's generated method.
    @Composable
    fun bindSystemMediaSession(): (() -> Boolean)? {
        val profiles = com.vortx.android.profile.ProfileStore.sharedOrNull()
        val route = episodeEnd?.vm
        fun currentNext(): SystemNextOffer<Episode>? {
            val host = episodeEnd ?: return null
            val state = engine.state.value
            val lifecycle = lifecycleOwner.lifecycle.currentState
            val intent = playbackIntent.snapshot()
            if (!lifecycle.isAtLeast(Lifecycle.State.CREATED) ||
                !lifecycle.isAtLeast(Lifecycle.State.STARTED) && pauseWhenBackgrounded() ||
                intent.blockers.isNotEmpty() || intent.sourceTerminal || !playbackIntent.isBound(engine) ||
                isLocalSession || currentPlayable.privateSession != null || currentPlayable.isTrailer || currentPlayable.isLive ||
                currentPlayable.downloadedPlaybackAdmission != null || currentPlayable.mediaRef?.isSeries != true ||
                sourceSwitchState.currentSource?.externalUrl != null || sourceSwitchState.currentSource == null ||
                !state.hasPlaybackReceipt() || state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY ||
                state.durationMs <= 0 || isJunkDuration(state.durationMs, currentPlayable) ||
                // Media3's existing transport proof requires the active seekable item and rejects ad periods.
                engine is ExoPlayerEngine && !engine.canReplay(state.seekLoad) ||
                !evidenceActive() || !sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) ||
                sourceSwitchState.playable !== currentPlayable || currentOnSwitchEpisode == null ||
                awaitingQuality || showStartupCover || controlsLocked || keyboardOverlayOpen() || sidebarFocused ||
                sleepAtEpisodeEnd || replay?.looping == true || pip.isInPip || hostActivity?.isInPictureInPictureMode == true ||
                castManager.state.value.isConnected ||
                !canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) ||
                host.watchingCredits || host.holdsCredits ||
                !currentPlayable.providerIsCurrent() || currentPlayable.serverAccessEnded()
            ) return null
            val roster = profiles?.pickerRoster?.value ?: return null
            if (!profiles.isUnrestrictedAdult(roster) ||
                trackViewer?.retainedBy(com.vortx.android.sources.TrackViewer.current(subtitleApplication)) != true ||
                !withCurrentSubtitleOwnerState { true }) return null
            return host.next()?.let { SystemNextOffer(it, state.seekLoad, state.seekRevision) }
        }
        return PlayerMediaSessionEffect(
            engine = engine,
            source = playbackSessionKey,
            playable = currentPlayable,
            speed = speed,
            rewindInput = rewindInput,
            setUserPlaying = ::userSetPlaying,
            episodeResume = mountedSource.episodeResume,
            onUserSeek = {
                invalidateDownloadedEnd()
                skipSeekRevision++
                invalidateAutoSkipPending(engine.state.value.positionMs)
            },
            onSeekIssued = { before, after ->
                viewerEndSeek.issued(before, after, playbackIntent.snapshot())
            },
            readNext = ::currentNext,
            playNext = ::playManualNext,
            observeNext = listOfNotNull(
                lifecycleOwner.lifecycle.currentStateFlow, castManager.state, partySession?.state,
                route?.meta, route?.selectedEpisodeId, profiles?.pickerRoster, profiles?.activeProfile,
                subtitleSyncManager?.sessionOwnerPresentation,
            ),
        )
    }
    val windowMediaNext = bindSystemMediaSession()

    // Once the TV player is mounted, Back clears its visible chrome before leaving playback.
    // Child sheets handle their own Back. The earlier exit handler still covers startup.
    BackHandler(enabled = isTvPlayer && !playerExitRequested) {
        playbackKeys.cancel()
        if (controlsVisible && !controlsLocked && !pip.isInPip && !effectiveError && !keyboardOverlayOpen()) {
            controlsVisible = false
        } else {
            exitPlayer()
        }
    }
    LaunchedEffect(controlsVisible, overlayOpen) {
        // Phone/tablet has no TV chrome focus parking, so the video receives keys immediately on entry
        // and again after a sheet closes. While an overlay is open, leave its focus where it belongs.
        if (!sidebarFocused && !overlayOpen && (!isTvPlayer || !controlsVisible)) runCatching { rootFocus.requestFocus() }
    }
    val consumedKeyboardKeys = remember { mutableSetOf<Pair<Int, Int>>() }

    fun userEdgeSeek(forward: Boolean): Long? {
        val state = engine.state.value
        if (keyboardOverlayOpen() || effectiveError || pip.isInPip || playerExitRequested ||
            sourceSwitchState.isSwitching || originalPlaybackOwner?.isActive != true || engineHolder.get() !== engine) return null
        val target = steps.edgeTarget(forward, legacyStep, state.positionMs, state.durationMs, chapters, currentPlayable.isLive)
            ?: return null
        if (steps.chapterEdges) userSeekLocalTo(target) else userSeekLocalBy(if (forward) seekStepMs else -backStepMs)
        return target
    }

    fun performKeyboardShortcut(shortcut: PlayerKeyboardShortcut, keyCode: Int): Boolean {
        when (shortcut) {
            PlayerKeyboardShortcut.TOGGLE_PLAYBACK -> {
                showControls()
                if (subtitleTimingHost.requestLinePause()) userSetPlaying(false) else userTogglePlayback()
            }
            PlayerKeyboardShortcut.SEEK_BACK, PlayerKeyboardShortcut.SEEK_FORWARD -> {
                showControls()
                userSeekLocalBy(if (shortcut == PlayerKeyboardShortcut.SEEK_FORWARD) seekStepMs else -backStepMs)
            }
            PlayerKeyboardShortcut.SEEK_PERCENT -> {
                val duration = engine.state.value.durationMs
                if (duration <= 0L || currentPlayable.isLive) return false
                showControls()
                val percentage = (keyCode - AndroidKeyEvent.KEYCODE_0) / 10.0
                rewindInput.manual { userSeekLocalTo((duration * percentage).roundToLong()) }
            }
            PlayerKeyboardShortcut.VOLUME_UP, PlayerKeyboardShortcut.VOLUME_DOWN -> {
                showControls()
                setPlayerVolume(playerVolume + if (shortcut == PlayerKeyboardShortcut.VOLUME_UP) 5.0 else -5.0)
            }
            PlayerKeyboardShortcut.TOGGLE_MUTE -> {
                showControls()
                togglePlayerMute()
            }
            PlayerKeyboardShortcut.PREFERRED_SUBTITLE -> return togglePreferredPrimarySubtitle()
            PlayerKeyboardShortcut.AUDIO_MENU, PlayerKeyboardShortcut.SUBTITLE_MENU,
            PlayerKeyboardShortcut.PLAYBACK_INFO -> {
                if (shortcut == PlayerKeyboardShortcut.AUDIO_MENU && engine.state.value.audioTracks.isEmpty()) {
                    return false
                }
                showControls()
                controlSheet.value = when (shortcut) {
                    PlayerKeyboardShortcut.AUDIO_MENU -> ControlSheet.AUDIO
                    PlayerKeyboardShortcut.SUBTITLE_MENU -> ControlSheet.SUBTITLE
                    else -> ControlSheet.INFO
                }
            }
            PlayerKeyboardShortcut.SLOWER, PlayerKeyboardShortcut.FASTER -> {
                val next = if (shortcut == PlayerKeyboardShortcut.FASTER) SPEED_PRESETS.firstOrNull { it > speed }
                else SPEED_PRESETS.lastOrNull { it < speed }
                next?.let(::setPlayerSpeed)
            }
            PlayerKeyboardShortcut.NEXT_ASPECT -> {
                val modes = VideoScaleMode.entries
                setPlayerScaleMode(modes[(scaleMode.ordinal + 1) % modes.size])
            }
            PlayerKeyboardShortcut.PICTURE_IN_PICTURE -> {
                if (!pip.supported) return false
                pip.enter()
            }
            PlayerKeyboardShortcut.SKIP_SEGMENT -> {
                val segment = introPrompts.at(skipSegments, engine.state.value.positionMs)
                    ?.takeUnless { autoSkipCountdown.isSuppressed(it) }
                    ?: return false
                if (!manualSkip(segment, skipOwner())) return false
            }
            PlayerKeyboardShortcut.PREVIOUS_EPISODE, PlayerKeyboardShortcut.NEXT_EPISODE -> {
                if (isLocalSession || currentOnSwitchEpisode == null) return false
                val episode = adjacentKeyboardEpisode(
                    episodeOptions, sourceSwitchState.playable.mediaRef,
                    next = shortcut == PlayerKeyboardShortcut.NEXT_EPISODE,
                ) ?: return false
                requestEpisodeSwitch(episode, advance = shortcut == PlayerKeyboardShortcut.NEXT_EPISODE)
            }
        }
        return true
    }

    DisposableEffect(episodeAudio, engine) {
        episodeAudio?.attach {
            if (playerExitRequested || partyFollower() || engineHolder.get() !== engine ||
                sourceSwitchState.playable !== currentPlayable || originalPlaybackOwner?.isActive != true ||
                !sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) ||
                castManager.state.value.let { it.isConnected && it.owner == castOwner }) null
            else engine.state.value
        }
        onDispose { episodeAudio?.detach() }
    }

    if (currentPlayable.privateSession == null && !isLocalSession && !currentPlayable.isTrailer && !currentPlayable.isLive &&
        currentPlayable.mountIdentity != null &&
        !awaitingQuality && !partyFollower() && playerState.hasPlaybackReceipt() && evidenceActive() &&
        !isJunkDuration(playerState.durationMs, currentPlayable) &&
        admission.canRemember(engine, playerState.audioTracks, trackSelectionPhases.audio)) {
        LaunchedEffect(playbackSessionKey, engine, castOwner, playerState.startupEvidence,
            episodeAudio?.let { playerState.audioTracks }, episodeAudio?.let { playerState.metadata },
            episodeAudio?.let { playerState.seekLoad }, episodeAudio?.let { playerState.seekRevision }) {
            withCurrentSubtitleOwnerState {
                val state = engine.state.value
                if (!evidenceActive() || admission.pending.value || sourceSwitchState.playable !== currentPlayable ||
                    !sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) || partyFollower() ||
                    castManager.state.value.let { it.isConnected && it.owner == castOwner } ||
                    !state.hasPlaybackReceipt() || isJunkDuration(state.durationMs, currentPlayable) ||
                    !admission.canRemember(engine, state.audioTracks, trackSelectionPhases.audio)
                ) return@withCurrentSubtitleOwnerState false
                episodeAudio?.observe(state)
                val shown = mountedSource.presentedEpisodes
                shown.record(currentPlayable, state.startupEvidence)
                currentOnSourcePresented(currentPlayable, castOwner, episodeAudio?.let { it::heardLanguage },
                    shown::contains, episodeAudio?.let { it::repairLanguage })
                true
            }
        }
    }

    val restartScope = rememberCoroutineScope()
    var delayedMount by remember(playbackSessionKey, engine) {
        mutableStateOf<ArchiveReplayPolicy.Mount?>(null)
    }
    var restartPending by remember(playbackSessionKey, engine) { mutableStateOf(false) }
    fun permitsLiveSeek() = controlSheet.value == ControlSheet.MORE && currentPlayable.isLive &&
        !pip.isInPip && !controlsLocked && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
        lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && evidenceActive() &&
        sourceSwitchState.playable === currentPlayable && !castManager.state.value.isConnected
    val liveEngine = engine as? ExoPlayerEngine
    val liveWindow = if (permitsLiveSeek()) liveEngine?.liveWindow(currentPlayable) else null
    val returnLive = liveWindow != null && delayedMount === liveWindow.mount
    val liveShow = liveWindow?.show
    val restartLive: (() -> Unit)? = if (liveEngine == null || liveWindow == null ||
        (!returnLive && liveShow == null) || restartPending) null else ({
        if (!restartPending && permitsLiveSeek()) {
            restartPending = true
            restartScope.launch {
                try {
                    val approved = returnLive || withContext(Dispatchers.IO) { liveWindow.approve() }
                    if (permitsLiveSeek()) {
                        val applied = approved && withCurrentSubtitleOwner {
                            val fresh = liveEngine.liveWindow(currentPlayable)
                            val target = fresh?.target(liveWindow, returnLive)
                            if (target == null || !permitsLiveSeek() || (delayedMount === liveWindow.mount) != returnLive) false
                            else {
                                seekLocalTo(target)
                                delayedMount = if (returnLive) null else liveWindow.mount
                                controlSheet.value = ControlSheet.NONE
                                true
                            }
                        }
                        if (!applied && permitsLiveSeek()) android.widget.Toast.makeText(context,
                            "This source cannot restart the programme now.", android.widget.Toast.LENGTH_SHORT).show()
                    }
                } finally {
                    restartPending = false
                }
            }
        }
    })
    val playingRow = sourceSwitchState.currentSource?.takeIf { currentPlayable.privateSession == null }
    if (playingRow?.isUsenet == true && playingRow.fileIdx != null && currentPlayable.mountIdentity != null &&
        !awaitingQuality && engine is ExoPlayerEngine && evidenceActive() &&
        playerState.startupEvidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME) {
        val witness = remember(playbackSessionKey, currentPlayable.mountIdentity, engine) {
            sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)
        }
        LaunchedEffect(playbackSessionKey, currentPlayable.mountIdentity, engine, playingRow, admission.pending.value) {
            val memory = com.vortx.android.usenet.UsenetReleaseMemory.installed() ?: return@LaunchedEffect
            if (!memory.releaseOutcomes) return@LaunchedEffect
            withCurrentSubtitleOwnerState {
                if (witness?.invoke() != true || !evidenceActive() || admission.pending.value ||
                    sourceSwitchState.currentSource !== playingRow || sourceSwitchState.playable !== currentPlayable ||
                    !currentPlayable.providerIsCurrent() || castManager.state.value.let { it.isConnected && it.owner == castOwner } ||
                    engine.state.value.startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME) {
                    return@withCurrentSubtitleOwnerState false
                }
                memory.recordFirstFrame(currentPlayable.url, playingRow.usenetUrls, playingRow.fileIdx)
                true
            }
        }
    }
    if (trackViewer != null && playingRow != null && currentPlayable.torrentObservation != null &&
        !awaitingQuality && evidenceActive()) {
        val witness = remember(playbackSessionKey, engine) {
            sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)
        }
        RecordPlayedAudio(trackViewer, currentPlayable, playingRow, engine, playerState) { record ->
            withCurrentSubtitleOwnerState {
                witness?.invoke() == true && evidenceActive() && !admission.pending.value &&
                    sourceSwitchState.currentSource === playingRow && sourceSwitchState.playable === currentPlayable &&
                    castManager.state.value.let { !it.isConnected || it.owner != castOwner } && record()
            }
        }
    }

    val serverLease = currentPlayable.playbackLease as? com.vortx.android.mediaserver.MediaServerPlayback
    val jellyfinSession by rememberUpdatedState(newValue = { expected: com.vortx.android.mediaserver.MediaServerPlayback ->
        val phase = partySession?.state?.value?.phase
        if (serverLease !== expected || pip.isInPip || currentPlayable.isTrailer || currentPlayable.isLive || engine !is ExoPlayerEngine ||
            !serverMountMatches(expected, sourceSwitchState.playable.playbackLease, sourceSwitchState.playable.url) ||
            phase == WatchPartyClientSession.UiState.Phase.CONNECTED || phase == WatchPartyClientSession.UiState.Phase.CONNECTING ||
            !lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) ||
            !evidenceActive() || !withCurrentSubtitleOwnerState { true }) null else engine.state.value
    })
    val jellyfinPlayback by rememberUpdatedState(newValue = { expected: com.vortx.android.mediaserver.MediaServerPlayback ->
        jellyfinSession(expected)?.takeIf { (engine as? ExoPlayerEngine)?.serverReadKey(expected) != null }
    })
    val jellyfinProgress = remember(serverLease, engine, playbackSessionKey, sourceSwitchState.revision) {
        serverLease?.takeIf { currentPlayable.privateSession == null }?.let { lease ->
            JellyfinProgressChoice(lease, playback = { jellyfinPlayback(lease) }, captureSource = {
                val witness = sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)
                val duration = jellyfinPlayback(lease)?.durationMs
                val reader = engine as? ExoPlayerEngine
                val load = reader?.captureServerLoad(lease)
                val lifecycle = lifecycleOwner.lifecycle.currentStateFlow
                if (witness == null || duration == null || reader == null || load == null) null else {
                    {
                        val phase = partySession?.state?.value?.phase
                        val cast = castManager.state.value
                        witness() && load() && engineHolder.get() === reader && originalPlaybackOwner?.isActive == true &&
                            lifecycle.value.isAtLeast(Lifecycle.State.RESUMED) && !(cast.isConnected && cast.owner == castOwner) &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTED &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTING &&
                            reader.state.value.let { it.durationMs == duration && it.admitsProgressChoice() }
                    }
                }
            }, seek = { target ->
                if (jellyfinPlayback(lease) != null && lease.active()) {
                    showControls()
                    userSeekLocalTo(target)
                }
            }, context = currentPlayable.playbackContext,
                repository = subtitleApplication?.catalogRepository as? com.vortx.android.engine.NativeCatalogRepository)
        }
    }

    if (jellyfinProgress != null && !pip.isInPip && playerState.admitsProgressChoice()) {
        LaunchedEffect(jellyfinProgress, lifecycleOwner, playerState.durationMs) {
            lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                jellyfinProgress.syncWhilePlaying()
            }
        }
    }

    if (jellyfinProgress != null) DisposableEffect(jellyfinProgress, lifecycleOwner, hostActivity) {
        fun retire() {
            jellyfinProgress.dismiss()
            if (controlSheet.value == ControlSheet.JELLYFIN_PROGRESS) controlSheet.value = ControlSheet.NONE
        }
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) retire() }
        val host = hostActivity as? androidx.activity.ComponentActivity
        val listener = androidx.core.util.Consumer<androidx.core.app.PictureInPictureModeChangedInfo> {
            if (it.isInPictureInPictureMode) retire()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        host?.addOnPictureInPictureModeChangedListener(listener)
        onDispose {
            jellyfinProgress.dismiss()
            host?.removeOnPictureInPictureModeChangedListener(listener)
            lifecycleOwner.lifecycle.removeObserver(observer)
        }
    }

    val jellyfinVideo = remember(serverLease, engine, playbackSessionKey, sourceSwitchState.revision, partySession, lifecycleOwner) {
        serverLease?.let { lease ->
            val media3 = engine as? ExoPlayerEngine ?: return@let null
            val lifecycle = lifecycleOwner.lifecycle.currentStateFlow
            fun foreground() = lifecycle.value.isAtLeast(Lifecycle.State.RESUMED) &&
                castManager.state.value.let { !it.isConnected || it.owner != castOwner }
            JellyfinVideoChoice(lease, playback = {
                if (!foreground()) null else jellyfinPlayback(lease)?.let { media3.jellyfinVideoEvidence(lease, it) }
            }, capture = { proof ->
                sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)?.let capture@{ sourceCurrent ->
                    val load = media3.captureServerLoad(lease) ?: return@capture null
                    val initial = media3.state.value
                    val receiver = routeChangedAtMs
                    val current: () -> Boolean = {
                        val phase = partySession?.state?.value?.phase
                        val state = media3.state.value
                        foreground() && sourceCurrent() && load() && originalPlaybackOwner?.isActive == true &&
                            engineHolder.get() === media3 && routeChangedAtMs == receiver &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTED &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTING &&
                            media3.isSubtitlePreparationCurrent(proof.selection) && state.audioTracks == initial.audioTracks &&
                            state.subtitleTracks == initial.subtitleTracks && state.metadata == initial.metadata &&
                            !state.hasError && !state.hasEnded && state.engineFallbackReason == null &&
                            state.durationMs == proof.output.durationMs
                    }
                    current
                }
            }, install = { route ->
                foreground() && jellyfinPlayback(lease) != null && withCurrentSubtitleOwner {
                    media3.changeVideo(lease, route, original = false)
                }
            }, playing = {
                if (foreground() && jellyfinSession(lease) != null) media3.playingConversion(lease) else null
            }, restore = { route ->
                if (foreground() && jellyfinSession(lease) != null) withCurrentSubtitleOwner {
                    media3.changeVideo(lease, route, original = true)
                }
            })
        }
    }
    if (jellyfinVideo != null) {
        val party = partyUi?.phase
        val blocked = pip.isInPip || !evidenceActive() || party == WatchPartyClientSession.UiState.Phase.CONNECTING ||
            party == WatchPartyClientSession.UiState.Phase.CONNECTED
        DisposableEffect(jellyfinVideo, lifecycleOwner, routeChangedAtMs, blocked) {
            fun dismiss() {
                jellyfinVideo.dismiss()
                if (controlSheet.value == ControlSheet.JELLYFIN_VIDEO) controlSheet.value = ControlSheet.NONE
            }
            if (blocked) dismiss()
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) dismiss() }
            lifecycleOwner.lifecycle.addObserver(observer)
            onDispose {
                lifecycleOwner.lifecycle.removeObserver(observer)
                dismiss()
            }
        }
    }

    val jellyfinText = remember(serverLease, engine, playbackSessionKey, sourceSwitchState.revision, partySession) {
        serverLease?.let { lease ->
            val media3 = engine as? ExoPlayerEngine ?: return@let null
            JellyfinTextChoice(lease, playback = {
                jellyfinPlayback(lease)?.let { media3.jellyfinTextEvidence(lease, it) }
            }, capture = { evidence ->
                sourceSwitchCoordinator.captureSourceWitness(outerPlaybackSessionId)?.let capture@{ sourceCurrent ->
                    val loadCurrent = media3.captureServerLoad(lease) ?: return@capture null
                    val initial = media3.state.value
                    val stillCurrent: () -> Boolean = {
                        val current = media3.state.value
                        val phase = partySession?.state?.value?.phase
                        sourceCurrent() && loadCurrent() && engineHolder.get() === media3 && originalPlaybackOwner?.isActive == true &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTING &&
                            phase != WatchPartyClientSession.UiState.Phase.CONNECTED &&
                            current.audioTracks == initial.audioTracks && current.metadata == initial.metadata &&
                            media3.isSubtitlePreparationCurrent(evidence.selection) && !current.hasError && !current.hasEnded &&
                            current.engineFallbackReason == null && current.durationMs == evidence.output.durationMs
                    }
                    stillCurrent
                }
            }, mount = mountText@{ file, prepared ->
                if (jellyfinPlayback(lease) == null || !prepared.isCurrent()) return@mountText false
                cancelAutomaticPoolSelection()
                cancelAddonSubtitlePreparation()
                val request = media3.beginSubtitleSelection() ?: return@mountText false
                trackSelectionPhases = trackSelectionPhases.holdSubtitle()
                val key = file.subtitleKey
                val admitMount = {
                    jellyfinPlayback(lease) != null && prepared.isCurrent() &&
                        admitCurrentSubtitleEngine { media3.isSubtitleSelectionCurrent(request) }
                }
                subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                var mounted = false
                // This explicit choice is the checked text, never a previously retimed variant.
                subtitleTimingHost.mount(key, SubtitleKind.FILE, eligible = true, record = null,
                    request = request, admit = admitMount) {
                    val result = if (admitMount()) media3.selectAddonSubtitle(prepared, "", request, key) else null
                    mounted = result?.selected == true
                    if (mounted) {
                        subtitleTimingFiles[key] = SubtitleTimingFile(file.asExternalSubtitle(), lease::active, file)
                        prepared.snapshotIfCurrent()?.cues?.let { subtitleTimingKeptLines.set(key to it) }
                    }
                    subtitleTimingHost.mountEnded(request, result)
                }
                mounted
            })
        }
    }
    if (jellyfinText != null) {
        val phase = partyUi?.phase
        RetireJellyfinText(jellyfinText, lifecycleOwner, pip.isInPip || !evidenceActive() ||
            phase == WatchPartyClientSession.UiState.Phase.CONNECTING || phase == WatchPartyClientSession.UiState.Phase.CONNECTED)
    }

    fun soundPanelActive() = controlSheet.value == ControlSheet.AUDIO_SETTINGS && evidenceActive()
    val soundRoute = routeChangedAtMs
    val scheduledSound = nightSession.takeIf { engine is ExoPlayerEngine && soundRules.scheduled }
    @Composable
    fun rememberSavedAudioControls(): Pair<SavedOutputDelay?, SavedSoundPreset?> {
        if (scheduledSound != null) {
            NightSoundEffect(engine, scheduledSound, soundRules, playerState, soundRoute) {
                evidenceActive() && routeChangedAtMs == soundRoute && currentPlayable.privateSession?.alive != false
            }
        }
        if (engine.audioDelayAvailable && !privateSound) {
            ObserveOutputDelay(outputDelay, engine, soundRoute, playerState.hasPlaybackReceipt(), soundPanelActive()) {
                evidenceActive() && playbackIntent.isBound(engine)
            }
        }
        val savedOutputDelay = rememberSavedOutputDelay(outputDelay, engine, soundRoute,
            soundPanelActive() && !privateSound && !currentPlayable.isLive && captionSettings.viewer == delayViewer,
        ) { action ->
            withCurrentSubtitleOwnerState {
                soundPanelActive() && !pip.isInPip && routeChangedAtMs == soundRoute && action()
            }
        }
        val savedSoundPreset = rememberSavedSoundPreset(
            captionSettings.viewer.takeUnless { privateSound }, engine, playbackSessionKey, soundRoute, playerState, soundPanelActive(),
        ) { action ->
            engine.refreshAudioPresets()
            withCurrentSubtitleOwnerState {
                soundPanelActive() && !pip.isInPip && routeChangedAtMs == soundRoute &&
                    engine.state.value.sessionAudioPreset == playerState.sessionAudioPreset &&
                    engine.state.value.audioTracks == playerState.audioTracks && action()
            }
        }
        return remember(savedOutputDelay, savedSoundPreset) { savedOutputDelay to savedSoundPreset }
    }
    val (savedOutputDelay, savedSoundPreset) = rememberSavedAudioControls()
    val serverFile = serverLease
    fun serverInfoKey(file: com.vortx.android.mediaserver.MediaServerPlayback) =
        (engine as? ExoPlayerEngine)?.let { it.serverReadKey(file) ?: it.playingConversion(file) }
    val serverRead = if (serverFile != null && evidenceActive()) {
        when (controlSheet.value) {
            ControlSheet.INFO -> serverInfoKey(serverFile)
            ControlSheet.AUDIO, ControlSheet.QUALITY -> (engine as? ExoPlayerEngine)?.serverReadKey(serverFile)
            else -> null
        }
    } else null
    fun playbackInfoActive() = controlSheet.value == ControlSheet.INFO && !pip.isInPip && !controlsLocked && evidenceActive() &&
        (serverFile == null || (serverRead != null && serverMountMatches(serverFile, sourceSwitchState.playable.playbackLease,
            sourceSwitchState.playable.url) && serverInfoKey(serverFile) == serverRead))

    val adjustment = rememberPlayerAdjustment(engine, playbackSessionKey, controlSheet, routeChangedAtMs,
        playerState, ::evidenceActive) { sheet, shown ->
        showControls()
        if (sheet == ControlSheet.SUBTITLE_SETTINGS) {
            admitCaptionAction { engine.toggleCaptionOverride(shown) }
        } else if (soundPanelActive()) {
            engine.toggleVolumeBoost(shown)
        }
    }

    // Reading output in Info never authorises the audio settings actions. A replacement sheet, load,
    // device or track discards the old sample, including during paused playback.
    val diagnosticsView = androidx.compose.ui.platform.LocalView.current
    val serverVideoChoices = if (serverFile != null && serverRead != null && engine is ExoPlayerEngine &&
        controlSheet.value != ControlSheet.AUDIO && jellyfinPlayback(serverFile) != null) {
        val display = diagnosticsView.display
        engine.serverVideoChoices(serverFile, serverRead, display) {
            controlSheet.value == ControlSheet.QUALITY && display === diagnosticsView.display &&
                jellyfinPlayback(serverFile) != null
        }
    } else emptyList()
    val (soundFacts, infoRows) = if (soundPanelActive() || playbackInfoActive()) {
        val sheet = controlSheet.value
        val selected = playerState.audioTracks.singleOrNull { it.selected }?.id
        val changedAt = routeChangedAtMs
        val source = sourceSwitchState.currentSource
        val claims = remember(sheet, source, serverRead) {
            if (sheet == ControlSheet.INFO && source != null &&
                serverRead !is com.vortx.android.mediaserver.JellyfinVideoRoute) playbackSourceFacts(source) else null
        }
        key(engine, playbackSessionKey, sheet, changedAt, selected, audioOutputMode, audioDelaySeconds, serverRead, claims,
            playerState.seekLoad, playerState.startupEvidence, playerState.metadata, playerState.audioTracks, playerState.subtitleTracks) {
            var observed by remember { mutableStateOf(SoundPanelFacts()) }
            var rows by remember { mutableStateOf<List<Pair<String, String>>>(emptyList()) }
            LaunchedEffect(lifecycleOwner, diagnosticsView) {
                lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                    fun current() = controlSheet.value == sheet && evidenceActive() && routeChangedAtMs == changedAt &&
                        (sheet != ControlSheet.INFO || playbackInfoActive() && playerState.matchesPlaybackInfo(engine.state.value)) &&
                        engine.state.value.audioTracks.singleOrNull { it.selected }?.id == selected
                    try {
                        while (isActive && current()) {
                            observed = sampleSoundPanel(
                                active = ::current,
                                route = { withContext(Dispatchers.IO) { AudioRoute.reportedMediaDevice(context) } },
                                read = { id -> if (selected != null) engine.readAudioOutput(changedAt, id) else null },
                            )
                            if (sheet == ControlSheet.INFO && current()) {
                                val panel = diagnosticsView.display
                                val stats = readVisiblePlaybackInfo(::current) { engine.readPlaybackInfo() }
                                val details = if (stats == null) emptyList() else samplePlaybackInfo(
                                    active = { playbackInfoActive() && diagnosticsView.display === panel },
                                    state = playerState, current = { engine.state.value },
                                    claims = claims, sound = observed,
                                    display = {
                                        panel?.takeIf { it.isValid }?.mode?.let {
                                            displayModeLabel(it.physicalWidth, it.physicalHeight, it.refreshRate)
                                        }
                                    },
                                    stats = { stats },
                                    displayRatio = {
                                        if (android.os.Build.VERSION.SDK_INT >= 34 && panel != null && panel.isValid) {
                                            runCatching { if (panel.isHdrSdrRatioAvailable) panel.hdrSdrRatio else null }.getOrNull()
                                        } else null
                                    },
                                )
                                rows = when {
                                    details.isEmpty() -> emptyList()
                                    serverFile == null -> selectedFilePlaybackInfo(details, currentPlayable) {
                                        current() && playbackInfoActive() && sourceSwitchState.playable === currentPlayable
                                    }
                                    !current() || !playbackInfoActive() || engine !is ExoPlayerEngine -> emptyList()
                                    serverRead is com.vortx.android.mediaserver.JellyfinVideoRoute ->
                                        listOf(context.getString(R.string.jf_video_provider) to
                                            context.getString(R.string.jf_video_info)) + details
                                    else -> {
                                        val compatibility = engine.serverFileInfo(serverFile, playerState, observed, panel)
                                        if (compatibility.isNotEmpty() && current() && playbackInfoActive() &&
                                            diagnosticsView.display === panel)
                                            compatibility + details else emptyList()
                                    }
                                }
                            }
                            delay(1000L)
                        }
                    } finally {
                        observed = SoundPanelFacts()
                        rows = emptyList()
                    }
                }
            }
            observed to rows
        }
    } else SoundPanelFacts() to emptyList()

    fun gamepadContext(): GamepadContext {
        val state = engine.state.value
        fun hasEpisode(next: Boolean) = !isLocalSession && currentOnSwitchEpisode != null &&
            adjacentKeyboardEpisode(episodeOptions, sourceSwitchState.playable.mediaRef, next) != null
        return GamepadContext(currentPlayable.isLive, state.positionMs, state.durationMs, chapters,
            previous = hasEpisode(false), next = hasEpisode(true),
            sources = currentOnSwitchSource != null && sourceOptions.isNotEmpty(),
            backMs = backStepMs, forwardMs = seekStepMs, audio = state.audioTracks.isNotEmpty(),
            skip = visibleSkip != null && !autoSkipCountdown.isSuppressed(visibleSkip))
    }
    fun performControllerAction(action: ControllerAction, multiplier: Int = 1) {
        fun shortcut() {
            val shortcut = action.keyboardEquivalent() ?: return
            performKeyboardShortcut(shortcut, AndroidKeyEvent.KEYCODE_UNKNOWN)
        }
        when (action) {
            ControllerAction.SOURCES -> if (gamepadContext().sources) {
                showControls()
                controlSheet.value = ControlSheet.SOURCES
            }
            ControllerAction.PREVIOUS, ControllerAction.NEXT -> {
                when (val target = gamepadContext().shoulder(action == ControllerAction.NEXT)) {
                    is ControllerShoulderTarget.Chapter -> {
                        showControls()
                        userSeekLocalTo((target.seconds * 1000).roundToLong())
                    }
                    ControllerShoulderTarget.Episode -> shortcut()
                    ControllerShoulderTarget.None -> Unit
                }
            }
            ControllerAction.SEEK_BACK, ControllerAction.SEEK_FORWARD ->
                if (!currentPlayable.isLive && engine.state.value.durationMs > 0L) {
                    showControls()
                    val step = if (action == ControllerAction.SEEK_FORWARD) seekStepMs else -backStepMs
                    userSeekLocalBy(step * multiplier)
                }
            else -> shortcut()
        }
    }
    gamepad.bindPlayback(engine, allowed = {
        (!isTvPlayer || (!showStartupCover && !awaitingQuality && evidenceActive())) &&
            !sidebarFocused && !keyboardOverlayOpen() && !controlsLocked && !effectiveError && !pip.isInPip && !playerExitRequested &&
            !sourceSwitchState.isSwitching && !engine.state.value.hasEnded && !engine.state.value.hasError &&
            originalPlaybackOwner?.isActive == true && engineHolder.get() === engine
    }) { event -> performControllerAction(event.action, event.multiplier) }

    val controlStore = rememberPlayerControlStore(captionSettings.viewer)
    BindPlaybackKeys(
        playbackKeys, hostActivity, engine, playbackSessionKey, sourceSwitchState.revision, controlStore, controllerEnabled,
        enabled = currentPlayable.privateSession == null,
        allowed = {
            !sidebarFocused && !keyboardOverlayOpen() && !controlsLocked && !pip.isInPip && !showStartupCover &&
                !awaitingQuality && evidenceActive() && sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                sourceSwitchState.playable === currentPlayable && !castManager.state.value.isConnected &&
                currentPlayable.providerIsCurrent() && !currentPlayable.serverAccessEnded()
        },
    ) { action ->
        when (action) {
            PlaybackAction.PLAY, PlaybackAction.PAUSE -> {
                showControls()
                userSetPlaying(action == PlaybackAction.PLAY)
            }
            PlaybackAction.REWIND, PlaybackAction.FAST_FORWARD -> {
                showControls()
                userEdgeSeek(action == PlaybackAction.FAST_FORWARD)
            }
            else -> {
                action.controller?.let { performControllerAction(it) }
                action.keyboard?.let { shortcut ->
                    if (action !in listOf(PlaybackAction.BACK, PlaybackAction.FORWARD) ||
                        (!currentPlayable.isLive && engine.state.value.durationMs > 0L)) {
                        performKeyboardShortcut(shortcut, AndroidKeyEvent.KEYCODE_UNKNOWN)
                    }
                }
            }
        }
    }

    val touchGuard = remember(engine) { PlayerTouchGuard() }
    LaunchedEffect(pictureZoom, castOwned, pip.isInPip, scaleMode) {
        pictureZoom.reset()
    }
    // Keep overlays in a separate Compose lambda. Combining them with the full
    // control surface can produce invalid DEX registers on Android 16.
    val playerOverlays: @Composable androidx.compose.foundation.layout.BoxScope.() -> Unit = {
        if (!awaitingQuality && playable.privateSession == null && currentPlayable.privateSession == null) {
            advisories.Banner(currentPlayable, playerState, originalPlaybackOwner,
                allowed = evidenceActive() && !pip.isInPip && !overlayOpen && !controlsLocked && !showStartupCover &&
                    canObserveLocalBuffering(partyUi?.phase, partyPanelOpen),
                tv = isTvPlayer, chrome = controlsVisible, skipOwnsBack = isTvPlayer && !controlsVisible && visibleSkip != null,
                cancelShortcuts = playbackKeys::cancel,
                modifier = Modifier.align(Alignment.TopStart))
        }

        // The Skip Intro / Skip Recap / Skip Credits affordance, drawn OVER the chrome (declared last) at
        // the bottom-right, clear of the transport bar. A tap seeks to the resolved segment end.
        // Only the intro prompt's appearance can move. Engine-agnostic (drives the same local seek
        // fence the scrubber does), so it works identically on libmpv and ExoPlayer.
        // While locked, the skip affordance is withheld too: it is a tappable seek, exactly the class
        // of accidental input the lock exists to prevent. Withheld in PiP for the same reason the
        // chrome is: nothing in the small window is tappable by the app.
        if (visibleSkip != null && episodeEnd?.presentingCredits != true) {
            val skipActionOwner = skipOwner()
            key(playbackSessionKey, engine, skipSeekRevision, visibleSkip.kind) {
                SkipButton(
                    segments = skipSegments,
                    positionMs = playerState.positionMs,
                    introPrompts = introPrompts,
                    emberAccent = emberAccent,
                    decision = autoSkipDecision,
                    countdownState = autoSkipCountdown,
                    cancelFocused = skipPillFocusedCancel,
                    onSkip = { segment -> manualSkip(segment, skipActionOwner) },
                    onCancel = { segment -> cancelAutomaticSkip(segment, skipActionOwner) },
                )
            }
        }

        if (seekNudgeTargetMs == null && !showStartupCover && controlSheet.value == ControlSheet.NONE) {
            SceneCareNotice(sceneCare.notice, Modifier.align(Alignment.TopCenter))
        }

        // The live gesture HUD (seek target / brightness / volume), centered over everything the
        // drag concerns. Rendered only while a drag is in flight; [gestureHud] is cleared on
        // release/cancel and on entering PiP.
        PlayerGestureHudOverlay(hud = gestureHud, emberAccent = emberAccent)

        // A subtitle file dragged from another app onto the player on a phone or tablet goes through the same import as
        // a picked one (design S6). Android TV has no drag and drop; a trailer has no subtitles; a locked player, the
        // Still Watching question and picture in picture take no input.
        SubtitleFileDropLayer(
            enabled = !isTvPlayer && !currentPlayable.isTrailer && !pip.isInPip && !controlsLocked &&
                !stillWatchingPrompt,
            activity = hostActivity, onDropped = importOwnSubtitleFile, emberAccent = emberAccent)

        // The hidden-chrome D-pad seek pill: a small floating time chip at top-centre showing the jump
        // target, without raising the whole transport bar. Withheld in PiP (video-only).
        SeekNudgePill(targetMs = seekNudgeTargetMs?.takeIf { !pip.isInPip }, durationMs = playerState.durationMs,
            emberAccent = emberAccent)

        // STILL WATCHING modal: pauses playback and asks after a long idle stretch or a binge boundary.
        // Drawn near-last so it sits above the chrome; the tap/drag layers stand down while it is up.
        // Withheld in PiP (the tiny window is video-only).
        if (stillWatchingPrompt && !pip.isInPip) {
            StillWatchingOverlay(
                emberAccent = emberAccent,
                onContinue = {
                    stillWatchingPrompt = false
                    idleDeadline[0] = SystemClock.elapsedRealtime() + StillWatchingSettings.IDLE_TIMEOUT_MS
                    playbackIntent.setBlocked(PlaybackBlocker.STILL_WATCHING, false)
                    showControls()
                },
                onStop = {
                    stillWatchingPrompt = false
                    exitPlayer()
                },
            )
        }

        // The lock's single interactive surface: a small glass pill, revealed by any tap/key while
        // locked and auto-hidden again. Drawn LAST so it sits above the tap layer and is the one
        // thing a finger can actually hit.
        if (controlsLocked && unlockHintVisible && !pip.isInPip) {
            UnlockHintPill(emberAccent) {
                controlsLocked = false
                unlockHintVisible = false
                showControls()
            }
        }

        // GOOGLE CAST overlay + device chooser (the CAST lane), drawn LAST so they sit above the chrome.
        // The chooser is a dialog the cast button opens. The overlay takes over the surface while a receiver
        // is connected (the local video is paused underneath), naming the device and hosting the cast
        // transport (play/pause, +/-10s, seek, stop). Withheld in PiP, where the tiny window is video-only.
        if (partyPlayback && !partyPanelOpen && !controlsLocked && !pip.isInPip && !stillWatchingPrompt &&
            !sourceSwitchState.isSwitching && controlSheet.value == ControlSheet.NONE && currentPartyOwner() != null) {
            WatchPartyWaiting(partySession, partyTitleToken) {
                currentPartyOwner()?.let { showControls(); partyPanelOwner = it }
            }
        }
        if (partyPanelOpen && partyPanelOwner == partyEntryOwner && partySession != null && !pip.isInPip) {
            val localVideo = currentPlayable.playbackContext?.let { partyPlaybackLabel(it.title, it.season, it.episode) }
                ?: currentPlayable.mediaRef.let { partyPlaybackLabel(it?.title, it?.season, it?.episode) }
            WatchPartyPanel(partySession, localVideo, room = watchPartyRoom, chooseLocalSource = {
                if (partyTitleToken == partySession.presence.value.mediaId && currentOnSwitchSource != null &&
                    sourceOptions.isNotEmpty()) {
                    watchPartyRoom?.markManual(partyVideoId)
                    controlSheet.value = ControlSheet.SOURCES
                    true
                } else false
            }, exitForTitle = ::exitPlayer) {
                partyPanelOwner = null
                showControls()
                restorePartyFocus = isTvPlayer
            }
        }
        if (currentPlayable.privateSession == null && castManager.isEnabled) {
            if (castChooserOpen) {
                CastRouteChooserSheet(
                    manager = castManager, owner = castOwner, playable = currentPlayable, engine = engine,
                    tracks = playerState.subtitleTracks,
                    mounted = { engineHolder.get() === engine && currentCastOwner == castOwner &&
                        withCurrentSubtitleOwnerState { true } },
                    permitsCaption = {
                        trackViewer?.retainedBy(com.vortx.android.sources.TrackViewer.current(subtitleApplication)) == true
                    },
                    onDismiss = { castChooserOpen = false },
                )
            }
            if (castOwned && !pip.isInPip) {
                CastOverlay(
                    state = castState,
                    playable = currentPlayable,
                    emberAccent = emberAccent,
                    onTrack = { choice ->
                        if (currentCastOwner == castOwner && engineHolder.get() === engine &&
                            !sourceSwitchState.isSwitching && withCurrentSubtitleOwnerState { true }) {
                            castManager.changeReceiverTrack(castOwner, choice)
                        }
                    },
                    onBack = ::exitPlayer,
                    onTogglePlay = { castManager.togglePause() },
                    onSeekBy = { castManager.seekBy(it) },
                    onSeekTo = { castManager.seekTo(it) },
                    onChooseSource = if (currentOnSwitchSource != null && sourceOptions.isNotEmpty()) {
                        {
                            if (currentCastOwner == castOwner && castManager.state.value.owner == castOwner &&
                                castManager.state.value.isConnected && engineHolder.get() === engine &&
                                !playerExitRequested && !sourceSwitchState.isSwitching && withCurrentSubtitleOwnerState { true }) {
                                castManager.stopCasting()
                                showControls()
                                controlSheet.value = ControlSheet.SOURCES
                            }
                        }
                    } else null,
                    onStop = { castManager.stopCasting() },
                )
            }
        }

        // Skip-time editor overlay, drawn above the chrome. Opened from the Player Settings sheet for a
        // submittable title; seeded from the live playhead. Withheld in PiP (the tiny window is video-only).
        val skipMedia = currentPlayable.mediaRef
        val skipImdb = skipMedia?.imdb
        if (showSkipEditor && skipMedia != null && skipImdb != null && !pip.isInPip) {
            val skipPage = controlSheet.page
            key(playbackSessionKey, engine, skipPage) {
                com.vortx.android.player.extras.SkipSubmitEditor(
                    isSeries = skipMedia.isSeries,
                    imdbId = skipImdb,
                    videoId = com.vortx.android.player.extras.skipSubmissionVideoId(currentPlayable),
                    season = com.vortx.android.player.extras.skipSubmissionSeason(currentPlayable),
                    episode = skipMedia.episode,
                    currentPositionMs = latestState.positionMs,
                    durationMs = latestState.durationMs,
                    lookupComplete = skipLookupComplete,
                    mountedDurationMs = { engine.state.value.durationMs },
                    emberAccent = emberAccent,
                    current = {
                        controlSheet.page === skipPage && !playerExitRequested && !pip.isInPip &&
                            sourceSwitchState.playable == currentPlayable && !currentPlayable.isLive && !currentPlayable.isTrailer &&
                            sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                            sourceSwitchState.sessionKey == playbackSessionKey && !sourceSwitchState.isSwitching &&
                            builtEngine === engine && engineHolder.get() === engine &&
                            !awaitingQuality && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch &&
                            !stallError && !engine.state.value.hasError &&
                            withCurrentSubtitleOwnerState { true } && originalPlaybackOwner?.isActive == true
                    },
                    onCancel = { controlSheet.back(skipPage) },
                    onDismiss = { if (controlSheet.page === skipPage) controlSheet.value = ControlSheet.NONE },
                )
            }
        }
    }
    PlayerSurfaceBox(
        modifier = modifier,
        chat = sidebar, toggleFocus = sidebarToggleFocus,
        returnFocus = partyButtonFocus.takeIf { isTvPlayer && partyEntryOwner != null } ?: rootFocus,
        onChatFocus = { sidebarFocused = it },
        videoModifier = Modifier
            .fillMaxSize()
            .pointerInput(touchGuard) { guardPictureContacts(touchGuard) { gestureHud = null } }
            .focusRequester(rootFocus)
            .playerSheetBackKeys(controlSheet.page.takeIf { it.sheet != ControlSheet.NONE })
            .onFocusChanged { if (!it.hasFocus) playbackKeys.cancel() }
            .onPreviewKeyEvent { event ->
                val native = event.nativeKeyEvent
                if ((!keyboardOverlayOpen() && !pip.isInPip && problem?.key(native) == true) || advisories.key(native)) {
                    playbackKeys.cancel()
                    return@onPreviewKeyEvent true
                }
                gamepad.observeFamily(native)
                playbackKeys.key(native)?.let { return@onPreviewKeyEvent it }
                if (gamepad.key(native)) return@onPreviewKeyEvent true
                val key = native.deviceId to native.keyCode
                // Pair a handled down with its up, even if that down opened a sheet or changed focus.
                if (event.type == KeyEventType.KeyUp) return@onPreviewKeyEvent consumedKeyboardKeys.remove(key)
                if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                // The release may have gone to a separate dialog window. A fresh press owns itself.
                if (native.repeatCount == 0) consumedKeyboardKeys.remove(key)
                val consumedDown = key in consumedKeyboardKeys
                val shortcut = playerKeyboardShortcut(
                    keyCode = native.keyCode,
                    fromKeyboard = native.isFromSource(InputDevice.SOURCE_KEYBOARD),
                    unmodified = native.hasNoModifiers(),
                    alphabeticKeyboard = native.device?.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC,
                    isTvPlayer = isTvPlayer,
                ) ?: return@onPreviewKeyEvent consumedDown
                if (native.repeatCount > 0 && (!consumedDown || !shortcut.repeats)) return@onPreviewKeyEvent consumedDown
                if (keyboardOverlayOpen() || controlsLocked || effectiveError || pip.isInPip ||
                    playerExitRequested || sourceSwitchState.isSwitching || engine.state.value.hasEnded ||
                    originalPlaybackOwner?.isActive != true || engineHolder.get() !== engine
                ) return@onPreviewKeyEvent consumedDown
                val handled = performKeyboardShortcut(shortcut, native.keyCode)
                if (handled) consumedKeyboardKeys.add(key)
                handled || consumedDown
            }
            .onKeyEvent { event ->
                if (event.type != KeyEventType.KeyDown) return@onKeyEvent false
                // The active sheet must receive system Back ahead of the hidden-chrome skip pill.
                if (event.key == Key.Back && controlSheet.value != ControlSheet.NONE) return@onKeyEvent false
                // Let Android translate raw confirm/back presses even when the chrome is hidden or locked.
                if (event.nativeKeyEvent.isFromSource(InputDevice.SOURCE_GAMEPAD) &&
                    event.nativeKeyEvent.keyCode in listOf(AndroidKeyEvent.KEYCODE_BUTTON_A, AndroidKeyEvent.KEYCODE_BUTTON_B)
                ) return@onKeyEvent false
                // MEDIA transport keys (TV remote play/pause/ffwd/rew, BT keyboards) drive the
                // engine directly, before every other branch: a deliberate hardware transport press
                // is never the accidental touch the lock guards, and a blind press while the chrome
                // is hidden should ACT, not merely reveal. Consuming here also keeps the window
                // authoritative over the MediaSession for these keys (the session only receives
                // media keys the foreground window did not handle), so D-pad focus handling below
                // and in the chrome is untouched by the session by construction.
                when (event.key) {
                    Key.MediaPlayPause -> {
                        showControls()
                        // While the line picker waits, this key is its Pause control (design S3).
                        if (subtitleTimingHost.requestLinePause()) userSetPlaying(false) else userTogglePlayback()
                        return@onKeyEvent true
                    }
                    Key.MediaPlay -> {
                        showControls()
                        userSetPlaying(true)
                        return@onKeyEvent true
                    }
                    Key.MediaPause -> {
                        showControls()
                        userSetPlaying(false)
                        return@onKeyEvent true
                    }
                    Key.MediaFastForward -> {
                        showControls()
                        userEdgeSeek(true)
                        return@onKeyEvent true
                    }
                    Key.MediaRewind -> {
                        showControls()
                        userEdgeSeek(false)
                        return@onKeyEvent true
                    }
                    else -> if (event.nativeKeyEvent.keyCode == AndroidKeyEvent.KEYCODE_MEDIA_NEXT &&
                        event.nativeKeyEvent.repeatCount == 0 && windowMediaNext?.invoke() == true
                    ) return@onKeyEvent true
                }
                if (controlsLocked) {
                    // Locked: swallow everything except Back/Escape (leaving the player must always
                    // work). OK/Enter UNLOCKS, so a D-pad-only device (TV, or a phone with a remote)
                    // can always get out of the lock without a touchscreen; any other key just
                    // surfaces the unlock affordance so the press is not a dead end.
                    if (event.key == Key.Back || event.key == Key.Escape) return@onKeyEvent false
                    if (event.key == Key.Enter || event.key == Key.NumPadEnter || event.key == Key.DirectionCenter) {
                        controlsLocked = false
                        unlockHintVisible = false
                        showControls()
                        return@onKeyEvent true
                    }
                    revealUnlockHint()
                    return@onKeyEvent true
                }
                val native = event.nativeKeyEvent
                if (native.isFromSource(InputDevice.SOURCE_KEYBOARD) &&
                    native.device?.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC
                ) {
                    // Keep unhandled typing and modifier chords available to the focused UI. Real TV
                    // direction/select and the existing Back/Escape path still use the remote rules below.
                    val navigation = when (event.key) {
                        Key.DirectionLeft, Key.DirectionRight, Key.DirectionUp, Key.DirectionDown,
                        Key.DirectionCenter, Key.Enter, Key.NumPadEnter -> isTvPlayer
                        Key.Back, Key.Escape -> true
                        else -> false
                    }
                    if (!native.hasNoModifiers() || !navigation) return@onKeyEvent false
                }
                if (!controlsVisible) {
                    // TV hidden-chrome SKIP PILL reachability: while a resolved prompt is visible
                    // and its pill has not been waved off, Select seeks past it and Back dismisses the
                    // pill (rather than leaving the player), so the couch reaches the skip without raising the
                    // whole transport bar. The phone host passes isTvPlayer=false, so this is inert there and
                    // Back keeps its "leave the player" meaning.
                    val activeSkip = visibleSkip.takeIf { isTvPlayer }
                    if (activeSkip != null && !autoSkipCountdown.isSuppressed(activeSkip)) {
                        val countdownPromptVisible = visiblePrompt?.remainingSeconds != null
                        val activeSkipOwner = skipOwner()
                        when (event.key) {
                            Key.Back, Key.Escape -> {
                                cancelAutomaticSkip(activeSkip, activeSkipOwner)
                                return@onKeyEvent true
                            }
                            Key.Enter, Key.NumPadEnter, Key.DirectionCenter -> {
                                if (visiblePrompt?.selectsCancel(skipPillFocusedCancel) == true) {
                                    cancelAutomaticSkip(activeSkip, activeSkipOwner)
                                } else {
                                    manualSkip(activeSkip, activeSkipOwner)
                                }
                                return@onKeyEvent true
                            }
                            Key.DirectionLeft, Key.DirectionRight -> if (countdownPromptVisible) {
                                // With a live countdown, Left/Right chooses the primary action or the
                                // reachable X; without a countdown (Off), those keys retain seek meaning.
                                skipPillFocusedCancel = event.key == Key.DirectionRight || !visiblePrompt.manual
                                return@onKeyEvent true
                            }
                            else -> Unit
                        }
                    }
                    // Back must keep meaning "leave the player", never be swallowed into a reveal.
                    if (event.key == Key.Back || event.key == Key.Escape) return@onKeyEvent false
                    // HIDDEN-CHROME D-PAD NUDGE: Left/Right does a small seek and shows a floating time pill
                    // WITHOUT raising the whole transport bar, so a quick correction stays unobtrusive.
                    // Mirrors Apple's `hiddenSeek`.
                    if (event.key == Key.DirectionLeft || event.key == Key.DirectionRight) {
                        val forward = event.key == Key.DirectionRight
                        seekNudgeTargetMs = userEdgeSeek(forward) ?: return@onKeyEvent false
                        seekNudgeTick++
                        return@onKeyEvent true
                    }
                    showControls()
                    true
                } else {
                    // Escape clears the visible TV chrome under the same guard as the mounted TV Back
                    // handler above. On a phone, under a failure, in picture in picture or with an overlay
                    // open it keeps its leave meaning.
                    if (event.key == Key.Escape && isTvPlayer && !pip.isInPip && !effectiveError && !keyboardOverlayOpen()) {
                        controlsVisible = false
                        return@onKeyEvent true
                    }
                    // A key travelling through while the chrome is up (D-pad focus moves between the
                    // buttons bubble up here unconsumed) counts as interaction: re-arm the hide timer.
                    controlsInteractionTick++
                    false
                }
            }
            .focusable(),
    ) {
        val browseAllowed = browseHost != null && !isLocalSession && !currentPlayable.isTrailer &&
            !currentPlayable.isLive && !controlsLocked && !pip.isInPip && !stillWatchingPrompt &&
            !showSkipEditor && !castChooserOpen && subtitleTimingUi.ear == null &&
            canObserveLocalBuffering(partyUi?.phase, partyPanelOpen) && evidenceActive()
        fun ownsBrowser() = browseAllowed && evidenceActive() && controlSheet.value == ControlSheet.BROWSE &&
            lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            !castManager.state.value.let { it.isConnected && it.owner == castOwner } &&
            sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && sourceSwitchState.playable === currentPlayable &&
            canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
            browseHost?.current() == true
        val mini = rememberPlayerMini(
            admitted = browseHost != null && browseAllowed &&
                (controlSheet.value == ControlSheet.BROWSE || controlSheet.value == ControlSheet.MORE) &&
                pip.canDock() && browseHost.current(),
            sheet = controlSheet, engine = engine, paused = playerState.isPaused, route = { routeChangedAtMs },
            current = { pip.canDock() && ownsBrowser() }, toggle = ::userTogglePlayback,
            close = ::exitPlayer, showControls = ::showControls,
        )
        val dock = mini?.takeIf { controlSheet.value == ControlSheet.BROWSE }
        if (dock != null) Box(Modifier.fillMaxSize().background(Color.Black))
        engine.VideoSurface(modifier = miniVideoSurface(dock), emberArgb = emberAccent.toArgb(), scaleMode = scaleMode)
        if (showStartupCover || admission.verifyingDecoder) PlayerStartupCover(startupArtwork)

        // Tap layer: single tap toggles the chrome; double-tap seeks (right half = +10s, left half =
        // -10s, the standard mobile-player gesture) and re-shows the chrome so the seek is visible.
        // Layered OVER the video surface and UNDER the chrome, so the chrome's own controls keep their
        // taps (they hit-test first) and only bare-video taps land here. Keyed on the engine so a
        // mid-session ExoPlayer fallback rebinds the gesture to the live engine. A PiP window
        // receives no app touch input, so both detectors stand down while [pip.isInPip].
        //
        // The SECOND pointerInput is the drag-gesture surface (PlayerGestures.kt): left-half
        // vertical = window brightness, right-half vertical = media volume, horizontal = seek with a
        // live target HUD, committed on release. The two detectors run in parallel on this one Box;
        // the drag consuming its position changes is what makes the tap detector give up on drags,
        // so a brightness swipe never also toggles the chrome. Drags are withheld while locked (the
        // lock's whole point), in PiP, and under the error overlay (seeking a dead source from a
        // half-visible gesture would fight the retry ladder).
        //
        // PlayerTouchSurface (PlayerGestures.kt) adds press and hold to play faster on a phone or tablet and the
        // mouse wheel seek, under the same withholding plus a known duration, not live and no menu open.
        val seekByFromChrome: (Long) -> Unit = { showControls(); userSeekLocalBy(it) }
        PlayerTouchSurface(
            engine = engine,
            userSpeed = speed,
            seekable = playerState.durationMs > 0L && !currentPlayable.isLive && !overlayOpen && !controlsLocked &&
                !pip.isInPip && !effectiveError,
            holdable = !isTvPlayer && !playerState.isPaused,
            pinchEnabled = !isTvPlayer && !controlsLocked && !overlayOpen && !pip.isInPip && !effectiveError &&
                !playerExitRequested && !castOwned && !stillWatchingPrompt && !showStartupCover &&
                !sourceSwitchState.isSwitching,
            touchGuard = touchGuard,
            pictureZoom = pictureZoom,
            partyState = partySession?.state,
            wheelStepMs = seekStepMs,
            backStepMs = backStepMs,
            onWheelSeekBy = seekByFromChrome,
            emberAccent = emberAccent,
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(engine, controlsLocked, pip.isInPip, stillWatchingPrompt, overlayOpen, effectiveError) {
                    // The Still Watching modal owns the surface while it is up: no bare-video tap should
                    // toggle the chrome or seek underneath it.
                    if (pip.isInPip || stillWatchingPrompt || overlayOpen || effectiveError) return@pointerInput
                    if (controlsLocked) {
                        // Locked: taps only reveal the unlock affordance; the double-tap seek is
                        // deliberately absent so no gesture can move playback.
                        detectTapGestures(onTap = { revealUnlockHint() })
                    } else {
                        detectTapGestures(
                            onTap = {
                                if (controlsVisible) controlsVisible = false else showControls()
                            },
                            onDoubleTap = { offset ->
                                val forward = offset.x >= size.width / 2
                                userEdgeSeek(forward)
                                showControls()
                            },
                        )
                    }
                }
                .pointerInput(engine, controlsLocked, pip.isInPip, effectiveError, stillWatchingPrompt, overlayOpen) {
                    if (controlsLocked || pip.isInPip || effectiveError || stillWatchingPrompt || overlayOpen) return@pointerInput
                    detectPlayerDragGestures(
                        currentPositionMs = { latestState.positionMs },
                        currentDurationMs = { latestState.durationMs },
                        currentBrightness = { windowBrightnessFraction(hostActivity) },
                        // RIGHT-HALF SWIPE now drives the APP (engine) volume, not the system STREAM_MUSIC
                        // level, so the in-player slider, the mute button and the swipe all move one value
                        // (Apple `stremiox.playerVolume`). setPlayerVolume persists + un-mutes on a raise.
                        currentVolumeFraction = { (playerVolume / 100.0).toFloat() },
                        onBrightness = { setWindowBrightnessFraction(hostActivity, it) },
                        onVolumeFraction = { setPlayerVolume((it * 100.0)) },
                        onSeekCommit = { target ->
                            showControls()
                            rewindInput.manual { userSeekLocalTo(target) }
                        },
                        onHud = {
                            gestureHud = if (it is PlayerGestureHud.Volume)
                                PlayerGestureHud.Volume((playerVolume / 100.0).toFloat()) else it
                        },
                    )
                },
        )

        val localPlayback = !castOwned && !pip.isInPip
        SideEffect { problem?.localPlayback(localPlayback) }
        val stationSource = sourceSwitchState.currentSource
        val stationMatches = remember(liveChannels?.visit, playbackSessionKey, stationSource, sourceOptions) {
            liveChannels != null && sourceOptions.matchesLiveSource(stationSource, currentPlayable, liveChannels.visit.station.channel)
        }
        fun liveActive() = stationMatches && evidenceActive() && !pip.isInPip && !controlsLocked &&
            !castChooserOpen && !castManager.state.value.isConnected && !stillWatchingPrompt &&
            canObserveLocalBuffering(partySession?.state?.value?.phase, partyPanelOwner != null) &&
            lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && sourceSwitchState.playable === currentPlayable &&
            sourceSwitchState.currentSource === stationSource && currentPlayable.providerIsCurrent() &&
            withCurrentSubtitleOwnerState { true }
        val liveHud = rememberLiveHud(liveChannels?.hud, liveEdits, currentPlayable, engine, playerState,
            trackSelectionPhases.audio, stationMatches && localPlayback && !controlsLocked &&
                canObserveLocalBuffering(partyUi?.phase, partyPanelOpen) && evidenceActive(),
            current = ::liveActive, exit = ::exitPlayer,
            confirmed = { view ->
                if (liveChannels != null && playerState.hasPlaybackReceipt() && liveActive())
                    liveChannels.confirmPlayback(currentPlayable, engine.state.value, view)
            },
            audio = { id ->
                if (trackSelectionPhases.audio == DefaultTrackPhase.DEFAULT_APPLIED) {
                    trackSelectionPhases = trackSelectionPhases.holdAudio().copy(
                        audioChoice = TrackChoice(id, R.string.track_reason_saved_audio))
                    engine.selectAudioTrack(id)
                }
            },
            delay = { seconds -> engine.setAudioDelay(outputDelay.setStation(seconds)) },
            fit = { mode -> pictureZoom.reset(); scaleMode = mode },
        )
        PlayerChrome(
            playable = currentPlayable,
            problem = problem.takeIf { localPlayback && !partyPanelOpen && !showSkipEditor &&
                !stillWatchingPrompt && !castChooserOpen && subtitleTimingUi.ear == null },
            browseHost = browseHost?.takeIf { browseAllowed },
            miniPlayer = mini,
            onBrowseEpisode = { episode ->
                if (ownsBrowser()) {
                    requestEpisodeSwitch(episode)
                    // A successful switch replaces this session. Until then keep failure and Retry reachable.
                    if (sourceSwitchState.pendingEpisodeSwitch?.episode == episode) {
                        controlSheet.value = ControlSheet.EPISODES
                    }
                }
            },
            onBrowseTitle = { item ->
                if (ownsBrowser()) {
                    exitPlayer()
                    browseHost?.open?.invoke(item)
                }
            },
            scrubOwner = remember(playbackSessionKey, engine) { Any() },
            replay = replay,
            sceneMenu = sceneCare.menu,
            beginExternalHandoff = handoff@{
                val source = sourceSwitchState
                val seekRevision = skipSeekRevision
                fun ownsReturn(): Boolean = sourceSwitchState === source && source.playable === currentPlayable &&
                    sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && evidenceActive() &&
                    !partyFollower() && !castManager.state.value.let { it.isConnected && it.owner == castOwner } &&
                    skipSeekRevision == seekRevision && withCurrentSubtitleOwnerState { true }
                if (!ownsReturn()) return@handoff null
                // A temporarily blocked player can look paused while still intending to play.
                if (playbackIntent.snapshot().userWantsPlay) userSetPlaying(false)
                val paused = playbackIntent.snapshot()
                if (!playbackIntent.ownsPause(engine, paused)) return@handoff null
                return@handoff { ownsReturn() && playbackIntent.ownsPause(engine, paused) }
            },
            trackChoices = trackSelectionPhases,
            inheritedAudio = admission.intent ?: admission.preferred,
            queueCount = queueCount,
            onShowQueue = onShowQueue,
            liveRestartLabel = when {
                restartPending -> "Checking programme access…"
                returnLive -> "Return to live"
                liveShow != null -> "Restart programme · " + liveShow.title
                else -> null
            },
            liveHud = liveHud,
            onLiveRestart = restartLive,
            onLiveRecording = rememberLiveRecording(liveChannels, currentPlayable, liveEngine, isTvPlayer,
                ::userSetPlaying, ::seekLocalTo) {
                localPlayback && evidenceActive() && !castManager.state.value.isConnected &&
                    sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && sourceSwitchState.playable === currentPlayable
            },
            // Failure offers the same explicit alternatives. Never treat a failed decoder as
            // playback evidence, or let its action outlive an in-flight source replacement.
            onLiveBackup = rememberLiveBackupAction(liveChannels?.backups, isTvPlayer, canSwitch = {
                liveChannels != null && liveChannels.canChooseBackup() && !playerExitRequested && !castOwned &&
                    !pip.isInPip && !controlsLocked &&
                    !stillWatchingPrompt && !sourceSwitchState.isSwitching && !partyFollower() &&
                    sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                    sourceSwitchState.sessionKey == playbackSessionKey && sourceSwitchState.playable === currentPlayable &&
                    currentPlayable.isGuideChannel(liveChannels.visit.item, liveChannels.visit.owner) &&
                    builtEngine === engine && engineHolder.get() === engine && withCurrentSubtitleOwnerState { true }
            }, exit = ::exitPlayer, mount = playbackSessionKey),
            liveChannels = if (liveChannels == null || liveChannels.steps.isEmpty() || !evidenceActive() || pip.isInPip || controlsLocked)
                emptyList() else liveChannels.steps.filter { currentPlayable.isGuideChannel(it.from, liveChannels.visit.owner) },
            onLiveChannel = { channel ->
                if (sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) && evidenceActive() &&
                    liveChannels != null && sourceSwitchState.playable.isGuideChannel(channel.from, liveChannels.visit.owner) && !pip.isInPip && !controlsLocked &&
                    lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                    withCurrentSubtitleOwnerState { true }) channel.open(::exitPlayer)
            },
            jellyfinProgress = jellyfinProgress,
            jellyfinText = jellyfinText,
            jellyfinVideo = jellyfinVideo,
            controlSheet = controlSheet,
            // The watchdog's stall verdict and the runtime-mismatch verdict both ride the same
            // hasError the engines publish, so the chrome has exactly one error surface (the overlay
            // + "Choose another source" retry path). A mismatch additionally clears hasEnded: the
            // junk file may genuinely have EOF'd, but presenting "ended" for a wrong file would be
            // the exact lie this fix removes.
            state = when {
                // A trailer closes with its own message. Never flash the movie's source recovery panel.
                currentPlayable.isTrailer && effectiveError -> playerState.copy(hasError = false, hasEnded = false)
                runtimeMismatch || knownAudioMismatch || qualityMismatch -> playerState.copy(hasError = true, hasEnded = false)
                stallError -> playerState.copy(hasError = true)
                else -> playerState
            },
            torrentStatus = if (!effectiveError && !castOwned && !sourceSwitchState.isSwitching &&
                !playerExitRequested && playerState.isBuffering && !playerState.hasEnded) {
                com.vortx.android.ui.components.torrentWaitLine(currentPlayable, readWindowHistory, ::readRevision) {
                    val live = engine.state.value
                    originalPlaybackOwner?.isActive == true && engineHolder.get() === engine &&
                        sourceSwitchState.sessionKey == playbackSessionKey && !sourceSwitchState.isSwitching &&
                        !playerExitRequested && !castOwned && live.isBuffering && !live.hasError && !live.hasEnded
                }
            } else null,
            seekStepMs = seekStepMs,
            backStepMs = backStepMs,
            seekStepSeconds = seekStepSeconds,
            playerVolume = playerVolume,
            playerMuted = playerMuted || sceneCare.notice == SceneNotice.MUTED && sceneGuard.muting,
            onSetVolume = { setPlayerVolume(it) },
            onToggleMute = { togglePlayerMute() },
            emberAccent = emberAccent,
            speed = speed,
            scaleMode = scaleMode,
            chapters = chapters,
            creditScenes = skipTimeline.creditScenes.takeIf { currentPlayable.privateSession == null &&
                !currentPlayable.isTrailer && !currentPlayable.isLive && !castOwned && !sourceSwitchState.isSwitching },
            skipBands = skipSegments.map { seg ->
                com.vortx.android.player.extras.SkipBand(seg.start, seg.end, skipBandColor(seg.kind), seg.kind.raw)
            },
            subtitleTiming = subtitleTimingUi,
            onTimingRow = { row ->
                // A timing row is the viewer's own decision: an automatic community pick still downloading must
                // not replace the subtitle it times. The file being mounted for it keeps mounting.
                cancelAutomaticPoolSelection()
                showControls()
                subtitlePoolScope.launch {
                    if (!admitCurrentSubtitleEngine { true }) return@launch
                    subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                    when (row) {
                        SubtitleTimingRow.R_LINE -> subtitleTimingHost.openLine()
                        SubtitleTimingRow.R_TAP -> subtitleTimingHost.openEar(
                            if (isTvPlayer) SubtitleEarTool.Form.REMOTE else SubtitleEarTool.Form.TOUCH,
                        )
                        else -> subtitleTimingHost.pick(row)
                    }
                }
            },
            subtitleTimingTools = SubtitleTimingToolActions(
                onChooseRatio = { ratio ->
                    subtitlePoolScope.launch {
                        if (admitCurrentSubtitleEngine { true }) subtitleTimingHost.chooseRatio(ratio)
                    }
                },
                onLinePause = { if (subtitleTimingHost.requestLinePause()) userSetPlaying(false) },
                onLinePick = { index ->
                    subtitlePoolScope.launch {
                        if (!admitCurrentSubtitleEngine { true }) return@launch
                        // Playback resumes only after a pause the tool's own control made.
                        if (subtitleTimingHost.pickLine(index)) userSetPlaying(true)
                    }
                },
                onLineClose = subtitleTimingHost::closeLine,
                onEarPlay = {
                    if (engine.state.value.isPaused && subtitleTimingHost.ui.value.ear != null &&
                        admitCaptionAction { true }) userSetPlaying(true)
                },
                onEarPress = { control ->
                    // The playhead at the press itself, read before anything else runs.
                    val atMs = engine.currentPositionMs
                    val state = engine.state.value
                    if (!state.isPaused && !state.isBuffering && !state.seekPending && !state.hasEnded && !state.hasError)
                        subtitlePoolScope.launch {
                            if (admitCaptionAction { true }) subtitleTimingHost.earPress(control, atMs)
                        }
                },
                onEarAnswer = { first -> subtitlePoolScope.launch {
                    if (admitCaptionAction { true }) subtitleTimingHost.earAnswer(first)
                } },
                onEarClose = subtitleTimingHost::closeEar,
            ),
            subtitleStyle = subtitleStyle,
            captionSettings = captionSettings,
            captionVoiceSource = if (dock == null && (currentPlayable.mediaRef != null ||
                currentPlayable.playbackContext?.type in setOf("movie", "series")))
                CaptionVoiceSource(engine, subtitleTimingHost) {
                    !playerMuted && !liveSceneGuard.muting && playbackIntent.isBound(engine) &&
                        playbackIntent.snapshot().shouldPlay
                } else null,
            captionReading = if (currentPlayable.privateSession == null && localPlayback && evidenceActive() &&
                !showStartupCover && !stillWatchingPrompt && !partyPanelOpen && !showSkipEditor && !castChooserOpen)
                rememberCaptionReading(engine, playbackSessionKey, playerState.seekLoad, captionSettings.viewer, trackViewer,
                    authority = playerAuthority, masking = sceneCare.masking) { action ->
                    evidenceActive() && !pip.isInPip && withCurrentSubtitleOwnerState(action)
                } else null,
            adjustment = adjustment,
            pooledSubtitles = pooledSubtitles,
            poolLoadingId = poolLoadingId,
            onSelectPooledSubtitle = ::selectPooledSubtitle,
            onChangeSubtitleStyle = { next ->
                showControls()
                if (currentPlayable.privateSession == null && captionSettings.apply(next) { SubtitleStyle.save(context, next) }) {
                    admitCaptionAction { engine.applySubtitleStyle(); true }
                }
            },
            audioDelayAvailable = engine.audioDelayAvailable,
            soundFacts = soundFacts,
            audioDelaySeconds = audioDelaySeconds,
            audioOutputModeAvailable = engine.audioOutputModeAvailable,
            audioOutputMode = audioOutputMode,
            sessionAudioPreset = playerState.sessionAudioPreset,
            savedSoundPreset = savedSoundPreset,
            savedOutputDelay = savedOutputDelay,
            soundRules = soundRules,
            nightSession = scheduledSound,
            onResumeNightSchedule = {
                showControls()
                if (soundPanelActive() && !pip.isInPip && routeChangedAtMs == soundRoute &&
                    engine.state.value.audioTracks == playerState.audioTracks) scheduledSound?.followSchedule()
            },
            onSelectSessionAudioPreset = { preset ->
                showControls()
                if (soundPanelActive() && !pip.isInPip && routeChangedAtMs == soundRoute &&
                    engine.state.value.audioTracks == playerState.audioTracks &&
                    engine.state.value.sessionAudioPreset == playerState.sessionAudioPreset &&
                    playerState.sessionAudioPreset.canSelect(preset)) {
                    if (engine.setSessionAudioPreset(preset) && scheduledSound != null) nightSession.choose(preset)
                }
            },
            onAdjustAudioDelay = adjust@{ delta ->
                if (!soundPanelActive() || !engine.audioDelayAvailable) return@adjust
                showControls()
                val seconds = outputDelay.adjust(delta)
                engine.setAudioDelay(seconds)
                liveEdits?.delay(seconds)
            },
            onSelectAudioOutputMode = { mode ->
                showControls()
                if (soundPanelActive() && engine.audioOutputModeAvailable && engine.trySetAudioOutputMode(mode)) {
                    playbackIntent.reapplyIfBound(engine, pauseOnly = true)
                    audioOutputMode = mode
                    if (!privateSound) AudioOutputMode.setCurrent(context, mode)
                }
            },
            // Also withheld in PiP: the tiny window gets video only (the system draws the PiP
            // controls; ours would be unreachable dead pixels under them).
            controlsVisible = controlsVisible && !controlsLocked && !pip.isInPip,
            onCaptionTransportHeight = remember(engine) { (engine as? DownloadCaptionRenderer)?.let { it::setCaptionTransportHeight } },
            // Continuous interactions the chrome owns internally (scrubber drags, sheet opens) re-arm
            // the auto-hide timer through this seam; the discrete actions below re-arm via [showControls].
            onInteraction = { showControls() },
            onBack = ::exitPlayer,
            onTogglePause = {
                showControls()
                userTogglePlayback()
            },
            onSeek = { position ->
                // A release can precede disposal of the old gesture after a switch.
                withCurrentSubtitleOwner {
                    if (!playerExitRequested && !sourceSwitchState.isSwitching &&
                        sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId) &&
                        sourceSwitchState.sessionKey == playbackSessionKey &&
                        builtEngine === engine && engineHolder.get() === engine
                    ) {
                        showControls()
                        userSeekLocalTo(position)
                        true
                    } else false
                }
            },
            onSeekBy = seekByFromChrome,
            onSelectAudio = ::selectPlaybackAudio,
            onSelectSubtitle = ::selectPrimarySubtitle,
            onSetSpeed = ::setPlayerSpeed,
            onSelectScaleMode = ::setPlayerScaleMode,
            onErrorRetry = {
                cancelAddonSubtitlePreparation()
                currentOnError()
            },
            errorDetail = when {
                playerState.hasError && currentPlayable.serverPlaybackIssue() != null -> currentPlayable.serverPlaybackIssue()?.message
                qualityMismatch -> BingeQualityAdmission.BELOW_FLOOR_MESSAGE
                knownAudioMismatch -> "Could not confirm the requested audio. Choose another source."
                stallError && currentPlayable.isTorrent -> "Torrent playback stalled. Try another source."
                else -> null
            },
            sourceOptions = if (currentOnSwitchSource != null) sourceOptions else PlayerSourceMenu.Empty,
            qualityOptions = if (currentOnSwitchSource != null) qualityOptions else null,
            episodeOptions = if (currentOnSwitchEpisode != null) episodeOptions else emptyList(),
            currentSource = sourceSwitchState.currentSource,
            sourceSwitching = sourceSwitchState.isSwitching,
            episodeSwitchPending = sourceSwitchState.pendingEpisodeSwitch != null,
            episodeRecoveryPending = episodeRecoveryPending,
            sourceSwitchError = sourceSwitchState.errorMessage,
            failedEpisode = sourceSwitchState.failedEpisode,
            onFailedEpisodeSources = currentOnEpisodeSources,
            onRecoveryNext = if (effectiveError) recoveryNext()?.let { next ->
                { chooseSource: Boolean ->
                    if (next.sameEndDestination(recoveryNext())) {
                        if (chooseSource) currentOnEpisodeSources(next.id) else playManualNext(next)
                    }
                }
            } else null,
            onRetryEpisode = {
                sourceSwitchState.failedEpisode?.let { failed ->
                    if (currentOnSwitchEpisode != null && !sourceSwitchState.isSwitching && !playerExitRequested) {
                        sourceSwitchCoordinator.beginEpisodeRequest(sourceSwitchState, failed)?.let { authority ->
                            cancelAddonSubtitlePreparation()
                            sourceTerminalFence.reopenManualRetry(sourceSwitchState.revision)
                            sourceSwitchState = beginPressedEpisodeRetry(sourceSwitchState, failed, authority)
                        }
                    }
                }
            },
            onSwitchSource = { source ->
                val resolver = currentOnSwitchSource
                if (
                    resolver != null &&
                    !playerSourceIsCurrent(source, sourceSwitchState.currentSource)
                ) {
                    cancelAddonSubtitlePreparation()
                    watchPartyRoom?.markManual(partyVideoId)
                    val replacement = requestPlayerSourceSwitch(sourceSwitchState, source, sourceSwitchCoordinator)
                    if (replacement !== sourceSwitchState) {
                        sourceTerminalFence.reopenManualRetry(sourceSwitchState.revision)
                        sourceSwitchState = replacement
                    }
                }
            },
            onSwitchEpisode = { requestEpisodeSwitch(it) },
            // The explicit PiP entry (user action); null on devices/hosts that cannot PiP, which
            // hides the control entirely.
            onEnterPip = if (pip.supported) {
                { pip.enter() }
            } else {
                null
            },
            // Leave the More sheet and its TV focus trap before opening the device chooser.
            castButton = {
                if (currentPlayable.privateSession == null && castManager.isEnabled) {
                    CastButton(state = castState, emberAccent = emberAccent,
                        onClick = {
                            controlSheet.value = ControlSheet.NONE
                            showControls()
                            castChooserOpen = true
                        })
                }
            },
            partyButton = if (partyEntryOwner == null || partySession == null) null else { modifier ->
                val entry = if (isTvPlayer && sidebar != null) {
                    modifier.focusProperties { right = sidebarToggleFocus }
                } else modifier
                WatchPartyButton(partySession, entry.focusRequester(partyButtonFocus), compact = sidebar?.expanded == true) {
                    if (currentPartyOwner() == partyEntryOwner) {
                        showControls()
                        partyPanelOwner = partyEntryOwner
                    }
                }
            },
            onLock = {
                controlsLocked = true
                controlsVisible = false
                // Show the unlock pill once on engage so the viewer learns where unlock lives.
                revealUnlockHint()
            },
            addonSubtitles = StreamSubtitleChoices.menu(sourceSwitchState, streamSubtitles, addonSubtitles),
            onSelectAddonSubtitle = { sub ->
                admitCaptionAction {
                    if (sub !in StreamSubtitleChoices.menu(sourceSwitchState, streamSubtitles, addonSubtitles)) return@admitCaptionAction false
                    cancelAutomaticPoolSelection()
                    cancelAddonSubtitlePreparation()
                    showControls()
                    trackSelectionPhases = trackSelectionPhases.holdSubtitle()
                    val request = engine.beginSubtitleSelection() ?: return@admitCaptionAction false
                    if (sub.streamAttachment != null) {
                        val selected = sourceSwitchState
                        subtitleCandidateScope.launch {
                            val repository = subtitleApplication?.catalogRepository as? com.vortx.android.engine.NativeCatalogRepository
                                ?: return@launch
                            val snapshot = repository.addonManagementSnapshot().getOrNull() ?: return@launch
                            val retainsOwner = repository.streamSubtitleLifetime(snapshot) ?: return@launch
                            val permit = StreamSubtitleChoices.permit(sub, selected, snapshot, { sourceSwitchState }, retainsOwner) {
                                originalPlaybackOwner?.isActive == true && !playerExitRequested &&
                                    com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids == false &&
                                    !castManager.state.value.isConnected
                            } ?: return@launch
                            if (permit() && admitCurrentSubtitleEngine { engine.isSubtitleSelectionCurrent(request) }) {
                                mountAddonSubtitle(sub, request, permit)
                            }
                        }
                        return@admitCaptionAction true
                    }
                    val installation = AutomaticCaptionChoice.forcedInstallation(sub, subtitleSeriesKey)
                    val admitted = withCurrentSubtitleOwnerState {
                        rememberSeriesSubtitle(sub.lang, com.vortx.android.sources.SeriesSubtitleChoice.Kind.ADDON,
                            AutomaticCaptionChoice.isForced(sub), installation)
                        true
                    }
                    if (!admitted) return@admitCaptionAction false
                    mountAddonSubtitle(sub, request)
                    true
                }
            },
            // The viewer's own files (design S6); the add row only when a document picker can answer.
            ownSubtitleFiles = ownSubtitleFiles,
            offlineSave = rememberPlayerOfflineSave(switchHost, sourceSwitchCoordinator, engine, playerState,
                episodeOptions, trackViewer, playerAuthority, controlSheet,
                localPlayback && !awaitingQuality && !castState.isConnected && evidenceActive() &&
                    canObserveLocalBuffering(partyUi?.phase, partyPanelOpen)) {
                evidenceActive() && !pip.isInPip && !castManager.state.value.isConnected && withCurrentSubtitleOwnerState { true }
            },
            downloadCaptions = if (!downloadedFileMounted || pip.isInPip || !evidenceActive()) null else
                rememberDownloadCaptions(currentPlayable, engine, playerState.startupEvidence, trackViewer, subtitleTimingHost,
                    ownSubtitleFiles.singleOrNull { subtitleTimingUi.isActive(it.subtitleKey) && engine.hasUnlistedPrimarySubtitle },
                    partySession,
                    admit = { evidenceActive() && !pip.isInPip && admitCaptionAction { true } }) {
                    cancelAutomaticPoolSelection()
                    cancelAddonSubtitlePreparation()
                    trackSelectionPhases = trackSelectionPhases.holdSubtitle()
                    subtitleTimingHost.updateCapabilities(subtitleTimingCapabilities())
                },
            onSelectOwnSubtitleFile = { file -> selectOwnSubtitleFile(file) },
            onAddSubtitleFile = openOwnSubtitle,
            seasonCaptions = rememberSeasonCaptions(
                playbackSessionKey, currentPlayable, episodeOptions, engine, trackViewer, isTvPlayer, emberAccent,
                authority = playerAuthority,
                admit = { !pip.isInPip && evidenceActive() &&
                    (currentPlayable.downloadedPlaybackAdmission == null || downloadedFileMounted) && admitCaptionAction { true } },
                host = subtitleTimingHost,
                mount = { file, permitsUse -> selectOwnSubtitleFile(file, permitsUse) },
                retire = { key ->
                    admitCaptionAction {
                        retireSeasonCaption(key, engine, subtitleTimingHost, subtitleTimingFiles, subtitleTimingKeptLines)
                        true
                    }
                },
            ),
            // Secondary (dual) subtitles: mpv-only; the ids are re-read from the live engine on each
            // recomposition so the checkmarks reflect the current secondary-sid / sid after a pick.
            secondarySubtitleAvailable = engine.secondarySubtitleAvailable,
            primarySubtitleId = engine.primarySubtitleId,
            secondarySubtitleId = engine.secondarySubtitleId,
            onSelectSecondarySubtitle = secondary@{ id ->
                if (!engine.secondarySubtitleAvailable || id != null && (id == engine.primarySubtitleId ||
                        isSeasonCaptionKey(engine.mountedSubtitleKey(id)) ||
                        engine.state.value.subtitleTracks != playerState.subtitleTracks)) return@secondary
                cancelAutomaticPoolSelection()
                cancelAddonSubtitlePreparation()
                showControls()
                trackSelectionPhases = trackSelectionPhases.holdSubtitle()
                engine.setSecondarySubtitleTrack(id)
            },
            // Sleep timer. End-of-episode is offered only for a series episode (it stops the auto-advance).
            sleepSelectionMinutes = sleepMinutes,
            sleepAtEpisodeEnd = sleepAtEpisodeEnd,
            sleepEndOfEpisodeAvailable = currentPlayable.mediaRef?.isSeries == true,
            onSetSleepTimer = { minutes, atEnd ->
                showControls()
                sleepMinutes = minutes
                sleepAtEpisodeEnd = atEnd
            },
            // In-player engine switch. Hidden for torrents / trailers where the switch is not valid; the
            // live engine name shows which player is active, and picking a preference rebuilds at position.
            engineSwitchAvailable = PlayerLaunchPolicy.choices(MpvEngineFactory.isBundled).size > 1 &&
                !currentPlayable.isTorrent && !currentPlayable.isTrailer,
            enginePreference = enginePreference,
            liveEngineLabel = if (engine is ExoPlayerEngine) "Media3" else "VortX Player",
            onSelectEnginePreference = { pref ->
                showControls()
                explainServerPlayer(pref)
                val effective = PlayerLaunchPolicy.effectivePreference(
                    requested = pref,
                    playable = currentPlayable,
                    mpvAvailable = MpvEngineFactory.isBundled,
                )
                if (effective != enginePreference) {
                    cancelAddonSubtitlePreparation()
                    engineSwitchResumeMs[0] = mountedSource.retryPosition(latestState.positionMs)
                    enginePreference = effective
                }
            },
            // Recheck ownership before handing the current sample to either host.
            playbackInfo = {
                selectedFilePlaybackInfo(infoRows, currentPlayable) {
                    playbackInfoActive() && sourceSwitchState.playable === currentPlayable &&
                        playerState.matchesPlaybackInfo(engine.state.value) &&
                        lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                }
            },
            playbackMeters = {
                val revision = readRevision()
                val display = diagnosticsView.display
                val mode = display?.takeIf { it.isValid }?.mode?.modeId
                key(engine, playbackSessionKey, serverRead, playerState.seekLoad, revision, soundRoute,
                    display, mode, speed, hardwareDecoding, audioOutputMode, playerState.metadata,
                    playerState.audioTracks, playerState.subtitleTracks) {
                    PlaybackMeterPanel(engine as? PlaybackMeterSource, isTvPlayer) {
                        revision != null && revision == readRevision() && soundRoute == routeChangedAtMs &&
                            playbackInfoActive() && sourceSwitchState.playable === currentPlayable &&
                            currentPlayable.providerIsCurrent() && playerState.matchesPlaybackInfo(engine.state.value) &&
                            display === diagnosticsView.display && mode == display?.takeIf { it.isValid }?.mode?.modeId
                    }
                }
            },
            serverVideoChoices = serverVideoChoices,
            serverStereoTrack = {
                if (serverFile?.editionHandle == null || serverRead == null || controlSheet.value != ControlSheet.AUDIO ||
                    engine !is ExoPlayerEngine || engine.serverReadKey(serverFile) != serverRead) null
                else jellyfinPlayback(serverFile)?.takeIf {
                    it.audioTracks == playerState.audioTracks && it.metadata == playerState.metadata
                }?.serverStereoAlternative()
            },
            // Hardware/software decode (mpv-only). Host-tracked so the checkmark is reactive.
            hardwareDecodingAvailable = engine.hardwareDecodingAvailable,
            hardwareDecoding = hardwareDecoding,
            onSetHardwareDecoding = { hw ->
                showControls()
                hardwareDecoding = hw
                engine.setHardwareDecoding(hw)
            },
            // HDR tone-map (mpv-only). The chrome persists the mode; the host re-applies it to the live engine.
            hdrToneMapAvailable = engine.hdrToneMapAvailable,
            onApplyHdrToneMap = { engine.applyHdrToneMap() },
            titleSkipMenu = titleSkipMenu(),
            serverSkipAction = serverReader?.let {
                val choice = markerChoice
                val label = when {
                    choice.checking -> R.string.server_markers_cancel
                    choice.markers == null -> R.string.server_markers_check
                    choice.markers.isEmpty() -> R.string.server_markers_retry
                    else -> R.string.server_markers_hide
                }
                ServerSkipAction(label) {
                    if (markerChoice === choice && serverReaderCurrent()) markerChoice = choice.picked()
                }
            },
            // Skip-time editor: offered only for a submittable title (an IMDb id, not live), on either engine.
            onSubmitSkipTime = if (
                !currentPlayable.isTrailer && com.vortx.android.player.extras.SkipEditPolicy.canEdit(
                    isLiveContent = currentPlayable.isLive,
                    contentId = currentPlayable.mediaRef?.imdb ?: "",
                )
            ) {
                {
                    val page = controlSheet.page
                    if (page.sheet == ControlSheet.PLAYER_SETTINGS && withCurrentSubtitleOwnerState { true } &&
                        !sourceSwitchState.isSwitching) controlSheet.openChild(page, ControlSheet.SKIP_EDITOR)
                }
            } else {
                null
            },
            // Decode only a frame captured in this load, off the UI thread.
            playbackPicture = trickplayCapture,
            // TV-only chrome opt-ins (both default off on the phone host, leaving its chrome unchanged).
            shareLink = shareLink,
            isTvPlayer = isTvPlayer,
            controlStore = controlStore,
            shortcutContext = if (controlSheet.value == ControlSheet.KEYBOARD_SHORTCUTS) gamepadContext() else null,
            keyboardEpisodeShortcutsAvailable = !isLocalSession && currentOnSwitchEpisode != null,
            gamepadHints = when {
                !controllerEnabled -> null
                controlSheet.value == ControlSheet.GAMEPAD_SHORTCUTS -> gamepadContext().hints(
                    gamepad.family, if (currentPlayable.privateSession == null) controlStore.keys.value else PlaybackKeys.Default,
                ) { id, args ->
                    context.getString(id, *args)
                }
                else -> emptyList()
            },
            modifier = Modifier.fillMaxSize(),
        )
        playerOverlays()
    }
}

@Composable
private fun ConnectingPlayer(
    modifier: Modifier, gamepad: PlayerGamepadInput, controllerEnabled: Boolean,
    startupWindow: StartupCoverWindow, subtitleProfileRevision: Long, playerExitRequested: Boolean,
    hostActivity: Activity?, currentPlayable: Playable, emberAccent: Color, recorder: PlaybackProblemUi?,
) {
    val problem = recorder?.takeIf { it.mode.showsShortcut(controlsVisible = true) }
    val connectingFocus = remember { FocusRequester() }
    val problemFocus = remember { FocusRequester() }
    LaunchedEffect(gamepad, problem) {
        val focus = if (problem?.tv == true) problemFocus else connectingFocus
        if (controllerEnabled || problem != null) {
            try { focus.requestFocus() } catch (_: IllegalStateException) { /* Engine already published. */ }
        }
    }
    val showStartup = rememberStartupCoverWindow(startupWindow, subtitleProfileRevision,
        PlaybackStartupEvidence.AWAITING, allowed = !playerExitRequested && hostActivity?.isInPictureInPictureMode != true)
    val startupArtwork = playerStartupPlaceholder(currentPlayable)
    Box(
        modifier = modifier
            .fillMaxSize()
            .onPreviewKeyEvent { problem?.key(it.nativeKeyEvent) == true || gamepad.key(it.nativeKeyEvent) }
            .then(if (controllerEnabled || problem != null) Modifier.focusRequester(connectingFocus).focusable() else Modifier)
            .background(Color.Black),
        contentAlignment = Alignment.Center,
    ) {
        if (showStartup) PlayerStartupCover(startupArtwork)
        PlaybackProblemControls(problem, Modifier.align(Alignment.TopEnd).padding(16.dp), problemFocus)
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            CircularProgressIndicator(color = emberAccent, modifier = Modifier.size(44.dp))
            Text(
                text = "Connecting...",
                color = Color.White.copy(alpha = 0.85f),
                fontWeight = FontWeight.Medium,
                fontSize = 13.sp,
            )
        }
    }
}

private fun phoneTVSnapshot(
    load: String, engine: PlayerEngine, current: PlayerState,
    select: (WatchPartyPhone.Choice, () -> Boolean) -> Boolean,
): WatchPartyPhone.TV {
    val state = when {
        current.isBuffering -> WatchPartyPhone.TV.State.BUFFERING
        current.isPaused -> WatchPartyPhone.TV.State.PAUSED
        else -> WatchPartyPhone.TV.State.PLAYING
    }
    fun track(item: PlayerTrack, selected: Boolean) = WatchPartyPhone.Track(
        item.id, item.lang, item.title, selected, item.forced, item.disposition.commentary,
        item.disposition.described, item.disposition.sdh || item.disposition.hearingImpaired)
    val audio = current.audioTracks.map { track(it, it.selected) }
    val secondary = if (engine.secondarySubtitleAvailable) engine.secondarySubtitleId else -1
    val primary = if (engine.secondarySubtitleAvailable) engine.primarySubtitleId else null
    val external = engine.hasUnlistedPrimarySubtitle
    val subtitles = current.subtitleTracks.filter { it.id != secondary }.map {
        track(it, !external && (if (primary != null) it.id == primary else it.selected))
    }
    return WatchPartyPhone.TV(load, state, current.positionMs, current.durationMs, audio,
        subtitles, !external && subtitles.none { it.selected }, select)
}

/** Key the publisher to its actual mount. A retired callback cannot target the next episode. */
@Composable
private fun BindWatchPartyPlayer(
    session: WatchPartyClientSession?, player: WatchPartyPlayer,
    publisher: java.util.concurrent.atomic.AtomicReference<((String, Long) -> Unit)?>,
    enabled: Boolean, switching: Boolean,
) {
    if (session == null || !enabled || switching) return
    DisposableEffect(session, player, publisher) {
        session.attach(player)
        val publish: (String, Long) -> Unit = { action, position -> session.publish(action, position, player) }
        publisher.set(publish)
        onDispose {
            publisher.compareAndSet(publish, null)
            session.detach(player)
        }
    }
    LaunchedEffect(session, player) {
        while (true) {
            delay(5_000)
            if (!session.state.value.leader) continue
            val state = player.snapshot() ?: continue
            session.publish(state.action, state.positionMs, player)
        }
    }
}

// Neither adjustment is a saved preference. A retired engine or menu must never edit its successor.
@Composable
private fun rememberPlayerAdjustment(
    engine: PlayerEngine,
    session: PlayerPlaybackSessionKey,
    controlSheet: MutableState<ControlSheet>,
    routeChangedAtMs: Long,
    playerState: PlayerState,
    active: () -> Boolean,
    toggle: (ControlSheet, PlaybackOverride) -> Unit,
): PlayerAdjustment? {
    val allowed = active()
    DisposableEffect(engine, session, allowed) {
        onDispose { engine.invalidateVolumeBoost() }
    }
    val sheet = controlSheet.value
    if (!allowed || (sheet != ControlSheet.AUDIO_SETTINGS && sheet != ControlSheet.SUBTITLE_SETTINGS)) return null
    val lifecycleOwner = LocalLifecycleOwner.current
    val latestActive by rememberUpdatedState(active)
    return key(engine, session, sheet, routeChangedAtMs, playerState.subtitleTracks, playerState.audioTracks) {
        var choice by remember { mutableStateOf<PlaybackOverride?>(null) }
        fun current() = controlSheet.value == sheet && latestActive() &&
            lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        fun read() = if (!current()) null else if (sheet == ControlSheet.SUBTITLE_SETTINGS)
            engine.captionOverride() else {
                engine.refreshAudioPresets()
                engine.volumeBoost()
            }
        LaunchedEffect(lifecycleOwner) {
            lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                try {
                    while (isActive && current()) {
                        choice = read()
                        delay(500L)
                    }
                } finally { choice = null }
            }
        }
        choice?.let { shown ->
            PlayerAdjustment(sheet, shown.enabled) {
                if (current() && choice == shown) {
                    toggle(sheet, shown)
                    choice = read()
                }
            }
        }
    }
}

// Keep the video, chrome and overlays out of PlayerScreen's generated JVM method. Box itself is inline.
@Composable
private fun PlayerSurfaceBox(
    modifier: Modifier,
    videoModifier: Modifier,
    chat: WatchPartySidebar?,
    toggleFocus: FocusRequester,
    returnFocus: FocusRequester,
    onChatFocus: (Boolean) -> Unit,
    content: @Composable androidx.compose.foundation.layout.BoxScope.() -> Unit,
) {
    PartyPlayerFrame(modifier, videoModifier, chat, toggleFocus, returnFocus, onChatFocus, content)
}

private data class AutoSkipActionOwner(
    val mediaId: String,
    val sessionKey: PlayerPlaybackSessionKey,
    val engine: PlayerEngine,
    val epoch: Long,
    val seekRevision: Long,
    val sample: PlayerState,
) {
    fun stillMounted(current: PlayerState): Boolean =
        !sample.seekPending && !current.seekPending && current.seekLoad == sample.seekLoad &&
            current.seekRevision == sample.seekRevision && current.durationMs == sample.durationMs
}

@Composable
private fun rememberSkipTimeline(
    session: PlayerPlaybackSessionKey, title: List<SegmentCandidate>, server: List<SegmentCandidate>?,
    durationMs: Long, chapters: List<PlayerChapter>, ignoreChapters: Boolean,
    choices: TitleSkipChoices, waiting: Boolean,
): TitleSkipPlan = remember(session, title, server, durationMs, chapters, ignoreChapters, choices, waiting) {
    val markers = if (ignoreChapters) emptyList() else chapters.map { MpvChapter(it.title, it.startMs / 1000.0) }
    choices.plan(title + server.orEmpty(), durationMs / 1000.0, markers, waiting)
}

@Composable
private fun rememberIntroPrompts(
    store: TrackPreferencesStore, viewer: CaptionViewer?, timeline: SkipTimeline,
    waitingForMarkers: Boolean,
): androidx.compose.runtime.State<IntroPromptTiming> {
    var seconds by remember(store, viewer) { mutableStateOf(store.introPromptSeconds) }
    DisposableEffect(store, viewer) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
            seconds = store.introPromptSeconds
        }
        store.skipKindPrefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { store.skipKindPrefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return rememberUpdatedState(remember(timeline, seconds, waitingForMarkers) {
        timeline.introPrompts(seconds, waitingForMarkers)
    })
}

private fun activeSkipSegment(segments: List<SkipSegment>, positionMs: Long): SkipSegment? =
    SkipSegments.activeAt(segments, positionMs)

/// Each prompt uses the original [segments] entry for its label, cancellation key and seek target.
/// The optional intro offset only moves when the button appears. Positioned bottom-right, above the
/// transport bar, as ember glass matching the player's other badges. Match the exact TV input sample
/// because adjacent markers can change within a single second.
/// A live countdown gets a separate, reachable 48dp X action; Off keeps the manual Skip pill without X.
@Composable
internal fun androidx.compose.foundation.layout.BoxScope.SkipButton(
    segments: List<SkipSegment>,
    positionMs: Long,
    emberAccent: Color,
    decision: AutoSkipCountdownDecision,
    countdownState: AutoSkipCountdownState,
    cancelFocused: Boolean,
    onSkip: (SkipSegment) -> Unit,
    onCancel: (SkipSegment) -> Unit,
    modifier: Modifier = Modifier,
    introPrompts: IntroPromptTiming = IntroPromptTiming.Original,
) {
    if (segments.isEmpty()) return
    val prompt = introPrompts.presentedAt(segments, positionMs, decision) ?: return
    val active = prompt.segment
    if (countdownState.isSuppressed(active)) return
    val remainingSeconds = prompt.remainingSeconds
    val words = playerSkipWords(active.kind)
    val displayLabel = if (remainingSeconds == null) stringResource(words.manual)
        else stringResource(words.timer, remainingSeconds)
    val spokenLabel = if (remainingSeconds == null) displayLabel else playerCount(words.spoken, remainingSeconds)
    val cancelActionSelected = prompt.selectsCancel(cancelFocused)
    val primaryActionSelected = !cancelActionSelected
    val action = VortXTheme.colors.glassAction(tint = emberAccent)
    val shape = RoundedCornerShape(10.dp)

    Row(
        modifier = modifier
            .align(Alignment.BottomEnd)
            .padding(end = 20.dp, bottom = 96.dp)
            .padding(horizontal = 0.dp, vertical = 0.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (prompt.manual) Row(
            modifier = Modifier
                .sizeIn(minHeight = 48.dp)
                .vortxGlassProminent(shape, emberAccent)
                .clickable(role = Role.Button) { onSkip(active) }
                .clearAndSetSemantics {
                    contentDescription = spokenLabel
                    selected = primaryActionSelected
                }
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icon(
                imageVector = Icons.Filled.SkipNext,
                contentDescription = null,
                tint = action.ink,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = displayLabel,
                color = action.ink,
                fontWeight = FontWeight.SemiBold,
                fontSize = 14.sp,
            )
        }
        if (remainingSeconds != null) {
            val cancelLabel = stringResource(words.cancel)
            val countdown = if (prompt.manual) null else playerCount(R.plurals.intro_prompt_remaining, remainingSeconds)
            val selection = if (cancelActionSelected) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha, emberAccent) else null
            Box(
                modifier = Modifier
                    .then(if (prompt.manual) Modifier.size(48.dp) else Modifier.sizeIn(minHeight = 48.dp))
                    .then(if (selection != null) Modifier.vortxGlass(shape, fill = selection.fill,
                        activeFill = Color.White, shadow = VortXGlass.Shadow.disc)
                    else Modifier.vortxPlayerGlass(shape, emberAccent))
                    .clickable(role = Role.Button) { onCancel(active) }
                    .clearAndSetSemantics {
                        contentDescription = cancelLabel
                        if (countdown != null) stateDescription = countdown
                        selected = cancelActionSelected
                    },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = if (prompt.manual) "×" else stringResource(R.string.intro_prompt_cancel_timer, remainingSeconds),
                    modifier = if (prompt.manual) Modifier else Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
                    color = selection?.ink ?: Color.White,
                    style = LocalTextStyle.current.copy(shadow = if (cancelActionSelected) null else VortXGlass.inkShadow),
                    fontWeight = FontWeight.Bold,
                    fontSize = if (prompt.manual) 24.sp else 14.sp,
                )
            }
        }
    }
}

/// The source video height tagged onto an uploaded community sheet (the Worker's `src_height` metadata,
/// which lets it prefer a set built from a better source). Derived from the engine-agnostic
/// [PlayerEngine.playbackStats] "Resolution" entry ("1920x1080"), which BOTH engines already publish, so
/// this needs no new engine API. Returns 0 when unknown, which the Worker accepts; Apple passes its
/// `videoHeight` here. Never throws: an absent or unparseable entry is simply 0.
internal fun videoHeightOf(engine: PlayerEngine): Int {
    val resolution = runCatching { engine.playbackStats() }.getOrNull()
        ?.firstOrNull { it.first == "Resolution" }?.second ?: return 0
    return resolution.substringAfter('x', "").toIntOrNull() ?: 0
}

/** A surface can be briefly unavailable after startup or a seek. Retry at the normal cadence,
 * with a hard cap for permanently unsupported renderers. */
internal class TrickplayCaptureCircuitBreaker {
    private var misses = 0

    suspend fun attempt(capture: suspend () -> ByteArray?): ByteArray? {
        if (isDisabled()) return null
        return try {
            capture().also { misses = if (it == null) misses + 1 else 0 }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            misses = 3
            null
        }
    }

    internal fun isDisabled(): Boolean = misses >= 3
}

/**
 * True when this playable opens a device-LOCAL file (an offline download). Only the download screens
 * produce `file://` playables today; every streamed / torrent / debrid / trailer source resolves to an
 * http(s) or loopback URL. Used to gate the host callbacks that resolve identity from ambient state
 * (auto-next, preload, bad-source ladder) so a local session can never act on a foreign title
 * (audit AND-DL-01).
 */
internal fun isLocalFilePlayback(playable: Playable): Boolean = playable.url.startsWith("file:")

/**
 * Stable media identity for automatic-skip lifecycle state. IMDb plus season/episode survives a source
 * failover for the same title. A series row without a complete episode identity is not safely mappable, so
 * it falls back to the concrete URL rather than sharing skip state across every episode of one show.
 */
internal fun autoSkipMediaIdentity(playable: Playable): String {
    val ref = playable.mediaRef
    val imdb = ref?.imdb?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
    if (imdb != null) {
        if (ref.isSeries) {
            val season = ref.season?.takeIf { it > 0 }
            val episode = ref.episode?.takeIf { it > 0 }
            if (season != null && episode != null) return "imdb:$imdb:s$season:e$episode"
        } else {
            return "imdb:$imdb"
        }
    }
    return "url:${playable.url}"
}

/**
 * An external subtitle file of this load and the gate its use was admitted under (a community file's consent);
 * [own] is the viewer's own file (design S6), mounted from app memory and never fetched.
 */
internal class SubtitleTimingFile(
    val sub: AddonSubtitle,
    val permitsUse: () -> Boolean,
    val own: ViewerSubtitleFile.Result.Loaded? = null,
    /** A forced restore is limited to this installed file, including after a failed timing check. */
    val restoredForced: Boolean = false,
)

/** An own file in the player's external subtitle slot: its key and unfetchable identity, no language, no name. */
private fun ViewerSubtitleFile.Result.Loaded.asExternalSubtitle() =
    AddonSubtitle(id = subtitleKey, url = identityUrl, lang = "", addonName = "")

/** A timing adjustment may have replaced the original request while leaving this copy on screen. */
private fun retireSeasonCaption(
    key: String, engine: PlayerEngine, host: PlayerSubtitleTimingHost,
    files: ConcurrentHashMap<String, SubtitleTimingFile>, lines: AtomicReference<Pair<String, List<TimedCue>>?>,
) {
    if (!isSeasonCaptionKey(key)) return
    files.remove(key)
    lines.get()?.takeIf { it.first == key }?.let { lines.compareAndSet(it, null) }
    val second = engine.secondarySubtitleId
    if (second >= 0 && engine.mountedSubtitleKey(second) == key) engine.setSecondarySubtitleTrack(null)
    val primary = engine.primarySubtitleId
    val timed = host.ui.value.isActive(key)
    if (if (primary >= 0) engine.mountedSubtitleKey(primary) == key else timed) engine.selectSubtitleTrack(null)
    if (timed) host.subtitleOff()
}

@Composable
private fun rememberOwnSubtitlePicker(
    subtitleImports: SubtitleFileImport, importOwnSubtitleFile: (OwnSubtitleDocument) -> Unit,
    admitPicker: () -> Boolean,
): (() -> Unit)? {
    val context = LocalContext.current
    var ownSubtitlePickerAvailable by remember(context) { mutableStateOf(canPickSubtitleDocument(context)) }
    val ownSubtitleFilePicker = rememberLauncherForActivityResult(OpenableSubtitleDocument) { uri ->
        // Picker cancelled: nothing changes.
        if (uri != null) importOwnSubtitleFile(PickedSubtitleFile(uri))
        else subtitleImports.takePicker()
    }
    fun openOwnSubtitlePicker() {
        if (!admitPicker()) return
        try {
            ownSubtitleFilePicker.launch(arrayOf("*/*"))
        } catch (failure: RuntimeException) {
            if (failure !is ActivityNotFoundException && failure !is SecurityException) throw failure
            subtitleImports.takePicker()
            ownSubtitlePickerAvailable = false
        }
    }
    val onAddSubtitleFile = if (ownSubtitlePickerAvailable) ({ openOwnSubtitlePicker() }) else null
    return onAddSubtitleFile
}

/** The document picker an own subtitle file is chosen with: openable documents only, and opening it is not the
 *  viewer leaving the player, so it never sends the player to picture-in-picture. */
private object OpenableSubtitleDocument : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context, input).addCategory(Intent.CATEGORY_OPENABLE)
            .addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION)
            .requireDocumentPicker(context)
}

/** True when a document picker on this device can answer the own-file picker (often not on Android TV). */
private fun canPickSubtitleDocument(context: Context): Boolean = runCatching {
    OpenableSubtitleDocument.createIntent(context, arrayOf("*/*"))
}.isSuccess

/**
 * Reads a picked document once (design S6): its declared size first, then at most one byte past the bound. Any
 * read failure is an unreadable file. The display name only titles the row; it is never sent or stored.
 */
private fun readOwnSubtitleFile(resolver: ContentResolver, uri: Uri): ViewerSubtitleFile.Result {
    val tooBig = ViewerSubtitleFile.Result.Refused(ViewerSubtitleFile.Failure.TOO_BIG)
    val unreadable = ViewerSubtitleFile.Result.Refused(ViewerSubtitleFile.Failure.UNREADABLE)
    return try {
        var name = ""
        var declaredSize = 0L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { row ->
            if (row.moveToFirst()) {
                row.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 && !row.isNull(it) }
                    ?.let { name = row.getString(it).orEmpty() }
                row.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !row.isNull(it) }
                    ?.let { declaredSize = row.getLong(it) }
            }
        }
        if (declaredSize > SubtitleTimingContract.VIEWER_FILE_MAX_BYTES) return tooBig
        resolver.openInputStream(uri)?.use { stream ->
            ViewerSubtitleFile.readCapped(stream)?.let { bytes ->
                if (uri.isLocalCueDocument()) ViewerSubtitleFile.loadLocal(bytes, name)
                else ViewerSubtitleFile.load(bytes, name)
            } ?: tooBig
        } ?: unreadable
    } catch (_: Exception) {
        unreadable
    }
}

/** Apple-compatible one-decimal delay grid, also canonicalizing negative zero after Reset. */
internal fun adjustedPlayerDelay(current: Double, delta: Double): Double {
    val adjusted = ((current + delta).coerceIn(-60.0, 60.0) * 10.0).roundToInt() / 10.0
    return if (adjusted == -0.0) 0.0 else adjusted
}

/// Resolve the hosting [Activity] from a Compose [LocalContext], which may be a [ContextWrapper] chain
/// (theme wrappers, configuration overrides). Null when unhosted (previews/tests), and every caller
/// treats null as "no orientation/insets control", never a crash. Internal (was private): the PiP
/// wiring (PlayerPip.kt) and the session-activity resolve (PlayerMediaSession.kt) walk the same chain.
internal tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}


/// How often watch progress is written back while casting, matching the receiver's ~1s progress cadence
/// closely enough for Continue Watching while staying light. Uses the SAME onProgress path as local
/// playback so casting never bypasses per-profile watch history.
private const val CAST_PROGRESS_WRITEBACK_MS = 5_000L

/// A lane with no audio mark (ExoPlayer) writes its binge handoff line this long after the first frame, the
/// same 6 s as the Apple clients.
private const val BINGE_HANDOFF_FINISH_MS = 6_000L

/// How long the chrome stays up with no interaction while playback is rolling before it auto-hides.
/// Phones, tablets and TVs wait the same 3 s, the same as the Apple clients.
private const val CONTROLS_AUTO_HIDE_MS = 3_000L
private const val TV_CONTROLS_AUTO_HIDE_MS = 3_000L

/// How long the locked player's "Tap to unlock" pill stays up after each reveal. Shorter than the
/// chrome's auto-hide: while locked the whole point is an undisturbed frame.
private const val UNLOCK_HINT_AUTO_HIDE_MS = 2_500L

/// How long the hidden-chrome D-pad seek pill stays up after each nudge. Brief: it is a quick
/// confirmation of the jump, not persistent chrome.
private const val SEEK_NUDGE_PILL_AUTO_HIDE_MS = 1_200L

/// Chapter metadata can trail the first duration publication by a few demux ticks. Read it only during
/// this bounded startup window so ExoPlayer's empty result and chapterless files never create a poll loop.
private const val CHAPTER_READ_ATTEMPTS = 5
private const val CHAPTER_READ_RETRY_MS = 400L

/// Watchdog sampling cadence: once a second, matching the ~1s position republish of both engines, so a
/// healthy stream is seen advancing on every tick.
private const val WATCHDOG_POLL_MS = 1_000L

/// How long a source may take from load to the FIRST position advance before the watchdog calls it
/// failed. Generous: a cold debrid link or a torrent warm-up legitimately takes many seconds to first
/// data, but half a minute of nothing is a dead source, not a slow one.
private const val WATCHDOG_START_TIMEOUT_MS = 30_000L

/// How long an already-playing stream may hold position (un-paused) before the watchdog calls it
/// stalled. Tighter than the start bound: mid-stream the pipeline is proven, so a long freeze is a
/// dead connection, and the verdict self-clears if the stream recovers.
private const val WATCHDOG_STALL_TIMEOUT_MS = 20_000L

private const val WATCHDOG_EPISODE_OPEN_MS = 45_000L

/** A verified episode already exposing media data can need longer to render its first picture.
 * This changes the fixed limit only. A buffering event never resets or extends the deadline. */
internal fun PlayerState.watchdogLimitMs(playable: Playable, everAdvanced: Boolean): Long {
    if (everAdvanced) return WATCHDOG_STALL_TIMEOUT_MS
    val context = playable.playbackContext
    if (playable.mountIdentity == null || (playable.bingeMeasuredHeight ?: 0) <= 0 ||
        playable.isLive || playable.isTrailer || playable.privateSession != null || playable.userForcedSource ||
        context?.isSeriesEpisode != true || context.videoId != playable.watchPartyVideoId ||
        !context.hasExplicitSeason || !context.hasExplicitEpisode || !isBuffering || isPaused ||
        hasError || hasEnded || engineFallbackReason != null || seekPending ||
        startupEvidence != PlaybackStartupEvidence.AWAITING) return WATCHDOG_START_TIMEOUT_MS
    val opening = bufferedPositionMs > maxOf(0L, positionMs) || metadata.width > 0 && metadata.height > 0 ||
        durationMs > 0 && audioTracks.any { it.fileAudio }
    return if (opening) WATCHDOG_EPISODE_OPEN_MS else WATCHDOG_START_TIMEOUT_MS
}

/// The scrubber band colour for a skippable segment kind. Cool cyan for the intro, amber for a recap,
/// violet for the credits, and orange for a next-episode preview, so a glance at the bar reads what each
/// coloured stretch is. Kept next to the player because [PlayerChrome]'s scrubber is colour-agnostic.
private fun skipBandColor(kind: SkipSegment.Kind): Color = when (kind) {
    SkipSegment.Kind.INTRO -> Color(0xFF3FC7E0)
    SkipSegment.Kind.RECAP -> Color(0xFFE0B23F)
    SkipSegment.Kind.CREDITS -> Color(0xFF9B7BE0)
    SkipSegment.Kind.PREVIEW -> Color(0xFFE0803F)
}

private fun isJunkDuration(fileDurationMs: Long, playable: Playable): Boolean {
    return isJunkPlayerDuration(fileDurationMs, playable)
}

/// Compare the decoder's playhead with its own duration, using the runtime floor if duration is unknown.
private fun isJunkEof(positionMs: Long, fileDurationMs: Long, playable: Playable): Boolean {
    return isJunkPlayerEof(positionMs, fileDurationMs, playable)
}

/// Progress writeback cadence: report the live position to the host every few seconds while playing. The
/// host debounces the actual engine dispatch, so this only needs to be frequent enough that a save-on-
/// exit lands near where the viewer actually stopped.
private const val PROGRESS_REPORT_MS = 5_000L

@Composable
private fun rememberPlaybackStall(
    engine: PlayerEngine,
    playbackSessionKey: PlayerPlaybackSessionKey,
    playerState: PlayerState,
    afrHolder: AtomicReference<AfrController?>,
    window: RepeatedBufferingWindow?,
    speed: Float,
    intent: () -> PlaybackIntentState,
    onRepeated: (PlayerState) -> Boolean?,
): Boolean {
    val latestState by rememberUpdatedState(playerState)
    val latestWindow by rememberUpdatedState(window)
    val latestSpeed by rememberUpdatedState(speed)
    val latestIntent by rememberUpdatedState(intent)
    val latestOnRepeated by rememberUpdatedState(onRepeated)
    // STALL / START WATCHDOG (engine-agnostic). Neither engine has a timeout of its own for a source
    // that connects but never delivers (or stops delivering) data: mpv's `paused-for-cache` can sit
    // true forever with no error event, which used to mean an infinite silent black frame. This loop
    // samples the transport once a second and trips [stallError] -- rendered through the chrome as the
    // SAME error overlay + retry path the engines' own hasError drives -- when either bound passes with
    // no position advance:
    //   - [WATCHDOG_START_TIMEOUT_MS] for a cold start, or [WATCHDOG_EPISODE_OPEN_MS] for an opening episode
    //   - the tighter [WATCHDOG_STALL_TIMEOUT_MS] once it had (a mid-stream stall that never recovers).
    // A user pause resets the clock (holding position is then intent, not failure), a terminal
    // error/ended state suspends it, and any position advance both re-arms the clock AND clears a
    // previously tripped verdict, so a stream that recovers on its own heals back to normal playback.
    var stallError by remember(playbackSessionKey) { mutableStateOf(false) }
    LaunchedEffect(engine, playbackSessionKey) {
        var lastPositionMs = -1L
        var lastProgressAt = SystemClock.elapsedRealtime()
        var everAdvanced = false
        var repeatedHandled = false
        var lastViewerRevision = latestIntent().viewerIntentRevision
        while (true) {
            delay(WATCHDOG_POLL_MS)
            val s = latestState
            val now = SystemClock.elapsedRealtime()
            val intentState = latestIntent()
            val viewerChanged = lastViewerRevision != intentState.viewerIntentRevision
            lastViewerRevision = intentState.viewerIntentRevision
            if (s.hasError || s.hasEnded || s.isPaused || afrHolder.get()?.isSettling() == true) {
                latestWindow?.reset()
                lastProgressAt = now
                continue
            }
            if (viewerChanged || !intentState.shouldPlay || !s.canSampleRepeatedBuffering()) {
                latestWindow?.reset()
            } else if (!repeatedHandled && everAdvanced &&
                latestWindow?.record(now, s.positionMs, s.isBuffering, latestSpeed) == true) {
                val retry = latestOnRepeated(s)
                repeatedHandled = retry != null
                if (retry == true) {
                    stallError = true
                    continue
                }
            }
            if (s.positionMs != lastPositionMs) {
                // First sample just seeds the baseline; only a CHANGE from a real prior sample proves
                // data flowed (so a resume-seek jump does not count as playback by itself).
                if (lastPositionMs >= 0L) everAdvanced = true
                lastPositionMs = s.positionMs
                lastProgressAt = now
                if (stallError) stallError = false
                continue
            }
            val bound = s.watchdogLimitMs(playbackSessionKey.playable, everAdvanced)
            if (now - lastProgressAt >= bound) stallError = true
        }
    }
    return stallError
}

// The accepted mount owns both the presentation and the deadline, even on a repeated URL.
@Composable
private fun BingeHandoffFrameEffect(url: String, mount: Any?, startupEvidence: PlaybackStartupEvidence) {
    val mark = startupEvidence.handoffMark()
    LaunchedEffect(url, mount, mark) {
        if (mount == null || mark == null) return@LaunchedEffect
        BingeHandoffTrace.recorder.mark(mark, url, mount)
        delay(BINGE_HANDOFF_FINISH_MS)
        BingeHandoffTrace.recorder.finish(url, mount)
    }
}

@Composable
private fun PlaybackScrobbleEffect(
    playbackSessionKey: PlayerPlaybackSessionKey,
    currentPlayable: Playable,
    playerState: PlayerState,
    progressTimeline: PlayerProgressTimeline,
    viewer: com.vortx.android.sources.TrackViewer?,
    rejected: Boolean,
) {
    if (currentPlayable.privateSession != null) return
    val app = LocalContext.current.applicationContext as? VortXApplication
    val latestRejected by key(playbackSessionKey) { rememberUpdatedState(rejected) }
    // A missing credential is also a decision. A later pause, relink or disposal must never
    // open a new account for a play which started without that permission.
    val tracker = remember(playbackSessionKey) {
        lazy(LazyThreadSafetyMode.NONE) {
            val ref = currentPlayable.mediaRef
            if (app == null || viewer == null || ref == null || currentPlayable.isTrailer || currentPlayable.isLive) null
            else ScrobbleService.playback(app, viewer, ref, currentPlayable.playbackContext)
        }
    }
    DisposableEffect(playbackSessionKey) {
        progressTimeline.tracker = tracker
        onDispose {
            progressTimeline.tracker = null
            if (tracker.isInitialized()) tracker.value?.stop(progressTimeline.scrobbleStopPoint(latestRejected))
        }
    }
    SideEffect { progressTimeline.observePresentation(playerState, rejected) }
    LaunchedEffect(playbackSessionKey, rejected, playerState.isPaused, playerState.hasPlaybackReceipt(),
        playerState.seekRevision, playerState.seekPending,
        playerState.durationMs > 0L && !isJunkDuration(playerState.durationMs, currentPlayable)) {
        if (!rejected) progressTimeline.updateTracker()
    }
}

@Composable
private fun rememberPlayerSwitchHost(outerPlaybackSessionId: Long, playable: Playable, currentSource: StreamSource?,
                                     resumePendingEpisode: Boolean): MutableState<PlayerSourceSwitchState> {
    // A file repair replaces the outer session while this player stays on screen.
    // Keep frame evidence in this visit only, scoped to the local viewer and series.
    val series = playable.playbackContext?.takeIf {
        it.type == "series" && !playable.isLive && !playable.isTrailer && playable.privateSession == null
    }
    val presented = remember(series?.owner, series?.nativeSessionRevision, series?.contentId) { PresentedEpisodes() }
    val host = remember(outerPlaybackSessionId, presented) {
        mutableStateOf(
            PlayerSourceSwitchState(
                outerSessionId = outerPlaybackSessionId,
                playable = playable,
                currentSource = currentSource,
                presentedEpisodes = presented,
                episodeResume = playable.startPositionMs.takeIf { resumePendingEpisode && it > 5_000L }
                    ?.let(::ManualEpisodeResume) ?: playable.openingResumeProtection(),
            ),
        )
    }
    DisposableEffect(presented) { onDispose { presented.clear() } }
    return host
}

@Composable
private fun rememberPlayerAdmission(key: PlayerPlaybackSessionKey, playable: Playable, localSession: Boolean): PlayerMountAdmission {
    val sessionAudio = remember(key.outerSessionId) { mutableStateOf<PlaybackAudioIntent?>(null) }
    return remember(key) { PlayerMountAdmission(playable, localSession, sessionAudio) }
}

/** A rejected switch keeps the original history session. A server retry gets a fresh session even on the same file. */
internal object ServerSwitchHistory {
    fun publish(previous: PlayerSourceSwitchState, replacement: PlayerSourceSwitchState, notify: (Playable, Long) -> Unit) {
        if (previous.playable.privateSession != null || replacement.playable.privateSession != null) return
        if (previous.pendingSwitch == null || replacement.pendingSwitch != null ||
            previous.outerSessionId != replacement.outerSessionId || replacement.revision != previous.revision + 1) return
        if (previous.playable.playbackLease is MediaServerPlayback || replacement.playable.playbackLease is MediaServerPlayback)
            notify(replacement.playable, replacement.revision)
    }

    /** The old clock can still fire between accepting a switch and updating the host's Compose callbacks. */
    fun admits(expected: PlayerPlaybackSessionKey, current: PlayerPlaybackSessionKey, engineMatches: Boolean,
               evidence: PlaybackStartupEvidence): Boolean {
        if (expected.playable.privateSession != null || current.playable.privateSession != null) return false
        if (expected.playable.playbackLease !is MediaServerPlayback) return current.playable.playbackLease !is MediaServerPlayback
        if (!expected.ownsPlaybackReceipt(current, engineMatches)) return false
        return evidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
            evidence == PlaybackStartupEvidence.SAME_MEDIA_REMOUNT || evidence == PlaybackStartupEvidence.AUDIO_ONLY
    }
}

/** Per mounted revision, shared by live, cast, exit and end-of-file consumers. */
internal class PlayerMountAdmission(
    private val playable: Playable,
    localSession: Boolean,
    private val sessionAudio: MutableState<PlaybackAudioIntent?>,
) {
    val position = AdmittedPlayerPosition(playable)
    val preferred = playable.preferredPlaybackAudio(sessionAudio.value, localSession)
    fun preferredTracks(tracks: List<PlayerTrack>) = preferred?.matchingTracks(tracks).orEmpty()
    val automatic = preferred == null && !localSession && !playable.isTrailer && !playable.isLive && !playable.userForcedSource
    var intent by mutableStateOf(playable.requiredPlaybackAudio(localSession))
        private set
    var pendingPicture by mutableStateOf(!localSession && playable.needsDecodedAdmission())
    var audio by mutableStateOf(if (intent == null) MountedAudioVerdict.ACCEPTED else MountedAudioVerdict.PENDING)
    // With no inherited track, playback starts immediately while the default-language check settles.
    private var checked by mutableStateOf<Pair<Any, List<PlayerTrack>>?>(null)
    fun mayCheckAudio(tracks: List<PlayerTrack>, started: Boolean) = tracks.isNotEmpty() || started
    fun checkedAudio(engine: Any, tracks: List<PlayerTrack>) { checked = engine to tracks }
    fun canRemember(engine: Any, tracks: List<PlayerTrack>, phase: DefaultTrackPhase) =
        !automatic || phase == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION ||
            checked?.let { it.first === engine && it.second == tracks } == true

    var verifyingDecoder by mutableStateOf(intent?.requireDecodedMain == true)
        private set

    /** A replacement engine must prove its own selected track before it can produce visible or audible output. */
    fun initialMute(userMuted: Boolean): Boolean {
        if (intent?.requireDecodedMain != true) return userMuted
        verifyingDecoder = true
        pendingPicture = playable.needsDecodedAdmission()
        audio = MountedAudioVerdict.PENDING
        checked = null
        return true
    }

    fun decoded(state: PlayerState) = !verifyingDecoder ||
        state.hasPlaybackReceipt() && state.acceptsEpisodeMain(playable, intent?.language, intent?.mayUseOtherMain == true)

    fun hasDecodedMain(state: PlayerState) = verifyingDecoder && state.hasPlaybackReceipt() &&
        state.acceptsEpisodeMain(playable, preferred = null)

    // A confirmed foreign main with no matching track can spend a held copy. An
    // unfinished decoder or a selectable alternative in this file cannot.
    fun settledAudio(state: PlayerState, decision: InheritedAudioDecision) = when {
        decoded(state) -> decision.verdict
        decision.verdict == MountedAudioVerdict.WRONG && decision.matches.isEmpty() &&
            hasDecodedMain(state) -> MountedAudioVerdict.WRONG
        else -> MountedAudioVerdict.UNVERIFIED
    }

    // Only a confirmed non-main selection with no usable track can spend a verified copy.
    // A pending selection, missing language or transient decoder mismatch is not a rejection.
    fun decodedNonMain(state: PlayerState): Boolean {
        val required = intent ?: return false
        if (audio != MountedAudioVerdict.UNVERIFIED || !verifyingDecoder || required.role != PlaybackAudioIntent.Role.MAIN ||
            !state.hasPlaybackReceipt() || !BingeQualityAdmission.rendersPicture(state.startupEvidence) ||
            state.metadata.audioCodec.isNullOrBlank() || !state.matchesDecodedAudio()) return false
        val track = state.audioTracks.singleOrNull { it.selected } ?: return false
        return track.fileAudio && state.audioTracks.count { it.id == track.id } == 1 &&
            PlaybackAudioIntent.fromTrack(track).role != PlaybackAudioIntent.Role.MAIN &&
            inheritedAudioDecision(required, state.audioTracks).matches.isEmpty()
    }

    fun reveal(engine: Any, state: PlayerState, terminal: Boolean, userMuted: Boolean, restore: (Boolean) -> Unit): Boolean {
        if (!verifyingDecoder || pendingPicture || terminal || audio != MountedAudioVerdict.ACCEPTED ||
            checked?.first !== engine || checked?.second != state.audioTracks || !decoded(state) ||
            !playable.providerIsCurrent()) return false
        restore(userMuted)
        verifyingDecoder = false
        return true
    }

    val pending = derivedStateOf { pendingPicture || audio != MountedAudioVerdict.ACCEPTED || verifyingDecoder }
    val audioFailure = derivedStateOf { audio == MountedAudioVerdict.WRONG || audio == MountedAudioVerdict.UNVERIFIED }

    fun holdAudio(selected: PlaybackAudioIntent) {
        sessionAudio.value = selected
        intent = selected
        audio = MountedAudioVerdict.ACCEPTED
    }
}

/** Keep a late matching track selectable after the original inventory. Never substitute the profile fallback. */
@Composable
private fun MountedAudioEffect(
    admission: PlayerMountAdmission,
    opening: ManualEpisodeResume?,
    engine: PlayerEngine,
    playerState: PlayerState,
    preferences: TrackPreferences,
    matchAudioSub: Boolean,
    terminal: Boolean,
    userMuted: Boolean,
    phase: () -> DefaultTrackPhase,
) {
    val decoded = admission.decoded(playerState)
    if (admission.verifyingDecoder && !admission.pendingPicture && admission.audio == MountedAudioVerdict.ACCEPTED && decoded) {
        SideEffect {
            admission.reveal(engine, engine.state.value, terminal, userMuted, engine::setMuted)
        }
    }
    SideEffect {
        admission.position.observe(playerState, admission.pending.value, terminal,
            admission.intent.takeUnless { phase() == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION }, opening)
    }
    val context = LocalContext.current
    val tracks = playerState.audioTracks
    val started = if (admission.verifyingDecoder) playerState.hasEnded || playerState.hasPlaybackReceipt()
        else playerState.hasEnded || playerState.startupEvidence != PlaybackStartupEvidence.AWAITING &&
            (playerState.startupEvidence != PlaybackStartupEvidence.UNAVAILABLE || playerState.durationMs > 0L)
    val intent = admission.intent ?: admission.preferred
    val decodedLanguage = playerState.metadata.audioLanguage?.takeIf {
        intent?.mayUseOtherMain == true && playerState.matchesDecodedAudio()
    }
    val decodedMain = !decoded && admission.hasDecodedMain(playerState)
    LaunchedEffect(admission, engine, tracks, phase(), intent, started, decoded, decodedLanguage, decodedMain) {
        if (phase() == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION ||
            phase() == DefaultTrackPhase.WAITING_FOR_INVENTORY && tracks.isNotEmpty()) return@LaunchedEffect
        if (engine.state.value.audioTracks != tracks) return@LaunchedEffect
        if (intent != null) {
            val decision = inheritedAudioDecision(intent, tracks, decodedLanguage)
            val matching = decision.matches
            val target = com.vortx.android.player.audio.AudioTrackFidelity.refine(
                matching, matching.firstOrNull()?.id, emptyList(),
                com.vortx.android.player.audio.AudioRoute.current(context),
            )
            if (target != null && tracks.none { it.id == target && it.selected }) engine.selectAudioTrack(target)
            if (!admission.automatic) return@LaunchedEffect
            // Let the inventory settle before revealing a different main track.
            if (decision.verdict == MountedAudioVerdict.ACCEPTED && decoded && !decision.differentMain) {
                admission.checkedAudio(engine, tracks)
                admission.audio = MountedAudioVerdict.ACCEPTED
                return@LaunchedEffect
            }
            admission.audio = MountedAudioVerdict.PENDING
        } else if (!admission.automatic) return@LaunchedEffect
        if (!admission.mayCheckAudio(tracks, started) || admission.verifyingDecoder && !started) return@LaunchedEffect

        // Both engines may first publish the container default, then add rows or confirm the selection.
        delay(2_000L)
        val current = engine.state.value
        if (phase() == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION || current.hasError ||
            current.audioTracks != tracks || admission.intent != intent) return@LaunchedEffect
        admission.audio = when {
            intent != null -> admission.settledAudio(current, inheritedAudioDecision(intent, tracks))
            !admission.decoded(current) -> MountedAudioVerdict.UNVERIFIED
            knownWrongAutomaticAudio(tracks, preferences, matchAudioSub) -> MountedAudioVerdict.WRONG
            else -> MountedAudioVerdict.ACCEPTED
        }
        if (admission.audio == MountedAudioVerdict.ACCEPTED) admission.checkedAudio(engine, tracks)
    }
}

/** Keep the automatic audio and picture checks off the JVM-sized player body. */
@Composable
private fun AutomaticSourceEffects(
    host: MutableState<PlayerSourceSwitchState>,
    sourceSwitchCoordinator: PlayerSourceSwitchCoordinator,
    engine: PlayerEngine,
    playerState: PlayerState,
    playbackIntent: PlaybackIntentController,
    sourceOptions: List<StreamSource>,
    currentAutomaticSwitches: (List<StreamSource>) -> List<StreamSource>,
    canSwitch: Boolean,
    admission: PlayerMountAdmission,
    qualityMismatch: Boolean,
    playerExitRequested: Boolean,
    cancelPreparation: () -> Unit,
    onAccepted: (Playable, Int, Int) -> Unit,
    onRejected: () -> Unit,
) {
    var sourceSwitchState by host
    val playbackSessionKey = sourceSwitchState.sessionKey
    val outerPlaybackSessionId = sourceSwitchState.outerSessionId
    val currentPlayable = sourceSwitchState.playable
    val inherited = currentPlayable.inheritedAudioIntent != null
    val audioAlternates = remember(outerPlaybackSessionId, currentPlayable.playbackContext?.identityKey ?: currentPlayable.mediaRef, inherited) {
        AutomaticAudioAlternates(currentPlayable.inheritedAudioIntent)
    }
    fun verifiedCopy(offered: List<StreamSource>) =
        offered.singleOrNull()?.takeIf { currentPlayable.inheritedAudioIntent?.requireDecodedMain == true }
            ?.let { candidate ->
                VerifiedEpisodeCopy(sourceSwitchState, candidate) { currentAutomaticSwitches(listOf(candidate)) }
            }
    LaunchedEffect(playbackSessionKey, admission.audio, sourceSwitchState.pendingSwitch, sourceOptions, playerExitRequested) {
        val audioVerdict = admission.audio
        if (qualityMismatch || sourceSwitchState.isSwitching || playerExitRequested ||
            audioVerdict != MountedAudioVerdict.WRONG && !admission.decodedNonMain(engine.state.value)) return@LaunchedEffect
        playbackIntent.setSourceTerminal(true)
        if (!canSwitch) return@LaunchedEffect
        val offered = currentAutomaticSwitches(sourceOptions)
        val verified = verifiedCopy(offered)
        if (audioVerdict == MountedAudioVerdict.UNVERIFIED && verified == null) return@LaunchedEffect
        val options = offered.filter { sourceSwitchState.admitsAutomaticSource(it, verified) }
        if (inherited && options.size != 1) return@LaunchedEffect
        val alternate = audioAlternates.next(sourceSwitchState.currentSource, options) ?: return@LaunchedEffect
        cancelPreparation()
        sourceSwitchCoordinator.beginRequest(outerPlaybackSessionId)?.let { authority ->
            sourceSwitchState = beginPlayerSourceSwitch(sourceSwitchState, alternate, authority, automatic = true, verified = verified)
        }
    }

    // Decoded-size admission of an automatic binge pick (Apple RC4), hosted outside this method (JVM size limit).
    // Recheck the replacement, but never retry a second time or write progress for rejected video.
    BingeQualityAdmissionEffect(playbackSessionKey, outerPlaybackSessionId, currentPlayable, engine,
        playerState.startupEvidence, playerExitRequested,
        onAccepted = onAccepted,
        onRejected = { onRejected(); playbackIntent.setSourceTerminal(true) }) { floor ->
        val admitted = currentAutomaticSwitches(sourceOptions)
        val verified = verifiedCopy(admitted)
        if (admission.audio == MountedAudioVerdict.UNVERIFIED &&
            (verified == null || !admission.decodedNonMain(engine.state.value))) return@BingeQualityAdmissionEffect false
        val alternate = BingeQualityAdmission.alternate(sourceSwitchState, admitted, floor, verified)
        if (alternate == null || !canSwitch || sourceSwitchState.isSwitching) return@BingeQualityAdmissionEffect false
        cancelPreparation()
        sourceSwitchCoordinator.beginRequest(outerPlaybackSessionId)?.let { authority ->
            sourceSwitchState = beginPlayerSourceSwitch(sourceSwitchState, alternate, authority, automatic = true, verified = verified)
        } != null
    }
}
