package com.vortx.android.ui.tv

import androidx.compose.material.icons.filled.Storage
import androidx.compose.material.icons.filled.FilterList
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.BorderStroke
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.LocalContinueShelf
import com.vortx.android.ui.components.ContinueShelfDisplay
import com.vortx.android.ui.components.ContinueShelfSurface
import com.vortx.android.ui.components.activate
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.withFrameNanos
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import com.vortx.android.ui.search.searchResultItemKey
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.LibraryFilters
import com.vortx.android.model.LibraryResult
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LocalCardTrailerAdmission
import com.vortx.android.ui.library.FinishWithin
import com.vortx.android.ui.library.FinishWithinControls
import com.vortx.android.ui.library.finishLabel
import com.vortx.android.ui.library.LibraryGenrePolicy
import com.vortx.android.ui.library.LibrarySegment
import com.vortx.android.ui.library.LibrarySmartFilter
import com.vortx.android.ui.UiState
import com.vortx.android.ui.randompick.RandomLibraryPickHeader
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.ui.viewmodel.LibraryViewModel
import com.vortx.android.ui.viewmodel.LibraryLandingViewModel
import com.vortx.android.ui.viewmodel.LibraryLandingResult

/// TV Library: the 10-foot analogue of the phone [com.vortx.android.ui.screens.LibraryScreen] and the parity
/// twin of Apple `SourcesTV/LibraryView.swift`, driven by the SAME [LibraryViewModel]. Over the saved-title
/// poster grid it lays a living-backdrop hero that follows the focused tile, a client-side type SEGMENT bar
/// (All / Movies / Shows / Anime -- the engine has no anime type, so it is derived per title), an
/// applicable-only SMART FILTER bar (Unwatched / In Progress / Watched / Short), the engine's own sort
/// chips, and a per-poster long-press menu (Mark Watched/Unwatched, Remove from Library).
///
/// Per-profile is honored by construction: the LibraryViewModel derives its grid from the engine's
/// `ctx.library` (the ACTIVE profile's library) and re-renders live on a profile switch or an add/remove.
/// The segment/smart controls are pure client refinements over the already-loaded set (no extra round-trip),
/// exactly as tvOS segments the whole library client-side.
@Composable
fun TvLibraryScreen(
    viewModel: LibraryViewModel,
    landingViewModel: LibraryLandingViewModel,
    onItem: (MetaItem) -> Unit,
    onDownloads: () -> Unit,
    onWatchlist: () -> Unit,
    onPreviouslyWatched: () -> Unit,
    modifier: Modifier = Modifier,
    entryFocusRequesters: Map<TvLibraryRoute, FocusRequester> = emptyMap(),
    onSmartCollections: (() -> Unit)? = null,
    onNetworkShares: (() -> Unit)? = null,
    onRandomPlay: (MetaItem, () -> Boolean) -> Unit = { item, _ -> onItem(item) },
    pickerActive: Boolean = true,
    onLocalResume: (MetaItem) -> Unit = onItem,
    onMixPlay: ((com.vortx.android.ui.library.SeriesMixLaunch) -> Boolean)? = null,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val landingState by landingViewModel.state.collectAsStateWithLifecycle()
    val randomPick by viewModel.randomPickState.collectAsStateWithLifecycle()
    val genreScope by viewModel.genreScope.collectAsStateWithLifecycle()
    val returning = remember(viewModel, genreScope) {
        viewModel.tvReturnFocus?.takeIf { it.owner == genreScope.second && it.current() }
    }
    var restore by remember(viewModel, genreScope) { mutableStateOf(returning) }
    var genreChoice by remember(viewModel, genreScope) { mutableStateOf(returning?.genre ?: LibraryGenrePolicy.Choice.All) }
    var segment by remember(viewModel, genreScope) { mutableStateOf(returning?.segment ?: LibrarySegment.ALL) }
    var smartSelected by remember(viewModel, genreScope) { mutableStateOf(returning?.filters.orEmpty()) }
    var finish by remember(viewModel, genreScope) { mutableStateOf(returning?.finish ?: FinishWithin.OFF) }
    val pickerIsActive by rememberUpdatedState(pickerActive)
    DisposableEffect(viewModel, pickerActive) {
        if (!pickerActive) viewModel.clearRandomPick()
        onDispose { viewModel.clearRandomPick() }
    }
    val randomPickHeader: @Composable () -> Unit = {
        RandomLibraryPickHeader(
            state = randomPick,
            finishActive = finish != FinishWithin.OFF,
            onPick = { filter -> if (pickerIsActive) viewModel.pickRandom(filter) },
            onOpen = {
                if (pickerIsActive) viewModel.randomPickForAction { item -> if (pickerIsActive) onItem(item) }
            },
            onPlay = {
                if (pickerIsActive) {
                    val gesture = captureProviderGesture()
                    viewModel.randomPickForAction { item -> if (pickerIsActive) onRandomPlay(item, gesture) }
                }
            },
            modifier = Modifier.fillMaxWidth(),
            tv = true,
        )
    }

    Column(modifier = modifier.fillMaxSize()) {
        if (state !is UiState.Success) {
            TvLibraryEntries(onDownloads, onWatchlist, onPreviouslyWatched, entryFocusRequesters, onSmartCollections, onNetworkShares)
            if (pickerActive) com.vortx.android.ui.library.VideoShelfButton(tv = true)
            randomPickHeader()
        }
        when (val s = state) {
            is UiState.Loading -> TvLoading()
            is UiState.Error -> TvError(s.message, onRetry = viewModel::retry)
            is UiState.Success -> com.vortx.android.ui.components.LibraryMoviePlays(s.data.owner, genreScope.second) { TvLibraryContent(
                result = s.data,
                genreChoice = genreChoice,
                onSelectGenre = { genreChoice = it },
                filterScope = genreScope,
                segment = segment,
                onSelectSegment = { segment = it },
                smartSelected = smartSelected,
                finish = finish,
                onFinish = { choice ->
                    if (pickerIsActive && choice != finish) {
                        viewModel.clearRandomPick()
                        finish = choice
                    }
                },
                onToggleSmart = { smartSelected = LibrarySmartFilter.toggle(smartSelected, it) },
                onItem = onItem,
                onSelectSort = viewModel::load,
                active = pickerActive,
                restore = restore,
                onRestore = { focus ->
                    viewModel.finishTvFocus(focus)
                    if (restore === focus) restore = null
                },
                onRemember = { focus, item, open, mark, choice ->
                    if (pickerIsActive) viewModel.rememberTvCard(focus, item, open, mark, choice) { restore = it }
                },
                landingState = landingState,
                landingCurrent = { published -> pickerIsActive && landingViewModel.state.value === published },
                onRetryLanding = landingViewModel::retry,
                onLocalResume = { owner, item, shelf ->
                    landingViewModel.localContinueWatchingResume(owner, item)?.let {
                        shelf.activate(it, true, onLocalResume, onItem)
                    }
                },
                onContinueDetails = { owner, item ->
                    landingViewModel.localContinueWatchingResume(owner, item)?.let(onItem)
                },
                onRemoveContinueWatching = { owner, item ->
                    if (landingViewModel.localContinueWatchingResume(owner, item) != null) {
                        landingViewModel.removeFromContinueWatching(item)
                    }
                },
                onDownloads = onDownloads,
                onWatchlist = onWatchlist,
                onPreviouslyWatched = onPreviouslyWatched,
                onSmartCollections = onSmartCollections,
                entryFocusRequesters = entryFocusRequesters,
                onNetworkShares = onNetworkShares,
                randomPickHeader = {
                    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                        if (pickerActive) com.vortx.android.ui.library.VideoShelfButton(tv = true)
                        if (pickerActive) com.vortx.android.ui.library.SeriesMixButton(s.data.owner, onMixPlay, tv = true)
                        randomPickHeader()
                    }
                },
            ) }
        }
    }
}

@Composable
private fun TvLibraryContent(
    result: LibraryResult,
    genreChoice: LibraryGenrePolicy.Choice,
    onSelectGenre: (LibraryGenrePolicy.Choice) -> Unit,
    filterScope: Pair<String?, com.vortx.android.data.ContinueWatchingOwner?>,
    segment: LibrarySegment,
    onSelectSegment: (LibrarySegment) -> Unit,
    smartSelected: Set<LibrarySmartFilter>,
    finish: FinishWithin,
    onFinish: (FinishWithin) -> Unit,
    onToggleSmart: (LibrarySmartFilter) -> Unit,
    onItem: (MetaItem) -> Unit,
    onSelectSort: (String) -> Unit,
    active: Boolean,
    restore: TvLibraryFocus?,
    onRestore: (TvLibraryFocus) -> Unit,
    onRemember: (TvLibraryFocus, MetaItem, (() -> Unit)?, Boolean?, com.vortx.android.integrations.TrackerLibraryChoice?) -> Unit,
    landingState: UiState<LibraryLandingResult>,
    landingCurrent: (UiState<LibraryLandingResult>) -> Boolean,
    onRetryLanding: () -> Unit,
    onLocalResume: (com.vortx.android.data.ContinueWatchingOwner, MetaItem, ContinueShelfDisplay?) -> Unit,
    onContinueDetails: (com.vortx.android.data.ContinueWatchingOwner, MetaItem) -> Unit,
    onRemoveContinueWatching: (com.vortx.android.data.ContinueWatchingOwner, MetaItem) -> Unit,
    onDownloads: () -> Unit,
    onWatchlist: () -> Unit,
    onPreviouslyWatched: () -> Unit,
    entryFocusRequesters: Map<TvLibraryRoute, FocusRequester>,
    randomPickHeader: @Composable () -> Unit,
    onSmartCollections: (() -> Unit)? = null,
    onNetworkShares: (() -> Unit)? = null,
) {
    val allItems = result.items

    // Client-side type segmentation (adds the Anime bucket the engine cannot express) + smart filters, both
    // pure refinements over the loaded set -- see TvLibrarySmartFilters.kt.
    val segments = remember(allItems) { LibrarySegment.availableSegments(allItems) }
    val activeSegment = segment.effective(allItems)
    val afterSegment = remember(allItems, activeSegment) { activeSegment.filter(allItems) }

    val genreChoices = remember(afterSegment, genreChoice) { LibraryGenrePolicy.choices(afterSegment, genreChoice) }
    val applicableFilters = remember(afterSegment) { LibrarySmartFilter.applicable(afterSegment) }
    // Only keep selected filters that still partition the current set, so a filter left over from another
    // segment can never blank the grid.
    val activeFilters = smartSelected intersect applicableFilters.toSet()
    val refined = remember(afterSegment, genreChoice, activeFilters) {
        LibraryGenrePolicy.refine(afterSegment, genreChoice, activeFilters)
    }
    val times = result.takeIf { finish != FinishWithin.OFF && it.owner == filterScope.second }
        ?.finishTimes?.current().orEmpty()
    val plan = remember(refined, finish, times) { finish.library(refined, times) }
    val shown = plan.items

    val previewFocus = remember(filterScope, result.owner) { TvPreviewFocus() }
    var focusedItem by remember(filterScope) { mutableStateOf<MetaItem?>(null) }
    val heroItem = focusedItem?.let { focused -> shown.firstOrNull { it.id == focused.id && it.type == focused.type } }
        ?: shown.firstOrNull()
    val enriched = rememberEnrichedHeroItem(heroItem)
    val heroHeight = (LocalConfiguration.current.screenHeightDp * 0.44f).dp.coerceIn(240.dp, 400.dp)

    val gridState = rememberLazyGridState()
    val keys = remember(shown) { shown.map(::searchResultItemKey).distinct() }
    val target = remember(restore, keys, result.owner) { restore?.target(result.owner, keys) }
    val requester = remember(restore, target) { FocusRequester() }
    fun rememberTvCard(item: MetaItem, open: (() -> Unit)? = null, mark: Boolean? = null,
                       choice: com.vortx.android.integrations.TrackerLibraryChoice? = null) {
        val owner = result.owner ?: return
        val key = searchResultItemKey(item)
        val y = gridState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }?.offset?.y ?: 0
        onRemember(TvLibraryFocus(owner, keys, key, y, genreChoice, segment, smartSelected, finish), item, open, mark, choice)
    }
    LaunchedEffect(restore, keys, active, landingState, filterScope) {
        if (!active || restore == null) return@LaunchedEffect
        if (target != null && restore.current()) {
            withFrameNanos { }
            // Header spans vary with the resume rail. Use the measured grid rather than a fixed row count.
            val index = gridState.layoutInfo.totalItemsCount - keys.size + keys.indexOf(target)
            if (index >= 0 && restore.current()) gridState.scrollToItem(index, -restore.offset)
            withFrameNanos { }
            if (restore.current() && gridState.layoutInfo.visibleItemsInfo.any { it.key == target }) {
                runCatching { requester.requestFocus() }
            }
        }
        onRestore(restore)
    }

    // One vertical owner lets the landing entries, resume rail, living hero and saved grid remain reachable
    // on shorter TV viewports. The saved-title hero and controls are retained as full-width grid sections.
    TvBrowseGrid(
        gridState = gridState,
        items = shown,
        emptyHint = stringResource(com.vortx.android.R.string.library_no_matches),
        modifier = Modifier.fillMaxSize(),
        header = {
            item(key = "library-entries", span = { GridItemSpan(maxLineSpan) }) {
                TvLibraryEntries(onDownloads, onWatchlist, onPreviouslyWatched, entryFocusRequesters, onSmartCollections, onNetworkShares)
            }
            when (val landing = landingState) {
                is UiState.Loading -> Unit
                is UiState.Error -> item(key = "library-landing-error", span = { GridItemSpan(maxLineSpan) }) {
                    TvError(landing.message, onRetryLanding)
                }
                is UiState.Success -> if (landing.data.continueWatching.isNotEmpty()) {
                    item(key = "library-continue-watching", span = { GridItemSpan(maxLineSpan) }) {
                        CompositionLocalProvider(LocalCardTrailerAdmission provides { _, owner -> owner == landing.data.owner }) {
                            val row = com.vortx.android.model.Catalog("continue", "Continue Watching", landing.data.continueWatching)
                            ContinueShelfSurface(landing.data.owner, listOf(row), current = { landingCurrent(landing) }) { rows ->
                                val shelf = LocalContinueShelf.current
                                TvContinueWatchingRail(
                                    rows.single().items,
                                    { item -> if (landingCurrent(landing)) onLocalResume(landing.data.owner, item, shelf) },
                                    { item -> if (landingCurrent(landing)) onRemoveContinueWatching(landing.data.owner, item) },
                                    { item -> if (landingCurrent(landing)) onContinueDetails(landing.data.owner, item) },
                                )
                            }
                        }
                    }
                }
            }
            if (heroItem != null) item(key = "library-hero", span = { GridItemSpan(maxLineSpan) }) {
                val visible by remember(gridState) {
                    androidx.compose.runtime.derivedStateOf {
                        val layout = gridState.layoutInfo
                        val hero = layout.visibleItemsInfo.firstOrNull { it.key == "library-hero" }
                        !gridState.isScrollInProgress && hero != null && com.vortx.android.ui.home.PhoneHeroPolicy.trailerVisible(
                            hero.offset.y, hero.size.height, layout.viewportStartOffset, layout.viewportEndOffset,
                        )
                    }
                }
                TvAmbientHero(enriched, modifier = Modifier.fillMaxWidth().height(heroHeight),
                    previewFocus = previewFocus, trailerVisible = active && visible)
            }
            item(key = "library-controls", span = { GridItemSpan(maxLineSpan) }) {
                TvLibraryControls(
                    filters = result.filters,
                    segments = segments,
                    activeSegment = activeSegment,
                    onSelectSegment = onSelectSegment,
                    genreChoices = genreChoices,
                    genreChoice = genreChoice,
                    onSelectGenre = onSelectGenre,
                    applicableFilters = applicableFilters,
                    selectedFilters = activeFilters,
                    onToggleFilter = onToggleSmart,
                    onSelectSort = onSelectSort,
                )
            }
            if (allItems.isNotEmpty() || finish != FinishWithin.OFF) {
                item(key = "library-finish", span = { GridItemSpan(maxLineSpan) }) {
                    FinishWithinControls(finish, plan.matching, plan.unknown, tv = true,
                        modifier = Modifier.padding(horizontal = TvDimens.edge), onSelect = onFinish)
                }
            }
            item(key = "library-random-pick", span = { GridItemSpan(maxLineSpan) }) {
                randomPickHeader()
            }
            if (shown.isEmpty()) item(key = "library-empty", span = { GridItemSpan(maxLineSpan) }) {
                Text(
                    stringResource(if (allItems.isEmpty()) com.vortx.android.R.string.library_empty else com.vortx.android.R.string.library_no_matches),
                    style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                )
            }
        },
    ) { item ->
        TvLibraryPosterCard(
            item = item,
            modifier = Modifier.previewFocus(previewFocus, item),
            focusRequester = requester.takeIf { searchResultItemKey(item) == target },
            timeLabel = if (finish == FinishWithin.OFF) null else finishLabel(plan.times[item.type to item.id]),
            onClick = { rememberTvCard(item, open = { onItem(item) }) },
            onFocused = { focusedItem = item },
            onRemove = { rememberTvCard(item, choice = it) },
            onMarkWatched = { isWatched -> rememberTvCard(item, mark = isWatched) },
        )
    }
}

@Composable
private fun TvLibraryEntries(
    onDownloads: () -> Unit,
    onWatchlist: () -> Unit,
    onHistory: () -> Unit,
    focusRequesters: Map<TvLibraryRoute, FocusRequester>,
    onSmartCollections: (() -> Unit)? = null,
    onNetworkShares: (() -> Unit)? = null,
) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        fun focusModifier(route: TvLibraryRoute): Modifier = focusRequesters[route]?.let { Modifier.focusRequester(it) } ?: Modifier
        TvLibraryEntry("Downloads", "Offline", VortXIcons.download, onDownloads, Modifier.weight(1f).then(focusModifier(TvLibraryRoute.DOWNLOADS)))
        TvLibraryEntry("Watchlist", "Plan to watch", VortXIcons.starFill, onWatchlist, Modifier.weight(1f).then(focusModifier(TvLibraryRoute.WATCHLIST)))
        TvLibraryEntry("History", "Previously watched", VortXIcons.clock, onHistory, Modifier.weight(1f).then(focusModifier(TvLibraryRoute.HISTORY)))
        onSmartCollections?.let {
            TvLibraryEntry(androidx.compose.ui.res.stringResource(com.vortx.android.R.string.smart_collections_title),
                androidx.compose.ui.res.stringResource(com.vortx.android.R.string.smart_collections_library_subtitle),
                androidx.compose.material.icons.Icons.Filled.FilterList, it,
                Modifier.weight(1f).then(focusModifier(TvLibraryRoute.SMART_COLLECTIONS)))
        }
        onNetworkShares?.let {
            TvLibraryEntry("Network shares", "NAS and computers", androidx.compose.material.icons.Icons.Filled.Storage, it,
                Modifier.weight(1f).then(focusModifier(TvLibraryRoute.NETWORK_SHARES)))
        }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvLibraryEntry(title: String, subtitle: String, icon: ImageVector, onClick: () -> Unit, modifier: Modifier) {
    val colors = VortXTheme.colors
    Surface(
        onClick = onClick,
        modifier = modifier,
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.card),
        colors = ClickableSurfaceDefaults.colors(containerColor = colors.control, focusedContainerColor = colors.control, disabledContainerColor = colors.control),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.025f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, colors.hairline), shape = VortXShapes.card),
            focusedBorder = Border(BorderStroke(TvDimens.focusBorder, colors.accentBright), shape = VortXShapes.card),
        ),
    ) {
        Row(modifier = Modifier.padding(VortXTheme.spacing.md), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            Icon(icon, contentDescription = null, tint = colors.accentBright)
            Column {
                Text(title, style = VortXTheme.type.cardTitle)
                Text(subtitle, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
        }
    }
}

/// The Library control stack: the engine sort chips over the client SEGMENT bar over the applicable SMART
/// FILTER bar. The engine's own type chips are intentionally dropped in favor of the client segment bar,
/// which covers the same movie/series split AND adds Anime (mirrors Apple's `LibrarySegment` bar). Sort
/// re-dispatches the engine's own `requestJson` verbatim.
@Composable
private fun TvLibraryControls(
    filters: LibraryFilters,
    segments: List<LibrarySegment>,
    activeSegment: LibrarySegment,
    onSelectSegment: (LibrarySegment) -> Unit,
    genreChoices: List<LibraryGenrePolicy.Choice>,
    genreChoice: LibraryGenrePolicy.Choice,
    onSelectGenre: (LibraryGenrePolicy.Choice) -> Unit,
    applicableFilters: List<LibrarySmartFilter>,
    selectedFilters: Set<LibrarySmartFilter>,
    onToggleFilter: (LibrarySmartFilter) -> Unit,
    onSelectSort: (String) -> Unit,
) {
    Column(
        modifier = Modifier.padding(top = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        if (filters.sorts.isNotEmpty()) {
            TvChipRow(
                filters.sorts.map { TvChipModel(it.label, it.selected, it.requestJson) },
                onChipClick = { onSelectSort(it.value) },
            )
        }
        if (segments.isNotEmpty()) {
            TvChipRow(
                segments.map {
                    TvChipModel(stringResource(it.titleResource), it == activeSegment, it.name)
                },
                onChipClick = { chip ->
                    segments.firstOrNull { it.name == chip.value }?.let(onSelectSegment)
                },
            )
        }
        LazyRow(
            contentPadding = PaddingValues(horizontal = TvDimens.edge),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            items(genreChoices, key = { it.id }) { choice ->
                val label = when (choice) {
                    LibraryGenrePolicy.Choice.All -> stringResource(com.vortx.android.R.string.library_genre_all)
                    LibraryGenrePolicy.Choice.Unknown -> stringResource(com.vortx.android.R.string.library_genre_unknown)
                    else -> choice.name
                }
                TvFilterChip(label, choice == genreChoice, onClick = { onSelectGenre(choice) })
            }
        }
        if (applicableFilters.isNotEmpty()) {
            TvChipRow(
                applicableFilters.map {
                    TvChipModel(stringResource(it.titleResource), it in selectedFilters, it.name)
                },
                onChipClick = { chip ->
                    applicableFilters.firstOrNull { it.name == chip.value }?.let(onToggleFilter)
                },
            )
        }
    }
}
