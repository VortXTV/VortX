package com.vortx.android.ui.screens

import androidx.compose.material.icons.filled.Storage
import androidx.compose.material.icons.filled.FilterList
import com.vortx.android.diagnostics.DiagnosticsLog
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.ContinueShelfArt
import com.vortx.android.ui.components.ContinueShelfSurface
import com.vortx.android.ui.components.LocalContinueShelf
import com.vortx.android.ui.components.activate
import com.vortx.android.ui.components.continueCard
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.BuildConfig
import com.vortx.android.R
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.model.AuthState
import com.vortx.android.model.Catalog
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.ui.components.LocalCardTrailerAdmission
import com.vortx.android.ui.components.HomeHistoryArt
import com.vortx.android.ui.components.LocalHomeWatch
import com.vortx.android.home.isRecommendationRow
import com.vortx.android.ui.components.LocalHomeRecommendations
import com.vortx.android.ui.components.RecommendationPoster
import com.vortx.android.ui.components.canOpen
import com.vortx.android.model.DiscoverFilters
import com.vortx.android.model.DiscoverResult
import com.vortx.android.model.LibraryFilters
import com.vortx.android.model.LibraryResult
import com.vortx.android.model.LiveTypes
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.model.MetaItem
import com.vortx.android.player.AudioOutputMode
import com.vortx.android.profile.ProfileStore
import com.vortx.android.stats.rememberWatchStatsViewer
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.randompick.RandomLibraryPickHeader
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.CollectionsHub
import com.vortx.android.ui.components.CollectionsBrowseScreen
import com.vortx.android.ui.components.cinemaCardFacts
import com.vortx.android.ui.components.CinemaLandscapeArt
import com.vortx.android.ui.components.rememberDiscoverHub
import com.vortx.android.ui.components.rememberDiscoverTools
import kotlinx.coroutines.launch
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.components.PosterArt
import com.vortx.android.ui.components.PosterCard
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.PosterRail
import com.vortx.android.ui.components.LoadingRail
import com.vortx.android.ui.components.SignedOutState
import com.vortx.android.ui.components.shimmer
import com.vortx.android.ui.library.FinishWithin
import com.vortx.android.ui.library.FinishWithinControls
import com.vortx.android.ui.library.finishLabel
import com.vortx.android.ui.library.LibraryTimePlan
import com.vortx.android.ui.library.LibraryGenrePolicy
import com.vortx.android.ui.library.LibrarySegment
import com.vortx.android.ui.library.LibrarySmartFilter
import com.vortx.android.ui.search.RecentSearchesRow
import com.vortx.android.ui.search.SearchResultSection
import com.vortx.android.ui.search.searchResultItemKey
import com.vortx.android.ui.search.searchResultSectionHeaderKey
import com.vortx.android.ui.search.searchResultSections
import com.vortx.android.ui.search.titleResourceId
import com.vortx.android.ui.settings.LocalViewerLayout
import com.vortx.android.ui.settings.SettingsMenu
import com.vortx.android.ui.settings.SettingsOrderControls
import com.vortx.android.ui.settings.SettingsSlot
import com.vortx.android.ui.settings.rememberSettingsOrder
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.viewmodel.DiscoverViewModel
import com.vortx.android.ui.viewmodel.LibraryViewModel
import com.vortx.android.ui.viewmodel.LibraryLandingViewModel
import com.vortx.android.ui.viewmodel.SearchViewModel
import com.vortx.android.update.UpdateAvailableBanner

/// Discover (DESIGN-SYSTEM.md §4 "Discover / Search"): type switch -> catalog chips -> genre
/// chips (when the selected catalog declares one) -> dense poster grid -> "Load more". Every chip
/// dispatches the engine's OWN `request` for that option (see [DiscoverViewModel.select]) -- the fix
/// for the earlier bug where every chip dispatched the identical default Load and nothing ever
/// actually changed on tap.
@Composable
fun DiscoverScreen(
    viewModel: DiscoverViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    signedIn: Boolean = true,
    // SD-6: when Live TV is hidden (TabBarPrefs.hideLive) the Discover TYPE chips drop every live/tv type
    // too (Apple `iOSRootView` `hideLiveTab ? types.filter { !LiveTypes.contains($0.type) }`).
    hideLive: Boolean = false,
    reselectSignal: Int = 0,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val loadingMore by viewModel.loadingMore.collectAsStateWithLifecycle()
    val pageFailed by viewModel.pageFailed.collectAsStateWithLifecycle()
    val filters = (state as? UiState.Success<DiscoverResult>)?.data?.filters
    val gridState = rememberLazyGridState()
    LaunchedEffect(reselectSignal) {
        if (reselectSignal > 0) gridState.animateScrollToItem(0)
    }

    // SD-8: without a Stremio or VortX sign-in there are no catalogs to pivot; show the sign-in prompt.
    if (!signedIn) {
        SignedOutState(modifier = modifier.fillMaxSize())
        return
    }

    val collectionsHub = rememberDiscoverHub()
    val snapshot by collectionsHub.snapshot.collectAsStateWithLifecycle()
    val browse by collectionsHub.browse.collectAsStateWithLifecycle()
    val hubScope = rememberCoroutineScope()
    if (browse.target != null) {
        CollectionsBrowseScreen(
            state = browse,
            onBack = collectionsHub::closeBrowse,
            onItem = onItem,
            onCategory = { hubScope.launch { collectionsHub.selectCategory(it) } },
            onRetry = { hubScope.launch { collectionsHub.retry() } },
            onLoadMore = { hubScope.launch { collectionsHub.loadMore() } },
            modifier = modifier,
        )
        return
    }

    val tools = rememberDiscoverTools(viewModel, (state as? UiState.Success)?.data, tv = false, onItem)
    Column(modifier = modifier.fillMaxSize()) {
        if (filters != null) {
            ChipScrollRow {
                Chip(
                    label = if (tools.isActive) {
                        stringResource(R.string.discover_filters_count, tools.query.activeCount)
                    } else {
                        stringResource(R.string.discover_filters)
                    },
                    selected = tools.isActive,
                    onClick = tools.edit,
                )
                tools.pick?.let { pick ->
                    Chip(label = stringResource(R.string.discover_draw_pick), selected = false, onClick = pick)
                }
                if (tools.isActive) {
                    Chip(
                        label = stringResource(R.string.discover_clear),
                        selected = false,
                        onClick = tools.clear,
                    )
                }
            }
        }
        DiscoverFilterChips(filters = filters, hideLive = hideLive, onSelect = { viewModel.select(it) })
        when (val s = state) {
            is UiState.Loading -> ShimmerGrid()
            is UiState.Error -> ErrorState(s.message, onRetry = viewModel::retry)
            is UiState.Success -> {
                val shown = tools.shown
                if (tools.isActive && s.data.items.isNotEmpty()) {
                    FlowRow(
                        modifier = Modifier.fillMaxWidth().padding(horizontal = VortXTheme.spacing.edge),
                        itemVerticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                    ) {
                        Text(
                            stringResource(R.string.discover_shown_count, shown.size),
                            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                        )
                        Chip(
                            label = stringResource(R.string.discover_clear_filters),
                            selected = false,
                            onClick = tools.clear,
                        )
                    }
                }
                CompositionLocalProvider(LocalCardTrailerAdmission provides { item, _ ->
                    viewModel.acceptsDiscoverItem(s.data, item, tools.query)
                }) {
                    PosterGrid(
                        items = shown,
                        onItem = { if (viewModel.acceptsDiscoverItem(s.data, it, tools.query)) onItem(it) },
                        emptyHint = if (tools.isActive && s.data.items.isNotEmpty()) {
                            stringResource(R.string.discover_no_matches_message)
                        } else {
                            stringResource(R.string.discover_catalog_empty)
                        },
                        showMenu = true,
                        gridState = gridState,
                        header = if (snapshot.isVisible) {
                            { CollectionsHub(snapshot,
                                onOpen = { target -> hubScope.launch { collectionsHub.open(target) } },
                                onRetryProviders = { hubScope.launch { collectionsHub.load() } }) }
                        } else null,
                        footer = if (s.data.filters.hasNextPage) {
                            { LoadMoreFooter(loading = loadingMore, failed = pageFailed, onClick = viewModel::loadMore) }
                        } else {
                            null
                        },
                    )
                }
            }
        }
    }
}

/// The type/catalog/genre chip rows above Discover's grid. No-ops while [filters] is null (still
/// loading) so the grid below owns the loading/error/empty state exclusively.
///
/// GROUP 3b fix (Fold cover-screen device round: "three stacked chip rows... look wonky"): the parent
/// [DiscoverScreen] `Column` has no `verticalArrangement`, so up to three independently-emitted
/// [ChipScrollRow]s (type / catalog / genre) previously sat back-to-back with only each row's own tiny
/// `xs` vertical padding between them (2x `xs` total) -- on a wide phone that gap reads as "tight but
/// fine"; on the Fold's ~344dp-wide cover screen, where every row ALSO wraps its chips onto a horizontal
/// scroll almost immediately, the rows visually collide into a dense, hard-to-parse block. Wrapping the
/// (at most three) rows in their own [Column] with explicit `sm` spacing keeps every row scrollable
/// and unchanged in content, just legibly separated -- a minimal, cosmetic-only fix, not a redesign.
@Composable
private fun DiscoverFilterChips(filters: DiscoverFilters?, hideLive: Boolean, onSelect: (String) -> Unit) {
    if (filters == null) return
    // SD-6: when Live TV is hidden, drop live/tv type chips (the label is the capitalized engine type, so
    // LiveTypes matches it case-insensitively). Catalog/genre rows are untouched, exactly like Apple.
    val types = if (hideLive) filters.types.filterNot { LiveTypes.contains(it.label) } else filters.types
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        if (types.isNotEmpty()) {
            ChipScrollRow {
                types.forEach { option ->
                    Chip(label = option.label.displayLabel(), selected = option.selected, onClick = { onSelect(option.requestJson) })
                }
            }
        }
        if (filters.catalogs.size > 1) {
            ChipScrollRow {
                filters.catalogs.forEach { option ->
                    Chip(label = option.label.displayLabel(), selected = option.selected, onClick = { onSelect(option.requestJson) })
                }
            }
        }
        if (filters.genres.isNotEmpty()) {
            ChipScrollRow {
                filters.genres.forEach { option ->
                    Chip(label = option.label.displayLabel(), selected = option.selected, onClick = { onSelect(option.requestJson) })
                }
            }
        }
    }
}

/// Library (DESIGN-SYSTEM.md §4 "Library"): type/sort chips over the saved poster grid with the
/// remove ("x") control per poster.
/** Touch Library landing: functional large entries precede the existing filters and saved-title grid. */
@Composable
fun LibraryScreen(
    viewModel: LibraryViewModel,
    landingViewModel: LibraryLandingViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    onDirectResume: (MetaItem) -> Unit = onItem,
    onDownloads: (() -> Unit)? = null,
    onWatchlist: (() -> Unit)? = null,
    onPreviouslyWatched: (() -> Unit)? = null,
    onSmartCollections: (() -> Unit)? = null,
    onNetworkShares: (() -> Unit)? = null,
    onRandomPlay: (MetaItem, () -> Boolean) -> Unit = { item, _ -> onDirectResume(item) },
    onMixPlay: ((com.vortx.android.ui.library.SeriesMixLaunch) -> Boolean)? = null,
    onContinueDetails: (MetaItem) -> Unit = onItem,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val landingState by landingViewModel.state.collectAsStateWithLifecycle()
    val randomPick by viewModel.randomPickState.collectAsStateWithLifecycle()
    val genreScope by viewModel.genreScope.collectAsStateWithLifecycle()
    var genreChoice by remember(viewModel, genreScope) { mutableStateOf(LibraryGenrePolicy.Choice.All) }
    val result = (state as? UiState.Success<LibraryResult>)?.data
    val filters = result?.filters
    val allItems = result?.items.orEmpty()
    val segments = remember(allItems) { LibrarySegment.availableSegments(allItems) }
    var selectedSegment by remember(viewModel, genreScope) { mutableStateOf(LibrarySegment.ALL) }
    val activeSegment = selectedSegment.effective(allItems)
    val segmentedItems = remember(allItems, activeSegment) { activeSegment.filter(allItems) }
    val genreChoices = remember(segmentedItems, genreChoice) { LibraryGenrePolicy.choices(segmentedItems, genreChoice) }
    val applicableFilters = remember(segmentedItems) { LibrarySmartFilter.applicable(segmentedItems) }
    var selectedFilters by remember(viewModel, genreScope) { mutableStateOf(emptySet<LibrarySmartFilter>()) }
    val activeFilters = selectedFilters intersect applicableFilters.toSet()
    var finish by remember(viewModel, genreScope) { mutableStateOf(FinishWithin.OFF) }
    val refined = remember(segmentedItems, genreChoice, activeFilters) {
        LibraryGenrePolicy.refine(segmentedItems, genreChoice, activeFilters)
    }
    val times = result?.takeIf { finish != FinishWithin.OFF && it.owner == genreScope.second }
        ?.finishTimes?.current().orEmpty()
    val plan = remember(refined, finish, times) { finish.library(refined, times) }

    DisposableEffect(viewModel) {
        onDispose { viewModel.clearRandomPick() }
    }

    val libraryHeader: @Composable () -> Unit = {
        Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
            if (onDownloads != null || onWatchlist != null || onPreviouslyWatched != null || onSmartCollections != null || onNetworkShares != null) {
                LibraryEntryCards(onDownloads, onWatchlist, onPreviouslyWatched, onSmartCollections, onNetworkShares)
            }
            com.vortx.android.ui.library.VideoShelfButton()
            when (val landing = landingState) {
                is UiState.Loading -> Unit
                is UiState.Error -> ErrorState(landing.message, onRetry = landingViewModel::retry)
                is UiState.Success -> if (landing.data.continueWatching.isNotEmpty()) {
                    CompositionLocalProvider(LocalCardTrailerAdmission provides { _, owner -> owner == landing.data.owner }) {
                        val row = Catalog("continue", "Continue Watching", landing.data.continueWatching)
                        ContinueShelfSurface(landing.data.owner, listOf(row), current = { landingViewModel.state.value === landing }) { rows ->
                            val shelf = LocalContinueShelf.current
                            PosterRail(
                                catalog = rows.single(),
                                onItem = { item ->
                                    landingViewModel.localContinueWatchingResume(landing.data.owner, item)?.let {
                                        shelf.activate(it, false, onDirectResume, onContinueDetails)
                                    }
                                },
                                onContinueDetails = { item ->
                                    landingViewModel.localContinueWatchingResume(landing.data.owner, item)?.let(onContinueDetails)
                                },
                                onRemoveFromContinueWatching = { item ->
                                    if (landingViewModel.state.value === landing &&
                                        landingViewModel.localContinueWatchingResume(landing.data.owner, item) != null) {
                                        landingViewModel.removeFromContinueWatching(item)
                                    }
                                },
                                eyebrow = "Pick up where you left off",
                            )
                        }
                    }
                }
            }
            LibraryFilterChips(filters = filters, onSelect = { viewModel.load(it) })
            LibrarySegmentChips(segments = segments, active = activeSegment, onSelect = { selectedSegment = it })
            LibraryGenreChips(genreChoices, genreChoice) { genreChoice = it }
            LibrarySmartFilterChips(
                available = applicableFilters,
                active = activeFilters,
                onToggle = { selectedFilters = LibrarySmartFilter.toggle(selectedFilters, it) },
            )
            if (result != null && (allItems.isNotEmpty() || finish != FinishWithin.OFF)) {
                FinishWithinControls(finish, plan.matching, plan.unknown, tv = false,
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) { choice ->
                    if (choice != finish) {
                        viewModel.clearRandomPick()
                        finish = choice
                    }
                }
            }
            com.vortx.android.ui.library.SeriesMixButton(result?.owner, onMixPlay)
            RandomLibraryPickHeader(
                state = randomPick,
                finishActive = finish != FinishWithin.OFF,
                onPick = viewModel::pickRandom,
                onOpen = { viewModel.randomPickForAction(onItem) },
                onPlay = {
                    val gesture = captureProviderGesture()
                    viewModel.randomPickForAction { item -> onRandomPlay(item, gesture) }
                },
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
    Column(modifier = modifier.fillMaxSize()) {
        when (val s = state) {
            is UiState.Loading -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
                libraryHeader()
                LoadingRail()
            }
            is UiState.Error -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
                libraryHeader()
                ErrorState(s.message, onRetry = viewModel::retry)
            }
            is UiState.Success -> com.vortx.android.ui.components.LibraryMoviePlays(s.data.owner, genreScope.second) {
                PosterGrid(
                    items = plan.items,
                    finishPlan = plan.takeIf { finish != FinishWithin.OFF },
                    onItem = onItem,
                    emptyHint = if (finish == FinishWithin.OFF && activeFilters.isEmpty() && genreChoice == LibraryGenrePolicy.Choice.All) "Titles you save appear here."
                                else stringResource(R.string.library_no_matches),
                    onRemove = viewModel::remove,
                    header = libraryHeader,
                )
            }
        }
    }
}

@Composable
private fun LibraryEntryCards(
    onDownloads: (() -> Unit)?,
    onWatchlist: (() -> Unit)?,
    onPreviouslyWatched: (() -> Unit)?,
    onSmartCollections: (() -> Unit)? = null,
    onNetworkShares: (() -> Unit)? = null,
) {
    val smartTitle = androidx.compose.ui.res.stringResource(com.vortx.android.R.string.smart_collections_title)
    val smartSubtitle = androidx.compose.ui.res.stringResource(com.vortx.android.R.string.smart_collections_library_subtitle)
    val entries: @Composable (Modifier) -> Unit = { cardModifier ->
        onDownloads?.let { LibraryEntryCard("Downloads", "Offline", VortXIcons.download, it, cardModifier) }
        onWatchlist?.let { LibraryEntryCard("Watchlist", "Plan to watch", VortXIcons.starFill, it, cardModifier) }
        onPreviouslyWatched?.let { LibraryEntryCard("Watched", "History", VortXIcons.clock, it, cardModifier) }
        onSmartCollections?.let {
            LibraryEntryCard(smartTitle, smartSubtitle, androidx.compose.material.icons.Icons.Filled.FilterList, it, cardModifier)
        }
        onNetworkShares?.let {
            LibraryEntryCard("Network shares", "NAS and computers", androidx.compose.material.icons.Icons.Filled.Storage, it, cardModifier)
        }
    }
    BoxWithConstraints(Modifier.fillMaxWidth().padding(vertical = VortXTheme.spacing.sm)) {
        if (maxWidth >= 600.dp) {
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) { entries(Modifier.weight(1f)) }
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) { entries(Modifier.fillMaxWidth()) }
        }
    }
}

@Composable
private fun LibraryEntryCard(
    title: String,
    subtitle: String,
    icon: ImageVector,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier
            .clickable(onClick = onClick)
            .vortxGlass(
                shape = VortXShapes.card,
                fillAlpha = VortXGlass.cardFillAlpha,
                shadow = VortXGlass.Shadow.flat,
            )
            .padding(VortXTheme.spacing.md),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Icon(icon, contentDescription = title, tint = VortXTheme.colors.accent)
        Text(title, style = VortXTheme.type.cardTitle, maxLines = 1)
        Text(subtitle, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary), maxLines = 1)
    }
}

@Composable
private fun LibrarySegmentChips(
    segments: List<LibrarySegment>,
    active: LibrarySegment,
    onSelect: (LibrarySegment) -> Unit,
) {
    if (segments.isEmpty()) return
    ChipScrollRow {
        segments.forEach { segment ->
            Chip(
                label = stringResource(segment.titleResource),
                selected = segment == active,
                onClick = { onSelect(segment) },
            )
        }
    }
}

@Composable
private fun LibraryGenreChips(
    choices: List<LibraryGenrePolicy.Choice>,
    selected: LibraryGenrePolicy.Choice,
    onSelect: (LibraryGenrePolicy.Choice) -> Unit,
) {
    ChipScrollRow {
        choices.forEach { choice ->
            val label = when (choice) {
                LibraryGenrePolicy.Choice.All -> stringResource(R.string.library_genre_all)
                LibraryGenrePolicy.Choice.Unknown -> stringResource(R.string.library_genre_unknown)
                else -> choice.name
            }
            androidx.compose.runtime.key(choice.id) {
                Chip(label = label, selected = choice == selected, onClick = { onSelect(choice) })
            }
        }
    }
}

@Composable
private fun LibrarySmartFilterChips(
    available: List<LibrarySmartFilter>,
    active: Set<LibrarySmartFilter>,
    onToggle: (LibrarySmartFilter) -> Unit,
) {
    if (available.isEmpty()) return
    ChipScrollRow {
        available.forEach { filter ->
            Chip(
                label = stringResource(filter.titleResource),
                selected = filter in active,
                onClick = { onToggle(filter) },
            )
        }
    }
}

@Composable
private fun LibraryFilterChips(filters: LibraryFilters?, onSelect: (String) -> Unit) {
    if (filters == null) return
    if (filters.sorts.isNotEmpty()) {
        ChipScrollRow {
            filters.sorts.forEach { option ->
                Chip(label = option.label.displayLabel(), selected = option.selected, onClick = { onSelect(option.requestJson) })
            }
        }
    }
}

/// Search: a query field over horizontal result rails across every installed add-on, with recent
/// searches as chips when the query is empty (DESIGN-SYSTEM.md §4 "Discover / Search").
///
/// SD-6 polish: a trailing clear button, an IME "Search" action that skips the debounce
/// ([SearchViewModel.submitQuery]), a "Recent Searches" heading with clock/trash glyphs, the long-press
/// catalog menu + watched badge on result cards, and [reselectSignal] -- bumped by the shell when the
/// already-active Search tab is re-tapped -- to scroll the results back to the top. [leadingSlot] renders
/// above the field (the "Play a link" entry, SD-1).
@Composable
fun SearchScreen(
    viewModel: SearchViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    signedIn: Boolean = true,
    reselectSignal: Int = 0,
    leadingSlot: (@Composable () -> Unit)? = null,
    onLiveItem: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    val searchState = viewModel.screenState.collectAsStateWithLifecycle().value
    val controls = viewModel.controls(searchState)
    val history by viewModel.history.collectAsStateWithLifecycle()
    val suggestions by viewModel.suggestions.collectAsStateWithLifecycle()
    val query = searchState.query
    val state = searchState.content
    val openItem: (MetaItem) -> Unit = {
        if (controls.open()) onItem(it)
    }
    val listState = rememberLazyListState()
    // Re-tap of the active Search tab scrolls the results back to top (Apple `TabScrollToTop`).
    LaunchedEffect(reselectSignal) {
        if (reselectSignal > 0) listState.animateScrollToItem(0)
    }

    // SD-8: a signed-out device sees a sign-in prompt, not empty add-on results. Gate on either account.
    if (!signedIn) {
        Column(modifier = modifier.fillMaxSize()) {
            // Direct links and the debrid cloud do not require an add-on catalog session, so keep their
            // Search entry point available even when catalog results are correctly gated behind sign-in.
            leadingSlot?.invoke()
            SignedOutState(modifier = Modifier.fillMaxSize())
        }
        return
    }

    Column(modifier = modifier.fillMaxSize()) {
        leadingSlot?.invoke()
        SearchField(
            query = query,
            onQueryChange = controls::type,
            onSubmit = controls::submit,
            onClear = { controls.type("") },
        )
        if (query.isBlank() && history.isNotEmpty()) {
            RecentSearchesRow(
                history = history,
                onPick = controls::pick,
                onClear = controls::clear,
                modifier = Modifier.padding(top = VortXTheme.spacing.xs),
            )
        }
        // SD-4: as-you-type suggestions under the field. Surfaced from one character (client-side); the
        // engine's own local-search index feeds in from two characters. Cleared when the query is empty.
        SearchSuggestionsRow(suggestions, controls::pick)
        CompositionLocalProvider(LocalCardTrailerAdmission provides { _, _ -> controls.acceptsResult() }) {
            SearchResultRails(
                controls = controls,
                query = query,
                items = (state as? UiState.Success)?.data.orEmpty(),
                isLoading = searchState.isLoading,
                pageActions = searchState.pageActions,
                onPage = viewModel::loadSearchPage,
                liveRow = com.vortx.android.ui.components.rememberLiveSearchRow(viewModel, searchState, false, onLiveItem),
                onItem = openItem,
                modifier = Modifier.weight(1f),
                listState = listState,
                errorMessage = (state as? UiState.Error)?.message,
            )
        }
    }
}

/** The same live suggestions and query selection behavior on dedicated and merged Search. */
@Composable
internal fun SearchSuggestionsRow(suggestions: List<String>, onPick: (String) -> Unit) {
    if (suggestions.isEmpty()) return
    ChipScrollRow {
        suggestions.forEach { suggestion ->
            Chip(label = suggestion, selected = false, onClick = { onPick(suggestion) })
        }
    }
}

/// The shared search text field (phone Search + the merged Discover surface): a leading magnifier, the
/// query, a trailing clear ("x") button when non-empty, and an IME "Search" action that fires
/// [onSubmit] (which skips the debounce) and dismisses the keyboard.
@Composable
internal fun SearchField(
    query: String,
    onQueryChange: (String) -> Unit,
    onSubmit: () -> Unit,
    onClear: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = VortXTheme.colors
    val focusManager = LocalFocusManager.current
    OutlinedTextField(
        value = query,
        onValueChange = onQueryChange,
        leadingIcon = { Icon(VortXIcons.search, contentDescription = null) },
        trailingIcon = {
            if (query.isNotEmpty()) {
                IconButton(onClick = onClear) {
                    Icon(VortXIcons.close, contentDescription = "Clear search", tint = colors.textSecondary)
                }
            }
        },
        placeholder = { Text("Search movies, series, channels", style = VortXTheme.type.body) },
        singleLine = true,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        keyboardActions = KeyboardActions(
            onSearch = {
                onSubmit()
                focusManager.clearFocus()
            },
        ),
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = colors.accent,
            unfocusedBorderColor = colors.hairline,
            cursorColor = colors.accent,
        ),
        modifier = modifier.fillMaxWidth().padding(VortXTheme.spacing.edge),
    )
}

/// Settings: the same controls the iOS app exposes (DESIGN-SYSTEM.md §4 "Settings / Profiles"). The
/// VortX Account row is the PRIMARY login (the E2E account + cross-device sync, opened via
/// [onVortxAccountClick]); the Stremio row below it is real too: it reflects the live engine
/// [AuthState] and opens [AccountScreen] via
/// [onAccountClick]. The Add-ons row opens the add-on management screen via [onAddonsClick]. In
/// debug builds only, one extra row opens the design-system gallery for visual review; the boundary
/// is [BuildConfig.DEBUG], not a build variant, so it never ships in a release build.
///
/// The Playback row opens [PlaybackSettingsScreen]. It REPLACES two hardcoded rows ("Audio output / Auto"
/// and "Subtitle size / Medium") that rendered fixed strings, read no preference and had no onClick: they
/// showed a value the app was not necessarily using and could not be tapped to change it. Every value
/// shown here now comes from the store that the engines actually read.
///
/// The Sources row opens [SourcesSettingsScreen], the control surface over `SourcePreferencesStore`: the
/// ranker read those preferences on every source list, but nothing in `ui/` could write them, so the whole
/// filtering/ranking layer was stuck at its defaults.
///
/// The Library row opens [LibraryTransferScreen] (library export / import), which is this screen's analogue
/// of the Apple settings backup section (iOSSettingsView.swift:222-256). Same shape of gap as the two above:
/// `LibraryPortability` + `LibraryTransfer` were complete and had no caller anywhere in `ui/`.
@Composable
fun SettingsScreen(
    authState: AuthState,
    // The VortX account row (the E2E account + cross-device sync, VortXSyncManager): the live
    // signed-in summary, or null to hide the row when the sync manager could not be stood up
    // (@Previews, a keystore failure). The VortX account is the PRIMARY login; the [authState]
    // row below stays the engine's optional Stremio account.
    vortxAccountValue: String?,
    onVortxAccountClick: () -> Unit,
    onProfilesClick: () -> Unit,
    onAppearanceScreenClick: () -> Unit,
    onTabBarScreenClick: () -> Unit,
    onAccountClick: () -> Unit,
    onAddonsClick: () -> Unit,
    onIntegrationsClick: () -> Unit,
    onMediaServersClick: () -> Unit,
    onLiveTvClick: () -> Unit,
    onPlaybackClick: () -> Unit,
    onSourcesClick: () -> Unit,
    onMetadataKeysClick: () -> Unit,
    onPosterStyleClick: () -> Unit,
    onHomeDiscoverClick: () -> Unit,
    onDebridKeysScreenClick: () -> Unit,
    onDownloadsClick: () -> Unit,
    onLibraryClick: () -> Unit,
    onBackupClick: () -> Unit,
    onWatchStatsClick: () -> Unit,
    onWhatsNewClick: () -> Unit,
    settingsScrollState: ScrollState,
    onDiagnosticsClick: (() -> Unit)? = null,
    debridServicesFocusRequester: FocusRequester,
    modifier: Modifier = Modifier,
    onOpenGallery: (() -> Unit)? = null,
    onUsenetServersClick: (() -> Unit)? = null,
    onNzbIndexersClick: (() -> Unit)? = null,
    onImportedCollectionsClick: (() -> Unit)? = null,
    onOpenProfilePickerTools: (() -> Unit)? = null,
) {
    val accountValue = when (authState) {
        is AuthState.SignedIn -> authState.email ?: "Signed in"
        AuthState.SignedOut -> "Not signed in"
    }
    // The Playback summary reads the live persisted value rather than restating a default, so the row can
    // never disagree with the screen it opens.
    val appContext = LocalContext.current.applicationContext
    val playbackValue = AudioOutputMode.current(appContext).label
    // The Sources summary names the top-ranked source type, which is the one decision on that screen a
    // viewer is most likely to have changed. Read on every recomposition and deliberately NOT `remember`ed,
    // exactly like the Playback row above: returning from the Sources screen recomposes this, so a cached
    // value would leave the row asserting an order the viewer just changed. The store's constructor is a
    // `getSharedPreferences` call, which the framework serves from its own cache.
    val sourcesStore = SourcePreferencesStore(appContext)
    val sourcesValue = if (sourcesStore.useAddonOrder) {
        "Add-on order"
    } else {
        sourcesStore.typeOrder.firstOrNull()?.label ?: "Ranked"
    }
    // Live download count + size, recomputed when the index changes rather than sampled once, so the row tracks a
    // transfer that finishes while Settings is open.
    val downloadRecords = com.vortx.android.downloads.visibleDownloads()
    val downloadsValue = if (downloadRecords == null) {
        "Unavailable"
    } else if (downloadRecords.isEmpty()) {
        "None"
    } else {
        val count = downloadRecords.size
        "${if (count == 1) "1 title" else "$count titles"}  ·  ${DownloadStore.formattedTotalSize(downloadRecords)}"
    }
    // The active profile name (with a Kids marker), read live rather than remembered so returning from the
    // profile switcher shows the profile just picked. Falls back to "Default" before ProfileStore is up.
    val activeProfile = ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value
    val profilesValue = activeProfile?.let { if (it.isKids) "${it.name}  ·  Kids" else it.name } ?: "Default"
    val arrangement = rememberSettingsOrder(tv = false)
    val menu = SettingsMenu<@Composable (String) -> Unit>()
    fun row(
        slot: SettingsSlot,
        icon: ImageVector,
        title: String,
        value: String,
        onClick: () -> Unit,
        modifier: Modifier = Modifier,
    ) {
        menu.section(slot, title) { label -> SettingRow(icon, label, value, onClick, modifier) }
    }
    row(SettingsSlot.PROFILES, VortXIcons.profiles, stringResource(R.string.settings_order_profiles), profilesValue, onProfilesClick)
    onOpenProfilePickerTools?.let {
        row(SettingsSlot.PICKER_TOOLS, VortXIcons.profiles, stringResource(R.string.settings_order_tools), "Check a retained backup restore", it)
    }
    row(SettingsSlot.APPEARANCE, VortXIcons.settings, stringResource(R.string.settings_order_appearance), "Theme, text size", onAppearanceScreenClick)
    row(SettingsSlot.POSTERS, VortXIcons.settings, stringResource(R.string.settings_order_posters), "Card size, corners, layout", onPosterStyleClick)
    row(SettingsSlot.HOME, VortXIcons.home, stringResource(R.string.settings_order_home), "Rows, collections, spoilers", onHomeDiscoverClick)
    if (activeProfile?.isKids != true) {
        menu.section(SettingsSlot.ALERTS, stringResource(R.string.reminders_master)) { NewEpisodeAlertsRow() }
    }
    row(SettingsSlot.TABS, VortXIcons.listBullet, stringResource(R.string.settings_order_tab_bar), "Choose visible tabs", onTabBarScreenClick)
    if (vortxAccountValue != null) {
        row(SettingsSlot.ACCOUNT, VortXIcons.account, stringResource(R.string.settings_order_vortx), vortxAccountValue, onVortxAccountClick)
    }
    row(SettingsSlot.STREMIO, VortXIcons.account, "Stremio", accountValue, onAccountClick)
    row(SettingsSlot.ADDONS, VortXIcons.addon, stringResource(R.string.addons_title), "Manage", onAddonsClick)
    row(SettingsSlot.METADATA, VortXIcons.lock, stringResource(R.string.settings_order_metadata), "TMDB, MDBList, fanart", onMetadataKeysClick)
    row(SettingsSlot.INTEGRATIONS, VortXIcons.link, stringResource(R.string.settings_order_integrations), "Trakt, SIMKL", onIntegrationsClick)
    row(SettingsSlot.SERVERS, VortXIcons.mediaServer, stringResource(R.string.settings_order_servers), "Plex, Jellyfin, Emby", onMediaServersClick)
    row(SettingsSlot.LIVE, VortXIcons.playRectangle, stringResource(R.string.settings_order_live), "IPTV", onLiveTvClick)
    row(SettingsSlot.PLAYBACK, VortXIcons.audioOutput, stringResource(R.string.settings_order_playback), playbackValue, onPlaybackClick)
    row(SettingsSlot.SOURCES, VortXIcons.sources, stringResource(R.string.settings_order_sources), sourcesValue, onSourcesClick)
    onUsenetServersClick?.let {
        row(SettingsSlot.USENET, VortXIcons.mediaServer, stringResource(R.string.settings_order_usenet_servers), "Priority and fallback", it)
    }
    onNzbIndexersClick?.let {
        row(SettingsSlot.INDEXERS, VortXIcons.search, stringResource(R.string.settings_order_indexers), "NZBGeek and Newznab", it)
    }
    row(
        SettingsSlot.DEBRID, VortXIcons.lock, stringResource(R.string.tv_debrid_services_title), "API keys",
        onClick = onDebridKeysScreenClick, modifier = Modifier.focusRequester(debridServicesFocusRequester),
    )
    if (DownloadManager.CREATE_PATH_WIRED) {
        row(SettingsSlot.DOWNLOADS, VortXIcons.download, stringResource(R.string.downloads_channel_name), downloadsValue, onDownloadsClick)
    }
    row(SettingsSlot.LIBRARY, VortXIcons.library, stringResource(R.string.settings_order_library), "Watch history, export and import", onLibraryClick)
    onImportedCollectionsClick?.let {
        row(SettingsSlot.COLLECTIONS, VortXIcons.library, stringResource(R.string.xperience_title),
            stringResource(R.string.xperience_settings_detail), it)
    }
    row(SettingsSlot.BACKUP, VortXIcons.download, stringResource(R.string.settings_order_backup), "Settings to a file", onBackupClick)
    rememberWatchStatsViewer()?.let { viewer ->
        row(SettingsSlot.STATS, VortXIcons.checkmarkCircle, stringResource(R.string.settings_order_stats),
            stringResource(R.string.stats_entry), { if (viewer.current()) onWatchStatsClick() })
    }
    onDiagnosticsClick?.let {
        row(SettingsSlot.DIAGNOSTICS, VortXIcons.download, stringResource(R.string.settings_order_diagnostics),
            if (DiagnosticsLog.probeEnabled) "Logging on" else "Logging off", it)
    }
    row(SettingsSlot.ABOUT, VortXIcons.checkmarkCircle, stringResource(R.string.settings_order_news),
        if (activeProfile?.isKids == false) stringResource(R.string.update_notices_entry, BuildConfig.VERSION_NAME)
        else "VortX ${BuildConfig.VERSION_NAME}", onWhatsNewClick)
    if (BuildConfig.DEBUG && onOpenGallery != null) {
        row(SettingsSlot.GALLERY, VortXIcons.checkmarkCircle, stringResource(R.string.settings_order_gallery), "Debug", onOpenGallery)
    }
    Column(
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(settingsScrollState)
            .padding(VortXTheme.spacing.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        // The passive "update available" banner (sideloaded Android has no store channel). Renders nothing
        // when up to date or when the user dismissed this build. Tap to review the release notes.
        UpdateAvailableBanner()
        SettingsOrderControls(arrangement, menu) { label, detail, focus, open ->
            SettingRow(VortXIcons.listBullet, label, detail, open, Modifier.focusRequester(focus), stacked = true)
        }
        val viewer = LocalViewerLayout.current
        val simple = viewer?.value?.simple == true
        val showAll = if (simple) viewer.expanded else arrangement.showAll
        menu.visible(arrangement.layout, showAll, simple = simple).forEach { section ->
            key(section.slot) { section.body(section.title) }
        }
    }
}

@Composable
private fun SettingRow(
    icon: ImageVector,
    title: String,
    value: String,
    onClick: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
    stacked: Boolean = false,
) {
    val colors = VortXTheme.colors
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            // Settings is the compact touch control surface: a direct, high-contrast card edge makes
            // entries easy to scan without turning the page into a stack of floating shadows.
            .vortxGlass(
                shape = VortXShapes.card,
                fillAlpha = VortXGlass.cardFillAlpha,
                shadow = VortXGlass.Shadow.flat,
            )
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        Icon(icon, contentDescription = null, tint = colors.accent)
        if (stacked) {
            Column(Modifier.weight(1f)) {
                Text(title, style = VortXTheme.type.cardTitle)
                Text(value, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
        } else {
            Text(title, style = VortXTheme.type.cardTitle, modifier = Modifier.fillMaxWidth(0.6f))
            Text(value, style = VortXTheme.type.label.copy(color = colors.textSecondary))
        }
    }
}

/// A horizontally-scrolling row of [Chip]s, the shared shape behind every filter row in this file
/// (Discover type/catalog/genre, Library type/sort, Search recents).
@Composable
private fun ChipScrollRow(content: @Composable RowScope.() -> Unit) {
    Row(
        modifier = Modifier
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        content = content,
    )
}

@Composable
private fun LibraryTimeCard(plan: LibraryTimePlan?, item: MetaItem, content: @Composable androidx.compose.foundation.layout.BoxScope.() -> Unit) {
    if (plan == null) Box(content = content) else Column {
        Box(content = content)
        Text(finishLabel(plan.times[item.type to item.id]), style = VortXTheme.type.label,
            color = VortXTheme.colors.textSecondary)
    }
}

/// The dense poster grid shared by Discover/Library/Search (DESIGN-SYSTEM.md §4: "dense poster grid
/// (auto-fill minmax)"). [onRemove] non-null adds the Library "x" remove control per poster (§4
/// "Library": "poster grid with the remove (x) control"); [footer] renders a full-width trailing row
/// (Discover's "Load more").
@Composable
internal fun PosterGrid(
    items: List<MetaItem>,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    emptyHint: String,
    sectioned: Boolean = false,
    onRemove: ((MetaItem, com.vortx.android.integrations.TrackerLibraryChoice?) -> Unit)? = null,
    // Library and read-only grids offer only the trailer action. Catalogue grids also offer edits.
    showMenu: Boolean = false,
    // Hoisted so the shell's active-tab re-tap can scroll this grid to the top; null = the grid owns its
    // own scroll state (Library, the offline preview).
    gridState: LazyGridState? = null,
    footer: (@Composable () -> Unit)? = null,
    header: (@Composable () -> Unit)? = null,
    /** Search keeps wide artwork, facts and synopsis together instead of reusing a catalog tile. */
    cinemaSearch: Boolean = false,
    homeCatalog: Catalog? = null,
    rowLandscape: Boolean? = null,
    finishPlan: LibraryTimePlan? = null,
    onContinueDetails: ((MetaItem) -> Unit)? = null,
    onRemoveFromContinueWatching: ((MetaItem) -> Unit)? = null,
) {
    val watch = LocalHomeWatch.current
    val edits = LocalHomeRecommendations.current?.takeIf { homeCatalog?.isRecommendationRow() == true }
    if (items.isEmpty() && header == null && footer == null) {
        EmptyState(emptyHint, modifier)
        return
    }
    // Defense-in-depth against the "Load more" crash (GROUP 2a): `LazyVerticalGrid` requires unique keys.
    // The real fix dedupes
    // at the source ([com.vortx.android.engine.EngineState.parseCatalogWithFilters], where pages get
    // flattened/appended), but this grid is shared by Discover/Library/Search, so a belt-and-suspenders
    // dedupe HERE means no future caller can reintroduce this crash class either. distinctBy is a no-op
    // allocation-wise when there are no duplicates (the common case).
    val deduped = remember(items) { items.distinctBy(::searchResultItemKey) }
    val sections = remember(deduped, sectioned) {
        if (sectioned) searchResultSections(deduped) else listOf(SearchResultSection(null, deduped))
    }
    // Always remember a fallback state (unconditional Composable call); use the hoisted one when supplied.
    val ownGridState = rememberLazyGridState()
    LazyVerticalGrid(
        columns = GridCells.Adaptive(minSize = if (cinemaSearch || onContinueDetails != null) 280.dp else 112.dp),
        state = gridState ?: ownGridState,
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(VortXTheme.spacing.edge),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        if (header != null) item(span = { GridItemSpan(maxLineSpan) }) { header() }
        if (items.isEmpty() && homeCatalog?.hasNextPage != true) item(span = { GridItemSpan(maxLineSpan) }) { EmptyState(emptyHint) }
        sections.forEach { section ->
            section.kind?.let { kind ->
                item(key = searchResultSectionHeaderKey(kind), span = { GridItemSpan(maxLineSpan) }) {
                    Text(
                        text = stringResource(kind.titleResourceId),
                        style = VortXTheme.type.sectionTitle,
                        modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.sm),
                    )
                }
            }
            items(section.items, key = ::searchResultItemKey) { item ->
                LibraryTimeCard(finishPlan, item) {
                    RecommendationPoster(item, edits) {
                        val card = if (onContinueDetails != null) continueCard(item, tv = false) else null
                        PosterCard(
                            title = item.name,
                            subtitle = item.continueWatchingUnavailableMessage ?: cinemaCardFacts(item),
                            modifier = if (card != null) Modifier.semantics { contentDescription = card.accessibleName } else Modifier,
                            onClick = { if (watch.canOpen(homeCatalog) && edits?.current() != false) onItem(item) },
                            moviePlayItem = item.takeIf { card == null && (onRemove != null || homeCatalog != null) },
                            progress = item.progress,
                            watched = item.watched || homeCatalog != null && watch?.board?.dimmed(homeCatalog, item) == true,
                            menuItem = item,
                            menu = when {
                                !showMenu -> PosterCardMenu.TRAILER_ONLY
                                onContinueDetails != null -> PosterCardMenu.CONTINUE_WATCHING
                                else -> PosterCardMenu.CATALOG
                            },
                            onDetails = onContinueDetails?.let { open -> { open(item) } },
                            onRemoveFromContinueWatching = onRemoveFromContinueWatching?.let { remove -> { remove(item) } },
                            cinema = true,
                            landscape = if (cinemaSearch || card != null) true else rowLandscape,
                            showLabels = card?.options?.labels ?: true.takeIf { cinemaSearch },
                            description = card?.notes ?: item.description.takeIf { cinemaSearch },
                            art = {
                                if (homeCatalog?.id == HOME_RECENT_ID) HomeHistoryArt(item)
                                else if (item.serverTitleOnly) com.vortx.android.ui.components.DefaultPosterArt(item.name)
                                else if (card != null) ContinueShelfArt(item, card) { CinemaLandscapeArt(item, showStatus = false) }
                                else if (cinemaSearch) CinemaLandscapeArt(item)
                                else if (rowLandscape == true) CinemaLandscapeArt(item, showStatus = false)
                                else PosterArt(item.poster, item.name, id = item.id, type = item.type.id, fallbackIMDb = item.imdbRating)
                            },
                        )
                    }
                    if (onRemove != null) {
                        var removing by remember(item) { mutableStateOf(false) }
                        if (removing) com.vortx.android.ui.components.TrackerLibraryRemoval(item, { removing = false }) {
                            onRemove(item, it)
                        }
                        RemoveBadge(
                            onClick = { removing = true },
                            modifier = Modifier.align(Alignment.TopEnd).padding(6.dp),
                        )
                    }
                }
            }
        }
        if (footer != null) {
            item(span = { GridItemSpan(maxLineSpan) }) { footer() }
        }
    }
}

/// The Library grid's per-poster remove ("x") control: a small dark circular badge so it reads clearly
/// over any poster art, tapped directly (no long-press menu yet -- the full long-press poster
/// menu is a later addition per DESIGN-SYSTEM.md §4 "Collections").
@Composable
private fun RemoveBadge(onClick: () -> Unit, modifier: Modifier = Modifier) {
    Box(
        modifier = modifier
            .size(26.dp)
            .clip(CircleShape)
            .background(VortXTheme.colors.control)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            VortXIcons.delete,
            contentDescription = "Remove from Library",
            tint = Color.White,
            modifier = Modifier.size(16.dp),
        )
    }
}

/// The "Load more" control at the bottom of a Discover grid with another page available
/// (DESIGN-SYSTEM.md §4 "Discover / Search": "'Load more' (per-catalog skip)").
@Composable
private fun LoadMoreFooter(loading: Boolean, failed: Boolean, onClick: () -> Unit) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = VortXTheme.spacing.md),
        horizontalArrangement = Arrangement.Center,
    ) {
        if (loading) {
            CircularProgressIndicator(color = VortXTheme.colors.accent, modifier = Modifier.size(28.dp))
        } else {
            Chip(label = stringResource(if (failed) R.string.action_retry else R.string.discover_load_more), selected = false, onClick = onClick)
        }
    }
}

/// The shimmer loading state for a poster grid (DESIGN-SYSTEM.md §3 "skeleton shimmer for loading").
@Composable
internal fun ShimmerGrid() {
    LazyVerticalGrid(
        columns = GridCells.Adaptive(minSize = 112.dp),
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(VortXTheme.spacing.edge),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        items(List(9) { it }) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(2f / 3f)
                    .clip(VortXShapes.card)
                    .shimmer(),
            )
        }
    }
}
