package com.vortx.android.ui

import com.vortx.android.ui.components.liveBackupAccess
import com.vortx.android.ui.components.rememberLiveBackupMenu
import com.vortx.android.iptv.LiveBackupMenu
import com.vortx.android.ui.components.LiveBackupButton
import com.vortx.android.iptv.LiveChannelVisit
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.ui.components.playerChannelSteps
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.config.RemoteConfig
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.DurableWatchReclaimCoordinator
import com.vortx.android.data.DurableWatchedPlaybackReceipt
import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PreviewAuthRepository
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.deeplink.VortXDeepLink
import com.vortx.android.deeplink.VortXDeepLinkEvent
import com.vortx.android.deeplink.admit
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadedPolicyWitness
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.downloads.WatchedDownloadReclaimRequest
import com.vortx.android.engine.StreamRanking
import com.vortx.android.library.LibraryAutoAdd
import com.vortx.android.moat.WatchSignalClient
import com.vortx.android.model.AuthState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.downloads.isDownloadedPlaybackOwnerCurrent
import com.vortx.android.downloads.isDownloadedPlaybackAdmissionCurrent
import com.vortx.android.downloads.nextDownloadedPlayback
import com.vortx.android.downloads.DownloadedContinueWatchingResult
import com.vortx.android.downloads.refreshDownloadedPlaybackAdmission
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.model.StreamSource
import com.vortx.android.player.atSourceSwitchPosition
import com.vortx.android.player.episodeRetryStart
import com.vortx.android.player.AutoAddLibrarySetting
import com.vortx.android.player.BadSourceAutoRetrySetting
import com.vortx.android.player.BingePrefetchConfig
import com.vortx.android.player.downloadedEndEpisode
import com.vortx.android.player.UpNextOverlay
import com.vortx.android.player.canObserveLocalBuffering
import com.vortx.android.player.rememberEpisodeEnd
import com.vortx.android.player.NextEpisodePreloadPolicy
import com.vortx.android.player.NextEpisodePreloadTaskOwner
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerEpisodeHistoryIdentity
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.player.PlayerScreen
import com.vortx.android.player.PrivatePlayer
import com.vortx.android.player.PlayerSourceMenu
import com.vortx.android.ui.components.rememberSourceGuide
import com.vortx.android.player.PlayerBrowseHost
import com.vortx.android.player.allowsPostPlay
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.player.queue.PlaybackQueueState
import com.vortx.android.player.queue.PlaybackQueueToken
import com.vortx.android.player.queue.PlaybackQueueRouteRetirement
import com.vortx.android.ui.components.PlaybackQueueSheet
import com.vortx.android.ui.screens.SavedPlaylistScreen
import com.vortx.android.ui.components.rememberPlaybackQueuePresentation
import com.vortx.android.player.PlayerEpisodeHandoffRequest
import com.vortx.android.player.advancePlayerEpisodeHistory
import com.vortx.android.preshow.preshowPreview
import com.vortx.android.profile.ProfileStore
import com.vortx.android.BuildConfig
import com.vortx.android.VortXApplication
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.party.WatchPartyToolbarIcon
import com.vortx.android.party.rememberWatchPartyRoom
import com.vortx.android.profile.ProfileSelectionHandoff
import com.vortx.android.profile.ProfilePickerEntry
import com.vortx.android.profile.profilePickerEntry
import com.vortx.android.ui.profilepicker.PickerProfilesUnavailable
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.components.LocalCardTrailerPlayer
import com.vortx.android.ui.components.rememberFailedTrailer
import com.vortx.android.ui.components.LocalSavedPosters
import com.vortx.android.ui.components.rememberSavedPosters
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.profilepicker.ProfileSelectionSurface
import com.vortx.android.ui.profilepicker.PickerFileRecoveryLanding
import com.vortx.android.ui.profilepicker.PickerRestoreStatusLanding
import com.vortx.android.ui.profilepicker.pickerRestoreStatusEntryAction
import com.vortx.android.ui.profilepicker.pickerRestoreStatusEntryCurrent
import com.vortx.android.ui.profilepicker.ProfilePickerAccountHost
import com.vortx.android.ui.profilepicker.rememberPickerAccountModel
import com.vortx.android.ui.profilepicker.rememberPickerFileRecoveryPause
import com.vortx.android.ui.profilepicker.currentPickerDiagnosticExportAllowed
import com.vortx.android.ui.profilepicker.ProfilePickerToolsHost
import com.vortx.android.ui.viewmodel.rememberPickerToolsModel
import com.vortx.android.ui.profilepicker.ProfileSelectionOrigin
import com.vortx.android.ui.profilepicker.ProfileSelectionPresentation
import com.vortx.android.ui.randompick.QuickWatchRequest
import com.vortx.android.ui.randompick.RandomTitlePlayRequest
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.update.UpdatePromptHost
import com.vortx.android.ui.components.VortXMark
import com.vortx.android.ui.components.Wordmark
import com.vortx.android.ui.gallery.GalleryScreen
import com.vortx.android.ui.prefs.AppearancePrefs
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.prefs.TabBarPrefs
import com.vortx.android.ui.prefs.TabSlot
import com.vortx.android.ui.screens.AccountScreen
import com.vortx.android.ui.screens.AddonPairingScreen
import com.vortx.android.ui.screens.AddonStoreScreen
import com.vortx.android.ui.screens.AddonsScreen
import com.vortx.android.ui.screens.AppearanceScreen
import com.vortx.android.stats.WatchStatsScreen
import com.vortx.android.ui.screens.BackupRestoreScreen
import com.vortx.android.ui.screens.DiagnosticsSettingsScreen
import com.vortx.android.ui.screens.CustomizeHomeScreen
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.screens.CinemaQuickViewScreen
import com.vortx.android.ui.screens.DebridKeysScreen
import com.vortx.android.ui.screens.DebridLibraryScreen
import com.vortx.android.ui.screens.DetailScreen
import com.vortx.android.ui.screens.DiscoverScreen
import com.vortx.android.ui.screens.DownloadQueueScreen
import com.vortx.android.ui.screens.DownloadsScreen
import com.vortx.android.ui.screens.HomeDiscoverSettingsScreen
import com.vortx.android.ui.screens.HomeCatalogBrowseScreen
import com.vortx.android.ui.screens.HomeCatalogSnapshotBrowseScreen
import com.vortx.android.ui.screens.HomeScreen
import com.vortx.android.ui.screens.IntegrationsScreen
import com.vortx.android.ui.screens.LiveScreen
import com.vortx.android.ui.screens.LibraryScreen
import com.vortx.android.ui.screens.LibraryTransferScreen
import com.vortx.android.ui.screens.XperienceCollectionsEntry
import com.vortx.android.ui.screens.MediaServersScreen
import com.vortx.android.ui.screens.MergedDiscoverSearchScreen
import com.vortx.android.ui.screens.MetadataKeysScreen
import com.vortx.android.ui.screens.PosterStyleScreen
import com.vortx.android.ui.screens.PreviouslyWatchedScreen
import com.vortx.android.ui.screens.PlaybackSettingsScreen
import com.vortx.android.ui.screens.ProfilesScreen
import com.vortx.android.ui.screens.SearchScreen
import com.vortx.android.ui.search.PlayLinkEntry
import com.vortx.android.ui.search.PlayLinkScreen
import com.vortx.android.ui.screens.SettingsScreen
import com.vortx.android.ui.screens.TabBarScreen
import com.vortx.android.iptv.IPTVSettingsScreen
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.ui.screens.SourcesSettingsScreen
import com.vortx.android.ui.screens.ConfiguredUsenetServersSettingsScreen
import com.vortx.android.ui.screens.ConfiguredNzbIndexerSettingsScreen
import com.vortx.android.ui.screens.UnifiedSignInScreen
import com.vortx.android.ui.screens.signInDiagnosticAccess
import com.vortx.android.ui.screens.WhatsNewScreen
import com.vortx.android.ui.screens.WhosWatchingScreen
import com.vortx.android.ui.screens.WatchlistScreen
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.sync.presentationKey
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.settings.LocalViewerLayout
import com.vortx.android.ui.settings.ViewerLayout
import com.vortx.android.ui.settings.ViewerSettingsVisit
import com.vortx.android.ui.theme.viewerFocusRing
import com.vortx.android.ui.theme.viewerCanvas
import com.vortx.android.ui.theme.NavigationIcon
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxMenuChoice
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.glassFill
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.network.HomeWithPinnedFolders
import com.vortx.android.ui.theme.vortxGlassPanel
import com.vortx.android.ui.theme.vortxGlassStrip
import com.vortx.android.ui.viewmodel.AccountViewModel
import com.vortx.android.ui.viewmodel.AddonPairingViewModel
import com.vortx.android.ui.viewmodel.AddonStoreViewModel
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.DiscoverViewModel
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.HomeCatalogBrowseViewModel
import com.vortx.android.ui.viewmodel.HomeCatalogTarget
import com.vortx.android.ui.viewmodel.LibraryViewModel
import com.vortx.android.ui.viewmodel.LibraryLandingViewModel
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.ui.viewmodel.SearchViewModel
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory
import com.vortx.android.ui.viewmodel.VortXAccountViewModel
import com.vortx.android.ui.viewmodel.rememberDetailSourceRevision
import com.vortx.android.ui.viewmodel.rememberReplacingViewModelStoreOwner
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch

/// Auto-add fires at ~60s of playback, matching Apple's `d >= 60` at PlayerScreen.swift:972 and
/// TVPlayerView.swift:810. Expressed in ms because Android reports position in ms.
private const val AUTO_ADD_AFTER_MS = 60_000L

internal fun detailViewModelKey(
    prefix: String,
    typeId: String,
    mediaId: String,
    ownerEpoch: String,
    preferredEpisode: PreferredEpisode? = null,
): String = "$prefix-$typeId-$mediaId-$ownerEpoch-episode-${detailEpisodeRouteKey(preferredEpisode)}"

/** Makes a route hint part of the ViewModel lifetime without parsing display-only captions. */
internal fun detailEpisodeRouteKey(preferredEpisode: PreferredEpisode?): String {
    val hint = preferredEpisode ?: return "none"
    val identity = hint.videoIdentity.orEmpty()
    return "${hint.season}:${hint.episode}:${identity.length}:$identity" + if (hint.upNext) ":up" else ""
}

private enum class Tab(
    val label: String,
    val icon: ImageVector,
    val slot: TabSlot,
) {
    HOME("Home", VortXIcons.home, TabSlot.HOME),
    DISCOVER("Discover", VortXIcons.discover, TabSlot.DISCOVER),
    LIVE("Live TV", VortXIcons.live, TabSlot.LIVE),
    LIBRARY("Library", VortXIcons.library, TabSlot.LIBRARY),
    SEARCH("Search", VortXIcons.search, TabSlot.SEARCH),
    ADDONS("Add-ons", VortXIcons.addon, TabSlot.ADDONS),
    SETTINGS("Settings", VortXIcons.settings, TabSlot.SETTINGS),
}

/// The touch app: adaptive tab chrome around one persistent content and detail route owner.
/// [repo] defaults to the offline preview source; the real stremio-core engine is injected here (from
/// `VortXApplication`), with no change to any screen; every screen consumes a ViewModel, and every
/// ViewModel depends only on [CatalogRepository] (or, for the account screen, [AuthRepository]).
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VortXApp(
    repo: CatalogRepository = PreviewCatalogRepository(),
    auth: AuthRepository = PreviewAuthRepository(),
    // The app-process VortX account + sync engine (VortXApplication.syncManager). Null in @Previews and
    // when the manager could not be stood up (keystore failure): the VortX Account settings row is then
    // hidden and everything else is unchanged -- sync is off the critical path by design.
    syncManager: VortXSyncManager? = null,
    deepLinkEvent: VortXDeepLinkEvent? = null,
    onDeepLinkHandled: (VortXDeepLinkEvent) -> Unit = {},
) {
    val liveFileRecoveryPause = syncManager?.pickerFileRecoveryPaused
    val fileRecoveryPausedNow = rememberPickerFileRecoveryPause(liveFileRecoveryPause)
    val appContext = LocalContext.current.applicationContext
    val vortxSessionUi by (
        syncManager?.sessionUiState?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf<VortXSyncManager.SessionUiState?>(null) }
    )
    // The next episodes this device prepared for Up next go when the account signs out.
    val preparedPickPurge = remember(appContext) {
        com.vortx.android.ui.viewmodel.PreparedEpisodePickSignOutPurge {
            com.vortx.android.ui.viewmodel.PreparedEpisodePickStore(appContext).forgetAll()
        }
    }
    LaunchedEffect(vortxSessionUi) { preparedPickPurge.observe(vortxSessionUi) }
    val profileStore = ProfileStore.sharedOrNull()
    val app = appContext as? VortXApplication
    val nativePickerHost = app != null && repo !is PreviewCatalogRepository
    val pickerRoster = rememberAdmittedPickerRoster(app, profileStore, syncManager, vortxSessionUi)
    val pickerEntry = profilePickerEntry(nativePickerHost,
        vortxSessionUi == VortXSyncManager.SessionUiState.SignedOut, pickerRoster)
    val activeProfile by (
        profileStore?.activeProfile?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf(null) }
    )
    // The manager publishes the exact owner generation with session changes. Detail only uses it
    // as a screen key; playback and credentials still perform their own owner admission.
    val debridOwnerEpoch = syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()
        ?.value?.presentationKey ?: "unknown"
    val debridCredentialRevision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()
    val latestSourceRevision by SourceSettingsRevision.observe(appContext).collectAsStateWithLifecycle()
    val detailViewer = profileStore?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val appearancePrefs = remember(appContext) { AppearancePrefs(appContext) }
    val tabBarPrefs = remember(appContext) { TabBarPrefs(appContext) }
    val appearance by appearancePrefs.state.collectAsStateWithLifecycle()
    val hiddenTabs by tabBarPrefs.state.collectAsStateWithLifecycle()

    val accentId = activeProfile?.accentID ?: appearance.accentId
    val oled = activeProfile?.oled ?: appearance.oled
    val textScale = (activeProfile?.textScale ?: appearance.textScale)
        .takeIf { it.isFinite() }
        ?.coerceIn(AppearancePrefs.TEXT_SCALE_MIN, AppearancePrefs.TEXT_SCALE_MAX)
        ?: AppearancePrefs.TEXT_SCALE_DEFAULT
    val deviceDensity = LocalDensity.current

    var playing by remember { mutableStateOf<Playable?>(null) }
    // Session-only route chosen on Detail. It rides source retries and episode advances inside the same
    // player, but every non-detail launch below explicitly resets it to Automatic. No preference store is
    // mutated, so one title's choice cannot become the next title's global default.
    var playingEngineOverride by remember {
        mutableStateOf(PlayerLaunchPolicy.defaultPreference(MpvEngineFactory.isBundled))
    }
    val automaticEngineFor: (Playable) -> PlayerEngineRouter.Override = { candidate ->
        PlayerLaunchPolicy.effectivePreference(
            requested = PlayerEngineRouter.Override.AUTO,
            playable = candidate,
            mpvAvailable = MpvEngineFactory.isBundled,
        )
    }
    // "Still watching?" binge streak: consecutive auto-advanced episodes with no manual play between
    // them, so the player can raise the prompt at the binge boundary (Apple `consecutiveAutoAdvances`).
    // Incremented on each Up Next AUTO-advance (countdown expiry), reset on any manual play. A one-element
    // holder so bumping it never itself recomposes.
    val autoAdvanceStreak = remember { intArrayOf(0) }
    // The catalog meta of the title currently in [playing], captured at the moment play starts. This is
    // the Android analogue of Apple's `curMeta` (`PlaybackMeta`): [Playable] itself carries only the
    // resolved stream (url/flags/mediaRef), never the library identity, so the auto-add seam below would
    // otherwise have nothing to add. Bound explicitly at each play entrypoint rather than read off the
    // `detail` slot, so an entrypoint with no catalog title (a local download) can never inherit a stale
    // detail and auto-add the WRONG title. Null = an ad-hoc play, which auto-add skips (fail-soft, and
    // exactly what Apple's `let m = curMeta` does).
    var playingMeta by remember { mutableStateOf<MetaDetail?>(null) }

    CompositionLocalProvider(
        LocalCardTrailerPlayer provides if (!nativePickerHost || playing != null || activeProfile?.isKids != false ||
            profileStore?.needsPicker != false || fileRecoveryPausedNow()) null else { trailer ->
            if (playing == null && trailer.isTrailer && !fileRecoveryPausedNow()) {
                playingEngineOverride = automaticEngineFor(trailer)
                playingMeta = null
                autoAdvanceStreak[0] = 0
                playing = trailer
            }
        },
        LocalSavedPosters provides rememberSavedPosters(repo, pickerRoster),
        LocalDensity provides Density(
            density = deviceDensity.density,
            fontScale = deviceDensity.fontScale * textScale.toFloat(),
        ),
    ) {
        VortXTheme(
            accentId = accentId,
            oled = oled,
            useViewerLayout = playing == null && !fileRecoveryPausedNow(),
        ) {
            // WHY audit R02: save enum identity, not ordinal, so shell selection survives process death safely.
            var savedTabName by rememberSaveable { mutableStateOf(Tab.HOME.name) }
            var savedHomeModeName by rememberSaveable { mutableStateOf(CinemaHomeMode.FEATURED.name) }
            val requestedTab = Tab.entries.first { it.slot == cinemaStoredTabSlot(savedTabName) }
            val requestedHomeMode = CinemaHomeMode.entries.firstOrNull { it.name == savedHomeModeName } ?: CinemaHomeMode.FEATURED
            // SD-2: the combined Discover+Search surface folds Search into Discover, so the standalone
            // Search tab is dropped from the bar while the pref is on (Apple `visibleTabs`).
            val homeDiscoverPrefs = remember(appContext) { HomeDiscoverPreferences(appContext) }
            var mergeDiscoverSearch by remember { mutableStateOf(homeDiscoverPrefs.mergeDiscoverSearch) }
            var mergeHomeDiscover by remember { mutableStateOf(homeDiscoverPrefs.mergeHomeDiscover) }
            var cinemaQuickView by remember { mutableStateOf(homeDiscoverPrefs.cinemaQuickView) }
            val route = cinemaTabRoute(requestedTab.slot, requestedHomeMode, hiddenTabs, mergeHomeDiscover, mergeDiscoverSearch)
            val tab = Tab.entries.first { it.slot == route.tab }
            val homeMode = route.homeMode
            val visibleSlots = cinemaVisibleTabs(hiddenTabs, mergeHomeDiscover, mergeDiscoverSearch)
            val visibleTabs = Tab.entries.filter { it.slot in visibleSlots }
        // WHY audit R02: save only the stable route strings, then rehydrate through the deep-link target hook.
        var savedDetailId by rememberSaveable { mutableStateOf<String?>(null) }
        // A playlist-specific visit must not restore its station ID as an unrestricted title.
        var backupDetail by remember(activeProfile) { mutableStateOf<MetaItem?>(null) }
        var savedDetailType by rememberSaveable { mutableStateOf<String?>(null) }
        var savedDetailEpisodeSeason by rememberSaveable { mutableStateOf<Int?>(null) }
        var savedDetailEpisodeNumber by rememberSaveable { mutableStateOf<Int?>(null) }
        var savedDetailEpisodeIdentity by rememberSaveable { mutableStateOf<String?>(null) }
        var liveDetailEpisode by remember { mutableStateOf<PreferredEpisode?>(null) }
        var liveDetailAdmission by remember { mutableStateOf<com.vortx.android.home.ContinueWatchingAdmission?>(null) }
        var unavailableContinueWatching by remember { mutableStateOf<String?>(null) }
        val savedDetailPreferredEpisode = remember(
            savedDetailEpisodeSeason,
            savedDetailEpisodeNumber,
            savedDetailEpisodeIdentity,
        ) {
            if (savedDetailEpisodeSeason != null && savedDetailEpisodeNumber != null) {
                PreferredEpisode(
                    season = savedDetailEpisodeSeason!!,
                    episode = savedDetailEpisodeNumber!!,
                    videoIdentity = savedDetailEpisodeIdentity,
                )
            } else {
                null
            }
        }
        val detail = remember(savedDetailId, savedDetailType, savedDetailPreferredEpisode, liveDetailEpisode,
            liveDetailAdmission, backupDetail) {
            backupDetail?.let { return@remember it }
            val peer = liveDetailAdmission?.peerTarget
            val restoredType = peer?.type ?: MediaType.entries.firstOrNull { it.id == savedDetailType }
            val routeId = peer?.id ?: savedDetailId
            if (restoredType != null && !routeId.isNullOrEmpty()) {
                VortXDeepLink(restoredType, routeId).toMetaItem().copy(
                    preferredEpisode = liveDetailEpisode ?: savedDetailPreferredEpisode,
                    continueWatchingAdmission = liveDetailAdmission,
                )
            } else {
                null
            }
        }
        var preshowMovie by remember(activeProfile) { mutableStateOf<MetaItem?>(null) }
        var pendingDirectResumeTarget by remember { mutableStateOf<ContinueWatchingRequest?>(null) }
        // The title page visit a VortX link opened, so that page takes the link's time. Any other route forgets it.
        var linkRoute by remember { mutableStateOf<com.vortx.android.deeplink.VortXLinkRoute?>(null) }
        // A picker Play is not a Continue Watching resume. Its complete, session-only witness remains
        // live after consumption so the resolver's immutable admission callback can still reject it.
        var pendingRandomTitlePlayRequest by remember { mutableStateOf<RandomTitlePlayRequest?>(null) }
        var pendingQueueToken by remember { mutableStateOf<PlaybackQueueToken?>(null) }
        var pendingQueueAccepted by remember { mutableStateOf(false) }
        var pendingQueueAutomatic by remember { mutableStateOf(false) }
        var showPlaybackQueue by remember { mutableStateOf(false) }
        var savedPlaylistOwner by remember { mutableStateOf<ContinueWatchingOwner?>(null) }
        var savedPlaylistStore by remember { mutableStateOf<com.vortx.android.playlists.SavedPlaylistStore?>(null) }
        val openDetail: (MetaItem?) -> Boolean = open@{ item ->
            if (fileRecoveryPausedNow()) return@open false
            if (item?.continueWatchingAdmission?.isCurrent() == false) return@open false
            if (item?.continueWatchingUnavailableMessage != null) {
                unavailableContinueWatching = "${item.name}\n\n${item.continueWatchingUnavailableMessage}"
                return@open false
            }
            // Every ordinary Detail route revokes any previous one-shot direct-resume request. Direct
            // Continue Watching callers install their exact target immediately after opening it.
            pendingDirectResumeTarget = null
            linkRoute = null
            pendingRandomTitlePlayRequest = null
            pendingQueueToken = null
            pendingQueueAccepted = false
            pendingQueueAutomatic = false
            showPlaybackQueue = false
            savedPlaylistOwner = null
            backupDetail = null
            preshowMovie = item?.preshowPreview()
            liveDetailAdmission = item?.continueWatchingAdmission
            // A stopped peer row must be selected again after recreation. A plain restored title
            // would lose both its viewer check and the exact episode requirement.
            val persistentItem = item.takeIf { liveDetailAdmission?.peerTarget == null }
            savedDetailId = persistentItem?.id
            savedDetailType = persistentItem?.type?.id
            liveDetailEpisode = item?.preferredEpisode.takeIf { liveDetailAdmission != null }
            // Remote hints are session-only. Activity restoration preserves the ordinary title route,
            // but neither its hint nor the capability can be restored without the original authority.
            val saveableHint = com.vortx.android.home.saveableContinueWatchingEpisode(item?.preferredEpisode, liveDetailAdmission)
            savedDetailEpisodeSeason = saveableHint?.season
            savedDetailEpisodeNumber = saveableHint?.episode
            savedDetailEpisodeIdentity = saveableHint?.videoIdentity
            true
        }
        var detailGeneration by remember { mutableStateOf(0L) }
        var liveVisit by remember(activeProfile) { mutableStateOf<LiveChannelVisit?>(null) }
        val openDirectResume: (MetaItem) -> Unit = resume@{ item ->
            if (!openDetail(item)) return@resume
            detailGeneration += 1
            pendingDirectResumeTarget = ContinueWatchingRequest.capture(appContext, item, detailGeneration)
            pendingDirectResumeTarget?.let { liveDetailAdmission = it.item.continueWatchingAdmission }
        }
        val sourceSettingsRevision = rememberDetailSourceRevision(
            latestSourceRevision, playing?.isTrailer == false, detailGeneration, detailViewer,
        )
        // Keep the mounted player. Each new delivery still validates its own live credentials.
        val detailDeliveryRevision = rememberDetailSourceRevision(
            debridCredentialRevision, playing?.isTrailer == false, detailGeneration, detailViewer,
        )
        val detailSourceEpoch = "$debridOwnerEpoch:$detailDeliveryRevision:$sourceSettingsRevision"
        val detailVmOwner = rememberReplacingViewModelStoreOwner(
            (detail?.let {
                "${it.type}:${it.id}:${detailEpisodeRouteKey(it.preferredEpisode)}:$detailSourceEpoch:${it.continueWatchingAdmission?.let(System::identityHashCode)}"
            } ?: "no-detail:$detailSourceEpoch") + ":route-$detailGeneration",
            viewer = detailViewer,
        )
        var showGallery by remember { mutableStateOf(false) }
        var showAccount by remember { mutableStateOf(false) }
        var showVortxAccount by remember { mutableStateOf(false) }
        var showAddons by rememberSaveable { mutableStateOf(false) }
        // Nested under Add-ons: the community store browser and the Install-by-QR pairing sheet. Checked
        // BEFORE the showAddons overlay so they render on top, and cleared on Back to reveal Add-ons.
        var showAddonStore by rememberSaveable { mutableStateOf(false) }
        var addonPairingViewer by remember(repo) { mutableStateOf<Any?>(null) }
        var showIntegrations by remember { mutableStateOf(false) }
        var showMediaServers by remember { mutableStateOf(false) }
        var showDownloads by remember { mutableStateOf(false) }
        var showWatchlist by remember { mutableStateOf(false) }
        var showSmartCollections by remember { mutableStateOf(false) }
        var showNetworkShares by remember { mutableStateOf(false) }
        var showPreviouslyWatched by remember { mutableStateOf(false) }
        var catalogBrowseTarget by remember { mutableStateOf<HomeCatalogTarget?>(null) }
        var catalogBrowseIsClientRail by remember { mutableStateOf(false) }
        var quickViewItem by remember {
            mutableStateOf<Pair<MetaItem, com.vortx.android.ui.components.MovieFocusInterest?>?>(null)
        }
        fun presentQuickView(item: MetaItem) {
            quickViewItem = item to com.vortx.android.ui.components.MovieFocusInterest.capture(appContext)
        }
        var quickWatchIdentity by remember { mutableStateOf<QuickWatchRequest?>(null) }
        // Nested under Downloads: the queue manager (reorder / concurrency / storage). Checked BEFORE the
        // showDownloads overlay so it renders on top, and cleared on Back to reveal Downloads underneath.
        var showDownloadQueue by remember { mutableStateOf(false) }
        var readyDownloadsViewer by remember { mutableStateOf<DownloadedPolicyWitness?>(null) }
        var showPlayback by remember { mutableStateOf(false) }
        var showSources by remember { mutableStateOf(false) }
        var showUsenetServers by remember { mutableStateOf(false) }
        var showNzbIndexers by remember { mutableStateOf(false) }
        var showMetadataKeys by remember { mutableStateOf(false) }
        var showPosterStyle by remember { mutableStateOf(false) }
        var showHomeDiscover by remember { mutableStateOf(false) }
        var showDebridKeys by remember { mutableStateOf(false) }
        var showDebridLibrary by remember { mutableStateOf(false) }
        var restoreDebridServicesFocus by remember { mutableStateOf(false) }
        val settingsScrollState = rememberScrollState()
        val debridServicesFocusRequester = remember { FocusRequester() }
        var showLiveTv by remember { mutableStateOf(false) }
        var showLibraryTransfer by remember { mutableStateOf(false) }
        // An explicit entry is a new original route. Only this non-authoritative ID survives process death.
        var importedCollectionsEntry by rememberSaveable { mutableStateOf<String?>(null) }
        val openImportedCollections = { importedCollectionsEntry = java.util.UUID.randomUUID().toString() }
        var showBackup by remember { mutableStateOf(false) }
        var showDiagnostics by remember { mutableStateOf(false) }
        var showProfiles by remember { mutableStateOf(false) }
        var showAppearance by remember { mutableStateOf(false) }
        var showCustomizeHome by remember { mutableStateOf(false) }
        var showTabBar by remember { mutableStateOf(false) }
        var showWatchStats by remember(activeProfile?.id, debridOwnerEpoch, pickerRoster) { mutableStateOf(false) }
        var showWhatsNew by remember { mutableStateOf(false) }
        // SD-1: the "Play a link / magnet" sheet, reachable from the top of Search.
        var showPlayLink by remember { mutableStateOf(false) }
        var showWhosWatching by remember(pickerRoster?.mount) { mutableStateOf(false) }
        val showAdmittedPicker = pickerEntry == ProfilePickerEntry.CHOOSE || (showWhosWatching && pickerRoster != null)
        val pickerUnavailable = pickerEntry == ProfilePickerEntry.UNAVAILABLE
        // SD-2: re-read "Combine Discover & Search" whenever the Home & Discover settings screen closes (the
        // only place it is toggled) so the combined surface flips without a relaunch, matching Apple's
        // reactive @AppStorage. When it turns ON while the (now-dropped) Search tab is selected, heal
        // selection to Discover -- or Home if Discover itself is hidden -- exactly like Apple's
        // `.onChange(of: mergeDiscoverSearch)` healer.
        // SD-6: per-tab re-tap tokens. The shell bumps one when the ALREADY-active tab is re-tapped, and the
        // active screen scrolls its list to the top in response (Apple `TabScrollToTop`).
        var searchReselect by remember { mutableStateOf(0) }
        var discoverReselect by remember { mutableStateOf(0) }
        var handledDeepLinkSequence by remember { mutableStateOf(Long.MIN_VALUE) }
        val latestDeepLinkEvent by rememberUpdatedState(deepLinkEvent)
        // A link waits here for a Kids profile's own Continue Watching; the wait outlives the effect restarting.
        val linkGate = remember { com.vortx.android.deeplink.VortXLinkGate() }
        val onItem: (MetaItem) -> Unit = {
            detailGeneration += 1
            openDetail(it)
        }
        fun openLiveItem(vm: LiveViewModel, item: MetaItem, stationKey: String?) {
            if (fileRecoveryPausedNow()) return
            val selected = vm.channelVisit(item, detailGeneration, stationKey) ?: return
            if (!vm.admitsChannel(selected, item)) return
            val previous = detailGeneration
            val target = selected.forLiveRoute(previous + 1, LiveTVPreferences.shared(appContext),
                liveBackupAccess(selected.owner, profileStore))
            if (target.station.exclusive && target.selectionFor(target.generation, item) != null) {
                // Clear the saveable title before entering a playlist-specific visit. An activity
                // recreation cannot safely resolve the bare station ID against the whole registry.
                if (!openDetail(null)) return
                backupDetail = target.item
                detailGeneration++
            } else onItem(item)
            if (detailGeneration != previous) liveVisit = target
        }
        val onRandomLibraryPlay: (MetaItem, () -> Boolean) -> Unit = randomPlay@{ item, gesture ->
            if (fileRecoveryPausedNow()) return@randomPlay
            val store = profileStore ?: return@randomPlay
            val profile = store.active ?: return@randomPlay
            val owner = repo.continueWatchingOwner()
            if (store.needsPicker || owner.profileId != profile.id || item.id.isBlank() ||
                (item.type != MediaType.MOVIE && item.type != MediaType.SERIES) ||
                store.active != profile || repo.continueWatchingOwner() != owner
            ) return@randomPlay
            quickViewItem = null
            quickWatchIdentity = null
            detailGeneration += 1
            openDetail(item)
            val request = RandomTitlePlayRequest(item.type, item.id, owner, profile, detailGeneration,
                randomPlay = true, providerGesture = gesture)
            pendingRandomTitlePlayRequest = request.takeIf {
                it.isCurrent(
                    currentOwner = repo.continueWatchingOwner(),
                    currentProfile = store.active,
                    needsPicker = store.needsPicker,
                    currentType = MediaType.entries.firstOrNull { type -> type.id == savedDetailType },
                    currentId = savedDetailId,
                    currentDetailGeneration = detailGeneration,
                )
            }
        }
        val onCinemaItem: (MetaItem) -> Unit = cinemaItem@{ item ->
            if (fileRecoveryPausedNow()) return@cinemaItem
            if (com.vortx.android.ui.components.cinemaCardOpensQuickView(item, cinemaQuickView)) {
                presentQuickView(item)
            } else {
                onItem(item)
            }
        }
        // A scope tied to the whole shell (not the player overlay), so the end-of-playback engine write
        // (final progress tick + Player unload) still runs after the player leaves composition.
        val appScope = rememberCoroutineScope()
        val queueDeparture = remember { PlaybackQueueRouteRetirement() }
        // The cold-launch profile picker sits ABOVE everything: on a shared account it answers "who is
        // watching" before any content renders. It self-dismisses when the store has nothing to pick.
        val pickerAccountModel = rememberPickerAccountModel(syncManager)
        val restoreExclusion = (appContext as? com.vortx.android.VortXApplication)
            ?.pickerAccountFileRestoreExclusion(syncManager)
        val pickerToolsModel = rememberPickerToolsModel(syncManager, externalRestore = restoreExclusion)
        val pickerToolsState by pickerToolsModel.state.collectAsStateWithLifecycle()
        val pickerFileRecoveryPaused = fileRecoveryPausedNow()
        LaunchedEffect(pickerFileRecoveryPaused) {
            if (!pickerFileRecoveryPaused) return@LaunchedEffect
            queueDeparture.retire()
            unavailableContinueWatching = null
            showPlaybackQueue = false
            savedPlaylistOwner = null
            savedPlaylistStore = null
            pendingDirectResumeTarget = null
            pendingRandomTitlePlayRequest = null
            pendingQueueToken = null
            pendingQueueAccepted = false
            pendingQueueAutomatic = false
        }
        val pickerAccountOpen by (pickerAccountModel?.pickerPresentationOpen?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf(false) })
        // A clean zero/one-profile launch may skip the ordinary picker. Give it an explicit cold entry.
        var dismissedFileRecoveryEntry by rememberSaveable(syncManager) { mutableStateOf(false) }
        val showFileRecoveryEntry = !dismissedFileRecoveryEntry && !showWhosWatching &&
            pickerToolsModel.controller.restoreAvailable && vortxSessionUi == VortXSyncManager.SessionUiState.SignedOut
        LaunchedEffect(syncManager, vortxSessionUi) {
            // The landing is hidden while signed in. Offer it again after a confirmed sign-out.
            if (vortxSessionUi is VortXSyncManager.SessionUiState.SignedIn) dismissedFileRecoveryEntry = false
        }
        val restoreStatusOwner by pickerToolsModel.restoreStatusOwner.collectAsStateWithLifecycle()
        restoreStatusOwner?.let { original ->
            val statusAdmission = {
                pickerToolsModel.restoreStatusOwner.value === original && pickerToolsModel.controller.restoreAvailable &&
                    !fileRecoveryPausedNow() && pickerRestoreStatusEntryCurrent(syncManager, original)
            }
            if (statusAdmission()) {
                ProfilePickerToolsHost(pickerToolsModel, isTv = false,
                    diagnosticAdmission = ::currentPickerDiagnosticExportAllowed,
                    recoveryLanding = true, statusOnlyOwner = original, statusOnlyAdmission = statusAdmission) {
                    PickerRestoreStatusLanding(isTv = false) {
                        pickerToolsModel.closeRestoreStatus(original)
                    }
                }
            } else LaunchedEffect(original) {
                pickerToolsModel.closeRestoreStatus(original)
            }
            return@VortXTheme
        }
        var profileSelection by remember(pickerFileRecoveryPaused, pickerRoster?.mount) { mutableStateOf<ProfileSelectionPresentation?>(null) }
        if (!pickerFileRecoveryPaused) profileSelection?.let { presentation ->
            val request = presentation.request
            val handoff = remember(request, auth) { ProfileSelectionHandoff(auth, native = true) }
            ProfileSelectionSurface(request, handoff,
                onComplete = { profileSelection = null; showWhosWatching = false },
                onChooseAgain = { profileSelection = null; showWhosWatching = true },
                origin = presentation.origin,
                onReturnToProfiles = { showProfiles = true })
            return@VortXTheme
        }
        if (showAdmittedPicker || pickerUnavailable || pickerAccountOpen || (pickerToolsState.open && pickerToolsModel.state.value.open) ||
            pickerFileRecoveryPaused || showFileRecoveryEntry) {
            ProfilePickerAccountHost(syncManager, pickerAccountModel, diagnosticAdmission = ::currentPickerDiagnosticExportAllowed, retirePickerUi = { profileSelection = null },
                fileRecoveryPaused = pickerFileRecoveryPaused,
                accountScreen = { model, closeAccount, requestSignOut, diagnosticAdmission, notice ->
                    com.vortx.android.ui.screens.VortXAccountScreen(model, onBack = closeAccount,
                        onSignOutRequest = requestSignOut, diagnosticAdmission = diagnosticAdmission, dismissalNotice = notice)
                }) { control ->
                ProfilePickerToolsHost(pickerToolsModel, isTv = false,
                    diagnosticAdmission = ::currentPickerDiagnosticExportAllowed,
                    recoveryPaused = pickerFileRecoveryPaused,
                    recoveryLanding = pickerFileRecoveryPaused || showFileRecoveryEntry,
                    openRecoverySignIn = pickerAccountModel?.let { it::openPickerFileRecoverySignIn },
                    resumeRecoverySync = syncManager?.let { it::resumePickerFileRecovery },
                    entryInPicker = pickerFileRecoveryPaused || showFileRecoveryEntry || pickerUnavailable || pickerRoster == null) { toolsEntry ->
                    if (pickerFileRecoveryPaused || showFileRecoveryEntry) {
                        PickerFileRecoveryLanding(isTv = false, accountControl = control, toolsEntry = toolsEntry,
                            onContinue = if (pickerFileRecoveryPaused) null else ({ dismissedFileRecoveryEntry = true }))
                    } else if (pickerUnavailable || pickerRoster == null) {
                        PickerProfilesUnavailable(isTv = false, accountControl = control, toolsEntry = toolsEntry)
                    } else WhosWatchingScreen(pickerRoster, onDone = { showWhosWatching = false }, onSelected = {
                        profileSelection = ProfileSelectionPresentation(it,
                            if (showProfiles) ProfileSelectionOrigin.PROFILE_MANAGEMENT else ProfileSelectionOrigin.PICKER)
                    }, accountControl = control)
                }
            }
            return@VortXTheme
        }

        // Only after the picker, PIN and account recovery surfaces have yielded to content.
        if (nativePickerHost && pickerRoster != null && pickerRoster.profiles.size == 1) LaunchedEffect(pickerRoster) {
            if (app?.isPickerRosterCurrent(syncManager, pickerRoster) == true)
                profileStore?.profileContentPresented(pickerRoster)
        }

        val partyRoom = rememberWatchPartyRoom(syncManager, repo, television = false, detail, playing != null,
            playingMeta, detailSourceEpoch) { item ->
            if (openDetail(item)) detailGeneration++
        }

        LaunchedEffect(deepLinkEvent, pickerRoster, fileRecoveryPausedNow) {
            val event = deepLinkEvent ?: return@LaunchedEffect
            // The picker and any PIN come first, under the account roster that is current now.
            fun linkMustWait() = event.sequence <= handledDeepLinkSequence || latestDeepLinkEvent != event || fileRecoveryPausedNow() ||
                (nativePickerHost && (pickerRoster == null || app?.isPickerRosterCurrent(syncManager, pickerRoster) != true ||
                    pickerRoster.needsSelection))
            if (linkMustWait()) return@LaunchedEffect
            // Then the Kids rule: a Kids profile opens only titles in its own Continue Watching.
            val admission = linkGate.admit(event, profileStore, repo)
            if (linkMustWait()) return@LaunchedEffect
            if (admission == com.vortx.android.deeplink.VortXDeepLinks.Admission.DROP) {
                handledDeepLinkSequence = event.sequence
                onDeepLinkHandled(event)
                return@LaunchedEffect
            }
            // The page opens on the link's episode with Play ready; nothing starts until the viewer presses Play.
            if (!openDetail(event.target.toMetaItem())) return@LaunchedEffect
            handledDeepLinkSequence = event.sequence
            playing = null
            playingMeta = null
            showGallery = false
            showAccount = false
            showVortxAccount = false
            showAddons = false
            showAddonStore = false
            addonPairingViewer = null
            showIntegrations = false
            showMediaServers = false
            showDownloads = false
            showWatchlist = false
            showPreviouslyWatched = false
            catalogBrowseTarget = null
            quickViewItem = null
            quickWatchIdentity = null
            showDownloadQueue = false
            readyDownloadsViewer = null
            showPlayback = false
            showSources = false
            showUsenetServers = false
            showNzbIndexers = false
            showMetadataKeys = false
            showPosterStyle = false
            showHomeDiscover = false
            showDebridKeys = false
            showDebridLibrary = false
            restoreDebridServicesFocus = false
            showLiveTv = false
            showLibraryTransfer = false
            importedCollectionsEntry = null
            showBackup = false
            showDiagnostics = false
            showProfiles = false
            showAppearance = false
            showCustomizeHome = false
            showWatchStats = false
            showWhatsNew = false
            showTabBar = false
            showPlayLink = false
            detailGeneration += 1
            linkRoute = com.vortx.android.deeplink.VortXLinkRoute(event.target, detailGeneration)
            onDeepLinkHandled(event)
        }
        LaunchedEffect(activeProfile, fileRecoveryPausedNow) {
            if (fileRecoveryPausedNow()) return@LaunchedEffect
            appearancePrefs.applyProfile(activeProfile)
        }

        DisposableEffect(homeDiscoverPrefs) {
            val stop = homeDiscoverPrefs.observeChanges {
                if (fileRecoveryPausedNow()) return@observeChanges
                val nextHomeMerge = homeDiscoverPrefs.mergeHomeDiscover
                if (nextHomeMerge != mergeHomeDiscover) {
                    val currentRoute = cinemaTabRoute(
                        cinemaStoredTabSlot(savedTabName),
                        CinemaHomeMode.entries.firstOrNull { it.name == savedHomeModeName } ?: CinemaHomeMode.FEATURED,
                        tabBarPrefs.state.value, mergeHomeDiscover, mergeDiscoverSearch,
                    )
                    val nextRoute = cinemaRouteAfterHomeMergeChange(currentRoute, nextHomeMerge,
                        homeDiscoverPrefs.mergeDiscoverSearch, tabBarPrefs.state.value)
                    savedTabName = Tab.entries.first { it.slot == nextRoute.tab }.name
                    savedHomeModeName = nextRoute.homeMode.name
                }
                mergeDiscoverSearch = homeDiscoverPrefs.mergeDiscoverSearch
                mergeHomeDiscover = nextHomeMerge
                cinemaQuickView = homeDiscoverPrefs.cinemaQuickView
            }
            onDispose { stop() }
        }
        LaunchedEffect(route, fileRecoveryPausedNow) {
            if (fileRecoveryPausedNow()) return@LaunchedEffect
            savedTabName = tab.name
            savedHomeModeName = homeMode.name
        }
        LaunchedEffect(showHomeDiscover) {
            if (!fileRecoveryPausedNow() && !showHomeDiscover) {
                mergeDiscoverSearch = homeDiscoverPrefs.mergeDiscoverSearch
                mergeHomeDiscover = homeDiscoverPrefs.mergeHomeDiscover
                cinemaQuickView = homeDiscoverPrefs.cinemaQuickView
            }
        }
        LaunchedEffect(repo, profileStore, activeProfile, fileRecoveryPausedNow) {
            if (fileRecoveryPausedNow()) return@LaunchedEffect
            repo.ctxUpdates().onStart { emit(Unit) }.collect {
                if (fileRecoveryPausedNow()) return@collect
                val request = pendingRandomTitlePlayRequest ?: return@collect
                if (!request.isCurrent(
                        currentOwner = repo.continueWatchingOwner(),
                        currentProfile = profileStore?.active,
                        needsPicker = profileStore?.needsPicker != false,
                        currentType = MediaType.entries.firstOrNull { it.id == savedDetailType },
                        currentId = savedDetailId,
                        currentDetailGeneration = detailGeneration,
                    )
                ) {
                    pendingRandomTitlePlayRequest = null
                }
            }
        }
        if (!fileRecoveryPausedNow()) unavailableContinueWatching?.let { message ->
            androidx.compose.material3.AlertDialog(onDismissRequest = { unavailableContinueWatching = null },
                title = { Text("Continue Watching") }, text = { Text(message) },
                confirmButton = { androidx.compose.material3.TextButton(onClick = { unavailableContinueWatching = null }) { Text("OK") } })
        }
        val playbackQueue = remember(appContext) {
            (appContext as? com.vortx.android.VortXApplication)?.playbackQueue
        }
        val queueState by (playbackQueue?.state?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf(PlaybackQueueState()) })
        var queuePolicyEpoch by remember(repo) { mutableStateOf(0L) }
        val queuePolicyForComposition = queuePolicyEpoch
        val queueProfileForComposition = profileStore?.active
        fun matchesQueueProfile(owner: ContinueWatchingOwner): Boolean {
            val store = profileStore
            return !fileRecoveryPausedNow() && store != null && !store.needsPicker && store.active?.id == owner.profileId &&
                store.active == queueProfileForComposition && queuePolicyEpoch == queuePolicyForComposition && !showWhosWatching
        }
        // Capture once per composition. A later action still has to prove the same live account and revision.
        fun queueOwnerIsSelected(owner: ContinueWatchingOwner): Boolean =
            matchesQueueProfile(owner) && runCatching { repo.continueWatchingOwner() }.getOrNull() == owner
        val queueOwner = if (fileRecoveryPausedNow()) null
        else runCatching { repo.continueWatchingOwner() }.getOrNull()?.takeIf { matchesQueueProfile(it) }
        LaunchedEffect(repo, playbackQueue, activeProfile, vortxSessionUi, queueState.revision, fileRecoveryPausedNow) {
            if (fileRecoveryPausedNow()) return@LaunchedEffect
            repo.ctxUpdates().onStart { emit(Unit) }.collect {
                if (fileRecoveryPausedNow()) return@collect
                queuePolicyEpoch = Math.incrementExact(queuePolicyEpoch)
                val owner = runCatching { repo.continueWatchingOwner() }.getOrNull()
                if (owner == null) playbackQueue?.invalidate() else playbackQueue?.bindOwner(owner)
            }
        }
        val visibleQueueState = rememberPlaybackQueuePresentation(queueState, repo, queueOwner,
            queueProfileForComposition, queuePolicyForComposition)
        val openQueuePlay: (PlaybackQueueToken, Boolean) -> Boolean = queuePlay@{ token, automatic ->
            if (fileRecoveryPausedNow()) return@queuePlay false
            val queue = playbackQueue ?: return@queuePlay false
            val store = profileStore ?: return@queuePlay false
            val profile = store.active ?: return@queuePlay false
            if (store.needsPicker || profile.id != token.owner.profileId ||
                !queueOwnerIsSelected(token.owner) || !queue.accepts(token) ||
                visibleQueueState?.let { it.ready && it.owner == token.owner && it.revision == token.revision &&
                    it.order.epoch == token.orderEpoch && it.entries.any { entry -> entry == token.entry } } != true ||
                repo.continueWatchingOwner() != token.owner
            ) return@queuePlay false
            if (fileRecoveryPausedNow()) return@queuePlay false
            val gesture = if (automatic) null else captureProviderGesture()
            queueDeparture.retire()
            playing = null
            playingMeta = null
            detailGeneration += 1
            openDetail(token.entry.item)
            val request = RandomTitlePlayRequest(token.entry.item.type, token.entry.item.id,
                token.owner, profile, detailGeneration, providerGesture = gesture)
            val admitted = request.isCurrent(repo.continueWatchingOwner(), store.active,
                store.needsPicker, MediaType.entries.firstOrNull { it.id == savedDetailType },
                savedDetailId, detailGeneration) && queue.accepts(token)
            if (admitted) {
                pendingRandomTitlePlayRequest = request
                pendingQueueToken = token
                pendingQueueAccepted = false
                pendingQueueAutomatic = automatic
            }
            admitted
        }
        if (!fileRecoveryPausedNow() && showPlaybackQueue && !showWhosWatching && profileStore?.needsPicker == false) {
            val visibleQueue = visibleQueueState ?: PlaybackQueueState()
            PlaybackQueueSheet(
                state = visibleQueue,
                onDismiss = { showPlaybackQueue = false },
                onManageSavedPlaylists = queueOwner?.let { owner ->
                    {
                        if (queueOwnerIsSelected(owner)) {
                            val app = appContext as? com.vortx.android.VortXApplication
                            val controller = app?.savedPlaylistStore
                            if (controller != null) {
                                savedPlaylistStore = controller
                                savedPlaylistOwner = owner
                                showPlaybackQueue = false
                            }
                        }
                    }
                },
                onPlay = { entry -> queueOwner?.let { owner ->
                    if (showPlaybackQueue && queueOwnerIsSelected(owner)) {
                        playbackQueue?.captureVisible(visibleQueue, entry)?.let { openQueuePlay(it, false) }
                    }
                } },
                onOrder = { action -> queueOwner?.let { owner ->
                    if (showPlaybackQueue && queueOwnerIsSelected(owner)) playbackQueue?.toggleOrder(visibleQueue, action)
                } },
                onMove = { id, delta -> queueOwner?.let {
                    if (showPlaybackQueue && queueOwnerIsSelected(it)) playbackQueue?.moveVisible(visibleQueue, id, delta)
                } },
                onRemove = { id -> queueOwner?.let {
                    if (showPlaybackQueue && queueOwnerIsSelected(it)) playbackQueue?.removeVisible(visibleQueue, id)
                } },
                onRetry = { queueOwner?.let { if (queueOwnerIsSelected(it)) playbackQueue?.retryLoad(it) } },
            )
        }
        LaunchedEffect(savedPlaylistOwner, queueOwner) {
            if (savedPlaylistOwner != null && savedPlaylistOwner != queueOwner) savedPlaylistOwner = null
        }
        val playbackSessions = remember(repo, appScope, appContext) {
            PlaybackSessionLifecycle(repo, appScope) {
                android.widget.Toast.makeText(appContext, com.vortx.android.R.string.playback_save_unconfirmed,
                    android.widget.Toast.LENGTH_SHORT).show()
            }
        }
        // One AccountViewModel for the whole shell (not per-screen-visit like the catalog ViewModels):
        // Settings' Account row summary and the AccountScreen overlay both read the SAME live
        // authState, so a sign-in on one immediately reflects on the other with no extra plumbing.
        val accountVm: AccountViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo, auth = auth))
        val closeDebridKeys: () -> Unit = {
            showDebridKeys = false
            restoreDebridServicesFocus = true
        }

        LaunchedEffect(showDebridKeys, restoreDebridServicesFocus, tab, fileRecoveryPausedNow) {
            if (!fileRecoveryPausedNow() && !showDebridKeys && restoreDebridServicesFocus && tab == Tab.SETTINGS) {
                var focused = false
                repeat(3) {
                    if (!focused) {
                        withFrameNanos { }
                        if (fileRecoveryPausedNow()) return@LaunchedEffect
                        focused = runCatching {
                            debridServicesFocusRequester.requestFocus()
                        }.getOrDefault(false)
                    }
                }
                if (focused) restoreDebridServicesFocus = false
            }
        }

        // The once-per-launch "update available" popup (sideloaded Android has no store channel). A Dialog,
        // so it floats above whatever screen is showing rather than replacing it; driven by UpdateChecker's
        // prompt flow (set by the launch/hourly check for a newer stable build). Placed after the cold-launch
        // profile picker so it never stacks on top of it. UpdateChecker.start() is kicked in
        // VortXApplication.onCreate, so this only observes.
        UpdatePromptHost()

        // The debug-only design-system gallery is the topmost overlay when open, above even the
        // detail/player layers below; it is a review tool, not part of the product navigation graph.
        if (showGallery) {
            // Hardware/gesture Back dismisses the overlay instead of exiting the app. Every overlay layer
            // in this shell installs its own BackHandler the same way: with none, the system back (which
            // the manifest opts into via enableOnBackInvokedCallback) falls through to the Activity and
            // finishes it, so Back on any overlay quit the whole app (the device-audit finding).
            BackHandler { showGallery = false }
            GalleryScreen(onBack = { showGallery = false })
            return@VortXTheme
        }

        if (showCustomizeHome) {
            CustomizeHomeScreen(
                preferences = remember(appContext) { com.vortx.android.home.HomeRailPreferences.shared(appContext) },
                onBack = { showCustomizeHome = false },
                onAddons = { showCustomizeHome = false; showAppearance = false; showAddons = true },
                onItem = { showCustomizeHome = false; showAppearance = false; onItem(it) },
                onImportedCollections = { showCustomizeHome = false; showAppearance = false; openImportedCollections() },
            )
            return@VortXTheme
        }

        if (showAppearance) {
            BackHandler { showAppearance = false }
            AppearanceScreen(
                prefs = appearancePrefs,
                onCustomizeHome = { showCustomizeHome = true },
                onBack = { showAppearance = false },
            )
            return@VortXTheme
        }

        if (showTabBar) {
            BackHandler { showTabBar = false }
            TabBarScreen(
                prefs = tabBarPrefs,
                onBack = { showTabBar = false },
                mergeHomeDiscover = mergeHomeDiscover,
            )
            return@VortXTheme
        }

        if (showWatchStats) {
            BackHandler { showWatchStats = false }
            // A same-profile policy change can retire an otherwise unchanged roster.
            key(queuePolicyForComposition) {
                WatchStatsScreen(onBack = { showWatchStats = false })
            }
            return@VortXTheme
        }

        if (showWhatsNew) {
            WhatsNewScreen(onBack = { showWhatsNew = false })
            return@VortXTheme
        }

        // Player is the topmost layer: when a source resolves to a Playable, it covers everything and
        // back returns to the detail page underneath.
        val playable = playing
        val failedTrailer = rememberFailedTrailer(detailGeneration, tv = false) {
            nativePickerHost && playing == null && activeProfile?.isKids == false &&
                profileStore?.needsPicker == false && !fileRecoveryPausedNow()
        }
        importedCollectionsEntry?.let { originalEntry -> key(originalEntry) {
            XperienceCollectionsEntry(
                entryId = originalEntry,
                factory = StremioXViewModelFactory(repo = repo, auth = auth, appContext = appContext),
                visible = detail == null && playable == null,
                tv = false,
                dialog = true,
                onBack = { if (importedCollectionsEntry == originalEntry) importedCollectionsEntry = null },
                onReload = { if (importedCollectionsEntry == originalEntry) openImportedCollections() },
                onItem = onItem,
            )
        } }
        val playlistOwner = savedPlaylistOwner
        val playlistStore = savedPlaylistStore
        if (playlistOwner != null && playlistStore != null && queueOwner == playlistOwner) {
            BackHandler { savedPlaylistOwner = null }
            androidx.compose.ui.window.Dialog(
                onDismissRequest = { savedPlaylistOwner = null },
                properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false),
            ) {
                key(playlistOwner) {
                    SavedPlaylistScreen(
                        store = playlistStore,
                        queue = requireNotNull(playbackQueue),
                        owner = playlistOwner,
                        ownerIsCurrent = queueOwner == playlistOwner,
                        visibleQueue = visibleQueueState,
                        policyEpoch = queuePolicyForComposition,
                        onOpenQueue = {
                            if (savedPlaylistOwner == playlistOwner && queueOwnerIsSelected(playlistOwner)) {
                                savedPlaylistOwner = null
                                showPlaybackQueue = true
                            }
                        },
                        onBack = { savedPlaylistOwner = null },
                    )
                }
            }
        }

        fun openStation(selected: LiveChannelVisit) {
            if (playing != null || detailGeneration != selected.generation || fileRecoveryPausedNow() ||
                !selected.vm.admitsChannel(selected, selected.item)) return
            if (openDetail(null)) {
                backupDetail = selected.item
                detailGeneration++
                liveVisit = selected.forRoute(detailGeneration)
            }
        }
        val backups = rememberLiveBackupMenu(liveVisit, detail, playable, profileStore,
            onRoute = { detailGeneration == it && tab == Tab.LIVE && !hiddenTabs.hideLive && !showPlaybackQueue &&
                !fileRecoveryPausedNow() },
            open = ::openStation,
        )
        if (playable != null) {
            if (playable.privateSession != null) {
                PrivatePlayer(playable, playingEngineOverride, isTvPlayer = false) {
                    if (playing === playable) playing = null
                }
                return@VortXTheme
            }
            // History identity for the engine playback session. An in-player episode switch stays inside
            // the mounted player (it never changes [playing]), so it advances THIS identity instead, which
            // rekeys the session effects below so the new episode gets its own begin/end history session.
            var historyIdentity by remember(playable) {
                mutableStateOf(PlayerEpisodeHistoryIdentity(playable))
            }
            val historyPlayable = historyIdentity.playable
            // Capture the complete owner once with the immutable local context. The repository validates
            // this same token when begin/end run; the reclaim coordinator rechecks it at its final flush.
            val historyOwnerToken = remember(historyIdentity, repo) {
                if (historyPlayable.isTrailer) null else repo.continueWatchingOwner()
            }
            val watchedDownloadReclaim = remember(historyIdentity, historyOwnerToken, appContext, repo) {
                val context = historyPlayable.playbackContext
                if (context == null || !historyPlayable.url.startsWith("file:") || historyOwnerToken == null) {
                    null
                } else {
                    DurableWatchReclaimCoordinator(
                        request = WatchedDownloadReclaimRequest.from(context, historyPlayable.url),
                        capturedOwner = historyOwnerToken,
                        verifyAndReclaim = { receipt, request ->
                            repo.reclaimAfterDurableWatchedPlaybackReceipt(receipt) {
                                if (!DownloadManager.isAutoDeleteWatchedEnabled(appContext)) {
                                    false
                                } else {
                                    DownloadManager.reclaimWatchedDownloadAfterDurableWatchAndDecoderRelease(appContext, request)
                                    true
                                }
                            }
                        },
                    )
                }
            }
            // These sinks capture THIS generation's coordinator before the player sees them. The player
            // retains the exact callback per source/episode generation until its outer holder aggregate
            // is fully released; neither sink may follow a later recomposition into a newer coordinator.
            val reclaimCoordinatorForGeneration = watchedDownloadReclaim
            val onDurableWatchReceipt = remember(reclaimCoordinatorForGeneration, appScope) {
                { receipt: DurableWatchedPlaybackReceipt ->
                    reclaimCoordinatorForGeneration?.let { capturedCoordinator ->
                        appScope.launch(Dispatchers.IO) { capturedCoordinator.onDurableWatch(receipt) }
                    }
                    Unit
                }
            }
            val onWatchedDownloadResourcesReleased = remember(reclaimCoordinatorForGeneration, appScope) {
                {
                    reclaimCoordinatorForGeneration?.let { capturedCoordinator ->
                        appScope.launch(Dispatchers.IO) { capturedCoordinator.onResourcesReleased() }
                    }
                    Unit
                }
            }
            // The final transaction uses the same owner-qualified snapshot as periodic progress.
            val playbackSession = remember(historyIdentity) { playbackSessions.newHandle() }
            val lastProgress = remember(historyIdentity) {
                com.vortx.android.player.PlaybackProgressCache(playbackSessions, playbackSession)
            }
            // Auto-add-to-Library (D8). One instance per player session; its own SharedPreferences ledger
            // makes the add idempotent ACROSS playbacks (so a later manual removal sticks), while the latch
            // below keeps it to one attempt WITHIN a playback. Reset per source, mirroring Apple's
            // `autoAddedThisPlayback` being a per-playback @State.
            val autoAdd = remember(appContext) { LibraryAutoAdd(appContext) }
            val autoAddedThisPlayback = remember(playable) { booleanArrayOf(false) }
            // UP NEXT AUTO-ADVANCE + BAD-SOURCE RETRY. For ANY detail-launched play (never a trailer,
            // never a local download -- those reach the player with `detail == null`), grab the SAME
            // keyed DetailViewModel the detail layer below uses (identical key + factory args, so this
            // is the instance that already holds the played target's selection and its ranked source
            // list). Two consumers hang off it:
            //   - Up Next: when a SERIES episode ENDS, PlayerScreen's onEnded asks it for the next
            //     episode: present -> the Up Next countdown overlay below; absent -> exit-to-detail.
            //     (nextEpisode() is null for a movie, so Up Next stays series-only by construction.)
            //   - The bad-source retry ladder: when the live source is judged BAD (dead link, stall,
            //     or the runtime-mismatch junk-file verdict), retryNextSource() plays the next ranked
            //     source for the SAME target, and after 3 failed sources the manual pick overlay
            //     surfaces -- movies and series both.
            // The condition is stable for the life of this block ([detail] cannot change while the
            // player overlay is up).
            val showForNext = detail
            val advanceVm: DetailViewModel? =
                if (showForNext != null && !playable.isTrailer && playable.downloadedPlaybackAdmission == null) {
                    viewModel(
                        viewModelStoreOwner = detailVmOwner,
                        key = detailViewModelKey(
                            prefix = "detail",
                            typeId = showForNext.type.id,
                            mediaId = showForNext.id,
                            ownerEpoch = detailSourceEpoch,
                            preferredEpisode = showForNext.preferredEpisode,
                        ),
                        factory = StremioXViewModelFactory(
                            repo = repo,
                            detailArgs = StremioXViewModelFactory.DetailArgs(
                                showForNext.type,
                                showForNext.id,
                                showForNext.name,
                                showForNext.preferredEpisode,
                                showForNext.continueWatchingAdmission,
                                liveStation = liveVisit?.selectionFor(detailGeneration, showForNext),
                            ),
                            appContext = appContext,
                        ),
                    )
                } else {
                    null
                }
            advanceVm?.let { com.vortx.android.ui.components.MovieFileDialog(it.movieFiles) }
            // Hardware/gesture back pops the player overlay instead of exiting the app. It also
            // revokes an Up Next or retry resolver that may still be running behind the player.
            DisposableEffect(advanceVm, queueDeparture) {
                val detach = advanceVm?.let { queueDeparture.attach(it::abandonPlaybackRoute) }
                onDispose { detach?.invoke() }
            }
            BackHandler {
                advanceVm?.abandonPlaybackRoute()
                playing = null
            }
            DisposableEffect(historyIdentity, advanceVm) {
                onDispose { advanceVm?.recordLastStreamProgress(lastProgress.snapshot, force = true) }
            }
            // Keep the in-player Sources/Quality sheets live as late add-ons settle. The options themselves
            // come from the ViewModel's unified, filtered, ranked assembly, never from an ad-hoc UI sort.
            val playerSourceState = if (advanceVm != null) {
                advanceVm.streams.collectAsStateWithLifecycle().value
            } else {
                null
            }
            val playerSourceOptions = remember(advanceVm, playerSourceState) {
                advanceVm?.playerSourceOptions() ?: PlayerSourceMenu.Empty
            }
            val playerQualityOptions = remember(advanceVm, playerSourceState) {
                advanceVm?.playerQualityOptions()
            }
            val playerEpisodeOptions = remember(advanceVm, playerSourceState) {
                advanceVm?.playerEpisodeOptions().orEmpty()
            }
            // PLR-8 next-episode preload policy, owned per player session (reset when an episode is switched
            // or advanced). The task owner makes the fetch itself player-owned: dispose and target replacement
            // cancel its network work rather than merely fencing a stale completion.
            val preloadPolicy = remember(historyIdentity, advanceVm) { NextEpisodePreloadPolicy() }
            val preloadScope = rememberCoroutineScope()
            val preloadTaskOwner = remember(historyIdentity, advanceVm) { NextEpisodePreloadTaskOwner(preloadScope) { android.os.SystemClock.elapsedRealtime() } }
            LaunchedEffect(preloadTaskOwner, app) {
                app?.networkUse?.state?.collect { use ->
                    if (!use.online) {
                        preloadTaskOwner.pauseSpeculation(preloadPolicy)
                        advanceVm?.pauseNextVideoRead()
                    }
                }
            }
            DisposableEffect(historyIdentity, advanceVm) {
                onDispose {
                    advanceVm?.stopNextVideo()
                    preloadTaskOwner.cancel()
                    preloadPolicy.invalidate()
                }
            }
            // The next episode being offered, set by onEnded. Keyed per playable so advancing into the
            // next episode (a NEW playable) clears the offer automatically.
            var upNext by remember(historyIdentity) { mutableStateOf<Episode?>(null) }
            var downloadedUpNext by remember(playable) {
                mutableStateOf<Pair<Playable, CompletableDeferred<Boolean?>>?>(null)
            }
            fun downloadHandoffCurrent(): Boolean = playing === playable &&
                repo.continueWatchingOwner() == historyOwnerToken && isDownloadedPlaybackOwnerCurrent(playable)
            var episodeHandoffSequence by remember(playable) { mutableStateOf(0L) }
            var episodeHandoffRequest by remember(playable) { mutableStateOf<PlayerEpisodeHandoffRequest?>(null) }
            // Bad-source ladder surfaces, keyed per playable DELIBERATELY: a successful retry swaps
            // [playing] to the new source's playable, which resets both to false and closes the
            // overlay on its own. The ladder's cross-retry memory (failed sources + the 3-attempt
            // cap per episode) lives in [DetailViewModel], which survives the swaps.
            var retryingSource by remember(playable) { mutableStateOf(false) }
            var recoveringNearEnd by remember(playable) { mutableStateOf(false) }
            var manualSourcePick by remember(playable) { mutableStateOf(false) }
            var retryResumePositionMs by remember(playable) { mutableStateOf(playable.startPositionMs) }
            var retryOpening by remember(historyIdentity) { mutableStateOf(false) }
            var openingMount by remember { mutableStateOf<Any?>(null) }
            val mountedVm = remember(playable) { advanceVm }
            DisposableEffect(mountedVm) {
                val release = mountedVm?.captureContinueWatchingExit()
                onDispose { release?.invoke() }
            }
            fun ownsReplacement(): Boolean = playing === playable && mountedVm === advanceVm &&
                repo.continueWatchingOwner() == historyOwnerToken && advanceVm?.isRouteAdmissionCurrent() == true
            // Engine playback session: load the Player so progress attributes to the right library item,
            // then end it (final tick + unload + watched-near-end) when the player closes. A TRAILER is not
            // the feature (it must not write a resume position, mark watched, or attribute progress to any
            // library item), so it opens NO engine playback session -- exactly as Apple plays trailers through
            // dedicated player instances that never touch the library. Keyed on the history identity so an
            // in-player episode switch ends the finished episode's session and begins the new one.
            val movieCompletion = com.vortx.android.ui.components.rememberMovieCompletion(historyIdentity.playable, historyOwnerToken)
            DisposableEffect(historyIdentity) {
                // Bind THIS play's immutable identity into the history session: for a local download
                // the repository must never scrape resident metadata (it may still describe another
                // title); for a stream the context is null and behavior is unchanged. The full owner
                // token is captured SYNCHRONOUSLY here, at play launch, and the repository verifies it
                // under the owner fence when the async begin runs -- any profile/account/principal/
                // revision change in between fails closed instead of retargeting the session.
                val beginHistory = !historyPlayable.isTrailer && !historyPlayable.isLive &&
                    (historyPlayable.downloadedPlaybackAdmission == null || isDownloadedPlaybackAdmissionCurrent(historyPlayable))
                if (beginHistory) {
                    playbackSessions.begin(playbackSession, historyPlayable.playbackContext, historyOwnerToken)
                }
                onDispose {
                    if (beginHistory) {
                        val completion = movieCompletion.value
                        lastProgress.end { receipt ->
                            onDurableWatchReceipt(receipt)
                            completion?.accept(receipt)
                        }
                    }
                }
            }
            PlayerRouteLayer {
                val queueMount = remember(playable) { pendingQueueToken?.takeIf { pendingQueueAccepted && it.ownsMount(playable) } }
                com.vortx.android.ui.episodes.BindEpisodeAdvance(advanceVm, partyRoom,
                    queueMount != null || !visibleQueueState?.entries.isNullOrEmpty(), historyIdentity.playable.watchPartyVideoId)
                DisposableEffect(queueMount) { onDispose { queueMount?.retireMount() } }
                fun chooseEpisodeSource(episodeId: String) {
                    if (ownsReplacement() && !retryingSource && !manualSourcePick) {
                        preloadTaskOwner.cancel()
                        preloadPolicy.invalidate()
                        pendingDirectResumeTarget = null
                        pendingRandomTitlePlayRequest = null
                        pendingQueueToken = null
                        pendingQueueAccepted = false
                        pendingQueueAutomatic = false
                        quickWatchIdentity = null
                        autoAdvanceStreak[0] = 0
                        advanceVm?.showEpisodeSources(episodeId)
                        playing = null
                    }
                }
                val episodeEnd = rememberEpisodeEnd(advanceVm, historyIdentity) {
                    ownsReplacement() && !retryingSource && !manualSourcePick && !showPlaybackQueue &&
                        queueMount == null && visibleQueueState?.entries.isNullOrEmpty() &&
                        !fileRecoveryPausedNow() && canObserveLocalBuffering(partyRoom?.session?.state?.value?.phase, false)
                }
                PlayerScreen(
                    playable = playable,
                    watchPartyRoom = partyRoom,
                    partySource = { advanceVm?.partyAcceptedSource(it) },
                    onMoviePresentation = movieCompletion.value?.coverage?.observe,
                    onDownloadedNaturalEnd = downloadedEnd@{ ended, admission ->
                        fun isCurrent() = admission.isCurrent() && downloadHandoffCurrent()
                        if (ended !== playable || !isCurrent()) return@downloadedEnd false
                        val next = nextDownloadedPlayback(appContext, ended) ?: return@downloadedEnd false
                        if (!isCurrent()) return@downloadedEnd false
                        val choice = CompletableDeferred<Boolean?>()
                        val offer = next to choice
                        downloadedUpNext = offer
                        try {
                            val automatic = choice.await()
                            if (!isCurrent()) return@downloadedEnd false
                            if (automatic == null) {
                                autoAdvanceStreak[0] = 0
                                return@downloadedEnd false
                            }
                            val admittedNext = refreshDownloadedPlaybackAdmission(appContext, next) ?: return@downloadedEnd false
                            if (!isCurrent() || !isDownloadedPlaybackAdmissionCurrent(admittedNext)) return@downloadedEnd false
                            autoAdvanceStreak[0] = if (automatic) autoAdvanceStreak[0] + 1 else 0
                            playingEngineOverride = automaticEngineFor(admittedNext)
                            playingMeta = null
                            playing = admittedNext
                            true
                        } finally {
                            choice.cancel()
                            if (downloadedUpNext === offer) downloadedUpNext = null
                        }
                    },
                    engineOverride = playingEngineOverride,
                    onResourcesReleased = onWatchedDownloadResourcesReleased,
                    queueCount = visibleQueueState?.entries?.size ?: 0,
                    liveChannels = playerChannelSteps(
                        liveVisit, detail, playable, historyOwnerToken, profileStore,
                        onRoute = { detailGeneration == it && tab == Tab.LIVE && !hiddenTabs.hideLive && !fileRecoveryPausedNow() },
                        ownsMount = { ownsReplacement() && !retryingSource && !manualSourcePick && upNext == null &&
                            episodeHandoffRequest == null && !showPlaybackQueue },
                        liveBackups = backups?.takeIf { !retryingSource && !manualSourcePick && upNext == null &&
                            episodeHandoffRequest == null && ownsReplacement() },
                        openRecent = ::openStation,
                        open = { vm, item -> openLiveItem(vm, item, null) },
                    ),
                    onShowQueue = queueOwner?.let { owner -> { if (queueOwnerIsSelected(owner)) showPlaybackQueue = true } },
                    onQueueNaturalEnd = {
                        val next = historyOwnerToken?.let { owner ->
                            playbackQueue?.captureNext(visibleQueueState, owner, queueMount, historyIdentity.playable)
                        }
                        if (!ownsReplacement() || manualSourcePick || next == null || advanceVm == null || showForNext == null ||
                            playingMeta?.id != showForNext.id || playingMeta?.type != showForNext.type ||
                            retryingSource || episodeHandoffRequest != null ||
                            repo.continueWatchingOwner() != historyOwnerToken) {
                            false
                        } else {
                            preloadTaskOwner.cancel()
                            preloadPolicy.invalidate()
                            openQueuePlay(next, true)
                        }
                    },
                    // "Still watching?" binge boundary: how many episodes auto-advanced to reach this one.
                    autoAdvanceCount = autoAdvanceStreak[0],
                    onBingePrompted = { autoAdvanceStreak[0] = 0 },
                    sourceOptions = playerSourceOptions,
                    qualityOptions = playerQualityOptions,
                    episodeOptions = playerEpisodeOptions,
                    browseHost = advanceVm?.takeIf {
                        it.titleActionsAllowed && queueProfileForComposition?.isKids == false && !retryingSource && !manualSourcePick &&
                            (it.routeType == MediaType.MOVIE || it.routeType == MediaType.SERIES) &&
                            pendingQueueToken == null
                    }?.let { vm ->
                        PlayerBrowseHost(vm, owner = historyOwnerToken, current = {
                            ownsReplacement() && !retryingSource && !manualSourcePick &&
                                pendingQueueToken == null &&
                                historyOwnerToken != null && queueOwnerIsSelected(historyOwnerToken)
                        }, postPlayAllowed = {
                            queueMount == null && !showPlaybackQueue && upNext == null && episodeHandoffRequest == null &&
                                playbackQueue?.state?.value?.allowsPostPlay(historyOwnerToken) == true
                        }, open = { target ->
                            // PlayerScreen performs normal teardown first, including the final progress write.
                            if (playing == null && historyOwnerToken != null && queueOwnerIsSelected(historyOwnerToken)) {
                                if (openDetail(target)) detailGeneration++
                            }
                        })
                    },
                    currentSource = advanceVm?.currentPlayerSource(),
                    automaticSwitches = { _ ->
                        if (ownsReplacement() && !retryingSource && !manualSourcePick) {
                            advanceVm?.admittedAutomaticSwitches().orEmpty()
                        } else emptyList()
                    },
                    onEpisodeSources = ::chooseEpisodeSource,
                    onSwitchSource = advanceVm?.takeIf { it === mountedVm && !retryingSource && !manualSourcePick }?.let { vm ->
                        { source, playAdmission, automatic ->
                            upNext = null
                            // A new explicit source can teach a different release family. Retire warm
                            // scheduling before AND after resolution; the accepted VM commit also
                            // invalidates its published cache, while a failed pick leaves choice intact.
                            preloadTaskOwner.cancel()
                            preloadPolicy.invalidate()
                            try { vm.resolveSourceSwitch(source, playAdmission, automatic) } finally {
                                preloadTaskOwner.cancel()
                                preloadPolicy.invalidate()
                            }
                        }
                    },
                    onSwitchEpisode = advanceVm?.takeIf { it === mountedVm && !retryingSource && !manualSourcePick }?.let { vm ->
                        { episodeId, playAdmission, automatic, advance, confirmedEnglish, resumeRequested, requestCurrent ->
                            upNext = null
                            val identity = historyIdentity
                            val target = NextEpisodePreloadPolicy.Target(episodeId, identity.acceptedRevision)
                            vm.resolveEpisodeSwitch(episodeId, playAdmission, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested) { remaining, publication, current ->
                                preloadTaskOwner.handoff(preloadPolicy, target, publication, remaining) {
                                    requestCurrent() && ownsReplacement() && historyIdentity === identity &&
                                        !retryingSource && !manualSourcePick && current()
                                }
                            }
                        }
                    },
                    episodeHandoffRequest = episodeHandoffRequest,
                    episodeEnd = episodeEnd,
                    onEpisodeHandoffQueued = { sequence ->
                        if (episodeHandoffRequest?.sequence == sequence) episodeHandoffRequest = null
                    },
                    onAudioIntentChanged = { intent ->
                        preloadTaskOwner.cancel()
                        preloadPolicy.invalidate()
                        if (ownsReplacement()) advanceVm?.notePlaybackAudioIntent(intent)
                    },
                    onServerSourceSwitched = { replacement, acceptedRevision ->
                        if (ownsReplacement()) {
                            historyIdentity = advancePlayerEpisodeHistory(historyIdentity, replacement, acceptedRevision)
                        }
                    },
                    onEpisodeSwitched = { replacement, acceptedRevision, automatic ->
                        autoAdvanceStreak[0] = if (automatic) autoAdvanceStreak[0] + 1 else 0
                        historyIdentity = advancePlayerEpisodeHistory(
                            current = historyIdentity,
                            replacement = replacement,
                            acceptedRevision = acceptedRevision,
                        )
                    },
                    // PLR-8: drive the preload policy on each position tick; when it commits an attempt, warm
                    // the next episode's source off the fence and report the outcome back to the policy. All
                    // policy access stays on this composition dispatcher (the tick and the launch both run on
                    // it), so the plain state machine is never touched concurrently.
                    onSourcePresented = { video, progressOwner, heardLanguage, hasShown, repairLanguage ->
                        if (ownsReplacement()) {
                            advanceVm?.confirmPresentedSource(video, progressOwner, heardLanguage, hasShown, repairLanguage)
                            episodeEnd.preload?.wake()
                        }
                    },
                    onBingeDimensions = { video, width, height ->
                        if (ownsReplacement()) {
                            advanceVm?.recordBingeDimensions(video, width, height)
                            episodeEnd.preload?.wake()
                        }
                    },
                    onWarmNext = onWarmNext@{ pos, dur, playingVideo ->
                        if (!ownsReplacement() || retryingSource || manualSourcePick) return@onWarmNext null
                        val vm = advanceVm ?: return@onWarmNext null
                        if (playingVideo == null || !NextEpisodePreloadPolicy.isCommitted(pos, dur)) return@onWarmNext null
                        val next = vm.nextEpisode() ?: return@onWarmNext null
                        if (visibleQueueState?.entries.isNullOrEmpty()) {
                            vm.preloadNextVideo(playingVideo, next.id, pos, dur)
                        }
                        val target = NextEpisodePreloadPolicy.Target(
                            episodeId = next.id,
                            generation = historyIdentity.acceptedRevision,
                        )
                        val now = android.os.SystemClock.elapsedRealtime()
                        if (preloadPolicy.isReady(target) && !vm.hasPreparedNextEpisode(next.id)) preloadPolicy.warmFailed(target, now)
                        // The warm the ready value got when it became ready: the only one it may get again.
                        val retained = vm.preparedNextRetained(next.id)
                        // The next episode's prefetch arm: the prepared value, read without claiming it, once it
                        // stays settled for the rest of this file. A queue that would take this end never arms.
                        val prefetch = BingePrefetchConfig.holdMs(pos, dur, RemoteConfig::isFeatureOn)
                            ?.takeIf { visibleQueueState?.entries.isNullOrEmpty() &&
                                preloadPolicy.isTransportSettled(target, retained) }
                            ?.let { vm.preparedNextForPrefetch(next.id, it) }
                        val attempt = preloadPolicy.evaluate(target, pos, dur, now,
                            attemptTimeoutMs = vm.nextEpisodePreparationTimeoutMs(),
                            retained = retained,
                            readyForLookup = { vm.canPrepareNextEpisode(playingVideo, next.id) },
                        ) ?: return@onWarmNext prefetch
                        preloadTaskOwner.launch(
                            target = target,
                            attempt = attempt,
                            prepare = {
                                if (attempt.kind == NextEpisodePreloadPolicy.AttemptKind.REWARM) {
                                    vm.rewarmPreparedNextEpisode(next.id)
                                } else {
                                    vm.warmNextEpisode(next.id)
                                }
                            },
                            onComplete = { ok ->
                                val result = preloadPolicy.complete(attempt, ok, android.os.SystemClock.elapsedRealtime())
                                if (result == NextEpisodePreloadPolicy.Completion.READY) episodeEnd.preload?.wake()
                            },
                            timeoutMs = (attempt.deadlineMs - android.os.SystemClock.elapsedRealtime()).coerceAtLeast(0L),
                        )
                        // A warm attempt launched on this tick may still change the value: arm on a later tick.
                        null
                    },
                    onBack = {
                        advanceVm?.abandonPlaybackRoute()
                        playing = null
                    },
                    onTrailerRefused = { offer -> if (playing === playable) failedTrailer.value = offer },
                    onError = {
                        advanceVm?.abandonPlaybackRoute()
                        playing = null
                    },
                    // Natural end of the stream: offer the next episode when the open series has one,
                    // otherwise keep the old exit back to the detail page.
                    onEnded = {
                        val next = if (ownsReplacement() && !retryingSource && !manualSourcePick) episodeEnd.next() else null
                        if (next != null) upNext = next else if (playing === playable) {
                            mountedVm?.abandonPlaybackRoute()
                            playing = null
                        }
                    },
                    // Bad source (dead link, stall, or a runtime-mismatch junk file): run the auto-retry
                    // ladder instead of bouncing to the detail page -- the next ranked source resolves
                    // through [advanceVm]'s ordinary playback flow and the collector below swaps
                    // [playing] in place. When the ladder is exhausted (3 distinct sources failed for
                    // this target) or there is nothing left to try, surface MANUAL selection: never
                    // silently give up, never advance. Null (the pre-ladder error overlay) when no
                    // detail ViewModel exists (a local download / ad-hoc play) or the kill switch
                    // [BadSourceAutoRetrySetting] is off.
                    episodeRecoveryPending = retryingSource && recoveringNearEnd,
                    resumePendingEpisode = openingMount != null && openingMount === playable.mountIdentity,
                    onSourceFailed = if (advanceVm != null && BadSourceAutoRetrySetting.isEnabled(appContext)) {
                        failed@{ positionMs, failed, nearEnd, resumePending ->
                            if (!ownsReplacement() || retryingSource || manualSourcePick) return@failed
                            retryResumePositionMs = positionMs
                            retryOpening = resumePending
                            recoveringNearEnd = nearEnd
                            // SAME-SOURCE TIER FIRST (audit 05.1): a fresh mount of the same source heals
                            // link-shaped failures without a quality/continuity downgrade; hop only after.
                            val healed = (failed != null && advanceVm.retryDirectSource(failed, positionMs)) ||
                                advanceVm.retrySameSource(positionMs) || !nearEnd && advanceVm.retryNextSource(positionMs)
                            if (healed) retryingSource = true else manualSourcePick = !nearEnd
                        }
                    } else {
                        null
                    },
                    onProgress = { point ->
                        lastProgress.report(point)
                        val pos = point.positionMs
                        // A trailer reports no progress and never auto-adds to the library (it is not the feature).
                        if (playable.isTrailer) return@PlayerScreen
                        advanceVm?.recordPlaybackProgress(point)
                        // ~60s in -> the viewer is really watching this: auto-add it to the Library (D8), once
                        // per playback. This is the Android seam for Apple's block at PlayerScreen.swift:972-978
                        // and TVPlayerView.swift:810-816, which hangs the same call off the same progress tick:
                        // same 60s threshold, same set-the-latch-BEFORE-the-call ordering (so a failed add is
                        // retried on the next PLAYBACK rather than re-fired every tick of this one), and the same
                        // "no meta -> skip" rule. A resume that starts past 60s, a source hop, or an episode
                        // switch never double-fires for the same title: the latch covers the playback, and
                        // [LibraryAutoAdd]'s ledger covers everything after it.
                        //
                        // Live gating: Apple guards with `!effectivelyLive`. Android has no live/VOD flag on
                        // [Playable] yet, so the equivalent is enforced structurally -- a live stream has no
                        // duration, and [PlayerScreen] only reports progress once `durationMs > 0` -- and
                        // explicitly, by admitting only the two library-meaningful types here. CHANNEL/TV have no
                        // library meaning, exactly as on Apple. [LibraryAutoAdd] then re-checks the id shape.
                        val meta = playingMeta
                        if (!autoAddedThisPlayback[0] && meta != null && pos >= AUTO_ADD_AFTER_MS &&
                            (meta.type == MediaType.MOVIE || meta.type == MediaType.SERIES)
                        ) {
                            autoAddedThisPlayback[0] = true
                            // Runs on the shell scope, not the player's: an auto-add fired at the 60s tick must
                            // still complete if the viewer closes the player mid-write, like the final progress
                            // tick above it.
                            appScope.launch {
                                autoAdd.addIfNeeded(
                                    repo = repo,
                                    id = meta.id,
                                    type = meta.type,
                                    name = meta.name,
                                    poster = meta.poster,
                                    // Read at fire time, not at composition, so turning the Settings toggle off
                                    // takes effect on the very next tick. This is the same constant the Settings
                                    // toggle writes, so the two sides cannot drift.
                                    enabled = AutoAddLibrarySetting.isEnabled(appContext),
                                )
                            }
                            // Same 60s "really watching this" moment sends the anonymized fleet watch signal,
                            // exactly as Apple hangs it off the same tick beside the auto-add
                            // (PlayerScreen.swift:1777 / TVPlayerView.swift:1733). Gated only by the pool
                            // consent + a per-title/day dedup INSIDE [WatchSignalClient], independent of the
                            // auto-add-to-Library setting, so the same latch that guards the add covers it once
                            // per playback. A `tmdb:` hub/catalog id resolves to its `tt` identity first
                            // in the same admitted background job as the ping. Optional telemetry can be
                            // refused during account Restore without retrying an old playback tick.
                            WatchSignalClient.pingResolvingTmdb(
                                context = appContext,
                                contentId = meta.id,
                                type = meta.type.id,
                                seriesHint = meta.type == MediaType.SERIES,
                            )
                        }
                    },
                )
                // The player owns this download's terminal job. The overlay only answers its one offer.
                downloadedUpNext?.let { (next, choice) ->
                    UpNextOverlay(
                        episode = next.downloadedEndEpisode(), tv = false, offer = choice, interactive = episodeEnd.interactive,
                        current = { choice.isActive && downloadHandoffCurrent() &&
                            isDownloadedPlaybackAdmissionCurrent(next) && !fileRecoveryPausedNow() },
                        onPlayNow = { choice.complete(false) },
                        onAutoAdvance = { choice.complete(true) },
                        onCancel = { choice.complete(null) },
                    )
                }
                val nextEp = upNext
                if (nextEp != null && advanceVm != null && ownsReplacement() && !retryingSource && !manualSourcePick) {
                    fun requestNext(automatic: Boolean) {
                        if (!ownsReplacement() || retryingSource || manualSourcePick || upNext !== nextEp) return
                        upNext = null
                        if (!episodeEnd.accepts(nextEp)) {
                            advanceVm.abandonPlaybackRoute()
                            playing = null
                            return
                        }
                        episodeHandoffRequest = PlayerEpisodeHandoffRequest(++episodeHandoffSequence, nextEp, automatic)
                    }
                    UpNextOverlay(
                        episode = nextEp,
                        tv = false, interactive = episodeEnd.interactive,
                        interaction = episodeEnd.interaction, offer = episodeEnd.terminal,
                        current = { upNext === nextEp && episodeEnd.accepts(nextEp) },
                        onChooseSource = {
                            if (upNext === nextEp && episodeEnd.accepts(nextEp)) chooseEpisodeSource(nextEp.id)
                        },
                        onRetire = {
                            if (upNext === nextEp && playing === playable) {
                                upNext = null
                                if (episodeEnd.terminal?.invoke() == true) {
                                    advanceVm.abandonPlaybackRoute()
                                    playing = null
                                }
                            }
                        },
                        // A countdown-expiry advance is an AUTO-advance: grow the streak so the binge
                        // boundary can fire on the next episode. A manual "Play now" tap or Cancel is
                        // presence, so it resets the streak (Apple's `noteInteraction`). Both paths play.
                        onAutoAdvance = { requestNext(automatic = true) },
                        onPlayNow = { requestNext(automatic = false) },
                        onCancel = cancel@{
                            if (upNext !== nextEp || !ownsReplacement()) return@cancel
                            upNext = null
                            autoAdvanceStreak[0] = 0
                            advanceVm.abandonPlaybackRoute()
                            playing = null
                        },
                    )
                } else if (nextEp != null) {
                    LaunchedEffect(nextEp, advanceVm) {
                        if (playing === playable && upNext === nextEp && !ownsReplacement()) {
                            upNext = null
                            mountedVm?.abandonPlaybackRoute()
                            playing = null
                        }
                    }
                }
                // The bad-source ladder's surfaces + their resolution collector. This is the only
                // [Playback] observer while its overlay is up (the
                // two are mutually exclusive: Up Next requires a GENUINE ended verdict, the ladder a
                // BAD one, and PlayerScreen keeps those disjoint). Ready swaps [playing] to the
                // retried/picked source's playable, which resets the per-playable overlay state and
                // closes everything; a resolve FAILURE while auto-retrying counts as the next rung of
                // the ladder (the failed pick was recorded by retryNextSource's ledger via
                // lastPlayedSource), falling through to manual pick when the ladder is done; a
                // failure of the viewer's own manual pick stays on the picker for another choice.
                if ((retryingSource || manualSourcePick) && advanceVm != null && advanceVm === mountedVm) {
                    val retryPlayback by advanceVm.playback.collectAsStateWithLifecycle()
                    LaunchedEffect(retryPlayback) {
                        when (val pb = retryPlayback) {
                            is Playback.Ready -> {
                                // An outgoing retry may already have sampled Ready when a queue action
                                // retires the route; it still cannot remount over the newly chosen title.
                                if (advanceVm.playback.value !== pb) return@LaunchedEffect
                                if (!ownsReplacement() || !pb.isAdmitted()) {
                                    if (ownsReplacement() && advanceVm.retryExpiredReady(pb)) return@LaunchedEffect
                                    advanceVm.clearPlayback()
                                    retryingSource = false
                                    manualSourcePick = false
                                    pb.playable.playbackLease?.close()
                                    return@LaunchedEffect
                                }
                                advanceVm.acceptPlayerMount(pb.playable)
                                advanceVm.clearPlayback()
                                // A pick made on the MANUAL fallback is the viewer's own, warned
                                // choice: mark it userForcedSource so the player lets it play
                                // instead of condemning it again (the never-poison gates stay on).
                                val replacement = if (manualSourcePick) {
                                    pb.playable.atSourceSwitchPosition(retryResumePositionMs, historyIdentity.playable).copy(userForcedSource = true)
                                } else {
                                    pb.playable
                                }
                                val start = replacement.episodeRetryStart(historyIdentity.playable, retryResumePositionMs, retryOpening)
                                openingMount = replacement.mountIdentity.takeIf { start != null && start > 0L }
                                playing = if (start != null) replacement.copy(startPositionMs = start) else replacement
                            }
                            is Playback.Failed -> {
                                advanceVm.clearPlayback()
                                if (!ownsReplacement()) {
                                    retryingSource = false
                                    manualSourcePick = false
                                } else if (recoveringNearEnd) {
                                    retryingSource = false
                                } else if (!manualSourcePick && !advanceVm.retryNextSource(retryResumePositionMs)) {
                                    retryingSource = false
                                    manualSourcePick = true
                                }
                            }
                            Playback.Idle -> if (retryingSource && advanceVm.playback.value === Playback.Idle) {
                                // The VM withdrew an automatic resolution before publishing Ready.
                                retryingSource = false
                                manualSourcePick = !recoveringNearEnd && ownsReplacement()
                            }
                            else -> Unit
                        }
                    }
                    if (manualSourcePick) {
                        ManualSourcePickOverlay(
                            candidates = advanceVm.manualSourceOptions(),
                            menu = playerSourceOptions,
                            liveBackups = backups?.takeIf { ownsReplacement() && retryPlayback !is Playback.Resolving },
                            tv = false,
                            backupCurrent = { manualSourcePick && ownsReplacement() &&
                                advanceVm.playback.value !is Playback.Resolving && advanceVm.playback.value !is Playback.Ready },
                            resolving = retryPlayback is Playback.Resolving,
                            onPick = {
                                if (ownsReplacement()) {
                                    partyRoom?.markManual(advanceVm.selectedEpisodeId.value ?: advanceVm.routeId)
                                    advanceVm.play(it)
                                }
                            },
                            onRefind = {
                                if (ownsReplacement()) {
                                    advanceVm.refreshSources()
                                    playing = null
                                }
                            },
                            onClose = {
                                advanceVm.abandonPlaybackRoute()
                                playing = null
                            },
                        )
                    } else {
                        RetryingSourceOverlay()
                    }
                }
            }
            return@VortXTheme
        }

        if (showVortxAccount && syncManager != null) {
            // Settings > VortX Account opens the UNIFIED sign-in surface (ACC-8): the E2E VortX account
            // (sign in / create / recover + cross-device sync + QR joiner, driving the app-process
            // VortXSyncManager) as the PRIMARY block, with the optional Stremio import below it, in one
            // screen. Both blocks are the same card stacks their standalone screens use, so nothing drifts.
            BackHandler { showVortxAccount = false }
            val vortxAccountVm: VortXAccountViewModel =
                viewModel(factory = StremioXViewModelFactory(repo = repo, syncManager = syncManager))
            val diagnostics = signInDiagnosticAccess(syncManager)
            UnifiedSignInScreen(
                vortxViewModel = vortxAccountVm,
                diagnosticRecoveryOnly = diagnostics.recoveryOnly,
                diagnosticAdmission = diagnostics::mayShare,
                stremioViewModel = accountVm,
                onBack = { showVortxAccount = false },
            )
            return@VortXTheme
        }

        if (showAccount) {
            // System Back = the screen's own back affordance (dismiss to Settings), never an app exit.
            BackHandler { showAccount = false }
            AccountScreen(viewModel = accountVm, onBack = { showAccount = false })
            return@VortXTheme
        }

        if (showAddonStore) {
            // Nested under Add-ons > Discover: the community collection browser. Rendered on top of the
            // Add-ons overlay; Back reveals Add-ons again.
            BackHandler { showAddonStore = false }
            val storeVm: AddonStoreViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo))
            AddonStoreScreen(viewModel = storeVm, onBack = { showAddonStore = false })
            return@VortXTheme
        }

        val pairingViewer = addonPairingViewer
        if (pairingViewer != null) {
            // Nested under Add-ons > Install by QR: the keyboardless pairing sheet (show a QR, a phone
            // pastes manifest URLs, this device installs each).
            BackHandler { addonPairingViewer = null }
            val pairingVm: AddonPairingViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo))
            AddonPairingScreen(viewModel = pairingVm, viewerToken = pairingViewer, onBack = { addonPairingViewer = null })
            return@VortXTheme
        }

        if (showAddons) {
            BackHandler { showAddons = false }
            val addonsVm: AddonsViewModel = viewModel(key = "addons-content", factory = StremioXViewModelFactory(repo = repo))
            AddonsScreen(
                viewModel = addonsVm,
                onBack = { showAddons = false },
                watchPartyRoom = partyRoom,
                onDiscover = { showAddonStore = true },
                onInstallByQr = { addonPairingViewer = it },
                onOpenAccount = if (syncManager != null) ({ showVortxAccount = true }) else null,
            )
            return@VortXTheme
        }

        if (showIntegrations) {
            // Settings > Integrations: connect Trakt / SIMKL, plus the Stremio / Nuvio / list imports and the
            // Stremio mirror toggles. It drives the auth singletons directly and reaches the import sub-screens
            // in-place; [repo] is passed through only so the Stremio/Nuvio batch installers can reuse
            // [CatalogRepository.installAddon] (the same path the Add-ons screen uses).
            BackHandler { showIntegrations = false }
            IntegrationsScreen(repo = repo, onBack = { showIntegrations = false })
            return@VortXTheme
        }

        if (showMediaServers) {
            // Settings > Media servers: connect Plex / Jellyfin / Emby. Self-contained like Integrations
            // (drives the MediaServerRepository singleton directly), so it needs no repository or ViewModel.
            BackHandler { showMediaServers = false }
            MediaServersScreen(onBack = { showMediaServers = false })
            return@VortXTheme
        }

        fun chooseDownloadSource(target: MetaItem, fromQueue: Boolean) {
            if (!showDownloads || showDownloadQueue != fromQueue || readyDownloadsViewer != null ||
                playing != null || target.continueWatchingAdmission?.peerTarget == null || !openDetail(target)) return
            detailGeneration++
            showDownloadQueue = false
            showDownloads = false
        }

        if (showDownloadQueue) {
            // Settings > Downloads > Manage queue: the download QUEUE manager (reorder / pause / retry /
            // concurrency cap / storage), Android port of Apple's `DownloadQueueView`. Checked BEFORE the
            // showDownloads overlay so it renders on top; Back clears it and reveals Downloads underneath.
            // Self-contained like Downloads (drives the DownloadManager / DownloadStore singletons directly).
            BackHandler { showDownloadQueue = false }
            val access by produceState<DownloadedPolicyWitness?>(null, activeProfile, vortxSessionUi) {
                value = null
                value = readyDownloadsAccess(appContext)
            }
            val viewer = access?.takeIf { it.isCurrent() }
            DownloadQueueScreen(
                onBack = { showDownloadQueue = false },
                onChooseSource = { chooseDownloadSource(it, fromQueue = true) },
                onShowReady = if (viewer == null) null else ({
                    if (showDownloads && showDownloadQueue && viewer.isCurrent()) {
                        showDownloadQueue = false
                        readyDownloadsViewer = viewer
                    }
                }),
            )
            return@VortXTheme
        }

        if (showDownloads) {
            // Settings > Downloads: the device's offline downloads. Self-contained like Integrations and Media
            // servers (it drives the DownloadManager / DownloadStore singletons directly), so it needs no
            // repository or ViewModel. Play-from-local hands a Playable up to the same `playing` slot a streamed
            // source uses, so a downloaded title opens the ordinary player rather than a parallel one.
            val readyViewer = readyDownloadsViewer
            val closeDownloads: () -> Unit = {
                if (readyViewer != null) {
                    readyDownloadsViewer = null
                    showDownloadQueue = true
                } else {
                    showDownloads = false
                }
            }
            BackHandler(onBack = closeDownloads)
            if (readyViewer?.isCurrent() == false) {
                LaunchedEffect(readyViewer) { closeDownloads() }
                return@VortXTheme
            }
            DownloadsScreen(
                partyRoom = partyRoom,
                readyOnly = readyViewer != null,
                onChooseSource = { chooseDownloadSource(it, fromQueue = false) },
                readyViewerIsCurrent = { readyDownloadsViewer === readyViewer && readyViewer?.isCurrent() == true },
                onBack = closeDownloads,
                // A local download carries no catalog meta here, so the played title has no library
                // identity: clear the binding rather than let the previous play's meta ride along. Auto-add
                // then skips this play (Apple's `let m = curMeta` skip).
                onPlay = {
                    if (showDownloads && !showDownloadQueue && playing == null && isDownloadedPlaybackAdmissionCurrent(it)
                        && readyDownloadsViewer === readyViewer && readyViewer?.isCurrent() != false
                        && (it.privateSession == null || (!fileRecoveryPausedNow() && it.privateSession.current()))
                    ) {
                        playingEngineOverride = automaticEngineFor(it)
                        playingMeta = null
                        autoAdvanceStreak[0] = 0
                        playing = it
                    }
                },
                onManageQueue = {
                    readyDownloadsViewer = null
                    showDownloadQueue = true
                },
            )
            return@VortXTheme
        }

        if (showWatchlist) {
            BackHandler { showWatchlist = false }
            WatchlistScreen(
                store = com.vortx.android.library.WatchlistStore.shared(appContext),
                onBack = { showWatchlist = false },
                onItem = { item ->
                    showWatchlist = false
                    onItem(item)
                },
            )
            return@VortXTheme
        }

        fun playShareFile(file: Playable) {
            if (playing != null || !file.providerIsCurrent() || fileRecoveryPausedNow()) return
            playingEngineOverride = automaticEngineFor(file)
            playing = file
            playingMeta = null
            autoAdvanceStreak[0] = 0
        }

        if (showNetworkShares) {
            // The screen's own BackHandler walks up folders first and calls onBack at the share list.
            com.vortx.android.ui.screens.NetworkSharesScreen(
                onBack = { showNetworkShares = false },
                // A share file carries no catalog meta, so it plays like a local download: no library identity.
                onPlay = ::playShareFile,
            )
            return@VortXTheme
        }

        if (showSmartCollections) {
            BackHandler { showSmartCollections = false }
            com.vortx.android.ui.screens.SmartCollectionsScreen(
                onBack = { showSmartCollections = false },
                onItem = { item ->
                    showSmartCollections = false
                    onItem(item)
                },
            )
            return@VortXTheme
        }

        if (showPreviouslyWatched) {
            BackHandler { showPreviouslyWatched = false }
            val historyVm: LibraryLandingViewModel = viewModel(
                key = "library-history",
                factory = StremioXViewModelFactory(repo = repo, auth = auth, appContext = appContext),
            )
            PreviouslyWatchedScreen(
                viewModel = historyVm,
                onBack = { showPreviouslyWatched = false },
                onItem = { item ->
                    showPreviouslyWatched = false
                    onItem(item)
                },
            )
            return@VortXTheme
        }

        if (showPlayback) {
            // Settings > Playback: device-scoped player preferences. Self-contained like the two above
            // (reads and writes the shared `vortx_settings` SharedPreferences the engines already read at
            // load time), so it needs no repository or ViewModel.
            BackHandler { showPlayback = false }
            PlaybackSettingsScreen(onBack = { showPlayback = false }) {
                showPlayback = false
                showDownloads = true
            }
            return@VortXTheme
        }

        if (showUsenetServers) {
            BackHandler { showUsenetServers = false }
            ConfiguredUsenetServersSettingsScreen(onBack = { showUsenetServers = false }, showDownloadRepair = true)
            return@VortXTheme
        }

        if (showNzbIndexers) {
            BackHandler { showNzbIndexers = false }
            ConfiguredNzbIndexerSettingsScreen(onBack = { showNzbIndexers = false })
            return@VortXTheme
        }

        if (showSources) {
            // Settings > Sources: source ranking + filters. Self-contained for the same reason as Playback:
            // it drives `SourcePreferencesStore`, which is the same `vortx_settings` file, and the ranker
            // rebuilds its snapshot from that store on every source list. Nothing here needs the engine
            // repository, so a change is picked up on the next load with no plumbing through this shell.
            BackHandler { showSources = false }
            SourcesSettingsScreen(onBack = { showSources = false })
            return@VortXTheme
        }

        if (showMetadataKeys) {
            // Settings > Metadata keys (SET-2): three encrypted provider-key fields. Self-contained like the
            // other settings overlays (it constructs its own MetadataProviderKeys secure store), so it needs
            // no repository or ViewModel.
            BackHandler { showMetadataKeys = false }
            MetadataKeysScreen(onBack = { showMetadataKeys = false })
            return@VortXTheme
        }

        if (showPosterStyle) {
            // Settings > Poster Style (poster-artwork lane): width / corner-radius presets + landscape 16:9 +
            // hide-labels, on Apple's exact `stremiox.catalog.*` keys, with a live preview. Self-contained
            // (its own PosterStylePreferences store), so no ViewModel.
            BackHandler { showPosterStyle = false }
            PosterStyleScreen(onBack = { showPosterStyle = false })
            return@VortXTheme
        }

        if (showHomeDiscover) {
            // Settings > Home & Discover (SET-3): content toggles + collections cadence on the shared
            // vortx_settings file. Self-contained (its own HomeDiscoverPreferences store), so no ViewModel.
            BackHandler { showHomeDiscover = false }
            HomeDiscoverSettingsScreen(onBack = { showHomeDiscover = false })
            return@VortXTheme
        }

        if (showPlayLink) {
            // SD-1: the "Play a link / magnet" sheet. Handing back a Playable sets [playing] with a null
            // [playingMeta], so this ad-hoc play never scrobbles or auto-adds to the library (Apple's
            // paste-a-link launch carries no meta either).
            BackHandler { showPlayLink = false }
            PlayLinkScreen(
                repo = repo,
                partyRoom = partyRoom,
                onPlay = { playable ->
                    if (playable.privateSession != null && (!showPlayLink || playing != null ||
                        fileRecoveryPausedNow() || !playable.privateSession.current())) {
                        playable.privateSession.close()
                        return@PlayLinkScreen
                    }
                    playingEngineOverride = automaticEngineFor(playable)
                    playingMeta = null
                    playing = playable
                    showPlayLink = false
                },
                onBack = { showPlayLink = false },
            )
            return@VortXTheme
        }

        if (showDebridKeys) {
            BackHandler(onBack = closeDebridKeys)
            val keys = remember(appContext) { DebridKeys(appContext) }
            DebridKeysScreen(
                keys = keys,
                accountIdentity = debridOwnerEpoch,
                onBack = closeDebridKeys,
            )
            return@VortXTheme
        }

        if (showDebridLibrary) {
            // Settings > Debrid > Your cloud: browse + play what is already in the user's debrid accounts.
            // Self-contained like the other settings overlays: it builds its own DebridCoordinator off the
            // account's keys and hands a resolved DIRECT url up to the same `playing` slot the Downloads
            // screen uses, so a chosen cloud item covers everything with the standard player.
            BackHandler { showDebridLibrary = false }
            val keys = remember(appContext) { DebridKeys(appContext) }
            DebridLibraryScreen(
                keys = keys,
                onPlay = {
                    playingEngineOverride = automaticEngineFor(it)
                    playing = it
                    playingMeta = null
                    showDebridLibrary = false
                },
                onBack = { showDebridLibrary = false },
            )
            return@VortXTheme
        }

        if (showLiveTv) {
            // Settings > Live TV (IPTV): add / remove M3U + Xtream playlists. UNLIKE the self-contained
            // settings overlays it takes [repo], the same way LibraryTransferScreen does: adding installs the
            // converter's manifest through the engine's add-on pipeline and removing uninstalls it, while the
            // playlist record rides the IPTVPlaylists singleton.
            BackHandler { showLiveTv = false }
            IPTVSettingsScreen(repo = repo, onBack = { showLiveTv = false })
            return@VortXTheme
        }

        if (showProfiles) {
            // Settings > Profiles: the "Who's watching?" switcher + create/rename/delete. Self-contained
            // (it drives the ProfileStore singleton directly, whose select() fires the engine reload +
            // Home-rebuild seams), so it needs no repository or ViewModel, matching the other settings
            // overlays. Switching to a non-owner profile only swaps the active selection + its private
            // overlay; the account library is never touched (the never-poison split lives in the store).
            BackHandler { showProfiles = false }
            ProfilesScreen(onBack = { showProfiles = false }, onSelected = {
                profileSelection = ProfileSelectionPresentation(it, ProfileSelectionOrigin.PROFILE_MANAGEMENT)
            })
            return@VortXTheme
        }

        if (showLibraryTransfer) {
            // Settings > Library: export / import the active profile's saved titles. UNLIKE the two screens
            // above it this one is NOT self-contained: export reads the account library and import writes to
            // it, both through the engine's own dispatch, so it takes [repo] the same way the Account and
            // Detail screens do. It holds no ViewModel because it owns no state that survives the screen: a
            // transfer is one shot, driven by the file picker.
            BackHandler { showLibraryTransfer = false }
            LibraryTransferScreen(repo = repo, onBack = { showLibraryTransfer = false })
            return@VortXTheme
        }

        if (showBackup) {
            // Settings > Backup: export/import this device's syncable settings (profiles included) to a file
            // (TV-5). Self-contained like the other settings overlays: it reads/writes the shared
            // `vortx_settings` SharedPreferences directly via SettingsBackup, and never touches account sync.
            BackHandler { showBackup = false }
            BackupRestoreScreen(onBack = { showBackup = false })
            return@VortXTheme
        }

        if (showDiagnostics) {
            // Settings > Diagnostics: the Diagnostic logging toggle and the scrubbed log share (DiagnosticsLog).
            BackHandler { showDiagnostics = false }
            DiagnosticsSettingsScreen(onBack = { showDiagnostics = false })
            return@VortXTheme
        }

        quickViewItem?.let { (item, quickViewInterest) ->
            BackHandler { quickViewItem = null }
            androidx.compose.ui.window.Dialog(
                onDismissRequest = { quickViewItem = null },
                properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false),
            ) {
            val focus = com.vortx.android.ui.components.rememberMovieFocus(item, quickView = quickViewInterest)
            CinemaQuickViewScreen(
                item = item,
                watchlistStore = com.vortx.android.library.WatchlistStore.shared(appContext),
                onClose = { quickViewItem = null },
                onWatch = {
                    focus?.open()
                    quickWatchIdentity = QuickWatchRequest(item.type, item.id, detailGeneration + 1, captureProviderGesture())
                    quickViewItem = null
                    catalogBrowseTarget = null
                    onItem(item)
                },
                onDetails = {
                    focus?.open()
                    quickViewItem = null
                    catalogBrowseTarget = null
                    onItem(item)
                },
                modifier = Modifier.widthIn(max = 840.dp).fillMaxWidth(0.94f).fillMaxHeight(0.9f)
                    .clip(com.vortx.android.ui.theme.VortXShapes.card),
            )
            }
        }

        // Home's "See all" grid is a first-class touch route, backed by the same Home board row rather
        // than a second provider request. It sits above the shell and below detail so opening a tile can
        // transfer cleanly into the established detail route.
        catalogBrowseTarget?.let { target ->
            BackHandler { catalogBrowseTarget = null }
            val onBrowseItem: (MetaItem) -> Unit = { item ->
                if (!com.vortx.android.home.isHomeWatchRail(target.id) && com.vortx.android.ui.components.cinemaCardOpensQuickView(item, cinemaQuickView)) {
                    presentQuickView(item)
                } else {
                    catalogBrowseTarget = null
                    onItem(item)
                }
            }
            if (catalogBrowseIsClientRail) {
                HomeCatalogSnapshotBrowseScreen(
                    viewModel = viewModel<HomeViewModel>(factory = StremioXViewModelFactory(repo = repo, auth = auth, appContext = appContext)),
                    target = target,
                    onBack = { catalogBrowseTarget = null },
                    onItem = onBrowseItem,
                    onLocalResume = { item ->
                        catalogBrowseTarget = null
                        openDirectResume(item)
                    },
                )
                return@VortXTheme
            }
            val catalogVm: HomeCatalogBrowseViewModel = viewModel(
                key = "home-catalog-${target.id}",
                factory = HomeCatalogBrowseViewModel.Creator(repo, target),
            )
            HomeCatalogBrowseScreen(
                viewModel = catalogVm,
                title = target.title,
                onBack = { catalogBrowseTarget = null },
                onItem = onBrowseItem,
            )
            return@VortXTheme
        }

        val current = detail
        if (current != null) {
            val resume = pendingDirectResumeTarget
            val local = resume?.local
            if (resume != null && local != null && !resume.localChecked && resume.matches(current, detailGeneration)) {
                LaunchedEffect(local) {
                    fun ownsRoute() = pendingDirectResumeTarget === resume && detailGeneration == local.detailGeneration &&
                        savedDetailId == local.item.id && savedDetailType == local.item.type.id
                    fun canPlay() = ownsRoute() && playing == null && !fileRecoveryPausedNow() &&
                        !showWhosWatching && profileStore?.needsPicker == false && resume.isCurrent()
                    val result = if (canPlay()) local.open(appContext) else DownloadedContinueWatchingResult.Unavailable
                    if (!ownsRoute()) return@LaunchedEffect
                    if (!canPlay()) {
                        pendingDirectResumeTarget = null
                        return@LaunchedEffect
                    }
                    pendingDirectResumeTarget = if (result == DownloadedContinueWatchingResult.Missing)
                        resume.copy(localChecked = true) else null
                    if (result is DownloadedContinueWatchingResult.Ready &&
                        isDownloadedPlaybackAdmissionCurrent(result.playable)) {
                        autoAdvanceStreak[0] = 0
                        playingEngineOverride = automaticEngineFor(result.playable)
                        playingMeta = null
                        playing = result.playable
                    }
                }
                ContinueWatchingProgress { if (pendingDirectResumeTarget === resume) openDetail(null) }
                return@VortXTheme
            }
            // The generation boundary deliberately tears down DetailScreen's local person/nested-title
            // navigation when a new deep-link event targets the same media id again.
            keyedContent(current.type, current.id, detailGeneration) {
                // A fresh bounded ViewModel owner follows this route generation, including repeated
                // picks of the same title, so old manual episode and resolver state cannot leak in.
                // Replacing the owner clears the previous store rather than retaining past visits.
                val randomRequestForDetail = pendingRandomTitlePlayRequest?.takeIf {
                    it.type == current.type && it.id == current.id && it.detailGeneration == detailGeneration
                }
                val queueTokenForDetail = pendingQueueToken?.takeIf {
                    it.entry.item.type == current.type && it.entry.item.id == current.id && randomRequestForDetail != null
                }
                val mixLaunch = randomRequestForDetail?.mixLaunch
                val detailVm: DetailViewModel = viewModel(
                    viewModelStoreOwner = detailVmOwner,
                    key = detailViewModelKey(
                        prefix = "detail",
                        typeId = current.type.id,
                        mediaId = current.id,
                        ownerEpoch = detailSourceEpoch,
                        preferredEpisode = current.preferredEpisode,
                    ),
                    factory = StremioXViewModelFactory(
                        repo = repo,
                        detailArgs = StremioXViewModelFactory.DetailArgs(
                            current.type,
                            current.id,
                            current.name,
                            current.preferredEpisode,
                            current.continueWatchingAdmission,
                            continueWatchingCard = resume?.takeIf {
                                it.localChecked && it.matches(current, detailGeneration) && it.isCurrent()
                            }?.item,
                            liveStation = liveVisit?.selectionFor(detailGeneration, current),
                            seriesMix = mixLaunch,
                            queueAdmission = queueTokenForDetail?.let {
                                com.vortx.android.player.queue.PlaybackQueuePolicy.openingCheck(appContext, repo, playbackQueue, it)
                            },
                        ),
                        appContext = appContext,
                    ),
                )
                // The page a VortX link opened takes the link's time, once. Play stays the viewer's tap.
                val pageLink = linkRoute?.takeIf { it.isFor(current.type, current.id, detailGeneration) }
                LaunchedEffect(detailVm, pageLink) {
                    val link = pageLink ?: return@LaunchedEffect
                    detailVm.offerLinkStart(link.link)
                }
                if (resume != null && resume.localChecked && resume.matches(current, detailGeneration)) {
                    ContinueWatchingLaunch(resume, detailVm,
                        current = {
                            pendingDirectResumeTarget === resume && detailGeneration == resume.generation &&
                                savedDetailId == resume.item.id && savedDetailType == resume.item.type.id &&
                                playing == null && !fileRecoveryPausedNow() && !showWhosWatching && profileStore?.needsPicker == false
                        },
                        cancel = { if (pendingDirectResumeTarget === resume) openDetail(null) },
                        finish = { if (pendingDirectResumeTarget === resume) pendingDirectResumeTarget = null },
                    ) { video, metadata ->
                        autoAdvanceStreak[0] = 0
                        playingEngineOverride = automaticEngineFor(video)
                        playingMeta = metadata.takeIf { detailVm.titleActionsAllowed }
                        playing = video
                    }
                    return@keyedContent
                }
                fun acceptsMixEpisode(loaded: MetaDetail? = null) = mixLaunch?.acceptsMixEpisode(
                    detailVm.meta.value, detailVm.selectedEpisodeId.value, loaded) != false
                val quickWatchForDetail = quickWatchIdentity?.takeIf { it.matches(current.type, current.id, detailGeneration) }
                val randomDetailGeneration = detailGeneration
                val randomDetailRouteIsCurrent: () -> Boolean = {
                    (backupDetail === current || (savedDetailType == current.type.id && savedDetailId == current.id)) &&
                        detailGeneration == randomDetailGeneration
                }
                // This closure deliberately captures the immutable request, not a recomposition's
                // latest request. Consuming only flips its pending bit; cancelling/remounting revokes it.
                val randomTitlePlayIsCurrent: () -> Boolean = {
                    randomDetailRouteIsCurrent() && (randomRequestForDetail == null || (
                        randomRequestForDetail.sameIntent(pendingRandomTitlePlayRequest) &&
                            randomRequestForDetail.isCurrent(
                                currentOwner = repo.continueWatchingOwner(),
                                currentProfile = profileStore?.active,
                                needsPicker = profileStore?.needsPicker != false,
                                currentType = MediaType.entries.firstOrNull { it.id == savedDetailType },
                                currentId = savedDetailId,
                                currentDetailGeneration = detailGeneration,
                            )
                        )) && (queueTokenForDetail == null || (
                            pendingQueueToken === queueTokenForDetail &&
                                (pendingQueueAccepted || playbackQueue?.accepts(queueTokenForDetail) == true)
                        ))
                }
                DisposableEffect(detailVm, queueDeparture) {
                    val detach = queueDeparture.attach(detailVm::abandonPlaybackRoute)
                    onDispose { detach() }
                }
                // System Back closes the detail overlay back to the browse shell. Composed BEFORE
                // DetailScreen so the screen's own nested overlay handlers (person page / nested title,
                // DetailScreen.kt) register later and therefore take precedence while they are open.
                BackHandler {
                    detailVm.abandonPlaybackRoute()
                    openDetail(null)
                }
                val preshowParentCurrent = {
                    randomDetailRouteIsCurrent() && playing == null && pageLink == null &&
                        pendingRandomTitlePlayRequest == null && pendingQueueToken == null && !showPlaybackQueue &&
                        pendingDirectResumeTarget == null && quickWatchForDetail == null && !fileRecoveryPausedNow()
                }
                DetailScreen(
                    liveBackups = backups,
                    viewModel = detailVm,
                    partyRoom = partyRoom,
                    preshowParentCurrent = preshowParentCurrent,
                    preshowRoute = { preshowMovie?.takeIf { it.id == current.id && preshowParentCurrent() } },
                    onPartyTitle = { target ->
                        if (detailVm.isRouteAdmissionCurrent() && openDetail(target)) {
                            detailVm.abandonPlaybackRoute()
                            detailGeneration++
                        }
                    },
                    title = current.name,
                    onBack = {
                        detailVm.abandonPlaybackRoute()
                        openDetail(null)
                    },
                    // DetailScreen supplies the successfully loaded MetaDetail, not the provisional
                    // deep-link MetaItem. This keeps auto-add title/poster truth tied to engine metadata.
                    onPlay = { playable, loadedMeta, requestedEngine ->
                        if (mixLaunch != null && (!randomTitlePlayIsCurrent() || !acceptsMixEpisode(loadedMeta) || playable.isTrailer)) {
                            playable.privateSession?.close()
                            playable.playbackLease?.close()
                            return@DetailScreen
                        }
                        if (playable.privateSession != null) {
                            if (playing == null && randomDetailRouteIsCurrent() && detailVm.isRouteAdmissionCurrent() &&
                                !fileRecoveryPausedNow() && pendingQueueToken == null && playable.privateSession.current()) {
                                playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                    requested = requestedEngine, playable = playable, mpvAvailable = MpvEngineFactory.isBundled,
                                )
                                playingMeta = null
                                playing = playable
                            } else playable.privateSession.close()
                            return@DetailScreen
                        }
                        val queued = queueTokenForDetail
                        if (queued != null && !com.vortx.android.player.queue.PlaybackQueueAcceptedTarget.matches(
                                queued.entry, loadedMeta, detailVm.selectedEpisodeId.value, playable.isTrailer)) {
                            playable.playbackLease?.close()
                            return@DetailScreen
                        }
                        if (detailVm.isRouteAdmissionCurrent() && (queued == null || randomTitlePlayIsCurrent())) {
                            val firstQueueMount = queued?.takeUnless { pendingQueueAccepted }
                            val firstQueueAcceptance = firstQueueMount != null
                            if (firstQueueMount != null) {
                                pendingQueueAccepted = true
                                if (playbackQueue?.consumeAfterAccepted(firstQueueMount) != true) {
                                    pendingQueueAccepted = false
                                    playable.playbackLease?.close()
                                    return@DetailScreen
                                }
                            }
                            playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                requested = requestedEngine,
                                playable = playable,
                                mpvAvailable = MpvEngineFactory.isBundled,
                            )
                            playingMeta = loadedMeta.takeIf { detailVm.titleActionsAllowed }
                            detailVm.acceptPlayerMount(playable)
                            mixLaunch?.mounted(appScope)
                            firstQueueMount?.bindMount(playable)
                            playing = playable
                            autoAdvanceStreak[0] = if (firstQueueAcceptance && pendingQueueAutomatic) autoAdvanceStreak[0] + 1 else 0
                        } else playable.playbackLease?.close()
                    },
                    onPlayDownloaded = { local, requestedEngine ->
                        if (playing == null && randomDetailRouteIsCurrent() && isDownloadedPlaybackAdmissionCurrent(local)) {
                            pendingDirectResumeTarget = null
                            pendingRandomTitlePlayRequest = null
                            pendingQueueToken = null
                            pendingQueueAccepted = false
                            pendingQueueAutomatic = false
                            quickWatchIdentity = null
                            playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                requested = requestedEngine,
                                playable = local,
                                mpvAvailable = MpvEngineFactory.isBundled,
                            )
                            playingMeta = null
                            autoAdvanceStreak[0] = 0
                            playing = local
                        }
                    },
                    queueCount = visibleQueueState?.entries?.size ?: 0,
                    queueAvailable = playbackQueue != null && visibleQueueState?.ready == true &&
                        queueState.entries.size < com.vortx.android.player.queue.PlaybackQueueModel.MAX_ENTRIES,
                    onShowQueue = queueOwner?.let { owner -> { if (queueOwnerIsSelected(owner)) showPlaybackQueue = true } },
                    onQueueInteraction = {
                        val request = randomRequestForDetail
                        val owner = queueOwner
                        if (!randomDetailRouteIsCurrent() ||
                            (queueTokenForDetail != null && (owner == null || !queueOwnerIsSelected(owner))) ||
                            (request != null && !request.sameIntent(pendingRandomTitlePlayRequest))) {
                            false
                        } else {
                            val admitted = request == null || randomTitlePlayIsCurrent()
                            pendingRandomTitlePlayRequest = null
                            pendingQueueToken = null
                            pendingQueueAccepted = false
                            pendingQueueAutomatic = false
                            quickWatchIdentity = null
                            // Also retire a started Quick View resolver. Keep the episode preview
                            // until the admitted Random Episode Open/Play action can consume it.
                            detailVm.abandonPlaybackRoute(preserveRandomEpisodePick = true)
                            admitted
                        }
                    },
                    onQueueAdd = { meta, episode, playNext ->
                        val owner = queueOwner
                        val selected = detailVm.selectedEpisodeId.value
                        appScope.launch {
                            val added = owner != null && playbackQueue != null &&
                                com.vortx.android.player.queue.PlaybackQueuePolicy.addFromDetail(
                                    appContext, repo, playbackQueue, owner, meta, episode, selected, playNext,
                                ) {
                                    queueOwnerIsSelected(owner) && randomDetailRouteIsCurrent() &&
                                        detailVm.isRouteAdmissionCurrent() && meta.id == current.id && meta.type == current.type &&
                                        detailVm.selectedEpisodeId.value == selected && (detailVm.meta.value as? UiState.Success)?.data === meta
                                }
                            if (!added && randomDetailRouteIsCurrent()) {
                                android.widget.Toast.makeText(appContext, com.vortx.android.R.string.playlist_add_failed,
                                    android.widget.Toast.LENGTH_SHORT).show()
                            }
                        }
                    },
                    autoWatch = randomRequestForDetail?.consumed == false ||
                        quickWatchForDetail != null,
                    onAutoWatchConsumed = {
                        if (!randomDetailRouteIsCurrent()) {
                            false
                        } else if (randomRequestForDetail != null) {
                            if (randomRequestForDetail.canConsume(pendingRandomTitlePlayRequest)) {
                                val admitted = randomTitlePlayIsCurrent() && acceptsMixEpisode()
                                pendingRandomTitlePlayRequest = if (admitted) randomRequestForDetail.copy(consumed = true) else null
                                admitted
                            } else false
                        } else if (quickWatchForDetail != null && quickWatchIdentity === quickWatchForDetail) {
                            quickWatchIdentity = null
                            true
                        } else false
                    },
                    autoWatchUserPlay = when {
                        queueTokenForDetail != null && !pendingQueueAutomatic -> randomRequestForDetail?.providerGesture
                        randomRequestForDetail?.randomPlay == true && !randomRequestForDetail.consumed -> randomRequestForDetail.providerGesture
                        randomRequestForDetail == null -> quickWatchForDetail?.providerGesture
                        else -> null
                    },
                    autoWatchAdmission = { randomTitlePlayIsCurrent() && acceptsMixEpisode() },
                    onAutoWatchCancelled = {
                        if (!randomDetailRouteIsCurrent()) {
                            false
                        } else if (randomRequestForDetail == null) {
                            quickWatchIdentity = null
                            true
                        } else {
                            val admitted = randomTitlePlayIsCurrent()
                            if (randomRequestForDetail.sameIntent(pendingRandomTitlePlayRequest)) {
                                // Choosing a source manually still plays THIS queue entry. Retain its
                                // owner/UUID witness until accepted onPlay, while cancelling auto-watch.
                                val keepsQueuedPlay = queueTokenForDetail != null && admitted
                                pendingRandomTitlePlayRequest = if (keepsQueuedPlay) randomRequestForDetail.copy(consumed = true) else null
                                detailVm.abandonPlaybackRoute()
                                pendingQueueAutomatic = false
                                if (!keepsQueuedPlay) {
                                    pendingQueueToken = null
                                    pendingQueueAccepted = false
                                }
                                admitted
                            } else {
                                false
                            }
                        }
                    },
                )
            }
            return@VortXTheme
        }

        val factory = StremioXViewModelFactory(repo = repo, auth = auth, appContext = appContext)
        val authState by accountVm.authState.collectAsStateWithLifecycle()
        BackHandler(enabled = mergeHomeDiscover && tab == Tab.HOME && homeMode == CinemaHomeMode.BROWSE) {
            savedHomeModeName = CinemaHomeMode.FEATURED.name
        }
        BackHandler(enabled = tab == Tab.ADDONS) { savedTabName = Tab.HOME.name }
        val selectTab: (Tab) -> Unit = { destination ->
            val selection = cinemaNavigationSelection(tab.slot, destination.slot)
            if (selection.popToRoot) {
                openDetail(null)
                when (destination) {
                    Tab.SEARCH -> searchReselect++
                    Tab.DISCOVER -> discoverReselect++
                    Tab.HOME -> if (homeMode == CinemaHomeMode.BROWSE) discoverReselect++
                    else -> Unit
                }
            } else {
                savedTabName = destination.name
            }
        }
        val switchProfile: () -> Unit = {
            if (profileStore != null && profileStore.profiles.size > 1) showWhosWatching = true
            else showProfiles = true
        }
        // Resize changes only chrome. The Scaffold/content call remains at this same composition path,
        // preserving screen state, ViewModel keys and effect subscriptions in either window layout.
        ViewerSettingsVisit(tab == Tab.SETTINGS)
        BoxWithConstraints(Modifier.fillMaxSize().viewerCanvas()) {
        val viewer = LocalViewerLayout.current?.value ?: ViewerLayout()
        val fontScale = LocalDensity.current.fontScale
        val navigation = cinemaWindowNavigation(maxWidth.value, visibleSlots, viewer, fontScale)
        val modesOnHome = mergeHomeDiscover && !hiddenTabs.hideDiscover
        Scaffold(
            containerColor = Color.Transparent,
            topBar = {
                if (navigation.topNavigation) {
                    CinemaWideNavigation(
                        tabs = visibleTabs,
                        showWordmark = maxWidth >= 640.dp * fontScale.coerceAtLeast(1f),
                        selected = tab,
                        onSelect = selectTab,
                        onSwitchProfile = switchProfile,
                        partyRoom = partyRoom,
                    )
                } else if (navigation.usesCompactTitleBar(tab.slot)) {
                    CinemaCompactTopBar(tab.label, partyRoom, switchProfile)
                }
            },
            bottomBar = {
                if (!navigation.topNavigation) {
                    CinemaCompactNavigation(navigation = navigation, selected = tab, onSelect = selectTab)
                }
            },
            // OFFLINE SURFACE (audit 12 cross-cut): the phone shell had no offline chip; the TV shell did
            // (TvConnectivity). The pill floats just above the bottom bar whenever the default network
            // loses its VALIDATED capability, debounced so transient drops do not flash it.
            snackbarHost = { OfflineChip(Modifier.padding(VortXTheme.spacing.md)) },
        ) { padding ->
            val content = Modifier.padding(padding)
            // SD-8: Search and Discover unlock on EITHER a Stremio or a VortX sign-in, mirroring Apple's
            // `account.isSignedIn || vortxSync.isSignedIn` gate. Signed out, both show a sign-in prompt.
            val accountSignedIn = authState is AuthState.SignedIn ||
                vortxSessionUi is VortXSyncManager.SessionUiState.SignedIn
            val browseContent: @Composable (Modifier) -> Unit = { browseModifier ->
                if (mergeDiscoverSearch) {
                    MergedDiscoverSearchScreen(
                        discoverViewModel = viewModel<DiscoverViewModel>(factory = factory),
                        searchViewModel = viewModel<SearchViewModel>(factory = factory),
                        onLiveItem = if (hiddenTabs.hideLive) null else ::openLiveItem,
                        onItem = onCinemaItem,
                        modifier = browseModifier,
                        signedIn = accountSignedIn,
                        hideLive = hiddenTabs.hideLive,
                        reselectSignal = discoverReselect,
                        quickActions = {
                            PlayLinkEntry(onClick = { showPlayLink = true }, onDebridLibraryClick = { showDebridLibrary = true })
                        },
                    )
                } else {
                    DiscoverScreen(
                        viewModel = viewModel<DiscoverViewModel>(factory = factory),
                        onItem = onCinemaItem,
                        modifier = browseModifier,
                        signedIn = accountSignedIn,
                        hideLive = hiddenTabs.hideLive,
                        reselectSignal = discoverReselect,
                    )
                }
            }
            when (tab) {
                Tab.HOME -> Column(content.fillMaxSize()) {
                    if (modesOnHome) {
                        Row(
                            modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())
                                .padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
                            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        ) {
                            Chip("Featured", homeMode == CinemaHomeMode.FEATURED,
                                onClick = { savedHomeModeName = CinemaHomeMode.FEATURED.name }, modifier = Modifier.heightIn(min = 48.dp))
                            Chip("Discover", homeMode == CinemaHomeMode.BROWSE,
                                onClick = { savedHomeModeName = CinemaHomeMode.BROWSE.name }, modifier = Modifier.heightIn(min = 48.dp))
                        }
                    }
                    if (mergeHomeDiscover && homeMode == CinemaHomeMode.BROWSE) {
                        browseContent(Modifier.weight(1f))
                    } else HomeWithPinnedFolders(tv = false, onPlay = ::playShareFile) {
                        HomeScreen(
                            viewModel = viewModel<HomeViewModel>(factory = factory),
                            onCalendarStation = if (hiddenTabs.hideLive) null else { vm, item, key ->
                                com.vortx.android.ui.components.calendarVisit(vm, item, key, detailGeneration,
                                    LiveTVPreferences.shared(appContext), profileStore)?.let(::openStation)
                            },
                            liveRow = com.vortx.android.ui.components.rememberLiveHomeRow(
                                factory, !hiddenTabs.hideLive, tv = false, open = ::openLiveItem),
                            onItem = onItem,
                            modifier = Modifier.weight(1f),
                            onDirectResume = openDirectResume,
                            onDiscover = if (hiddenTabs.hideDiscover) null else {
                                {
                                    if (mergeHomeDiscover) savedHomeModeName = CinemaHomeMode.BROWSE.name
                                    else savedTabName = Tab.DISCOVER.name
                                }
                            },
                            onBrowseCatalog = { catalog ->
                                catalogBrowseIsClientRail = catalog.engineIndex == null ||
                                    com.vortx.android.ui.components.useHomeWatchSnapshot(appContext)
                                catalogBrowseTarget = HomeCatalogTarget(catalog.id, catalog.title)
                            },
                            onCatalogItem = onCinemaItem,
                            opensQuickView = cinemaQuickView,
                            onQuickView = { item -> presentQuickView(item) },
                            onImportedCollections = openImportedCollections,
                            onAddons = { showAddons = true },
                        )
                    }
                }
                Tab.DISCOVER -> browseContent(content)
                Tab.LIVE -> {
                    val vm = viewModel<LiveViewModel>(factory = factory)
                    LiveScreen(vm, { item, key -> openLiveItem(vm, item, key) }, content)
                }
                Tab.LIBRARY -> LibraryScreen(
                    viewModel = viewModel<LibraryViewModel>(factory = factory),
                    landingViewModel = viewModel<LibraryLandingViewModel>(key = "library-history", factory = factory),
                    onItem = onCinemaItem,
                    modifier = content,
                    onDirectResume = openDirectResume,
                    onContinueDetails = onItem,
                    onRandomPlay = onRandomLibraryPlay,
                    onMixPlay = mix@{ launch ->
                        if (playing != null || savedDetailId != null || fileRecoveryPausedNow() || !launch.current()) return@mix false
                        onRandomLibraryPlay(launch.item, launch.gesture)
                        val request = pendingRandomTitlePlayRequest?.takeIf { it.providerGesture === launch.gesture }
                            ?: return@mix false
                        pendingRandomTitlePlayRequest = request.copy(mixLaunch = launch)
                        true
                    },
                    onDownloads = { showDownloads = true },
                    onWatchlist = { showWatchlist = true },
                    onPreviouslyWatched = { showPreviouslyWatched = true },
                    onSmartCollections = ({ showSmartCollections = true })
                        .takeIf { com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids != true },
                    onNetworkShares = ({ showNetworkShares = true })
                        .takeIf { com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids != true },
                )
                Tab.SEARCH -> SearchScreen(
                    viewModel<SearchViewModel>(factory = factory),
                    onCinemaItem,
                    content,
                    signedIn = accountSignedIn,
                    reselectSignal = searchReselect,
                    onLiveItem = if (hiddenTabs.hideLive) null else ::openLiveItem,
                    leadingSlot = {
                        PlayLinkEntry(
                            onClick = { showPlayLink = true },
                            onDebridLibraryClick = { showDebridLibrary = true },
                        )
                    },
                )
                Tab.ADDONS -> AddonsScreen(
                    // The direct destination and legacy Settings overlay share one content owner.
                    viewModel = viewModel<AddonsViewModel>(key = "addons-content", factory = factory),
                    onBack = { savedTabName = Tab.HOME.name },
                    // This screen owns its compact toolbar. Consume shell padding so that toolbar
                    // never reapplies the status inset, including under persistent wide navigation.
                    modifier = content.consumeWindowInsets(padding),
                    watchPartyRoom = partyRoom.takeUnless { navigation.topNavigation },
                    onDiscover = { showAddonStore = true },
                    onInstallByQr = { addonPairingViewer = it },
                    onOpenAccount = if (syncManager != null) ({ showVortxAccount = true }) else null,
                )
                Tab.SETTINGS -> SettingsScreen(
                    authState = authState,
                    // The VortX account row: live signed-in summary straight off the sync manager's
                    // account flow. Null manager (preview / keystore failure) hides the row entirely.
                    // The conditional collect is safe: [syncManager] is process-constant, so the
                    // composition never flips between the two branches.
                    vortxAccountValue = syncManager?.let {
                        when (val session = vortxSessionUi) {
                            is VortXSyncManager.SessionUiState.SignedIn ->
                                session.account.username.ifEmpty { session.account.email }
                            VortXSyncManager.SessionUiState.SignedOut -> "Not signed in"
                            VortXSyncManager.SessionUiState.UnknownOrUnavailable ->
                                "Secure session unavailable · Tap to retry"
                            null -> "Secure session unavailable · Tap to retry"
                        }
                    },
                    onVortxAccountClick = {
                        if (vortxSessionUi == VortXSyncManager.SessionUiState.UnknownOrUnavailable) {
                            syncManager?.retrySessionRestore()
                        } else {
                            showVortxAccount = true
                        }
                    },
                    onProfilesClick = { showProfiles = true },
                    onOpenProfilePickerTools = pickerRestoreStatusEntryAction(syncManager,
                        pickerToolsModel.controller.restoreAvailable, fileRecoveryPausedNow, pickerToolsModel::openRestoreStatus),
                    onAppearanceScreenClick = { showAppearance = true },
                    onTabBarScreenClick = { showTabBar = true },
                    onAccountClick = { showAccount = true },
                    onAddonsClick = { showAddons = true },
                    onIntegrationsClick = { showIntegrations = true },
                    onMediaServersClick = { showMediaServers = true },
                    onLiveTvClick = { showLiveTv = true },
                    onDownloadsClick = { showDownloads = true },
                    onPlaybackClick = { showPlayback = true },
                    onSourcesClick = { showSources = true },
                    onUsenetServersClick = { showUsenetServers = true },
                    onNzbIndexersClick = { showNzbIndexers = true },
                    onMetadataKeysClick = { showMetadataKeys = true },
                    onPosterStyleClick = { showPosterStyle = true },
                    onHomeDiscoverClick = { showHomeDiscover = true },
                    onDebridKeysScreenClick = {
                        restoreDebridServicesFocus = false
                        showDebridKeys = true
                    },
                    onLibraryClick = { showLibraryTransfer = true },
                    onImportedCollectionsClick = openImportedCollections,
                    onBackupClick = { showBackup = true },
                    onWatchStatsClick = { showWatchStats = true },
                    onWhatsNewClick = { showWhatsNew = true },
                    settingsScrollState = settingsScrollState,
                    onDiagnosticsClick = { showDiagnostics = true },
                    debridServicesFocusRequester = debridServicesFocusRequester,
                    modifier = content,
                    onOpenGallery = { showGallery = true },
                )
            }
        }
        }
    }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CinemaCompactTopBar(title: String, partyRoom: WatchPartyRoom?, onSwitchProfile: () -> Unit) {
    CenterAlignedTopAppBar(
        // Reserve the same width on both sides so the logo stays centred on small screens.
        navigationIcon = { Spacer(Modifier.width(if (partyRoom == null) 48.dp else 96.dp)) },
        title = {
            BoxWithConstraints {
                val logo = Modifier.clearAndSetSemantics {
                    contentDescription = "VortX"
                    paneTitle = title
                    heading()
                }
                val scale = LocalDensity.current.fontScale
                if (maxWidth >= 22.dp + 80.dp * scale && scale <= 1.65f) Wordmark(logo)
                else VortXMark(logo, fixedBrand = false)
            }
        },
        actions = {
            WatchPartyToolbarIcon(partyRoom)
            IconButton(onClick = onSwitchProfile, modifier = Modifier.size(48.dp)) {
                NavigationIcon(VortXIcons.profiles, contentDescription = "Switch Profile")
            }
        },
        colors = TopAppBarDefaults.topAppBarColors(
            containerColor = Color.Transparent,
            scrolledContainerColor = Color.Transparent,
        ),
        modifier = Modifier.vortxGlassStrip(VortXGlass.navigationFillAlpha),
    )
}

@Composable
private fun CinemaWideNavigation(
    tabs: List<Tab>,
    showWordmark: Boolean,
    selected: Tab,
    onSelect: (Tab) -> Unit,
    onSwitchProfile: () -> Unit,
    partyRoom: WatchPartyRoom?,
) {
    val tabsState = rememberLazyListState()
    LaunchedEffect(selected, tabs) {
        val index = tabs.indexOf(selected)
        if (index >= 0) tabsState.scrollToItem(index)
    }
    Box(
        modifier = Modifier.fillMaxWidth().vortxGlassStrip(VortXGlass.navigationFillAlpha).statusBarsPadding(),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier.widthIn(max = 1_200.dp).fillMaxWidth()
                .padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            if (showWordmark) Wordmark()
            LazyRow(
                state = tabsState,
                modifier = Modifier.weight(1f).selectableGroup(),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                items(tabs, key = { it.name }) { destination ->
                    Chip(
                        label = destination.label,
                        selected = destination == selected,
                        onClick = { onSelect(destination) },
                        leadingIcon = destination.icon,
                        modifier = Modifier.heightIn(min = 48.dp).viewerFocusRing(),
                    )
                }
            }
            WatchPartyToolbarIcon(partyRoom)
            IconButton(onClick = onSwitchProfile, modifier = Modifier.size(48.dp)) {
                NavigationIcon(VortXIcons.profiles, contentDescription = "Switch Profile")
            }
        }
    }
}

@Composable
private fun CinemaCompactNavigation(
    navigation: CinemaWindowNavigation,
    selected: Tab,
    onSelect: (Tab) -> Unit,
) {
    var moreExpanded by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val selection = colors.glassAction(VortXGlass.chipSelectedAlpha,
        backdrop = colors.glassFill(VortXGlass.navigationFillAlpha).compositeOver(colors.canvas))
    val itemColors = NavigationBarItemDefaults.colors(
        selectedIconColor = selection.ink,
        selectedTextColor = colors.textPrimary,
        indicatorColor = selection.fill,
        unselectedIconColor = colors.textSecondary,
        unselectedTextColor = colors.textSecondary,
    )
    NavigationBar(
        containerColor = Color.Transparent,
        tonalElevation = 0.dp,
        modifier = Modifier.vortxGlassStrip(VortXGlass.navigationFillAlpha),
    ) {
        navigation.primary.forEach { slot ->
            val destination = Tab.entries.first { it.slot == slot }
            key(destination.name) {
                NavigationBarItem(
                    selected = destination == selected,
                    onClick = { onSelect(destination) },
                    icon = { Icon(destination.icon, contentDescription = null) },
                    label = { Text(destination.label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    colors = itemColors,
                    modifier = Modifier.heightIn(min = 48.dp).semantics { contentDescription = destination.label },
                )
            }
        }
        if (navigation.overflow.isNotEmpty()) {
            val overflowSelected = navigation.selectsOverflow(selected.slot)
            key("navigation-more") {
                NavigationBarItem(
                    selected = overflowSelected,
                    onClick = { moreExpanded = true },
                    icon = {
                        Box {
                            Icon(if (overflowSelected) selected.icon else VortXIcons.moreHoriz, contentDescription = null)
                            GlassDropdownMenu(
                                expanded = moreExpanded,
                                onDismissRequest = { moreExpanded = false },
                                fillAlpha = VortXGlass.navigationFillAlpha,
                                shape = RoundedCornerShape(20.dp),
                                modifier = Modifier.heightIn(max = 480.dp),
                            ) {
                                navigation.overflow.forEach { slot ->
                                    val destination = Tab.entries.first { it.slot == slot }
                                    key(destination.name) {
                                        // The popup can float above artwork, outside the bar's known canvas.
                                        val choice = if (destination == selected) colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                                        DropdownMenuItem(
                                            text = { Text(destination.label, color = choice?.ink ?: colors.textPrimary) },
                                            leadingIcon = {
                                                Icon(destination.icon, contentDescription = null,
                                                    tint = choice?.ink ?: colors.textPrimary)
                                            },
                                            trailingIcon = {
                                                if (choice != null) Icon(VortXIcons.checkmarkCircle, contentDescription = "Selected", tint = choice.ink)
                                            },
                                            onClick = { moreExpanded = false; onSelect(destination) },
                                            modifier = Modifier.heightIn(min = 48.dp).vortxMenuChoice(choice),
                                        )
                                    }
                                }
                            }
                        }
                    },
                    label = { Text(if (overflowSelected) selected.label else "More", maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    colors = itemColors,
                    modifier = Modifier.heightIn(min = 48.dp).semantics {
                        contentDescription = "More destinations"
                        stateDescription = if (overflowSelected) selected.label else "Opens navigation menu"
                    },
                )
            }
        }
    }
}

// Keep the player and its handoff callbacks in a separate Compose method. Inlining this Box
// into the entire phone router made D8 reuse the binge counter register for a Playable.
@Composable
private fun PlayerRouteLayer(content: @Composable BoxScope.() -> Unit) {
    Box(content = content)
}

/// The bad-source ladder's in-flight affordance: a dimmed frame + spinner while the next ranked source
/// resolves, so a junk/dead source reads as "finding you a working file", never as a finished episode
/// or a dead player. Closed automatically when the retried source's playable swaps in (the overlay
/// state is keyed per playable).
@Composable
private fun RetryingSourceOverlay() {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.6f)),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(10.dp),
            modifier = Modifier
                .vortxGlassPanel(RoundedCornerShape(14.dp))
                .padding(horizontal = 28.dp, vertical = 22.dp),
        ) {
            CircularProgressIndicator(color = VortXTheme.colors.accent, modifier = Modifier.size(40.dp))
            Text(
                text = "That file wasn't right",
                color = Color.White,
                fontWeight = FontWeight.SemiBold,
                fontSize = 16.sp,
            )
            Text(
                text = "Trying another source",
                color = Color.White.copy(alpha = 0.75f),
                fontSize = 13.sp,
            )
        }
    }
}

/// The manual fallback after the auto-retry ladder exhausts: a clear splash listing the ranked sources
/// for THIS target so the viewer picks one to keep watching. Never auto-advances and never silently
/// gives up; the only exits are a pick (which plays) or Back (to the detail page's full list). Rows are
/// disabled while a pick is resolving so a double-tap cannot race two resolves.
@Composable
internal fun ManualSourcePickOverlay(
    candidates: List<StreamSource>,
    menu: PlayerSourceMenu,
    liveBackups: LiveBackupMenu? = null,
    tv: Boolean = false,
    backupCurrent: () -> Boolean = { false },
    resolving: Boolean,
    onPick: (StreamSource) -> Unit,
    onRefind: () -> Unit,
    onClose: () -> Unit,
) {
    val groups = remember(menu, candidates) { menu.shownGroups(candidates) }
    val revision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()
    val guide = rememberSourceGuide(menu.observations ?: menu, groups, menu.prefs, revision, menu.observations)
    val sources = remember(guide, candidates) { candidates.filter { guide.accepts(it) } }
    val filterFocus = remember { mutableStateOf(false) }
    val firstSourceFocus = remember { FocusRequester() }
    val closeFocus = remember { FocusRequester() }
    // Move remote focus away from the covered player. Back remains reachable while resolving,
    // and a failed resolve returns focus to the re-enabled source list on the next frame.
    LaunchedEffect(sources.firstOrNull()?.id, resolving) {
        withFrameNanos { }
        if (filterFocus.value && !resolving) return@LaunchedEffect
        runCatching {
            if (sources.isNotEmpty() && !resolving) firstSourceFocus.requestFocus()
            else closeFocus.requestFocus()
        }
    }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.8f)),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth(0.92f)
                .vortxGlassPanel(RoundedCornerShape(14.dp))
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(
                text = "Couldn't find a working source",
                color = Color.White,
                fontWeight = FontWeight.Bold,
                fontSize = 17.sp,
            )
            Text(
                text = "The last few files didn't play right. Pick a source to keep watching.",
                color = Color.White.copy(alpha = 0.75f),
                fontSize = 13.sp,
            )
            LiveBackupButton(liveBackups, tv, canSwitch = { !resolving && backupCurrent() }, exit = onClose)
            if (candidates.isNotEmpty()) {
                Text(
                    text = guide.button,
                    color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.then(manualSourceControlFocus())
                        .onFocusChanged { filterFocus.value = it.isFocused }
                        .clickable(enabled = !resolving, onClick = guide.toggle)
                        .heightIn(min = 48.dp).padding(horizontal = 10.dp, vertical = 12.dp),
                )
            }
            if (sources.isEmpty()) {
                Text(
                    text = when {
                        !guide.compatibleOnly -> "No sources are loaded for this title. Go back to browse the full list."
                        guide.checking -> androidx.compose.ui.res.stringResource(com.vortx.android.R.string.source_guide_checking)
                        else -> androidx.compose.ui.res.stringResource(com.vortx.android.R.string.source_guide_empty)
                    },
                    color = Color.White.copy(alpha = 0.75f),
                    fontSize = 14.sp,
                    modifier = Modifier.padding(vertical = 8.dp),
                )
            } else {
                LazyColumn(
                    modifier = Modifier.weight(1f, fill = false).heightIn(max = 320.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    items(sources, key = { it.id }) { source ->
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .vortxGlass(RoundedCornerShape(10.dp), fillAlpha = VortXGlass.sourceFillAlpha,
                                    highlight = 0.28f, shadow = VortXGlass.Shadow.card)
                                .then(manualSourceControlFocus(if (source.id == sources.firstOrNull()?.id) firstSourceFocus else null))
                                .clickable(enabled = !resolving) { onPick(source) }
                                .padding(horizontal = 14.dp, vertical = 10.dp),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Text(
                                text = listOf(StreamRanking.qualityLabel(source), source.addon)
                                    .filter { it.isNotBlank() }
                                    .joinToString(" · "),
                                color = Color.White,
                                fontWeight = FontWeight.SemiBold,
                                fontSize = 13.sp,
                            )
                            val reason = guide.explain(source)
                            if (reason.isNotBlank()) Text(reason, color = Color.White, fontSize = 13.sp)
                            Text(
                                text = source.title,
                                color = Color.White.copy(alpha = 0.8f),
                                fontSize = 12.sp,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
            // Re-find is the escape hatch when the ranked ladder is exhausted: re-query the add-ons fresh
            // (all logic in [DetailViewModel.refreshSources]) so expired/dead sources are replaced, then
            // drop back to the detail page where the fresh, re-ranked list appears. Back keeps today's exit.
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "Re-find sources",
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 14.sp,
                    modifier = Modifier
                        .then(manualSourceControlFocus())
                        .clickable(enabled = !resolving, onClick = onRefind)
                        .padding(horizontal = 10.dp, vertical = 8.dp),
                )
                Text(
                    text = if (resolving) "Cancel loading" else "Back",
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 14.sp,
                    modifier = Modifier
                        .then(manualSourceControlFocus(closeFocus))
                        .clickable(onClick = onClose)
                        .padding(horizontal = 10.dp, vertical = 8.dp),
                )
            }
        }
    }
}

@Composable
private fun manualSourceControlFocus(requester: FocusRequester? = null): Modifier {
    var focused by remember { mutableStateOf(false) }
    return Modifier
        .then(if (requester != null) Modifier.focusRequester(requester) else Modifier)
        .onFocusChanged { focused = it.isFocused }
        .border(2.dp, if (focused) VortXTheme.colors.accent else Color.Transparent, RoundedCornerShape(10.dp))
}
