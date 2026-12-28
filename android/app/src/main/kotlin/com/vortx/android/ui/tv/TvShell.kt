package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Group
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.model.AuthState
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.party.partyActionDescription
import com.vortx.android.profile.ProfileSelectionRequest
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.ui.prefs.TabBarPrefs
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.screens.DebridLibraryScreen
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.settings.LocalViewerLayout
import com.vortx.android.ui.settings.ViewerSettingsVisit
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.viewerCanvas
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.glassFill
import com.vortx.android.ui.network.HomeWithPinnedFolders
import com.vortx.android.ui.viewmodel.AddonPairingViewModel
import com.vortx.android.ui.viewmodel.AddonStoreViewModel
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.ui.viewmodel.DiscoverViewModel
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.LibraryViewModel
import com.vortx.android.ui.viewmodel.LibraryLandingViewModel
import com.vortx.android.library.WatchlistStore
import com.vortx.android.ui.viewmodel.SearchViewModel
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory

/// The five 10-foot top-level surfaces, the couch analogue of the phone [com.vortx.android.ui.VortXApp]'s
/// bottom-nav [Tab] set. Kept in the exact same order and with the same glyphs so the two form factors read
/// as one product.
enum class TvDestination(val label: String, val icon: ImageVector) {
    HOME("Home", com.vortx.android.ui.theme.VortXIcons.home),
    DISCOVER("Discover", com.vortx.android.ui.theme.VortXIcons.discover),
    LIVE("Live TV", com.vortx.android.ui.theme.VortXIcons.live),
    LIBRARY("Library", com.vortx.android.ui.theme.VortXIcons.library),
    // DOWNLOADS is an Android-TV rail entry (Apple TV keeps its offline list inside Library, but a persistent
    // rail entry guarantees the couch downloads UI is reachable regardless of where a download was started).
    // ADDONS is a top-level entry mirroring the Apple TV Add-ons tab; it is also reachable under Settings.
    DOWNLOADS("Downloads", com.vortx.android.ui.theme.VortXIcons.download),
    SEARCH("Search", com.vortx.android.ui.theme.VortXIcons.search),
    ADDONS("Add-ons", com.vortx.android.ui.theme.VortXIcons.addon),
    SETTINGS("Settings", com.vortx.android.ui.theme.VortXIcons.settings),
}

/// The Android TV navigation shell: a left focus rail beside the current destination. This is the 10-foot
/// analogue of the phone shell's bottom [androidx.compose.material3.NavigationBar] -- a side rail, because a
/// D-pad steps naturally up/down a vertical list and into the wall to its right, where a bottom bar would
/// force an awkward long down-travel past every row on every set. It sits UNDER the detail + player overlays
/// (which [TvApp] keeps above it), so the existing Home -> Detail -> Play flow is untouched: this only adds
/// the four sibling surfaces and the way to reach them.
///
/// Every destination is driven by the SAME ViewModel the phone screen uses, built through the SAME
/// [StremioXViewModelFactory] with the shared engine [repo] -- there is no forked business logic and no
/// second data path. Because those ViewModels read the active profile (and its Kids source guard) exactly
/// as the phone does, every TV surface honors the active profile by construction. Selecting a title on any
/// surface calls [onItem], which [TvApp] turns into the shared [TvDetailScreen].
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvShell(
    repo: CatalogRepository,
    auth: AuthRepository,
    onItem: (MetaItem) -> Unit,
    destination: TvDestination,
    onDestinationChange: (TvDestination) -> Unit,
    searchFocusRestoreSignal: Int,
    onRestoreSearchFocus: () -> Unit,
    modifier: Modifier = Modifier,
    // A finished download plays straight into the shell's player slot (no detail page). Default no-op keeps
    // the shell usable in a @Preview / test.
    onPlayLocal: (Playable) -> Unit = {},
    syncManager: VortXSyncManager? = null,
    onProfileSelected: (ProfileSelectionRequest) -> Unit = {},
    onRandomPlay: (MetaItem, () -> Boolean) -> Unit = { item, _ -> onItem(item) },
    onImportedCollections: ((Boolean) -> Unit)? = null,
    importedCollectionsOpen: Boolean = false,
    importedFromHome: Boolean = true,
    importedReturnSignal: Int = 0,
    onOpenProfilePickerTools: (() -> Unit)? = null,
    onLocalResume: (MetaItem) -> Unit = onItem,
    partyRoom: WatchPartyRoom? = null,
    onLiveItem: (LiveViewModel, MetaItem, String) -> Unit = { _, item, _ -> onItem(item) },
    onMixPlay: ((com.vortx.android.ui.library.SeriesMixLaunch) -> Boolean)? = null,
    onCalendarStation: ((LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    val appContext = LocalContext.current.applicationContext
    // Bumped when the active tab is re-selected on the rail. A depth-aware destination (Add-ons) pops its own
    // stack back to root; a browse surface (Home, Discover) scrolls its list back to the top -- the 10-foot
    // analogue of re-tapping a bottom-nav tab to pop to root / scroll to top (Apple `scrollToTopOnBump`).
    var reselectSignal by remember { mutableStateOf(0) }
    var showPlayLinkSheet by remember { mutableStateOf(false) }
    var showDebridLibrary by remember { mutableStateOf(false) }
    var libraryRoute by remember { mutableStateOf(TvLibraryRoute.LANDING) }
    var libraryReturnRoute by remember { mutableStateOf(TvLibraryRoute.DOWNLOADS) }
    var libraryRestoreFocusSignal by remember { mutableStateOf(0) }
    var downloadRouteGeneration by remember { mutableStateOf(0L) }
    val libraryEntryFocus = remember {
        listOf(TvLibraryRoute.DOWNLOADS, TvLibraryRoute.WATCHLIST, TvLibraryRoute.HISTORY, TvLibraryRoute.SMART_COLLECTIONS,
            TvLibraryRoute.NETWORK_SHARES)
            .associateWith { FocusRequester() }
    }
    var homeBrowseSelected by remember { mutableStateOf(false) }
    val debridKeys = remember(appContext) { DebridKeys(appContext) }
    val debridLibraryFocus = remember { FocusRequester() }
    val modalVisible = showPlayLinkSheet || showDebridLibrary || importedCollectionsOpen
    if (modalVisible) TvAmbientBlocker()
    val capturedDownloadRoute = downloadRouteGeneration
    val onPlayDownloaded: (Playable) -> Unit = { playable ->
        if (downloadRouteGeneration == capturedDownloadRoute) onPlayLocal(playable)
    }
    fun changeDestination(next: TvDestination) {
        downloadRouteGeneration += 1
        onDestinationChange(next)
    }
    fun openLibraryRoute(route: TvLibraryRoute) {
        downloadRouteGeneration += 1
        libraryReturnRoute = route
        libraryRoute = route
    }
    fun closeLibraryRoute() {
        downloadRouteGeneration += 1
        libraryRoute = TvLibraryRoute.LANDING
        libraryRestoreFocusSignal++
    }
    LaunchedEffect(libraryRestoreFocusSignal) {
        if (libraryRestoreFocusSignal > 0 && destination == TvDestination.LIBRARY) {
            withFrameNanos { }
            runCatching { libraryEntryFocus[libraryReturnRoute]?.requestFocus() }
        }
    }

    fun dismissSearchOverlay() {
        showPlayLinkSheet = false
        showDebridLibrary = false
        if (destination == TvDestination.SEARCH) onRestoreSearchFocus()
    }

    // Every rail tab (except the always-present Home + Settings) honors the SAME cross-platform "Show <tab>"
    // preferences the phone shell reads (TabBarPrefs, keys `vortx.tabs.hide.discover|live|library|search`):
    // a hidden tab drops from the rail, and if it was the active surface the shell falls back to Home. This
    // is the couch analogue of the phone Tab bar screen, driven by the exact same keys so a change on either
    // form factor moves the same value.
    val tabBarPrefs = remember(appContext) { TabBarPrefs(appContext) }
    val hiddenTabs by tabBarPrefs.state.collectAsStateWithLifecycle()
    val homePreferences = remember(appContext) { HomeDiscoverPreferences(appContext) }
    var mergeHomeDiscover by remember(homePreferences) { mutableStateOf(homePreferences.mergeHomeDiscover) }
    DisposableEffect(homePreferences) {
        val stop = homePreferences.observeChanges { mergeHomeDiscover = homePreferences.mergeHomeDiscover }
        onDispose { stop() }
    }
    val destinations = remember(hiddenTabs, mergeHomeDiscover) {
        TvDestination.entries.filter { dest ->
            when (dest) {
                TvDestination.DISCOVER -> !mergeHomeDiscover && !hiddenTabs.hideDiscover
                TvDestination.LIVE -> !hiddenTabs.hideLive
                TvDestination.LIBRARY -> !hiddenTabs.hideLibrary
                TvDestination.SEARCH -> !hiddenTabs.hideSearch
                TvDestination.HOME, TvDestination.DOWNLOADS, TvDestination.ADDONS, TvDestination.SETTINGS -> true
            }
        }
    }
    LaunchedEffect(destinations, destination, mergeHomeDiscover, hiddenTabs.hideDiscover) {
        // A legacy Discover route is translated to the visible Browse mode before the removed rail entry
        // heals to Home. A hidden Discover preference also hides Browse and heals to Featured.
        if (destination == TvDestination.DISCOVER && mergeHomeDiscover) {
            homeBrowseSelected = !hiddenTabs.hideDiscover
        }
        if (!mergeHomeDiscover || hiddenTabs.hideDiscover) homeBrowseSelected = false
        if (destination !in destinations) changeDestination(TvDestination.HOME)
    }

    // SD-8: Discover and Search gate on a sign-in. On TV the available signal is the engine's Stremio
    // auth state (the VortX-primary sign-in surface is a separate TV parity item); a signed-out set sees
    // the sign-in prompt on those two tabs instead of empty add-on results.
    val authState by auth.authState.collectAsStateWithLifecycle()
    val signedIn = authState is AuthState.SignedIn

    // A single D-pad Back from any non-Home surface returns to Home rather than dropping out of the app --
    // the couch convention (and what a viewer expects after a deliberate tab move). Disabled on Home so the
    // system default (leave the app) still applies there. When a detail/player overlay is up it is composed
    // ABOVE this shell with its own BackHandler, so this one is inert underneath it -- the existing
    // Home -> Detail -> Play back stack is unchanged.
    BackHandler(enabled = destination != TvDestination.HOME) { changeDestination(TvDestination.HOME) }
    BackHandler(enabled = destination == TvDestination.HOME && homeBrowseSelected) { homeBrowseSelected = false }
    BackHandler(enabled = destination == TvDestination.LIBRARY && libraryRoute != TvLibraryRoute.LANDING, onBack = ::closeLibraryRoute)

    // One factory for the shell, carrying the app Context so SearchViewModel's history store resolves --
    // the same construction the phone shell uses at VortXApp.kt. Home/Discover/Library ignore the Context.
    val factory = StremioXViewModelFactory(
        repo = repo,
        auth = auth,
        appContext = appContext,
        homeSurface = HomeRailSurface.TV,
    )

    ViewerSettingsVisit(destination == TvDestination.SETTINGS)
    val top = LocalViewerLayout.current?.value?.topOnTv == true
    val selectDestination: (TvDestination) -> Unit = { dest ->
        if (dest == TvDestination.LIBRARY && libraryRoute != TvLibraryRoute.LANDING) closeLibraryRoute()
        if (dest == destination) reselectSignal++ else changeDestination(dest)
    }
    Box(modifier = modifier.fillMaxSize().viewerCanvas(tv = true)) {
        Column(Modifier.fillMaxSize().focusProperties { canFocus = !modalVisible }) {
        if (top) TvNavRail(destinations, destination, partyRoom, top = true, onSelect = selectDestination)
        // Keep the destination at the same composition path while the navigation moves.
        Row(Modifier.weight(1f).fillMaxWidth()) {
            if (!top) TvNavRail(destinations, destination, partyRoom, onSelect = selectDestination)
            Box(modifier = Modifier.weight(1f).fillMaxHeight()) {
            // Only the selected destination's ViewModel is instantiated (lazily inside the branch); each is
            // retained in the Activity's ViewModelStore by its default class key, so switching tabs keeps a
            // surface's state (Home's live stream, a Search query) exactly as the phone shell does.
            when (destination) {
                TvDestination.HOME -> Column(modifier = Modifier.fillMaxSize()) {
                    if (mergeHomeDiscover && !hiddenTabs.hideDiscover) {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.sm),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        ) {
                            TvFilterChip("Featured", selected = !homeBrowseSelected, onClick = { homeBrowseSelected = false })
                            TvFilterChip("Browse", selected = homeBrowseSelected, onClick = { homeBrowseSelected = true })
                        }
                    }
                    if (mergeHomeDiscover && homeBrowseSelected && !hiddenTabs.hideDiscover) {
                        TvDiscoverScreen(viewModel<DiscoverViewModel>(factory = factory), onItem, modifier = Modifier.weight(1f), signedIn = signedIn, reselectSignal = reselectSignal)
                    } else HomeWithPinnedFolders(tv = true, onPlay = onPlayDownloaded) {
                        TvFavouriteAppsRow()
                        TvHomeScreen(viewModel<HomeViewModel>(factory = factory), onItem, modifier = Modifier.weight(1f), reselectSignal = reselectSignal,
                            liveRow = com.vortx.android.ui.components.rememberLiveHomeRow(
                                factory, !hiddenTabs.hideLive, tv = true, open = onLiveItem),
                            onImportedCollections = onImportedCollections?.let { open -> { open(true) } },
                            onAddons = { changeDestination(TvDestination.ADDONS) },
                            importedReturnSignal = if (importedFromHome) importedReturnSignal else 0,
                            partyRoom = partyRoom,
                            onLocalResume = onLocalResume)
                    }
                }
                TvDestination.DISCOVER ->
                    TvDiscoverScreen(
                        viewModel<DiscoverViewModel>(factory = factory),
                        onItem,
                        signedIn = signedIn,
                        reselectSignal = reselectSignal,
                    )
                TvDestination.LIVE -> {
                    val vm = viewModel<LiveViewModel>(factory = factory)
                    TvLiveScreen(vm, { item, key -> onLiveItem(vm, item, key) })
                }
                TvDestination.LIBRARY -> {
                    val landingViewModel = viewModel<LibraryLandingViewModel>(factory = factory)
                    Box(modifier = Modifier.fillMaxSize()) {
                        // Retain the landing grid, filters and its focused entry underneath depth routes.
                        TvLibraryScreen(
                            viewModel = viewModel<LibraryViewModel>(factory = factory),
                            landingViewModel = landingViewModel,
                            onItem = onItem,
                            onRandomPlay = onRandomPlay,
                            onMixPlay = onMixPlay,
                            onLocalResume = onLocalResume,
                            pickerActive = libraryRoute == TvLibraryRoute.LANDING,
                            onDownloads = { openLibraryRoute(TvLibraryRoute.DOWNLOADS) },
                            onWatchlist = { openLibraryRoute(TvLibraryRoute.WATCHLIST) },
                            onPreviouslyWatched = { openLibraryRoute(TvLibraryRoute.HISTORY) },
                            entryFocusRequesters = libraryEntryFocus,
                            onSmartCollections = ({ openLibraryRoute(TvLibraryRoute.SMART_COLLECTIONS) })
                                .takeIf { com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids != true },
                            onNetworkShares = ({ openLibraryRoute(TvLibraryRoute.NETWORK_SHARES) })
                                .takeIf { com.vortx.android.profile.ProfileStore.sharedOrNull()?.active?.isKids != true },
                            modifier = Modifier.focusProperties { canFocus = libraryRoute == TvLibraryRoute.LANDING },
                        )
                    when (libraryRoute) {
                        TvLibraryRoute.LANDING -> Unit
                        TvLibraryRoute.DOWNLOADS -> Column(modifier = Modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
                            TvLibraryRouteHeader("Downloads", onBack = ::closeLibraryRoute)
                            TvDownloadsScreen(onPlay = onPlayDownloaded, modifier = Modifier.weight(1f), onChooseSource = onItem, repo = repo, partyRoom = partyRoom)
                        }
                        TvLibraryRoute.WATCHLIST -> TvWatchlistScreen(
                            store = WatchlistStore.shared(appContext),
                            onBack = ::closeLibraryRoute,
                            onItem = onItem,
                        )
                        TvLibraryRoute.HISTORY -> TvPreviouslyWatchedScreen(
                            viewModel = landingViewModel,
                            onBack = ::closeLibraryRoute,
                            onItem = onItem,
                        )
                        TvLibraryRoute.SMART_COLLECTIONS -> TvSmartCollectionsScreen(onBack = ::closeLibraryRoute, onItem = onItem)
                        TvLibraryRoute.NETWORK_SHARES -> TvNetworkSharesScreen(onBack = ::closeLibraryRoute, onPlay = onPlayDownloaded)
                    }
                    }
                }
                TvDestination.DOWNLOADS ->
                    TvDownloadsScreen(onPlay = onPlayDownloaded, onChooseSource = onItem, repo = repo, partyRoom = partyRoom)
                TvDestination.SEARCH ->
                    TvSearchScreen(
                        viewModel = viewModel<SearchViewModel>(factory = factory),
                        onItem = onItem,
                        onLiveItem = if (hiddenTabs.hideLive) null else onLiveItem,
                        onPlayLinkClick = {
                            showPlayLinkSheet = true
                        },
                        onDebridLibraryClick = { showDebridLibrary = true },
                        signedIn = signedIn,
                        restoreQuickActionsFocusSignal = searchFocusRestoreSignal,
                    )
                TvDestination.ADDONS ->
                    TvAddonsDestination(
                        repo = repo,
                        auth = auth,
                        syncManager = syncManager,
                        reselectSignal = reselectSignal,
                        onExit = { changeDestination(TvDestination.HOME) },
                    )
                TvDestination.SETTINGS ->
                    TvSettingsScreen(repo = repo, auth = auth, syncManager = syncManager, onItem = onItem, onProfileSelected = onProfileSelected,
                        onOpenDownloads = { changeDestination(TvDestination.DOWNLOADS) },
                        onCalendarStation = if (hiddenTabs.hideLive) null else onCalendarStation,
                        onOpenProfilePickerTools = onOpenProfilePickerTools,
                        onImportedCollections = onImportedCollections?.let { open -> { open(false) } },
                        importedReturnSignal = if (!importedFromHome) importedReturnSignal else 0)
            }

            // Quiet "You're offline" chip pinned to the bottom of the active surface while the device has no
            // validated internet path (Apple RootTabView parity). Non-focusable and overlaid, so the D-pad
            // keeps driving the content beneath and Downloads stays reachable on the rail.
            if (rememberTvOffline()) {
                TvOfflineChip(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(bottom = TvDimens.edge),
                )
            }
            }
        }
        }

        if (showPlayLinkSheet) {
            TvPlayLinkSheet(
                repo = repo,
                partyRoom = partyRoom,
                onPlay = {
                    showPlayLinkSheet = false
                    onPlayLocal(it)
                },
                onDismiss = ::dismissSearchOverlay,
            )
        }
        if (showDebridLibrary) {
            BackHandler(onBack = ::dismissSearchOverlay)
            LaunchedEffect(showDebridLibrary) {
                runCatching { debridLibraryFocus.requestFocus() }
            }
            DebridLibraryScreen(
                keys = debridKeys,
                onPlay = {
                    showDebridLibrary = false
                    onPlayLocal(it)
                },
                onBack = ::dismissSearchOverlay,
                initialFocusRequester = debridLibraryFocus,
                tvMode = true,
            )
        }
    }
}

/** Focus can scroll past Settings on shorter sets. Only an explicit press opens the room. */
@Composable
internal fun TvNavRail(
    destinations: List<TvDestination>,
    selected: TvDestination,
    partyRoom: WatchPartyRoom?,
    top: Boolean = false,
    onSelect: (TvDestination) -> Unit,
) {
    val fill = VortXTheme.colors.glassFill(VortXGlass.navigationFillAlpha)
    val entries: LazyListScope.() -> Unit = {
        items(destinations, key = { it.name }) { dest ->
            TvNavItem(dest.label, dest.icon, selected = dest == selected, onClick = { onSelect(dest) })
        }
        if (partyRoom != null) item(key = "watch-party") {
            val state by partyRoom.session.state.collectAsStateWithLifecycle()
            TvNavItem(label = "Watch Party", icon = Icons.Filled.Group, selected = false,
                description = state.partyActionDescription, onClick = partyRoom::open)
        }
    }
    if (top) {
        val tabs = rememberLazyListState()
        LaunchedEffect(selected, destinations) {
            val index = destinations.indexOf(selected)
            val viewport = tabs.layoutInfo
            val shown = viewport.visibleItemsInfo.any {
                it.index == index && it.offset >= viewport.viewportStartOffset &&
                    it.offset + it.size <= viewport.viewportEndOffset
            }
            if (index >= 0 && !shown) tabs.scrollToItem(index)
        }
        LazyRow(
            state = tabs,
            modifier = Modifier.fillMaxWidth().background(fill),
            contentPadding = PaddingValues(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.sm),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            content = entries,
        )
    } else {
        LazyColumn(
            modifier = Modifier.fillMaxHeight().width(TvDimens.railWidth).background(fill),
            contentPadding = PaddingValues(vertical = TvDimens.edge, horizontal = VortXTheme.spacing.sm),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            content = entries,
        )
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvNavItem(label: String, icon: ImageVector, selected: Boolean, description: String? = null, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    // Focus can travel away from the selected destination. Keep the active fill and use the rim for focus.
    val selection = if (selected) colors.glassAction(VortXGlass.chipSelectedAlpha,
        backdrop = colors.glassFill(VortXGlass.navigationFillAlpha).compositeOver(colors.canvas)) else null
    val content = selection?.ink ?: if (focused) Color.White else colors.textPrimary
    Surface(
        onClick = onClick,
        modifier = Modifier
            .fillMaxWidth()
            .then(if (selected || focused) Modifier.vortxControlLift(VortXShapes.control) else Modifier)
            .onFocusChanged { focused = it.isFocused }
            .semantics {
                this.selected = selected
                if (description != null) stateDescription = description
            },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = selection?.fill ?: Color.Transparent,
            contentColor = content,
            focusedContainerColor = selection?.fill ?: colors.control,
            focusedContentColor = content,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.03f),
        border = ClickableSurfaceDefaults.border(
            focusedBorder = Border(
                border = BorderStroke(3.dp, selection?.ink ?: colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(icon, contentDescription = null, tint = content)
            Spacer(Modifier.width(14.dp))
            Text(
                text = label,
                style = VortXTheme.type.body.copy(color = content),
            )
        }
    }
}

/** Secondary title and Home action. Keep the player control independent of the TV browse style. */
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvWatchPartyAction(room: WatchPartyRoom) {
    val state by room.session.state.collectAsStateWithLifecycle()
    var focused by remember(room) { mutableStateOf(false) }
    val ink = if (focused) Color.White else VortXTheme.colors.textPrimary
    val fill = VortXTheme.colors.artworkFill()
    Surface(
        onClick = room::open,
        modifier = Modifier.vortxControlLift(VortXShapes.pill).onFocusChanged { focused = it.isFocused }
            .semantics { stateDescription = state.partyActionDescription },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.pill),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = Color.White,
            focusedContainerColor = fill,
            focusedContentColor = Color.White,
            disabledContainerColor = fill,
        ),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, Color.White.copy(alpha = 0.6f)), shape = VortXShapes.pill),
            focusedBorder = Border(BorderStroke(3.dp, Color.White), shape = VortXShapes.pill),
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.05f),
    ) {
        Row(Modifier.padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(Icons.Filled.Group, contentDescription = null, modifier = Modifier.size(18.dp), tint = ink)
            Text("Watch Party", style = VortXTheme.type.label.copy(color = ink), maxLines = 1)
        }
    }
}

/// The top-level Add-ons tab: a self-contained three-state stack (installed list -> add-on store / install-by-QR)
/// that reuses the SAME [TvAddonsScreen] / [TvAddonStoreScreen] / [TvAddonPairingScreen] the Settings-nested
/// Add-ons route uses, built on the SAME [StremioXViewModelFactory], so there is one add-ons flow with two entry
/// points (the rail and Settings), not a fork. Depth-aware Back: a sub-screen's own [BackHandler] pops it to the
/// installed root; at the root there is no local handler, so the shell's "Back returns to Home" applies -- and
/// [onExit] gives the visible Back button the same destination. [reselectSignal] (bumped when the Add-ons tab is
/// re-selected on the rail) pops the stack to root, the couch analogue of re-tapping a bottom-nav tab.
@Composable
private fun TvAddonsDestination(
    repo: CatalogRepository,
    auth: AuthRepository,
    syncManager: VortXSyncManager?,
    reselectSignal: Int,
    onExit: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var route by remember { mutableStateOf(TvAddonsRoute.ROOT) }
    var pairingViewer by remember(repo) { mutableStateOf<Any?>(null) }
    LaunchedEffect(reselectSignal) { route = TvAddonsRoute.ROOT }
    when (route) {
        TvAddonsRoute.STORE -> {
            BackHandler { route = TvAddonsRoute.ROOT }
            val storeVm: AddonStoreViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo))
            TvAddonStoreScreen(viewModel = storeVm, onBack = { route = TvAddonsRoute.ROOT }, modifier = modifier)
        }
        TvAddonsRoute.PAIRING -> {
            BackHandler { route = TvAddonsRoute.ROOT }
            val pairingVm: AddonPairingViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo))
            TvAddonPairingScreen(viewModel = pairingVm, viewerToken = pairingViewer,
                onBack = { route = TvAddonsRoute.ROOT }, modifier = modifier)
        }
        TvAddonsRoute.ACCOUNT -> {
            BackHandler { route = TvAddonsRoute.ROOT }
            TvAccountRoute(repo, auth, syncManager, onBack = { route = TvAddonsRoute.ROOT }, modifier = modifier)
        }
        TvAddonsRoute.ROOT -> {
            val addonsVm: AddonsViewModel = viewModel(factory = StremioXViewModelFactory(repo = repo))
            TvAddonsScreen(
                viewModel = addonsVm,
                onBack = onExit,
                onDiscover = { route = TvAddonsRoute.STORE },
                onInstallByQr = { pairingViewer = it; route = TvAddonsRoute.PAIRING },
                onOpenAccount = if (syncManager != null) ({ route = TvAddonsRoute.ACCOUNT }) else null,
                modifier = modifier,
            )
        }
    }
}

private enum class TvAddonsRoute { ROOT, STORE, PAIRING, ACCOUNT }
