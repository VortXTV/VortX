package com.vortx.android.ui.tv

import kotlin.math.roundToInt
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.runtime.rememberCoroutineScope
import com.vortx.android.VortXApplication
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.ambient.AmbientIdleController
import com.vortx.android.sources.SourceQuickFilterMemory
import com.vortx.android.BuildConfig
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.PreviewAuthRepository
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.skip.SkipConfig
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.sync.presentationKey
import com.vortx.android.ui.prefs.TabBarPrefs
import com.vortx.android.ui.prefs.VisualEffects
import com.vortx.android.ui.screens.BrowsingEffectsSettings
import com.vortx.android.ui.screens.AccountContent
import com.vortx.android.ui.screens.WatchHistoryTransferScreen
import com.vortx.android.ui.screens.AppearanceScreen
import com.vortx.android.ui.screens.HomeDiscoverSettingsScreen
import com.vortx.android.ui.screens.IntegrationsScreen
import com.vortx.android.ui.screens.MediaServersScreen
import com.vortx.android.ui.screens.MetadataKeysScreen
import com.vortx.android.ui.screens.PlaybackSettingsScreen
import com.vortx.android.ui.screens.SourcesSettingsScreen
import com.vortx.android.ui.screens.ConfiguredUsenetServersSettingsScreen
import com.vortx.android.ui.screens.ConfiguredNzbIndexerSettingsScreen
import com.vortx.android.ui.screens.loudnessNormalizationFooter
import com.vortx.android.iptv.IPTVSettingsScreen
import com.vortx.android.ui.prefs.AppearancePrefs
import com.vortx.android.ui.viewmodel.AccountViewModel
import com.vortx.android.ui.viewmodel.VortXAccountViewModel
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.screens.NewEpisodeAlertsRow
import com.vortx.android.update.UpdateAvailableBanner
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.VideoUpscaling
import com.vortx.android.player.AudioOutputMode
import com.vortx.android.player.SoundSettingsRows
import com.vortx.android.player.rememberSoundSettings
import com.vortx.android.player.AutoAddLibrarySetting
import com.vortx.android.player.BadSourceAutoRetrySetting
import com.vortx.android.player.MatchFrameRateSetting
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlaybackBehaviorSettings
import com.vortx.android.player.PlaybackKeyEditor
import com.vortx.android.player.PlayerInputSettings
import com.vortx.android.player.PlayerControlEditor
import com.vortx.android.player.rememberPlayerControlStore
import com.vortx.android.player.PerformanceMode
import com.vortx.android.player.PlayerTimeChrome
import com.vortx.android.player.PlayerTimeLabel
import com.vortx.android.player.PlayerTimeLabelSettings
import com.vortx.android.player.CaptionEditor
import com.vortx.android.player.CaptionEditPreview
import com.vortx.android.player.CaptionFontControls
import com.vortx.android.player.CaptionInk
import com.vortx.android.player.SubtitlePreview
import com.vortx.android.player.captionGroups
import com.vortx.android.player.rememberCaptionSettings
import com.vortx.android.player.savedCaptionActions
import com.vortx.android.player.SubtitleStyle
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.ProfileSelectionRequest
import com.vortx.android.profile.UserProfile
import com.vortx.android.stats.WatchStatsScreen
import com.vortx.android.stats.rememberWatchStatsViewer
import com.vortx.android.tv.TopShelfSettings
import com.vortx.android.ui.settings.LocalViewerLayout
import com.vortx.android.ui.settings.SettingsMenu
import com.vortx.android.ui.settings.SettingsOrderControls
import com.vortx.android.ui.settings.SettingsSlot
import com.vortx.android.ui.settings.rememberSettingsOrder
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.AddonPairingViewModel
import com.vortx.android.ui.viewmodel.AddonStoreViewModel
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory

/// TV Settings: a focusable 10-foot list surfacing the couch-relevant toggles PLUS the "Who's watching?"
/// profile switcher. Every playback control writes through the EXACT SAME store the phone Settings and the
/// player read: [AudioOutputMode], [PerformanceMode], [AutoAddLibrarySetting], [SubtitleStyle],
/// [TrackPreferencesStore], and [PlaybackBehaviorSettings]. A couch change and a phone change therefore
/// write the SAME value in `vortx_settings`. There are no TV-only settings keys.
///
/// Profiles opens the shared TV management route: remote Add/Edit/Delete and PIN-gated switching use
/// the existing ProfileStore and native admission, with no separate roster or history authority.
@Composable
fun TvSettingsScreen(
    repo: CatalogRepository,
    modifier: Modifier = Modifier,
    auth: AuthRepository = PreviewAuthRepository(),
    syncManager: VortXSyncManager? = null,
    // Opening a title from a Settings-nested browse surface (the Upcoming screen) routes back up to the shell's
    // shared detail flow. Default no-op keeps the screen usable in a @Preview / test.
    onItem: (MetaItem) -> Unit = {},
    onProfileSelected: (ProfileSelectionRequest) -> Unit = {},
    onImportedCollections: (() -> Unit)? = null,
    importedReturnSignal: Int = 0,
    onOpenProfilePickerTools: (() -> Unit)? = null,
    onCalendarStation: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)? = null,
    onOpenDownloads: () -> Unit,
) {
    val appContext = LocalContext.current.applicationContext
    val homeRailPreferences = remember(appContext) { HomeRailPreferences.shared(appContext) }
    val debridKeys = remember(appContext) { DebridKeys(appContext) }
    val trackStore = remember(appContext) {
        TrackPreferencesStore(appContext, PerformanceMode.isConstrainedDevice(appContext))
    }
    // The tab-visibility store is the SAME one the phone Tab bar screen and the TV shell read (TabBarPrefs,
    // keys `vortx.tabs.hide.*`); toggling here moves the exact value the rail filters on.
    val tabBarPrefs = remember(appContext) { TabBarPrefs(appContext) }
    val tabState by tabBarPrefs.state.collectAsStateWithLifecycle()
    // The crowd skip-provider choice is a preference (`stremiox.skipProvider`), the same key/default the
    // player read path uses; init is idempotent.
    LaunchedEffect(appContext) { SkipConfig.init(appContext) }
    var skipProvider by remember { mutableStateOf(SkipConfig.provider) }
    var route by remember { mutableStateOf(TvSettingsRoute.ROOT) }
    var pairingViewer by remember(repo) { mutableStateOf<Any?>(null) }
    val settingsListState = rememberLazyListState()
    val arrangement = rememberSettingsOrder(tv = true)
    val debridServicesFocus = remember { FocusRequester() }
    val addonsFocus = remember { FocusRequester() }
    val profilesFocus = remember { FocusRequester() }
    val statsFocus = remember { FocusRequester() }
    var restoreStatsFocus by remember { mutableStateOf(false) }
    var statsEntry by remember { mutableStateOf<(() -> Boolean)?>(null) }
    val importedFocus = remember { FocusRequester() }
    LaunchedEffect(importedReturnSignal) {
        if (importedReturnSignal > 0) {
            withFrameNanos { }
            try { importedFocus.requestFocus() } catch (_: IllegalStateException) { /* Filter may remove the row. */ }
        }
    }
    var restoreFocusTarget by remember { mutableStateOf<TvDebridFocusTarget?>(null) }
    var restoreAddonsFocus by remember { mutableStateOf(false) }
    var restoreProfilesFocus by remember { mutableStateOf(false) }

    // Seed each control from its store once; write through on every change. There is no reactive prefs stream
    // in these modules and none is needed -- the values are read at player load, so a write-through keeps the
    // UI and the engine in step, exactly as the phone Playback screen does.
    val captions = rememberCaptionSettings()
    val soundSettings = rememberSoundSettings(captions.viewer)
    var audioMode by remember(route, captions.viewer) { mutableStateOf(AudioOutputMode.current(appContext)) }
    var performance by remember { mutableStateOf(PerformanceMode.currentOverride(appContext)) }
    // All playback settings also edits this preference. Refresh the TV row on return.
    var autoRetry by remember(appContext, route) {
        mutableStateOf(BadSourceAutoRetrySetting.isEnabled(appContext))
    }
    var autoAdd by remember { mutableStateOf(AutoAddLibrarySetting.isEnabled(appContext)) }
    val subtitleStyle = captions.style
    var editingCaptions by remember(captions.viewer) { mutableStateOf(false) }
    var subtitlesOnlyPreferred by remember { mutableStateOf(trackStore.subtitlesOnlyPreferred) }
    var preferAddonSubtitles by remember { mutableStateOf(trackStore.prefersAddonSubtitles) }
    var autoSubtitleTiming by remember { mutableStateOf(trackStore.autoSubtitleTiming) }
    var videoUpscaling by remember { mutableStateOf(trackStore.videoUpscaling) }
    var autoSkip by remember(route) { mutableStateOf(PlaybackBehaviorSettings.autoSkip(appContext)) }
    val skipStore = remember(captions.viewer, route) { TrackPreferencesStore(appContext) }
    var autoSkipKinds by remember(skipStore) { mutableStateOf(skipStore.autoSkipKinds) }
    var directLinksOnly by remember {
        mutableStateOf(PlaybackBehaviorSettings.directLinksOnly(appContext))
    }
    // Remember filters: shown here and in Source ranking, so it re-reads whenever the route changes.
    val quickFilterMemory = remember { SourceQuickFilterMemory(appContext) }
    var rememberFilters by remember(route) { mutableStateOf(quickFilterMemory.enabled) }
    // TV-2: the Play Next "Continue Watching" row Show/Hide toggle. Seeded from the same key the publisher
    // reads; turning it off clears the published rows immediately (an on flip republishes on the next CW tick).
    var showCwOnHome by remember { mutableStateOf(TopShelfSettings.showContinueWatching(appContext)) }
    // Ambient screen (TvAmbientScreen.kt): off until the viewer turns it on; all three stay on this device.
    var ambientEnabled by remember { mutableStateOf(TvAmbientSettings.enabled(appContext)) }
    var ambientDelay by remember { mutableStateOf(TvAmbientSettings.delayMinutes(appContext)) }
    var ambientGeneric by remember { mutableStateOf(TvAmbientSettings.genericArt(appContext)) }
    // Match Frame Rate (AFR): the cheap fix. The controller ([MatchFrameRateSetting], key
    // `vortx.player.matchFrameRate`, read per play at PlayerScreen) was wired but NO UI wrote the key, so it
    // could never be turned on. This is its first (and the natural 10-foot) writer: refresh-rate matching is a
    // TV-panel setting. Same key/default as Apple, so the account restores one value.
    var matchFrameRate by remember { mutableStateOf(MatchFrameRateSetting.isEnabled(appContext)) }
    var showPlayerClock by remember { mutableStateOf(PlayerTimeLabelSettings.showClock(appContext)) }
    // A blank search displays the saved layout. Queries include hidden sections in their default order.
    var settingsQuery by remember { mutableStateOf("") }

    val store = ProfileStore.sharedOrNull()
    val activeProfile by (store?.activeProfile?.collectAsStateWithLifecycle()
        ?: remember { mutableStateOf(null) })

    if (route == TvSettingsRoute.PROFILES) {
        // Never cover the profile list or its PIN steps with the ambient screen.
        TvAmbientBlocker()
        TvProfilesScreen(onBack = { route = TvSettingsRoute.ROOT; restoreProfilesFocus = true }, onSelected = onProfileSelected, modifier = modifier)
        return
    }

    fun returnToSettingsRoot() {
        route = route.back()
        restoreFocusTarget = tvDebridFocusTarget(TvDebridFocusEvent.BACK_TO_SETTINGS)
    }

    fun returnFromAddons() {
        route = route.back()
        restoreAddonsFocus =
            tvAddonsFocusTarget(TvAddonsFocusEvent.BACK_TO_SETTINGS) == TvAddonsFocusTarget.SETTINGS_ADDONS
    }

    if (route == TvSettingsRoute.ADDON_STORE) {
        BackHandler { route = TvSettingsRoute.ADDONS }
        val storeVm: AddonStoreViewModel = viewModel<AddonStoreViewModel>(
            factory = StremioXViewModelFactory(repo = repo),
        )
        TvAddonStoreScreen(
            viewModel = storeVm,
            onBack = { route = TvSettingsRoute.ADDONS },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.ADDON_PAIRING) {
        BackHandler { route = TvSettingsRoute.ADDONS }
        val pairingVm: AddonPairingViewModel = viewModel<AddonPairingViewModel>(
            factory = StremioXViewModelFactory(repo = repo),
        )
        TvAddonPairingScreen(
            viewModel = pairingVm,
            viewerToken = pairingViewer,
            onBack = { route = TvSettingsRoute.ADDONS },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.ADDONS) {
        BackHandler { returnFromAddons() }
        val addonsVm: AddonsViewModel = viewModel<AddonsViewModel>(
            factory = StremioXViewModelFactory(repo = repo),
        )
        TvAddonsScreen(
            viewModel = addonsVm,
            onBack = ::returnFromAddons,
            onDiscover = { route = TvSettingsRoute.ADDON_STORE },
            onInstallByQr = { pairingViewer = it; route = TvSettingsRoute.ADDON_PAIRING },
            onOpenAccount = if (syncManager != null) ({ route = TvSettingsRoute.ADDON_ACCOUNT }) else null,
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.DEBRID) {
        BackHandler { returnToSettingsRoot() }
        val debridAccountIdentity = syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()
            ?.value?.presentationKey ?: "unavailable"
        TvDebridKeysScreen(
            keys = debridKeys,
            accountIdentity = debridAccountIdentity,
            onBack = ::returnToSettingsRoot,
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.WHATS_NEW) {
        TvWhatsNewScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.CUSTOMIZE_HOME) {
        TvCustomizeHomeScreen(
            preferences = homeRailPreferences,
            onBack = { route = TvSettingsRoute.ROOT },
            onAddons = { route = TvSettingsRoute.ADDONS },
            onImportedCollections = onImportedCollections,
            onItem = onItem,
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.ACCOUNT || route == TvSettingsRoute.ADDON_ACCOUNT) {
        val returnRoute = route.back()
        BackHandler { route = returnRoute }
        TvAccountRoute(
            repo = repo,
            auth = auth,
            syncManager = syncManager,
            onBack = { route = returnRoute },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.IMPORT_STREMIO) {
        BackHandler { route = TvSettingsRoute.ROOT }
        TvStremioImportRoute(
            repo = repo,
            auth = auth,
            onBack = { route = TvSettingsRoute.ROOT },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.INTEGRATIONS) {
        // Trakt / SIMKL plus the Stremio / Nuvio / list-import surfaces. The auth flows drive the singletons
        // directly; the import cards need the repository to install add-ons and register imported list rows,
        // so the screen takes [repo] -- reused verbatim from the phone.
        BackHandler { route = TvSettingsRoute.ROOT }
        IntegrationsScreen(repo = repo, onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.METADATA) {
        // TMDB / OMDB metadata keys. Self-contained like Integrations; reused verbatim from the phone.
        BackHandler { route = TvSettingsRoute.ROOT }
        MetadataKeysScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    // The deep configuration surfaces reuse the EXACT phone screens behind a D-pad route, so every control
    // reads and writes the identical `vortx_settings` keys the phone and Apple write -- a couch change and a
    // phone change are the same value. Each phone screen is self-contained (it builds its own stores) and takes
    // only an `onBack`, except Appearance (an injected `AppearancePrefs` + a Customize-Home hop) and IPTV (the
    // catalog repository), mirrored here exactly as the phone nav constructs them.
    if (route == TvSettingsRoute.APPEARANCE) {
        BackHandler { route = TvSettingsRoute.ROOT }
        AppearanceScreen(
            prefs = remember(appContext) { AppearancePrefs(appContext) },
            isTv = true,
            onCustomizeHome = { route = TvSettingsRoute.CUSTOMIZE_HOME },
            onBack = { route = TvSettingsRoute.ROOT },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.HOME_DISCOVER) {
        BackHandler { route = TvSettingsRoute.ROOT }
        HomeDiscoverSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.STREAMING_SERVICES) {
        BackHandler { route = TvSettingsRoute.ROOT }
        TvReorderServicesScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.UPCOMING) {
        BackHandler { route = TvSettingsRoute.ROOT }
        // The shared Home ViewModel already assembles the release-calendar catalogs; reuse the retained
        // instance so the Upcoming screen reflects Home's loaded state with no second data path.
        val homeFactory = StremioXViewModelFactory(
            repo = repo,
            auth = auth,
            appContext = appContext,
            homeSurface = HomeRailSurface.TV,
        )
        TvUpcomingScreen(
            viewModel = viewModel<HomeViewModel>(factory = homeFactory),
            onCalendarStation = onCalendarStation,
            onItem = onItem,
            onBack = { route = TvSettingsRoute.ROOT },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.MEDIA_SERVERS) {
        BackHandler { route = TvSettingsRoute.ROOT }
        MediaServersScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.IPTV) {
        // Live TV: add / remove M3U + Xtream playlists. Needs the catalog repository (the converter output
        // installs as a normal add-on), exactly like the phone nav's IPTVSettingsScreen call.
        BackHandler { route = TvSettingsRoute.ROOT }
        IPTVSettingsScreen(repo = repo, onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier, tv = true)
        return
    }

    if (route == TvSettingsRoute.PLAYBACK) {
        BackHandler { route = TvSettingsRoute.ROOT }
        PlaybackSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier, showPlayerTime = false) {
            onOpenDownloads()
        }
        return
    }

    if (route == TvSettingsRoute.USENET_SERVERS) {
        BackHandler { route = TvSettingsRoute.ROOT }
        ConfiguredUsenetServersSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier, showDownloadRepair = true)
        return
    }

    if (route == TvSettingsRoute.NZB_INDEXERS) {
        BackHandler { route = TvSettingsRoute.ROOT }
        ConfiguredNzbIndexerSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.SOURCES) {
        BackHandler { route = TvSettingsRoute.ROOT }
        SourcesSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (route == TvSettingsRoute.WATCH_STATS) {
        TvAmbientBlocker()
        WatchStatsScreen(
            onBack = { statsEntry = null; route = TvSettingsRoute.ROOT; restoreStatsFocus = true },
            modifier = modifier, tv = true, entryCurrent = statsEntry ?: { false },
        )
        return
    }

    if (route == TvSettingsRoute.WATCH_HISTORY) {
        BackHandler { route = TvSettingsRoute.ROOT }
        WatchHistoryTransferScreen(repo, modifier)
        return
    }

    if (route == TvSettingsRoute.BACKUP) {
        // Backup / restore IS the VortX account QR pairing on a TV (no D-pad file picker), mirroring Apple TV
        // BackupExportView / BackupImportView. Built from the SAME sync manager the Account route uses.
        BackHandler { route = TvSettingsRoute.ROOT }
        val vortxVm: VortXAccountViewModel? = if (syncManager != null) {
            viewModel(factory = StremioXViewModelFactory(repo = repo, syncManager = syncManager))
        } else {
            null
        }
        TvBackupRestoreScreen(
            vortxViewModel = vortxVm,
            onBack = { route = TvSettingsRoute.ROOT },
            modifier = modifier,
        )
        return
    }

    if (route == TvSettingsRoute.DIAGNOSTICS) {
        BackHandler { route = TvSettingsRoute.ROOT }
        TvDiagnosticsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier)
        return
    }

    if (editingCaptions && captions.available) {
        fun update(next: SubtitleStyle) {
            captions.apply(next) { SubtitleStyle.save(appContext, next) }
        }
        CaptionEditor(
            onClose = { editingCaptions = false },
            preview = {
                CaptionEditPreview(captions, false, null, ::update)
                Text(stringResource(R.string.caption_limits), style = VortXTheme.type.label)
                Text(stringResource(R.string.caption_local), style = VortXTheme.type.label)
            },
            controls = {
                @Composable fun options(title: String, values: List<Pair<String, String>>, selected: String, pick: (String) -> Unit) {
                    TvSettingsSection(title) {
                        values.forEach { (id, label) -> TvOptionRow(label, null, selected == id) { pick(id) } }
                    }
                }
                CaptionFontControls(captions, tv = true)
                options("Subtitle font", SubtitleStyle.fonts, subtitleStyle.fontId) { update(subtitleStyle.copy(fontId = it)) }
                options("Subtitle size", SubtitleStyle.sizes, subtitleStyle.sizeId) { update(subtitleStyle.copy(sizeId = it)) }
                TvSettingsSection(stringResource(R.string.caption_size)) {
                    val percent = "${(subtitleStyle.sizeScale * 100).roundToInt()}%"
                    if (subtitleStyle.sizeScale > SubtitleStyle.SIZE_SCALE_RANGE.start) {
                        TvSettingsNavigationRow(stringResource(R.string.player_subtitle_smaller), percent, onClick = {
                            update(subtitleStyle.copy(sizeScale = subtitleStyle.sizeScale - SubtitleStyle.SIZE_SCALE_STEP))
                        })
                    }
                    if (subtitleStyle.sizeScale < SubtitleStyle.SIZE_SCALE_RANGE.endInclusive) {
                        TvSettingsNavigationRow(stringResource(R.string.player_subtitle_larger), percent, onClick = {
                            update(subtitleStyle.copy(sizeScale = subtitleStyle.sizeScale + SubtitleStyle.SIZE_SCALE_STEP))
                        })
                    }
                }
                options("Subtitle color", SubtitleStyle.colors,
                    subtitleStyle.colorId.takeIf { subtitleStyle.adjustments.ink == CaptionInk.ORIGINAL }.orEmpty()) {
                    update(subtitleStyle.withBaseColor(it))
                }
                options("Subtitle brightness", SubtitleStyle.brightnessLevels.map { it.id to it.label }, subtitleStyle.brightnessId) {
                    update(subtitleStyle.copy(brightnessId = it))
                }
                options("Subtitle background", SubtitleStyle.backgrounds, subtitleStyle.backgroundId) {
                    update(subtitleStyle.copy(backgroundId = it))
                }
                captionGroups(subtitleStyle, false, captions).forEach { group ->
                    TvSettingsSection(group.title) {
                        group.choices.forEach { choice ->
                            TvOptionRow(choice.title, null, choice.selected) { update(choice.next) }
                        }
                    }
                }
                TvSettingsSection(stringResource(R.string.caption_saved)) {
                    savedCaptionActions(captions, ::update).forEach { action ->
                        TvSettingsNavigationRow(action.title, if (action.selected) stringResource(R.string.caption_applied) else "",
                            onClick = action.run)
                    }
                    TvSettingsNavigationRow(stringResource(R.string.caption_done), "", onClick = { editingCaptions = false })
                }
            },
        )
    }

    // A section renders when the search field is blank, or when the query matches any of the section's terms
    // (its title plus the labels a viewer might type). Case-insensitive substring; trimmed. Keeps the couch
    // search dumb-simple and never hides a section the query names.
    val controlStore = rememberPlayerControlStore(captions.viewer)
    var editingControls by remember(controlStore) { mutableStateOf(false) }
    if (editingControls) PlayerControlEditor(tv = true, store = controlStore) { editingControls = false }
    var editingKeys by remember(controlStore) { mutableStateOf(false) }
    if (editingKeys) PlaybackKeyEditor(true, controlStore, PlayerInputSettings.controllerEnabled(appContext)) {
        editingKeys = false
    }
    val keyEditorLabel = stringResource(R.string.playback_keys_title)
    val keySearchTerms = stringResource(R.string.playback_keys_search)
    val controlEditorLabel = stringResource(R.string.player_controls_edit)
    val controlSearchTerms = stringResource(R.string.player_controls_search)
    val autoRetryLabel = stringResource(R.string.player_auto_retry)
    val checkTitle = stringResource(R.string.playback_check_title)
    val preshowTitle = stringResource(R.string.preshow_title)
    val sourceFocusLabel = stringResource(R.string.source_movie_focus)
    val introPromptLabel = stringResource(R.string.intro_prompt_title)
    val episodeChoiceLabel = stringResource(R.string.whole_episode_title)
    val trimmedQuery = settingsQuery.trim()
    fun show(vararg terms: String): Boolean =
        trimmedQuery.isEmpty() || terms.any { it.contains(trimmedQuery, ignoreCase = true) }

    Box(modifier = modifier.fillMaxSize()) {
        val menu = SettingsMenu<@Composable (String) -> Unit>(trimmedQuery).apply {
            section(SettingsSlot.PROFILES, stringResource(R.string.settings_order_watching), (show("who's watching", "profile", "switch profile", "pin", "kids", "add profile", "edit profile", "delete profile") ||
                (onOpenProfilePickerTools != null && show("profile picker tools", "backup restore", "verify")))) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(label = "Profiles", detail = "Switch, add, edit or delete profiles. Locked profiles require their PIN.",
                        focusRequester = profilesFocus, onClick = { route = TvSettingsRoute.PROFILES })
                    TvPinPromptSetting()
                    onOpenProfilePickerTools?.let {
                        TvSettingsNavigationRow(label = "Profile picker tools", detail = "Check a retained backup restore.",
                            onClick = it)
                    }
                }
            }

            section(SettingsSlot.ACCOUNT, stringResource(R.string.settings_order_account), show("account", "sign in", "sign-in", "stremio", "trakt", "simkl", "metadata", "tmdb", "omdb")) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "Account & sign-in",
                        detail = "Sign in to VortX by scanning a code for cross-device sync, or connect Stremio.",
                        onClick = { route = TvSettingsRoute.ACCOUNT },
                    )
                    TvSettingsNavigationRow(
                        label = "Import from Stremio",
                        detail = "Sign in to Stremio to bring in your library and add-ons.",
                        onClick = { route = TvSettingsRoute.IMPORT_STREMIO },
                    )
                    TvSettingsNavigationRow(
                        label = "Trakt & SIMKL",
                        detail = "Link either service with a code on your phone. Scrobble playback or show read-only Trakt badges on the owner’s Home posters.",
                        onClick = { route = TvSettingsRoute.INTEGRATIONS },
                    )
                    TvSettingsNavigationRow(
                        label = "Metadata keys",
                        detail = "Add your own TMDB / OMDB keys for ratings and artwork.",
                        onClick = { route = TvSettingsRoute.METADATA },
                    )
                }
            }

            section(SettingsSlot.USENET, stringResource(R.string.settings_order_usenet), show("usenet", "nntp", "server priority", "fallback", "nzb", "indexer", "nzbgeek", "newznab")) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "Usenet servers",
                        detail = "Saved NNTP servers, priority and fallback.",
                        onClick = { route = TvSettingsRoute.USENET_SERVERS },
                    )
                    TvSettingsNavigationRow(
                        label = "NZB indexers",
                        detail = "Connect NZBGeek or another Newznab indexer to your Usenet servers.",
                        onClick = { route = TvSettingsRoute.NZB_INDEXERS },
                    )
                }
            }

            section(SettingsSlot.APPEARANCE, stringResource(R.string.settings_order_appearance), show(
                    "appearance", "theme", "accent", "oled", "text size", "app language", "badge style", "badge colours",
                    "font", "gradient", "layout", "margins", "navigation", "comfort",
                    stringResource(R.string.viewer_typeface), stringResource(R.string.viewer_navigation),
                    stringResource(R.string.viewer_layout), stringResource(R.string.viewer_safe),
                    "home", "discover", "collections", "spoiler", "poster", "continue watching", "watch party",
                    "streaming", "services",
                )) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "Theme & text size",
                        detail = stringResource(R.string.badge_appearance_detail),
                        onClick = { route = TvSettingsRoute.APPEARANCE },
                    )
                    com.vortx.android.party.WatchPartySetting { label, detail, checked, change ->
                        TvToggleRow(label, detail, checked) { change(!checked) }
                    }
                    TvSettingsNavigationRow(
                        label = "Home & Discover",
                        detail = "Home rows, collections hub, and spoiler-safe mode.",
                        onClick = { route = TvSettingsRoute.HOME_DISCOVER },
                    )
                    TvSettingsNavigationRow(
                        label = "Streaming Services",
                        detail = "Choose and reorder the services in Collections.",
                        onClick = { route = TvSettingsRoute.STREAMING_SERVICES },
                    )
                    TvSettingsNavigationRow(
                        label = "Customize Home",
                        detail = "Reorder or hide Home rows",
                        onClick = { route = TvSettingsRoute.CUSTOMIZE_HOME },
                    )
                    (appContext as? com.vortx.android.VortXApplication)?.tvLists?.let { lists ->
                        val pinned by lists.pinned.collectAsStateWithLifecycle()
                        pinned?.let { displayed ->
                            TvSettingsNavigationRow(
                                label = if (displayed.cleanupPending) "Retry removing TV list" else "Remove pinned list from Android TV",
                                detail = if (displayed.cleanupPending) "Android TV did not confirm removal. Try again."
                                    else "Remove the public Collections row. Play Next stays separate.",
                                onClick = { lists.unpin(displayed) },
                            )
                        }
                    }
                    TvToggleRow(
                        label = "Continue Watching on the TV home screen",
                        detail = "Show your Continue Watching titles on the Android TV Play Next row.",
                        checked = showCwOnHome,
                        onToggle = {
                            val next = !showCwOnHome
                            showCwOnHome = next
                            TopShelfSettings.setShowContinueWatching(appContext, next)
                        },
                    )
                }
            }

            section(SettingsSlot.AMBIENT, stringResource(R.string.ambient_setting_title), show("ambient", "screen saver", "screensaver", "idle", "dim", "artwork", "appearance")) { title ->
                TvSettingsSection(title) {
                    TvToggleRow(
                        label = stringResource(R.string.ambient_setting_title),
                        detail = stringResource(R.string.ambient_setting_detail),
                        checked = ambientEnabled,
                        onToggle = {
                            val next = !ambientEnabled
                            ambientEnabled = next
                            TvAmbientSettings.setEnabled(appContext, next)
                        },
                    )
                    if (ambientEnabled) {
                        TvToggleRow(
                            label = stringResource(R.string.ambient_generic_title),
                            detail = stringResource(R.string.ambient_generic_detail),
                            checked = ambientGeneric,
                            onToggle = {
                                val next = !ambientGeneric
                                ambientGeneric = next
                                TvAmbientSettings.setGenericArt(appContext, next)
                            },
                        )
                    }
                }
            }

            if (ambientEnabled) section(SettingsSlot.DELAY, stringResource(R.string.ambient_delay_title), show("ambient", "screen saver", "screensaver", "idle", "dim", "artwork", "appearance", "delay", "minutes", "start")) { title ->
                TvSettingsSection(title) {
                    AmbientIdleController.DELAY_CHOICES.forEach { minutes ->
                        TvOptionRow(
                            label = stringResource(R.string.ambient_delay_choice, minutes),
                            detail = null,
                            selected = minutes == ambientDelay,
                            onClick = {
                                ambientDelay = minutes
                                TvAmbientSettings.setDelayMinutes(appContext, minutes)
                            },
                        )
                    }
                }
            }

            section(SettingsSlot.LIBRARY, stringResource(R.string.settings_order_library), show("library", "auto-add", "watched", "new episode", "alerts", "notifications", "reminders", "quiet hours", "daily limit", "upcoming", "coming soon", "imported", "collections", "xperience")) { title ->
                TvSettingsSection(title) {
                    onImportedCollections?.let { open ->
                        TvSettingsNavigationRow(label = stringResource(R.string.xperience_title),
                            detail = stringResource(R.string.xperience_settings_detail),
                            onClick = open, focusRequester = importedFocus)
                    }
                    TvSettingsNavigationRow(
                        label = stringResource(R.string.tv_upcoming_title),
                        detail = stringResource(R.string.tv_upcoming_navigation_description),
                        onClick = { route = TvSettingsRoute.UPCOMING },
                    )
                    TvToggleRow(
                        label = "Auto-add watched to Library",
                        detail = "Adds a title once about a minute has played. A title you remove by hand stays removed.",
                        checked = autoAdd,
                        onToggle = {
                            val next = !autoAdd
                            autoAdd = next
                            AutoAddLibrarySetting.setEnabled(appContext, next)
                        },
                    )
                    NewEpisodeAlertsRow(
                        tv = true,
                        toggle = { label, detail, checked, change ->
                            TvToggleRow(label, detail, checked) { change(!checked) }
                        },
                        entry = { open ->
                            TvSettingsNavigationRow(stringResource(R.string.reminders_title),
                                stringResource(R.string.reminders_detail), onClick = open)
                        },
                    )
                }
            }

            section(SettingsSlot.SERVICES, stringResource(R.string.tv_settings_section_services), show(
                    "services", "add-ons", "addons", "debrid", "api keys",
                    "media server", "plex", "jellyfin", "emby", "live tv", "iptv", "m3u", "xtream",
                )) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = stringResource(R.string.addons_title),
                        detail = stringResource(R.string.addon_health_tv_navigation_description),
                        onClick = { route = TvSettingsRoute.ADDONS },
                        focusRequester = addonsFocus,
                    )
                    TvSettingsNavigationRow(
                        label = stringResource(R.string.tv_debrid_services_title),
                        detail = stringResource(R.string.tv_debrid_services_navigation_description),
                        onClick = { route = TvSettingsRoute.DEBRID },
                        focusRequester = debridServicesFocus,
                    )
                    TvSettingsNavigationRow(
                        label = "Media servers",
                        detail = "Connect Plex, Jellyfin, or Emby.",
                        onClick = { route = TvSettingsRoute.MEDIA_SERVERS },
                    )
                    TvSettingsNavigationRow(
                        label = "Live TV (IPTV)",
                        detail = "Add an M3U or Xtream playlist as channels.",
                        onClick = { route = TvSettingsRoute.IPTV },
                    )
                }
            }

            section(SettingsSlot.PLAYBACK, stringResource(R.string.settings_order_playback), show(
                    "playback", "player", checkTitle, preshowTitle, "preshow", "cinema", "still watching", "seek", "volume", "default volume",
                    keyEditorLabel, keySearchTerms, controlEditorLabel, controlSearchTerms, "customize player controls", "reorder player controls",
                    autoRetryLabel, "auto retry", "auto-retry", "automatic retry", "failed stream",
                    "gamepad", "game controller", "skip forward", "skip back", "chapter",
                    "audio description", "hearing", "sdh", "forced", "track priorities", "subtitle language",
                    stringResource(R.string.track_region_title), "anime", "original language", "region", "script",
                    stringResource(R.string.network_use), stringResource(R.string.network_save), stringResource(R.string.network_metered),
                    "match frame rate", "afr", "refresh rate", "24p", "community scrub previews",
                    "trickplay", "scrub", "trailers", "time label", "time left", "ends at", "total time", "clock",
                )) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "All playback settings",
                        detail = stringResource(R.string.playback_check_tv_detail),
                        onClick = { route = TvSettingsRoute.PLAYBACK },
                    )
                    if (controlStore.editable) TvSettingsNavigationRow(
                        label = controlEditorLabel,
                        detail = stringResource(R.string.player_controls_detail),
                        onClick = { editingControls = true },
                    )
                    if (controlStore.editable) TvSettingsNavigationRow(
                        label = keyEditorLabel,
                        detail = stringResource(R.string.playback_keys_detail),
                        onClick = { editingKeys = true },
                    )
                    TvToggleRow(
                        label = autoRetryLabel,
                        detail = stringResource(R.string.player_auto_retry_detail),
                        checked = autoRetry,
                        onToggle = {
                            val next = !autoRetry
                            BadSourceAutoRetrySetting.setEnabled(appContext, next)
                            autoRetry = BadSourceAutoRetrySetting.isEnabled(appContext)
                        },
                    )
                    // Match Frame Rate: the toggle that was missing. Its controller reads the same key per
                    // play; this is its first writer. A no-op on panels that expose no matching mode.
                    TvToggleRow(
                        label = "Match Frame Rate",
                        detail = "Switch the TV to the video's refresh rate so 24p film runs judder-free.",
                        checked = matchFrameRate,
                        onToggle = {
                            val next = !matchFrameRate
                            matchFrameRate = next
                            MatchFrameRateSetting.setEnabled(appContext, next)
                        },
                    )
                    // The time beside the progress bar and the clock in the player controls (device-local, the
                    // same keys as the phone, Apple and the web). The TV player has no hold to speed up yet.
                    TvPlayerTimeLabelChoice()
                    TvToggleRow(
                        label = stringResource(R.string.player_time_setting_clock),
                        detail = stringResource(R.string.player_time_setting_clock_description),
                        checked = showPlayerClock,
                        onToggle = {
                            val next = !showPlayerClock
                            showPlayerClock = next
                            PlayerTimeLabelSettings.setShowClock(appContext, next)
                        },
                    )
                }
            }

            section(SettingsSlot.AUDIO, stringResource(if (MpvEngineFactory.isBundled) R.string.settings_order_audio
                else R.string.sound_settings_title), (MpvEngineFactory.isBundled || soundSettings != null) &&
                show("audio output", "audio", "sound", "passthrough", "night", "volume limit", stringResource(R.string.sound_settings_search))) { title ->
                TvSettingsSection(title) {
                    if (MpvEngineFactory.isBundled) AudioOutputMode.entries.forEach { mode ->
                        TvOptionRow(
                            label = mode.label,
                            detail = mode.detail,
                            selected = mode == audioMode,
                            onClick = {
                                audioMode = mode
                                AudioOutputMode.setCurrent(appContext, mode)
                            },
                        )
                    }
                    SoundSettingsRows(soundSettings, audioMode) { label, detail, checked, change ->
                        TvToggleRow(label, detail, checked, change)
                    }
                }
            }

            section(SettingsSlot.LOUDNESS, stringResource(R.string.settings_order_loudness), show("loudness", "normalization", "audio", "sound")) { title ->
                TvSettingsSection(title) {
                    Text(loudnessNormalizationFooter(), style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary))
                }
            }

            section(SettingsSlot.CAPTIONS, stringResource(R.string.caption_preview), show("subtitle", "subtitles", "caption", "subtitle color", "subtitle brightness", "subtitle font",
                    "subtitle size", "subtitle background", "position", "opacity", "bold", "outline", "saved styles")) { title ->
                TvSettingsSection(title) {
                    SubtitlePreview(style = subtitleStyle)
                    if (captions.available) {
                        TvSettingsNavigationRow(stringResource(R.string.caption_edit),
                            stringResource(R.string.caption_limits), onClick = { editingCaptions = true })
                    } else {
                        Text(stringResource(R.string.caption_unavailable))
                    }
                }
            }

            section(SettingsSlot.EXTERNAL_SUBTITLES, stringResource(R.string.settings_order_external_subtitles), show("subtitle", "subtitles", "external subtitles", "preferred", "automatic subtitle timing")) { title ->
                TvSettingsSection(title) {
                    TvToggleRow(
                        label = "Prefer add-on subtitles",
                        detail = "Use a matching add-on track when available; keep the built-in track if loading fails.",
                        checked = preferAddonSubtitles,
                        onToggle = {
                            preferAddonSubtitles = !preferAddonSubtitles
                            trackStore.prefersAddonSubtitles = preferAddonSubtitles
                        },
                    )
                    TvToggleRow(
                        label = stringResource(R.string.subtitle_timing_s_name),
                        detail = stringResource(R.string.subtitle_timing_s_description),
                        checked = autoSubtitleTiming,
                        onToggle = {
                            autoSubtitleTiming = !autoSubtitleTiming
                            trackStore.autoSubtitleTiming = autoSubtitleTiming
                        },
                    )
                    TvToggleRow(
                        label = "Only preferred external subtitles",
                        detail = "Keep embedded tracks, but limit add-on subtitles to your preferred languages.",
                        checked = subtitlesOnlyPreferred,
                        onToggle = {
                            subtitlesOnlyPreferred = !subtitlesOnlyPreferred
                            trackStore.subtitlesOnlyPreferred = subtitlesOnlyPreferred
                        },
                    )
                }
            }

            if (MpvEngineFactory.isBundled) {
                section(SettingsSlot.VIDEO, stringResource(R.string.settings_order_video), show("video quality", "upscaling", "quality")) { title ->
                    TvSettingsSection(title) {
                        VideoUpscaling.androidChoices.forEach { preset ->
                            TvOptionRow(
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
            }

            section(SettingsSlot.SOURCES, stringResource(R.string.settings_order_sources), show(
                    "source selection", "sources", "source ranking", "quality preset", "size cap",
                    "min quality", "max quality", "add-on order", "regex", "stated quality", "direct links",
                    "remember filters", "filters", stringResource(R.string.source_guide_setting), sourceFocusLabel, "focus", "look up", "quick view",
                )) { title ->
                TvSettingsSection(title) {
                    com.vortx.android.ui.components.MovieFocusSwitch { checked, change ->
                        TvToggleRow(sourceFocusLabel, stringResource(R.string.source_movie_focus_detail), checked) { change(!checked) }
                    }
                    TvSettingsNavigationRow(
                        label = "Source ranking",
                        detail = "Quality preset, type priority, size cap, min/max quality, add-on order, regex.",
                        onClick = { route = TvSettingsRoute.SOURCES },
                    )
                    TvToggleRow(
                        label = "Direct links only",
                        detail = "Hide unresolved torrents; keep direct, resolved debrid, and media-server links.",
                        checked = directLinksOnly,
                        onToggle = {
                            directLinksOnly = !directLinksOnly
                            PlaybackBehaviorSettings.setDirectLinksOnly(appContext, directLinksOnly)
                        },
                    )
                    TvToggleRow(
                        label = stringResource(R.string.source_remember_filters_title),
                        detail = stringResource(R.string.source_remember_filters_detail),
                        checked = rememberFilters,
                        onToggle = {
                            val next = !rememberFilters
                            quickFilterMemory.setEnabled(next)
                            rememberFilters = next
                        },
                    )
                }
            }

            section(SettingsSlot.SKIP, stringResource(R.string.settings_order_skip), show("skip", "skip segments", "intro", "recap", "credits", "preview", introPromptLabel,
                    "earlier", "later", "delay", "timing", episodeChoiceLabel, "episodes", "filler", "up next")) { title ->
                TvSettingsSection(title) {
                    TvToggleRow(
                        label = "Skip automatically",
                        detail = "Turn off automatic skipping to keep only the manual Skip button.",
                        checked = autoSkip,
                        onToggle = {
                            autoSkip = !autoSkip
                            PlaybackBehaviorSettings.setAutoSkip(appContext, autoSkip)
                        },
                    )
                    if (autoSkip && skipStore.canEditPriorities) {
                        TvToggleRow(
                            label = "Auto-skip intros",
                            detail = "For this profile on this device",
                            checked = autoSkipKinds.intro,
                            onToggle = {
                                skipStore.autoSkipKinds = autoSkipKinds.copy(intro = !autoSkipKinds.intro)
                                autoSkipKinds = skipStore.autoSkipKinds
                            },
                        )
                        TvToggleRow(
                            label = "Auto-skip recaps",
                            detail = "For this profile on this device",
                            checked = autoSkipKinds.recap,
                            onToggle = {
                                skipStore.autoSkipKinds = autoSkipKinds.copy(recap = !autoSkipKinds.recap)
                                autoSkipKinds = skipStore.autoSkipKinds
                            },
                        )
                    }
                    com.vortx.android.ui.components.IntroPromptSetting(skipStore, autoSkip && autoSkipKinds.intro, tv = true)
                    com.vortx.android.ui.episodes.EpisodeChoiceSettings(tv = true)
                }
            }

            section(SettingsSlot.PROVIDER, stringResource(R.string.settings_order_provider), show("skip", "skip provider", "theintrodb", "skipdb", "database")) { title ->
                TvSettingsSection(title) {
                    tvSkipProviderOptions.forEach { (id, copy) ->
                        TvOptionRow(
                            label = copy.first,
                            detail = copy.second,
                            selected = id == skipProvider,
                            onClick = {
                                skipProvider = id
                                SkipConfig.setProvider(id)
                            },
                        )
                    }
                }
            }

            section(SettingsSlot.TABS, stringResource(R.string.settings_order_tabs), show("tabs", "tab bar", "discover", "live tv", "library", "search")) { title ->
                TvSettingsSection(title) {
                    TvToggleRow(
                        label = "Show Discover tab",
                        detail = null,
                        checked = !tabState.hideDiscover,
                        onToggle = { tabBarPrefs.setDiscoverVisible(tabState.hideDiscover) },
                    )
                    TvToggleRow(
                        label = "Show Live TV tab",
                        detail = "Channels from your installed Live TV add-ons.",
                        checked = !tabState.hideLive,
                        onToggle = { tabBarPrefs.setLiveVisible(tabState.hideLive) },
                    )
                    TvToggleRow(
                        label = "Show Library tab",
                        detail = null,
                        checked = !tabState.hideLibrary,
                        onToggle = { tabBarPrefs.setLibraryVisible(tabState.hideLibrary) },
                    )
                    TvToggleRow(
                        label = "Show Search tab",
                        detail = "Home and Settings always stay. Hiding the current tab returns you to Home.",
                        checked = !tabState.hideSearch,
                        onToggle = { tabBarPrefs.setSearchVisible(tabState.hideSearch) },
                    )
                }
            }

            section(SettingsSlot.PERFORMANCE, stringResource(R.string.settings_order_performance), show("performance", "battery", "smoothness", "power")) { title ->
                TvSettingsSection(title) {
                    PerformanceMode.Override.entries.forEach { option ->
                        TvOptionRow(
                            label = option.label,
                            detail = null,
                            selected = option == performance,
                            onClick = {
                                performance = option
                                PerformanceMode.setOverride(appContext, option)
                            },
                        )
                    }
                }
            }

            section(SettingsSlot.EFFECTS, stringResource(R.string.settings_order_effects), show("effects", "performance", "animation", "glass", "blur", "backdrop", "artwork", "smoothness", "lightweight", "battery", "ambient")) { title ->
                // Each one Auto (follows Performance) or an explicit choice; applies as you move around.
                TvSettingsSection(title) {
                    BrowsingEffectsSettings(tv = true)
                    TvEffectChoice(
                        title = "Focus backdrop",
                        detail = "The art of the title you focus fills the screen. Still swaps it without a fade; Off keeps a plain background and only the details change.",
                        key = VisualEffects.KEY_BACKDROP,
                        options = listOf("auto" to "Auto", "animated" to "Animated", "still" to "Still", "off" to "Off"),
                    )
                    TvEffectChoice(
                        title = "Glass and blur",
                        detail = "Off draws solid surfaces instead of translucent glass, which is much lighter to render.",
                        key = VisualEffects.KEY_GLASS,
                        options = listOf("auto" to "Auto", "on" to "On", "off" to "Off"),
                    )
                    TvEffectChoice(
                        title = "Animations",
                        detail = "Off removes fades, the slow backdrop pan and autoplaying hero trailers.",
                        key = VisualEffects.KEY_MOTION,
                        options = listOf("auto" to "Auto", "on" to "On", "off" to "Off"),
                    )
                    TvEffectChoice(
                        title = "Artwork",
                        detail = "HD caps backdrops at 1080p on a 4K TV, so each one loads faster and uses less memory.",
                        key = VisualEffects.KEY_ARTWORK,
                        options = listOf("auto" to "Auto", "full" to "Full quality", "hd" to "HD"),
                    )
                }
            }

            rememberWatchStatsViewer()?.let { viewer ->
                val detail = stringResource(R.string.stats_entry)
                section(SettingsSlot.STATS, stringResource(R.string.settings_order_stats),
                    show(detail, "watch stats", "history", "calendar", "year", "episode")) { title ->
                    TvSettingsSection(title) {
                        TvSettingsNavigationRow(label = stringResource(R.string.stats_open), detail = detail,
                            focusRequester = statsFocus, onClick = {
                                if (viewer.current()) {
                                    statsEntry = viewer.current
                                    route = TvSettingsRoute.WATCH_STATS
                                }
                            })
                    }
                }
            }

            section(SettingsSlot.HISTORY, stringResource(R.string.settings_order_history), show("watch history", "export", "import", "csv", "json", "progress")) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "Watch history",
                        detail = "Export or import CSV and JSON files with a document picker.",
                        onClick = { route = TvSettingsRoute.WATCH_HISTORY },
                    )
                }
            }

            section(SettingsSlot.BACKUP, stringResource(R.string.settings_order_restore), show("backup", "restore", "back up", "export", "import", "sync", "qr", "code")) { title ->
                TvSettingsSection(title) {
                    TvSettingsNavigationRow(
                        label = "Backup & Restore",
                        detail = "Scan a code to back up to, or restore from, your VortX account.",
                        onClick = { route = TvSettingsRoute.BACKUP },
                    )
                }
            }

            section(SettingsSlot.ABOUT, stringResource(R.string.settings_order_about), show("about", "diagnostics", "logging", "log", "version", "what's new", "whats new", "update", "beta", "stable",
                stringResource(R.string.settings_order_news), stringResource(R.string.update_notices_entry, BuildConfig.VERSION_NAME))) { title ->
                TvSettingsSection(title) {
                    // The passive "update available" banner (sideloaded, no store channel). Renders nothing
                    // when up to date or dismissed. Select to review the release notes.
                    UpdateAvailableBanner()
                    TvSettingsNavigationRow(
                        label = "Diagnostics",
                        detail = "Diagnostic logging, log export, and device info for support.",
                        onClick = { route = TvSettingsRoute.DIAGNOSTICS },
                    )
                    TvSettingsNavigationRow(
                        label = stringResource(R.string.settings_order_news),
                        detail = if (activeProfile?.isKids == false) stringResource(R.string.update_notices_entry, BuildConfig.VERSION_NAME)
                            else "VortX ${BuildConfig.VERSION_NAME}",
                        onClick = { route = TvSettingsRoute.WHATS_NEW },
                    )
                }
            }
        }
        val viewer = LocalViewerLayout.current
        val simple = viewer?.value?.simple == true
        val visible = menu.visible(arrangement.layout, if (simple) viewer.expanded else arrangement.showAll,
            searching = trimmedQuery.isNotEmpty(), simple = simple)
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            state = settingsListState,
            contentPadding = PaddingValues(TvDimens.edge),
            verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
        ) {
            item { TvProfileHeader(activeProfile) }

            item {
                TvSettingsSearchField(query = settingsQuery, onQueryChange = { settingsQuery = it })
            }

            item(key = "arrange") {
                Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    SettingsOrderControls(arrangement, menu, searching = trimmedQuery.isNotEmpty(),
                        clearSearch = { settingsQuery = "" }) { label, detail, focus, open ->
                        TvSettingsNavigationRow(label, detail, onClick = open, focusRequester = focus)
                    }
                }
            }
            visible.forEach { section ->
                item(key = section.slot.id) { section.body(section.title) }
            }
            if (trimmedQuery.isEmpty()) item { TvSettingsFootnote() }
        }
        LaunchedEffect(restoreStatsFocus) {
            if (restoreStatsFocus) {
                val position = visible.indexOfFirst { it.slot == SettingsSlot.STATS }
                if (position >= 0) {
                    settingsListState.scrollToItem(position + 3)
                    for (attempt in 1..3) {
                        withFrameNanos { }
                        if (runCatching { statsFocus.requestFocus() }.getOrDefault(false)) break
                    }
                }
                restoreStatsFocus = false
            }
        }
        LaunchedEffect(restoreProfilesFocus) {
            if (restoreProfilesFocus) {
                val position = visible.indexOfFirst { it.slot == SettingsSlot.PROFILES }
                if (position >= 0) {
                    // Header, search and the permanent editor precede the arranged sections.
                    settingsListState.scrollToItem(position + 3)
                    for (attempt in 1..3) {
                        withFrameNanos { }
                        if (runCatching { profilesFocus.requestFocus() }.getOrDefault(false)) break
                    }
                }
                restoreProfilesFocus = false
            }
        }
    }

    LaunchedEffect(restoreFocusTarget) {
        if (restoreFocusTarget == TvDebridFocusTarget.DEBRID_SERVICES) {
            var restored = false
            repeat(3) {
                if (!restored) {
                    restored = runCatching { debridServicesFocus.requestFocus() }.getOrDefault(false)
                    if (!restored) withFrameNanos { }
                }
            }
            if (restored) restoreFocusTarget = null
        }
    }

    LaunchedEffect(restoreAddonsFocus) {
        if (restoreAddonsFocus) {
            var restored = false
            repeat(3) {
                if (!restored) {
                    restored = runCatching { addonsFocus.requestFocus() }.getOrDefault(false)
                    if (!restored) withFrameNanos { }
                }
            }
            if (restored) restoreAddonsFocus = false
        }
    }
}

internal enum class TvSettingsRoute {
    ROOT,
    PROFILES,
    ADDONS,
    ADDON_STORE,
    ADDON_PAIRING,
    ADDON_ACCOUNT,
    DEBRID,
    WHATS_NEW,
    CUSTOMIZE_HOME,
    ACCOUNT,
    IMPORT_STREMIO,
    INTEGRATIONS,
    METADATA,
    APPEARANCE,
    HOME_DISCOVER,
    STREAMING_SERVICES,
    UPCOMING,
    MEDIA_SERVERS,
    IPTV,
    PLAYBACK,
    SOURCES,
    USENET_SERVERS,
    NZB_INDEXERS,
    WATCH_STATS,
    WATCH_HISTORY,
    BACKUP,
    DIAGNOSTICS;

    internal fun back(): TvSettingsRoute = when (this) {
        // Routes opened by Add-ons return there.
        ADDON_STORE, ADDON_PAIRING, ADDON_ACCOUNT -> ADDONS
        else -> ROOT
    }
}

/// The active profile, shown large above the switcher (avatar + name + a Kids marker), so "who is watching"
/// is legible at ten feet and the Kids badge confirms the content guard is engaged.
@Composable
private fun TvProfileHeader(profile: UserProfile?) {
    val colors = VortXTheme.colors
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(text = profile?.avatar ?: "🍿", style = VortXTheme.type.hero)
        Spacer(Modifier.width(VortXTheme.spacing.md))
        Column(Modifier.weight(1f)) {
            Text(text = profile?.name ?: "VortX", style = VortXTheme.type.sectionTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(
                text = if (profile?.isKids == true) "Kids profile · active" else "Active profile",
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
        }
    }
}

/// A titled group: the eyebrow header over a stack of focusable rows. The 10-foot analogue of the phone
/// `SettingsSection`, minus the glass card (the rows carry their own focus surface here).
@Composable
private fun TvSettingsSection(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text(
            text = title.uppercase(),
            style = VortXTheme.type.eyebrow.copy(color = VortXTheme.colors.textTertiary),
            modifier = Modifier.padding(start = VortXTheme.spacing.xs),
        )
        Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) { content() }
    }
}

/// One focusable radio option, the tv-Surface 10-foot analogue of the phone `OptionRow`. The [RadioButton]
/// is a pure indicator (onClick = null); the whole row is the target, so the D-pad selects it in one press
/// and a focus ring makes the target unambiguous from the couch. Carries the store's own [detail] copy.
/// One Effects and performance control: its name and what it does, then a radio row per choice, written
/// straight to the device-local effects store.
@Composable
private fun TvEffectChoice(title: String, detail: String, key: String, options: List<Pair<String, String>>) {
    val context = LocalContext.current.applicationContext
    var stored by remember(key) { mutableStateOf(VisualEffects.stored(context, key)) }
    Column(
        modifier = Modifier.padding(start = VortXTheme.spacing.xs, top = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(title, style = VortXTheme.type.cardTitle.copy(color = VortXTheme.colors.textPrimary))
        Text(detail, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
    }
    options.forEach { (value, label) ->
        TvOptionRow(label = label, detail = null, selected = stored == value) {
            stored = value
            VisualEffects.set(context, key, value)
        }
    }
}

/// The player time label choice (Total, Time left, Ends at) as radio rows, like [TvEffectChoice]. The player
/// switches it too: Select on the time in the controls.
@Composable
private fun TvPlayerTimeLabelChoice() {
    val context = LocalContext.current.applicationContext
    var mode by remember { mutableStateOf(PlayerTimeLabelSettings.mode(context)) }
    Column(
        modifier = Modifier.padding(start = VortXTheme.spacing.xs, top = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            stringResource(R.string.player_time_setting_label),
            style = VortXTheme.type.cardTitle.copy(color = VortXTheme.colors.textPrimary),
        )
        Text(
            stringResource(R.string.player_time_setting_label_description),
            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
        )
    }
    PlayerTimeLabel.Mode.entries.forEach { option ->
        TvOptionRow(label = stringResource(PlayerTimeChrome.modeNameRes(option)), detail = null, selected = option == mode) {
            mode = option
            PlayerTimeLabelSettings.setMode(context, option)
        }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvOptionRow(label: String, detail: String?, selected: Boolean, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    Surface(
        onClick = onClick,
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {
                role = Role.RadioButton
                this.selected = selected
            },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = colors.control,
            contentColor = colors.textPrimary,
            focusedContainerColor = colors.control,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.02f),
        border = ClickableSurfaceDefaults.border(
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            RadioButton(
                selected = selected,
                onClick = null,
                colors = RadioButtonDefaults.colors(
                    selectedColor = colors.accent,
                    unselectedColor = colors.textTertiary,
                ),
            )
            Spacer(Modifier.width(VortXTheme.spacing.md))
            Column {
                Text(
                    text = label,
                    style = VortXTheme.type.body.copy(
                        color = if (selected) colors.textPrimary else colors.textSecondary,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                    ),
                )
                if (detail != null) {
                    Text(
                        text = detail,
                        style = VortXTheme.type.label.copy(color = colors.textTertiary),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

@Composable
private fun TvPinPromptSetting() {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val store = ProfileStore.sharedOrNull() ?: return
    val roster = store.pickerRoster.collectAsStateWithLifecycle().value ?: return
    val active = roster.profiles.singleOrNull { it.id == roster.activeID } ?: return
    if (!active.hasPin || roster.needsSelection || store.needsPicker) return
    val stored = androidx.compose.runtime.key(roster) { rememberTvPinPrompt(app, roster) } ?: return
    val expected = TvPinPrompt.digest(roster.account.id, active.id)
    var enabled by remember(roster) { mutableStateOf(stored == expected) }
    var busy by remember(roster) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val manager = app.syncManager
    fun current() = app.isPickerRosterCurrent(manager, roster) && !store.needsPicker &&
        store.profiles === roster.profiles && store.active === active
    TvToggleRow(label = stringResource(R.string.tv_pin_prompt_setting),
        detail = stringResource(R.string.tv_pin_prompt_detail), checked = enabled) {
        if (!busy && current()) {
            val next = !enabled
            busy = true
            scope.launch {
                try {
                    val saved = withContext(Dispatchers.IO) { TvPinPrompt.set(app, roster, next, ::current) }
                    if (saved && current()) enabled = next
                } finally { busy = false }
            }
        }
    }
}

/// One focusable on/off row, the tv-Surface 10-foot analogue of the phone `ToggleRow`. The [Switch] is a
/// pure indicator; the row is the target.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvToggleRow(label: String, detail: String?, checked: Boolean, onToggle: () -> Unit) {
    val colors = VortXTheme.colors
    Surface(
        onClick = onToggle,
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {
                role = Role.Switch
                toggleableState = if (checked) ToggleableState.On else ToggleableState.Off
            },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = colors.control,
            contentColor = colors.textPrimary,
            focusedContainerColor = colors.control,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.02f),
        border = ClickableSurfaceDefaults.border(
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = label,
                    style = VortXTheme.type.body.copy(
                        color = if (checked) colors.textPrimary else colors.textSecondary,
                        fontWeight = if (checked) FontWeight.SemiBold else FontWeight.Normal,
                    ),
                )
                if (detail != null) {
                    Text(
                        text = detail,
                        style = VortXTheme.type.label.copy(color = colors.textTertiary),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            Spacer(Modifier.width(VortXTheme.spacing.md))
            Switch(
                checked = checked,
                onCheckedChange = null,
                colors = SwitchDefaults.colors(
                    checkedTrackColor = colors.accent,
                    uncheckedTrackColor = colors.surface3,
                ),
            )
        }
    }
}

/// A focusable nested-settings destination. The entire surface is one D-pad target.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvSettingsNavigationRow(
    label: String,
    detail: String,
    onClick: () -> Unit,
    focusRequester: FocusRequester? = null,
) {
    val colors = VortXTheme.colors
    Surface(
        onClick = onClick,
        modifier = Modifier
            .fillMaxWidth()
            .then(
                if (focusRequester != null) {
                    Modifier.focusRequester(focusRequester)
                } else {
                    Modifier
                },
            ),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = colors.control,
            contentColor = colors.textPrimary,
            focusedContainerColor = colors.control,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.02f),
        border = ClickableSurfaceDefaults.border(
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp),
        ) {
            Text(label, style = VortXTheme.type.body.copy(fontWeight = FontWeight.SemiBold))
            Text(
                detail,
                style = VortXTheme.type.label.copy(color = colors.textTertiary),
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/// The 10-foot settings search field. Its query drives the `show` filter in [TvSettingsScreen], so typing
/// narrows the list to matching sections and clearing it returns to the saved layout. A plain
/// Material [OutlinedTextField] is D-pad-focusable and raises the on-screen keyboard on select, the same field
/// the TV debrid-keys screen already uses on the couch.
@Composable
private fun TvSettingsSearchField(query: String, onQueryChange: (String) -> Unit) {
    val colors = VortXTheme.colors
    OutlinedTextField(
        value = query,
        onValueChange = onQueryChange,
        modifier = Modifier.fillMaxWidth(),
        label = { Text("Search settings") },
        singleLine = true,
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = colors.accent,
            unfocusedBorderColor = colors.hairline,
            cursorColor = colors.accent,
        ),
    )
}

/// An honest pointer to what is NOT here: the deep settings surfaces that stay on the phone/tablet app for
/// now. Named rather than hidden, so a tester knows where to reach them.
@Composable
private fun TvSettingsFootnote() {
    Text(
        text = "Library transfer is managed in the VortX phone and tablet app.",
        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
        modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.sm),
    )
}

/// The crowd skip-database choices. The ids are the EXACT strings [SkipConfig.provider] stores (and that
/// [com.vortx.android.skip.SkipTimestampService] selects a leg from), matching the phone
/// PlaybackSettingsScreen's `skipProviderOptions` and the Apple `SkipTimestampService.provider` values.
/// "both" is first because it is the stored default.
private val tvSkipProviderOptions: List<Pair<String, Pair<String, String>>> = listOf(
    "both" to ("Both" to "Ask both databases. The widest coverage, and the default."),
    "theintrodb" to ("TheIntroDB" to "Ask TheIntroDB only."),
    "skipdb" to ("SkipDB" to "Ask SkipDB only."),
)

/// The account / sign-in route: the 10-foot [TvLoginScreen] built with the SAME view models the phone Settings
/// rows drive. The VortX side ([VortXAccountViewModel]) needs the app-process [VortXSyncManager] and is only
/// built when one is available; the Stremio side ([AccountViewModel]) rides the shared [AuthRepository].
@Composable
internal fun TvAccountRoute(
    repo: CatalogRepository,
    auth: AuthRepository,
    syncManager: VortXSyncManager?,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val stremioVm: AccountViewModel = viewModel(
        factory = StremioXViewModelFactory(repo = repo, auth = auth),
    )
    val vortxVm: VortXAccountViewModel? = if (syncManager != null) {
        viewModel(factory = StremioXViewModelFactory(repo = repo, syncManager = syncManager))
    } else {
        null
    }
    TvLoginScreen(
        vortxViewModel = vortxVm,
        stremioViewModel = stremioVm,
        onBack = onBack,
        modifier = modifier,
    )
}

/// The Import-from-Stremio route: the phone [AccountContent] (Stremio sign-in / import, driven by the shared
/// [AccountViewModel] over [AuthRepository]) inside 10-foot chrome. Reused verbatim so the import flow and its
/// credential handling can never drift from the phone.
@Composable
private fun TvStremioImportRoute(
    repo: CatalogRepository,
    auth: AuthRepository,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    BackHandler { onBack() }
    val stremioVm: AccountViewModel = viewModel(
        factory = StremioXViewModelFactory(repo = repo, auth = auth),
    )
    Column(
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg),
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            Text("Import from Stremio", style = VortXTheme.type.sectionTitle)
            Text(
                "Sign in to your Stremio account to import its library and add-ons. VortX stays your " +
                    "primary account.",
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
            )
        }
        AccountContent(
            viewModel = stremioVm,
            modifier = Modifier.widthIn(max = TvDimens.formMaxWidth).fillMaxWidth(),
        )
    }
}
