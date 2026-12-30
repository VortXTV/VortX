package com.vortx.android.ui.screens

import androidx.compose.foundation.background
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.LocalContinueShelf
import com.vortx.android.ui.components.activate
import com.vortx.android.ui.components.continueActionLabel
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.ui.components.BrowseMotion
import com.vortx.android.ui.components.CardTrailerMenu
import com.vortx.android.ui.components.canOfferCardTrailer
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.home.CollectionsHubSnapshot
import com.vortx.android.home.TOP_PICKS_CATALOG_ID
import com.vortx.android.home.SIMKL_WATCHLIST_CATALOG_ID
import com.vortx.android.home.TRAKT_WATCHLIST_CATALOG_ID
import com.vortx.android.home.UPCOMING_EPISODES_CATALOG_ID
import com.vortx.android.home.UPCOMING_MOVIES_CATALOG_ID
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.home.isHomeContinue
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.home.PhoneHeroPolicy
import com.vortx.android.ui.home.PhoneHeroRequest
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.components.rememberPresentedHomeRows
import com.vortx.android.ui.homeFolderReturnIndex
import com.vortx.android.ui.components.HomeFolderButton
import com.vortx.android.ui.components.HomeLayoutButton
import com.vortx.android.ui.components.HomeGenreBoard
import com.vortx.android.ui.components.HomeGenreGrid
import com.vortx.android.ui.components.HomeGenreSurface
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.ui.components.rememberHomeLayout
import com.vortx.android.ui.components.LocalHomeReleaseDay
import com.vortx.android.ui.UiState
import com.vortx.android.ui.collectionsHubSlot
import com.vortx.android.ui.homeRowKey
import com.vortx.android.ui.homePagingIndex
import com.vortx.android.ui.homeRowsWithHub
import com.vortx.android.ui.normalizeHomeCatalogs
import com.vortx.android.ui.components.TraktHomeBadges
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.ArtworkOverFallback
import com.vortx.android.ui.components.FallbackArtwork
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.components.CollectionsBrowseScreen
import com.vortx.android.ui.components.CollectionsHub
import com.vortx.android.ui.components.LoadingRail
import com.vortx.android.ui.components.PosterRail
import com.vortx.android.ui.components.preferredArtworkCandidates
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.rememberReducedMotion
import com.vortx.android.ui.tv.ExpandPreview
import com.vortx.android.ui.tv.HeroTrailerChrome
import com.vortx.android.ui.tv.HeroTrailerLayer
import com.vortx.android.ui.tv.trailerOverlay
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

/// Home: a featured hero (the first Continue Watching / Popular item) over the add-on catalog rails,
/// the same composition the iOS and Apple TV apps lead with (DESIGN-SYSTEM.md §4 "Home"). Driven by
/// [HomeViewModel] so loading and error are first-class states, not an empty screen.
@Composable
fun HomeScreen(
    viewModel: HomeViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    onDirectResume: (MetaItem) -> Unit = onItem,
    onDiscover: (() -> Unit)? = null,
    onBrowseCatalog: ((Catalog) -> Unit)? = null,
    onCatalogItem: ((MetaItem) -> Unit)? = null,
    opensQuickView: Boolean = false,
    onQuickView: ((MetaItem) -> Unit)? = null,
    onImportedCollections: (() -> Unit)? = null,
    onAddons: (() -> Unit)? = null,
    liveRow: (@Composable () -> Unit)? = null,
    onCalendarStation: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    androidx.lifecycle.compose.LifecycleEventEffect(androidx.lifecycle.Lifecycle.Event.ON_RESUME) { viewModel.refreshContinueWatchingOnFocus() }
    val state by viewModel.state.collectAsStateWithLifecycle()
    val collections by viewModel.collections.collectAsStateWithLifecycle()
    val collectionBrowse by viewModel.collectionBrowse.collectAsStateWithLifecycle()
    val hubOrder by viewModel.collectionsHubOrder.collectAsStateWithLifecycle()
    val hubHidden by viewModel.collectionsHubHidden.collectAsStateWithLifecycle()

    if (collectionBrowse.target != null) {
        CollectionsBrowseScreen(
            state = collectionBrowse,
            onBack = viewModel::closeCollection,
            onItem = onItem,
            onCategory = viewModel::selectCollectionCategory,
            onRetry = viewModel::retryCollection,
            onLoadMore = viewModel::loadMoreCollection,
            modifier = modifier,
        )
        return
    }

    when (val s = state) {
        is UiState.Loading -> LoadingColumn(modifier)
        is UiState.Error -> Column(modifier.fillMaxSize()) {
            HomeLayoutButton(false, onAddons, onImportedCollections, Modifier.padding(VortXTheme.spacing.edge), onItem = onItem)
            liveRow?.invoke()
            ErrorState(s.message, onRetry = viewModel::load, modifier = Modifier.weight(1f))
        }
        is UiState.Success -> HomeGenreSurface(viewModel, s.data, HomeRailSurface.PHONE) { genres ->
            // Belt-and-braces: the ViewModel never publishes an empty Success today, but if that
            // contract ever regresses, render the composed empty state -- a bare black Home screen
            // (a symptom seen on device) must be unrepresentable here.
            if (genres.catalogs.isEmpty()) {
                Column(modifier.fillMaxSize()) {
                    HomeLayoutButton(false, onAddons, onImportedCollections, Modifier.padding(VortXTheme.spacing.edge), onItem = onItem)
                    com.vortx.android.ui.components.UpcomingEntry(viewModel, onItem, onCalendarStation)
                    if (liveRow != null) liveRow() else EmptyState("No Home rows are visible. Turn rows back on in Settings > Appearance > Customize Home.",
                        Modifier.weight(1f))
                }
            } else {
                TraktHomeBadges(viewModel, s.data) {
                    com.vortx.android.ui.components.MovieFocusHome(viewModel, s.data, modifier,
                        usesQuickView = opensQuickView) { homeModifier ->
                        HomeContent(
                            s.data,
                            genres,
                            collections,
                            hubOrder,
                            hubHidden,
                            onItem,
                            onDirectResume,
                            onDiscover,
                            onBrowseCatalog,
                            onCatalogItem,
                            onQuickView,
                            onImportedCollections,
                            onAddons,
                            viewModel,
                            homeModifier,
                            liveRow,
                            onCalendarStation,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun HomeContent(
    sourceRows: List<Catalog>,
    genres: HomeGenreBoard,
    collections: CollectionsHubSnapshot,
    hubOrder: List<HomeRail>,
    hubHidden: Boolean,
    onItem: (MetaItem) -> Unit,
    onDirectResume: (MetaItem) -> Unit,
    onDiscover: (() -> Unit)?,
    onBrowseCatalog: ((Catalog) -> Unit)?,
    onCatalogItem: ((MetaItem) -> Unit)?,
    onQuickView: ((MetaItem) -> Unit)?,
    onImportedCollections: (() -> Unit)?,
    onAddons: (() -> Unit)?,
    viewModel: HomeViewModel,
    modifier: Modifier,
    liveRow: (@Composable () -> Unit)?,
    onCalendarStation: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)?,
) {
    val shelf = LocalContinueShelf.current
    val catalogs = genres.catalogs
    val visibleCatalogs = remember(catalogs) { normalizeHomeCatalogs(catalogs) }
    // The hub is not a catalog, so the hero candidate pool is unaffected by it.
    val heroCatalogs = remember(visibleCatalogs) { com.vortx.android.home.continueWatchingHeroCatalogs(visibleCatalogs) }
    val heroCatalog = heroCatalogs.firstOrNull()
    val heroCandidates = remember(heroCatalogs) { PhoneHeroPolicy.candidates(heroCatalogs) }
    val initialHero = heroCandidates.firstOrNull()
    val downloadRecords by com.vortx.android.downloads.DownloadStore.records.collectAsStateWithLifecycle()
    val renderedHeroDownload = initialHero?.let { com.vortx.android.downloads.continueWatchingDownloadTarget(it) }
        ?.let { target -> downloadRecords.singleOrNull(target::matches)?.id }
    // The leading local card can resolve a fresh source even when progress came from another device.
    val heroCanDirectResume = heroCatalog != null && isHomeContinue(heroCatalog.id) && !heroCatalog.readOnly &&
        initialHero != null && heroCatalog.items.firstOrNull() === initialHero &&
        initialHero.continueWatchingUnavailableMessage == null &&
        (initialHero.resumeSeconds != null || initialHero.preferredEpisode?.upNext == true || renderedHeroDownload != null)
    val hubShown = collections.isVisible && !hubHidden
    val forYouUi by viewModel.forYouUi.collectAsStateWithLifecycle()
    val catalogLayoutNote by viewModel.catalogLayoutNote.collectAsStateWithLifecycle()
    // Capture the rendered load at opening; recomposition must not replace its authority.
    var interestsPicker by remember { mutableStateOf<Pair<com.vortx.android.foryou.ForYouEditSession, Boolean>?>(null) }
    fun openInterests(firstRun: Boolean) {
        val original = forYouUi.openingState ?: return
        interestsPicker?.first?.close()
        interestsPicker = com.vortx.android.foryou.ForYouEditSession(original) to firstRun
    }
    LaunchedEffect(forYouUi) { if (interestsPicker == null && viewModel.claimFirstRunOffer()) openInterests(true) }
    val forYouContext = androidx.compose.ui.platform.LocalContext.current
    val forYouText = remember(forYouContext) { com.vortx.android.foryou.ForYouText(forYouContext) }
    val access = rememberHomeLayout()
    val layout = access?.layout
    var expanded by androidx.compose.runtime.saveable.rememberSaveable(access?.owner?.key) { mutableStateOf<String?>(null) }
    var returning by remember(access?.owner) { mutableStateOf<String?>(null) }
    val baseRows = remember(visibleCatalogs, hubShown, hubOrder, forYouUi.showInvite) {
        com.vortx.android.ui.homeRowsWithForYou(
            homeRowsWithHub(visibleCatalogs, if (hubShown) collectionsHubSlot(visibleCatalogs, hubOrder) else null),
            hubOrder, forYouUi.showInvite,
        )
    }
    val rows = rememberPresentedHomeRows(baseRows, access, expanded, genres)
    var genreGrid by remember(access) { mutableStateOf<String?>(null) }
    genreGrid?.let { id ->
        val selected = rows.filterIsInstance<HomeRowItem.CatalogRow>().firstOrNull { it.key == id }
        if (selected != null && (genres.filtered(selected.catalog) || selected.style != null))
            HomeGenreGrid(genres, selected.catalog, { genreGrid = null }, rowLandscape = selected.style?.landscape,
                onPage = viewModel::loadNextPage, onItem = onCatalogItem ?: onItem)
        else LaunchedEffect(id) { genreGrid = null }
    }
    fun toggleFolder(id: String) {
        if (expanded == id) { returning = id; expanded = null } else expanded = id
    }
    androidx.activity.compose.BackHandler(enabled = expanded != null && interestsPicker == null) {
        expanded?.let(::toggleFolder)
    }
    interestsPicker?.let { open ->
        com.vortx.android.ui.foryou.ForYouPickerDialog(open.first, open.second, com.vortx.android.ui.foryou.phoneForYouChip,
            VortXTheme.spacing.edge) { open.first.close(); if (interestsPicker === open) interestsPicker = null }
    }
    val pagingIndex = remember(rows) { homePagingIndex(rows) }
    // The featured hero is the first item of the first rail (Continue Watching, else the leading add-on
    // catalog) -- the SAME data the rails below already render. It now loads that title's real
    // backdrop/poster art (see [HeroHeader]), so the earlier large-screen gate (which hid the hero on
    // tablets/foldables precisely BECAUSE it was an artwork-less flat gradient that stretched into a
    // "huge, mostly-empty black bar", the Tab S11 Ultra GROUP 3a finding) no longer applies: with real
    // art plus the height cap in [HeroHeader], the panel reads as intentional at any width. The blank
    // hero the device round hit was this billboard never binding any image at all.
    val homeListState = androidx.compose.foundation.lazy.rememberLazyListState()
    LaunchedEffect(returning, rows) {
        val id = returning ?: return@LaunchedEffect
        homeFolderReturnIndex(rows, id)?.let { index ->
            val before = 1 + listOf(catalogLayoutNote, onDiscover != null, initialHero != null, liveRow != null).count { it }
            homeListState.scrollToItem(before + index)
        }
        returning = null
    }
    LaunchedEffect(rows, expanded) {
        if (expanded != null && rows.none { it is HomeRowItem.FolderRow && it.folder.id == expanded }) expanded = null
    }
    LaunchedEffect(catalogLayoutNote) {
        if (!catalogLayoutNote) return@LaunchedEffect
        // The note usually turns up after Home is drawn, as more catalogs load. A keyed list keeps the row that
        // was on top in place, so wait one frame for the list to place the note, then bring it into view for a
        // viewer still at the top. Further down, it waits at the top of Home.
        androidx.compose.runtime.withFrameNanos { }
        if (com.vortx.android.ui.components.CatalogLayoutNoteTiming.revealOnPhone(homeListState.firstVisibleItemIndex)) {
            homeListState.animateScrollToItem(0)
        }
    }
    BrowseMotion(homeListState) {
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        state = homeListState,
        contentPadding = PaddingValues(bottom = VortXTheme.spacing.xl),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xl),
    ) {
        if (catalogLayoutNote) {
            item(key = "vortx.home.catalogLayoutNote") {
                com.vortx.android.ui.components.CatalogLayoutNote(
                    onDismiss = viewModel::dismissCatalogLayoutNote,
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                )
            }
        }
        // A single explicit doorway keeps Home and Discover connected without duplicating Discover's
        // filters or creating a second navigation owner. It is optional for callers such as previews.
        item(key = "vortx.home.surprise") {
            androidx.compose.foundation.layout.FlowRow(
                modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            ) {
                val recommendations = com.vortx.android.ui.components.LocalHomeRecommendations.current
                com.vortx.android.ui.randompick.HomeSurpriseControl(
                    onPick = { viewModel.pickHomeSurprise(recommendations?.snapshot)?.let { onItem(it); true } ?: false },
                )
                com.vortx.android.ui.components.HomePickTogether(
                    viewModel, sourceRows, rows, genres, onItem, tv = false,
                )
                com.vortx.android.ui.components.UpcomingEntry(viewModel, onItem, onCalendarStation)
                HomeLayoutButton(false, onAddons, onImportedCollections, onItem = onItem)
            }
        }
        onDiscover?.let { discover ->
            item {
                TextButton(
                    onClick = discover,
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                ) { Text("Browse Discover") }
            }
        }
        if (initialHero != null) {
            item(key = "vortx.home.hero") {
                val visible by remember(homeListState) {
                    derivedStateOf {
                        val layout = homeListState.layoutInfo
                        val hero = layout.visibleItemsInfo.firstOrNull { it.key == "vortx.home.hero" }
                        !homeListState.isScrollInProgress && hero != null && PhoneHeroPolicy.trailerVisible(
                            hero.offset, hero.size, layout.viewportStartOffset, layout.viewportEndOffset,
                        )
                    }
                }
                PhoneHeroHeader(
                    candidates = heroCandidates,
                    trailerVisible = visible && interestsPicker == null && genreGrid == null,
                    onItem = { item ->
                        if (item.continueWatchingPermit == null || viewModel.isContinueWatchingTapCurrent(item)) onItem(item)
                    },
                    // Direct resume remains an affordance only for the leading Continue Watching title.
                    onDirectResume = if (heroCanDirectResume) { item ->
                        viewModel.localContinueWatchingResume(item, renderedHeroDownload)?.let {
                            shelf.activate(it, false, onDirectResume, onItem)
                        }
                    } else null,
                    directResumeIdentity = initialHero.let(PhoneHeroPolicy::identity).takeIf { heroCanDirectResume },
                )
            }
        }
        if (liveRow != null) item(key = "vortx.home.live") { liveRow() }
        itemsIndexed(rows, key = { _, row -> homeRowKey(row) }) { index, row ->
            if (index == pagingIndex) LaunchedEffect(visibleCatalogs.size, homeRowKey(row)) { viewModel.loadMoreRows() }
            when (row) {
                HomeRowItem.HubRow ->
                    CollectionsHub(collections, viewModel::openCollection, viewModel::retryCollectionsHub,
                        onImportedCollections = onImportedCollections)
                HomeRowItem.ForYouHeader -> com.vortx.android.ui.foryou.ForYouHeaderPhone { openInterests(false) }
                HomeRowItem.ForYouInvite -> com.vortx.android.ui.foryou.ForYouInvitePhone { openInterests(false) }
                is HomeRowItem.FolderRow -> {
                    HomeFolderButton(row, false, expanded == row.folder.id, layout?.pinned?.contains(row.folder.id) == true,
                        Modifier.padding(horizontal = VortXTheme.spacing.edge)) { toggleFolder(row.folder.id) }
                }
                is HomeRowItem.CatalogRow -> {
                    val catalog = row.catalog
                    if (row.releases != null) {
                        CompositionLocalProvider(LocalHomeReleaseDay provides row.releases) {
                            PosterRail(catalog, onItem = onCatalogItem ?: onItem, onQuickView = onQuickView)
                        }
                        return@itemsIndexed
                    }
                    genres.Load(catalog)
                    // The leading Continue Watching rail carries the editorial kicker, like tvOS.
                    val eyebrow = if (isHomeContinue(catalog.id)) "Pick up where you left off" else when (catalog.id) {
                        TOP_PICKS_CATALOG_ID -> "Based on what you watch"
                        UPCOMING_EPISODES_CATALOG_ID, UPCOMING_MOVIES_CATALOG_ID -> "Coming soon"
                        TRAKT_WATCHLIST_CATALOG_ID -> "From Trakt"
                        SIMKL_WATCHLIST_CATALOG_ID -> "From SIMKL"
                        else -> com.vortx.android.foryou.forYouReason(catalog)?.let(forYouText::reason)
                    }
                    PosterRail(
                        catalog = catalog,
                        rowLandscape = row.style?.landscape,
                        // Only ordinary catalog taps are redirected to the optional Quick View. Continue
                        // Watching keeps its established direct-detail/resume behavior and long-press menu.
                        onItem = { item ->
                            when {
                                !genres.accepts(catalog, item) -> Unit
                                isHomeContinue(catalog.id) && !viewModel.isContinueWatchingTapCurrent(item) -> Unit
                                isHomeContinue(catalog.id) && catalog.readOnly -> onItem(item)
                                isHomeContinue(catalog.id) -> viewModel.localContinueWatchingResume(item)?.let {
                                    shelf.activate(it, false, onDirectResume, onItem)
                                }
                                catalog.id == HOME_RECENT_ID -> onItem(item)
                                onCatalogItem != null -> onCatalogItem(item)
                                else -> onItem(item)
                            }
                        },
                        onContinueDetails = { item -> if (viewModel.isContinueWatchingTapCurrent(item)) onItem(item) },
                        onRemoveFromContinueWatching = viewModel::removeFromContinueWatching,
                        eyebrow = eyebrow,
                        onEndReached = if (catalog.hasNextPage) {
                            { genres.page(catalog, viewModel::loadNextPage) }
                        } else {
                            null
                        },
                        // Engine/CW rows retain repository paging; client rails open their published Home
                        // projection. Every shelf therefore has a complete grid without a duplicate fetch.
                        onSeeAll = if (genres.filtered(catalog) || row.style != null) ({ genreGrid = row.key })
                            else onBrowseCatalog?.let { browse -> { browse(catalog) } },
                        onQuickView = onQuickView?.let { open -> { item -> if (genres.accepts(catalog, item)) open(item) } },
                    )
                }
            }
        }
    }
    }
}

@Composable
private fun LoadingColumn(modifier: Modifier) {
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(top = VortXTheme.spacing.xl, bottom = VortXTheme.spacing.xl),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xl),
    ) {
        items(List(3) { it }) { LoadingRail() }
    }
}

/// Phone-specific featured hero. The stable candidate pool is built from visible editorial rails; a manual
/// selection pauses the slideshow until the viewer explicitly resumes it. An opted-in trailer follows
/// the selected title only while the header is visible and stationary.
@Composable
private fun PhoneHeroHeader(
    candidates: List<MetaItem>,
    trailerVisible: Boolean,
    onItem: (MetaItem) -> Unit,
    onDirectResume: ((MetaItem) -> Unit)?,
    directResumeIdentity: String?,
) {
    val reducedMotion = rememberReducedMotion()
    val primary = LocalContinueShelf.current?.options?.touch
    val primaryLabel = if (primary == null || primary == com.vortx.android.home.ContinueAction.PLAY)
        stringResource(R.string.continue_watching_resume) else continueActionLabel(primary)
    val candidateIds = remember(candidates) { candidates.map(PhoneHeroPolicy::identity) }
    var selectedIdentity by remember { mutableStateOf(candidateIds.firstOrNull()) }
    var selectedIndex by remember { mutableLongStateOf(0L) }
    var interactionHeld by remember { mutableStateOf(false) }
    var generation by remember { mutableLongStateOf(0L) }

    // Preserve the currently visible identity across Home publication updates. A disappeared item returns
    // deterministically to the leading editorial candidate rather than jumping to a random list position.
    LaunchedEffect(candidateIds) {
        val index = PhoneHeroPolicy.initialIndex(candidates, selectedIdentity)
        selectedIndex = index.toLong()
        selectedIdentity = candidates[index].let(PhoneHeroPolicy::identity)
        generation += 1
    }
    val index = selectedIndex.toInt().coerceIn(0, candidates.lastIndex)
    val selected = candidates[index]
    val chrome = remember(selected.type, selected.id) { HeroTrailerChrome(fadesPage = true) }
    var trailerMenu by remember(selected) { mutableStateOf(false) }
    val covered = trailerMenu || !trailerVisible || !LocalWindowInfo.current.isWindowFocused
    val animate = com.vortx.android.ui.prefs.currentVisualEffects().ambientMotion
    LaunchedEffect(selectedIdentity, candidateIds, interactionHeld, reducedMotion, chrome.playing, chrome.preparing, covered, animate) {
        if (covered || !animate || chrome.playing || chrome.preparing || !PhoneHeroPolicy.shouldRotate(candidates.size, reducedMotion, interactionHeld)) return@LaunchedEffect
        delay(PhoneHeroPolicy.ROTATION_INTERVAL_MS)
        if (chrome.playing || chrome.preparing) return@LaunchedEffect
        val next = PhoneHeroPolicy.nextIndex(index, candidates.size, forward = true)
        selectedIndex = next.toLong()
        selectedIdentity = PhoneHeroPolicy.identity(candidates[next])
        generation += 1
    }
    val item = rememberPhoneEnrichedHeroItem(selected, generation)
    val canPlayTrailer = canOfferCardTrailer(selected)
    val resumeAction = onDirectResume?.takeIf { PhoneHeroPolicy.identity(item) == directResumeIdentity }
    val logoUrl = item.logo?.takeUnless { it.isBlank() }
    // A nonblank URL is not proof the logo rendered. Persist failure only for this URL: composition drops
    // the broken AsyncImage, showing the accessible type/title fallback without retrying it each frame.
    var failedLogoUrl by remember(logoUrl) { mutableStateOf<String?>(null) }
    val show: (Int) -> Unit = { target ->
        interactionHeld = true
        selectedIndex = target.toLong()
        selectedIdentity = PhoneHeroPolicy.identity(candidates[target])
        generation += 1
    }
    val choose: (Boolean) -> Unit = { forward -> show(PhoneHeroPolicy.nextIndex(index, candidates.size, forward)) }
    val currentChoose by rememberUpdatedState(choose)
    val swipeThresholdPx = with(LocalDensity.current) { PhoneHeroPolicy.SWIPE_DISTANCE_DP.dp.toPx() }
    val colors = VortXTheme.colors
    val backdrops = preferredArtworkCandidates(listOf(item.background), item.poster)
    Box(
        modifier = Modifier
            .fillMaxWidth()
            // Cap the hero's height BEFORE applying the aspect ratio: on a large-screen portrait
            // window (tablet / unfolded foldable, width 800-1000dp) an unclamped 16:10 of full width
            // is a 500-640dp block that swallows the viewport (seen on device on the Tab S11
            // Ultra). Phones stay under the cap, so their ratio is untouched; when the cap binds, the
            // box goes full-width at 420dp tall instead.
            .heightIn(max = 420.dp)
            .aspectRatio(16f / 10f)
            // GROUP 3a: a Box does not clip its children by default, so a title tall enough to exceed
            // this box's bounds (a long name at the large `type.hero` style, most likely on a wide
            // window where the box's aspect-ratio math yields a shorter box for the same font size)
            // drew past the bottom edge and, because the next LazyColumn item (the first rail) paints
            // AFTER this one, appeared to render "behind" it -- the device-round "Obsession" overlap
            // finding. Clipping plus the title's own line/overflow limit below are the two guards.
            .clipToBounds()
            // Swipe the billboard to page it, as on Apple. A horizontal detector only engages once the
            // drag is clearly sideways, so a vertical scroll that starts on the hero still scrolls Home.
            .then(
                if (candidates.size > 1) {
                    Modifier.pointerInput(swipeThresholdPx) {
                        var travel = 0f
                        detectHorizontalDragGestures(
                            onDragStart = { travel = 0f },
                            onDragEnd = {
                                when (PhoneHeroPolicy.swipeStep(travel, swipeThresholdPx)) {
                                    1 -> currentChoose(true)
                                    -1 -> currentChoose(false)
                                }
                            },
                        ) { change, dragAmount ->
                            change.consume()
                            travel += dragAmount
                        }
                    }
                } else {
                    Modifier
                },
            )
            .combinedClickable(
                onClick = { (resumeAction ?: onItem)(item) },
                onClickLabel = if (resumeAction != null) primaryLabel else null,
                onLongClickLabel = when {
                    resumeAction != null && !canPlayTrailer -> stringResource(R.string.continue_watching_details)
                    canPlayTrailer && resumeAction == null -> stringResource(R.string.card_play_trailer)
                    else -> null
                },
                onLongClick = when {
                    canPlayTrailer -> ({ trailerMenu = true })
                    resumeAction != null -> ({ onItem(item) })
                    else -> null
                },
            )
            // Placeholder fill for when there is no artwork yet; hidden behind the image when there is.
            .background(Brush.verticalGradient(listOf(colors.surface2, colors.canvas))),
    ) {
        if (canPlayTrailer) {
            CardTrailerMenu(selected, trailerMenu, onDismiss = { trailerMenu = false }, onlyTrailer = resumeAction == null) {
                if (resumeAction != null) DropdownMenuItem(
                    text = { Text(stringResource(R.string.continue_watching_details)) },
                    onClick = { trailerMenu = false; onItem(item) },
                )
            }
        }
        if (backdrops.isNotEmpty() || !item.poster.isNullOrBlank()) {
            ArtworkOverFallback(
                preferred = backdrops,
                contentDescription = item.name.displayLabel(),
                fallback = {
                    FallbackArtwork(
                        urls = listOf(item.poster),
                        contentDescription = item.name.displayLabel(),
                        modifier = Modifier.fillMaxSize(),
                    )
                },
            )
            // Bottom-anchored scrim so the eyebrow/title/meta stay legible over any artwork: the
            // DESIGN-SYSTEM hero's fade to canvas, without dimming the top of the image.
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        Brush.verticalGradient(
                            0.35f to Color.Transparent,
                            1f to colors.canvas,
                        ),
                    ),
            )
        }
        if (trailerVisible && !covered) {
            HeroTrailerLayer(item, reducedMotion, chrome, phone = true, modifier = Modifier.fillMaxSize())
        }
        Column(modifier = Modifier.align(Alignment.BottomStart).padding(VortXTheme.spacing.edge)) {
            Column(Modifier.trailerOverlay(chrome)) {
                if (PhoneHeroPolicy.shouldShowLogo(logoUrl, failedLogoUrl)) {
                    AsyncImage(
                        model = logoUrl,
                        contentDescription = item.name.displayLabel(),
                        contentScale = ContentScale.Fit,
                        alignment = Alignment.BottomStart,
                        modifier = Modifier.heightIn(max = 96.dp).fillMaxWidth(0.64f),
                        onError = { failedLogoUrl = logoUrl },
                    )
                } else {
                    Text(text = item.type.label.uppercase(), style = VortXTheme.type.eyebrow)
                    Text(
                        text = item.name.displayLabel(),
                        style = VortXTheme.type.hero,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(top = VortXTheme.spacing.xs),
                    )
                }
                val meta = listOfNotNull(
                    item.year,
                    item.imdbRating?.let { "★ $it" },
                    item.genres.firstOrNull(),
                ).joinToString("   ·   ")
                if (meta.isNotBlank()) {
                    Text(
                        text = meta.displayLabel(),
                        style = VortXTheme.type.label.copy(color = colors.textSecondary),
                        modifier = Modifier.padding(top = 4.dp),
                    )
                }
                item.description?.takeIf { it.isNotBlank() }?.let { synopsis ->
                    Text(
                        text = synopsis.displayLabel(multiline = true),
                        style = VortXTheme.type.body.copy(color = colors.textSecondary),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                    )
                }
            }
            resumeAction?.let { resume ->
                GlassButton(
                    onClick = { resume(item) },
                    modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                ) {
                    Text(primaryLabel)
                }
            }
            if (candidates.size > 1) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                ) {
                    // Pager dots: the current title is the accent capsule, and each dot jumps to its title.
                    // The vertical padding gives the 6dp dot a usable touch target without changing its look.
                    candidates.indices.forEach { i ->
                        val active = i == index
                        Box(
                            modifier = Modifier
                                .clickable(role = Role.Button) { if (!active) show(i) }
                                .semantics {
                                    contentDescription = "Featured title ${i + 1} of ${candidates.size}"
                                    this.selected = active
                                }
                                .padding(horizontal = 3.dp, vertical = 10.dp)
                                .size(width = if (active) 18.dp else 6.dp, height = 6.dp)
                                .background(if (active) colors.accent else colors.textPrimary.copy(alpha = 0.28f), CircleShape),
                        )
                    }
                    if (interactionHeld && animate && !reducedMotion) {
                        TextButton(onClick = { interactionHeld = false }) { Text("Resume") }
                    }
                }
            }
        }
        ExpandPreview(chrome, modifier = Modifier.align(Alignment.TopEnd).padding(VortXTheme.spacing.sm))
    }
}

/**
 * Phone equivalent of TV's focus enrichment. It reads the established resident-meta seam only, so it is
 * best-effort rather than a new network fetch. The dwell avoids needless reads during catalog churn, while
 * typed identity and generation fencing keep a late result from replacing a newer hero. Compose cancels
 * the effect when Home leaves composition or the selected title changes.
 */
@Composable
private fun rememberPhoneEnrichedHeroItem(item: MetaItem, generation: Long): MetaItem {
    if (item.serverTitleOnly) return item
    if (!com.vortx.android.home.continueWatchingMayUseGenericEnrichment(item)) return seedPhoneHeroBackdrop(item)
    val context = LocalContext.current.applicationContext
    val itemIdentity = PhoneHeroPolicy.identity(item)
    val request = PhoneHeroRequest(itemIdentity, generation)
    val visibleRequest by rememberUpdatedState(request)
    var enriched by remember(item, generation) { mutableStateOf(seedPhoneHeroBackdrop(item)) }
    LaunchedEffect(request, item) {
        val seeded = seedPhoneHeroBackdrop(item)
        enriched = seeded
        if (!seeded.description.isNullOrBlank() && !seeded.background.isNullOrBlank()) return@LaunchedEffect
        delay(150L)
        val repository = (context as? VortXApplication)?.catalogRepository
            ?: return@LaunchedEffect
        val detail = try {
            repository.peekMeta(seeded.type, seeded.id)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } ?: return@LaunchedEffect
        // A repository implementation may complete after cancellation. The visible request is read at
        // publication time, so that late result cannot overwrite a newer title's header.
        if (detail.id == seeded.id && detail.type == seeded.type && PhoneHeroPolicy.acceptsEnrichment(
                request.identity,
                visibleRequest.identity,
                request.generation,
                visibleRequest.generation,
            )
        ) {
            enriched = seeded.copy(
                background = detail.background ?: seeded.background,
                logo = detail.logo ?: seeded.logo,
                description = detail.description ?: seeded.description,
                imdbRating = detail.imdbRating ?: seeded.imdbRating,
                genres = detail.genres.ifEmpty { seeded.genres },
                year = detail.releaseInfo ?: seeded.year,
                trailerYouTubeId = detail.trailerYouTubeId ?: seeded.trailerYouTubeId,
            )
        }
    }
    return enriched
}

private fun seedPhoneHeroBackdrop(item: MetaItem): MetaItem = when {
    !item.background.isNullOrBlank() || !item.id.startsWith("tt") -> item
    else -> item.copy(background = "https://images.metahub.space/background/big/${item.id}/img")
}
