package com.vortx.android.ui.tv

import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed as gridItemsIndexed
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.ui.semantics.heading
import com.vortx.android.ui.components.BrowseMotion
import com.vortx.android.ui.components.TraktHomeBadges
import com.vortx.android.ui.components.showEmptyCatalogContinuation
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.LocalContinueShelf
import com.vortx.android.ui.components.ContinueShelfHeader
import com.vortx.android.ui.components.activate
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.home.HomeCatalogLayout
import com.vortx.android.home.HomeCatalogLayoutPolicy
import com.vortx.android.home.HomeCatalogPresentation
import com.vortx.android.home.HomeRail
import com.vortx.android.home.isHomeContinue
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.home.CollectionsHubSnapshot
import com.vortx.android.home.CollectionsHubTarget
import com.vortx.android.home.TOP_PICKS_CATALOG_ID
import com.vortx.android.home.SIMKL_WATCHLIST_CATALOG_ID
import com.vortx.android.home.TRAKT_WATCHLIST_CATALOG_ID
import com.vortx.android.home.UPCOMING_EPISODES_CATALOG_ID
import com.vortx.android.home.UPCOMING_MOVIES_CATALOG_ID
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.components.rememberPresentedHomeRows
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.homeFolderReturnIndex
import com.vortx.android.ui.components.HomeFolderButton
import com.vortx.android.ui.components.HomeLayoutButton
import com.vortx.android.ui.components.HomeGenreBoard
import com.vortx.android.ui.components.HomeGenreSurface
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.ui.components.rememberHomeLayout
import com.vortx.android.ui.components.LocalHomeReleaseDay
import com.vortx.android.ui.UiState
import com.vortx.android.ui.collectionsHubSlot
import com.vortx.android.ui.homeCatalogItemKey
import com.vortx.android.ui.homeRowKey
import com.vortx.android.ui.homePagingIndex
import com.vortx.android.ui.homeRowsWithHub
import com.vortx.android.ui.normalizeHomeCatalogs
import com.vortx.android.ui.normalizeHomeItems
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.VortXApplication
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.posterMenuFor
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.viewerCanvas
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first

/// The TV Home browse wall: a cinematic hero band that follows the focused tile, over D-pad-focus poster
/// rows. Driven by the SAME [HomeViewModel] the phone Home uses (it collects the engine's continuous
/// `homeUpdates` stream), so Continue Watching + every add-on catalog rail arrive from one data path -- this
/// screen only changes the presentation to a 10-foot, focus-first layout. Loading/error are first-class
/// states, never a bare black screen.
@Composable
fun TvHomeScreen(
    viewModel: HomeViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    // Bumped by the shell when the Home tab is re-selected on the rail, so the rail list scrolls back to the
    // top -- the 10-foot analogue of Apple's `scrollToTopOnBump`.
    reselectSignal: Int = 0,
    onImportedCollections: (() -> Unit)? = null,
    importedReturnSignal: Int = 0,
    onLocalResume: (MetaItem) -> Unit = onItem,
    partyRoom: WatchPartyRoom? = null,
    onAddons: (() -> Unit)? = null,
    liveRow: (@Composable () -> Unit)? = null,
) {
    androidx.lifecycle.compose.LifecycleEventEffect(androidx.lifecycle.Lifecycle.Event.ON_RESUME) { viewModel.refreshContinueWatchingOnFocus() }
    val state by viewModel.state.collectAsStateWithLifecycle()
    val contentOwnerGeneration by viewModel.contentOwnerGeneration.collectAsStateWithLifecycle()
    val catalogLayout by viewModel.homeCatalogLayout.collectAsStateWithLifecycle()
    val collections by viewModel.collections.collectAsStateWithLifecycle()
    val collectionBrowse by viewModel.collectionBrowse.collectAsStateWithLifecycle()
    val hubOrder by viewModel.collectionsHubOrder.collectAsStateWithLifecycle()
    val hubHidden by viewModel.collectionsHubHidden.collectAsStateWithLifecycle()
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
    interestsPicker?.let { open ->
        com.vortx.android.ui.foryou.ForYouPickerDialog(open.first, open.second, tvForYouChip, TvDimens.edge) { open.first.close(); if (interestsPicker === open) interestsPicker = null }
    }
    // The note's dialog takes focus, so it opens only as Home first shows rows on this visit. A layout that hides
    // rows while the viewer is already moving through Home waits for the next visit instead of interrupting.
    var noteOnArrival by remember { mutableStateOf<Boolean?>(null) }
    val homeShown = state is UiState.Success
    LaunchedEffect(homeShown, catalogLayoutNote) {
        noteOnArrival = com.vortx.android.ui.components.CatalogLayoutNoteTiming.tvArrival(noteOnArrival, homeShown, catalogLayoutNote)
    }
    if (noteOnArrival == true && catalogLayoutNote && interestsPicker == null) TvCatalogLayoutNote(onDismiss = viewModel::dismissCatalogLayoutNote)
    if (collectionBrowse.target != null) {
        TvCollectionsBrowseScreen(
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
        is UiState.Loading -> TvLoading(modifier)
        is UiState.Error -> Column(modifier.fillMaxSize()) {
            HomeLayoutButton(true, onAddons, onImportedCollections, Modifier.padding(TvDimens.edge), onItem = onItem)
            liveRow?.invoke()
            TvError(s.message, onRetry = viewModel::load, modifier = Modifier.weight(1f))
        }
        is UiState.Success -> HomeGenreSurface(viewModel, s.data, HomeRailSurface.TV) { genres ->
            if (genres.catalogs.isEmpty()) {
                Column(modifier.fillMaxSize()) {
                    HomeLayoutButton(true, onAddons, onImportedCollections, Modifier.padding(TvDimens.edge), onItem = onItem)
                    if (liveRow != null) liveRow() else TvError("No Home rows are visible. Turn rows back on in Settings > Appearance > Customize Home.",
                        onRetry = viewModel::load, modifier = Modifier.weight(1f))
                }
            } else {
                TraktHomeBadges(viewModel, s.data) {
                    com.vortx.android.ui.components.MovieFocusHome(viewModel, s.data, modifier) { homeModifier ->
                        val recommendations = com.vortx.android.ui.components.LocalHomeRecommendations.current
                        val shelf = LocalContinueShelf.current
                        TvHomeContent(
                            liveRow = liveRow,
                            genres = genres,
                            contentOwnerGeneration = contentOwnerGeneration,
                            catalogLayout = catalogLayout,
                            collections = collections,
                            collectionsHubOrder = hubOrder,
                            collectionsHubHidden = hubHidden,
                            onCollection = viewModel::openCollection,
                            onRetryCollections = viewModel::retryCollectionsHub,
                            onImportedCollections = onImportedCollections,
                            onAddons = onAddons,
                            importedReturnSignal = importedReturnSignal,
                            onItem = { item ->
                                if (item.continueWatchingPermit == null || viewModel.isContinueWatchingTapCurrent(item)) onItem(item)
                            },
                            onLocalResume = { item ->
                                viewModel.localContinueWatchingResume(item)?.let { shelf.activate(it, true, onLocalResume, onItem) }
                            },
                            onRemoveFromContinueWatching = viewModel::removeFromContinueWatching,
                            captureContinueWatchingAdmission = viewModel::captureContinueWatchingAdmission,
                            onLoadRowPage = { genres.page(it, viewModel::loadNextPage) },
                            onLoadMoreRows = viewModel::loadMoreRows,
                            reselectSignal = reselectSignal,
                            modifier = homeModifier,
                            forYouShowInvite = forYouUi.showInvite,
                            onTuneForYou = { openInterests(false) },
                            groupAction = { rows ->
                                com.vortx.android.ui.components.HomePickTogether(
                                    viewModel, s.data, rows, genres, onItem, tv = true,
                                )
                            },
                            onSurprise = { viewModel.pickHomeSurprise(recommendations?.snapshot)?.let { onItem(it); true } ?: false },
                            partyRoom = partyRoom,
                        )
                    }
                }
            }
        }
    }
}

@Composable
internal fun TvHomeQuickActions(
    partyRoom: WatchPartyRoom?,
    onAddons: (() -> Unit)? = null,
    onImportedCollections: (() -> Unit)? = null,
    onItem: ((MetaItem) -> Unit)? = null,
    onLayoutFocused: () -> Unit = {},
    groupAction: (@Composable () -> Unit)? = null,
    onSurprise: () -> Boolean,
) {
    com.vortx.android.ui.randompick.HomeSurpriseControl(
        onPick = onSurprise,
        tv = true,
        modifier = Modifier.padding(horizontal = TvDimens.edge),
        tvAction = {
            groupAction?.invoke()
            if (partyRoom != null) TvWatchPartyAction(partyRoom)
            HomeLayoutButton(true, onAddons, onImportedCollections,
                Modifier.onFocusChanged { if (it.isFocused) onLayoutFocused() }, onItem = onItem)
        },
    )
}

@Composable
private fun TvHomeContent(
    liveRow: (@Composable () -> Unit)?,
    genres: HomeGenreBoard,
    contentOwnerGeneration: Long,
    catalogLayout: HomeCatalogLayout,
    collections: CollectionsHubSnapshot,
    collectionsHubOrder: List<HomeRail>,
    collectionsHubHidden: Boolean,
    onCollection: (CollectionsHubTarget) -> Unit,
    onRetryCollections: () -> Unit,
    onImportedCollections: (() -> Unit)?,
    onAddons: (() -> Unit)?,
    importedReturnSignal: Int,
    onItem: (MetaItem) -> Unit,
    onLocalResume: (MetaItem) -> Unit,
    onRemoveFromContinueWatching: (MetaItem) -> Unit,
    captureContinueWatchingAdmission: (MetaItem) -> com.vortx.android.home.ContinueWatchingAdmission?,
    onLoadRowPage: (Catalog) -> Unit,
    onLoadMoreRows: () -> Unit,
    reselectSignal: Int = 0,
    modifier: Modifier,
    forYouShowInvite: Boolean = false,
    onTuneForYou: () -> Unit = {},
    groupAction: @Composable (List<HomeRowItem>) -> Unit,
    onSurprise: () -> Boolean = { false },
    partyRoom: WatchPartyRoom?,
) {
    val catalogs = genres.catalogs
    val allCatalogs = remember(catalogs) { tvHomeCatalogs(catalogs) }
    val access = rememberHomeLayout()
    val layout = access?.layout
    var expanded by remember(access?.owner, catalogLayout) { mutableStateOf<String?>(null) }
    var returning by remember(access?.owner, catalogLayout) { mutableStateOf<String?>(null) }
    val folderFocus = remember(access?.owner, catalogLayout) { FocusRequester() }
    val wallState = androidx.compose.foundation.lazy.grid.rememberLazyGridState()
    val hubShown = collections.isVisible && !collectionsHubHidden
    val baseRows = remember(allCatalogs, hubShown, collectionsHubOrder, forYouShowInvite, catalogLayout) {
        if (catalogLayout == HomeCatalogLayout.WALL) homeRowsWithHub(allCatalogs, null)
        else com.vortx.android.ui.homeRowsWithForYou(
            homeRowsWithHub(allCatalogs, if (hubShown) collectionsHubSlot(allCatalogs, collectionsHubOrder) else null),
            collectionsHubOrder, forYouShowInvite,
        )
    }
    val rows = rememberPresentedHomeRows(baseRows, access, expanded, genres)
    // Only composed tiles are legal targets for focus recovery.
    val visibleCatalogs = remember(rows) { rows.filterIsInstance<HomeRowItem.CatalogRow>().map { it.catalog } }
    var browseCatalogId by remember(contentOwnerGeneration) { mutableStateOf<String?>(null) }
    var browseReturnFocus by remember(contentOwnerGeneration) { mutableStateOf<FocusRequester?>(null) }
    var restoreBrowseFocus by remember(contentOwnerGeneration) { mutableStateOf(false) }
    fun openCatalog(catalog: Catalog, returnFocus: FocusRequester) {
        browseReturnFocus = returnFocus
        browseCatalogId = catalog.id
    }
    fun closeCatalog() {
        browseCatalogId = null
        restoreBrowseFocus = true
    }
    LaunchedEffect(browseCatalogId, restoreBrowseFocus) {
        if (browseCatalogId == null && restoreBrowseFocus) {
            withFrameNanos { }
            runCatching { browseReturnFocus?.requestFocus() }
            restoreBrowseFocus = false
        }
    }
    // The coordinator tracks the actual composed node, including its row. A title duplicated in another
    // rail therefore cannot masquerade as the tile whose focus node was removed. Owner generation and
    // layout are state keys, so neither an old owner's focused hero nor a rail-only recovery lease can
    // cross into the replacement owner's poster wall.
    var focusState by remember(contentOwnerGeneration, catalogLayout) {
        mutableStateOf(initialTvHomeFocusState(visibleCatalogs))
    }
    val previewFocus = remember(contentOwnerGeneration, catalogLayout) { TvPreviewFocus() }
    var focusGeneration by remember(contentOwnerGeneration, catalogLayout) { mutableStateOf(0L) }
    var focusRecovery by remember(contentOwnerGeneration, catalogLayout) {
        mutableStateOf<TvHomeFocusRecoveryLease?>(null)
    }
    var hasReceivedFocus by remember(contentOwnerGeneration, catalogLayout) { mutableStateOf(false) }
    var choosingShelf by remember(contentOwnerGeneration, catalogLayout) { mutableStateOf(false) }
    fun acceptShelfFocus() {
        hasReceivedFocus = true
        choosingShelf = true
        focusRecovery = null
        focusGeneration++
    }
    // Remote CW is already privately enriched behind its immutable source receipt; never send it into
    // the generic identity-only hero cache (including same-title source/account replacements).
    val heroRows = remember(allCatalogs) {
        com.vortx.android.home.continueWatchingHeroCatalogs(allCatalogs)
    }
    // Hold the row key during a swipe. Always read its current card, including its lookup permission.
    val heroFocus = rememberSettledHeroFocus(focusState.focused, contentOwnerGeneration, catalogLayout)
    val releaseHero = heroFocus?.rowId?.let { com.vortx.android.home.isHomeProjectedShelf(it) } == true
    val heroItem = if (releaseHero) TvHomeFocusState(visibleCatalogs, heroFocus).focusedItem()
        else tvHomeFocusedHero(heroRows, heroFocus)

    // Seed D-pad focus on the first tile of the first row so a fresh TV entry lands somewhere actionable
    // instead of nowhere (a TV has no touch to bootstrap focus). Guarded: requestFocus throws if the node
    // is not attached yet, so it runs after a frame and swallows the race.
    val firstCardFocus = remember(contentOwnerGeneration, catalogLayout) { FocusRequester() }
    val recoveryFocus = remember(contentOwnerGeneration, catalogLayout) { FocusRequester() }
    val columnState = rememberLazyListState()
    val rowStates = remember(contentOwnerGeneration, catalogLayout) {
        mutableStateMapOf<String, LazyListState>()
    }

    fun toggleFolder(id: String) {
        focusGeneration++
        focusRecovery = null
        hasReceivedFocus = true
        if (expanded == id) { returning = id; expanded = null } else expanded = id
    }
    androidx.activity.compose.BackHandler(enabled = expanded != null && browseCatalogId == null) {
        expanded?.let(::toggleFolder)
    }
    LaunchedEffect(rows, expanded) {
        if (expanded != null && rows.none { it is HomeRowItem.FolderRow && it.folder.id == expanded }) expanded = null
    }
    val liveOffset = if (liveRow == null) 0 else 1
    LaunchedEffect(returning, rows, liveOffset) {
        val id = returning ?: return@LaunchedEffect
        homeFolderReturnIndex(rows, id)?.let { index ->
            if (catalogLayout == HomeCatalogLayout.WALL) wallState.scrollToItem(liveOffset + tvFolderWallIndex(rows, index))
            else columnState.scrollToItem(liveOffset + index)
            withFrameNanos { }
            if (returning == id) runCatching { folderFocus.requestFocus() }
        }
        returning = null
    }
    val pagingIndex = remember(rows) { homePagingIndex(rows) }
    val folderCard: @Composable (HomeRowItem.FolderRow, Int) -> Unit = { row, index ->
        if (index == pagingIndex) LaunchedEffect(allCatalogs.size, row.folder.id) { onLoadMoreRows() }
        val request = when {
            row.folder.id == returning -> folderFocus
            index == 0 -> firstCardFocus
            else -> null
        }
        val edge = if (catalogLayout == HomeCatalogLayout.RAILS) TvDimens.edge else 0.dp
        HomeFolderButton(row, true, row.folder.id == expanded, layout?.pinned?.contains(row.folder.id) == true,
            Modifier.padding(horizontal = edge).then(if (request == null) Modifier else Modifier.focusRequester(request))) {
            toggleFolder(row.folder.id)
        }
    }

    // Re-selecting the active Home tab scrolls the rail list back to the top (Apple `scrollToTopOnBump`).
    // Baseline-captured on first composition so a plain tab switch (which restores the saved scroll position)
    // never force-scrolls; only a bump that happens WHILE this screen is composed scrolls. Fail-soft if the
    // list is not attached (e.g. the poster-wall layout owns its own scroller).
    val initialReselect = remember { reselectSignal }
    LaunchedEffect(reselectSignal) {
        if (reselectSignal != initialReselect) {
            browseCatalogId = null
            expanded = null
            if (catalogLayout == HomeCatalogLayout.WALL) wallState.animateScrollToItem(0)
            else runCatching { columnState.animateScrollToItem(0) }
        }
    }

    val preferredHeroHeight = (LocalConfiguration.current.screenHeightDp * 0.5f).dp.coerceIn(280.dp, 460.dp)
    fun acceptFocus(rowId: String, item: MetaItem) {
        choosingShelf = false
        hasReceivedFocus = true
        focusGeneration += 1L
        focusRecovery = null
        focusState = focusState.withFocused(rowId, item)
    }

    // Enrich the focused item post-focus (backdrop + clearlogo + synopsis/rating/genres + the trailer id
    // that lights the ambient trailer) through the existing engine meta route -- see TvHeroEnrichment.kt.
    val enrichedHeroItem = if (releaseHero || heroItem != null && (heroItem.serverTitleOnly ||
        !com.vortx.android.home.continueWatchingMayUseGenericEnrichment(heroItem)))
        heroItem else rememberEnrichedHeroItem(heroItem)
    BoxWithConstraints(modifier = modifier.fillMaxSize().viewerCanvas()) {
    // The top bar and any extra overscan margin leave less room for the first focusable row.
    val heroHeight = minOf(preferredHeroHeight, maxHeight * 0.5f)
    Column(modifier = Modifier.fillMaxSize().focusProperties { canFocus = browseCatalogId == null }) {
        // Hook site: the living-backdrop cinematic hero (backdrop crossfade + Ken Burns + ambient trailer +
        // metadata overlay) lives in TvAmbientHero.kt. It follows the enriched focus-driven hero item.
        TvAmbientHero(enrichedHeroItem, modifier = Modifier.fillMaxWidth().height(heroHeight),
            previewFocus = previewFocus, fadesPage = true,
            trailerVisible = !releaseHero && browseCatalogId == null && heroFocus == focusState.focused &&
                !columnState.isScrollInProgress && !wallState.isScrollInProgress &&
                rowStates[heroFocus?.rowId]?.isScrollInProgress != true)
        // Outside the lazy rail list: existing row indices and D-pad focus recovery stay unchanged.
        TvHomeQuickActions(partyRoom, onAddons, onImportedCollections, onItem,
            onLayoutFocused = { hasReceivedFocus = true }, groupAction = { groupAction(rows) }, onSurprise = onSurprise)
        BrowseMotion(if (catalogLayout == HomeCatalogLayout.WALL) wallState else columnState) {
        if (catalogLayout == HomeCatalogLayout.WALL) {
            TvCatalogWall(
                liveRow = liveRow,
                previewFocus = previewFocus,
                rows = rows,
                genres = genres,
                state = wallState,
                folderCard = folderCard,
                onItem = onItem,
                onLocalResume = onLocalResume,
                onFocused = ::acceptFocus,
                onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                captureContinueWatchingAdmission = captureContinueWatchingAdmission,
                onLoadRowPage = onLoadRowPage,
                onLoadMoreRows = onLoadMoreRows,
                onBrowseCatalog = ::openCatalog,
                firstCardFocus = firstCardFocus,
                modifier = Modifier.fillMaxWidth().weight(1f),
            )
        } else {
            LazyColumn(
                modifier = Modifier.fillMaxWidth().weight(1f),
                state = columnState,
                contentPadding = PaddingValues(top = TvDimens.rowGap, bottom = TvDimens.edge),
                verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
            ) {
                if (liveRow != null) item(key = "vortx.home.live") { liveRow() }
                itemsIndexed(rows, key = { _, row -> homeRowKey(row) }) { index, row ->
                    when (row) {
                        HomeRowItem.HubRow -> TvCollectionsHub(
                            collections,
                            onCollection,
                            onRetryCollections,
                            if (index == 0) firstCardFocus else null,
                            onImportedCollections,
                            importedReturnSignal,
                        )
                        HomeRowItem.ForYouHeader -> TvForYouHeader(onTuneForYou, if (index == 0) firstCardFocus else null)
                        HomeRowItem.ForYouInvite -> TvForYouInvite(onTuneForYou, if (index == 0) firstCardFocus else null)
                        is HomeRowItem.FolderRow -> folderCard(row, index)
                        is HomeRowItem.CatalogRow -> {
                            val catalog = row.catalog
                            if (row.releases == null) genres.Load(catalog)
                            if (index == pagingIndex) LaunchedEffect(allCatalogs.size, row.key) { onLoadMoreRows() }
                            TvCatalogRow(
                                previewFocus = previewFocus,
                                row = row,
                                onItem = onItem,
                                onClickItem = if (tvUsesLocalContinueWatchingResume(catalog)) onLocalResume
                                    else { item -> if (genres.accepts(catalog, item)) onItem(item) },
                                onFocused = { acceptFocus(catalog.id, it) },
                                onShelfFocus = ::acceptShelfFocus,
                                onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                                captureContinueWatchingAdmission = captureContinueWatchingAdmission,
                                onEndReached = if (catalog.hasNextPage) {
                                    { onLoadRowPage(catalog) }
                                } else {
                                    null
                                },
                                firstCardFocus = if (index == 0) firstCardFocus else null,
                                recovery = focusRecovery?.recovery,
                                recoveryFocus = recoveryFocus,
                                onRowState = { rowId, state -> rowStates[rowId] = state },
                                onRowDisposed = { rowId, state ->
                                    if (rowStates[rowId] === state) rowStates.remove(rowId)
                                },
                                onBrowseCatalog = ::openCatalog,
                            )
                        }
                    }
                }
            }
        }
        }
    }
    browseCatalogId?.let { id ->
        val shown = rows.filterIsInstance<HomeRowItem.CatalogRow>().firstOrNull { it.catalog.id == id }
        val catalog = shown?.catalog
        TvHomeCatalogBrowse(
            catalog = catalog,
            rowLandscape = shown?.style?.landscape,
            onBack = ::closeCatalog,
            onDetails = onItem,
            onItem = if (catalog != null && tvUsesLocalContinueWatchingResume(catalog)) onLocalResume
                else { item -> if (catalog != null && genres.accepts(catalog, item)) onItem(item) },
            onLoadNextPage = onLoadRowPage,
            onRemoveFromContinueWatching = onRemoveFromContinueWatching,
        )
    }
    }

    LaunchedEffect(contentOwnerGeneration, catalogLayout) {
        delay(120)
        if (!hasReceivedFocus && browseCatalogId == null) runCatching { firstCardFocus.requestFocus() }
    }

    LaunchedEffect(visibleCatalogs, contentOwnerGeneration, catalogLayout) {
        val reconciled = reconcileTvHomeFocus(focusState, visibleCatalogs)
        focusState = reconciled.state
        focusGeneration += 1L
        val generation = focusGeneration
        focusRecovery = if (!choosingShelf && catalogLayout == HomeCatalogLayout.RAILS && returning == null) {
            reconciled.recovery?.let { TvHomeFocusRecoveryLease(it, generation) }
        } else {
            null
        }
    }

    LaunchedEffect(focusRecovery, focusGeneration, browseCatalogId, rows) {
        if (browseCatalogId != null) return@LaunchedEffect
        val lease = focusRecovery ?: return@LaunchedEffect
        val target = lease.recovery
        // The focused row/item may be far outside both lazy viewports. Compose the row first, then the
        // horizontal item, wait one frame for its modifier node, and only then request focus.
        val slot = rows.indexOfFirst { it is HomeRowItem.CatalogRow && it.catalog.id == target.key.rowId }
        if (slot < 0) return@LaunchedEffect
        columnState.scrollToItem(liveOffset + slot)
        val rowState = snapshotFlow { rowStates[target.key.rowId] }.filterNotNull().first()
        rowState.scrollToItem(target.itemIndex)
        withFrameNanos { }
        // A user D-pad move can land during either scroll or the frame wait. Re-check the exact pending
        // request, generation, and logical focus owner immediately before the side effect.
        if (!lease.stillOwns(focusRecovery, focusGeneration, focusState.focused)) return@LaunchedEffect
        runCatching { recoveryFocus.requestFocus() }
        if (lease.stillOwns(focusRecovery, focusGeneration, focusState.focused)) focusRecovery = null
    }
}

/// One titled focus row: the editorial header (Continue Watching gets the "Pick up where you left off"
/// kicker, like tvOS) over a horizontally-scrolling [LazyRow] of [TvPosterCard]s. The D-pad moves focus
/// left/right within the row and up/down between rows; the focused tile drives the hero via [onFocused].
@Composable
private fun TvCatalogRow(
    previewFocus: TvPreviewFocus,
    row: HomeRowItem.CatalogRow,
    onItem: (MetaItem) -> Unit,
    onClickItem: (MetaItem) -> Unit,
    onFocused: (MetaItem) -> Unit,
    onRemoveFromContinueWatching: (MetaItem) -> Unit,
    captureContinueWatchingAdmission: (MetaItem) -> com.vortx.android.home.ContinueWatchingAdmission?,
    onEndReached: (() -> Unit)?,
    firstCardFocus: FocusRequester?,
    recovery: TvHomeFocusRecovery?,
    recoveryFocus: FocusRequester?,
    onShelfFocus: () -> Unit = {},
    onRowState: (String, LazyListState) -> Unit = { _, _ -> },
    onRowDisposed: (String, LazyListState) -> Unit = { _, _ -> },
    onBrowseCatalog: (Catalog, FocusRequester) -> Unit,
) {
    val catalog = row.catalog
    val releaseDay = row.releases
    val visibleItems = remember(catalog.items, releaseDay) { tvHomeItems(catalog.items) }
    val rowState = rememberLazyListState()
    val seeAllFocus = remember(catalog.id) { FocusRequester() }
    DisposableEffect(catalog.id, rowState) {
        onRowState(catalog.id, rowState)
        onDispose { onRowDisposed(catalog.id, rowState) }
    }

    // Only actual D-pad focus can start dwell. A filter change must never restart it for a removed card.
    val warmContext = LocalContext.current
    val isContinueWatchingRow = remember(catalog) { posterMenuFor(catalog) == PosterCardMenu.CONTINUE_WATCHING }
    val usesContinueWatchingCard = remember(catalog) { tvIsContinueWatchingCatalog(catalog) }
    val focus = remember(catalog.id, catalog.readOnly) { com.vortx.android.home.ContinueShelfFocus() }
    val currentItems by androidx.compose.runtime.rememberUpdatedState(visibleItems)
    val focusedCwItem by focus.focused.collectAsStateWithLifecycle()
    LaunchedEffect(focus, focusedCwItem) {
        val item = focusedCwItem ?: return@LaunchedEffect
        if (!SourceWarmer.canReadMediaBeforePlay || !isContinueWatchingRow || !focus.retained(item, currentItems)) return@LaunchedEffect
        val admission = captureContinueWatchingAdmission(item) ?: return@LaunchedEffect
        if (!com.vortx.android.home.continueWatchingFocusDwell(admission) { delay(500) } ||
            !focus.retained(item, currentItems)) return@LaunchedEffect
        val repo = (warmContext.applicationContext as? VortXApplication)?.catalogRepository ?: return@LaunchedEffect
        SourceWarmer.warmForContinueWatching(warmContext, repo, item.type, item.id) {
            admission.isCurrent() && focus.retained(item, currentItems)
        }
    }

    Column(modifier = Modifier.focusGroup()) {
        TvCatalogHeader(catalog, onSeeAll = if (releaseDay == null) ({ onBrowseCatalog(catalog, seeAllFocus) }) else null,
            seeAllFocus = seeAllFocus)
        if (isContinueWatchingRow) ContinueShelfHeader(catalog.id, tv = true,
            modifier = Modifier.onFocusChanged { if (it.hasFocus) onShelfFocus() }.focusGroup(),
            initialFocus = firstCardFocus.takeIf { visibleItems.isEmpty() })
        catalog.statusMessage?.let { Text(it, style = VortXTheme.type.label, modifier = Modifier.padding(horizontal = TvDimens.edge)) }
        if (onEndReached != null && showEmptyCatalogContinuation(catalog)) {
            GlassButton(onClick = onEndReached, modifier = Modifier.padding(horizontal = TvDimens.edge)) {
                Text(catalog.pagePrompt?.label ?: "Continue catalog")
            }
        }
        BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
            val viewportWidth = maxWidth.value
            BrowseMotion(rowState) {
            LazyRow(
                state = rowState,
                contentPadding = PaddingValues(horizontal = TvDimens.edge),
                horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
            ) {
                itemsIndexed(visibleItems, key = { _, it -> tvHomeItemKey(it) }) { i, item ->
                    if (onEndReached != null && catalog.pagePrompt == null && i == visibleItems.lastIndex) {
                        LaunchedEffect(catalog.engineIndex, visibleItems.size, tvHomeItemKey(item)) {
                            onEndReached()
                        }
                    }
                    val menu = posterMenuFor(catalog)
                    val focusKey = TvHomeFocusKey(catalog.id, item.type, item.id)
                    val cardFocus = when {
                        recovery?.key == focusKey -> recoveryFocus
                        firstCardFocus != null && i == 0 -> firstCardFocus
                        else -> null
                    }
                    val movieFocus = com.vortx.android.ui.components.rememberMovieFocus(item,
                        inCatalog = releaseDay == null && !usesContinueWatchingCard && !catalog.readOnly)
                    if (usesContinueWatchingCard) {
                        TvCinemaCard(
                            item = item,
                            modifier = Modifier.previewFocus(previewFocus, item),
                            onClick = { onClickItem(item) },
                            onDetails = { onItem(item) },
                            onFocused = { onFocused(item); if (isContinueWatchingRow) focus.focus(item) },
                            onBlurred = { focus.blur(item) },
                            focusRequester = cardFocus,
                            width = TvPosterLayoutPolicy.continueWatchingWidth(viewportWidth),
                            viewportWidth = viewportWidth,
                            continueWatching = true,
                            onRemoveFromContinueWatching = if (menu == PosterCardMenu.CONTINUE_WATCHING) ({ onRemoveFromContinueWatching(item) }) else null,
                        )
                    } else CompositionLocalProvider(LocalHomeReleaseDay provides row.releases) {
                        TvPosterCard(
                            item = item,
                            homeCatalog = catalog,
                            rowLandscape = row.style?.landscape,
                            modifier = (movieFocus?.modifier ?: Modifier).previewFocus(previewFocus, item),
                            showTraktHistory = !tvIsContinueWatchingCatalog(catalog),
                            onClick = { movieFocus?.open(); onClickItem(item) },
                            onFocused = { onFocused(item) },
                            focusRequester = cardFocus,
                            menu = menu,
                            onDetails = if (menu == PosterCardMenu.CONTINUE_WATCHING) ({ onItem(item) }) else null,
                            onRemoveFromContinueWatching = if (menu == PosterCardMenu.CONTINUE_WATCHING) {
                                { onRemoveFromContinueWatching(item) }
                            } else {
                                null
                            },
                        )
                    }
                }
            }
            }
        }
    }
}

/** Each poster-wall catalogue contributes one header and one grid cell per visible title. */
internal fun tvFolderWallIndex(rows: List<HomeRowItem>, index: Int): Int = rows.take(index).sumOf { row ->
    if (row is HomeRowItem.CatalogRow &&
        HomeCatalogLayoutPolicy.presentation(row.catalog, HomeCatalogLayout.WALL) == HomeCatalogPresentation.WALL)
        1 + tvHomeItems(row.catalog.items).size else 1
}

@Composable
private fun TvCatalogWall(
    liveRow: (@Composable () -> Unit)?,
    previewFocus: TvPreviewFocus,
    rows: List<HomeRowItem>,
    genres: HomeGenreBoard,
    state: androidx.compose.foundation.lazy.grid.LazyGridState,
    folderCard: @Composable (HomeRowItem.FolderRow, Int) -> Unit,
    onItem: (MetaItem) -> Unit,
    onLocalResume: (MetaItem) -> Unit,
    onFocused: (String, MetaItem) -> Unit,
    onRemoveFromContinueWatching: (MetaItem) -> Unit,
    captureContinueWatchingAdmission: (MetaItem) -> com.vortx.android.home.ContinueWatchingAdmission?,
    onLoadRowPage: (Catalog) -> Unit,
    onLoadMoreRows: () -> Unit,
    onBrowseCatalog: (Catalog, FocusRequester) -> Unit,
    firstCardFocus: FocusRequester,
    modifier: Modifier,
) {
    val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val layout = TvPosterLayoutPolicy.layout(posterStyle)
    // Clock-driven release rows never advance the underlying board.
    val pagingSize = remember(rows) { rows.count { it !is HomeRowItem.CatalogRow || it.releases == null } }
    val firstAction = remember(rows) {
        if (rows.firstOrNull() is HomeRowItem.FolderRow) null else rows.firstNotNullOfOrNull { row ->
            val catalog = (row as? HomeRowItem.CatalogRow)?.catalog ?: return@firstNotNullOfOrNull null
            if (tvUsesLocalContinueWatchingResume(catalog) && catalog.items.isEmpty()) catalog.id to null
            else tvHomeItems(catalog.items).firstOrNull()?.let { catalog.id to tvHomeItemKey(it) }
        }
    }
    LazyVerticalGrid(
        columns = GridCells.Adaptive(layout.width),
        state = state,
        modifier = modifier.focusGroup(),
        contentPadding = PaddingValues(
            start = TvDimens.edge,
            top = TvDimens.rowGap,
            end = TvDimens.edge,
            bottom = TvDimens.edge,
        ),
        horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
        verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
    ) {
        if (liveRow != null) item(key = "vortx.home.live", span = { GridItemSpan(maxLineSpan) }) { liveRow() }
        rows.forEachIndexed { catalogIndex, row ->
            if (row is HomeRowItem.FolderRow) {
                item(key = row.folder.id, span = { GridItemSpan(maxLineSpan) }) { folderCard(row, catalogIndex) }
                return@forEachIndexed
            }
            val catalog = (row as? HomeRowItem.CatalogRow)?.catalog ?: return@forEachIndexed
            when (HomeCatalogLayoutPolicy.presentation(catalog, HomeCatalogLayout.WALL)) {
                HomeCatalogPresentation.RAIL -> item(
                    key = "rail|${row.key}",
                    span = { GridItemSpan(maxLineSpan) },
                ) {
                    if (catalogIndex == rows.lastIndex) {
                        LaunchedEffect(pagingSize, catalog.id) { onLoadMoreRows() }
                    }
                    if (row.releases == null) genres.Load(catalog)
                    TvCatalogRow(
                        previewFocus = previewFocus,
                        row = row,
                        onItem = onItem,
                        onClickItem = if (tvUsesLocalContinueWatchingResume(catalog)) onLocalResume
                            else { item -> if (genres.accepts(catalog, item)) onItem(item) },
                        onFocused = { onFocused(catalog.id, it) },
                        onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                        captureContinueWatchingAdmission = captureContinueWatchingAdmission,
                        onEndReached = if (catalog.hasNextPage) {
                            { onLoadRowPage(catalog) }
                        } else {
                            null
                        },
                        firstCardFocus = if (firstAction?.first == catalog.id) firstCardFocus else null,
                        recovery = null,
                        recoveryFocus = null,
                        onBrowseCatalog = onBrowseCatalog,
                    )
                }

                HomeCatalogPresentation.WALL -> {
                    item(
                        key = "header|${row.key}",
                        span = { GridItemSpan(maxLineSpan) },
                    ) {
                        if (catalogIndex == rows.lastIndex) {
                            LaunchedEffect(pagingSize, catalog.id) { onLoadMoreRows() }
                        }
                        genres.Load(catalog)
                        val seeAllFocus = remember(catalog.id) { FocusRequester() }
                        Column {
                            TvCatalogHeader(catalog, edgePadding = false, onSeeAll = { onBrowseCatalog(catalog, seeAllFocus) }, seeAllFocus = seeAllFocus)
                            catalog.statusMessage?.let { Text(it, style = VortXTheme.type.label) }
                            if (showEmptyCatalogContinuation(catalog)) {
                                GlassButton(onClick = { onLoadRowPage(catalog) }) { Text(catalog.pagePrompt?.label ?: "Continue catalog") }
                            }
                        }
                    }
                    val visibleItems = tvHomeItems(catalog.items)
                    gridItemsIndexed(
                        items = visibleItems,
                        key = { _, item -> "wall|${row.key}|${tvHomeItemKey(item)}" },
                    ) { itemIndex, item ->
                        if (catalog.hasNextPage && catalog.pagePrompt == null && itemIndex == visibleItems.lastIndex) {
                            LaunchedEffect(catalog.engineIndex, visibleItems.size, tvHomeItemKey(item)) {
                                onLoadRowPage(catalog)
                            }
                        }
                        val ownsFirstFocus = firstAction == (catalog.id to tvHomeItemKey(item))
                        val menu = posterMenuFor(catalog)
                        val movieFocus = com.vortx.android.ui.components.rememberMovieFocus(item,
                            inCatalog = !tvIsContinueWatchingCatalog(catalog) && !catalog.readOnly)
                        TvPosterCard(
                            item = item,
                            homeCatalog = catalog,
                            rowLandscape = row.style?.landscape,
                            modifier = (movieFocus?.modifier ?: Modifier).previewFocus(previewFocus, item),
                            showTraktHistory = !tvIsContinueWatchingCatalog(catalog),
                            onClick = {
                                if (tvUsesLocalContinueWatchingResume(catalog)) onLocalResume(item)
                                else if (genres.accepts(catalog, item)) {
                                    movieFocus?.open()
                                    onItem(item)
                                }
                            },
                            onFocused = { onFocused(catalog.id, item) },
                            focusRequester = if (ownsFirstFocus) firstCardFocus else null,
                            menu = menu,
                            onDetails = if (menu == PosterCardMenu.CONTINUE_WATCHING) ({ onItem(item) }) else null,
                            onRemoveFromContinueWatching = if (menu == PosterCardMenu.CONTINUE_WATCHING) {
                                { onRemoveFromContinueWatching(item) }
                            } else {
                                null
                            },
                            width = null,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun TvCatalogHeader(
    catalog: Catalog,
    edgePadding: Boolean = true,
    onSeeAll: (() -> Unit)? = null,
    seeAllFocus: FocusRequester? = null,
) {
    val eyebrow = if (isHomeContinue(catalog.id)) {
        "Pick up where you left off"
    } else when (HomeRail.forCatalog(catalog)) {
        HomeRail.TOP_PICKS -> "Based on what you watch"
        HomeRail.UPCOMING_EPISODES, HomeRail.UPCOMING_MOVIES -> "Coming soon"
        HomeRail.TRAKT_WATCHLIST -> "From Trakt"
        HomeRail.TRAKT_CONTINUE_WATCHING -> "From Trakt"
        HomeRail.SIMKL_WATCHLIST -> "From SIMKL"
        HomeRail.FOR_YOU, HomeRail.SMART_COLLECTIONS -> com.vortx.android.foryou.forYouReason(catalog)
            ?.let(com.vortx.android.foryou.ForYouText(androidx.compose.ui.platform.LocalContext.current)::reason)
        else -> null
    }
    Row(
        modifier = Modifier.padding(
            start = if (edgePadding) TvDimens.edge else 0.dp,
            end = if (edgePadding) TvDimens.edge else 0.dp,
            bottom = VortXTheme.spacing.sm,
        ).fillMaxWidth(),
        verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        Column(modifier = Modifier.weight(1f)) {
        if (eyebrow != null) {
            Text(text = eyebrow.uppercase(), style = VortXTheme.type.eyebrow)
        }
        Text(text = catalog.title.displayLabel(), style = VortXTheme.type.sectionTitle,
            modifier = Modifier.semantics { heading() })
        }
        onSeeAll?.let {
            TvFilterChip(
                label = "See All",
                selected = false,
                onClick = it,
                modifier = (if (seeAllFocus != null) Modifier.focusRequester(seeAllFocus) else Modifier)
                    .semantics { contentDescription = "See all ${catalog.title.displayLabel()}" },
            )
        }
    }
}

/**
 * A [Catalog.id] is the engine's stable add-on-qualified row identity (`base|type|catalog`), so two
 * rows with the same id are the same logical rail. Keep the first engine-ranked occurrence and retain
 * rows from different add-ons even when their bare manifest catalog names match.
 */
internal fun tvHomeCatalogs(catalogs: List<Catalog>): List<Catalog> =
    normalizeHomeCatalogs(catalogs)

private fun tvUsesLocalContinueWatchingResume(catalog: Catalog): Boolean =
    isHomeContinue(catalog.id) && !catalog.readOnly

internal fun tvIsContinueWatchingCatalog(catalog: Catalog): Boolean =
    isHomeContinue(catalog.id) || HomeRail.forCatalog(catalog) == HomeRail.TRAKT_CONTINUE_WATCHING

/**
 * A content identity is type plus id: a movie and series may legitimately share an external id, while
 * two entries with the same type/id in one rail are the same title repeated by an add-on or page edge.
 */
internal fun tvHomeItems(items: List<MetaItem>): List<MetaItem> =
    normalizeHomeItems(items)

internal fun tvHomeItemKey(item: MetaItem): String = homeCatalogItemKey(item)

/** Row is part of focus identity: the same title in another rail is a different composed focus node. */
internal data class TvHomeFocusKey(
    val rowId: String,
    val type: com.vortx.android.model.MediaType,
    val itemId: String,
)

internal data class TvHomeFocusState(
    val catalogs: List<Catalog>,
    val focused: TvHomeFocusKey?,
)

/** Exact composed destination. The composable consumes it in row-scroll, item-scroll, focus order. */
internal data class TvHomeFocusRecovery(
    val key: TvHomeFocusKey,
    val rowIndex: Int,
    val itemIndex: Int,
)

/** Generation-owned pending request. A later focus event or reconciliation makes this lease stale. */
internal data class TvHomeFocusRecoveryLease(
    val recovery: TvHomeFocusRecovery,
    val generation: Long,
) {
    fun stillOwns(
        pending: TvHomeFocusRecoveryLease?,
        currentGeneration: Long,
        focused: TvHomeFocusKey?,
    ): Boolean = pending == this && currentGeneration == generation && focused == recovery.key
}

internal data class TvHomeFocusReconciliation(
    val state: TvHomeFocusState,
    val recovery: TvHomeFocusRecovery?,
)

internal fun initialTvHomeFocusState(catalogs: List<Catalog>): TvHomeFocusState = TvHomeFocusState(
    catalogs = catalogs,
    focused = catalogs.firstNotNullOfOrNull { row ->
        tvHomeItems(row.items).firstOrNull()?.let { item -> TvHomeFocusKey(row.id, item.type, item.id) }
    },
)

internal fun TvHomeFocusState.withFocused(rowId: String, item: MetaItem): TvHomeFocusState = copy(
    focused = TvHomeFocusKey(rowId, item.type, item.id),
)

// Retained hero-identity helpers. The live TV hero is driven by the focus coordinator above
// ([focusState] / [reconcileTvHomeFocus]); these pure owner-generation selection helpers are kept for
// the Home hero-identity contract test and share [tvHomeItemKey] with the rest of the screen.
internal data class TvHomeHeroState(
    val contentOwnerGeneration: Long,
    val focusedKey: String?,
)

internal data class TvHomeHeroSelection(
    val state: TvHomeHeroState,
    val item: MetaItem?,
)

internal fun tvHomeHeroSelection(
    previous: TvHomeHeroState,
    contentOwnerGeneration: Long,
    catalogs: List<Catalog>,
): TvHomeHeroSelection {
    val focusedKey = previous.focusedKey.takeIf {
        previous.contentOwnerGeneration == contentOwnerGeneration
    }
    val retained = focusedKey?.let { key ->
        catalogs.asSequence()
            .flatMap { it.items.asSequence() }
            .firstOrNull { tvHomeItemKey(it) == key }
    }
    val selected = retained ?: catalogs.firstNotNullOfOrNull { it.items.firstOrNull() }
    return TvHomeHeroSelection(
        state = TvHomeHeroState(contentOwnerGeneration, retained?.let(::tvHomeItemKey)),
        item = selected,
    )
}

/// [item] once focus has rested on it for [HERO_SETTLE_MS]; the first focus lands at once. Keyed on the
/// content owner and layout like the focus state itself, so a replaced owner never sees the old hero.
@Composable
private fun rememberSettledHeroFocus(item: TvHomeFocusKey?, ownerGeneration: Any?, layout: Any?): TvHomeFocusKey? {
    val settled = remember(ownerGeneration, layout) { mutableStateOf(item) }
    LaunchedEffect(item, ownerGeneration, layout) {
        if (settled.value != null) delay(HERO_SETTLE_MS)
        settled.value = item
    }
    return settled.value
}

private const val HERO_SETTLE_MS = 150L

internal fun tvHomeFocusedHero(rows: List<Catalog>, focused: TvHomeFocusKey?): MetaItem? =
    TvHomeFocusState(rows, focused).focusedItem() ?: rows.firstNotNullOfOrNull { it.items.firstOrNull() }

internal fun TvHomeFocusState.focusedItem(): MetaItem? {
    val key = focused ?: return null
    return catalogs.firstOrNull { it.id == key.rowId }
        ?.items
        ?.firstOrNull { it.type == key.type && it.id == key.itemId }
}

/**
 * Reconcile focus against a new composed Home tree. A removed tile chooses the item that slid into its
 * old column (or the previous item when it was last). If its row vanished, the adjacent composed row at
 * the old row index wins, with the column clamped. Returning concrete indices lets the composable bring a
 * far-off destination into composition before asking its [FocusRequester] for focus.
 */
internal fun reconcileTvHomeFocus(
    previous: TvHomeFocusState,
    catalogs: List<Catalog>,
): TvHomeFocusReconciliation {
    val focused = previous.focused
    if (focused == null) {
        return TvHomeFocusReconciliation(initialTvHomeFocusState(catalogs), recovery = null)
    }

    val survivingRowIndex = catalogs.indexOfFirst { it.id == focused.rowId }
    if (survivingRowIndex >= 0) {
        val survivingItems = tvHomeItems(catalogs[survivingRowIndex].items)
        if (survivingItems.any { it.type == focused.type && it.id == focused.itemId }) {
            return TvHomeFocusReconciliation(previous.copy(catalogs = catalogs), recovery = null)
        }
    }

    val oldRowIndex = previous.catalogs.indexOfFirst { it.id == focused.rowId }.coerceAtLeast(0)
    val oldItems = previous.catalogs.getOrNull(oldRowIndex)?.items?.let(::tvHomeItems).orEmpty()
    val oldItemIndex = oldItems.indexOfFirst { it.type == focused.type && it.id == focused.itemId }
        .coerceAtLeast(0)

    val targetRowIndex = when {
        survivingRowIndex >= 0 && tvHomeItems(catalogs[survivingRowIndex].items).isNotEmpty() -> survivingRowIndex
        else -> catalogs.indices
            .filter { tvHomeItems(catalogs[it].items).isNotEmpty() }
            .firstOrNull { it >= oldRowIndex }
            ?: catalogs.indices.lastOrNull { tvHomeItems(catalogs[it].items).isNotEmpty() }
    }
    val targetRow = targetRowIndex?.let(catalogs::get)
        ?: return TvHomeFocusReconciliation(TvHomeFocusState(catalogs, null), recovery = null)
    val targetItems = tvHomeItems(targetRow.items)
    val targetItemIndex = oldItemIndex.coerceAtMost(targetItems.lastIndex)
    val targetItem = targetItems[targetItemIndex]
    val targetKey = TvHomeFocusKey(targetRow.id, targetItem.type, targetItem.id)
    return TvHomeFocusReconciliation(
        state = TvHomeFocusState(catalogs, targetKey),
        recovery = TvHomeFocusRecovery(targetKey, targetRowIndex, targetItemIndex),
    )
}
