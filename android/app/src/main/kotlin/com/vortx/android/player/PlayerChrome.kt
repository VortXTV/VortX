package com.vortx.android.player

import android.app.Activity
import com.vortx.android.iptv.LivePlayerChannel
import android.content.Context
import android.graphics.Bitmap
import android.media.AudioManager
import android.os.Build
import android.view.Display
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AspectRatio
import androidx.compose.material.icons.filled.BrightnessMedium
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.Forward30
import androidx.compose.material.icons.filled.Replay30
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material.icons.filled.HighQuality
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PictureInPictureAlt
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material.icons.filled.SkipPrevious
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Speed
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.ui.badges.LocalBadgeArt
import com.vortx.android.ui.badges.SourceBadgeList
import com.vortx.android.ui.components.rememberSourceGuide
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.ui.badges.SourceFactBadges
import com.vortx.android.player.extras.AutoLandscapeSetting
import com.vortx.android.player.extras.HdrToneMapSetting
import com.vortx.android.player.extras.KeepPlayingBackgroundSetting
import com.vortx.android.player.extras.HandoffSubtitle
import com.vortx.android.player.extras.ExternalPlayerResults
import com.vortx.android.player.extras.PlayerHandoff
import com.vortx.android.player.extras.SeekBarStyle
import com.vortx.android.player.extras.SkipBand
import com.vortx.android.player.extras.StyledScrubber
import com.vortx.android.player.subtitles.SubtitlePoolClient
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import com.vortx.android.player.subtitles.SubtitleFrameRatio
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleFileImport
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.model.Episode
import com.vortx.android.model.appliesToAnime
import com.vortx.android.model.forTitle
import com.vortx.android.model.originalTrackLanguage
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.integrations.ResumeDecision
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.ui.components.EpisodeFinderDialog
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.ui.components.EpisodeOrder
import com.vortx.android.ui.components.admits
import com.vortx.android.ui.components.rememberEpisodeVisit
import com.vortx.android.ui.components.personalViewer
import com.vortx.android.ui.components.qrBitmap
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.theme.GlassIcon
import com.vortx.android.ui.theme.LocalGlassOpaque
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.rememberGlassOpaque
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.theme.vortxPlayerPanel
import com.vortx.android.ui.theme.vortxGlassProminent
import com.vortx.android.ui.theme.vortxPlayerGlass
import com.vortx.android.ui.theme.vortxShadow
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/// Sheets are shared by the phone and TV hosts. Focus trapping is only valid for the couch host: a phone
/// relies on touch/back and must not acquire synthetic remote focus when opening an overlay.
private val LocalPlayerChromeIsTv = staticCompositionLocalOf { false }
private val LocalPlayerSheets = staticCompositionLocalOf<PlayerSheetState?> { null }
private val LocalSheetBack = staticCompositionLocalOf<(() -> Unit)?> { null }

internal class ServerSkipAction(val label: Int, val onPick: () -> Unit)

/// The VortX-specific chrome layered over whichever [PlayerEngine] is live. It is fully engine-agnostic:
/// it renders the [PlayerState] snapshot and calls back through the transport + track lambdas, never
/// touching the engine directly. The same overlay drives libmpv and ExoPlayer identically, which is the
/// whole point of the [PlayerEngine] seam.
///
/// Controls (matching the Apple player's set as far as the Android engine supports it): back, source
/// title, DV / source badges, a top-right cluster (audio track, subtitle track, playback speed, aspect /
/// zoom), and a bottom play/pause + scrubber row. When the engine reports an error, an overlay offers a
/// return-to-sources fallback instead of a dead black frame.
@Composable
internal fun PlayerChrome(
    playable: Playable,
    scrubOwner: Any,
    beginExternalHandoff: () -> (() -> Boolean)?,
    state: PlayerState,
    torrentStatus: String? = null,
    /// The relative-seek step (ms + whole seconds) for the transport +/- buttons, from the viewer's Skip
    /// step setting (Apple `stremiox.seekStep`). Defaults keep the chrome usable in isolation at 10s.
    seekStepMs: Long = 10_000L,
    backStepMs: Long = seekStepMs,
    seekStepSeconds: Int = 10,
    /// In-player volume (0..100) + mute, driving the engine at [onSetVolume] / [onToggleMute] (Apple
    /// `stremiox.playerVolume` / `stremiox.playerMuted`). The same value the right-half swipe moves.
    playerVolume: Double = 100.0,
    playerMuted: Boolean = false,
    onSetVolume: (Double) -> Unit = {},
    onToggleMute: () -> Unit = {},
    replay: PlayerReplay? = null,
    sceneMenu: SceneMenu? = null,
    emberAccent: Color,
    speed: Float,
    scaleMode: VideoScaleMode,
    chapters: List<PlayerChapter>,
    /// Skippable intro/recap/credits/preview segments for THIS title, drawn as coloured bands on the
    /// scrubber (the host maps its [com.vortx.android.skip.SkipSegment] list to a colour per kind). Empty
    /// leaves the scrubber unbanded. See [StyledScrubber].
    skipBands: List<SkipBand> = emptyList(),
    creditScenes: com.vortx.android.skip.CreditScenes? = null,
    /// The subtitle timing surface (design S1): the Timing page status and rows, the active subtitle, the
    /// "Fits this video" marks and the one notice, all published by the host's timing machine.
    subtitleTiming: SubtitleTimingUi = SubtitleTimingUi(),
    onTimingRow: (SubtitleTimingRow) -> Unit = {},
    /// The hand tools' own surfaces (design S2, S3): the frame rate list, the line picker and the ear bar.
    subtitleTimingTools: SubtitleTimingToolActions = SubtitleTimingToolActions(),
    subtitleStyle: SubtitleStyle,
    captionSettings: CaptionSettings,
    captionReading: CaptionReadingSession? = null,
    captionVoiceSource: CaptionVoiceSource? = null,
    adjustment: PlayerAdjustment? = null,
    onChangeSubtitleStyle: (SubtitleStyle) -> Unit,
    audioDelayAvailable: Boolean,
    soundFacts: SoundPanelFacts,
    audioDelaySeconds: Double,
    audioOutputModeAvailable: Boolean,
    audioOutputMode: AudioOutputMode,
    onAdjustAudioDelay: (Double) -> Unit,
    onSelectAudioOutputMode: (AudioOutputMode) -> Unit,
    sessionAudioPreset: SessionAudioPresetState = SessionAudioPresetState(),
    savedSoundPreset: SavedSoundPreset? = null,
    savedOutputDelay: SavedOutputDelay? = null,
    soundRules: SoundRules = SoundRules(),
    nightSession: NightSoundSession? = null,
    onResumeNightSchedule: () -> Unit = {},
    onSelectSessionAudioPreset: (SessionAudioPreset) -> Unit = {},
    /// Whether the top scrim + control cluster and the bottom transport bar are drawn. The selection
    /// sheets and the error overlay are NOT gated on it: a sheet the viewer opened must survive an
    /// auto-hide tick, and an error must always be visible. The host owns the show/hide/auto-hide
    /// policy; defaults to always-visible so the chrome stays usable in isolation.
    controlsVisible: Boolean = true,
    onCaptionTransportHeight: ((Int) -> Unit)? = null,
    /// Reported for chrome-internal continuous interactions (scrubber drags, sheet opens) so the host
    /// can re-arm its auto-hide timer. No-op by default.
    onInteraction: () -> Unit = {},
    onBack: () -> Unit,
    onTogglePause: () -> Unit,
    onSeek: (Long) -> Unit,
    /// Relative seek in milliseconds (negative = back): the +/-10s transport buttons drive this, and the
    /// host also wires the double-tap gesture to the same engine seam. See [PlayerEngine.seekBy].
    onSeekBy: (Long) -> Unit,
    onSelectAudio: (Int) -> Unit,
    onSelectSubtitle: (Int?) -> Unit,
    trackChoices: TrackSelectionPhases = TrackSelectionPhases(),
    inheritedAudio: PlaybackAudioIntent? = null,
    onSetSpeed: (Float) -> Unit,
    /// Pick the video scale mode (Fit / Fill / Stretch) from the aspect sheet. Replaces the old two-state
    /// toggle so the third (Stretch) mode is reachable. See [VideoScaleMode].
    onSelectScaleMode: (VideoScaleMode) -> Unit,
    onErrorRetry: () -> Unit,
    /// Why the error overlay is up when the host knows better than a generic failure; null keeps the default.
    errorDetail: String? = null,
    /// Player Lock: engages the host's touch-lock (controls hidden, taps/gestures ignored until the
    /// unlock affordance is used). Null hides the lock control entirely, keeping the chrome usable
    /// in isolation and on hosts that opt out (the TV shell, where D-pad focus makes a touch-lock
    /// meaningless).
    onLock: (() -> Unit)? = null,
    /// Picture-in-Picture: shrinks the player into the system PiP window (the host wires it to
    /// [PlayerScreen]'s PiP handle). Null hides the control entirely: devices/hosts without PiP
    /// support (no system feature, an activity that does not declare it) never show a dead button.
    onEnterPip: (() -> Unit)? = null,
    /// Google Cast control slot (the CAST lane), supplied by the host and rendered in the top control
    /// cluster next to Picture-in-Picture. Null (the default) draws nothing, keeping the chrome usable in
    /// isolation and on hosts/devices with no Cast subsystem. The host gates the slot on the stream being
    /// castable (a direct/HLS/debrid URL, never a loopback torrent) AND the Cast framework being available;
    /// the composable it passes self-hides further when no receivers are on the network. This is the
    /// Android analogue of the Apple in-player AirPlay route-picker button.
    castButton: (@Composable () -> Unit)? = null,
    // Dedicated labelled control below the top row. It needs no Cast receiver or overflow sheet.
    partyButton: (@Composable (Modifier) -> Unit)? = null,
    /// External subtitles offered by the installed subtitle add-ons for THIS title (the Apple
    /// `SubtitleAddons` union, fetched by the host once per load). Listed in the subtitle sheet
    /// under the file's embedded tracks; picking one mounts + selects it on the live engine via
    /// [onSelectAddonSubtitle]. Empty (the default) leaves the sheet exactly as before.
    addonSubtitles: List<AddonSubtitle> = emptyList(),
    onSelectAddonSubtitle: (AddonSubtitle) -> Unit = {},
    /// The viewer's own subtitle files of this title (design S6), listed after the community rows and never
    /// hidden by the language filter. [onAddSubtitleFile] opens the document picker; null when no picker can
    /// answer on this device, where a TV shows the information row instead and a phone shows nothing.
    ownSubtitleFiles: List<ViewerSubtitleFile.Result.Loaded> = emptyList(),
    onSelectOwnSubtitleFile: (ViewerSubtitleFile.Result.Loaded) -> Unit = {},
    onAddSubtitleFile: (() -> Unit)? = null,
    downloadCaptions: DownloadCaptionActions? = null,
    offlineSave: SheetOption? = null,
    seasonCaptions: SeasonCaptionActions? = null,
    /// Pool IO/timing belongs to the player host's source/account/profile lifetime, not a sheet.
    pooledSubtitles: List<SubtitlePoolClient.PooledSubtitle> = emptyList(),
    poolLoadingId: Int? = null,
    onSelectPooledSubtitle: (SubtitlePoolClient.PooledSubtitle) -> Unit = {},
    /// Suspendable scrub preview; the session owns bitmap work and any bounded local-cache read on a
    /// worker dispatcher. Changing the destination cancels the old request before it can reach the UI.
    playbackPicture: PlaybackPicture? = null,
    /// Shared with the host so keyboard shortcuts can open these same sheets and yield to an open sheet.
    controlSheet: PlayerSheetState,
    sourceOptions: PlayerSourceMenu = PlayerSourceMenu.Empty,
    qualityOptions: Lazy<List<Pair<String, StreamSource>>>? = null,
    /// Current-season episodes for the in-player EPISODES sheet (series only). Empty hides the control
    /// (movies, trailers, ad-hoc links). Picking one switches in place via [onSwitchEpisode].
    episodeOptions: List<Episode> = emptyList(),
    browseHost: PlayerBrowseHost? = null,
    miniPlayer: PlayerMini? = null,
    onBrowseEpisode: (Episode) -> Unit = {},
    onBrowseTitle: (com.vortx.android.model.MetaItem) -> Unit = {},
    currentSource: StreamSource? = null,
    queueCount: Int = 0,
    onShowQueue: (() -> Unit)? = null,
    liveChannels: List<LivePlayerChannel> = emptyList(),
    liveHud: LiveHudControls? = null,
    liveRestartLabel: String? = null,
    onLiveRestart: (() -> Unit)? = null,
    onLiveRecording: (() -> Unit)? = null,
    onLiveBackup: (() -> Unit)? = null,
    onLiveChannel: (LivePlayerChannel) -> Unit = {},
    jellyfinProgress: JellyfinProgressChoice? = null,
    jellyfinText: JellyfinTextChoice? = null,
    jellyfinVideo: JellyfinVideoChoice? = null,
    sourceSwitching: Boolean = false,
    episodeSwitchPending: Boolean = false,
    episodeRecoveryPending: Boolean = false,
    sourceSwitchError: String? = null,
    failedEpisode: Episode? = null,
    onRecoveryNext: ((chooseSource: Boolean) -> Unit)? = null,
    onRetryEpisode: () -> Unit = {},
    onFailedEpisodeSources: ((String) -> Unit)? = null,
    onSwitchSource: (StreamSource) -> Unit = {},
    onSwitchEpisode: (Episode) -> Unit = {},
    /// Secondary (dual) subtitle state. [secondarySubtitleAvailable] is mpv-only, so the control is hidden
    /// on the Dolby Vision (ExoPlayer) engine and when fewer than two subtitle tracks exist. When a second
    /// subtitle is active both the primary and secondary tracks read as selected, so the primary sheet
    /// keys its checkmarks off [primarySubtitleId] instead of the per-track flag.
    secondarySubtitleAvailable: Boolean = false,
    primarySubtitleId: Int = -1,
    secondarySubtitleId: Int = -1,
    onSelectSecondarySubtitle: (Int?) -> Unit = {},
    /// Sleep timer state and control. [sleepEndOfEpisodeAvailable] gates the End of episode row (series
    /// only). Off = (null, false); a timed pause = (minutes, false); End of episode = (null, true).
    sleepSelectionMinutes: Int? = null,
    sleepAtEpisodeEnd: Boolean = false,
    sleepEndOfEpisodeAvailable: Boolean = false,
    onSetSleepTimer: (minutes: Int?, atEpisodeEnd: Boolean) -> Unit = { _, _ -> },
    /// In-player engine switch (mpv <-> ExoPlayer). Hidden for torrents / trailers where the switch is not
    /// valid. [enginePreference] is the current tri-state policy; [liveEngineLabel] names the engine live now.
    engineSwitchAvailable: Boolean = false,
    enginePreference: PlayerEngineRouter.Override = PlayerEngineRouter.Override.AUTO,
    liveEngineLabel: String = "",
    onSelectEnginePreference: (PlayerEngineRouter.Override) -> Unit = {},
    /// The guarded snapshot is available only while this mount owns the open Info sheet.
    playbackInfo: () -> List<Pair<String, String>> = { emptyList() },
    playbackMeters: (@Composable () -> Unit)? = null,
    problem: PlaybackProblemUi? = null,
    serverVideoChoices: List<ServerVideoChoice> = emptyList(),
    serverStereoTrack: () -> PlayerTrack? = { null },
    /// Hardware / software decode toggle (mpv-only; hidden on the Dolby Vision player). Software is the
    /// escape hatch for green / garbled frames; Hardware (mediacodec) stays the default.
    hardwareDecodingAvailable: Boolean = false,
    hardwareDecoding: Boolean = true,
    onSetHardwareDecoding: (Boolean) -> Unit = {},
    /// HDR tone-map control (mpv-only; hidden on the Dolby Vision player, whose HDR/DV is hardware). The
    /// chrome persists the mode itself (Apple `stremiox.hdrToneMapMode`) and calls [onApplyHdrToneMap] so the
    /// host re-applies it to the live engine.
    hdrToneMapAvailable: Boolean = false,
    onApplyHdrToneMap: () -> Unit = {},
    /// Opens the "contribute a skip time" editor. Non-null only for a submittable title (an IMDb id, not
    /// live), gated by the host with [com.vortx.android.player.extras.SkipEditPolicy]; null hides the row.
    onSubmitSkipTime: (() -> Unit)? = null,
    serverSkipAction: ServerSkipAction? = null,
    titleSkipMenu: TitleSkipMenu? = null,
    /// TV-ONLY additions (the phone host leaves both at their defaults, so its chrome is byte-for-byte
    /// unchanged). [shareLink] is the raw usable link this stream can be shared as -- a direct/debrid URL, or a
    /// magnet URI rebuilt from a torrent's info-hash -- and, when non-null, adds a "QR for your phone" row to
    /// the Player Settings sheet that opens a full-screen QR (the 10-foot analogue of Apple's in-player
    /// StreamLinkQR). [isTvPlayer], when true, adds a preferred-audio-language picker to the Audio
    /// sheet and a subtitle-language + forced/always policy picker to the Subtitles sheet, both writing through
    /// the SAME [TrackPreferencesStore] the phone Playback Settings and the auto-picker read, so a couch change
    /// moves the same cross-platform keys. The in-player per-track pick (embedded audio/subtitle tracks) is the
    /// shared chrome above and already works on TV; these add the persistent LANGUAGE preference that the phone
    /// edits in Settings, which the TV has no keyboard-driven Settings equivalent for.
    shareLink: String? = null,
    isTvPlayer: Boolean = false,
    keyboardEpisodeShortcutsAvailable: Boolean = false,
    shortcutContext: GamepadContext? = null,
    gamepadHints: List<Pair<String, String>>? = null,
    controlStore: PlayerControlStore = rememberPlayerControlStore(captionSettings.viewer),
    modifier: Modifier = Modifier,
) {
    var openSheet by controlSheet
    val page = controlSheet.page
    val stepBack = {
        controlSheet.back(page) { sheet ->
            when (sheet) {
                ControlSheet.JELLYFIN_VIDEO -> jellyfinVideo?.dismiss()
                ControlSheet.JELLYFIN_TEXT -> jellyfinText?.dismiss()
                ControlSheet.JELLYFIN_PROGRESS -> jellyfinProgress?.dismiss()
                ControlSheet.SUBTITLE_LINE -> subtitleTimingTools.onLineClose()
                ControlSheet.SUBTITLE_EAR -> subtitleTimingTools.onEarClose()
                else -> Unit
            }
        }
    }
    BackHandler(enabled = openSheet != ControlSheet.NONE) { stepBack() }
    // The host replaces controlSheet for each new playback session. An engine or viewer change
    // can also retire this chrome without replacing the host's session.
    DisposableEffect(controlSheet, scrubOwner, controlStore) {
        onDispose { controlSheet.value = ControlSheet.NONE }
    }
    // Session-only source hint, deliberately separate from [trackPrefs]. It reorders release-name metadata in
    // Sources but never writes the user's preferred audio language or selects an engine track. The live engine's
    // [PlayerState.audioTracks] remains the authority once a source mounts.
    var sourceAudioLanguageHint by remember { mutableStateOf<String?>(null) }
    val sourceReading = StreamRanking.reading()
    val sourceChoices by remember(playable, sourceOptions, currentSource, sourceAudioLanguageHint, sourceReading) {
        lazy {
            playerSourceChoices(sourceOptions.manual(sourceAudioLanguageHint), currentSource, reading = sourceReading)
        }
    }
    val qualityChoices by remember(qualityOptions, currentSource) {
        lazy { playerQualityChoices(qualityOptions?.value.orEmpty(), currentSource) }
    }
    val episodeChoices = remember(episodeOptions, playable.mediaRef) {
        playerEpisodeChoices(episodeOptions, playable.mediaRef)
    }
    val progressScope = rememberCoroutineScope()
    val sourcesTitle = stringResource(R.string.player_sources)
    val qualityTitle = stringResource(R.string.player_quality)
    val switchingSource = stringResource(R.string.player_switching_source)
    val switchFailed = stringResource(R.string.player_source_switch_failed)
    // The player opens above a previously focused detail screen. Explicitly park the TV remote on the
    // Back affordance rather than depending on Compose focus search to discover this newly composed layer.
    val tvChromeFocus = remember { FocusRequester() }
    val shortcutFocus = remember { PlayerShortcut.entries.associateWith { FocusRequester() } }
    // Keep quality ranking lazy. Only a prepared menu or an explicit opening of More may read it.
    fun available(action: PlayerShortcut): Boolean = when (action) {
        PlayerShortcut.QUALITY -> (openSheet == ControlSheet.MORE || qualityOptions?.isInitialized() == true) &&
            qualityChoices.size > 1
        PlayerShortcut.EPISODES -> episodeChoices.size > 1 || failedEpisode != null || episodeSwitchPending ||
            browseHost?.vm?.routeType == com.vortx.android.model.MediaType.SERIES
        PlayerShortcut.CHAPTERS -> chapters.isNotEmpty()
        PlayerShortcut.SOURCES -> playable.privateSession == null
        PlayerShortcut.SHARE -> PlayerHandoff.canRouteExternally(playable)
        else -> true
    }
    val editableKeys = controlStore.editable && playable.privateSession == null
    val layout by key(controlStore) { controlStore.layout.collectAsState() }
    val header = layout.toolbar(::available)
    fun activate(action: PlayerShortcut, open: (ControlSheet) -> Unit) {
        controlStore.layout.value.activate(action, openSheet, ::available, {
            episodeControlSheet(browseHost != null, episodeSwitchPending, failedEpisode)
        }, open)
    }
    val tvMoreFocus = remember { FocusRequester() }
    // Capture this before the old button detaches and reports focus loss. A new button alone
    // must never pull the remote away from the transport, More or a different shortcut.
    var focusedShortcut by remember { mutableStateOf<PlayerShortcut?>(null) }
    val lostShortcut = focusedShortcut?.let { it !in header } == true
    LaunchedEffect(header, isTvPlayer, controlsVisible, openSheet) {
        if (lostShortcut && isTvPlayer && controlsVisible && openSheet == ControlSheet.NONE) {
            withFrameNanos { }
            tvMoreFocus.requestFocus()
        }
    }
    val tvPartyFocus = remember { FocusRequester() }.takeIf { partyButton != null || liveHud != null }
    val tvTransportFocus = remember { FocusRequester() }
    if (problem != null) PlaybackProblemSignals(problem, state)
    // An outgoing source can still report its error while the replacement resolves.
    val recoveryProblem = problem?.takeIf {
        it.mode == PlaybackProblemUi.Mode.ACTIVE || (state.hasError || sourceSwitchError != null) &&
            (!sourceSwitching || it.mode == PlaybackProblemUi.Mode.REPORT)
    }
    val problemFocus = remember { FocusRequester() }.takeIf {
        problem != null && !state.hasError && openSheet == ControlSheet.NONE &&
            problem.mode.showsShortcut(controlsVisible)
    }
    // A sheet returns to the control that opened it. This must be per-open rather than a sticky boolean:
    // after a More drill-in closes, a later Sources sheet must return to Sources, not stale More.
    var focusReturnTarget by remember(controlSheet, scrubOwner, controlStore) { mutableStateOf<FocusRequester?>(null) }
    fun openSheetFromControl(sheet: ControlSheet, invoker: FocusRequester) {
        if (controlSheet.page !== page || openSheet != ControlSheet.NONE) return
        focusReturnTarget = invoker
        openSheet = sheet
    }
    fun openMoreSubsheet(sheet: ControlSheet) = controlSheet.openChild(page, sheet)
    val keyboard = LocalInputModeManager.current.inputMode == InputMode.Keyboard
    LaunchedEffect(isTvPlayer, controlsVisible, openSheet) {
        if (isTvPlayer && controlsVisible && openSheet == ControlSheet.NONE) {
            val focusTarget = focusReturnTarget ?: tvChromeFocus
            focusReturnTarget = null
            withFrameNanos { }
            // A title change can retire the invoking Episodes or Chapters button while its sheet is open.
            if (!runCatching { focusTarget.requestFocus() }.getOrDefault(false)) {
                runCatching { tvMoreFocus.requestFocus() }.getOrNull()
            }
        } else if (openSheet == ControlSheet.NONE) {
            val target = focusReturnTarget
            focusReturnTarget = null
            if (keyboard && controlsVisible && target != null) {
                withFrameNanos { }
                runCatching { target.requestFocus() }
            }
        }
    }
    val chaptersTitle = stringResource(R.string.player_chapters)
    val subtitleSettingsTitle = stringResource(R.string.player_subtitle_settings)
    val subtitleTimingStrings = rememberSubtitleTimingStrings()
    val cueFile = if (captionReading != null && captionSettings.personal && playable.privateSession == null &&
        !playable.isLive && !playable.isTrailer && subtitleTiming.externalActive && !state.hasError && !state.hasEnded)
        ownSubtitleFiles.singleOrNull { it.localInput != null && subtitleTiming.isActive(it.subtitleKey) } else null
    val originalChoice = if (subtitleTiming.companionOffsetMs != null && cueFile?.localInput?.encoding != null)
        captionReading?.captionChoice?.invoke() else null
    val captionTranslation = remember(cueFile, captionReading, subtitleTiming.ratio, state.seekLoad, originalChoice) {
        if (captionReading != null && cueFile != null && originalChoice != null)
            CaptionTranslation(cueFile, captionReading, subtitleTiming.ratio, originalChoice) else null
    }
    val captionVoice = rememberCaptionVoice(captionVoiceSource, cueFile, captionReading, subtitleTiming, openSheet,
        playerMuted, playerVolume, speed)
    val subtitleSettingsCopy = SubtitleSettingsCopy(
        timing = stringResource(R.string.subtitle_timing_h_timing),
        style = stringResource(R.string.player_subtitle_style),
        size = stringResource(R.string.player_subtitle_size),
        smaller = stringResource(R.string.player_subtitle_smaller),
        larger = stringResource(R.string.player_subtitle_larger),
        color = stringResource(R.string.player_subtitle_color),
        brightness = stringResource(R.string.player_subtitle_brightness),
        background = stringResource(R.string.player_subtitle_background),
    )

    // TV-only preferred-language state. The store handle is cheap (a SharedPreferences reference) and is only
    // ever read/written from the TV language sheets below, so constructing it unconditionally leaves the phone
    // chrome untouched. [trackPrefs] mirrors the persisted value so the sheets show the current pick and a
    // change round-trips to disk immediately.
    val context = LocalContext.current
    // Bind the callback to the engine, source and seek action that launched it.
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val externalResults = remember(scrubOwner, registry) { ExternalPlayerResults() }
    DisposableEffect(externalResults) { onDispose { externalResults.retire() } }
    val trackStore = remember(context, playable.mountIdentity) {
        TrackPreferencesStore(context.applicationContext, PerformanceMode.isConstrainedDevice(context))
    }
    var trackPrefs by remember(trackStore) { mutableStateOf(trackStore.current) }
    val originalLanguage = remember(playable.mountIdentity, state.audioTracks) {
        playable.originalTrackLanguage(state.audioTracks)
    }
    val activePolicy = if (trackPrefs.regional.appliesToAnime(playable) && trackPrefs.regional.animeFull)
        TrackPreferences.ForcedPolicy.ALWAYS else trackPrefs.forcedPolicy
    val engineChoices = remember { PlayerLaunchPolicy.choices(MpvEngineFactory.isBundled) }

    // The persisted seek-bar style, read once and updatable live by the in-player Seek Bar Style sheet. A
    // change writes Apple's key immediately (so it rides the cross-device settings blob) and redraws the
    // scrubber on the next frame. Mirrors Apple `SeekBarStyle.current`.
    var seekBarStyle by remember { mutableStateOf(SeekBarStyle.current(context)) }

    // The persisted HDR tone-map mode (mpv-only), read once and updated live by its sheet.
    var hdrToneMapMode by remember { mutableStateOf(HdrToneMapSetting.currentMode(context)) }

    // "Keep playing in background" toggle state (device-scoped), shown in the Player Settings sheet.
    var keepPlayingBackground by remember { mutableStateOf(KeepPlayingBackgroundSetting.isEnabled(context)) }

    // "Auto-rotate to landscape" toggle state (phone-only), shown in the Player Settings sheet.
    var autoLandscape by remember { mutableStateOf(AutoLandscapeSetting.isEnabled(context)) }
    // Persist a new preference and apply it to the LIVE engine so the couch pick takes effect now, not just on
    // the next load. The subtitle apply keys off TrackSelector exactly as the auto-picker does (a -1 result is
    // "off"). Audio is left alone when neither the chain nor the English fallback matched (null id).
    fun applyPreferredLanguage(code: String, captions: Boolean) {
        val local = trackStore.canEditPriorities
        val next = trackPrefs.withPreferredLanguage(playable, captions, code, local)
        trackPrefs = next
        if (playable.privateSession == null && local) trackStore.savePriorities(next)
        if (playable.privateSession == null && !local) trackStore.save(next)
        val effective = next.forTitle(playable, false, state.audioTracks).preferences
        val available = state.subtitleTracks.filterNot { it.id == secondarySubtitleId }
        if (captions) {
            TrackSelector.preferredCaption(available, effective)?.let { onSelectSubtitle(it.id) }
        } else {
            TrackSelector.preferredAudioId(state.audioTracks, effective)?.let(onSelectAudio)
        }
    }
    fun selectManualAudioTrack(track: PlayerTrack) {
        // Carry a known variant in the viewer's local priority, never a private or unknown label.
        val code = track.regionalLanguage()?.tag?.takeIf { playbackAudioLanguage(track.lang) != null }
        if (code != null && !playable.isLive && playable.privateSession == null && trackStore.canEditPriorities) {
            val next = trackPrefs.withPreferredLanguage(playable, captions = false, code, local = true)
            trackStore.savePriorities(next)
            trackPrefs = next
        }
        onSelectAudio(track.id)
    }
    fun applySubtitlePreferences(next: TrackPreferences) {
        trackPrefs = next
        if (playable.privateSession == null) trackStore.save(next)
        val (effective, linked) = next.forTitle(playable, trackStore.matchAudioSub, state.audioTracks)
        val available = state.subtitleTracks.filterNot { it.id == secondarySubtitleId }
        onSelectSubtitle(TrackSelector.subtitlePolicyId(state.audioTracks, available, effective, linked))
    }

    Box(modifier = modifier.playerSheetBackKeys(page.takeIf { openSheet != ControlSheet.NONE })) {
        if (captionReading != null && openSheet == ControlSheet.NONE && secondarySubtitleId < 0 &&
            !state.seekPending && subtitleTiming.ear == null) {
            CaptionReadingOverlay(captionReading, subtitleStyle.forOrientation(captionPortrait(isTvPlayer)), isTvPlayer,
                controlsVisible, captionTranslation, subtitleTiming.companionOffsetMs)
        }
        // Title and time use local shadows. Reserve the extra gradient for increased contrast.
        // Gated (with the transport bar below) on [controlsVisible]: this pair is what auto-hides.
        val showTransport = controlsVisible && openSheet != ControlSheet.BROWSE
        if (showTransport) Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.TopCenter)
                .playerHeaderContrast()
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(horizontal = 8.dp, vertical = 8.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                // The header is one bounded remote region. Without this, Compose's geometric search can
                // jump from an icon to a scrubber or a background touch target on wide TV panels.
                modifier = if (isTvPlayer) Modifier.focusGroup() else Modifier,
            ) {
                PlaybackIconButton(
                    onClick = if (openSheet == ControlSheet.NONE) onBack else stepBack,
                    fillAlpha = VortXGlass.navigationFillAlpha,
                    modifier = if (isTvPlayer) {
                        Modifier
                            .focusRequester(tvChromeFocus)
                            .focusProperties {
                                end = header.firstOrNull()?.let(shortcutFocus::getValue) ?: tvMoreFocus
                                down = tvTransportFocus
                            }
                    } else {
                        // Retain the phone modifier graph exactly as it was before the TV-specific edge map.
                        Modifier.focusRequester(tvChromeFocus)
                    },
                ) {
                    GlassIcon(
                        Icons.AutoMirrored.Filled.ArrowBack,
                        contentDescription = stringResource(R.string.player_close_back) +
                            if (playable.privateSession != null) " · " + stringResource(R.string.private_play_end) else "",
                        tint = Color.White,
                    )
                }
                Text(
                    text = playable.title.displayLabel(),
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 16.sp,
                    maxLines = 1,
                    modifier = Modifier
                        .weight(1f)
                        .padding(start = 4.dp),
                )
                // The time of day, when the viewer turned the clock on (PlayerTimeChrome.kt). Not a focus stop.
                PlayerClock()
                header.forEachIndexed { index, action ->
                    key(action) {
                        val requester = shortcutFocus.getValue(action)
                        ChromeIcon(
                            action.icon,
                            stringResource(action.description(isTvPlayer)),
                            modifier = tvHeaderControlModifier(
                                isTvPlayer = isTvPlayer,
                                requester = requester,
                                left = header.getOrNull(index - 1)?.let(shortcutFocus::getValue) ?: tvChromeFocus,
                                right = header.getOrNull(index + 1)?.let(shortcutFocus::getValue) ?: tvMoreFocus,
                                down = tvTransportFocus,
                            ).onFocusChanged {
                                if (it.isFocused) focusedShortcut = action
                                else if (focusedShortcut == action) focusedShortcut = null
                            },
                        ) {
                            activate(action) { target ->
                                onInteraction()
                                openSheetFromControl(target, requester)
                            }
                        }
                    }
                }
                ChromeIcon(
                    Icons.Filled.MoreHoriz,
                    stringResource(R.string.player_controls_more),
                    modifier = tvHeaderControlModifier(
                        isTvPlayer = isTvPlayer,
                        requester = tvMoreFocus,
                        left = header.lastOrNull()?.let(shortcutFocus::getValue) ?: tvChromeFocus,
                        right = tvPartyFocus,
                        down = tvPartyFocus ?: problemFocus ?: tvTransportFocus,
                    ),
                ) {
                    onInteraction()
                    openSheetFromControl(ControlSheet.MORE, tvMoreFocus)
                }
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.weight(1f).padding(start = 8.dp, top = 2.dp)) {
                    if (playable.viaStreamingServer) ChromeBadge("SOURCE", emberAccent)
                    // Keep this exact badge anchor; active formats, not launch hints/panel capability, supply facts.
                    remember(state.metadata) { state.metadata.pills() }
                        .forEach { pill -> PlaybackMetadataPillView(pill, emberAccent) }
                    if (speed != 1.0f) ChromeBadge("${trimSpeed(speed)}x", emberAccent)
                }
                if (tvPartyFocus != null) {
                    val entry = Modifier.focusRequester(tvPartyFocus).focusProperties {
                        if (isTvPlayer) {
                            up = tvMoreFocus
                            start = tvMoreFocus
                            down = problemFocus ?: tvTransportFocus
                        }
                    }
                    if (liveHud != null) {
                        LiveHudButton(entry, liveHud) {
                            if (liveHud.current()) {
                                onInteraction()
                                openSheetFromControl(ControlSheet.LIVE, tvPartyFocus)
                            }
                        }
                    } else partyButton?.invoke(if (isTvPlayer) entry else Modifier)
                }
            }
            creditScenes?.let { scenes ->
                val label = when (scenes) {
                    com.vortx.android.skip.CreditScenes.MID -> R.string.scene_mid_credits
                    com.vortx.android.skip.CreditScenes.POST -> R.string.scene_post_credits
                    com.vortx.android.skip.CreditScenes.BOTH -> R.string.scene_both_credits
                    com.vortx.android.skip.CreditScenes.UNSPECIFIED -> R.string.scene_credits
                }
                Text(stringResource(label), color = Color.White, fontSize = if (isTvPlayer) 15.sp else 13.sp,
                    fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 8.dp, top = 4.dp)
                        .background(Color.Black.copy(alpha = 0.80f), RoundedCornerShape(6.dp))
                        .padding(horizontal = 8.dp, vertical = 4.dp))
            }
        }

        // Bottom transport: play/pause + scrubber, driven entirely by [state] (engine-agnostic).
        if (showTransport) TransportBar(
            scrubOwner = scrubOwner,
            replayScrub = replay?.scrubbing,
            state = state,
            emberAccent = emberAccent,
            onTogglePause = onTogglePause,
            onSeek = onSeek,
            onScrubCommit = { target ->
                val input = replay?.rewindInput
                if (input == null) onSeek(target) else input.manual { onSeek(target) }
            },
            onSeekBy = onSeekBy,
            seekStepMs = seekStepMs,
            backStepMs = backStepMs,
            seekStepSeconds = seekStepSeconds,
            onInteraction = onInteraction,
            scrubSource = playbackPicture?.source,
            seekBarStyle = seekBarStyle,
            chapters = chapters,
            skipBands = skipBands,
            rate = speed,
            isTvPlayer = isTvPlayer,
            tvTransportFocus = tvTransportFocus,
            tvHeaderFocus = tvChromeFocus,
            onBrowse = if (browseHost != null && openSheet == ControlSheet.NONE) ({
                onInteraction()
                openSheetFromControl(ControlSheet.BROWSE, tvTransportFocus)
            }) else null,
            modifier = Modifier
                .fillMaxWidth()
                .captionClearance(onCaptionTransportHeight)
                .align(Alignment.BottomCenter),
        )

        // The subtitle timing notice: drawn whether or not the controls are showing, above the subtitles'
        // usual place and never over the sheets' focus (design 5.10, S1).
        SubtitleTimingNoticePill(
            notice = subtitleTiming.notice,
            serial = subtitleTiming.noticeSerial,
            strings = subtitleTimingStrings,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(top = 72.dp, start = 24.dp, end = 24.dp),
        )

        // A timing tool opens only after the host accepts it. A successful pick or a retired
        // subtitle closes the tool outright. Only the viewer's Back returns to Timing.
        val tool = when {
            subtitleTiming.line != null -> ControlSheet.SUBTITLE_LINE
            subtitleTiming.ear != null -> ControlSheet.SUBTITLE_EAR
            else -> null
        }
        LaunchedEffect(controlSheet, tool) {
            when {
                tool == null -> if (openSheet == ControlSheet.SUBTITLE_LINE || openSheet == ControlSheet.SUBTITLE_EAR) {
                    openSheet = ControlSheet.NONE
                }
                openSheet == ControlSheet.SUBTITLE_SETTINGS -> controlSheet.openChild(page, tool)
                openSheet != tool -> if (tool == ControlSheet.SUBTITLE_LINE) subtitleTimingTools.onLineClose()
                    else subtitleTimingTools.onEarClose()
            }
        }

        // Sync a spoken line at the top of the picture, away from the subtitle area and
        // outside the selection sheets, so the picture and the subtitle stay fully visible.
        SubtitleEarTimingBar(
            bar = subtitleTiming.ear.takeIf { openSheet == ControlSheet.SUBTITLE_EAR },
            emberAccent = emberAccent,
            paused = state.isPaused,
            onPlay = subtitleTimingTools.onEarPlay,
            onPress = subtitleTimingTools.onEarPress,
            onAnswer = subtitleTimingTools.onEarAnswer,
            onClose = stepBack,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(top = 16.dp, start = 24.dp, end = 24.dp),
        )

        // Selection sheets (audio / subtitle / speed) as a bottom overlay panel.
        CompositionLocalProvider(
            LocalPlayerChromeIsTv provides isTvPlayer,
            LocalPlayerSheets provides controlSheet,
            LocalSheetBack provides stepBack,
        ) {
        when (openSheet) {
            ControlSheet.LIVE -> if (liveHud != null) {
                LiveHudPanel(liveHud, isTvPlayer, audioDelayAvailable, state.audioTracks.isNotEmpty(),
                    current = { controlSheet.page === page },
                    close = { onInteraction(); stepBack() },
                    open = { sheet -> onInteraction(); controlSheet.openChild(page, sheet) })
            } else LaunchedEffect(page) { controlSheet.back(page) }
            ControlSheet.SOURCES -> SourceBadgeList(tv = isTvPlayer) { badges ->
                val compact = remember(context) { SourcePreferencesStore(context.applicationContext).compactStreamLabels }
                val candidates = sourceChoices
                val groups = remember(sourceOptions, candidates) { sourceOptions.shownGroups(candidates.map { it.source }) }
                val revision by DebridKeys.credentialRevision.collectAsState()
                val guide = rememberSourceGuide(playable.mountIdentity ?: playable, groups, sourceOptions.prefs,
                    revision, sourceOptions.observations)
                val sourceChoices = remember(guide, candidates) { candidates.filter { guide.accepts(it.source) } }
                val shown = guide.matching(groups)
                ControlSelectionSheet(
                title = sourcesTitle,
                sourceFilter = true,
                options = buildList {
                    // Apple TV parity: Sources starts with the Quality drill-in, then the session-only
                    // release-metadata audio hint, then the matching/re-ranked source rows.
                    add(
                        SheetOption(
                            label = qualityTitle,
                            selected = false,
                            detail = when (qualityChoices.size) {
                                0 -> stringResource(R.string.player_quality_unavailable)
                                1 -> stringResource(R.string.player_quality_only, qualityChoices.first().label)
                                else -> playerCount(R.plurals.player_quality_count, qualityChoices.size)
                            },
                            showChevron = qualityChoices.size > 1,
                            enabled = qualityChoices.any { playerReplacementChoiceEnabled(it.selected, episodeSwitchPending) },
                            dismissOnPick = false,
                            opens = ControlSheet.QUALITY,
                        ),
                    )
                    add(
                        SheetOption(
                            label = "Audio language",
                            selected = sourceAudioLanguageHint != null,
                            detail = sourceAudioLanguageHint?.let(::sourceLanguageLabel)?.plus(" ›") ?: "Auto ›",
                            enabled = true,
                            dismissOnPick = false,
                            opens = ControlSheet.SOURCE_AUDIO,
                        ),
                    )
                    add(SheetOption(guide.button, guide.compatibleOnly,
                        detail = if (guide.showExplanations) stringResource(R.string.source_guide_scope) else "",
                        dismissOnPick = false, onPick = guide.toggle))
                    if (shown == null) {
                        add(SheetOption(stringResource(R.string.source_guide_checking), false, enabled = false, isStatus = true))
                    } else {
                        add(SheetOption(playerCount(R.plurals.player_source_count, sourceChoices.size) + " · " + guide.providers(shown),
                            false, enabled = false, isHeader = true))
                        if (guide.compatibleOnly && sourceChoices.isEmpty()) {
                            add(SheetOption(stringResource(R.string.source_guide_empty), false, enabled = false, isStatus = true))
                        }
                    }
                    if (sourceSwitching) {
                        add(SheetOption(if (episodeSwitchPending) stringResource(R.string.player_episode_switching) else switchingSource,
                            false, enabled = false, isStatus = true))
                    } else if (sourceSwitchError != null) {
                        add(
                            SheetOption(
                                switchFailed,
                                false,
                                enabled = false,
                                isStatus = true,
                                isFailure = true,
                            ),
                        )
                    }
                    if (recoveryProblem != null) add(problemOption(recoveryProblem, quickMark = true))
                    sourceChoices.forEach { choice ->
                        val expanded = !compact
                        val sourceLabel = if (expanded) choice.label else choice.addon ?: "Source"
                        val summary = if (badges) listOfNotNull(choice.addon?.takeUnless { it == sourceLabel },
                            StreamRanking.releaseLabel(choice.source)).joinToString(" · ") else choice.detail
                        add(
                            SheetOption(
                                label = if (choice.source.hasServerDecoders)
                                    sourceLabel + " · " + context.getString(R.string.jf_decoder_hint) else sourceLabel,
                                selected = choice.selected,
                                releaseText = if (expanded) choice.description else "",
                                detail = listOf(summary, guide.explain(choice.source)).filter(String::isNotBlank).joinToString(" · "),
                                sourceFacts = if (badges) ({ choice.facts }) else null,
                                enabled = playerReplacementChoiceEnabled(choice.selected, episodeSwitchPending),
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSwitchSource(choice.source) },
                            ),
                        )
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            }
            ControlSheet.SOURCE_AUDIO -> ControlSelectionSheet(
                title = "Source audio language",
                options = buildList {
                    add(
                        SheetOption(
                            label = "Auto",
                            detail = "Use normal source ranking",
                            selected = sourceAudioLanguageHint == null,
                            isChoice = true,
                            dismissOnPick = false,
                            onPick = {
                                sourceAudioLanguageHint = null
                                stepBack()
                            },
                        ),
                    )
                    TrackPreferences.commonLanguages.forEach { (code, label) ->
                        add(
                            SheetOption(
                                label = label,
                                detail = "Release-name hint",
                                selected = sourceAudioLanguageHint == code,
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = {
                                    sourceAudioLanguageHint = code
                                    stepBack()
                                },
                            ),
                        )
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.QUALITY -> ControlSelectionSheet(
                title = qualityTitle,
                options = buildList {
                    if (!sourceSwitching && !episodeSwitchPending && serverVideoChoices.isNotEmpty()) {
                        add(SheetOption("Other video tracks in this file", false, enabled = false, isHeader = true))
                        for (choice in serverVideoChoices) {
                            add(SheetOption(choice.label, false, detail = choice.detail, onPick = choice.choose))
                        }
                    }
                    if (sourceSwitching) {
                        add(SheetOption(if (episodeSwitchPending) stringResource(R.string.player_episode_switching) else switchingSource,
                            false, enabled = false, isStatus = true))
                    } else if (sourceSwitchError != null) {
                        add(
                            SheetOption(
                                switchFailed,
                                false,
                                enabled = false,
                                isStatus = true,
                                isFailure = true,
                            ),
                        )
                    }
                    if (recoveryProblem != null) add(problemOption(recoveryProblem, quickMark = true))
                    qualityChoices.forEach { choice ->
                        add(
                            SheetOption(
                                label = choice.label,
                                selected = choice.selected,
                                detail = choice.detail,
                                enabled = playerReplacementChoiceEnabled(choice.selected, episodeSwitchPending),
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSwitchSource(choice.source) },
                            ),
                        )
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.BROWSE -> {
                if (browseHost == null || sourceSwitching || state.hasError) {
                    LaunchedEffect(Unit) { if (openSheet == ControlSheet.BROWSE) openSheet = ControlSheet.NONE }
                } else {
                    PlayerBrowserSheet(
                        host = browseHost, playable = playable, tv = isTvPlayer, accent = emberAccent,
                        onEpisode = onBrowseEpisode, onTitle = onBrowseTitle, onBack = stepBack, mini = miniPlayer,
                        dismiss = { if (controlSheet.page === page) openSheet = ControlSheet.NONE },
                    )
                }
            }
            ControlSheet.EPISODES -> {
                // Retry and restricted sessions have only the host's current-season choices.
                val path = remember(playable, episodeChoices) { Any() }
                val season = playable.mediaRef?.season ?: -1
                val visit = rememberEpisodeVisit(path, playable.title, season)
                val shown = (browseHost?.vm?.meta?.collectAsState()?.value as? com.vortx.android.ui.UiState.Success)?.data
                val watched = shown?.takeIf { browseHost.current() }?.watchedVideoIds.orEmpty()
                val navigation = remember(visit, episodeChoices, watched) {
                    EpisodeNavigation(episodeChoices.map { it.episode }, season,
                        protect = HomeDiscoverPreferences(context).spoilerSafe, watched = watched,
                        revealed = setOfNotNull(episodeChoices.singleOrNull { it.selected }?.episode?.id))
                }
                var finding by remember(visit) { mutableStateOf(false) }
                var target by remember(visit, failedEpisode, sourceSwitching) { mutableStateOf<EpisodeMenuTarget?>(null) }
                var order by remember(visit) { mutableStateOf(EpisodeOrder.ASCENDING) }
                val orderedChoices = remember(navigation, order) {
                    val choices = episodeChoices.associateBy { it.episode }
                    navigation.ordered(order).map(choices::getValue)
                }
                val hidden = stringResource(R.string.episode_find_hidden)
                if (finding) EpisodeFinderDialog(navigation, isTvPlayer, onJump = { episode ->
                    if (visit.admits(path, playable.title, season)) target = EpisodeMenuTarget(episode.id)
                }, dismiss = { finding = false }, order = order, onOrder = {
                    if (visit.admits(path, playable.title, season)) order = it
                })
                ControlSelectionSheet(
                    title = stringResource(R.string.player_episodes),
                    options = buildList {
                        if (sourceSwitching) {
                            add(SheetOption(stringResource(R.string.player_episode_switching), false, enabled = false, isStatus = true))
                        } else if (sourceSwitchError != null) {
                            add(SheetOption(stringResource(R.string.player_episode_failed), false, enabled = false, isStatus = true, isFailure = true))
                        }
                        failedEpisode?.let { failed ->
                            add(SheetOption(stringResource(R.string.player_episode_retry, failed.season, failed.episode), false,
                                spokenLabel = stringResource(R.string.player_episode_retry_spoken, failed.season, failed.episode),
                                detail = if (navigation.visible(failed)) failed.title.displayLabel() else hidden,
                                enabled = !sourceSwitching, dismissOnPick = false, onPick = onRetryEpisode))
                            if (onFailedEpisodeSources != null && !sourceSwitching && playable.privateSession == null) {
                                add(SheetOption(stringResource(R.string.episode_end_choose_source), false,
                                    onPick = { onFailedEpisodeSources(failed.id) }))
                            }
                        }
                        if (episodeChoices.size > 1) {
                            add(SheetOption(stringResource(R.string.episode_find), false, showChevron = true,
                                dismissOnPick = false, onPick = { if (visit.admits(path, playable.title, season)) finding = true }))
                        }
                    },
                    episodeMenu = EpisodeMenu(orderedChoices, target) { choice ->
                        val visible = navigation.visible(choice.episode)
                        SheetOption(
                            label = if (visible) stringResource(R.string.player_episode_label,
                                choice.episode.season, choice.episode.episode, choice.episode.title.displayLabel())
                                else stringResource(R.string.player_episode_label, choice.episode.season, choice.episode.episode, hidden),
                            spokenLabel = stringResource(R.string.player_episode_spoken, choice.episode.season,
                                choice.episode.episode, if (visible) choice.episode.title.displayLabel() else hidden),
                            selected = choice.selected,
                            enabled = playerReplacementChoiceEnabled(choice.selected),
                            isChoice = true,
                            dismissOnPick = false,
                            onPick = {
                                if (!finding && visit.admits(path, playable.title, season)) onSwitchEpisode(choice.episode)
                            },
                        )
                    },
                    emberAccent = emberAccent,
                    onDismiss = { openSheet = ControlSheet.NONE },
                )
            }
            ControlSheet.VIDEO -> ControlSelectionSheet(
                title = stringResource(R.string.player_controls_aspect),
                options = VIDEO_SCALE_MODES.map { (mode, label, detail) ->
                    SheetOption(
                        label = label,
                        detail = detail,
                        selected = scaleMode == mode,
                        isChoice = true,
                        dismissOnPick = false,
                        onPick = { onSelectScaleMode(mode) },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.AUDIO -> ControlSelectionSheet(
                title = "Audio",
                options = buildList {
                    val stereo = serverStereoTrack()
                    state.audioTracks.forEach { track ->
                        val detail = context.trackDetail(track, track.selected, trackChoices.audioChoice,
                            inheritedAudio.takeUnless { trackChoices.audio == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION },
                            original = originalLanguage)
                        add(
                            SheetOption(
                                label = trackLabel(track.title, track.lang),
                                detail = if (track == stereo) listOf("Supported stereo", detail)
                                    .filter(String::isNotBlank).joinToString(" · ") else detail,
                                selected = track.selected,
                                isChoice = true,
                                onPick = {
                                    if (track != stereo || serverStereoTrack() == track) selectManualAudioTrack(track)
                                },
                            ),
                        )
                    }
                    if (state.unsupportedAudioTracks) add(SheetOption(context.getString(R.string.track_region_unavailable_audio),
                        false, enabled = false, isHeader = true))
                    if (trackPrefs.regional.appliesToAnime(playable)) add(SheetOption(
                        context.getString(R.string.track_region_anime_active), false, enabled = false, isHeader = true))
                    // TV: the persistent preferred-audio-language pick (phone edits this in Settings).
                    if (isTvPlayer && playable.privateSession == null) {
                        add(
                            SheetOption(
                                label = "Preferred audio language",
                                selected = false,
                                detail = context.trackLanguageName(trackPrefs.preferredLanguage(playable, captions = false)),
                                opens = ControlSheet.AUDIO_LANGUAGE,
                                dismissOnPick = false,
                            ),
                        )
                    }
                    add(
                        SheetOption(
                            label = "Audio Settings",
                            selected = false,
                            opens = ControlSheet.AUDIO_SETTINGS,
                            detail = "›",
                            dismissOnPick = false,
                        ),
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.VOLUME -> VolumeSheet(
                volume = playerVolume,
                ceiling = soundRules.ceiling,
                muted = playerMuted,
                emberAccent = emberAccent,
                onSetVolume = onSetVolume,
                onToggleMute = onToggleMute,
                onDismiss = stepBack,
            )
            ControlSheet.SUBTITLE -> ControlSelectionSheet(
                title = if (gamepadHints == null) "Subtitles" else stringResource(R.string.pad_tracks),
                options = buildList {
                    // When a second subtitle is active, mpv flags BOTH the primary and secondary tracks
                    // `selected`, so the per-track flag can no longer identify the primary: key the primary
                    // checkmarks off the engine's explicit primary id instead. With no second subtitle (the
                    // ordinary case, and always on the Dolby Vision engine) this stays false and the rows
                    // fall back to the `selected` flag exactly as before.
                    val dualActive = secondarySubtitleAvailable && secondarySubtitleId >= 0
                    if (subtitleTiming.externalActive && (trackChoices.automaticAddon ||
                            (trackChoices.poolAttempted && trackChoices.subtitle != DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION))) {
                        add(SheetOption(context.getString(R.string.track_reason_external), false,
                            enabled = false, isHeader = true))
                    }
                    val off = !subtitleTiming.externalActive &&
                        (if (dualActive) primarySubtitleId < 0 else state.subtitleTracks.none { it.selected })
                    add(
                        SheetOption(
                            label = "Off",
                            selected = off,
                            detail = trackChoices.subtitleChoice?.takeIf { off && it.id == TrackSelector.SUBTITLE_OFF }
                                ?.let { context.getString(it.reason) }.orEmpty(),
                            isChoice = true,
                            onPick = { onSelectSubtitle(null) },
                        ),
                    )
                    if (gamepadHints != null) {
                        // Keep Off first. A gamepad reaches audio with one Down even on long subtitle lists.
                        add(SheetOption(context.getString(R.string.pad_audio), false, detail = "›",
                            dismissOnPick = false, opens = ControlSheet.AUDIO))
                    }
                    if (cueFile != null) add(context.cuePreviewOption(cueFile))
                    if (captionTranslation != null) add(SheetOption(context.getString(R.string.caption_translate),
                        captionTranslation.active != null, showChevron = true, dismissOnPick = false,
                        opens = ControlSheet.CAPTION_TRANSLATION))
                    if (!subtitleTiming.externalActive) state.subtitleTracks.singleOrNull {
                        it.selected && (!dualActive || it.id == primarySubtitleId)
                    }?.let { track -> add(context.subtitleInspectionOption(track, subtitleTiming)) }
                    state.subtitleTracks.forEach { track ->
                        val primary = if (dualActive) track.id == primarySubtitleId else track.selected
                        add(
                            SheetOption(
                                label = trackLabel(track.title, track.lang),
                                selected = primary,
                                detail = if (dualActive && track.id == secondarySubtitleId)
                                    context.getString(R.string.track_region_second_active)
                                else context.trackDetail(track, primary, trackChoices.subtitleChoice,
                                    original = originalLanguage, caption = true),
                                enabled = !dualActive || track.id != secondarySubtitleId,
                                isChoice = true,
                                onPick = { onSelectSubtitle(track.id) },
                            ),
                        )
                    }
                    if (state.unsupportedSubtitleTracks) add(SheetOption(
                        context.getString(R.string.track_region_unavailable_subtitle), false, enabled = false, isHeader = true))
                    // Add-on subtitles, after the embedded tracks (Apple lists them the same way):
                    // picking one mounts it on the live engine, after which it also appears above as
                    // a regular (selected) track.
                    // Their rows carry the timing state: selected while the subtitle is on screen and the
                    // "Fits this video" mark once its own check accepted it in this load (design S1, S4).
                    addonSubtitles.forEach { sub ->
                        val key = StreamSubtitleChoices.timingKey(sub)
                        add(
                            SheetOption(
                                label = "${sub.lang} · ${sub.displayTitle}",
                                selected = subtitleTiming.isActive(key),
                                detail = subtitleTiming.fitsBadge(key, subtitleTimingStrings.fitsBadge),
                                isChoice = true,
                                onPick = { onSelectAddonSubtitle(sub) },
                            ),
                        )
                    }
                    pooledSubtitles.forEach { sub ->
                        val key = SubtitleTimingMemory.poolSubtitleKey(sub.id.toString())
                        add(
                            SheetOption(
                                label = "${sub.lang} · Community",
                                selected = subtitleTiming.isActive(key),
                                detail = subtitleTiming.fitsBadge(key, subtitleTimingStrings.fitsBadge),
                                enabled = poolLoadingId == null,
                                isChoice = true,
                                onPick = { onSelectPooledSubtitle(sub) },
                            ),
                        )
                    }
                    // The viewer's own files, then the row that adds one at the end of the list (design S6).
                    ownSubtitleFiles.forEach { file ->
                        add(
                            SheetOption(
                                label = file.title,
                                selected = subtitleTiming.isActive(file.subtitleKey),
                                detail = subtitleTiming.fitsBadge(file.subtitleKey, subtitleTimingStrings.fitsBadge),
                                isChoice = true,
                                onPick = { onSelectOwnSubtitleFile(file) },
                            ),
                        )
                    }
                    seasonCaptions?.let { actions ->
                        actions.open?.let { open ->
                            add(SheetOption(context.getString(R.string.season_caption_use, actions.episode),
                                subtitleTiming.isActive(actions.key), isChoice = true, onPick = open))
                        }
                        add(SheetOption(context.getString(R.string.season_caption_title, actions.season), false,
                            detail = actions.summary, showChevron = true, onPick = actions.manage))
                    }
                    if (downloadCaptions != null) {
                        addDownloadCaptions(context, downloadCaptions, subtitleTiming, controlSheet)
                    }
                    if (onAddSubtitleFile != null) {
                        add(SheetOption(subtitleTimingStrings.addFile, false,
                            detail = context.getString(R.string.subtitle_file_formats), onPick = onAddSubtitleFile))
                    } else if (isTvPlayer) {
                        add(SheetOption(subtitleTimingStrings.ownFilesTv, false, enabled = false, isStatus = true))
                    }
                    if (captionVoice != null) {
                        val active = captionVoice.active
                        if (active == null) add(SheetOption(context.getString(R.string.caption_voice_read), false,
                            detail = context.getString(R.string.caption_voice_summary), showChevron = true,
                            dismissOnPick = false, opens = ControlSheet.CAPTION_VOICE))
                        else add(SheetOption(context.getString(R.string.caption_voice_stop), false,
                            detail = active.locale.displayName, onPick = captionVoice.stop))
                    }
                    if (captionReading != null) {
                        add(SheetOption(context.getString(R.string.reading_title), false, showChevron = true,
                            detail = context.getString(R.string.reading_summary), dismissOnPick = false,
                            opens = ControlSheet.READING))
                    }
                    // Second subtitle (dual tracks for language study): mpv-only, and only when there are at
                    // least two tracks to pick a second from. Hidden on the Dolby Vision engine, where
                    // playback degrades to the single primary subtitle.
                    if (secondarySubtitleAvailable && state.subtitleTracks.size >= 2) {
                        add(
                            SheetOption(
                                label = secondSubtitleLabel(state.subtitleTracks, secondarySubtitleId),
                                selected = false,
                                opens = ControlSheet.SECOND_SUBTITLE,
                                detail = "›",
                                dismissOnPick = false,
                            ),
                        )
                    }
                    if (!secondarySubtitleAvailable) add(SheetOption(
                        context.getString(R.string.track_region_single_caption), false, enabled = false, isHeader = true))
                    // TV: preferred subtitle language + the Off / Forced only / Always on policy.
                    if (isTvPlayer && playable.privateSession == null) {
                        add(
                            SheetOption(
                                label = "Subtitle language & forced",
                                selected = false,
                                detail = activePolicy.label,
                                opens = ControlSheet.SUBTITLE_LANGUAGE,
                                dismissOnPick = false,
                            ),
                        )
                    }
                    if (playable.privateSession == null) add(
                        SheetOption(
                            label = subtitleSettingsTitle,
                            selected = false,
                            opens = ControlSheet.SUBTITLE_SETTINGS,
                            detail = "›",
                            dismissOnPick = false,
                        ),
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.CAPTION_VOICE -> key(page) {
                val original = remember { captionVoice }
                if (original == null || original !== captionVoice) {
                    LaunchedEffect(page) { controlSheet.back(page) }
                } else ControlSelectionSheet(
                    title = stringResource(R.string.caption_voice_read),
                    options = original.voices.map { voice ->
                        SheetOption(voice.locale.displayName, original.active == voice, detail = voice.name,
                            isChoice = true, onPick = { original.choose(voice) })
                    },
                    emberAccent = emberAccent, onDismiss = { openSheet = ControlSheet.NONE },
                )
            }
            ControlSheet.READING -> if (captionReading == null) {
                LaunchedEffect(Unit) { if (openSheet == ControlSheet.READING) openSheet = ControlSheet.NONE }
            } else key(captionReading, controlSheet.page) {
                val menu = readingMenu(captionReading, controlSheet, secondarySubtitleId >= 0, ownSubtitleFiles)
                key(menu.visit) {
                    BackHandler(onBack = menu.close)
                    CompositionLocalProvider(LocalSheetBack provides menu.close) {
                        ControlSelectionSheet(menu.title, menu.rows, emberAccent, onDismiss = menu.close)
                    }
                }
            }
            ControlSheet.SECOND_SUBTITLE -> ControlSelectionSheet(
                title = "Second Subtitle",
                options = buildList {
                    add(
                        SheetOption(
                            label = "Off",
                            selected = secondarySubtitleId < 0,
                            isChoice = true,
                            onPick = { onSelectSecondarySubtitle(null) },
                        ),
                    )
                    // mpv refuses to show one track as both primary and secondary, so exclude the primary.
                    state.subtitleTracks
                        .filter { primarySubtitleId < 0 || it.id != primarySubtitleId }
                        .forEach { track ->
                            add(
                                SheetOption(
                                    label = trackLabel(track.title, track.lang),
                                    selected = track.id == secondarySubtitleId,
                                    detail = context.trackLanguageDetail(track, originalLanguage, caption = true),
                                    isChoice = true,
                                    onPick = { onSelectSecondarySubtitle(track.id) },
                                ),
                            )
                        }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SUBTITLE_SETTINGS -> ControlSelectionSheet(
                title = subtitleSettingsTitle,
                options = subtitleSettingsOptions(
                    timing = subtitleTiming,
                    cuePreview = cueFile?.let { context.cuePreviewOption(it) },
                    strings = subtitleTimingStrings,
                    onTimingRow = { row ->
                        when (row) {
                            SubtitleTimingRow.R_RATIO -> controlSheet.openChild(page, ControlSheet.SUBTITLE_RATIO)
                            else -> onTimingRow(row)
                        }
                    },
                    overrideOption = adjustment?.takeIf { it.sheet == ControlSheet.SUBTITLE_SETTINGS }?.option(),
                    style = subtitleStyle,
                    onChangeStyle = onChangeSubtitleStyle,
                    copy = subtitleSettingsCopy,
                    groups = if (captionSettings.available && playable.privateSession == null)
                        captionGroups(subtitleStyle, captionPortrait(isTvPlayer), captionSettings) else emptyList(),
                    saved = if (playable.privateSession == null)
                        savedCaptionActions(captionSettings, onChangeSubtitleStyle) else emptyList(),
                    limit = stringResource(if (captionSettings.available) R.string.caption_limits else R.string.caption_unavailable),
                    savedTitle = stringResource(R.string.caption_saved),
                    local = stringResource(R.string.caption_local),
                ),
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.CAPTION_TRANSLATION -> key(page) {
                val original = remember { captionTranslation }
                if (original == null || original !== captionTranslation) {
                    LaunchedEffect(page) { controlSheet.back(page) }
                } else ControlSelectionSheet(
                    context.getString(R.string.caption_translate),
                    translationRows(original, controlSheet, secondarySubtitleId >= 0, ownSubtitleFiles) {
                        if (controlSheet.page === page) {
                            onSelectSubtitle(null)
                            controlSheet.back(page)
                        }
                    }, emberAccent, onDismiss = stepBack,
                )
            }
            ControlSheet.CUE_PREVIEW -> key(page) {
                val original = remember { cueFile }
                val viewer = remember { captionReading }
                if (original == null || original !== cueFile || viewer == null || viewer !== captionReading) {
                    LaunchedEffect(page) { controlSheet.back(page) }
                } else CuePreviewSheet(original, viewer, controlSheet, state.positionMs, isTvPlayer, stepBack)
            }
            ControlSheet.SUBTITLE_RATIO -> ControlSelectionSheet(
                title = subtitleTimingStrings.label(SubtitleTimingRow.R_RATIO),
                options = subtitleRatioOptions(subtitleTiming.ratio, subtitleTimingStrings.ratioOff) { ratio ->
                    subtitleTimingTools.onChooseRatio(ratio)
                    stepBack()
                },
                emberAccent = emberAccent,
                onDismiss = stepBack,
            )
            ControlSheet.SUBTITLE_LINE -> subtitleTiming.line?.let { picker ->
                SubtitleLinePickerSheet(
                picker = picker,
                strings = subtitleTimingStrings,
                emberAccent = emberAccent,
                onPause = subtitleTimingTools.onLinePause,
                onPick = subtitleTimingTools.onLinePick,
                onDismiss = stepBack,
                )
            }
            ControlSheet.AUDIO_SETTINGS -> ControlSelectionSheet(
                title = "Audio Settings",
                delayOutput = savedOutputDelay?.shown?.output,
                options = audioSyncOptions(
                    available = audioDelayAvailable,
                    facts = soundFacts,
                    delaySeconds = audioDelaySeconds,
                    savedDelay = savedOutputDelay,
                    outputAvailable = audioOutputModeAvailable,
                    outputMode = audioOutputMode,
                    onAdjust = onAdjustAudioDelay,
                    onSelectOutput = onSelectAudioOutputMode,
                ) + listOfNotNull(adjustment?.takeIf { it.sheet == ControlSheet.AUDIO_SETTINGS }?.option()) +
                    sessionAudioPresetOptions(sessionAudioPreset, onSelectSessionAudioPreset) +
                    nightSoundOptions(nightSession, soundRules, LocalPlayerChromeIsTv.current, onResumeNightSchedule) +
                    savedSoundPresetOptions(savedSoundPreset, onSelectSessionAudioPreset),
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SPEED -> ControlSelectionSheet(
                title = stringResource(R.string.player_controls_speed),
                options = SPEED_PRESETS.map { preset ->
                    SheetOption(
                        label = if (preset == 1.0f) "Normal" else "${trimSpeed(preset)}x",
                        selected = preset == speed,
                        isChoice = true,
                        onPick = { onSetSpeed(preset) },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.CHAPTERS -> ControlSelectionSheet(
                title = chaptersTitle,
                options = chapterOptions(chapters, state.positionMs, onSeek),
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.JELLYFIN_VIDEO -> {
                DisposableEffect(jellyfinVideo) { onDispose { jellyfinVideo?.dismiss() } }
                val close = { jellyfinVideo?.dismiss(); openSheet = ControlSheet.NONE }
                val offer = jellyfinVideo?.offered
                val message = when {
                    jellyfinVideo?.loading == true -> R.string.jf_video_loading
                    offer == null || jellyfinVideo.failed -> R.string.jf_video_unavailable
                    else -> R.string.jf_video_explanation
                }
                ControlSelectionSheet(
                    title = stringResource(R.string.jf_video_title),
                    options = buildList {
                        add(SheetOption(context.getString(R.string.jf_video_keep), false, onPick = close))
                        add(SheetOption(context.getString(message), false, enabled = false, isStatus = true))
                        if (jellyfinVideo != null && offer != null && !jellyfinVideo.loading && !jellyfinVideo.failed) {
                            add(SheetOption(context.getString(R.string.jf_video_confirm), false, dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.JELLYFIN_VIDEO) {
                                    jellyfinVideo.confirm(offer, progressScope) { openSheet = ControlSheet.NONE }
                                }
                            }))
                        }
                    },
                    emberAccent = emberAccent,
                    onDismiss = close,
                )
            }
            ControlSheet.JELLYFIN_TEXT -> {
                DisposableEffect(jellyfinText) { onDispose { jellyfinText?.dismiss() } }
                val tracks = jellyfinText?.preview().orEmpty()
                val close = { jellyfinText?.dismiss(); openSheet = ControlSheet.NONE }
                ControlSelectionSheet(
                    title = stringResource(R.string.jf_text_title),
                    options = buildList {
                        add(SheetOption(context.getString(R.string.jf_text_keep), false, onPick = close))
                        val message = when {
                            jellyfinText?.loading == true -> R.string.jf_text_loading
                            tracks.isEmpty() -> R.string.jf_text_unavailable
                            else -> R.string.jf_text_explanation
                        }
                        add(SheetOption(context.getString(message), false, enabled = false, isStatus = true))
                        if (jellyfinText != null && !jellyfinText.loading) tracks.forEach { track ->
                            val language = track.language?.let { java.util.Locale.forLanguageTag(it).displayLanguage }
                                ?.takeIf { it.isNotBlank() } ?: context.getString(R.string.jf_text_language_unknown)
                            val label = buildList {
                                add(context.getString(R.string.jf_text_track, language, track.index))
                                if (track.forced) add(context.getString(R.string.jf_text_forced))
                                if (track.hearingImpaired) add(context.getString(R.string.jf_text_sdh))
                            }.joinToString(" · ")
                            add(SheetOption(label, false, dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.JELLYFIN_TEXT) {
                                    jellyfinText.choose(progressScope, track) { openSheet = ControlSheet.NONE }
                                }
                            }))
                        }
                    },
                    emberAccent = emberAccent,
                    onDismiss = close,
                )
            }
            ControlSheet.JELLYFIN_PROGRESS -> {
                DisposableEffect(jellyfinProgress) { onDispose { jellyfinProgress?.dismiss() } }
                val viewer = if (jellyfinProgress?.canCompare() == true) personalViewer(ratings = false) else null
                val options = jellyfinProgressOptions(jellyfinProgress, playable.startPositionMs, state.positionMs, progressScope, viewer)
                // A held press cannot turn into a different action when a read inserts a new row.
                androidx.compose.runtime.key(jellyfinProgress, viewer, jellyfinProgress?.preview(), jellyfinProgress?.traktPreview(),
                    options.map { it.label to it.enabled },
                    jellyfinProgress?.preview()?.positionMs?.compareTo(state.positionMs),
                    jellyfinProgress?.traktPreview()?.positionMs?.compareTo(state.positionMs)) {
                    ControlSelectionSheet(
                        title = stringResource(R.string.jf_progress_title),
                        options = options,
                        emberAccent = emberAccent,
                        onDismiss = {
                            jellyfinProgress?.dismiss()
                            openSheet = ControlSheet.NONE
                        },
                    )
                }
            }
            ControlSheet.MORE -> {
                val overflow = layout.more(::available)
                val progressOffer = jellyfinProgress?.takeIf { it.available() }
                val textOffer = jellyfinText?.takeIf { it.available() }
                val conversion = jellyfinVideo?.current()
                val moreOptions = buildList {
                    if (problem != null) add(problemOption(problem))
                    if (offlineSave != null) add(offlineSave)
                    if (jellyfinVideo != null && conversion != null) {
                        add(SheetOption(context.getString(R.string.jf_video_restore), false,
                            detail = context.getString(R.string.jf_video_stop),
                            dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE) {
                                    jellyfinVideo.original(conversion)
                                    openSheet = ControlSheet.NONE
                                }
                            }))
                    } else if (jellyfinVideo?.available() == true) {
                        add(SheetOption(stringResource(R.string.jf_video_title), false, opens = ControlSheet.JELLYFIN_VIDEO,
                            detail = context.getString(R.string.jf_video_target), showChevron = true,
                            dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE && jellyfinVideo.offer() != null)
                                    openMoreSubsheet(ControlSheet.JELLYFIN_VIDEO)
                            }))
                    }
                    if (textOffer != null) {
                        add(SheetOption(stringResource(R.string.jf_text_title), false, opens = ControlSheet.JELLYFIN_TEXT, showChevron = true,
                            detail = stringResource(R.string.jf_text_check), dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE && textOffer.check(progressScope))
                                    openMoreSubsheet(ControlSheet.JELLYFIN_TEXT)
                            }))
                    }
                    if (progressOffer != null) {
                        add(SheetOption(stringResource(R.string.jf_progress_check), false, opens = ControlSheet.JELLYFIN_PROGRESS, showChevron = true,
                            detail = stringResource(R.string.jf_progress_read_only), dismissOnPick = false,
                            onPick = jellyfinProgressPick(controlSheet, progressOffer, progressScope, ::openMoreSubsheet)))
                    }
                    if (playable.isLive) {
                        add(SheetOption(liveRestartLabel ?: "Programme restart unavailable for this source", false,
                            enabled = onLiveRestart != null, dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE) onLiveRestart?.invoke()
                            }))
                    }
                    if (playable.isLive && onLiveRecording != null) {
                        add(SheetOption(stringResource(R.string.record_controls), false, showChevron = true,
                            dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE) {
                                    openSheet = ControlSheet.NONE
                                    onLiveRecording()
                                }
                            }))
                    }
                    if (playable.isLive && onLiveBackup != null) {
                        add(SheetOption(stringResource(R.string.live_backups), false, showChevron = true,
                            dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE) onLiveBackup()
                            }))
                    }
                    liveChannels.forEach { channel ->
                        val title = if (channel.forward) R.string.live_channel_up else R.string.live_channel_down
                        add(SheetOption(stringResource(title), false, detail = channel.name, showChevron = true,
                            dismissOnPick = false, onPick = {
                                if (openSheet == ControlSheet.MORE && playable.isLive) {
                                    openSheet = ControlSheet.NONE
                                    onLiveChannel(channel)
                                }
                            }))
                    }
                    onShowQueue?.let { show ->
                        add(SheetOption(stringResource(R.string.player_queue_title), false, showChevron = true,
                            detail = playerCount(R.plurals.player_queue_count, queueCount),
                            dismissOnPick = false, onPick = { if (openSheet == ControlSheet.MORE) show() }))
                    }
                    if (sceneMenu != null) {
                        add(SheetOption(stringResource(R.string.scene_care_title), false,
                            detail = stringResource(if (sceneMenu.plan.enabled || sceneMenu.plan.mask.isNotEmpty())
                                R.string.scene_care_on else R.string.scene_care_off),
                            showChevron = true, dismissOnPick = false, opens = ControlSheet.SCENE_CARE))
                    }
                    replay?.menu?.let { menu ->
                        add(SheetOption(stringResource(R.string.player_replay_tools), false,
                            detail = menu.range(context), showChevron = true, dismissOnPick = false, opens = ControlSheet.REPLAY,
                            onPick = {
                                if (openSheet == ControlSheet.MORE) openMoreSubsheet(ControlSheet.REPLAY)
                            }))
                    }
                    for (action in overflow) {
                        val detail = when (action) {
                            PlayerShortcut.QUALITY -> playerCount(R.plurals.player_quality_count, qualityChoices.size)
                            PlayerShortcut.EPISODES -> playerCount(R.plurals.player_episode_count, episodeChoices.size)
                            PlayerShortcut.VOLUME -> if (playerMuted || playerVolume <= 0.0) "Muted" else "${playerVolume.roundToInt()}%"
                            PlayerShortcut.INFO -> liveEngineLabel
                            PlayerShortcut.SPEED -> "${trimSpeed(speed)}x"
                            PlayerShortcut.CHAPTERS -> playerCount(R.plurals.player_chapter_count, chapters.size)
                            PlayerShortcut.ASPECT -> videoScaleModeLabel(scaleMode)
                            else -> ""
                        }
                        add(SheetOption(
                            label = stringResource(action.label(isTvPlayer)),
                            selected = false,
                            detail = detail,
                            showChevron = action != PlayerShortcut.VOLUME && action != PlayerShortcut.SPEED &&
                                action != PlayerShortcut.ASPECT,
                            opens = action.sheet,
                            onPick = { activate(action, ::openMoreSubsheet) },
                            dismissOnPick = false,
                        ))
                    }
                    if (miniPlayer != null && browseHost != null) add(SheetOption(
                        stringResource(R.string.mini_player), false, detail = stringResource(R.string.mini_browse),
                        showChevron = true, dismissOnPick = false, onPick = {
                            if (controlSheet.page === page && browseHost.current()) openSheet = ControlSheet.BROWSE
                        },
                    ))
                    onEnterPip?.let { pip -> add(SheetOption(stringResource(R.string.mini_pip), false, onPick = pip)) }
                    onLock?.let { lock -> add(SheetOption("Lock player controls", false, onPick = lock)) }
                    add(SheetOption(stringResource(R.string.player_controls_settings), false, detail = "›",
                        opens = ControlSheet.PLAYER_SETTINGS, dismissOnPick = false,
                        onPick = { openMoreSubsheet(ControlSheet.PLAYER_SETTINGS) }))
                    if (controlStore.editable) add(SheetOption(stringResource(R.string.player_controls_edit), false, showChevron = true,
                        dismissOnPick = false, opens = ControlSheet.EDIT_CONTROLS, onPick = { openMoreSubsheet(ControlSheet.EDIT_CONTROLS) }))
                }
                // Never turn a held Queue/Volume press into a progress read as the first frame arrives.
                androidx.compose.runtime.key(progressOffer, textOffer, overflow, replay?.menu?.owner, sceneMenu?.owner) {
                    ControlSelectionSheet(
                        title = stringResource(R.string.player_controls_more),
                        options = moreOptions,
                        emberAccent = emberAccent,
                        accessory = castButton,
                        onDismiss = { openSheet = ControlSheet.NONE },
                    )
                }
            }
            ControlSheet.SCENE_CARE -> {
                val original = remember { sceneMenu?.owner }
                if (sceneMenu == null || sceneMenu.owner !== original) {
                    LaunchedEffect(Unit) { if (openSheet == ControlSheet.SCENE_CARE) openSheet = ControlSheet.NONE }
                } else SceneCareEditor(sceneMenu, isTvPlayer) {
                    onInteraction()
                    stepBack()
                }
            }
            ControlSheet.REPLAY -> {
                val menu = replay?.menu
                if (menu == null) {
                    LaunchedEffect(Unit) { if (openSheet == ControlSheet.REPLAY) openSheet = ControlSheet.NONE }
                } else androidx.compose.runtime.key(menu.owner, menu.backward, menu.forward, menu.startMs != null,
                    menu.hasCaptions || menu.captionsOnMute, menu.rewind != null) {
                    ControlSelectionSheet(
                        title = stringResource(R.string.player_replay_tools),
                        options = replayOptions(context, menu) { action ->
                            onInteraction()
                            if (menu.pick(action) && action in listOf(ReplayAction.START, ReplayAction.END, ReplayAction.SUBTITLES)) {
                                openSheet = ControlSheet.NONE
                            }
                        },
                        emberAccent = emberAccent,
                        onDismiss = { openSheet = ControlSheet.NONE },
                    )
                }
            }
            ControlSheet.EDIT_CONTROLS -> PlayerControlEditor(isTvPlayer, controlStore, ::available, onBack = stepBack) {
                onInteraction()
                openSheet = ControlSheet.NONE
            }
            ControlSheet.PICTURE_PREVIEWS -> {
                val original = remember { playbackPicture?.visit }
                if (playbackPicture == null || playbackPicture.visit !== original) {
                    LaunchedEffect(Unit) {
                        if (openSheet == ControlSheet.PICTURE_PREVIEWS) openSheet = ControlSheet.NONE
                    }
                } else PictureAndPreviewsSheet(playbackPicture, isTvPlayer) {
                    onInteraction()
                    stepBack()
                }
            }
            ControlSheet.PLAYER_SETTINGS -> ControlSelectionSheet(
                title = stringResource(R.string.player_controls_settings),
                options = buildList {
                    if (gamepadHints != null) {
                        add(SheetOption(context.getString(R.string.pad_hints), false, detail = "›",
                            dismissOnPick = false, opens = ControlSheet.GAMEPAD_SHORTCUTS))
                    }
                    add(
                        SheetOption(
                            label = if (editableKeys) stringResource(R.string.playback_keys_title) else "Keyboard Shortcuts",
                            selected = false,
                            detail = "›",
                            opens = ControlSheet.KEYBOARD_SHORTCUTS,
                            dismissOnPick = false,
                        ),
                    )
                    add(
                        SheetOption(
                            label = stringResource(R.string.player_sleep_timer),
                            selected = false,
                            detail = sleepStatusDetail(sleepSelectionMinutes, sleepAtEpisodeEnd),
                            opens = ControlSheet.SLEEP,
                            dismissOnPick = false,
                        ),
                    )
                    // Decoder toggle is mpv-only: the Dolby Vision player always decodes in hardware, so the
                    // rows are hidden there rather than shown as dead controls.
                    if (hardwareDecodingAvailable) {
                        add(SheetOption("Decoder", false, enabled = false, isHeader = true))
                        add(
                            SheetOption(
                                label = "Hardware",
                                selected = hardwareDecoding,
                                detail = "recommended",
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSetHardwareDecoding(true) },
                            ),
                        )
                        add(
                            SheetOption(
                                label = "Software",
                                selected = !hardwareDecoding,
                                detail = "rescues green or garbled frames",
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSetHardwareDecoding(false) },
                            ),
                        )
                    }
                    if (playable.privateSession == null) add(
                        SheetOption(
                            label = "Keep playing in background",
                            selected = keepPlayingBackground,
                            detail = "Audio continues with the screen off",
                            isChoice = true,
                            dismissOnPick = false,
                            onPick = {
                                keepPlayingBackground = !keepPlayingBackground
                                KeepPlayingBackgroundSetting.setEnabled(context, keepPlayingBackground)
                            },
                        ),
                    )
                    // Phone-only: the TV is always landscape, so the toggle is meaningless there.
                    if (!isTvPlayer) {
                        add(
                            SheetOption(
                                label = "Auto-rotate to landscape",
                                selected = autoLandscape,
                                detail = "Turn to landscape when a video opens",
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = {
                                    autoLandscape = !autoLandscape
                                    AutoLandscapeSetting.setEnabled(context, autoLandscape)
                                },
                            ),
                        )
                    }
                    add(
                        SheetOption(
                            label = stringResource(R.string.playback_info_title),
                            selected = false,
                            detail = "›",
                            opens = ControlSheet.INFO,
                            dismissOnPick = false,
                        ),
                    )
                    titleSkipMenu?.let { menu ->
                        add(SheetOption(context.getString(menu.heading(ControlSheet.TITLE_SKIPS)), false,
                            showChevron = true, dismissOnPick = false, opens = ControlSheet.TITLE_SKIPS))
                    }
                    serverSkipAction?.let { action ->
                        add(SheetOption(context.getString(action.label), selected = false,
                            dismissOnPick = false, onPick = action.onPick))
                    }
                    // Contribute a skip time: only for a submittable title (host-gated on an IMDb id + not
                    // live). Opens the editor overlay the host draws above the chrome.
                    onSubmitSkipTime?.let { submit ->
                        add(
                            SheetOption(
                                label = "Contribute a skip time",
                                selected = false,
                                detail = "›",
                                opens = ControlSheet.SKIP_EDITOR,
                                dismissOnPick = false,
                                onPick = { submit() },
                            ),
                        )
                    }
                    if (playbackPicture != null) add(SheetOption(
                        stringResource(R.string.picture_preview_title), selected = false,
                        showChevron = true, opens = ControlSheet.PICTURE_PREVIEWS, dismissOnPick = false,
                    ))
                    add(
                        SheetOption(
                            label = "Seek Bar Style",
                            selected = false,
                            detail = seekBarStyle.displayName,
                            opens = ControlSheet.SEEK_BAR_STYLE,
                            dismissOnPick = false,
                        ),
                    )
                    // HDR tone mapping is mpv-only: the Dolby Vision player passes HDR through in hardware,
                    // so the row is hidden there rather than shown as a dead control.
                    if (hdrToneMapAvailable) {
                        add(
                            SheetOption(
                                label = "HDR Tone Mapping",
                                selected = false,
                                detail = hdrToneMapMode.label,
                                opens = ControlSheet.HDR_TONE_MAP,
                                dismissOnPick = false,
                            ),
                        )
                    }
                    if (engineSwitchAvailable) {
                        add(
                            SheetOption(
                                label = "Player Engine",
                                selected = false,
                                detail = liveEngineLabel.ifBlank { "›" },
                                opens = ControlSheet.ENGINE,
                                dismissOnPick = false,
                            ),
                        )
                    }
                    // TV: share THIS stream to a phone as a QR (a magnet for a torrent, else the raw URL). The
                    // host only supplies [shareLink] on TV, so the row never appears on the phone chrome.
                    if (shareLink != null) {
                        add(
                            SheetOption(
                                label = if (playable.isTorrent) "Magnet link · QR for your phone" else "Stream link · QR for your phone",
                                selected = false,
                                detail = "›",
                                opens = ControlSheet.SHARE_QR,
                                dismissOnPick = false,
                            ),
                        )
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.TITLE_SKIPS, ControlSheet.TITLE_INTRO, ControlSheet.TITLE_RECAP, ControlSheet.TITLE_CREDITS -> {
                if (titleSkipMenu == null) {
                    LaunchedEffect(page) { if (controlSheet.page === page) openSheet = ControlSheet.NONE }
                } else ControlSelectionSheet(
                    title = context.getString(titleSkipMenu.heading(openSheet)),
                    options = titleSkipMenu.options(openSheet) { id, args -> context.getString(id, *args) },
                    emberAccent = emberAccent,
                    onDismiss = { openSheet = ControlSheet.NONE },
                )
            }
            ControlSheet.SLEEP -> ControlSelectionSheet(
                title = stringResource(R.string.player_sleep_timer),
                options = buildList {
                    add(
                        SheetOption(
                            label = stringResource(R.string.player_sleep_off),
                            selected = sleepSelectionMinutes == null && !sleepAtEpisodeEnd,
                            isChoice = true,
                            dismissOnPick = false,
                            onPick = { onSetSleepTimer(null, false) },
                        ),
                    )
                    SLEEP_TIMER_MINUTES.forEach { minutes ->
                        add(
                            SheetOption(
                                label = playerCount(R.plurals.player_time_duration_minute, minutes),
                                selected = sleepSelectionMinutes == minutes && !sleepAtEpisodeEnd,
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSetSleepTimer(minutes, false) },
                            ),
                        )
                    }
                    // Only meaningful for a series episode: it stops the auto-advance at the end of this one.
                    if (sleepEndOfEpisodeAvailable) {
                        add(
                            SheetOption(
                                label = stringResource(R.string.player_sleep_episode_end),
                                selected = sleepAtEpisodeEnd,
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { onSetSleepTimer(null, true) },
                            ),
                        )
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SEEK_BAR_STYLE -> ControlSelectionSheet(
                title = "Seek Bar Style",
                options = SeekBarStyle.choices.map { candidate ->
                    SheetOption(
                        label = candidate.displayName,
                        selected = seekBarStyle == candidate,
                        isChoice = true,
                        dismissOnPick = false,
                        onPick = {
                            seekBarStyle = candidate
                            SeekBarStyle.setCurrent(context, candidate)
                        },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SHARE -> ControlSelectionSheet(
                title = "Share",
                options = listOf(
                    SheetOption(
                        label = "Share link",
                        selected = false,
                        detail = "Send this stream's link",
                        onPick = { PlayerHandoff.shareStream(context, playable) },
                    ),
                    SheetOption(
                        label = "Open in another player",
                        selected = false,
                        detail = "Hand off to an installed video app",
                        onPick = handoff@{
                            val current = beginExternalHandoff() ?: return@handoff
                            // The add-on subtitle on screen goes along, named as its row here; the player only
                            // receives it in the extras its own documentation names.
                            val chosen = addonSubtitles
                                .firstOrNull { it.streamAttachment == null &&
                                    subtitleTiming.isActive(SubtitleTimingMemory.addonSubtitleKey(it.url)) }
                                ?.let { HandoffSubtitle(it.url, "${it.lang} · ${it.displayTitle}") }
                            PlayerHandoff.openInExternalPlayerForResult(context, playable, state.positionMs, subtitle = chosen) { request ->
                                externalResults.launch(state.durationMs, current, onSeek) { key, deliver ->
                                    val launcher = checkNotNull(registry).register(key, ActivityResultContracts.StartActivityForResult()) { result ->
                                        @Suppress("DEPRECATION")
                                        deliver(result.resultCode == Activity.RESULT_OK) { field -> result.data?.extras?.get(field) }
                                    }
                                    try {
                                        launcher.launch(request)
                                    } catch (failure: RuntimeException) {
                                        launcher.unregister()
                                        throw failure
                                    }
                                    // ActivityResultRegistry removes its in-flight key after dispatch.
                                    // Defer unregister until then so the mapping is also released.
                                    val close: () -> Unit = {
                                        android.os.Handler(android.os.Looper.getMainLooper()).post { launcher.unregister() }
                                    }
                                    close
                                }
                            }
                        },
                    ),
                ),
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.HDR_TONE_MAP -> ControlSelectionSheet(
                title = "HDR Tone Mapping",
                options = HdrToneMapSetting.Mode.entries.map { mode ->
                    SheetOption(
                        label = mode.label,
                        detail = mode.detail,
                        selected = hdrToneMapMode == mode,
                        isChoice = true,
                        dismissOnPick = false,
                        onPick = {
                            hdrToneMapMode = mode
                            HdrToneMapSetting.setMode(context, mode)
                            onApplyHdrToneMap()
                        },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.INFO -> CompositionLocalProvider(LocalGlassOpaque provides true) {
                val rows = playbackInfo()
                var showMeters by remember(page, scrubOwner) { mutableStateOf(false) }
                if (problem?.mode == PlaybackProblemUi.Mode.ACTIVE) {
                    val decoder = remember(rows) { problemDecoder(rows) }
                    LaunchedEffect(problem, decoder) { if (decoder != null) problem.tick(decoder) }
                }
                val server = playable.playbackLease as? com.vortx.android.mediaserver.MediaServerPlayback
                // Navigation only. The regular pickers still require the viewer to choose a row.
                fun review(label: String, sheet: ControlSheet) = SheetOption(label, false, opens = sheet, showChevron = true,
                    dismissOnPick = false, onPick = {
                        if (openSheet == ControlSheet.INFO && server?.active() == true &&
                            playbackInfo().isNotEmpty()) controlSheet.openChild(page, sheet)
                    })
                ControlSelectionSheet(
                    title = stringResource(R.string.playback_info_title),
                    options = buildList {
                        add(SheetOption(stringResource(R.string.playback_info_close), false))
                        if (playbackMeters != null) add(SheetOption(
                            stringResource(if (showMeters) R.string.playback_meter_stop else R.string.playback_meter_start),
                            selected = false, dismissOnPick = false, onPick = { showMeters = !showMeters },
                        ))
                        if (problem != null) add(problemOption(problem))
                        if (server != null && rows.isNotEmpty() && !sourceSwitching) {
                            if (serverVideoChoices.isNotEmpty()) add(review("Video tracks", ControlSheet.QUALITY))
                            if (state.audioTracks.isNotEmpty()) add(review("Audio", ControlSheet.AUDIO))
                            add(review("Subtitles", ControlSheet.SUBTITLE))
                            if (sourceOptions.ranked.any { !playerSourceIsCurrent(it, currentSource) })
                                add(review(sourcesTitle, ControlSheet.SOURCES))
                        }
                    },
                    accessory = {
                        if (showMeters) playbackMeters?.invoke() else PlaybackInfoRows(rows, isTvPlayer)
                    },
                    emberAccent = emberAccent,
                    onDismiss = { openSheet = ControlSheet.NONE },
                )
            }
            ControlSheet.GAMEPAD_SHORTCUTS -> ControlSelectionSheet(
                title = stringResource(R.string.pad_hints),
                options = listOf(
                    SheetOption(stringResource(R.string.pad_hints_back), false, dismissOnPick = false,
                        onPick = stepBack),
                ),
                accessory = {
                    // A remote can scroll to every hint without pretending the instructions are buttons.
                    Column {
                        gamepadHints.orEmpty().forEach { (action, key) ->
                            var focused by remember { mutableStateOf(false) }
                            Text(
                                text = "$key   ·   $action",
                                color = if (focused) emberAccent else Color.White,
                                fontSize = 15.sp,
                                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                                    .onFocusChanged { focused = it.isFocused }.focusable()
                                    .padding(vertical = 12.dp, horizontal = 4.dp),
                            )
                        }
                    }
                },
                emberAccent = emberAccent,
                onDismiss = stepBack,
            )
            ControlSheet.KEYBOARD_SHORTCUTS -> if (editableKeys) {
                PlaybackKeyEditor(isTvPlayer, controlStore, controllerEnabled = gamepadHints != null,
                    pipAvailable = onEnterPip != null, playback = shortcutContext, onDismiss = stepBack)
            } else ControlSelectionSheet(
                title = "Keyboard Shortcuts",
                options = listOf(
                    SheetOption("Back to Player Settings", false, dismissOnPick = false,
                        onPick = stepBack),
                ) + playerKeyboardShortcutHints(isTvPlayer, keyboardEpisodeShortcutsAvailable, onEnterPip != null)
                    .map { (action, keys) -> SheetOption(action, false, detail = keys, enabled = false) },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.ENGINE -> ControlSelectionSheet(
                title = "Player Engine",
                options = engineChoices.map { choice ->
                    SheetOption(
                        label = choice.label,
                        detail = choice.detail,
                        selected = enginePreference == choice.preference,
                        isChoice = true,
                        dismissOnPick = false,
                        onPick = { onSelectEnginePreference(choice.preference) },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.AUDIO_LANGUAGE -> ControlSelectionSheet(
                title = "Preferred audio language",
                options = context.trackLanguageMenu(trackStore.canEditPriorities,
                    trackPrefs.preferredLanguage(playable, captions = false)).map { (code, label) ->
                    SheetOption(
                        label = label,
                        selected = trackPrefs.preferredLanguage(playable, captions = false).equals(code, true),
                        isChoice = true,
                        dismissOnPick = false,
                        onPick = { applyPreferredLanguage(code, captions = false) },
                    )
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SUBTITLE_LANGUAGE -> ControlSelectionSheet(
                title = "Subtitles",
                options = buildList {
                    add(SheetOption("When you have your audio language", false, enabled = false, isHeader = true))
                    TrackPreferences.ForcedPolicy.entries.forEach { policy ->
                        add(
                            SheetOption(
                                label = policy.label,
                                selected = activePolicy == policy,
                                isChoice = true,
                                dismissOnPick = false,
                                onPick = { applySubtitlePreferences(trackPrefs.withSubtitlePolicy(playable, policy)) },
                            ),
                        )
                    }
                    add(SheetOption("Preferred subtitle language", false, enabled = false, isHeader = true))
                    val current = trackPrefs.preferredLanguage(playable, captions = true)
                    context.trackLanguageMenu(trackStore.canEditPriorities, current).forEach { (code, label) ->
                        add(SheetOption(label = label, selected = current.equals(code, true), isChoice = true,
                            dismissOnPick = false, onPick = { applyPreferredLanguage(code, captions = true) }))
                    }
                },
                emberAccent = emberAccent,
                onDismiss = { openSheet = ControlSheet.NONE },
            )
            ControlSheet.SHARE_QR -> shareLink?.let { link ->
                StreamLinkQrOverlay(
                    link = link,
                    title = if (playable.isTorrent) "Magnet link" else "Stream link",
                    onDismiss = stepBack,
                )
            }
            ControlSheet.NONE, ControlSheet.SKIP_EDITOR, ControlSheet.SUBTITLE_EAR -> Unit
        }
        }

        // Buffering / connecting indicator: a centered spinner whenever the engine reports no data
        // flowing -- the initial open (both engines publish isBuffering=true from load until the first
        // frame), an mpv `paused-for-cache` mid-stream stall, an ExoPlayer rebuffer. Before this, an
        // opening stream showed a bare black frame with a Pause glyph and an empty scrubber, which read
        // as a hang. Suppressed under the terminal overlays: an error must show the error, not a spinner.
        // The local torrent can report its current transfer during a rebuffer. Ordinary sources
        // retain the connecting label only before a duration is known.
        if (state.isBuffering && !state.hasError && !state.hasEnded) {
            Column(
                modifier = Modifier.align(Alignment.Center),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                CircularProgressIndicator(color = emberAccent, modifier = Modifier.size(44.dp))
                if (torrentStatus != null || state.durationMs <= 0L) {
                    Text(
                        text = torrentStatus ?: "Connecting...",
                        textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                        color = Color.White.copy(alpha = 0.85f),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium,
                    )
                }
            }
        }

        if (problemFocus != null) {
            PlaybackProblemControls(problem, Modifier.align(Alignment.TopEnd)
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(top = if (controlsVisible) 104.dp else 12.dp, end = 12.dp), problemFocus)
        }

        // Error-to-sources fallback: a failed source lands here instead of a dead black frame.
        if (state.hasError && openSheet != ControlSheet.SOURCES && openSheet != ControlSheet.QUALITY &&
            openSheet != ControlSheet.SOURCE_AUDIO) {
            PlayerErrorOverlay(
                emberAccent = emberAccent,
                isTvPlayer = isTvPlayer,
                privateSession = playable.privateSession != null,
                onRecoveryNext = onRecoveryNext,
                episodeSwitchPending = episodeSwitchPending,
                episodeRecoveryPending = episodeRecoveryPending,
                onRetry = if (sourceOptions.ranked.size > 1) {
                    { openSheet = ControlSheet.SOURCES }
                } else {
                    onErrorRetry
                },
                onBack = onBack,
                onLiveBackup = onLiveBackup,
                detail = errorDetail,
                problem = recoveryProblem,
            )
        }
    }
}

/// The selection sheets the chrome can open.
/// The seek target (ms) for a Previous-chapter press, or null when the playhead is already at the start of
/// the first chapter. Jumps to the START of the CURRENT chapter when more than 3s into it (the universal
/// "prev restarts this chapter first" behaviour), otherwise to the previous chapter's start.
private fun prevChapterTargetMs(chapters: List<PlayerChapter>, positionMs: Long): Long? {
    val starts = chapters.map { it.startMs }.sorted()
    val threshold = positionMs - 3_000L
    return starts.lastOrNull { it <= threshold }
        ?: starts.firstOrNull()?.takeIf { positionMs > it + 500L }
}

/// The seek target (ms) for a Next-chapter press: the first chapter boundary ahead of the playhead, or null
/// when the playhead is already in the last chapter.
private fun nextChapterTargetMs(chapters: List<PlayerChapter>, positionMs: Long): Long? =
    chapters.map { it.startMs }.sorted().firstOrNull { it > positionMs + 500L }

internal fun episodeControlSheet(browser: Boolean, switching: Boolean, failure: Episode?): ControlSheet =
    if (browser && !switching && failure == null) ControlSheet.BROWSE else ControlSheet.EPISODES

internal fun videoScaleModeLabel(mode: VideoScaleMode): String = when (mode) {
    VideoScaleMode.FIT -> "Fit"
    VideoScaleMode.ZOOM -> "Fill"
    VideoScaleMode.STRETCH -> "Stretch"
}

/// Aspect-ratio choices for the VIDEO sheet, mirroring the Apple Aspect Ratio panel
/// (original / fill / stretch): Fit keeps the whole frame, Fill crops to screen, Stretch distorts to fill.
private val VIDEO_SCALE_MODES: List<Triple<VideoScaleMode, String, String>> = listOf(
    Triple(VideoScaleMode.FIT, "Fit", "default"),
    Triple(VideoScaleMode.ZOOM, "Fill", "crop to screen"),
    Triple(VideoScaleMode.STRETCH, "Stretch", "fill, distort"),
)

/// Sleep-timer minute presets, matching the Apple player's set.
private val SLEEP_TIMER_MINUTES: List<Int> = listOf(15, 30, 45, 60, 90)

/// The playback-speed presets offered in the speed sheet.
internal val SPEED_PRESETS = listOf(0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 2.0f)

internal class PlayerAdjustment(val sheet: ControlSheet, val enabled: Boolean, val toggle: () -> Unit)

@Composable
private fun PlayerAdjustment.option(): SheetOption {
    val caption = sheet == ControlSheet.SUBTITLE_SETTINGS
    val label = if (caption) {
        if (enabled) R.string.player_ass_restore else R.string.player_ass_override
    } else {
        if (enabled) R.string.player_gain_restore else R.string.player_gain_boost
    }
    return SheetOption(stringResource(label), enabled,
        detail = stringResource(if (caption) R.string.player_ass_detail else R.string.player_gain_detail),
        dismissOnPick = false, onPick = toggle)
}

// Each explicit jump has its own lifetime, including a repeat after manually scrolling away.
private class EpisodeMenuTarget(val id: String)

private class EpisodeMenu(
    val choices: List<PlayerEpisodeChoice>,
    val target: EpisodeMenuTarget?,
    val option: @Composable (PlayerEpisodeChoice) -> SheetOption,
)

internal enum class DelayRow {
    EARLIER, LATER, RESET, SAVE_PERSONAL, SAVE_SHARED, FORGET_PERSONAL, FORGET_SHARED;

    val adjusts get() = this == EARLIER || this == LATER
}

internal data class SheetOption(
    val label: String,
    val selected: Boolean,
    val detail: String = "",
    val enabled: Boolean = true,
    val isHeader: Boolean = false,
    val isStatus: Boolean = false,
    val isFailure: Boolean = false,
    val isChoice: Boolean = false,
    val dismissOnPick: Boolean = true,
    val sourceFacts: (() -> SourceRowFacts)? = null,
    val releaseText: String? = null,
    val showChevron: Boolean = false,
    val spokenLabel: String? = null,
    // A guarded or asynchronous action can supply its own onPick while retaining this focus key.
    val opens: ControlSheet? = null,
    val isToggle: Boolean = false,
    val delayRow: DelayRow? = null,
    val onPick: (() -> Unit)? = null,
)

private fun ReplayMenu.range(context: android.content.Context): String = when {
    startMs == null -> ""
    endMs == null -> context.getString(R.string.player_replay_first, formatTime(startMs))
    else -> context.getString(R.string.player_replay_range, formatTime(startMs), formatTime(endMs))
}

private fun replayOptions(context: android.content.Context, menu: ReplayMenu, pick: (ReplayAction) -> Unit) =
    buildList {
        fun row(action: ReplayAction, title: Int, detail: String = "", available: Boolean = true, selected: Boolean = false) {
            add(SheetOption(context.getString(title), selected, detail = detail,
                isToggle = action == ReplayAction.REWIND,
                enabled = available && menu.enabled(action), dismissOnPick = false, onPick = { pick(action) }))
        }
        val missing = context.getString(R.string.player_replay_no_track)
        row(ReplayAction.SUBTITLES, R.string.player_replay_subtitles,
            if (menu.hasCaptions) context.getString(R.string.player_replay_about) else missing, menu.hasCaptions)
        row(ReplayAction.START, R.string.player_replay_start, menu.startMs?.let(::formatTime).orEmpty())
        row(ReplayAction.END, R.string.player_replay_end, when {
            menu.endMs != null -> formatTime(menu.endMs)
            menu.startMs == null -> context.getString(R.string.player_replay_start_first)
            !menu.enabled(ReplayAction.END) -> context.getString(R.string.player_replay_wait)
            else -> ""
        })
        if (menu.startMs != null) row(ReplayAction.CLEAR, R.string.player_replay_clear, menu.range(context))
        if (menu.backward) row(ReplayAction.BACKWARD, R.string.player_replay_previous)
        if (menu.forward) row(ReplayAction.FORWARD, R.string.player_replay_next)
        if (menu.hasCaptions || menu.captionsOnMute) row(ReplayAction.MUTE, R.string.player_replay_mute,
            context.getString(R.string.player_replay_viewing), selected = menu.captionsOnMute)
        menu.rewind?.let { enabled ->
            row(ReplayAction.REWIND, R.string.player_replay_rewind,
                context.getString(R.string.player_replay_rewind_detail), selected = enabled)
        }
    }

@Composable
private fun problemOption(problem: PlaybackProblemUi, quickMark: Boolean = false): SheetOption {
    if (quickMark && problem.mode == PlaybackProblemUi.Mode.ACTIVE && problem.marks < PlaybackProblem.MAX_MARKS) {
        val detail = problem.lastMark?.let {
            stringResource(R.string.playback_problem_marked, problem.marks, formatTime(it.toLong()))
        }.orEmpty()
        return SheetOption(stringResource(R.string.playback_problem_add), false, detail = detail,
            dismissOnPick = false, onPick = problem::mark)
    }
    return SheetOption(stringResource(problem.action), false, showChevron = true,
        dismissOnPick = false, onPick = problem::show)
}

private fun MutableList<SheetOption>.addDownloadCaptions(
    context: android.content.Context, actions: DownloadCaptionActions, timing: SubtitleTimingUi,
    sheet: MutableState<ControlSheet>,
) {
    fun pick(action: () -> Unit): () -> Unit = { if (sheet.value == ControlSheet.SUBTITLE && !actions.busy) action() }
    actions.keep?.let { keep ->
        val label = if (actions.saved) R.string.download_caption_replace else R.string.download_caption_keep
        add(SheetOption(context.getString(label), false, detail = context.getString(R.string.download_caption_local),
            enabled = !actions.busy, dismissOnPick = false, onPick = pick(keep)))
    }
    if (actions.saved) {
        add(SheetOption(context.getString(R.string.download_caption_open), timing.isActive(DOWNLOAD_CAPTION_KEY),
            isChoice = true, enabled = !actions.busy, onPick = pick(actions.open)))
        add(SheetOption(context.getString(R.string.download_caption_forget), false, enabled = !actions.busy,
            dismissOnPick = false, onPick = pick(actions.forget)))
    }
}

/** A queued remote or touch click may run after Back but before the row leaves composition. */
internal fun jellyfinProgressPick(sheet: MutableState<ControlSheet>, offer: JellyfinProgressChoice,
    scope: kotlinx.coroutines.CoroutineScope, open: (ControlSheet) -> Unit): () -> Unit = {
    if (sheet.value == ControlSheet.MORE && offer.check(scope)) open(ControlSheet.JELLYFIN_PROGRESS)
}

@Composable
private fun jellyfinProgressOptions(choice: JellyfinProgressChoice?, startMs: Long, positionMs: Long,
                                    scope: kotlinx.coroutines.CoroutineScope,
                                    viewer: com.vortx.android.ui.components.PersonalViewer?): List<SheetOption> {
    val context = LocalContext.current
    val preview = choice?.preview()
    fun date(value: java.time.Instant) = java.time.format.DateTimeFormatter
        .ofLocalizedDate(java.time.format.FormatStyle.MEDIUM).withZone(java.time.ZoneId.systemDefault()).format(value)
    return buildList {
        add(SheetOption(context.getString(R.string.jf_progress_keep), false,
            detail = context.getString(R.string.jf_progress_local, formatTime(positionMs), formatTime(startMs))))
        fun status(label: String, detail: String = "") {
            add(SheetOption(label, false, detail = detail, enabled = false, isStatus = true))
        }
        when {
            choice?.loading == true -> status(context.getString(R.string.jf_progress_loading))
            choice == null || preview == null -> status(context.getString(R.string.jf_progress_unavailable))
            choice.changed -> status(context.getString(R.string.jf_saved_changed), context.getString(R.string.jf_saved_retry))
            choice.comparisonState == JellyfinProgressChoice.Comparison.CHECKING ->
                status(context.getString(R.string.jf_trakt_loading))
            else -> {
                status(context.getString(if (preview.watched) R.string.jf_progress_watched else R.string.jf_progress_unwatched),
                    preview.lastPlayed?.let { context.getString(R.string.jf_progress_last_played, date(it)) }.orEmpty())
                val local = choice.localReview(preview)
                if (local != null && choice.importState != JellyfinProgressChoice.Import.SAVED) {
                    status(context.getString(if (local.watched) R.string.jf_local_watched else R.string.jf_local_unwatched),
                        if (local.positionMs > 0) context.getString(R.string.jf_local_resume, formatTime(local.positionMs)) else "")
                }
                val pause = viewer?.let { choice.traktPreview() }
                if (pause != null) status(context.getString(R.string.jf_trakt_time, formatTime(pause.positionMs)),
                    context.getString(R.string.jf_trakt_pause, date(pause.pausedAt)))
                when (choice.importState) {
                    JellyfinProgressChoice.Import.CONFIRM -> {
                        status(context.getString(R.string.jf_import_detail), context.getString(R.string.jf_import_hold))
                        add(SheetOption(context.getString(R.string.jf_import_confirm), false,
                            detail = context.getString(R.string.jf_import_scope), dismissOnPick = false,
                            onPick = { choice.confirmImport(scope, preview) }))
                        return@buildList
                    }
                    JellyfinProgressChoice.Import.SAVING -> {
                        status(context.getString(R.string.jf_import_saving))
                        return@buildList
                    }
                    JellyfinProgressChoice.Import.SAVED -> status(context.getString(R.string.jf_import_saved),
                        context.getString(R.string.jf_import_hold))
                    JellyfinProgressChoice.Import.UNCONFIRMED -> status(context.getString(R.string.jf_import_changed))
                    JellyfinProgressChoice.Import.OFFER -> if (preview.watched && local?.watched == false) {
                        add(SheetOption(context.getString(R.string.jf_import_review), false, showChevron = true,
                            enabled = choice.comparisonState != JellyfinProgressChoice.Comparison.CHECKING,
                            detail = context.getString(R.string.jf_import_scope), dismissOnPick = false,
                            onPick = { choice.reviewImport(preview) }))
                    }
                }
                fun direction(target: Long) = context.getString(if (target < positionMs) R.string.jf_progress_back
                    else R.string.jf_progress_forward)
                val memory = pause?.let { choice.resumeReview() }
                val saved = memory?.choice
                if (memory != null && saved != null) {
                    val server = saved == ResumeDecision.Source.JELLYFIN
                    val target = if (server) preview.positionMs else pause.positionMs
                    val provider = if (server) "Jellyfin" else "Trakt"
                    if (target != positionMs) {
                        add(SheetOption(context.getString(R.string.jf_saved_resume, provider, formatTime(target)), true,
                            detail = context.getString(R.string.jf_saved_cut, direction(target)),
                            onPick = { choice.chooseSaved(memory, preview, pause, positionMs) }))
                    } else status(context.getString(R.string.jf_saved_at, provider), formatTime(target))
                }
                if (saved != ResumeDecision.Source.JELLYFIN && choice.canSeek(preview, positionMs)) {
                    add(SheetOption(context.getString(R.string.jf_progress_use, formatTime(preview.positionMs)), false,
                        detail = direction(preview.positionMs), onPick = { choice.choose(preview, positionMs) }))
                } else if (saved != ResumeDecision.Source.JELLYFIN && !preview.watched) {
                    status(context.getString(if (preview.positionMs > 0 && preview.positionMs == positionMs)
                        R.string.jf_progress_same else R.string.jf_progress_no_position))
                }
                if (viewer != null) when (choice.comparisonState) {
                    JellyfinProgressChoice.Comparison.OFFER -> if (choice.importState == JellyfinProgressChoice.Import.OFFER) {
                        add(SheetOption(context.getString(R.string.jf_trakt_check), false,
                            detail = context.getString(R.string.jf_saved_probe),
                            dismissOnPick = false, onPick = {
                                choice.compare(scope, preview, viewer.current, viewer::admitted,
                                    NativeProviderAccess.resumeDecisions(viewer.account, viewer.epoch, viewer.profileId),
                                    viewer::resumeAdmitted) { request, current ->
                                    TraktAuth.personalAction(viewer.account, viewer.epoch, request, current)
                                }
                            }))
                    }
                    JellyfinProgressChoice.Comparison.CHECKING -> Unit
                    JellyfinProgressChoice.Comparison.CHECKED -> if (pause == null) {
                        status(context.getString(R.string.jf_trakt_unavailable))
                    } else if (saved != ResumeDecision.Source.TRAKT && pause.positionMs != positionMs) {
                        add(SheetOption(context.getString(R.string.jf_trakt_use, formatTime(pause.positionMs)), false,
                            detail = direction(pause.positionMs), onPick = { choice.chooseTrakt(pause, positionMs) }))
                    }
                }
                if (memory != null) {
                    status(context.getString(R.string.jf_saved_memory), context.getString(R.string.jf_saved_note))
                    if (saved != ResumeDecision.Source.JELLYFIN) {
                        add(SheetOption(context.getString(R.string.jf_saved_server, formatTime(preview.positionMs)), false,
                            dismissOnPick = false, onPick = { choice.resolve(scope, memory, ResumeDecision.Source.JELLYFIN) }))
                    }
                    if (saved != ResumeDecision.Source.TRAKT) {
                        add(SheetOption(context.getString(R.string.jf_saved_trakt, formatTime(pause.positionMs)), false,
                            dismissOnPick = false, onPick = { choice.resolve(scope, memory, ResumeDecision.Source.TRAKT) }))
                    }
                    if (saved != null) add(SheetOption(context.getString(R.string.jf_saved_forget), false, dismissOnPick = false,
                        onPick = { choice.resolve(scope, memory, null) }))
                }
                if (positionMs > 0) add(SheetOption(context.getString(R.string.jf_progress_restart), false,
                    detail = direction(0), onPick = { choice.restart(preview, positionMs) }))
            }
        }
        status(context.getString(R.string.jf_progress_read_only), context.getString(R.string.jf_progress_history))
    }
}

private fun chapterOptions(
    chapters: List<PlayerChapter>,
    positionMs: Long,
    onSeek: (Long) -> Unit,
): List<SheetOption> {
    val ordered = normalizePlayerChapters(chapters)
    val selected = currentChapterIndex(ordered, positionMs)
    return ordered.mapIndexed { index, chapter ->
        SheetOption(
            label = chapter.title,
            selected = index == selected,
            detail = formatTime(chapter.startMs),
            isChoice = true,
            onPick = { onSeek(chapter.startMs) },
        )
    }
}

/** One shared production normalization path for engine markers, chrome rows, and their tests. */
internal fun normalizePlayerChapters(chapters: List<PlayerChapter>): List<PlayerChapter> =
    chapters.sortedBy(PlayerChapter::startMs)

internal fun currentChapterIndex(chapters: List<PlayerChapter>, positionMs: Long): Int =
    chapters.indexOfLast { it.startMs <= positionMs }

/// The Second Subtitle drill-in label, with the current second track's language appended when one is set.
private fun secondSubtitleLabel(tracks: List<PlayerTrack>, secondaryId: Int): String {
    val current = tracks.firstOrNull { it.id == secondaryId } ?: return "Second subtitle"
    val lang = current.lang?.takeIf { it.isNotBlank() } ?: current.title.takeIf { it.isNotBlank() }
    return if (lang != null) "Second subtitle · $lang" else "Second subtitle"
}

/// The Sleep Timer row's right-aligned status shown in the Player Settings sheet.
@Composable
private fun sleepStatusDetail(minutes: Int?, atEpisodeEnd: Boolean): String = when {
    atEpisodeEnd -> stringResource(R.string.player_sleep_episode_end)
    minutes != null -> playerCount(R.plurals.player_time_duration_minute, minutes)
    else -> stringResource(R.string.player_sleep_off)
}

private fun sourceLanguageLabel(code: String): String =
    TrackPreferences.commonLanguages.firstOrNull { it.first == code }?.second ?: code.uppercase()

/// The TV per-stream share overlay: a full-screen QR of [link] (a magnet for a torrent, else the raw stream
/// URL) so a viewer can hand the exact stream to their phone. The 10-foot analogue of Apple's `StreamLinkQR`.
/// D-pad Back and Select both dismiss it. Renders nothing over the video except while open.
@Composable
private fun StreamLinkQrOverlay(link: String, title: String, onDismiss: () -> Unit) {
    val bitmap = remember(link) { qrBitmap(link, 512) }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.94f))
            .clickable(onClick = onDismiss),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(title, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 22.sp)
            if (bitmap != null) {
                Box(
                    modifier = Modifier
                        .clip(RoundedCornerShape(16.dp))
                        .background(Color.White)
                        .padding(20.dp),
                ) {
                    Image(
                        bitmap = bitmap.asImageBitmap(),
                        contentDescription = stringResource(R.string.player_code_description, title),
                        modifier = Modifier.size(360.dp),
                    )
                }
            } else {
                Text(stringResource(R.string.player_code_failed), color = Color.White, fontSize = 14.sp)
            }
            Text(
                text = link,
                color = Color.White.copy(alpha = 0.75f),
                fontSize = 13.sp,
                maxLines = 2,
            )
            Text(
                text = "Scan with your phone to open this stream there · Press Back to dismiss.",
                color = Color.White.copy(alpha = 0.75f),
                fontSize = 13.sp,
            )
        }
    }
}

private data class SubtitleSettingsCopy(
    val timing: String,
    val style: String,
    val size: String,
    val smaller: String,
    val larger: String,
    val color: String,
    val brightness: String,
    val background: String,
)

/// The Timing page (design S1): the status line always says which timing is in effect, then the rows the
/// timing machine offers for this subtitle. A track the player cannot move shows why and offers no rows.
private fun subtitleSettingsOptions(
    overrideOption: SheetOption?,
    timing: SubtitleTimingUi,
    cuePreview: SheetOption?,
    strings: SubtitleTimingStrings,
    onTimingRow: (SubtitleTimingRow) -> Unit,
    style: SubtitleStyle,
    onChangeStyle: (SubtitleStyle) -> Unit,
    copy: SubtitleSettingsCopy,
    groups: List<CaptionGroup>,
    saved: List<CaptionAction>,
    limit: String,
    savedTitle: String,
    local: String,
): List<SheetOption> = buildList {
    add(SheetOption(copy.timing, false, enabled = false, isHeader = true))
    timing.statusRows.forEach { status ->
        add(SheetOption(strings.text(status), false, enabled = false, isStatus = true))
    }
    strings.drift(timing)?.let { add(SheetOption(it, false, enabled = false, isStatus = true)) }
    cuePreview?.let { add(it) }
    timing.rows.forEach { row ->
        val detail = if (row.isStep) formatDelay(timing.handSeconds) else strings.detail(row).orEmpty()
        val opens = when (row) {
            SubtitleTimingRow.R_RATIO -> ControlSheet.SUBTITLE_RATIO
            SubtitleTimingRow.R_LINE -> ControlSheet.SUBTITLE_LINE
            SubtitleTimingRow.R_TAP -> ControlSheet.SUBTITLE_EAR
            else -> null
        }
        add(SheetOption(strings.label(row), false, detail = detail, dismissOnPick = false, opens = opens) { onTimingRow(row) })
    }

    add(SheetOption(copy.style, false, enabled = false, isHeader = true))
    add(SheetOption(limit, false, enabled = false, isStatus = true))
    overrideOption?.let { add(it) }
    if (groups.isEmpty()) return@buildList
    SubtitleStyle.fonts.forEach { (id, label) ->
        add(
            SheetOption(
                label = label,
                selected = style.fontId == id,
                isChoice = true,
                dismissOnPick = false,
                onPick = { onChangeStyle(style.copy(fontId = id)) },
            ),
        )
    }

    add(SheetOption(copy.size, false, enabled = false, isHeader = true))
    SubtitleStyle.sizes.forEach { (id, label) ->
        add(
            SheetOption(
                label = label,
                selected = style.sizeId == id,
                isChoice = true,
                dismissOnPick = false,
                onPick = { onChangeStyle(style.copy(sizeId = id)) },
            ),
        )
    }
    val scalePercent = "${(style.sizeScale * 100).roundToInt()}%"
    add(
        SheetOption(
            label = copy.smaller,
            selected = false,
            detail = scalePercent,
            enabled = style.sizeScale > SubtitleStyle.SIZE_SCALE_RANGE.start,
            dismissOnPick = false,
            onPick = { onChangeStyle(style.copy(sizeScale = style.sizeScale - SubtitleStyle.SIZE_SCALE_STEP)) },
        ),
    )
    add(
        SheetOption(
            label = copy.larger,
            selected = false,
            detail = scalePercent,
            enabled = style.sizeScale < SubtitleStyle.SIZE_SCALE_RANGE.endInclusive,
            dismissOnPick = false,
            onPick = { onChangeStyle(style.copy(sizeScale = style.sizeScale + SubtitleStyle.SIZE_SCALE_STEP)) },
        ),
    )

    add(SheetOption(copy.color, false, enabled = false, isHeader = true))
    SubtitleStyle.colors.forEach { (id, label) ->
        add(
            SheetOption(
                label = label,
                selected = style.colorId == id && style.adjustments.ink == CaptionInk.ORIGINAL,
                isChoice = true,
                dismissOnPick = false,
                onPick = { onChangeStyle(style.withBaseColor(id)) },
            ),
        )
    }

    add(SheetOption(copy.brightness, false, enabled = false, isHeader = true))
    SubtitleStyle.brightnessLevels.forEach { level ->
        add(
            SheetOption(
                label = level.label,
                selected = style.brightnessId == level.id,
                isChoice = true,
                dismissOnPick = false,
                onPick = { onChangeStyle(style.copy(brightnessId = level.id)) },
            ),
        )
    }

    add(SheetOption(copy.background, false, enabled = false, isHeader = true))
    SubtitleStyle.backgrounds.forEach { (id, label) ->
        add(
            SheetOption(
                label = label,
                selected = style.backgroundId == id,
                isChoice = true,
                dismissOnPick = false,
                onPick = { onChangeStyle(style.copy(backgroundId = id)) },
            ),
        )
    }
    groups.forEach { group ->
        add(SheetOption(group.title, false, enabled = false, isHeader = true))
        group.choices.forEach { choice ->
            add(SheetOption(choice.title, choice.selected, isChoice = true, dismissOnPick = false) {
                onChangeStyle(choice.next)
            })
        }
    }
    add(SheetOption(savedTitle, false, enabled = false, isHeader = true))
    add(SheetOption(local, false, enabled = false, isStatus = true))
    saved.forEach { action ->
        add(SheetOption(action.title, action.selected, dismissOnPick = false, onPick = action.run))
    }
}

@Composable
private fun sessionAudioPresetOptions(
    state: SessionAudioPresetState,
    onSelect: (SessionAudioPreset) -> Unit,
): List<SheetOption> = buildList {
    add(SheetOption(stringResource(R.string.player_audio_preset_title), false, enabled = false, isHeader = true))
    val reason = when (state.availability) {
        SessionAudioPresetAvailability.FILTER_UNAVAILABLE, SessionAudioPresetAvailability.PCM_UNAVAILABLE -> null
        SessionAudioPresetAvailability.UNSUPPORTED, SessionAudioPresetAvailability.NOT_READY -> R.string.player_audio_preset_not_ready
        SessionAudioPresetAvailability.PASSTHROUGH -> R.string.player_audio_preset_passthrough
        SessionAudioPresetAvailability.SAFETY_UNAVAILABLE -> R.string.player_audio_preset_safety_unavailable
        SessionAudioPresetAvailability.UNKNOWN -> R.string.player_audio_preset_unknown
        SessionAudioPresetAvailability.READY -> null
    }
    val notice = when (state.notice) {
        SessionAudioPresetNotice.REJECTED_RESTORED -> R.string.player_audio_preset_restored
        SessionAudioPresetNotice.UNKNOWN -> R.string.player_audio_preset_unknown
        SessionAudioPresetNotice.UNAVAILABLE -> reason ?: R.string.player_audio_preset_safety_unavailable
        SessionAudioPresetNotice.NONE -> reason
    }
    if (state.availability == SessionAudioPresetAvailability.FILTER_UNAVAILABLE) {
        add(SheetOption(stringResource(R.string.sound_filters_missing), false, enabled = false, isHeader = true))
    } else if (state.availability == SessionAudioPresetAvailability.PCM_UNAVAILABLE) {
        add(SheetOption(stringResource(R.string.sound_needs_pcm), false, enabled = false, isHeader = true))
    } else if (state.outputScope != null) {
        add(SheetOption(stringResource(R.string.sound_player_reset), false, enabled = false, isHeader = true))
    } else if (notice != null) add(SheetOption(stringResource(notice), false, enabled = false, isHeader = true))
    SessionAudioPreset.entries.forEach { preset ->
        if (!state.canSelect(preset)) return@forEach
        val label = preset.labelResource()
        val detail = when (preset) {
            SessionAudioPreset.NORMAL -> R.string.player_audio_preset_normal_detail
            SessionAudioPreset.DIALOGUE -> R.string.player_audio_preset_dialogue_detail
            SessionAudioPreset.NIGHT -> R.string.player_audio_preset_night_detail
        }
        add(SheetOption(stringResource(label), state.selected == preset,
            detail = stringResource(detail), enabled = state.canSelect(preset), isChoice = true,
            dismissOnPick = false, onPick = { onSelect(preset) }))
    }
}

private fun SessionAudioPreset.labelResource() = when (this) {
    SessionAudioPreset.NORMAL -> R.string.player_audio_preset_normal
    SessionAudioPreset.DIALOGUE -> R.string.player_audio_preset_dialogue
    SessionAudioPreset.NIGHT -> R.string.player_audio_preset_night
}

@Composable
private fun savedSoundPresetOptions(
    slot: SavedSoundPreset?,
    onSelect: (SessionAudioPreset) -> Unit,
): List<SheetOption> {
    if (slot == null) return emptyList()
    // Each successful pick disables its own row. TV returns focus to the invoking control.
    val isTvPlayer = LocalPlayerChromeIsTv.current
    val saved = slot.saved
    val savedName = saved?.let { stringResource(it.labelResource()) }
    val saveName = stringResource(slot.selected.labelResource())
    return listOf(
        SheetOption(stringResource(R.string.player_save_sound_preset, saveName), false,
            detail = stringResource(R.string.player_saved_sound_detail), enabled = saved != slot.selected,
            dismissOnPick = isTvPlayer, onPick = { slot.save() }),
        SheetOption(if (savedName == null) stringResource(R.string.player_no_saved_sound_preset)
            else stringResource(R.string.player_use_saved_sound_preset, savedName), saved == slot.selected,
            isStatus = true, enabled = saved != null && saved != slot.selected,
            dismissOnPick = isTvPlayer, onPick = { slot.recall(onSelect) }),
        SheetOption(stringResource(R.string.player_clear_saved_sound_preset), false,
            enabled = saved != null, dismissOnPick = isTvPlayer, onPick = { slot.clear() }),
    )
}

@Composable
private fun audioSyncOptions(
    available: Boolean,
    facts: SoundPanelFacts,
    delaySeconds: Double,
    savedDelay: SavedOutputDelay?,
    outputAvailable: Boolean,
    outputMode: AudioOutputMode,
    onAdjust: (Double) -> Unit,
    onSelectOutput: (AudioOutputMode) -> Unit,
): List<SheetOption> = buildList {
    if (available) {
        val now = "Requested ${formatDelay(delaySeconds)}"
        add(SheetOption("Sync", false, enabled = false, isHeader = true))
        add(SheetOption("Player delay · ${facts.delayLabel}", false, enabled = false, isStatus = true))
        add(SheetOption("Earlier  -0.1s", false, detail = now, dismissOnPick = false,
            delayRow = DelayRow.EARLIER) { onAdjust(-0.1) })
        add(SheetOption("Later  +0.1s", false, detail = now, dismissOnPick = false,
            delayRow = DelayRow.LATER) { onAdjust(0.1) })
        if (delaySeconds != 0.0) {
            add(SheetOption("Reset sync", false, dismissOnPick = false,
                delayRow = DelayRow.RESET) { onAdjust(-delaySeconds) })
        }
        if (savedDelay != null) {
            val shown = savedDelay.shown
            val output = stringResource(if (shown.output?.key == "speaker") R.string.playback_info_speakers
                else R.string.player_delay_bluetooth)
            val note = stringResource(R.string.player_delay_output_detail, output)
            for (shared in listOf(false, true)) {
                val scope = stringResource(if (shared) R.string.player_delay_all else R.string.player_delay_mine)
                val saved = if (shared) shown.saved.shared else shown.saved.personal
                if (shown.saveValue(shared) != null) add(SheetOption(
                    stringResource(R.string.player_delay_save, formatDelay(shown.seconds), scope), false,
                    detail = note, dismissOnPick = false,
                    delayRow = if (shared) DelayRow.SAVE_SHARED else DelayRow.SAVE_PERSONAL,
                    onPick = { savedDelay.save(shared) }))
                if (saved != null) add(SheetOption(
                    stringResource(R.string.player_delay_forget, formatDelay(saved / 1000.0), scope), false,
                    dismissOnPick = false,
                    delayRow = if (shared) DelayRow.FORGET_SHARED else DelayRow.FORGET_PERSONAL,
                    onPick = { savedDelay.clear(shared) }))
            }
        }
    } else {
        add(
            SheetOption(
                label = "Audio delay is unavailable on Media3",
                selected = false,
                enabled = false,
                isHeader = true,
            ),
        )
    }
    val outputModes = visibleAudioOutputModes(outputAvailable)
    add(SheetOption(facts.requestLabel(outputAvailable, outputMode), false, enabled = false, isHeader = true,
        detail = if (outputAvailable) "" else "Saved preference · ${outputMode.label}"))
    val path = soundPath(facts.output)
    val explanation = when (path) {
        SoundPath.ENCODED -> R.string.sound_player_encoded
        SoundPath.DECODED -> R.string.sound_player_pcm
        SoundPath.UNKNOWN -> R.string.sound_player_unknown
    }
    val format = facts.output?.formatLabel?.takeIf { path == SoundPath.ENCODED }?.let { " · $it" }.orEmpty()
    add(SheetOption("Player output · ${facts.outputLabel}$format", false, enabled = false, isStatus = true,
        detail = stringResource(explanation)))
    add(SheetOption("Expected Android route · ${facts.routeLabel}", false, enabled = false, isStatus = true))
    val routeTitle = stringResource(R.string.player_active_android_route)
    add(SheetOption("$routeTitle · ${facts.activeRouteLabel}", false, enabled = false, isStatus = true,
        detail = stringResource(if (facts.output?.activeRoute == null) R.string.player_active_route_unavailable
            else R.string.player_active_route_scope)))
    if (outputModes.isNotEmpty()) {
        outputModes.forEach { mode ->
            add(
                SheetOption(
                    label = mode.label,
                    selected = mode == outputMode,
                    onPick = { onSelectOutput(mode) },
                    detail = when (mode) {
                        AudioOutputMode.AUTO -> "Let the player choose for this device."
                        AudioOutputMode.STEREO -> "Request a stereo downmix."
                        AudioOutputMode.SURROUND -> "Request multichannel PCM where supported."
                        AudioOutputMode.PASSTHROUGH -> "Request encoded audio on compatible devices."
                    },
                    isChoice = true,
                    dismissOnPick = false,
                ),
            )
        }
    }
}

internal fun visibleAudioOutputModes(available: Boolean): List<AudioOutputMode> =
    if (available) AudioOutputMode.entries else emptyList()

private fun formatDelay(seconds: Double): String = "%+.1fs".format(java.util.Locale.ROOT, seconds)

/** The frame rate list: "Off", then every table ratio, the one in effect marked. */
private fun subtitleRatioOptions(current: SubtitleFrameRatio?, off: String, onChoose: (SubtitleFrameRatio?) -> Unit): List<SheetOption> =
    listOf<SubtitleFrameRatio?>(null).plus(SubtitleFrameRatio.entries).map { ratio ->
        SheetOption(
            label = ratio?.label ?: off,
            selected = ratio == current,
            isChoice = true,
            dismissOnPick = false,
            onPick = { onChoose(ratio) },
        )
    }

/** A line's start in the picker: m:ss, or h:mm:ss from an hour. */
private fun lineClock(ms: Long): String {
    val total = (ms / 1000L).coerceAtLeast(0L)
    val hours = total / 3600
    val minutes = total / 60 % 60
    val seconds = total % 60
    return if (hours > 0) "%d:%02d:%02d".format(java.util.Locale.ROOT, hours, minutes, seconds)
    else "%d:%02d".format(java.util.Locale.ROOT, minutes, seconds)
}

/**
 * "Match a line I heard" (design S3): the active subtitle's lines around the paused position, the nearest
 * focused, in a lazy list. Opened while playing it shows the prompt and one focused Pause control and no list,
 * and nothing covers the picture until the viewer pauses. A search box over the lines lists only those holding
 * the words typed, whatever their case, accents and punctuation (SubtitleLineSearch), and keeps the viewer's
 * line in focus while it matches.
 */
@Composable
private fun SubtitleLinePickerSheet(
    picker: SubtitleLinePickerUi,
    strings: SubtitleTimingStrings,
    emberAccent: Color,
    onPause: () -> Unit,
    onPick: (Int) -> Unit,
    onDismiss: () -> Unit,
) {
    val isTvPlayer = LocalPlayerChromeIsTv.current
    // The words searched for; they stay through a rotation while the sheet is open.
    var query by rememberSaveable { mutableStateOf("") }
    // Back empties a search first, then closes the sheet.
    BackHandler { if (query.isNotEmpty()) query = "" else onDismiss() }
    val waiting = picker.waiting
    val lines = picker.lines
    // The viewer's own line: the nearest at the pause, then whichever line the remote last moved to. A search
    // that hides it focuses the match nearest to it, and clearing the search returns to it.
    var selected by remember(picker.focusIndex) { mutableStateOf(picker.focusIndex) }
    val rows = remember(picker, query, selected) { picker.rows(query, selected) }
    val focus = remember { FocusRequester() }
    // Left from any line is the search box, so a remote is one press from it however long the list is.
    val searchFocus = remember { FocusRequester() }
    val listState = rememberLazyListState()
    LaunchedEffect(waiting, lines.size, picker.focusIndex) {
        if (!waiting && rows.shown.isNotEmpty()) listState.scrollToItem(rows.focusPosition)
        withFrameNanos { }
        runCatching { focus.requestFocus() }
    }
    // Each new search brings its best match into view.
    LaunchedEffect(query) {
        if (rows.shown.isNotEmpty()) listState.scrollToItem(rows.focusPosition)
    }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(if (!waiting && rememberGlassOpaque()) Color.Black.copy(alpha = 0.4f) else Color.Transparent)
            .clickable(onClick = onDismiss),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .heightIn(max = 560.dp)
                .vortxPlayerPanel(RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp))
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(horizontal = 16.dp, vertical = 12.dp)
                .then(tvOverlayFocusTrapModifier(isTvPlayer)),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(text = strings.lineTitle, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp,
                modifier = Modifier.padding(bottom = 4.dp))
            if (waiting) {
                Text(text = strings.linePrompt, color = Color.White.copy(alpha = .94f), fontSize = 14.sp)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .focusRequester(focus)
                        .clickable(role = Role.Button, onClick = onPause)
                        .heightIn(min = 48.dp)
                        .padding(vertical = 10.dp, horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(text = strings.linePause, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
                }
            } else {
                // Search moves to the best match, so a remote goes from the words straight to the line.
                OutlinedTextField(
                    value = query,
                    onValueChange = { query = it },
                    label = { Text(text = strings.lineSearch) },
                    leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
                    trailingIcon = if (query.isEmpty()) null else {
                        {
                            IconButton(onClick = { query = "" }) {
                                Icon(Icons.Filled.Clear, contentDescription = strings.lineSearchClear)
                            }
                        }
                    },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        imeAction = ImeAction.Search,
                    ),
                    keyboardActions = KeyboardActions(onSearch = { runCatching { focus.requestFocus() } }),
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedTextColor = Color.White,
                        unfocusedTextColor = Color.White,
                        focusedBorderColor = emberAccent,
                        unfocusedBorderColor = Color.White.copy(alpha = 0.35f),
                        focusedLabelColor = Color.White,
                        unfocusedLabelColor = Color.White.copy(alpha = .94f),
                        focusedLeadingIconColor = Color.White.copy(alpha = .94f),
                        unfocusedLeadingIconColor = Color.White.copy(alpha = .94f),
                        focusedTrailingIconColor = Color.White,
                        unfocusedTrailingIconColor = Color.White.copy(alpha = .94f),
                        cursorColor = emberAccent,
                    ),
                    modifier = Modifier.fillMaxWidth().focusRequester(searchFocus),
                )
                // Present while the lines are listed, so TalkBack says "No lines match your search" as it appears.
                Box(modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite }) {
                    if (rows.findsNothing) {
                        Text(text = strings.lineNoMatch, color = Color.White.copy(alpha = .94f), fontSize = 14.sp,
                            modifier = Modifier.padding(vertical = 10.dp, horizontal = 4.dp))
                    }
                }
                LazyColumn(state = listState, modifier = Modifier.fillMaxWidth()) {
                    itemsIndexed(rows.shown, key = { _, line -> line.index }) { position, line ->
                        val best = line.index == rows.focus
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(8.dp))
                                .then(if (position == rows.focusPosition) Modifier.focusRequester(focus) else Modifier)
                                .focusProperties { left = searchFocus }
                                .onFocusChanged { if (it.isFocused) selected = line.index }
                                .semantics { this.selected = best }
                                .clickable(role = Role.Button) { onPick(line.index) }
                                .heightIn(min = 48.dp)
                                .padding(vertical = 8.dp, horizontal = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(text = lineClock(line.shownStartMs), color = Color.White.copy(alpha = .94f), fontSize = 13.sp,
                                modifier = Modifier.width(72.dp))
                            Text(text = line.text.replace('\n', ' '), color = Color.White, fontSize = 15.sp, maxLines = 2,
                                modifier = Modifier.weight(1f))
                        }
                    }
                }
            }
        }
    }
}

/** The player's sheet is in its own focus window while a dropped or picked file is awaiting a choice. */
@Composable
internal fun rememberSubtitleFileImport(
    session: PlayerPlaybackSessionKey,
    engine: PlayerEngine,
    isTvPlayer: Boolean,
    emberAccent: Color,
): SubtitleFileImport {
    // Match the launcher’s lifetime. A restored activity must drain any old result without
    // restoring the document, player ownership or pending choices.
    val slot = rememberSaveable(saver = Saver<SubtitleFileImport.PickerSlot, Boolean>(
        save = { it.busy }, restore = { SubtitleFileImport.PickerSlot(it) },
    )) { SubtitleFileImport.PickerSlot() }
    val imports = remember(session, engine) { SubtitleFileImport(slot) }
    DisposableEffect(imports) { onDispose { imports.clear() } }
    key(imports) { SubtitleFileTrackPicker(imports, isTvPlayer, emberAccent) }
    return imports
}

@Composable
private fun SubtitleFileTrackPicker(imports: SubtitleFileImport, isTvPlayer: Boolean, emberAccent: Color) {
    val pending by imports.pending.collectAsState()
    val prompt = pending ?: return
    val dismiss = { imports.answer(prompt, null) }
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        CompositionLocalProvider(LocalPlayerChromeIsTv provides isTvPlayer) {
            val cancel = stringResource(android.R.string.cancel)
            ControlSelectionSheet(
                title = stringResource(R.string.subtitle_sami_choose_track),
                options = prompt.tracks.map { track ->
                    SheetOption(track.title, false, isChoice = true, dismissOnPick = false,
                        onPick = { imports.answer(prompt, track) })
                } + SheetOption(cancel, false, dismissOnPick = false, onPick = dismiss),
                emberAccent = emberAccent,
                onDismiss = dismiss,
            )
        }
    }
}

@Composable
internal fun SeasonCaptionSheet(
    title: String, options: List<SheetOption>, tv: Boolean, accent: Color, dismiss: () -> Unit, owner: Any = title,
) {
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        CompositionLocalProvider(LocalPlayerChromeIsTv provides tv) {
            key(owner) {
                Box(Modifier.playerSheetBackKeys(owner, dismiss)) {
                    ControlSelectionSheet(title, options, accent, onDismiss = dismiss)
                }
            }
        }
    }
}

/// A bottom selection panel (scrim + card of rows). Deliberately a lightweight custom overlay rather than
/// a ModalBottomSheet: it renders over full-screen video, needs no experimental sheet-state plumbing, and
/// the scrim tap dismisses. The picked row invokes its action and closes the sheet.
@Composable
private fun ControlSelectionSheet(
    title: String,
    options: List<SheetOption>,
    emberAccent: Color,
    accessory: (@Composable () -> Unit)? = null,
    episodeMenu: EpisodeMenu? = null,
    sourceFilter: Boolean = false,
    delayOutput: DelayOutput? = null,
    onDismiss: () -> Unit,
) {
    val isTvPlayer = LocalPlayerChromeIsTv.current
    val sheets = LocalPlayerSheets.current
    val back = LocalSheetBack.current
    val page = sheets?.page
    val restore = page?.restore?.let { if (it == ControlSheet.BROWSE) ControlSheet.EPISODES else it }
    val returning = if (restore == null) -1 else options.indexOfFirst { it.enabled && it.opens == restore }
    val firstHeader = if (returning >= 0) returning else options.indexOfFirst(SheetOption::enabled)
    val tvDelay = isTvPlayer && options.any { it.delayRow == DelayRow.LATER }
    val firstOptionFocus = remember(title) { FocusRequester() }
    val laterFocus = if (tvDelay) remember(title) { FocusRequester() } else null
    val focusedDelay = if (tvDelay) remember(title) { mutableStateOf<DelayRow?>(null) } else null
    fun focusLater() {
        if (laterFocus != null && !runCatching { laterFocus.requestFocus() }.getOrDefault(false)) {
            runCatching { firstOptionFocus.requestFocus() }
        }
    }
    fun pick(option: SheetOption) {
        if (sheets != null && sheets.page !== page) return
        // Save can become Forget in the same slot. Move before the list changes.
        if (tvDelay && option.delayRow?.adjusts == false) focusLater()
        val action = option.onPick
        if (action != null) action()
        else if (sheets != null && page != null && option.opens != null) sheets.openChild(page, option.opens)
        if (sheets != null && sheets.page !== page) return
        if (option.dismissOnPick) onDismiss()
    }
    val firstEnabledIndex = episodeMenu?.let {
        remember(it.choices, it.target, options.size, firstHeader) {
            episodeMenuFocusIndex(it.choices, it.target?.id, options.size, firstHeader)
        }
    } ?: firstHeader
    val styledSources = sourceFilter || options.any { it.releaseText != null }
    val sourceScroll = if (styledSources) rememberLazyListState() else null
    val filterFocused = remember(title) { mutableStateOf(false) }
    val lazyOptions = styledSources || episodeMenu != null
    val episodeScroll = if (episodeMenu != null) rememberLazyListState() else null
    val sheetShape = RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp)
    val errorBacking = if (options.any { it.isFailure }) {
        Modifier.background(VortXGlass.scrimColor.copy(alpha = .86f), sheetShape)
    } else Modifier
    if (tvDelay) {
        LaunchedEffect(title, firstEnabledIndex) {
            withFrameNanos { }
            runCatching { firstOptionFocus.requestFocus() }
        }
        val rows = options.mapNotNull { it.delayRow }
        LaunchedEffect(delayOutput, rows) {
            val focused = focusedDelay?.value
            if (focused != null && !focused.adjusts) focusLater()
        }
    } else key(episodeMenu?.target) {
        LaunchedEffect(title, firstEnabledIndex, options.size) {
            if (episodeMenu?.target != null && firstEnabledIndex >= options.size) {
                episodeScroll?.scrollToItem(firstEnabledIndex - options.size)
            }
            withFrameNanos { }
            if (!sourceFilter || !filterFocused.value) runCatching { firstOptionFocus.requestFocus() }
        }
    }
    // A clickable parent merges the sheet heading into the scrim. Keep the outside touch
    // target separate so the header arrow belongs to the visible sheet and Back pops one level.
    val outsideTap by rememberUpdatedState(if (page?.parent != null && back != null) back else onDismiss)
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(if (rememberGlassOpaque()) Color.Black.copy(alpha = 0.4f) else Color.Transparent),
    ) {
        Spacer(Modifier.matchParentSize().pointerInput(page) { detectTapGestures { outsideTap() } })
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .heightIn(max = 560.dp)
                .then(errorBacking)
                .then(if (sourceFilter) Modifier.onFocusChanged { filterFocused.value = it.hasFocus } else Modifier)
                .then(if (lazyOptions) Modifier else Modifier.verticalScroll(rememberScrollState()))
                .vortxPlayerPanel(sheetShape)
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(horizontal = 16.dp, vertical = 12.dp)
                // Sheets are modal D-pad regions: their rows must exhaust locally before focus can
                // search the still-composed player chrome beneath the scrim.
                // A focus group only groups traversal. The TV-only exit cancellation is what stops a
                // D-pad edge from falling through the translucent scrim into live player controls.
                .then(tvOverlayFocusTrapModifier(isTvPlayer)),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            val raisedText = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow)
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (back != null && page?.parent != null) {
                    IconButton(onClick = back) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.player_close_back), tint = Color.White)
                    }
                }
                Text(text = title, style = raisedText, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp,
                    modifier = Modifier.padding(bottom = 4.dp))
            }
            if (options.isEmpty() && episodeMenu?.choices.isNullOrEmpty()) {
                Text(text = "None available", style = raisedText, color = Color.White, fontSize = 14.sp, modifier = Modifier.padding(vertical = 8.dp))
            }
            val optionRow: @Composable (Int, SheetOption) -> Unit = { index, option ->
                // Compact sources carry an empty release. Submenus and notices carry null.
                val sourceRow = option.releaseText != null
                val selection = if (option.selected) {
                    VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha, emberAccent)
                } else null
                val labelStyle = if (selection != null) LocalTextStyle.current else raisedText
                val detailInk = selection?.ink ?: Color.White.copy(alpha = .94f)
                var focused by remember { mutableStateOf(false) }
                val shape = RoundedCornerShape(8.dp)
                val face = if (sourceRow) {
                    val card = playerSourceCard(VortXTheme.colors, rememberGlassOpaque(), selection, focused)
                    val corners = VortXTheme.shapes.control
                    Modifier.padding(top = 4.dp)
                        .vortxShadow(VortXGlass.Shadow.disc, corners)
                        .clip(corners).background(card.fill)
                        .border(card.width, card.edge, corners)
                } else if (selection != null || styledSources || focused) {
                    Modifier.vortxGlass(shape, highlight = .28f, shadow = VortXGlass.Shadow.disc,
                        activeFill = if (focused) Color.White else null,
                        fill = selection?.fill ?: VortXTheme.colors.artworkFill(
                            if (styledSources) VortXGlass.sourceFillAlpha else VortXGlass.playerControlFillAlpha,
                        ))
                } else Modifier.clip(shape)
                val paging = if (sourceRow && isTvPlayer && sourceScroll != null) {
                    val scope = rememberCoroutineScope()
                    Modifier.onPreviewKeyEvent { event ->
                        if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                        val down = when (event.key) {
                            Key.DirectionDown -> true
                            Key.DirectionUp -> false
                            else -> return@onPreviewKeyEvent false
                        }
                        val layout = sourceScroll.layoutInfo
                        val item = layout.visibleItemsInfo.firstOrNull { it.index == index }
                            ?: return@onPreviewKeyEvent false
                        val step = playerSourcePage(item.offset - layout.viewportStartOffset, item.size,
                            layout.viewportEndOffset - layout.viewportStartOffset, down)
                        if (step == 0) return@onPreviewKeyEvent false
                        scope.launch { sourceScroll.scrollBy(step.toFloat()) }
                        true
                    }
                } else Modifier
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .onFocusChanged {
                            focused = it.isFocused
                            if (it.isFocused) focusedDelay?.value = option.delayRow
                        }
                        .then(face)
                        .then(paging)
                        .then(
                            when {
                                index == firstEnabledIndex -> Modifier.focusRequester(firstOptionFocus)
                                option.delayRow == DelayRow.LATER && laterFocus != null -> Modifier.focusRequester(laterFocus)
                                else -> Modifier
                            },
                        )
                        .then(
                            if (option.isStatus) {
                                Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                            } else {
                                Modifier
                            },
                        )
                        .then(
                            if (option.enabled && option.isToggle) {
                                Modifier.toggleable(value = option.selected, role = Role.Switch) { pick(option) }
                            } else if (option.enabled && option.isChoice) {
                                Modifier.selectable(
                                    selected = option.selected,
                                    role = Role.RadioButton,
                                ) {
                                    pick(option)
                                }
                            } else if (option.enabled) {
                                Modifier.clickable(role = Role.Button) {
                                    pick(option)
                                }
                            } else if (sourceRow) {
                                Modifier.disabledPlayerSource(option.selected, isTvPlayer)
                            } else if (episodeMenu != null && index == firstEnabledIndex && option.selected) {
                                Modifier.focusable()
                            } else {
                                Modifier
                            },
                        )
                        .heightIn(min = 48.dp)
                        .padding(vertical = 10.dp, horizontal = if (sourceRow) 14.dp else 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(if (sourceRow) 8.dp else 0.dp),
                ) {
                    val longDetail = option.detail.length > 24 || (option.releaseText != null && option.detail.isNotEmpty())
                    Column(modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(if (sourceRow) 4.dp else 0.dp)) {
                        Text(
                            text = option.label,
                            modifier = option.spokenLabel?.let { spoken ->
                                Modifier.clearAndSetSemantics { contentDescription = spoken }
                            } ?: Modifier,
                            style = labelStyle,
                            color = when {
                                selection != null -> selection.ink
                                option.enabled || option.isHeader || option.isFailure -> Color.White
                                else -> Color.White.copy(alpha = 0.65f)
                            },
                            fontWeight = when {
                                sourceRow || option.selected || option.isHeader || option.isFailure -> FontWeight.SemiBold
                                else -> FontWeight.Normal
                            },
                            fontSize = if (sourceRow && isTvPlayer) 17.sp else if (option.isHeader) 13.sp else 15.sp,
                        )
                        if (longDetail) {
                            Text(
                                text = option.detail,
                                style = labelStyle,
                                color = detailInk,
                                fontSize = if (sourceRow && isTvPlayer) 14.sp else 12.sp,
                                maxLines = if (option.releaseText == null && !option.isToggle) 2 else Int.MAX_VALUE,
                            )
                        }
                        option.sourceFacts?.let { read ->
                            val art = LocalBadgeArt.current
                            if (art == null) Spacer(Modifier.height(28.dp)) else SourceFactBadges(art, read())
                        }
                        option.releaseText?.takeIf(String::isNotBlank)?.let { release ->
                            Text(
                                text = release, style = labelStyle, color = detailInk,
                                fontSize = if (isTvPlayer) 15.sp else 13.sp,
                                modifier = Modifier.fillMaxWidth(),
                            )
                        }
                    }
                    if (option.detail.isNotEmpty() && !longDetail) {
                        Text(text = option.detail, style = labelStyle, color = detailInk, fontSize = 13.sp)
                    }
                    if (option.showChevron) {
                        Text(" ›", style = labelStyle, color = detailInk, fontSize = 13.sp,
                            modifier = Modifier.clearAndSetSemantics { })
                    }
                    if (option.isToggle) {
                        Text(stringResource(if (option.selected) R.string.caption_on else R.string.caption_off),
                            color = detailInk, style = labelStyle, fontWeight = FontWeight.SemiBold, fontSize = 14.sp,
                            modifier = Modifier.padding(start = 12.dp).clearAndSetSemantics { })
                    } else if (option.selected) {
                        Icon(
                            imageVector = Icons.Filled.Check,
                            contentDescription = stringResource(R.string.player_current_selection),
                            tint = selection?.ink ?: Color.White,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }
            }
            if (episodeMenu != null && episodeScroll != null) {
                // A long season must never scroll the retry and find actions out of reach.
                options.forEachIndexed { index, option -> optionRow(index, option) }
                LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state = episodeScroll,
                    verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    itemsIndexed(episodeMenu.choices) { index, choice ->
                        optionRow(options.size + index, episodeMenu.option(choice))
                    }
                }
            } else if (sourceScroll != null) {
                // Only mounted entries read their optional badges. Each pick still owns its
                // original source directly, including before another row has ever been composed.
                LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state = sourceScroll,
                    verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    itemsIndexed(options) { index, option -> optionRow(index, option) }
                }
            } else if (tvDelay) {
                options.forEachIndexed { index, option ->
                    key(option.delayRow ?: index) { optionRow(index, option) }
                }
            } else {
                options.forEachIndexed { index, option -> optionRow(index, option) }
            }
            // Source switching deliberately disables every action while the replacement mounts. A TV still
            // needs a real focus target in that interval, otherwise focus falls through to the video beneath.
            if (isTvPlayer && firstEnabledIndex < 0) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .focusRequester(firstOptionFocus)
                        .then(tvOverlayFocusExitModifier(isTvPlayer))
                        .clickable(role = Role.Button, onClick = onDismiss)
                        .heightIn(min = 48.dp)
                        .padding(vertical = 10.dp, horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "Close",
                        color = Color.White,
                        fontSize = 15.sp,
                        modifier = Modifier.weight(1f),
                    )
                }
            }
            // Cast is supplied as a host-owned composable because it owns discovery and connection state.
            // Keeping that slot in More preserves its self-hiding availability contract without returning it
            // to the constrained top row.
            accessory?.let { content ->
                Box(modifier = Modifier.fillMaxWidth()) { content() }
            }
        }
    }
}

/// Player volume, mute and, on touch devices, a window brightness control. Both sliders adjust
/// the same values as the gestures on the bare picture.
@Composable
private fun VolumeSheet(
    volume: Double,
    ceiling: Int,
    muted: Boolean,
    emberAccent: Color,
    onSetVolume: (Double) -> Unit,
    onToggleMute: () -> Unit,
    onDismiss: () -> Unit,
) {
    val isTvPlayer = LocalPlayerChromeIsTv.current
    // Unlike a phone touch target, a TV remote needs an explicit entry point when the overlay appears.
    // Start on the labeled mute control rather than relying on focus search to discover the slider.
    val muteFocus = remember { FocusRequester() }
    LaunchedEffect(isTvPlayer) {
        if (isTvPlayer) {
            withFrameNanos { }
            runCatching { muteFocus.requestFocus() }
        }
    }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(if (rememberGlassOpaque()) Color.Black.copy(alpha = 0.4f) else Color.Transparent)
            .clickable(onClick = onDismiss),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .vortxPlayerPanel(RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp))
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .then(if (isTvPlayer) Modifier else Modifier.verticalScroll(rememberScrollState()))
                .padding(horizontal = 16.dp, vertical = 12.dp)
                .then(tvOverlayFocusTrapModifier(isTvPlayer)),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            PlayerLevelControls(volume, muted, emberAccent, isTvPlayer, onSetVolume, onToggleMute, muteFocus, ceiling)
        }
    }
}

@Composable
internal fun PlayerLevelControls(
    volume: Double,
    muted: Boolean,
    emberAccent: Color,
    isTvPlayer: Boolean,
    onSetVolume: (Double) -> Unit,
    onToggleMute: () -> Unit,
    muteFocus: FocusRequester,
    ceiling: Int = 100,
) {
    Text(if (ceiling < 100) stringResource(R.string.sound_ceiling, ceiling) else "Volume", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp)
    PlayerLevelSlider(
        label = "Player volume",
        level = PlayerLevel.VOLUME,
        icon = if (muted || volume <= 0.0) Icons.AutoMirrored.Filled.VolumeOff else Icons.AutoMirrored.Filled.VolumeUp,
        fraction = (volume / 100.0).toFloat().coerceIn(0f, ceiling / 100f),
        maximum = ceiling / 100f,
        muted = muted,
        emberAccent = emberAccent,
        isTvPlayer = isTvPlayer,
        onChange = { onSetVolume(it * 100.0) },
    )
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(8.dp))
            .focusRequester(muteFocus)
            .then(tvOverlayFocusExitModifier(isTvPlayer))
            .clickable(role = Role.Button, onClick = onToggleMute)
            .heightIn(min = 48.dp)
            .padding(vertical = 10.dp, horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = if (muted) "Unmute" else "Mute",
            color = Color.White,
            fontWeight = if (muted) FontWeight.SemiBold else FontWeight.Normal,
            fontSize = 15.sp,
            modifier = Modifier.weight(1f),
        )
        if (muted) {
            Icon(
                imageVector = Icons.Filled.Check,
                contentDescription = null,
                tint = Color.White,
                modifier = Modifier.size(20.dp),
            )
        }
    }
    if (!isTvPlayer) {
        val activity = LocalContext.current.findActivity() ?: return
        var unavailable by remember(activity) { mutableStateOf(false) }
        TextButton(
            onClick = {
                val audio = runCatching { activity.getSystemService(AudioManager::class.java) }.getOrNull()
                unavailable = audio == null || !showSystemMediaVolume({ audio.isVolumeFixed }, audio::adjustStreamVolume)
            },
            modifier = Modifier.heightIn(min = 48.dp),
        ) { Text(stringResource(R.string.player_system_media_volume), color = Color.White) }
        if (unavailable) {
            Text(stringResource(R.string.player_system_media_unavailable), color = Color.White,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        }
        var brightness by remember(activity) { mutableStateOf(windowBrightnessFraction(activity)) }
        Text("Brightness", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp)
        PlayerLevelSlider(
            label = "Screen brightness",
            level = PlayerLevel.BRIGHTNESS,
            icon = Icons.Filled.BrightnessMedium,
            fraction = brightness,
            muted = false,
            emberAccent = emberAccent,
            isTvPlayer = false,
            onChange = {
                setWindowBrightnessFraction(activity, it)
                brightness = windowBrightnessFraction(activity)
            },
        )
        TextButton(
            onClick = {
                clearWindowBrightness(activity)
                brightness = windowBrightnessFraction(activity)
            },
            modifier = Modifier.heightIn(min = 48.dp),
        ) {
            Text("Use device brightness", color = Color.White)
        }
    }
}

@Composable
private fun PlayerLevelSlider(
    label: String,
    level: PlayerLevel,
    icon: ImageVector,
    fraction: Float,
    maximum: Float = 1f,
    muted: Boolean,
    emberAccent: Color,
    isTvPlayer: Boolean,
    onChange: (Float) -> Unit,
) {
    if (!fraction.isFinite()) return
    val percentage = "${(fraction * 100).roundToInt()}%"
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val lower = level.step(fraction, increase = false)
    val raise = level.step(fraction, increase = true)?.coerceAtMost(maximum)?.takeIf { it > fraction }
    val decrease = stringResource(if (level == PlayerLevel.VOLUME) R.string.player_volume_decrease
        else R.string.player_brightness_decrease)
    val increase = stringResource(if (level == PlayerLevel.VOLUME) R.string.player_volume_increase
        else R.string.player_brightness_increase)
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(imageVector = icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(28.dp))
        if (!isTvPlayer) {
            IconButton(onClick = { lower?.let(onChange) }, enabled = lower != null, modifier = Modifier.size(48.dp)) {
                Icon(Icons.Filled.Remove, contentDescription = decrease)
            }
        }
        Slider(
            value = fraction,
            valueRange = 0f..maximum,
            onValueChange = { if (it.isFinite()) onChange(it.coerceIn(0f, maximum)) },
            colors = SliderDefaults.colors(thumbColor = emberAccent, activeTrackColor = emberAccent),
            modifier = Modifier
                .weight(1f)
                .semantics(mergeDescendants = true) {
                    contentDescription = label
                    stateDescription = if (muted) "Muted, $percentage" else percentage
                    customActions = buildList {
                        if (lower != null) add(CustomAccessibilityAction(decrease) {
                            onChange(lower)
                            true
                        })
                        if (raise != null) add(CustomAccessibilityAction(increase) {
                            onChange(raise)
                            true
                        })
                    }
                }
                .heightIn(min = 48.dp)
                .padding(horizontal = 12.dp)
                .onPreviewKeyEvent { event ->
                    if (!isTvPlayer || (event.key != Key.DirectionLeft && event.key != Key.DirectionRight)) {
                        return@onPreviewKeyEvent false
                    }
                    if (event.type == KeyEventType.KeyDown) {
                        level.remoteStep(fraction, right = event.key == Key.DirectionRight, rtl = rtl)
                            ?.coerceAtMost(maximum)?.takeIf { it != fraction }?.let(onChange)
                    }
                    true
                }
                .then(tvOverlayFocusExitModifier(isTvPlayer)),
        )
        if (!isTvPlayer) {
            IconButton(onClick = { raise?.let(onChange) }, enabled = raise != null, modifier = Modifier.size(48.dp)) {
                Icon(Icons.Filled.Add, contentDescription = increase)
            }
        }
        Text(
            text = percentage,
            color = Color.White,
            fontSize = 13.sp,
            modifier = Modifier.clearAndSetSemantics { }.width(44.dp),
        )
    }
}

@Composable
private fun RecoveryEpisodeAction(label: String, tv: Boolean, modifier: Modifier = Modifier, onClick: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(8.dp)
    Text(label, color = Color.White, fontWeight = FontWeight.SemiBold,
        modifier = modifier.vortxGlass(shape = shape,
            fillAlpha = VortXGlass.navigationFillAlpha, shadow = VortXGlass.Shadow.disc)
            .then(tvOverlayFocusExitModifier(tv))
            .then(if (focused) Modifier.border(2.dp, Color.White, shape) else Modifier)
            .onFocusChanged { focused = it.isFocused }
            .clickable(onClick = onClick).heightIn(min = 48.dp)
            .padding(horizontal = 16.dp, vertical = 12.dp))
}

/// The error fallback overlay: a centered message + a "Choose another source" action that returns to the
/// ranked source list, plus a plain back. Shown when [PlayerState.hasError] is set.
@Composable
private fun PlayerErrorOverlay(
    privateSession: Boolean,
    emberAccent: Color,
    isTvPlayer: Boolean,
    onRetry: () -> Unit,
    onBack: () -> Unit,
    onRecoveryNext: ((chooseSource: Boolean) -> Unit)?,
    episodeSwitchPending: Boolean,
    episodeRecoveryPending: Boolean,
    onLiveBackup: (() -> Unit)?,
    detail: String? = null,
    problem: PlaybackProblemUi? = null,
) {
    val recoveryFocus = remember { FocusRequester() }
    val panel = episodeRecoveryPanel(episodeSwitchPending, episodeRecoveryPending, onRecoveryNext != null)
    val focusNext = isTvPlayer && !privateSession && panel == EpisodeRecoveryPanel.NEXT
    val initialFocus = Modifier.focusRequester(recoveryFocus)
    LaunchedEffect(panel, focusNext) {
        withFrameNanos { }
        runCatching { recoveryFocus.requestFocus() }
    }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(if (rememberGlassOpaque()) Color.Black else Color.Transparent),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.padding(24.dp).verticalScroll(rememberScrollState())
                .then(tvOverlayFocusTrapModifier(isTvPlayer)),
        ) {
            if (panel == EpisodeRecoveryPanel.SWITCHING || panel == EpisodeRecoveryPanel.RECONNECTING) {
                CircularProgressIndicator(color = emberAccent, modifier = Modifier.size(44.dp))
                Text(stringResource(if (panel == EpisodeRecoveryPanel.SWITCHING) R.string.player_episode_switching
                    else R.string.episode_end_reconnecting), color = Color.White, fontWeight = FontWeight.Bold, fontSize = 18.sp)
                RecoveryEpisodeAction(stringResource(R.string.episode_end_return), isTvPlayer,
                    Modifier.focusRequester(recoveryFocus), onBack)
                return@Column
            }
            Text(if (panel == EpisodeRecoveryPanel.NEXT) stringResource(R.string.episode_end_stopped) else "This source didn't play",
                style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                color = Color.White, fontWeight = FontWeight.Bold, fontSize = 18.sp)
            Text(
                if (privateSession) stringResource(R.string.private_play_error)
                else if (onRecoveryNext != null) stringResource(R.string.episode_end_recovery)
                else detail ?: "It may be offline or unsupported. Pick another source to keep watching.",
                style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                color = Color.White.copy(alpha = 0.75f),
                fontSize = 14.sp,
            )
            Row(
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    text = if (privateSession) stringResource(R.string.private_play_end) else "Choose another source",
                    color = VortXTheme.colors.glassAction(tint = emberAccent).ink,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 15.sp,
                    modifier = Modifier
                        .vortxGlassProminent(shape = RoundedCornerShape(8.dp), tint = emberAccent)
                        .then(if (focusNext) Modifier else initialFocus)
                        .then(tvOverlayFocusExitModifier(isTvPlayer))
                        .clickable(onClick = if (privateSession) onBack else onRetry)
                        .padding(horizontal = 16.dp, vertical = 10.dp),
                )
                if (!privateSession) Text(
                    text = "Back",
                    color = Color.White,
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    fontSize = 15.sp,
                    modifier = Modifier
                        .vortxGlass(
                            shape = RoundedCornerShape(8.dp),
                            fillAlpha = VortXGlass.navigationFillAlpha,
                            shadow = VortXGlass.Shadow.disc,
                        )
                        .clickable(onClick = onBack)
                        .then(tvOverlayFocusExitModifier(isTvPlayer))
                        .padding(horizontal = 16.dp, vertical = 10.dp),
                )
            }
            if (onRecoveryNext != null && !privateSession) {
                Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    RecoveryEpisodeAction(stringResource(R.string.episode_end_play), isTvPlayer,
                        if (focusNext) initialFocus else Modifier) { onRecoveryNext(false) }
                    RecoveryEpisodeAction(stringResource(R.string.episode_end_next_sources), isTvPlayer) { onRecoveryNext(true) }
                }
            }
            if (onLiveBackup != null) {
                var backupFocused by remember { mutableStateOf(false) }
                Text(
                    stringResource(R.string.live_backups), color = Color.White, fontWeight = FontWeight.SemiBold,
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    modifier = Modifier.vortxGlass(shape = RoundedCornerShape(8.dp),
                        fillAlpha = VortXGlass.navigationFillAlpha, shadow = VortXGlass.Shadow.disc)
                        .then(tvOverlayFocusExitModifier(isTvPlayer))
                        .then(if (backupFocused) Modifier.border(2.dp, Color.White, RoundedCornerShape(8.dp)) else Modifier)
                        .onFocusChanged { backupFocused = it.isFocused }
                        .clickable(onClick = onLiveBackup).heightIn(min = 48.dp)
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                )
            }
            PlaybackProblemControls(problem)
        }
    }
}

/// The bottom play/pause + scrubber row. Reflects [PlayerState] and reports scrubs back via [onSeek].
/// While the user is dragging, the slider follows the finger locally; on release it seeks the engine, so
/// a mid-drag position update from the engine does not fight the gesture.
@Composable
internal fun TransportBar(
    scrubOwner: Any,
    replayScrub: MutableState<Boolean>? = null,
    state: PlayerState,
    emberAccent: Color,
    onTogglePause: () -> Unit,
    onSeek: (Long) -> Unit,
    onSeekBy: (Long) -> Unit,
    onScrubCommit: (Long) -> Unit = onSeek,
    seekStepMs: Long = 10_000L,
    backStepMs: Long = seekStepMs,
    seekStepSeconds: Int = 10,
    /// Reported on every scrub drag frame so the host's auto-hide timer cannot expire mid-gesture and
    /// yank the slider out from under the finger. No-op by default.
    onInteraction: () -> Unit = {},
    scrubSource: ScrubSource? = null,
    seekBarStyle: SeekBarStyle = SeekBarStyle.CLASSIC,
    chapters: List<PlayerChapter> = emptyList(),
    skipBands: List<SkipBand> = emptyList(),
    /// The viewer's playing speed: the time label's Ends at counts the time left at this speed.
    rate: Float = 1f,
    /// The TV host owns explicit entry/exit focus for this transport region. Phone callers leave these
    /// defaults intact, retaining their existing touch-first layout and focus behavior.
    isTvPlayer: Boolean = false,
    tvTransportFocus: FocusRequester? = null,
    tvHeaderFocus: FocusRequester? = null,
    onBrowse: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    var timeTrackFocused by remember { mutableStateOf(false) }
    var scrubbing by remember(scrubOwner) { mutableStateOf(false) }
    DisposableEffect(replayScrub, scrubbing) {
        replayScrub?.value = scrubbing
        onDispose { replayScrub?.value = false }
    }
    var scrubValue by remember(scrubOwner) { mutableStateOf(0f) }
    var remotePreview by remember(scrubOwner) { mutableStateOf<Long?>(null) }
    LaunchedEffect(remotePreview) {
        if (remotePreview != null) {
            kotlinx.coroutines.delay(1_500L)
            remotePreview = null
        }
    }
    // On TV the scrubber's Left and Right seek, so the time label after it is reached with Down.
    val tvTimeLabelFocus = remember { FocusRequester() }
    val toggleLabel = stringResource(R.string.player_transport_toggle)
    val playbackState = stringResource(if (state.isPaused) R.string.player_transport_paused else R.string.player_transport_playing)
    val backLabel = playerCount(R.plurals.player_seek_back, (backStepMs / 1000L).toInt())
    val forwardLabel = playerCount(R.plurals.player_seek_forward, (seekStepMs / 1000L).toInt())

    val duration = state.durationMs.coerceAtLeast(0L)
    val position = state.positionMs.coerceIn(0L, if (duration > 0L) duration else Long.MAX_VALUE)
    val sliderValue = when {
        scrubbing -> scrubValue
        duration > 0L -> position.toFloat() / duration.toFloat()
        else -> 0f
    }

    val inspection = previewInspection(scrubSource, isTvPlayer, position, duration, backStepMs, seekStepMs,
        onScrubCommit, onInteraction, replayScrub)

    Column(
        modifier = modifier
            .windowInsetsPadding(WindowInsets.safeDrawing)
            .padding(horizontal = 12.dp, vertical = 8.dp)
            .then(if (isTvPlayer) Modifier.focusGroup() else Modifier)
            .onPreviewKeyEvent { event ->
                if (!isTvPlayer || onBrowse == null || scrubbing || event.key != Key.DirectionDown ||
                    event.type != KeyEventType.KeyDown || !event.nativeKeyEvent.hasNoModifiers() ||
                    event.nativeKeyEvent.repeatCount > 0 || (timeTrackFocused && duration > 0L)) {
                    false
                } else {
                    onBrowse()
                    true
                }
            },
    ) {
        val destination = if (scrubbing) (scrubValue * duration).toLong() else remotePreview
        if (destination != null && duration > 0L) {
            ScrubPicture(scrubSource, destination.coerceIn(0L, duration - 1L), Modifier.padding(start = 64.dp, bottom = 8.dp))
        }
        Row(
            verticalAlignment = Alignment.CenterVertically,
            // AUDIT 12 a11y: one TalkBack focus point exposes the whole transport instead of forcing a
            // hunt through individually-labelled icon buttons.
            modifier = Modifier.semantics {
                customActions = listOf(
                    CustomAccessibilityAction(toggleLabel) { onTogglePause(); true },
                    CustomAccessibilityAction(backLabel) {
                        if (duration > 0L) onSeekBy(-backStepMs)
                        true
                    },
                    CustomAccessibilityAction(forwardLabel) {
                        if (duration > 0L) onSeekBy(seekStepMs)
                        true
                    },
                )
            },
        ) {
            PlaybackIconButton(
                onClick = onTogglePause,
                modifier = Modifier
                    .then(
                        tvTransportControlModifier(
                            isTvPlayer = isTvPlayer,
                            tvHeaderFocus = tvHeaderFocus,
                            requester = tvTransportFocus,
                        ),
                    )
                    .semantics {
                        stateDescription = playbackState
                    },
            ) {
                GlassIcon(
                    imageVector = if (state.isPaused) Icons.Filled.PlayArrow else Icons.Filled.Pause,
                    contentDescription = stringResource(if (state.isPaused) R.string.player_transport_play else R.string.player_transport_pause),
                    tint = Color.White,
                )
            }
            // The +/-N jump controls (the relative seek the scrubber physically cannot do: 10s of a 2h film
            // is under a pixel of slider travel). The step follows the viewer's Skip step (Apple
            // `stremiox.seekStep`); the glyph picks the nearest available Replay/Forward icon. Gated like the
            // slider on a known duration.
            val backIcon = if (backStepMs >= 30_000L) Icons.Filled.Replay30 else Icons.Filled.Replay10
            val forwardIcon = if (seekStepSeconds >= 30) Icons.Filled.Forward30 else Icons.Filled.Forward10
            PlaybackIconButton(
                onClick = { onSeekBy(-backStepMs) },
                enabled = duration > 0L,
                modifier = tvTransportControlModifier(isTvPlayer, tvHeaderFocus),
            ) {
                GlassIcon(
                    imageVector = backIcon,
                    contentDescription = backLabel,
                    tint = if (duration > 0L) Color.White else Color.White.copy(alpha = 0.4f),
                )
            }
            PlaybackIconButton(
                onClick = { onSeekBy(seekStepMs) },
                enabled = duration > 0L,
                modifier = tvTransportControlModifier(isTvPlayer, tvHeaderFocus),
            ) {
                GlassIcon(
                    imageVector = forwardIcon,
                    contentDescription = forwardLabel,
                    tint = if (duration > 0L) Color.White else Color.White.copy(alpha = 0.4f),
                )
            }
            // Previous / next CHAPTER jumps: shown only for a title that actually carries chapters (the
            // mpv engine reads `chapter-list`; a title with none leaves the pair absent, so the transport
            // is byte-for-byte unchanged for the common case). Each is disabled when there is no boundary
            // in that direction. Mirrors the Apple player's prev/next chapter controls.
            if (chapters.size >= 2) {
                val prevTarget = prevChapterTargetMs(chapters, position)
                val nextTarget = nextChapterTargetMs(chapters, position)
                PlaybackIconButton(
                    onClick = { prevTarget?.let(onSeek) },
                    enabled = prevTarget != null,
                    modifier = tvTransportControlModifier(isTvPlayer, tvHeaderFocus),
                ) {
                    GlassIcon(
                        imageVector = Icons.Filled.SkipPrevious,
                        contentDescription = stringResource(R.string.player_previous_chapter),
                        tint = if (prevTarget != null) Color.White else Color.White.copy(alpha = 0.4f),
                    )
                }
                PlaybackIconButton(
                    onClick = { nextTarget?.let(onSeek) },
                    enabled = nextTarget != null,
                    modifier = tvTransportControlModifier(isTvPlayer, tvHeaderFocus),
                ) {
                    GlassIcon(
                        imageVector = Icons.Filled.SkipNext,
                        contentDescription = stringResource(R.string.player_next_chapter),
                        tint = if (nextTarget != null) Color.White else Color.White.copy(alpha = 0.4f),
                    )
                }
            }
            Text(
                style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                text = formatTime(if (scrubbing && duration > 0L) (scrubValue * duration).toLong() else position),
                color = Color.White,
                fontSize = 12.sp,
                modifier = Modifier.width(52.dp),
            )
            StyledScrubber(
                scrubOwner = scrubOwner,
                displayProgress = sliderValue,
                bufferedFraction = if (duration > 0L) {
                    (state.bufferedPositionMs.toFloat() / duration.toFloat())
                } else {
                    0f
                },
                durationSeconds = duration / 1000.0,
                accent = emberAccent,
                style = seekBarStyle,
                // Freeze the per-frame motion while paused (Apple's `animated: !paused`): the played fill
                // and knob still show, only the animation stops, which saves power on a paused player.
                animated = !state.isPaused,
                chapterStartsSeconds = chapters.map { it.startMs / 1000.0 },
                skipBands = skipBands,
                enabled = duration > 0L,
                // The scrubber is a Canvas, so semantic progress alone does not make it a D-pad target.
                // Supply an explicit TV-only remote seam; its modifier remains inside the caller's
                // transport focus properties, preserving the deterministic Up exit to the header.
                tvSeekStepMs = seekStepMs,
                onTvSeekBy = if (isTvPlayer) {
                    { direction ->
                        onInteraction()
                        val delta = if (direction < 0L) -backStepMs else seekStepMs
                        if (scrubSource != null) remotePreview = (position + delta).coerceIn(0L, duration)
                        onSeekBy(delta)
                    }
                } else {
                    null
                },
                onScrub = {
                    onInteraction()
                    scrubbing = true
                    scrubValue = it
                },
                onScrubCancel = { scrubbing = false },
                onScrubEnd = {
                    onInteraction()
                    if (duration > 0L) onScrubCommit((it * duration).toLong())
                    scrubbing = false
                },
                modifier = Modifier
                    .weight(1f)
                    .height(30.dp)
                    .then(tvTransportControlModifier(isTvPlayer, tvHeaderFocus))
                    .onFocusChanged { timeTrackFocused = it.hasFocus }
                    .then(inspection)
                    .then(tvTimeLabelEntryModifier(isTvPlayer && tvHeaderFocus != null && duration > 0L, tvTimeLabelFocus)),
            )
            // Total, Time left or Ends at; pressing it (Select on a remote) switches and remembers the choice.
            PlayerTimeLabelButton(
                positionMs = position,
                durationMs = duration,
                rate = rate,
                skipBands = skipBands,
                accent = emberAccent,
                onInteraction = onInteraction,
                modifier = tvTransportControlModifier(isTvPlayer, tvHeaderFocus, requester = tvTimeLabelFocus),
            )
        }
        if (!isTvPlayer && onBrowse != null) {
            PlaybackIconButton(
                onClick = onBrowse,
                modifier = Modifier.align(Alignment.CenterHorizontally).size(44.dp),
            ) {
                GlassIcon(imageVector = Icons.Default.ExpandLess, contentDescription = stringResource(R.string.mini_browse),
                    size = 23.dp, tint = Color.White)
            }
        }
    }
}

/// One explicit TV header control owner. The phone chrome deliberately receives a plain [Modifier], while
/// the couch layout makes each horizontal neighbor and the shared transport destination unambiguous.
private fun tvHeaderControlModifier(
    isTvPlayer: Boolean,
    requester: FocusRequester,
    left: FocusRequester? = null,
    right: FocusRequester? = null,
    down: FocusRequester,
): Modifier = if (!isTvPlayer) {
    // A keyboard can return to its button on a touch device without adopting TV directional edges.
    Modifier.focusRequester(requester)
} else {
    Modifier
        .focusRequester(requester)
        .focusProperties {
            left?.let { this.start = it }
            right?.let { this.end = it }
            this.down = down
        }
}

/// Every focusable transport descendant uses this modifier, not just Play/Pause. That makes Up deterministic
/// from seeks, chapter jumps, and the scrubber alike. The optional requester is only the region's entry point.
private fun tvTransportControlModifier(
    isTvPlayer: Boolean,
    tvHeaderFocus: FocusRequester?,
    requester: FocusRequester? = null,
): Modifier = if (!isTvPlayer || tvHeaderFocus == null) {
    Modifier
} else {
    Modifier
        .then(if (requester != null) Modifier.focusRequester(requester) else Modifier)
        .focusProperties { up = tvHeaderFocus }
}

/// The scrubber's Down leads to the time label on TV. Only while the label is a focus target (a known duration),
/// so Down never names a requester with nothing behind it.
private fun tvTimeLabelEntryModifier(enabled: Boolean, label: FocusRequester): Modifier =
    if (enabled) Modifier.focusProperties { down = label } else Modifier

/// The focus properties must sit OUTSIDE the focus group. In Compose 1.9.2, placing them after the group
/// configures the group node rather than its descendant exit path, allowing D-pad navigation through a scrim.
private fun tvOverlayFocusExitModifier(isTvPlayer: Boolean): Modifier = if (isTvPlayer) {
    Modifier.focusProperties { onExit = { cancelFocusChange() } }
} else {
    Modifier
}

internal fun tvOverlayFocusTrapModifier(isTvPlayer: Boolean): Modifier =
    if (isTvPlayer) tvOverlayFocusExitModifier(true).focusGroup() else Modifier

/// The accessible header still backs the title. Transport contrast belongs to the separate buttons.
@Composable
private fun Modifier.playerHeaderContrast(): Modifier {
    if (!rememberGlassOpaque()) return this
    return background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.55f), Color.Transparent)))
}

@Composable
private fun PlaybackIconButton(
    onClick: () -> Unit,
    modifier: Modifier,
    enabled: Boolean = true,
    fillAlpha: Float = VortXGlass.playerControlFillAlpha,
    content: @Composable () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    IconButton(
        onClick = onClick,
        modifier = modifier.onFocusChanged { focused = it.isFocused },
        enabled = enabled,
    ) {
        // The visual discs have breathing room inside the existing Material touch and TV focus targets.
        Box(
            modifier = Modifier.size(36.dp).vortxGlass(CircleShape, fillAlpha = fillAlpha,
                highlight = 0.32f, shadow = VortXGlass.Shadow.disc,
                activeFill = if (focused) VortXTheme.colors.accentBright else null),
            contentAlignment = Alignment.Center,
        ) { content() }
    }
}

@Composable
private fun ChromeIcon(
    icon: ImageVector,
    description: String,
    tint: Color = Color.White,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    PlaybackIconButton(onClick = onClick, modifier = modifier) {
        GlassIcon(imageVector = icon, contentDescription = description, tint = tint)
    }
}

private fun Context.trackDetail(track: PlayerTrack, selected: Boolean, choice: TrackChoice?,
                                inherited: PlaybackAudioIntent? = null, original: String? = null,
                                caption: Boolean = false): String = buildList {
    trackLanguageDetail(track, original, caption).takeIf { it.isNotEmpty() }?.let(::add)
    if (selected) {
        if (inherited?.matchingTracks(listOf(track))?.isNotEmpty() == true) {
            add(getString(R.string.track_reason_saved_audio))
        } else if (choice?.id == track.id) {
            add(getString(choice.reason))
        }
    }
    val flags = track.disposition
    if (flags.described) add(getString(R.string.track_tag_description))
    if (flags.hearingImpaired) add(getString(R.string.track_tag_hearing))
    if (flags.sdh) add(getString(R.string.track_tag_sdh))
    if (flags.commentary) add(getString(R.string.track_tag_commentary))
    if (flags.containerDefault) add(getString(R.string.track_tag_default))
    if (track.forced) add(getString(R.string.track_tag_forced))
}.joinToString(" · ")

/// A track label: prefer the add-on/embed title, append the language when both are present and differ.
private fun trackLabel(title: String, lang: String?): String {
    if (lang.isNullOrBlank() || title.contains(lang, ignoreCase = true)) return title.ifBlank { lang ?: "Track" }
    return "$title ($lang)"
}

/// Trim a speed multiplier for display: "1.5" not "1.5x1.0", "0.75" not "0.750000".
private fun trimSpeed(speed: Float): String {
    val s = "%.2f".format(speed).trimEnd('0').trimEnd('.')
    return s.ifEmpty { "1" }
}

/// Milliseconds -> H:MM:SS / M:SS. No dependency on any engine. Internal (was private): the gesture
/// seek HUD (PlayerGestures.kt) renders the same H:MM:SS shape, and one formatter keeps the two
/// surfaces from ever drifting.
internal fun formatTime(ms: Long): String {
    val totalSeconds = (ms / 1000).coerceAtLeast(0L)
    val hours = totalSeconds / 3600
    val minutes = (totalSeconds % 3600) / 60
    val seconds = totalSeconds % 60
    return if (hours > 0) {
        "%d:%02d:%02d".format(hours, minutes, seconds)
    } else {
        "%d:%02d".format(minutes, seconds)
    }
}

@Composable
private fun ChromeBadge(text: String, accent: Color) {
    Text(
        text = text,
        color = Color.White,
        style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
        fontSize = 10.sp,
        fontWeight = FontWeight.Bold,
        modifier = Modifier
            .vortxPlayerGlass(shape = RoundedCornerShape(6.dp), tint = accent)
            .padding(horizontal = 8.dp, vertical = 3.dp),
    )
}

/// True when the device's default display advertises Dolby Vision in its HDR capabilities. This gates
/// the DV badge only; it does not influence decoding (the ExoPlayer engine's DefaultRenderersFactory
/// handles the codec fallback). Uses the modern Display API on R+ and reports false on older releases
/// where the capability query is unavailable.
fun displaySupportsDolbyVision(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
    val display: Display? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        context.display
    } else {
        @Suppress("DEPRECATION")
        (context.getSystemService(Context.WINDOW_SERVICE) as? android.view.WindowManager)?.defaultDisplay
    }
    @Suppress("DEPRECATION")
    val hdr = display?.hdrCapabilities ?: return false
    return hdr.supportedHdrTypes.contains(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION)
}

@Composable
private fun Modifier.captionClearance(report: ((Int) -> Unit)?): Modifier {
    if (report == null) return this
    var measured by remember { mutableIntStateOf(0) }
    DisposableEffect(report) { onDispose { report(0) } }
    LaunchedEffect(report, measured) { report(measured) }
    return onSizeChanged { measured = it.height }
}
