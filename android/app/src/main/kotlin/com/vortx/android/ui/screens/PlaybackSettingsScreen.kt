package com.vortx.android.ui.screens

import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ProfileStore
import com.vortx.android.model.LanguagePriority
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.VideoUpscaling
import com.vortx.android.moat.MoatConsent
import com.vortx.android.player.AudioOutputMode
import com.vortx.android.player.SoundSettingsRows
import com.vortx.android.player.rememberSoundSettings
import com.vortx.android.player.AutoAddLibrarySetting
import com.vortx.android.player.BadSourceAutoRetrySetting
import com.vortx.android.player.MatchFrameRateSetting
import com.vortx.android.player.DiskCacheSetting
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlaybackBehaviorSettings
import com.vortx.android.player.PerformanceMode
import com.vortx.android.player.PlayerTimeChrome
import com.vortx.android.player.playerTimeWords
import com.vortx.android.player.PlayerTimeLabel
import com.vortx.android.player.PlayerTimeLabelSettings
import com.vortx.android.player.PlayerVolumeSettings
import com.vortx.android.player.SeekStepSetting
import com.vortx.android.player.PlaybackKeyEditor
import com.vortx.android.player.PlayerControlEditor
import com.vortx.android.player.rememberPlayerControlStore
import com.vortx.android.player.PlayerInputSettings
import com.vortx.android.player.PlayerSeekSteps
import com.vortx.android.player.StillWatchingSettings
import com.vortx.android.player.CaptionEditor
import com.vortx.android.player.CaptionEditPreview
import com.vortx.android.player.CaptionFontControls
import com.vortx.android.player.CaptionInk
import com.vortx.android.player.captionPortrait
import com.vortx.android.player.SubtitlePreview
import com.vortx.android.player.captionGroups
import com.vortx.android.player.rememberCaptionSettings
import com.vortx.android.player.savedCaptionActions
import com.vortx.android.player.SubtitleStyle
import com.vortx.android.skip.SkipConfig
import com.vortx.android.sources.TrackViewer
import com.vortx.android.trailer.PreviewDelay
import com.vortx.android.trailer.PreviewFocal
import com.vortx.android.trailer.PreviewFraming
import com.vortx.android.trailer.TrailerAutoplay
import com.vortx.android.trailer.TrailerAutoplayOrder
import com.vortx.android.player.PreviewDensity
import com.vortx.android.trickplay.PreviewSharing
import com.vortx.android.trickplay.CommunityTrickplay
import com.vortx.android.ui.tv.TvActivity
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.IntroPromptSetting
import com.vortx.android.ui.prefs.AppLanguage
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXTheme
import kotlin.math.roundToInt

/// Settings > Playback: the device-scoped player preferences, the Android port of the Apple
/// `iOSSettingsView` playback/subtitle/track sections (iOSSettingsView.swift:535-545, 1221, 1246-1269,
/// 1353-1380).
///
/// SCOPE, and why it is not the whole Apple section: every control here drives a preference that an engine
/// ACTUALLY reads, verified against the engine call sites rather than assumed from the model existing.
///   - Audio output      -> MpvPlayer.kt:103 (pre-init) + :200 (live). ExoPlayer auto-negotiates, so its
///                          `setAudioOutputMode` is a documented no-op; the row says so rather than lying.
///   - Streaming cache   -> MpvConfig.kt:142 + MpvPlayer.kt:136.
///   - Performance       -> MpvPlayer.kt:134 (PerformanceMode.isReduced).
///   - Subtitle style    -> MpvPlayer.kt:100/:191 AND ExoPlayerEngine.kt:264. The only one live on BOTH.
///   - Audio/subtitle languages + forced policy -> TrackSelector via PlayerScreen.kt:137.
///   - Skip segments     -> SkipTimestampService.kt:55 (the crowd-provider branch), reached from the live
///                          skip read path at PlayerScreen.kt:163.
///   - Auto-add to Library -> VortXApp.kt's 60s playback tick (LibraryAutoAdd.addIfNeeded `enabled`).
///                          Apple offers this on BOTH its settings surfaces (iOSSettingsView.swift:594,
///                          SourcesTV/SettingsView.swift:92); Android read the key but shipped no control,
///                          so the behaviour was pinned to its default and could not be turned off.
///
/// SkipDBClient (the SUBMIT client) is deliberately NOT driven from here: `submit` needs an imdb id, a
/// segment type and start/end times, which only exist while a title is playing, so its natural entry point
/// is the in-player segment editor (PlayerScreen.kt:163 notes it as a later round), not a settings toggle.
/// The provider picker below configures the READ path it shares, which is the part that IS settings-shaped.
///
/// Settings changes take effect on the NEXT load: every engine reads these at load time. (MpvPlayer's
/// `applySubtitleStyle`/`setAudioOutputMode` exist for the in-player controls, which are a separate surface.)
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PlaybackSettingsScreen(
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    /// The time label, clock and hold speed rows. The TV host shows its own label and clock rows on the
    /// settings root and has no hold, so it opens this screen with them hidden.
    showPlayerTime: Boolean = true,
    onOpenDownloads: () -> Unit,
) {
    val appContext = LocalContext.current.applicationContext

    // The store is the source of truth; Compose state seeds from it once and writes through on every
    // change. There is no reactive SharedPreferences stream in this module and none is needed: these are
    // device-scoped values read at player load, so a write-through keeps the UI and the engine in step.
    // The constrained-device flag is injected exactly as PlayerScreen.kt:138 does, so the Anime4K guard
    // and the hardware-aware upscaling default behave identically to the playback path.
    val viewer = (appContext as? VortXApplication)?.syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val trackStore = remember(viewer, roster) {
        TrackPreferencesStore(appContext, PerformanceMode.isConstrainedDevice(appContext))
    }

    var audioMode by remember(viewer, roster) { mutableStateOf(AudioOutputMode.current(appContext)) }
    var cacheBytes by remember { mutableStateOf(DiskCacheSetting.storedBytes(appContext)) }
    var perfOverride by remember { mutableStateOf(PerformanceMode.currentOverride(appContext)) }
    val captions = rememberCaptionSettings()
    val soundSettings = rememberSoundSettings(captions.viewer)
    val subtitleStyle = captions.style
    var editingCaptions by remember(captions.viewer) { mutableStateOf(false) }
    var trackPrefs by remember(trackStore) { mutableStateOf(trackStore.current) }
    var subtitlesOnlyPreferred by remember { mutableStateOf(trackStore.subtitlesOnlyPreferred) }
    var preferAddonSubtitles by remember { mutableStateOf(trackStore.prefersAddonSubtitles) }
    var autoSubtitleTiming by remember { mutableStateOf(trackStore.autoSubtitleTiming) }
    var matchAudioSub by remember { mutableStateOf(trackStore.matchAudioSub) }
    var videoUpscaling by remember { mutableStateOf(trackStore.videoUpscaling) }
    val tv = LocalActivity.current is TvActivity
    var autoplayTrailers by remember { mutableStateOf(trackStore.autoplayTrailers) }
    var autoplay by remember(trackStore) { mutableStateOf(trackStore.trailerAutoplay) }
    fun updateAutoplay(next: TrailerAutoplay) {
        trackStore.trailerAutoplay = next
        autoplay = trackStore.trailerAutoplay
    }
    var trailerLanguage by remember { mutableStateOf(trackStore.trailerLanguage) }
    var trailerLanguageDialog by remember { mutableStateOf(false) }
    var autoSkipKinds by remember(trackStore) { mutableStateOf(trackStore.autoSkipKinds) }
    var autoSkipDelaySeconds by remember {
        mutableStateOf(PlaybackBehaviorSettings.autoSkipDelaySeconds(appContext))
    }
    var matchFrameRate by remember(appContext) { mutableStateOf(MatchFrameRateSetting.isEnabled(appContext)) }
    var autoRetry by remember(appContext) {
        mutableStateOf(BadSourceAutoRetrySetting.isEnabled(appContext))
    }
    var autoAddLibrary by remember { mutableStateOf(AutoAddLibrarySetting.isEnabled(appContext)) }
    var seekStep by remember { mutableStateOf(SeekStepSetting.current(appContext)) }
    var steps by remember { mutableStateOf(PlayerInputSettings.steps(appContext)) }
    var controllerEnabled by remember { mutableStateOf(PlayerInputSettings.controllerEnabled(appContext)) }
    fun updateSteps(next: PlayerSeekSteps) {
        steps = next
        PlayerInputSettings.setSteps(appContext, next)
    }
    val volumeRules = soundSettings?.rules ?: com.vortx.android.player.SoundRules()
    var defaultVolume by remember(captions.viewer, volumeRules.ceiling) {
        mutableStateOf(volumeRules.limit(PlayerVolumeSettings.volume(appContext)))
    }
    var stillWatchingPrompt by remember { mutableStateOf(StillWatchingSettings.promptEnabled(appContext)) }
    var timeLabelMode by remember { mutableStateOf(PlayerTimeLabelSettings.mode(appContext)) }
    var showClock by remember { mutableStateOf(PlayerTimeLabelSettings.showClock(appContext)) }
    var holdSpeed by remember { mutableStateOf(PlayerTimeLabelSettings.holdSpeed(appContext)) }
    var stillWatchingAfter by remember { mutableStateOf(StillWatchingSettings.afterEpisodes(appContext)) }
    val previewSharing = remember(viewer, roster) {
        TrackViewer.current(appContext as? VortXApplication)?.let { PreviewSharing(appContext, it) }
    }
    var seekPreviews by remember(previewSharing) { mutableStateOf(previewSharing?.previews()) }
    var sharePreviews by remember(previewSharing) { mutableStateOf(previewSharing?.enabled() == true) }
    var readPreviews by remember { mutableStateOf(CommunityTrickplay.isEnabled(appContext)) }
    var communityPool by remember { mutableStateOf(MoatConsent.contributeAndConsume(appContext)) }

    var skipProvider by remember {
        // SkipConfig.init MUST run before the first read/write here. SkipConfig holds its SharedPreferences
        // lazily and EVERY accessor is null-safe against it (`prefs?.edit()` / `prefs?.getString(...)`), so a
        // setProvider before init would silently write NOTHING and the picker would report a value it never
        // stored -- the same class of lie as the hardcoded rows this screen replaces. SkipTimestampService.init
        // (SkipTimestampService.kt:34) also calls it, but only on the playback path, which a viewer who opens
        // Settings before playing anything has not reached. init is idempotent and network-free.
        SkipConfig.init(appContext)
        mutableStateOf(SkipConfig.provider)
    }

    fun updateSubtitles(next: SubtitleStyle) {
        captions.apply(next) { SubtitleStyle.save(appContext, next) }
    }

    fun updateTracks(next: TrackPreferences, localOnly: Boolean = false) {
        if (localOnly) {
            if (!trackStore.canEditPriorities) return
            trackStore.savePriorities(next)
        } else trackStore.save(next)
        trackPrefs = next
    }

    val controlStore = rememberPlayerControlStore(captions.viewer)
    var editingControls by remember(controlStore) { mutableStateOf(false) }
    if (editingControls) PlayerControlEditor(tv, controlStore) { editingControls = false }
    var editingKeys by remember(controlStore) { mutableStateOf(false) }
    if (editingKeys) PlaybackKeyEditor(tv, controlStore, controllerEnabled) { editingKeys = false }

    if (editingCaptions && captions.available) {
        val vertical = captionPortrait(tv)
        var portrait by remember(captions.viewer, vertical) { mutableStateOf(vertical) }
        CaptionEditor(
            onClose = { editingCaptions = false },
            preview = {
                CaptionEditPreview(captions, portrait, if (tv) null else { value -> portrait = value }, ::updateSubtitles)
                TextButton(onClick = { editingCaptions = false }) { Text(stringResource(R.string.caption_done)) }
            },
            controls = {
                if (!tv) {
                    Text(stringResource(R.string.caption_gestures), style = VortXTheme.type.label)
                    ToggleRow(stringResource(R.string.caption_lock_position), null, captions.looks.lockPosition) {
                        captions.locks(it, captions.looks.lockSize)
                    }
                    ToggleRow(stringResource(R.string.caption_lock_size), null, captions.looks.lockSize) {
                        captions.locks(captions.looks.lockPosition, it)
                    }
                }
                CaptionFontControls(captions, tv)
                PickerRow(
                    label = "Font",
                    options = SubtitleStyle.fonts,
                    selectedId = subtitleStyle.fontId,
                    onSelect = { updateSubtitles(subtitleStyle.copy(fontId = it)) },
                )
                PickerRow(
                    label = "Size",
                    options = SubtitleStyle.sizes,
                    selectedId = subtitleStyle.sizeId,
                    onSelect = { updateSubtitles(subtitleStyle.copy(sizeId = it)) },
                )
                StepperRow(
                    // Apple renders this as "Fine size  ·  N%" (iOSSettingsView.swift:1367).
                    label = "Fine size  ·  ${(subtitleStyle.sizeScale * 100).roundToInt()}%",
                    canDecrease = subtitleStyle.sizeScale > SubtitleStyle.SIZE_SCALE_RANGE.start,
                    canIncrease = subtitleStyle.sizeScale < SubtitleStyle.SIZE_SCALE_RANGE.endInclusive,
                    // SubtitleStyle.save clamps and rounds, so the stepper cannot walk out of range or
                    // accumulate binary-float drift across taps.
                    onDecrease = {
                        updateSubtitles(subtitleStyle.copy(sizeScale = subtitleStyle.sizeScale - SubtitleStyle.SIZE_SCALE_STEP))
                    },
                    onIncrease = {
                        updateSubtitles(subtitleStyle.copy(sizeScale = subtitleStyle.sizeScale + SubtitleStyle.SIZE_SCALE_STEP))
                    },
                )
                PickerRow(
                    label = "Color",
                    options = SubtitleStyle.colors,
                    selectedId = subtitleStyle.colorId.takeIf { subtitleStyle.adjustments.ink == CaptionInk.ORIGINAL }.orEmpty(),
                    onSelect = { updateSubtitles(subtitleStyle.withBaseColor(it)) },
                )
                PickerRow(
                    label = "Brightness",
                    options = SubtitleStyle.brightnessLevels.map { it.id to it.label },
                    selectedId = subtitleStyle.brightnessId,
                    onSelect = { updateSubtitles(subtitleStyle.copy(brightnessId = it)) },
                )
                PickerRow(
                    label = "Background",
                    options = SubtitleStyle.backgrounds,
                    selectedId = subtitleStyle.backgroundId,
                    onSelect = { updateSubtitles(subtitleStyle.copy(backgroundId = it)) },
                )
                captionGroups(subtitleStyle, portrait, captions).forEach { group ->
                    PickerRow(
                        label = group.title,
                        options = group.choices.mapIndexed { index, choice -> index.toString() to choice.title },
                        selectedId = group.choices.indexOfFirst { it.selected }.toString(),
                        onSelect = { updateSubtitles(group.choices[it.toInt()].next) },
                    )
                }
                Text(stringResource(R.string.caption_saved), style = VortXTheme.type.sectionTitle)
                Text(stringResource(R.string.caption_local), style = VortXTheme.type.label)
                savedCaptionActions(captions, ::updateSubtitles).forEach { action ->
                    TextButton(onClick = action.run) {
                        Text(if (action.selected) stringResource(R.string.caption_applied_named, action.title) else action.title)
                    }
                }
                Text(stringResource(R.string.caption_limits), style = VortXTheme.type.label)
            },
        )
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Playback", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        NavigationBackIcon(contentDescription = "Back")
                    }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(padding)
                .padding(VortXTheme.spacing.edge)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            PlaybackCheckSection(onOpenDownloads) { audioMode = AudioOutputMode.current(appContext) }

            com.vortx.android.preshow.PreshowSettingsSection()

            StreamingServerSettingsSection()

            com.vortx.android.player.ProtectedReferenceControl()

            if (MpvEngineFactory.isBundled) SettingsSection(
                title = "Audio output",
                footer = audioOutputFooter(),
            ) {
                AudioOutputMode.entries.forEach { mode ->
                    OptionRow(
                        label = mode.label,
                        detail = mode.detail,
                        selected = mode == audioMode,
                        onClick = {
                            audioMode = mode
                            AudioOutputMode.setCurrent(appContext, mode)
                        },
                    )
                }
            }
            if (soundSettings != null) SettingsSection(
                title = stringResource(R.string.sound_settings_title),
                footer = null,
            ) {
                SoundSettingsRows(soundSettings, audioMode) { label, detail, checked, change ->
                    ToggleRow(label, detail, checked) { change() }
                }
            }

            SettingsSection(
                title = "Loudness normalization",
                footer = loudnessNormalizationFooter(),
            ) {
                Text("Unavailable", style = VortXTheme.type.body, modifier = Modifier.padding(VortXTheme.spacing.md))
            }

            SettingsSection(
                title = "Player controls",
                footer = stringResource(R.string.seek_controls_detail),
            ) {
                if (controlStore.editable) GlassButton(onClick = { editingControls = true },
                    modifier = Modifier.fillMaxWidth().padding(horizontal = VortXTheme.spacing.sm)) {
                    Column(Modifier.fillMaxWidth()) {
                        Text(stringResource(R.string.player_controls_edit), style = VortXTheme.type.body)
                        Text(stringResource(R.string.player_controls_detail), style = VortXTheme.type.label)
                    }
                }
                if (controlStore.editable) GlassButton(onClick = { editingKeys = true },
                    modifier = Modifier.fillMaxWidth().padding(horizontal = VortXTheme.spacing.sm)) {
                    Column(Modifier.fillMaxWidth()) {
                        Text(stringResource(R.string.playback_keys_title), style = VortXTheme.type.body)
                        Text(stringResource(R.string.playback_keys_detail), style = VortXTheme.type.label)
                    }
                }
                ToggleRow(
                    label = stringResource(R.string.player_auto_retry),
                    detail = stringResource(R.string.player_auto_retry_detail),
                    checked = autoRetry,
                    onCheckedChange = { next ->
                        BadSourceAutoRetrySetting.setEnabled(appContext, next)
                        autoRetry = BadSourceAutoRetrySetting.isEnabled(appContext)
                    },
                )
                if (!tv) ToggleRow(
                    label = stringResource(R.string.player_match_frame_rate),
                    detail = stringResource(R.string.player_match_frame_rate_detail),
                    checked = matchFrameRate,
                    onCheckedChange = { next ->
                        MatchFrameRateSetting.setEnabled(appContext, next)
                        matchFrameRate = next
                    },
                )
                PickerRow(
                    label = "Skip step",
                    options = SeekStepSetting.choices,
                    selectedId = seekStep,
                    onSelect = {
                        seekStep = it
                        SeekStepSetting.setCurrent(appContext, it)
                    },
                )
                val choices = listOf(PlayerSeekSteps.DEFAULT to stringResource(R.string.seek_use_default)) +
                    SeekStepSetting.choices
                PickerRow(stringResource(R.string.seek_back_step), choices, steps.back) {
                    updateSteps(steps.copy(back = it))
                }
                PickerRow(stringResource(R.string.seek_forward_step), choices, steps.forward) {
                    updateSteps(steps.copy(forward = it))
                }
                ToggleRow(stringResource(R.string.seek_chapter_edges), stringResource(R.string.seek_chapter_detail),
                    steps.chapterEdges) { updateSteps(steps.copy(chapterEdges = it)) }
                ToggleRow(stringResource(R.string.pad_title), stringResource(R.string.pad_enable_detail),
                    controllerEnabled) {
                    controllerEnabled = it
                    PlayerInputSettings.setControllerEnabled(appContext, it)
                }
                PickerRow(
                    label = "Default volume",
                    options = volumeRules.volumeSteps(PlayerVolumeSettings.pickerSteps(appContext)).map { pct ->
                        pct.toString() to if (pct == 100) "Max" else "$pct%"
                    },
                    selectedId = defaultVolume.roundToInt().toString(),
                    onSelect = {
                        val pct = it.toIntOrNull()?.takeIf { pct -> pct in 0..volumeRules.ceiling } ?: return@PickerRow
                        defaultVolume = pct.toDouble()
                        PlayerVolumeSettings.setVolume(appContext, pct.toDouble())
                    },
                )
            }

            // The time beside the progress bar, the clock and the hold speed: device-local, the same keys as
            // Apple and the web (PlayerTimeLabel), listed as device-local in SettingsBackup.
            if (showPlayerTime) {
                SettingsSection(
                    title = stringResource(R.string.player_time_section_title),
                    footer = stringResource(R.string.player_time_setting_label_description) + " " +
                        stringResource(R.string.player_time_setting_hold_speed_description),
                ) {
                    PickerRow(
                        label = stringResource(R.string.player_time_setting_label),
                        options = PlayerTimeLabel.Mode.entries.map { mode ->
                            mode.storageValue to stringResource(PlayerTimeChrome.modeNameRes(mode))
                        },
                        selectedId = timeLabelMode.storageValue,
                        onSelect = {
                            val mode = PlayerTimeLabel.parseTimeLabelMode(it)
                            timeLabelMode = mode
                            PlayerTimeLabelSettings.setMode(appContext, mode)
                        },
                    )
                    ToggleRow(
                        label = stringResource(R.string.player_time_setting_clock),
                        detail = stringResource(R.string.player_time_setting_clock_description),
                        checked = showClock,
                        onCheckedChange = {
                            showClock = it
                            PlayerTimeLabelSettings.setShowClock(appContext, it)
                        },
                    )
                    PickerRow(
                        label = stringResource(R.string.player_time_setting_hold_speed),
                        options = PlayerTimeChrome.holdSpeedOptions(playerTimeWords()),
                        selectedId = holdSpeed.toString(),
                        onSelect = {
                            val speed = PlayerTimeLabel.parseHoldSpeed(it.toDoubleOrNull())
                            holdSpeed = speed
                            PlayerTimeLabelSettings.setHoldSpeed(appContext, speed)
                        },
                    )
                }
            }

            com.vortx.android.player.EpisodeEndSettings(captions.viewer)
            com.vortx.android.player.PostPlaySetting()

            SettingsSection(
                title = "Still watching",
                footer = "Pauses and asks if you are still watching after a long idle stretch or many " +
                    "auto-played episodes. Turn off to keep playing.",
            ) {
                ToggleRow(
                    label = "Still watching prompt",
                    detail = null,
                    checked = stillWatchingPrompt,
                    onCheckedChange = {
                        stillWatchingPrompt = it
                        StillWatchingSettings.setPromptEnabled(appContext, it)
                    },
                )
                if (stillWatchingPrompt) {
                    PickerRow(
                        label = "Ask after this many episodes",
                        options = StillWatchingSettings.afterEpisodesChoices.map { it.toString() to it.toString() },
                        selectedId = stillWatchingAfter.toString(),
                        onSelect = {
                            val count = it.toIntOrNull() ?: return@PickerRow
                            stillWatchingAfter = count
                            StillWatchingSettings.setAfterEpisodes(appContext, count)
                        },
                    )
                }
            }

            SettingsSection(
                title = "Community",
                footer = MoatConsent.DISCLOSURE + " " + stringResource(R.string.community_sharing_settings),
            ) {
                ToggleRow(
                    label = "Community improvements",
                    detail = "Share and receive community improvements.",
                    checked = communityPool,
                    onCheckedChange = {
                        MoatConsent.setContribute(appContext, it)
                        communityPool = MoatConsent.contributeAndConsume(appContext)
                        readPreviews = CommunityTrickplay.isEnabled(appContext)
                    },
                )
                if (previewSharing != null) {
                    ToggleRow(
                        label = stringResource(R.string.picture_preview_density),
                        detail = stringResource(R.string.community_scrub_preview_sharing),
                        checked = seekPreviews?.density?.let { it != PreviewDensity.OFF } == true,
                        onCheckedChange = { show ->
                            val density = if (show) PreviewDensity.STANDARD else PreviewDensity.OFF
                            previewSharing.setPreviews(previewSharing.previews().copy(density = density))
                            seekPreviews = previewSharing.previews()
                        },
                    )
                    if (communityPool && CommunityTrickplay.available()) {
                        ToggleRow(
                            label = stringResource(R.string.community_scrub_preview_lookup),
                            detail = stringResource(R.string.community_scrub_preview_lookup_detail),
                            checked = readPreviews,
                            onCheckedChange = {
                                CommunityTrickplay.setEnabled(appContext, it)
                                readPreviews = CommunityTrickplay.isEnabled(appContext)
                            },
                        )
                    }
                    ToggleRow(
                        label = stringResource(R.string.picture_preview_contribute),
                        detail = stringResource(R.string.community_scrub_preview_contribution),
                        checked = sharePreviews,
                        onCheckedChange = {
                            previewSharing.setEnabled(it)
                            sharePreviews = previewSharing.enabled()
                        },
                    )
                } else {
                    Text(stringResource(R.string.community_scrub_preview_unavailable), style = VortXTheme.type.label)
                }
            }

            SettingsSection(
                title = "Subtitle style",
                footer = stringResource(if (captions.available) R.string.caption_limits else R.string.caption_unavailable),
            ) {
                SubtitlePreview(style = subtitleStyle)
                TextButton(onClick = { editingCaptions = true }, enabled = captions.available) {
                    Text(stringResource(R.string.caption_edit))
                }
            }

            SettingsSection(
                title = "Audio & subtitle languages",
                footer = "The player tries every language in order. Add as many as you need, then move " +
                    "them earlier or later to set priority.",
            ) {
                // Match audio to subtitle languages (Apple `matchAudioSub`): when ON, the audio pick follows
                // the subtitle chain, so the separate Audio list is hidden and only the Subtitle list is kept.
                ToggleRow(
                    label = "Match audio to subtitle languages",
                    detail = "Pick audio in your subtitle language too, so you only keep one list.",
                    checked = matchAudioSub,
                    onCheckedChange = {
                        matchAudioSub = it
                        trackStore.matchAudioSub = it
                    },
                )
                if (!matchAudioSub) {
                    LanguagePriorityEditor(
                        label = "Audio",
                        languages = trackPrefs.audioLanguages,
                        onChange = { updateTracks(trackPrefs.copy(audioLanguages = it)) },
                    )
                }
                LanguagePriorityEditor(
                    label = "Subtitle",
                    languages = trackPrefs.subtitleLanguages,
                    onChange = { updateTracks(trackPrefs.copy(subtitleLanguages = it)) },
                )
                ToggleRow(
                    label = "Only preferred external subtitles",
                    detail = "Keep embedded file tracks, but limit add-on subtitles to the languages above.",
                    checked = subtitlesOnlyPreferred,
                    onCheckedChange = {
                        subtitlesOnlyPreferred = it
                        trackStore.subtitlesOnlyPreferred = it
                    },
                )
                // Reject terms (Apple `stremiox.tracks.reject`): a track whose title contains any of these
                // (case-insensitive) is never auto-picked. Comma separated (e.g. "commentary, sdh").
                RejectTermsEditor(
                    terms = trackPrefs.rejectTerms,
                    onChange = { updateTracks(trackPrefs.copy(rejectTerms = it)) },
                )
                ToggleRow(
                    label = "Prefer add-on subtitles",
                    detail = "Use a matching add-on track when available; keep the built-in track if loading fails.",
                    checked = preferAddonSubtitles,
                    onCheckedChange = { preferAddonSubtitles = it; trackStore.prefersAddonSubtitles = it },
                )
                ToggleRow(
                    label = stringResource(R.string.subtitle_timing_s_name),
                    detail = stringResource(R.string.subtitle_timing_s_description),
                    checked = autoSubtitleTiming,
                    onCheckedChange = { autoSubtitleTiming = it; trackStore.autoSubtitleTiming = it },
                )
            }

            if (trackStore.canEditPriorities) key(trackStore) {
                RegionalTrackSettings(trackPrefs.regional, matchAudioSub) {
                    updateTracks(trackPrefs.copy(regional = it), localOnly = true)
                }
            }

            if (trackStore.canEditPriorities) SettingsSection(
                title = stringResource(R.string.track_priority_title),
                footer = stringResource(R.string.track_priority_detail),
            ) {
                TrackPreferences.AudioRole.entries.forEach { role ->
                    val label = when (role) {
                        TrackPreferences.AudioRole.ANY -> R.string.track_role_any
                        TrackPreferences.AudioRole.DESCRIPTION -> R.string.track_role_description
                        TrackPreferences.AudioRole.HEARING_IMPAIRED -> R.string.track_role_hearing
                    }
                    OptionRow(label = stringResource(label), detail = null, selected = trackPrefs.audioRole == role,
                        onClick = { updateTracks(trackPrefs.copy(audioRole = role)) })
                }
                ToggleRow(label = stringResource(R.string.track_default_audio),
                    detail = stringResource(R.string.track_default_audio_detail),
                    checked = trackPrefs.preferDefaultAudio,
                    onCheckedChange = { updateTracks(trackPrefs.copy(preferDefaultAudio = it)) })
                fun setSdh(prefer: Boolean, avoid: Boolean) {
                    updateTracks(trackPrefs.copy(preferSdh = prefer, regional = trackPrefs.regional.copy(avoidSdh = avoid)), localOnly = true)
                }
                OptionRow(stringResource(R.string.track_region_sdh_auto), stringResource(R.string.track_region_sdh_auto_detail),
                    !trackPrefs.preferSdh && !trackPrefs.regional.avoidSdh) { setSdh(false, false) }
                OptionRow(stringResource(R.string.track_prefer_sdh), stringResource(R.string.track_prefer_sdh_detail),
                    trackPrefs.preferSdh) { setSdh(true, false) }
                OptionRow(stringResource(R.string.track_region_sdh_avoid), stringResource(R.string.track_region_sdh_avoid_detail),
                    trackPrefs.regional.avoidSdh) { setSdh(false, true) }
            }

            SettingsSection(
                title = "Subtitles when you got your audio language",
                footer = "Forced-only shows just the foreign-dialogue captions. This is what most viewers want.",
            ) {
                TrackPreferences.ForcedPolicy.entries.forEach { policy ->
                    OptionRow(
                        label = policy.label,
                        detail = null,
                        selected = policy == trackPrefs.forcedPolicy,
                        onClick = { updateTracks(trackPrefs.copy(forcedPolicy = policy)) },
                    )
                }
                if (trackStore.canEditPriorities && trackPrefs.forcedPolicy == TrackPreferences.ForcedPolicy.FORCED) {
                    ToggleRow(label = stringResource(R.string.track_follow_audio),
                        detail = stringResource(R.string.track_follow_audio_detail),
                        checked = trackPrefs.followPlayingAudio,
                        onCheckedChange = { updateTracks(trackPrefs.copy(followPlayingAudio = it)) })
                }
            }

            if (MpvEngineFactory.isBundled) {
                SettingsSection(
                    title = "Video quality",
                    footer = videoQualityFooter(),
                ) {
                    VideoUpscaling.androidChoices.forEach { preset ->
                        OptionRow(
                            label = preset.label,
                            detail = preset.detail,
                            selected = preset == videoUpscaling,
                            onClick = {
                                videoUpscaling = preset
                                trackStore.videoUpscaling = preset
                            },
                        )
                    }
                }
            }

            SettingsSection(
                title = "Skip segments",
                footer = "Which community database to ask for intro and recap timings. VortX's own database " +
                    "is always used and needs no setting; this picks what is asked ON TOP of it.",
            ) {
                skipProviderOptions.forEach { (id, copy) ->
                    val (label, detail) = copy
                    OptionRow(
                        label = label,
                        detail = detail,
                        selected = id == skipProvider,
                        onClick = {
                            skipProvider = id
                            SkipConfig.setProvider(id)
                        },
                    )
                }
                PickerRow(
                    label = "Auto-skip intro, recap, credits & preview",
                    options = listOf(
                        0 to "Off",
                        5 to "5 seconds",
                        10 to "10 seconds",
                        15 to "15 seconds",
                        30 to "30 seconds",
                    ).map { (seconds, label) -> seconds.toString() to label },
                    selectedId = autoSkipDelaySeconds.toString(),
                    onSelect = {
                        val seconds = it.toIntOrNull() ?: return@PickerRow
                        autoSkipDelaySeconds = seconds
                        PlaybackBehaviorSettings.setAutoSkipDelaySeconds(appContext, seconds)
                    },
                )
                if (autoSkipDelaySeconds > 0 && trackStore.canEditPriorities) {
                    ToggleRow(
                        label = "Auto-skip intros",
                        detail = "For this profile on this device",
                        checked = autoSkipKinds.intro,
                        onCheckedChange = {
                            trackStore.autoSkipKinds = autoSkipKinds.copy(intro = it)
                            autoSkipKinds = trackStore.autoSkipKinds
                        },
                    )
                    ToggleRow(
                        label = "Auto-skip recaps",
                        detail = "For this profile on this device",
                        checked = autoSkipKinds.recap,
                        onCheckedChange = {
                            trackStore.autoSkipKinds = autoSkipKinds.copy(recap = it)
                            autoSkipKinds = trackStore.autoSkipKinds
                        },
                    )
                }
                Text(
                    "The countdown runs only during playback. Turning off automatic skipping keeps the manual Skip button.",
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                )
                IntroPromptSetting(trackStore, autoSkipDelaySeconds > 0 && autoSkipKinds.intro, tv)
            }

            com.vortx.android.ui.episodes.EpisodeChoiceSettings(tv)

            SettingsSection(
                title = "Library",
                footer = "Adds a title to your Library once about a minute of it has played, so the things " +
                    "you actually watch collect themselves. A title you remove by hand stays removed.",
            ) {
                ToggleRow(
                    label = "Auto-add watched to Library",
                    detail = null,
                    checked = autoAddLibrary,
                    onCheckedChange = {
                        autoAddLibrary = it
                        AutoAddLibrarySetting.setEnabled(appContext, it)
                    },
                )
            }

            if (trackStore.canEditPriorities) NetworkUseSettings(tv) { trackStore.canEditPriorities }

            SettingsSection(
                title = "Trailers",
                footer = "Sound and trailer choices apply to automatic previews for this profile on this device. " +
                    "Opening a trailer yourself still plays the usual trailer.",
            ) {
                if (tv || trackStore.canEditPriorities) {
                    ToggleRow(
                        label = "Autoplay trailers",
                        detail = null,
                        checked = if (tv) autoplayTrailers else autoplay.phoneEnabled,
                        onCheckedChange = {
                            if (tv) {
                                autoplayTrailers = it
                                trackStore.autoplayTrailers = it
                            } else updateAutoplay(autoplay.copy(phoneEnabled = it))
                        },
                    )
                }
                if (trackStore.canEditPriorities) {
                    ToggleRow(
                        label = "Autoplay with sound",
                        detail = stringResource(R.string.preview_sound_detail),
                        checked = autoplay.sound,
                        onCheckedChange = { updateAutoplay(autoplay.copy(sound = it)) },
                    )
                    BrowseChoice(
                        tv, stringResource(R.string.preview_delay), autoplay.delay,
                        PreviewDelay.entries.map { option ->
                            option to if (option == PreviewDelay.AUTO) stringResource(R.string.preview_delay_auto)
                            else stringResource(R.string.preview_delay_seconds, option.millis / 1_000)
                        },
                    ) { updateAutoplay(autoplay.copy(delay = it)) }
                    BrowseChoice(
                        tv, stringResource(R.string.preview_framing), autoplay.framing,
                        listOf(PreviewFraming.FIT to stringResource(R.string.preview_fit),
                            PreviewFraming.FILL to stringResource(R.string.preview_fill),
                            PreviewFraming.ZOOM to stringResource(R.string.preview_zoom)),
                    ) { updateAutoplay(autoplay.copy(framing = it)) }
                    if (autoplay.framing != PreviewFraming.FIT) BrowseChoice(
                        tv, stringResource(R.string.preview_focal), autoplay.focal,
                        listOf(PreviewFocal.CENTER to stringResource(R.string.preview_center),
                            PreviewFocal.TOP to stringResource(R.string.preview_top),
                            PreviewFocal.BOTTOM to stringResource(R.string.preview_bottom),
                            PreviewFocal.LEFT to stringResource(R.string.preview_left),
                            PreviewFocal.RIGHT to stringResource(R.string.preview_right)),
                    ) { updateAutoplay(autoplay.copy(focal = it)) }
                    PickerRow(
                        label = "Which trailer to autoplay",
                        options = TrailerAutoplayOrder.entries.map { it.storageValue to it.label },
                        selectedId = autoplay.order.storageValue,
                        onSelect = { updateAutoplay(autoplay.copy(order = TrailerAutoplayOrder.fromStorage(it))) },
                    )
                    ToggleRow(
                        label = "Teasers only",
                        detail = "Keep the artwork on screen if there is no matching teaser.",
                        checked = autoplay.teasersOnly,
                        onCheckedChange = { updateAutoplay(autoplay.copy(teasersOnly = it)) },
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { trailerLanguageDialog = true }
                        .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        "Trailer language",
                        style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                    )
                    Text(
                        trailerLanguage.takeIf { it.isNotEmpty() }?.let { AppLanguage.name(it) } ?: "App language",
                        style = VortXTheme.type.label.copy(color = VortXTheme.colors.accent),
                    )
                }
            }

            if (trailerLanguageDialog) {
                AlertDialog(
                    onDismissRequest = { trailerLanguageDialog = false },
                    confirmButton = { TextButton(onClick = { trailerLanguageDialog = false }) { Text("Close") } },
                    title = { Text("Trailer language", style = VortXTheme.type.cardTitle) },
                    text = {
                        LazyColumn(modifier = Modifier.heightIn(max = 420.dp)) {
                            item {
                                OptionRow(
                                    label = "App language",
                                    detail = null,
                                    selected = trailerLanguage.isEmpty(),
                                    onClick = {
                                        trailerLanguage = ""
                                        trackStore.trailerLanguage = ""
                                        trailerLanguageDialog = false
                                    },
                                )
                            }
                            items(AppLanguage.supported) { (languageCode, name) ->
                                OptionRow(
                                    label = name,
                                    detail = null,
                                    selected = trailerLanguage == languageCode,
                                    onClick = {
                                        trailerLanguage = languageCode
                                        trackStore.trailerLanguage = languageCode
                                        trailerLanguageDialog = false
                                    },
                                )
                            }
                        }
                    },
                )
            }

            SettingsSection(
                title = "Streaming cache",
                footer = "Moves the player's forward buffer to disk so a big buffer costs no memory. Any " +
                    "size is still capped against current free space, and the cache is wiped when playback " +
                    "ends. Off by default.",
            ) {
                DiskCacheSetting.pickerOptions.forEach { (bytes, label) ->
                    OptionRow(
                        label = label,
                        detail = null,
                        selected = bytes == cacheBytes,
                        onClick = {
                            cacheBytes = bytes
                            DiskCacheSetting.setStoredBytes(appContext, bytes)
                        },
                    )
                }
            }

            SettingsSection(
                title = "Performance",
                footer = performanceFooter(
                    constrained = PerformanceMode.isConstrainedDevice(appContext),
                    reduced = PerformanceMode.isReduced(appContext),
                ),
            ) {
                PerformanceMode.Override.entries.forEach { option ->
                    OptionRow(
                        label = option.label,
                        detail = null,
                        selected = option == perfOverride,
                        onClick = {
                            perfOverride = option
                            PerformanceMode.setOverride(appContext, option)
                        },
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------
// Language priority editor
// ---------------------------------------------------------------------------------------------------

@Composable
private fun LanguagePriorityEditor(
    label: String,
    languages: List<String>,
    onChange: (List<String>) -> Unit,
) {
    val colors = VortXTheme.colors
    val ordered = LanguagePriority.normalized(languages)
    val labels = TrackPreferences.commonLanguages.toMap()
    val available = TrackPreferences.commonLanguages.filterNot { (id, _) -> id in ordered }

    Column(
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Text(label, style = VortXTheme.type.label.copy(color = colors.textSecondary))
        ordered.forEachIndexed { index, language ->
            key(language) {
                val languageLabel = labels[language] ?: language.uppercase()
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(VortXTheme.radius.card))
                        .background(colors.control)
                        .padding(VortXTheme.spacing.xs),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    Text(
                        "${index + 1}. $languageLabel",
                        style = VortXTheme.type.body.copy(color = colors.textPrimary),
                    )
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                    ) {
                        Chip(
                            label = "Earlier",
                            selected = false,
                            enabled = index > 0,
                            modifier = Modifier.semantics {
                                contentDescription = languageActionDescription(
                                    action = LanguagePriorityAction.EARLIER,
                                    languageLabel = languageLabel,
                                )
                            },
                            onClick = { onChange(LanguagePriority.move(ordered, index, -1)) },
                        )
                        Chip(
                            label = "Later",
                            selected = false,
                            enabled = index < ordered.lastIndex,
                            modifier = Modifier.semantics {
                                contentDescription = languageActionDescription(
                                    action = LanguagePriorityAction.LATER,
                                    languageLabel = languageLabel,
                                )
                            },
                            onClick = { onChange(LanguagePriority.move(ordered, index, 1)) },
                        )
                        Chip(
                            label = "Remove",
                            selected = false,
                            enabled = ordered.size > 1,
                            modifier = Modifier.semantics {
                                contentDescription = languageActionDescription(
                                    action = LanguagePriorityAction.REMOVE,
                                    languageLabel = languageLabel,
                                )
                            },
                            accent = colors.danger,
                            accentText = colors.danger,
                            onClick = { onChange(LanguagePriority.remove(ordered, index)) },
                        )
                    }
                }
            }
        }
        if (available.isNotEmpty()) {
            PickerRow(
                label = "Add language",
                options = available,
                selectedId = "",
                onSelect = { onChange(LanguagePriority.add(ordered, it)) },
            )
        }
    }
}

/// Comma editor for the never-auto-pick track terms (Apple `stremiox.tracks.reject`). Holds its own text
/// state so a viewer can type freely (spaces / trailing commas), splitting to trimmed lowercased non-empty
/// terms on every change. [TrackSelector.isRejected] reads these against every track title.
@Composable
private fun RejectTermsEditor(
    terms: List<String>,
    onChange: (List<String>) -> Unit,
) {
    val colors = VortXTheme.colors
    var text by remember { mutableStateOf(terms.joinToString(", ")) }
    Column(
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Text("Never auto-pick tracks named", style = VortXTheme.type.label.copy(color = colors.textSecondary))
        OutlinedTextField(
            value = text,
            onValueChange = {
                text = it
                onChange(it.split(",").map { term -> term.trim().lowercase() }.filter(String::isNotEmpty))
            },
            modifier = Modifier.fillMaxWidth(),
            placeholder = { Text("commentary, sdh") },
            singleLine = true,
            colors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = colors.accent,
                cursorColor = colors.accent,
            ),
        )
    }
}

internal enum class LanguagePriorityAction {
    EARLIER,
    LATER,
    REMOVE,
}

internal fun languageActionDescription(
    action: LanguagePriorityAction,
    languageLabel: String,
): String = when (action) {
    LanguagePriorityAction.EARLIER -> "Move $languageLabel earlier"
    LanguagePriorityAction.LATER -> "Move $languageLabel later"
    LanguagePriorityAction.REMOVE -> "Remove $languageLabel"
}

/// The crowd skip-database choices. The ids are the EXACT strings [SkipConfig.provider] stores and
/// [com.vortx.android.skip.SkipTimestampService] branches on (SkipTimestampService.kt:55-62), so a pick here
/// selects a leg that genuinely runs. "both" is first because it is the stored default.
///
/// Note "theintrodb" is [SkipTimestampService]'s `else` branch, so any unknown/legacy stored value also lands
/// there; selecting it explicitly writes the canonical id.
private val skipProviderOptions: List<Pair<String, Pair<String, String>>> = listOf(
    "both" to ("Both" to "Ask both databases. The widest coverage, and the default."),
    "theintrodb" to ("TheIntroDB" to "Ask TheIntroDB only."),
    "skipdb" to ("SkipDB" to "Ask SkipDB only."),
)

private fun performanceFooter(constrained: Boolean, reduced: Boolean): String {
    val device = if (constrained) "This device is memory-constrained" else "This device is not memory-constrained"
    val effective = if (reduced) "reduced" else "full"
    return "$device, so Auto runs the $effective path. Reduced keeps the buffer tight so a weak device " +
        "stays responsive while decoding."
}

// ---------------------------------------------------------------------------------------------------
// Building blocks
// ---------------------------------------------------------------------------------------------------
//
// SettingsSection / OptionRow / PickerRow / StepperRow now live in SettingsControls.kt so the Sources
// screen renders from the SAME controls rather than a look-alike set. Only the subtitle preview below is
// still local: it is specific to this screen and has no second caller.

/**
 * The Video quality footer. The section shows only where the built-in libmpv player is bundled (the full
 * flavour). Anime4K is named only when [choices] offers it: the full flavour's libmpv applies the bundled
 * shader chain (MpvPlayer), and the play flavour has no libmpv and offers no Anime4K.
 */
internal fun videoQualityFooter(choices: List<VideoUpscaling> = VideoUpscaling.androidChoices): String {
    val applied = "Applied by VortX Player on the next load."
    if (VideoUpscaling.ANIME4K !in choices) return applied
    return "$applied Anime4K runs on that player with its bundled shaders; if they cannot load, playback " +
        "keeps the standard picture."
}

/**
 * The Audio output footer. Only VortX Player (MpvPlayer, bundled in the full flavour) applies the chosen mode;
 * any other playback leaves the channel layout to Android's own negotiation with the TV or receiver, and the
 * play flavour has no VortX Player at all.
 */
internal fun audioOutputFooter(vortxPlayerBundled: Boolean = MpvEngineFactory.isBundled): String =
    if (vortxPlayerBundled) {
        "Applied when VortX Player plays the title. Otherwise Android matches the sound to your TV or " +
            "receiver on its own, so this setting has no effect."
    } else {
        "This edition does not include VortX Player, so this setting has no effect here. Android matches " +
            "the sound to your TV or receiver on its own."
    }

/** The current native package does not include the normaliser. Leave any old preference untouched. */
internal fun loudnessNormalizationFooter(vortxPlayerBundled: Boolean = MpvEngineFactory.isBundled): String =
    if (vortxPlayerBundled) "Automatic loudness normalisation is unavailable. VortX Player lacks the required filter."
    else "Automatic loudness normalisation is unavailable in this edition."
