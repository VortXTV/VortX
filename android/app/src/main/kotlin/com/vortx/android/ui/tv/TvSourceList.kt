package com.vortx.android.ui.tv

import androidx.compose.ui.semantics.heading
import com.vortx.android.ui.badges.SourceBadgeChooser
import com.vortx.android.ui.badges.SourceBadgeList
import com.vortx.android.ui.badges.LocalBadgeArt
import com.vortx.android.ui.badges.SourceBadge
import com.vortx.android.ui.badges.PresentedSourceBadge
import com.vortx.android.ui.badges.arranged
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.withFrameNanos
import com.vortx.android.ui.components.sourceAuthoredText
import com.vortx.android.ui.components.TorBoxWaitRows
import com.vortx.android.ui.components.rememberTorBoxWaitWords
import com.vortx.android.ui.components.torBoxWaitIcon
import com.vortx.android.ui.components.torBoxWaitTint
import com.vortx.android.debrid.TorBoxUsenetWaitPresentation
import com.vortx.android.debrid.TorBoxWaitAction
import com.vortx.android.debrid.TorBoxWaitRow
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.ui.displayLabel
import com.vortx.android.usenet.RepairOptIn
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.onClick
import com.vortx.android.ui.components.sourceRowSpokenLabel
import com.vortx.android.ui.components.sourceRowSpokenRelease
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.R
import com.vortx.android.sources.SourceQuickFilterMemory
import com.vortx.android.sources.SourceQuickFilters
import com.vortx.android.sources.SourceSearchQuery
import com.vortx.android.sources.SourceSortPolicy
import com.vortx.android.sources.sortedSources
import com.vortx.android.sources.AnimeReleaseAccess
import com.vortx.android.sources.AnimeReleaseMatches
import com.vortx.android.sources.SourcePressKey
import com.vortx.android.sources.ShortlistPick
import com.vortx.android.ui.components.PlayedTracks
import com.vortx.android.ui.components.SourceShortlistButton
import com.vortx.android.ui.components.rememberShortlistProfile
import com.vortx.android.ui.components.withShortlistCost
import com.vortx.android.sources.ShortlistSettings
import com.vortx.android.ui.components.AnimeReleasePicker
import com.vortx.android.ui.components.rememberAnimeOrder
import com.vortx.android.ui.components.rememberAnimeReleasePicker
import com.vortx.android.ui.components.SourceQuickFilterControls
import com.vortx.android.ui.components.rememberManualBest
import com.vortx.android.ui.components.rememberSourceFilterSession
import com.vortx.android.ui.components.NzbSortChip
import com.vortx.android.ui.components.hasDirectNzb
import com.vortx.android.ui.components.readyForPlayback
import com.vortx.android.nzb.NzbOrder
import com.vortx.android.ui.components.SourceGuidePresentation
import com.vortx.android.ui.components.rememberSourceGuide
import com.vortx.android.ui.components.serverCopyGroups
import com.vortx.android.ui.components.SourceMenuTarget
import com.vortx.android.ui.components.rememberLibrarySourceFilter
import com.vortx.android.ui.components.SourceSearchField
import com.vortx.android.ui.components.rememberSourceCountRevision
import androidx.compose.ui.res.stringResource
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferences
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePinStore
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxMenuChoice
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.artworkDetail
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.sourceNotice
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.detailAudioLanguageOptions
import com.vortx.android.usenet.UsenetReleaseMemory

/// The 10-foot source-list DEPTH for the TV Detail page, the couch analogue of the phone
/// [com.vortx.android.ui.screens.DetailScreen] `SourcesSection` and the mirror of Apple
/// `app/SourcesTV/DetailView.swift`'s `CoreStreamList`. It renders OVER the SAME [DetailViewModel] the phone
/// drives: the ranked/assembled [DetailViewModel.streams], the visit's chosen order,
/// the effective pin ([DetailViewModel.pinUi] / [DetailViewModel.pinSource]
/// / [DetailViewModel.unpinSource]), the two-level Quality tiers via [StreamRanking.tiers] /
/// [StreamRanking.variantOptions], and the offline [DetailViewModel.download] -- never a second copy of any of
/// that. This replaces the earlier flat `flatMap` list with add-on grouping, sort, a per-add-on filter, a
/// pin-to-top long-press menu, a quality-tier picker, and Watch-Now prominence, all D-pad-focusable as ONE
/// focus section.
///
/// Everything below the header is one vertically-scrolling [LazyColumn], so the whole source column is a
/// single focus section the D-pad walks top-to-bottom; the "Show more" window (Apple's `windowedPlan`) caps
/// how many rows are built at once so a title returning thousands of sources never instantiates them all.
@Composable
internal fun TvSourceList(
    streamsState: UiState<List<StreamGroup>>,
    onFilterServerCopies: () -> Boolean,
    releases: UsenetReleaseMemory.Snapshot,
    quickFilterScope: Any,
    currentCacheRevision: Long,
    best: StreamSource?,
    resolving: Boolean,
    failure: String?,
    downloadNotice: String?,
    sort: String,
    onSortChange: (String) -> Unit,
    audioLanguageHint: String?,
    onAudioLanguageHintChange: (String?) -> Unit,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
    playbackPending: Boolean = false,
    /** TorBox waits by release key; each shows under its source row. */
    torBoxWaits: TorBoxWaitRows = TorBoxWaitRows.NONE,
    libraryModel: DetailViewModel? = null,
    onLibraryCheck: () -> Boolean = { false },
    playedTracks: PlayedTracks? = null,
    onShortlistPlay: ((ShortlistPick) -> Unit)? = null,
    torrentLabel: (StreamSource) -> String? = { null },
    animeAccess: AnimeReleaseAccess? = null,
) = CompositionLocalProvider(LocalTorBoxWaitRows provides torBoxWaits, LocalTorrentLabel provides torrentLabel) {
    when (val s = streamsState) {
        is UiState.Loading -> Text(
            text = "Finding sources…",
            style = VortXTheme.type.sectionTitle.copy(color = VortXTheme.colors.textSecondary),
        )
        is UiState.Error -> Text(
            text = s.message,
            style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger),
        )
        is UiState.Success -> SourceBadgeList(tv = true, playbackPending = playbackPending) {
            TvSourceListContent(
                groups = s.data,
                onFilterServerCopies = onFilterServerCopies,
                libraryModel = libraryModel,
                onLibraryCheck = onLibraryCheck,
                playedTracks = playedTracks,
                onShortlistPlay = onShortlistPlay,
                anime = rememberAnimeReleasePicker(animeAccess, s.data),
                releases = releases,
                quickFilterScope = quickFilterScope,
                currentCacheRevision = currentCacheRevision,
                best = best?.takeIf { top -> !top.isMediaServer || s.data.any { top in it.streams } },
                resolving = resolving,
                failure = failure,
                downloadNotice = downloadNotice,
                sort = sort,
                onSortChange = onSortChange,
                audioLanguageHint = audioLanguageHint,
                onAudioLanguageHintChange = onAudioLanguageHintChange,
                pin = pin,
                entryNoun = entryNoun,
                onPlay = onPlay,
                onPlayWithEngine = onPlayWithEngine,
                onDownload = onDownload,
                onPin = onPin,
                onUnpin = onUnpin,
            )
        }
    }
}

/// Fixed remote controls and add-on jump tabs above one ordered, bounded source list.
@Composable
private fun TvSourceListContent(
    groups: List<StreamGroup>,
    onFilterServerCopies: () -> Boolean,
    libraryModel: DetailViewModel?,
    onLibraryCheck: () -> Boolean,
    playedTracks: PlayedTracks?,
    onShortlistPlay: ((ShortlistPick) -> Unit)?,
    anime: AnimeReleasePicker?,
    releases: UsenetReleaseMemory.Snapshot,
    quickFilterScope: Any,
    currentCacheRevision: Long,
    best: StreamSource?,
    resolving: Boolean,
    failure: String?,
    downloadNotice: String?,
    sort: String,
    onSortChange: (String) -> Unit,
    audioLanguageHint: String?,
    onAudioLanguageHintChange: (String?) -> Unit,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
) {
    val colors = VortXTheme.colors
    // Section jumps, folding and the render window belong only to this title's remote presentation. With
    // Remember filters on, a new title or episode opens with this profile's last chips; the search starts empty.
    val appContext = LocalContext.current.applicationContext
    val quickFilterMemory = remember(appContext) { SourceQuickFilterMemory(appContext) }
    var nzbOrder by remember(quickFilterScope) { mutableStateOf(NzbOrder.ORIGINAL) }
    var quickFilters by remember(quickFilterScope) { mutableStateOf(quickFilterMemory.restored()) }
    val facetIndex = rememberSourceFilterSession(quickFilterScope, groups, currentCacheRevision)
    val guide = rememberSourceGuide(quickFilterScope, groups, libraryModel?.manualSourcePreferences() ?: StreamRanking.reading(),
        currentCacheRevision, libraryModel?.sourceObservations)
    val result = facetIndex.matchingGroups(quickFilters, currentCacheRevision).let { guide.matching(it) }
    val matches = result.orEmpty()
    var serverOnly by remember(quickFilterScope) { mutableStateOf(false) }
    val copies = remember(facetIndex, matches) { serverCopyGroups(matches) }
    val serverCount = copies.sumOf { it.streams.size }
    val listed = if (serverOnly) copies else result
    val library = if (serverOnly) null else key(facetIndex) {
        rememberLibrarySourceFilter(libraryModel, listed, currentCacheRevision, resolving)
    }
    val displayed = if (listed == null) emptyList() else library?.filter?.displayed(listed) ?: listed
    // Sorting owns no filter state. Keep the library check mounted while Best scores the feed.
    val ranked = if (sort == "best") rememberManualBest(quickFilterScope, groups,
        libraryModel?.manualSourcePreferences() ?: StreamRanking.reading(), pin.resolved, releases) else groups
    val facetGroups = remember(sort, displayed, groups, ranked) {
        when {
            sort == "addon" -> SourceSortPolicy.addonGroups(displayed, groups)
            ranked !== groups -> SourceSortPolicy.bestGroups(displayed, ranked)
            else -> displayed
        }
    }
    val facetCount = facetGroups.sumOf { it.streams.size }
    // Sorting, quality, audio, pinning, download and playback keep their existing shared owners.
    var jumpGroupKey by remember { mutableStateOf<String?>(null) }
    var jumpRevision by remember { mutableStateOf(0) }
    var focusRevision by remember { mutableStateOf(0L) }
    var jumpLease by remember { mutableStateOf<TvSourceJumpLease?>(null) }
    val allCollapsed = remember { mutableStateOf(emptySet<String>()) }
    val serverCollapsed = remember(quickFilterScope) { mutableStateOf(emptySet<String>()) }
    var collapsed by if (serverOnly) serverCollapsed else allCollapsed
    var renderLimit by remember(quickFilterScope, quickFilters, serverOnly, library?.filter?.isFiltering) {
        mutableStateOf(TV_SOURCE_WINDOW_INITIAL)
    }
    var pinMenuFor by remember(quickFilterScope, listed, library, library?.filter?.isFiltering) {
        mutableStateOf<SourceMenuTarget<String>?>(null)
    }
    var qualityOpen by remember { mutableStateOf(false) }
    var qualityTier by remember { mutableStateOf<String?>(null) }
    val listState = rememberLazyListState()
    val searchFocus = remember { FocusRequester() }
    val scrollScope = rememberCoroutineScope()
    val backToTop by remember(listState) {
        androidx.compose.runtime.derivedStateOf { listState.firstVisibleItemIndex > 1 }
    }
    fun returnToControls() {
        jumpLease = null
        runCatching { searchFocus.requestFocus() }
        scrollScope.launch { listState.scrollToItem(0) }
    }
    // Compact source rows (Sources settings, Display), read live like the phone list so returning from
    // Settings shows the new density at once.
    val displayPrefs = SourcePreferencesStore(LocalContext.current.applicationContext)
    val shortlist = rememberShortlistProfile(libraryModel, playedTracks)
    val format = shortlist?.settings
    val compactRows = displayPrefs.compactStreamLabels || format?.compact == true
    val groupKeys = tvSourceGroupKeys(facetGroups)
    val groupFocus = remember(groupKeys) { groupKeys.associateWith { FocusRequester() } }
    fun acceptFocus() { focusRevision++ }
    // A new search shows the list from its top, like a chip change: no stale jump or open pin menu survives it.
    fun changeSearch(search: SourceSearchQuery) {
        quickFilters = quickFilters.copy(search = search)
        pinMenuFor = null
        renderLimit = TV_SOURCE_WINDOW_INITIAL
        jumpLease = null
        jumpGroupKey = null
        jumpRevision++
    }
    fun requestJump(key: String?) {
        if (key != null) collapsed = collapsed - key
        jumpGroupKey = key
        jumpRevision++
        jumpLease = TvSourceJumpLease(key, jumpRevision, focusRevision)
    }

    val total = groups.sumOf { it.streams.size }

    if (total == 0) {
        // Done, nothing playable (Apple's "No sources found" state). The add-on groups resolved but carried no
        // playable stream, so this is a calm explanation rather than a blank pane.
        Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            Text(text = "No sources found", style = VortXTheme.type.sectionTitle)
            Text(
                text = "None of your add-ons returned a playable source for this title.",
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
        }
        return
    }

    val reading = StreamRanking.reading()
    val useAddonOrder = displayPrefs.useAddonOrder || reading.useAddonOrder
    val animeOrder = rememberAnimeOrder(anime, pinMenuFor != null)
    // A late section jump adds at most one 40-row window to the normal global render budget.
    val waits = LocalTorBoxWaitRows.current
    val window = tvSourceWindow(facetGroups, collapsed, renderLimit, jumpGroupKey) { rows ->
        val sorted = tvSortedStreamsInGroup(rows, sort)
        val ordered = animeOrder?.order(sorted, sort, pin.resolved != null, useAddonOrder) ?: sorted
        nzbOrder.arrange(library?.filter?.promote(ordered) ?: ordered, releases, waits::readyForPlayback)
    }
    val items = if (serverOnly || guide.compatibleOnly) window.filterNot { it is TvSourceItem.Header && it.count == 0 } else window
    val shownRows = items.count { it is TvSourceItem.Row }
    val firstRow = items.firstOrNull { it is TvSourceItem.Row } as? TvSourceItem.Row
    val countRevision = rememberSourceCountRevision(currentCacheRevision)
    val preview = remember(firstRow, reading, countRevision) { firstRow?.let { it to StreamRanking.badgeFacts(it.source, reading) } }
    SourceBadgeChooser(hasRows = shownRows > 0, resolving = resolving, previewFacts = preview?.second)
    val expandableTotal = facetGroups.mapIndexed { index, group ->
        if (groupKeys[index] in collapsed) 0 else group.streams.size
    }.sum()
    val prefixCount = 1 + (if (!serverOnly && best != null) 1 else 0) + (if (failure != null) 1 else 0) + (if (downloadNotice != null) 1 else 0)
    LaunchedEffect(jumpRevision, groupKeys) {
        val lease = jumpLease ?: return@LaunchedEffect
        if (!lease.stillOwns(jumpRevision, focusRevision, groupKeys)) return@LaunchedEffect
        val key = lease.groupKey
        if (key == null) {
            listState.scrollToItem(0)
        } else {
            val index = tvSourceSectionIndex(items, key) ?: return@LaunchedEffect
            listState.scrollToItem(prefixCount + index)
            withFrameNanos { }
            if (!lease.stillOwns(jumpRevision, focusRevision, groupKeys)) return@LaunchedEffect
            runCatching { groupFocus[key]?.requestFocus() }
        }
    }

    Column(modifier = Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        // Search first, on its own row: center opens the TV keyboard (its microphone takes voice), and Down
        // leads straight to the sort and filter chips. Clear search is its own focusable chip.
        Row(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.onFocusChanged { if (it.hasFocus) acceptFocus() },
        ) {
            SourceSearchField(
                query = quickFilters.search,
                showExplanations = guide.showExplanations,
                onChange = ::changeSearch,
                clearIcon = false,
                modifier = Modifier.weight(1f).focusRequester(searchFocus),
            )
            if (backToTop) TvFilterChip("Back to top", selected = false, onClick = ::returnToControls)
            if (quickFilters.search.text.isNotEmpty()) {
                TvFilterChip(
                    label = stringResource(R.string.source_search_clear),
                    selected = false,
                    onClick = { changeSearch(SourceSearchQuery.EMPTY) },
                )
            }
        }
        // Keep the shortcut in view even when a late server result arrives after the sort row has focus.
        Row(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (serverOnly || serverCount > 0) {
                TvFilterChip(
                    label = if (serverOnly) "Show all matches" else "Server copies · $serverCount",
                    selected = serverOnly,
                    modifier = Modifier.onFocusChanged { if (it.isFocused) acceptFocus() },
                    onClick = {
                        if (onFilterServerCopies()) {
                            serverOnly = !serverOnly
                            serverCollapsed.value = emptySet()
                            pinMenuFor = null
                            renderLimit = TV_SOURCE_WINDOW_INITIAL
                            requestJump(null)
                        }
                    },
                )
            }
            TvSourceControlsRow(
                groups = groups,
                guide = guide,
                shortlist = {
                    if (libraryModel != null && shortlist != null && playedTracks != null && onShortlistPlay != null) {
                        SourceShortlistButton(
                            model = libraryModel, profile = shortlist, tracks = playedTracks, guide = guide,
                            groups = facetGroups, best = best, revision = currentCacheRevision,
                            tv = true, resolving = resolving, onManual = onLibraryCheck, onPlay = onShortlistPlay,
                        )
                    }
                },
                onVideoFilter = {
                    if (onFilterServerCopies()) {
                        guide.toggle()
                        pinMenuFor = null
                        renderLimit = TV_SOURCE_WINDOW_INITIAL
                        requestJump(null)
                    }
                },
                comparisonGroups = facetGroups,
                nzbOrder = nzbOrder,
                onNzbOrder = { if (onFilterServerCopies()) nzbOrder = it },
                anime = anime?.takeUnless { resolving || serverOnly },
                sort = sort,
                onSortChange = onSortChange,
                audioLanguageHint = audioLanguageHint,
                onAudioLanguageHintChange = onAudioLanguageHintChange,
                qualityOpen = qualityOpen,
                onQualityOpenChange = { qualityOpen = it },
                qualityTier = qualityTier,
                onQualityTierChange = { qualityTier = it },
                onPlay = onPlay,
                onFocused = ::acceptFocus,
                quickFilters = quickFilters,
                onQuickFiltersChange = {
                    quickFilters = it
                    quickFilterMemory.remember(it)
                    pinMenuFor = null
                    renderLimit = TV_SOURCE_WINDOW_INITIAL
                    jumpLease = null
                    jumpGroupKey = null
                    jumpRevision++
                },
            )
        }
        if (result == null) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
        else Text(
            text = (if (serverOnly) "Server copies" else "List filters") +
                " · $facetCount of $total sources · $shownRows of $expandableTotal shown" +
                if (guide.showExplanations) {
                    ". Range/codec are provider-reported; cache Unknown means not confirmed. " +
                        "Quality, Audio and Watch Now stay unchanged. " + stringResource(R.string.source_guide_scope)
                } else "",
            style = VortXTheme.type.label.copy(color = colors.textSecondary),
        )
        SourcePinStore.repinAction(pin.resolved, facetGroups, entryNoun)?.let { action ->
            Text("Several add-ons match your saved pin. Hold Select on the source you want, then choose “$action”.",
                style = VortXTheme.type.label.copy(color = colors.textPrimary))
        }
        library?.let { it.filter.Control(tv = true, visible = listed != null, onManual = onLibraryCheck) }
        if (result != null && facetCount == 0) Text(
            text = if (guide.compatibleOnly) stringResource(R.string.source_guide_empty)
            else if (serverOnly) "No matching server copies. Choose Show all matches to return."
            else if (quickFilters.search.isActive) stringResource(R.string.source_search_no_match)
            else "No sources match these list filters. Choose All or Reset list filters.",
            style = VortXTheme.type.label.copy(color = colors.textSecondary),
        )
        // These tabs scroll to a section in the complete ordered list; selecting an add-on never filters
        // away its neighbors or changes the user's installed add-on order.
        val sections = if (serverOnly) copies.count { it.streams.isNotEmpty() } else groups.size
        if (result != null && sections > 1) {
            TvSourceSectionTabs(
                groups = facetGroups,
                serverOnly = serverOnly || guide.compatibleOnly,
                total = facetCount,
                jumpGroupKey = jumpGroupKey,
                onJump = ::requestJump,
                onFocused = ::acceptFocus,
            )
        }
        TvSourceResultsList(
            items = items,
            guide = guide,
            providers = guide.providers(facetGroups),
            animeMatches = anime?.matches,
            countRevision = countRevision,
            preview = preview,
            releases = releases,
            listState = listState,
            total = facetCount.takeIf { result != null },
            best = best.takeUnless { serverOnly },
            resolving = resolving,
            failure = failure,
            downloadNotice = downloadNotice,
            pin = pin,
            entryNoun = entryNoun,
            pinMenuFor = pinMenuFor,
            groupFocus = groupFocus,
            compactRows = compactRows,
            format = format,
            onToggle = { entry ->
                collapsed = if (entry.collapsed) collapsed - entry.key else collapsed + entry.key
            },
            onPinMenuChange = { pinMenuFor = it },
            onShowMore = { renderLimit = renderLimit.expand(it.page) },
            onBackToTop = ::returnToControls,
            prefixCount = prefixCount,
            currentFocusRevision = { focusRevision },
            onFocused = ::acceptFocus,
            onPlay = onPlay,
            onPlayWithEngine = onPlayWithEngine,
            onDownload = onDownload,
            onRecover = libraryModel?.let { model ->
                { source -> if (onLibraryCheck()) model.offerRecovery(source) }
            },
            onPin = onPin,
            onUnpin = onUnpin,
            modifier = Modifier.fillMaxWidth().weight(1f),
        )
    }
}

/// Rendering-only leaf: state, jump leases and FocusRequesters stay in TvSourceListContent.
@Composable
private fun TvSourceSectionTabs(
    groups: List<StreamGroup>,
    serverOnly: Boolean,
    total: Int,
    jumpGroupKey: String?,
    onJump: (String?) -> Unit,
    onFocused: () -> Unit,
) {
    val keys = tvSourceGroupKeys(groups)
    LazyRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        item(key = "sources-all") {
            TvFilterChip("All ($total)", jumpGroupKey == null, onClick = { onJump(null) },
                idleAlpha = VortXGlass.sourceFillAlpha, modifier = Modifier.onFocusChanged { if (it.isFocused) onFocused() })
        }
        itemsIndexed(groups, key = { index, _ -> keys[index] }) { index, group ->
            if (serverOnly && group.streams.isEmpty()) return@itemsIndexed
            val key = keys[index]
            TvFilterChip(
                label = "${group.addon.displayLabel()} (${group.streams.size})",
                selected = jumpGroupKey == key,
                idleAlpha = VortXGlass.sourceFillAlpha,
                onClick = { onJump(key) },
                modifier = Modifier.onFocusChanged { if (it.isFocused) onFocused() },
            )
        }
    }
}

/// Keep the bounded keyed list in its own non-inline Compose method, not the state owner's body.
@Composable
private fun TvSourceResultsList(
    items: List<TvSourceItem>,
    guide: SourceGuidePresentation,
    providers: String,
    animeMatches: AnimeReleaseMatches?,
    countRevision: Any,
    preview: Pair<TvSourceItem.Row, SourceRowFacts>?,
    releases: UsenetReleaseMemory.Snapshot,
    listState: LazyListState,
    total: Int?,
    best: StreamSource?,
    resolving: Boolean,
    failure: String?,
    downloadNotice: String?,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    pinMenuFor: SourceMenuTarget<String>?,
    groupFocus: Map<String, FocusRequester>,
    compactRows: Boolean,
    format: ShortlistSettings?,
    onToggle: (TvSourceItem.Header) -> Unit,
    onPinMenuChange: (SourceMenuTarget<String>?) -> Unit,
    onShowMore: (TvSourceItem.More) -> Unit,
    onBackToTop: () -> Unit,
    prefixCount: Int,
    currentFocusRevision: () -> Long,
    onFocused: () -> Unit,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    onRecover: ((StreamSource) -> Unit)?,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
    modifier: Modifier,
) {
    val colors = VortXTheme.colors
    // A TorBox wait shows under the row the viewer pressed for it, and the remote moves to Stop waiting once a wait.
    val waits = LocalTorBoxWaitRows.current
    var waitAnchor by remember { mutableStateOf<TvTorBoxWaitAnchor?>(null) }
    val waitFocus = remember { TvTorBoxWaitFocus() }
    LaunchedEffect(waits.rows) { waitFocus.settle(waits.rows) }
    val listedAnchor = remember(waitAnchor, items, best) {
        waitAnchor?.takeIf { anchor ->
            if (anchor.row == TvTorBoxWaitPlacement.BEST_ROW) best?.let(::torBoxRelease) == anchor.release
            else items.any { it is TvSourceItem.Row && tvSourceRowId(it) == anchor.row }
        }
    }
    val pressed: (String, StreamSource) -> Unit = { row, source ->
        torBoxRelease(source)?.let { waitAnchor = TvTorBoxWaitAnchor(row, it) }
    }
    val revealFocus = remember { FocusRequester() }
    var reveal by remember { mutableStateOf<Triple<Int, String, Long>?>(null) }
    LaunchedEffect(reveal, items) {
        val lease = reveal ?: return@LaunchedEffect
        val (index, key, revision) = lease
        fun current() = reveal === lease && revision == currentFocusRevision() &&
            (items.getOrNull(index) as? TvSourceItem.Row)?.groupKey == key
        if (current()) {
            listState.scrollToItem(prefixCount + index)
            if (current()) {
                withFrameNanos { }
                if (current()) runCatching { revealFocus.requestFocus() }
            }
        }
        if (reveal === lease) reveal = null
    }
    LazyColumn(
        modifier = modifier,
        state = listState,
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        contentPadding = PaddingValues(bottom = TvDimens.edge),
    ) {
        item(key = "sources-count") {
            Text(
                text = if (total == null) stringResource(R.string.player_sources) else "Sources · $total · $providers",
                style = VortXTheme.type.sectionTitle,
                modifier = Modifier.padding(bottom = VortXTheme.spacing.xs),
            )
        }

        // Watch-Now prominence: the single global best source floated to the top as a highlighted row, the
        // couch analogue of Apple's Watch-Now action above the source column. One press plays the best-ranked
        // source straight away (the same [DetailViewModel.bestSource] the hero Watch button uses).
        best?.let { top ->
            item(key = TvTorBoxWaitPlacement.BEST_ROW) {
                Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    TvBestSourceRow(source = top, explanation = guide.explain(top), enabled = !resolving, onFocused = onFocused,
                        onPlay = { pressed(TvTorBoxWaitPlacement.BEST_ROW, top); onPlay(top) })
                    TvSourceRowWait(top, TvTorBoxWaitPlacement.BEST_ROW, listedAnchor, waitFocus, fallback = { true },
                        onPlay = { onPlay(top) }, onFocused = onFocused)
                }
            }
        }

        failure?.let {
            item(key = "sources-failure") {
                Text(text = it, style = VortXTheme.type.label, modifier = Modifier.sourceNotice(colors.danger))
            }
        }
        // Keep the accent on the edge so light profiles can read the download notice.
        downloadNotice?.let {
            item(key = "sources-download-notice") {
                Text(text = it, style = VortXTheme.type.label, modifier = Modifier.sourceNotice(colors.accent))
            }
        }

        // The grouped, collapsible, windowed list. Keyed by position so a decorated/duplicate source id can
        // never collide in the LazyColumn (the same belt-and-suspenders the flat list used).
        items(items.size, key = { i -> tvSourceItemKey(i, items[i]) }) { i ->
            when (val entry = items[i]) {
                is TvSourceItem.Header -> TvSourceGroupHeader(
                    addon = entry.addon,
                    count = entry.count,
                    collapsed = entry.collapsed,
                    modifier = Modifier
                        .then(groupFocus[entry.key]?.let { Modifier.focusRequester(it) } ?: Modifier)
                        .onFocusChanged { if (it.isFocused) onFocused() },
                    onToggle = { onToggle(entry) },
                )
                is TvSourceItem.More -> Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    Text("${entry.page.shown} of ${entry.page.total} shown · ${entry.page.remaining} left",
                        style = VortXTheme.type.label.copy(color = colors.textSecondary))
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                        TvFilterChip(label = "Show more", selected = false,
                            onClick = { reveal = Triple(i, entry.key, currentFocusRevision()); onShowMore(entry) },
                            modifier = Modifier.weight(1f, fill = false).onFocusChanged { if (it.isFocused) onFocused() })
                        TvFilterChip("Back to top", selected = false, onClick = onBackToTop,
                            modifier = Modifier.onFocusChanged { if (it.isFocused) onFocused() })
                    }
                }
                is TvSourceItem.Row -> {
                    val menuKey = tvSourceRowId(entry)
                    val pinned = pin.resolved
                        ?.let { SourcePinStore.matches(entry.source, entry.pinOrigin, it) } == true
                    Column(modifier = if (reveal?.first == i && reveal?.second == entry.groupKey) Modifier.focusRequester(revealFocus) else Modifier,
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                        TvSourceDepthRow(
                            source = entry.source,
                            explanation = withShortlistCost(entry.source, guide.explain(entry.source, watch = entry.source === best)),
                            countRevision = countRevision,
                            previewFacts = preview?.takeIf { it.first == entry }?.second,
                            release = StreamRanking.releaseLabel(entry.source, releases) ?: animeMatches?.label(entry.source),
                            pinned = pinned,
                            canPin = entry.pinOrigin != null,
                            resolving = resolving,
                            pin = pin,
                            entryNoun = entryNoun,
                            compact = compactRows,
                            format = format,
                            menuOpen = pinMenuFor?.matches(menuKey, entry.source) == true,
                            onOpenMenu = { onPinMenuChange(SourceMenuTarget(menuKey, entry.source)) },
                            onDismissMenu = { onPinMenuChange(null) },
                            onPlay = { pressed(menuKey, it); onPlay(it) },
                            onPlayWithEngine = { source, engine -> pressed(menuKey, source); onPlayWithEngine(source, engine) },
                            onDownload = onDownload,
                            onRecover = onRecover,
                            onPin = onPin,
                            onUnpin = onUnpin,
                            onFocused = onFocused,
                        )
                        // Unless the viewer pressed this row, the best row carries its own release's wait.
                        TvSourceRowWait(entry.source, menuKey, listedAnchor, waitFocus,
                            fallback = { best == null || !sameTorBoxRelease(best, entry.source) },
                            onPlay = { onPlay(entry.source) }, onFocused = onFocused)
                    }
                }
            }
        }

        if (items.size > 5 && items.lastOrNull() !is TvSourceItem.More) {
            item(key = "sources-back-to-top") {
                TvFilterChip("Back to top", selected = false, onClick = onBackToTop)
            }
        }
    }
}

private val LocalTorrentLabel = staticCompositionLocalOf<(StreamSource) -> String?> { { null } }
/// The TorBox waits the rows below show, provided once by [TvSourceList].
private val LocalTorBoxWaitRows = staticCompositionLocalOf { TorBoxWaitRows.NONE }

private fun torBoxRelease(source: StreamSource): String? =
    if (source.isUsenet) TorBoxUsenetWaitPresentation.key(source.usenetUrls, source.usenetKnownHash) else null

private fun sameTorBoxRelease(a: StreamSource, b: StreamSource): Boolean = a.isUsenet && b.isUsenet &&
    torBoxRelease(a) == torBoxRelease(b)

/// A depth row's identity in the list, the same one its long-press menu uses.
private fun tvSourceRowId(entry: TvSourceItem.Row): String = "${entry.groupKey}|${entry.source.id}"

/// The row the viewer pressed to play a release, so that release's TorBox wait shows under that row.
internal data class TvTorBoxWaitAnchor(val row: String, val release: String)

/// Where a TorBox wait shows: under the row the viewer pressed for that release while it is listed, else where
/// [shows]' fallback says (the best row, or a depth row the best row does not already cover). One strip per release.
internal object TvTorBoxWaitPlacement {
    const val BEST_ROW = "sources-best"

    fun shows(row: String, release: String, anchor: TvTorBoxWaitAnchor?, fallback: Boolean): Boolean =
        if (anchor?.release == release) anchor.row == row else fallback
}

/// Moves the remote to Stop waiting once per wait, however often the list composes that row again.
internal class TvTorBoxWaitFocus {
    private val moved = mutableSetOf<String>()

    /** True the first time a waiting strip for [key] asks: move focus to it now. */
    fun claim(key: String, waiting: Boolean): Boolean = waiting && moved.add(key)

    /** Forget every release no longer waiting, so its next wait moves focus again. */
    fun settle(rows: Map<String, TorBoxWaitRow>) {
        moved.retainAll { rows[it]?.isWaiting == true }
    }
}

/// One source row's TorBox wait, when its release has one and this is the row that shows it. Play now plays the
/// row itself.
@Composable
private fun TvSourceRowWait(
    source: StreamSource,
    rowId: String,
    anchor: TvTorBoxWaitAnchor?,
    focus: TvTorBoxWaitFocus,
    fallback: () -> Boolean,
    onPlay: () -> Unit,
    onFocused: () -> Unit,
) {
    val waits = LocalTorBoxWaitRows.current
    val (key, row) = waits.forSource(source) ?: return
    if (!TvTorBoxWaitPlacement.shows(rowId, key, anchor, fallback())) return
    TvTorBoxWaitStrip(key, row, focus, onFocused = onFocused) { action ->
        if (action == TorBoxWaitAction.PLAY_NOW) onPlay() else waits.onAction(key, action)
    }
}

/// The wait under a TV source row: what TorBox is doing in plain words, a bar while it downloads, and the buttons
/// that make sense now. When a wait begins the remote lands on Stop waiting once (the row itself is busy), and the
/// first button keeps focus as it turns into Play now or Dismiss. TalkBack reads the whole wait on that first button.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvTorBoxWaitStrip(
    key: String,
    row: TorBoxWaitRow,
    focus: TvTorBoxWaitFocus,
    onFocused: () -> Unit,
    onAction: (TorBoxWaitAction) -> Unit,
) {
    val colors = VortXTheme.colors
    val words = rememberTorBoxWaitWords()
    val tint = torBoxWaitTint(row.tone, colors)
    val first = remember { FocusRequester() }
    LaunchedEffect(key, row.isWaiting) {
        if (!focus.claim(key, row.isWaiting)) return@LaunchedEffect
        withFrameNanos { }
        runCatching { first.requestFocus() }
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .vortxControlLift(VortXShapes.control)
            .background(colors.artworkFill(VortXGlass.sourceFillAlpha), VortXShapes.control)
            .border(1.dp, tint.copy(alpha = 0.5f), VortXShapes.control)
            .padding(VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Icon(torBoxWaitIcon(row.tone), contentDescription = null, tint = tint, modifier = Modifier.size(24.dp))
            Column {
                Text(text = row.headline, style = VortXTheme.type.label.copy(color = colors.textPrimary, fontWeight = FontWeight.SemiBold))
                row.detail?.let { Text(text = it, style = VortXTheme.type.label.copy(color = colors.artworkDetail)) }
            }
        }
        row.fraction?.let { fraction ->
            LinearProgressIndicator(
                progress = { fraction },
                color = tint,
                trackColor = colors.hairline,
                modifier = Modifier.fillMaxWidth().clearAndSetSemantics {},
            )
        }
        Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            row.actions.forEachIndexed { index, action ->
                key(index) {
                    val hint = words("hint.${action.id}")
                    TvFilterChip(
                        label = words("action.${action.id}"),
                        selected = action == TorBoxWaitAction.PLAY_NOW,
                        onClick = { onAction(action) },
                        stateDescription = if (index == 0) row.spoken else null,
                        modifier = (if (index == 0) Modifier.focusRequester(first) else Modifier)
                            .onFocusChanged { if (it.isFocused) onFocused() }
                            .semantics { onClick(label = hint) { onAction(action); true } },
                    )
                }
            }
        }
    }
}

/// The prominent Watch-Now row: the best-ranked source, accent-ringed with a "BEST" pill and its
/// [StreamRanking.watchLabel], so the couch viewer sees exactly what one press will play. Its own focusable tv
/// [Surface]; a cached best also lights the "Instant" tag.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvBestSourceRow(source: StreamSource, explanation: String, enabled: Boolean, onPlay: () -> Unit, onFocused: () -> Unit) {
    val colors = VortXTheme.colors
    val action = colors.glassAction()
    val ink = if (enabled) action.ink else colors.artworkDetail
    // The viewer's own media server is instant because it is theirs, not a cache: no Instant tag.
    val cached = StreamRanking.isCachedSource(source) && !source.isMediaServer
    Surface(
        onClick = onPlay,
        enabled = enabled,
        modifier = Modifier.fillMaxWidth().vortxControlLift(VortXShapes.control)
            .onFocusChanged { if (it.isFocused) onFocused() },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = action.fill,
            contentColor = ink,
            focusedContainerColor = action.fill,
            focusedContentColor = ink,
            disabledContainerColor = colors.artworkFill(VortXGlass.sourceFillAlpha),
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.03f),
        border = ClickableSurfaceDefaults.border(
            border = Border(
                border = BorderStroke(TvDimens.focusBorder, colors.accent),
                shape = VortXShapes.control,
            ),
            focusedBorder = Border(
                border = BorderStroke(TvDimens.focusBorder, ink),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Icon(imageVector = VortXIcons.playFill, contentDescription = null, tint = ink)
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = LocalTorrentLabel.current(source)?.let { "Watch Now · " + it } ?: "Watch Now",
                    style = VortXTheme.type.eyebrow.copy(color = ink),
                    maxLines = 1,
                )
                Text(
                    text = StreamRanking.watchLabel(source).displayLabel(),
                    style = VortXTheme.type.body.copy(color = ink, fontWeight = FontWeight.SemiBold),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (explanation.isNotBlank()) Text(explanation, style = VortXTheme.type.label.copy(color = ink))
            }
            TvSourceBadge(text = "BEST", tint = Color.Transparent, onTint = ink, edge = ink)
            if (cached) {
                val art = LocalBadgeArt.current
                if (art == null || art.prefs.style == "classic") TvSourceBadge(text = "Instant", tint = Color.Transparent, onTint = ink)
                else SourceBadge(art, "cached", "showsCached on Android TV",
                    (if (enabled) action.fill else colors.artworkFill(VortXGlass.sourceFillAlpha)).compositeOver(colors.surface1))
            }
        }
    }
}

/// The source sort chips plus the two-level Quality picker (resolution tier -> flavour variant),
/// mirroring the phone SourcesSection controls row. The Quality picker reuses [StreamRanking.tiers] and
/// [StreamRanking.variantOptions] (never a second quality classifier) and plays the chosen variant through
/// [onPlay]. Hidden until at least one tier resolves.
@Composable
private fun TvSourceControlsRow(
    groups: List<StreamGroup>,
    guide: SourceGuidePresentation,
    shortlist: @Composable () -> Unit,
    onVideoFilter: () -> Unit,
    comparisonGroups: List<StreamGroup>,
    nzbOrder: NzbOrder,
    onNzbOrder: (NzbOrder) -> Unit,
    anime: AnimeReleasePicker?,
    sort: String,
    onSortChange: (String) -> Unit,
    audioLanguageHint: String?,
    onAudioLanguageHintChange: (String?) -> Unit,
    qualityOpen: Boolean,
    onQualityOpenChange: (Boolean) -> Unit,
    qualityTier: String?,
    onQualityTierChange: (String?) -> Unit,
    onPlay: (StreamSource) -> Unit,
    onFocused: () -> Unit,
    quickFilters: SourceQuickFilters,
    onQuickFiltersChange: (SourceQuickFilters) -> Unit,
) {
    var audioOpen by remember { mutableStateOf(false) }
    // The picker is a session filter over the sources currently assembled for this title.  Keep the
    // settings list as a label fallback only: iterating it here used to advertise every configured
    // language (including languages no add-on returned) and left the TV menu out of sync with the phone.
    // Defer the full language scan until the menu or its selected label needs it.
    val audioLanguageOptions by remember(groups) { lazy { detailAudioLanguageOptions(groups) } }
    val hasQualityOptions = remember(groups) { StreamRanking.hasQualityOptions(groups) }
    val tiers by remember(groups) { lazy { StreamRanking.tiers(groups) } }
    LazyRow(
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        modifier = Modifier.onFocusChanged { if (it.hasFocus) onFocused() },
    ) {
        item(key = "source-video-fit") {
            TvFilterChip(label = guide.button, selected = guide.compatibleOnly, onClick = onVideoFilter,
                idleAlpha = VortXGlass.sourceFillAlpha)
        }
        item(key = "source-shortlist") { shortlist() }
        items(TV_SOURCE_SORT_OPTIONS, key = { it.first }) { (key, label) ->
            TvFilterChip(label = label, selected = key == sort, onClick = { onSortChange(key) },
                idleAlpha = VortXGlass.sourceFillAlpha)
        }
        if (groups.hasDirectNzb()) item(key = "nzb-sort") {
            NzbSortChip(true, nzbOrder, onNzbOrder)
        }
        if (anime != null) item(key = "anime-list") {
            TvFilterChip(label = "Anime list", selected = anime.matches != null,
                idleAlpha = VortXGlass.sourceFillAlpha, onClick = anime.open)
        }
        if (hasQualityOptions) {
            item(key = "quality-picker") {
                Box {
                    TvFilterChip(
                        label = "Quality",
                        idleAlpha = VortXGlass.sourceFillAlpha,
                        selected = qualityOpen,
                        onClick = { onQualityOpenChange(true); onQualityTierChange(null) },
                    )
                    // Level 1: the resolution tiers (4K / 1080p / 720p / Others).
                    GlassDropdownMenu(
                        expanded = qualityOpen && qualityTier == null,
                        onDismissRequest = { onQualityOpenChange(false) },
                    ) {
                        tiers.forEach { tier ->
                            DropdownMenuItem(
                                text = { Text(tier) },
                                onClick = { onQualityTierChange(tier) },
                            )
                        }
                    }
                    // Level 2: the flavour variants inside the chosen tier (Dolby Vision · Remux, HDR · Atmos …).
                    val activeTier = qualityTier
                    GlassDropdownMenu(
                        expanded = qualityOpen && activeTier != null,
                        onDismissRequest = { onQualityOpenChange(false); onQualityTierChange(null) },
                    ) {
                        DropdownMenuItem(text = { Text(stringResource(R.string.tv_debrid_action_back)) }, onClick = { onQualityTierChange(null) })
                        if (activeTier != null) {
                            StreamRanking.variantOptions(groups, activeTier).forEach { (label, source) ->
                                DropdownMenuItem(
                                    text = { Text(label) },
                                    onClick = {
                                        onQualityOpenChange(false)
                                        onQualityTierChange(null)
                                        onPlay(source)
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }
        item(key = "audio-picker") {
            Box {
                TvFilterChip(
                    label = audioLanguageHint?.let { code ->
                        audioLanguageOptions.firstOrNull { it.first == code }?.second
                            ?: TrackPreferences.commonLanguages.firstOrNull { it.first == code }?.second
                            ?: code
                    } ?: "Audio",
                    selected = audioOpen || audioLanguageHint != null,
                    idleAlpha = VortXGlass.sourceFillAlpha,
                    onClick = { audioOpen = true },
                )
                GlassDropdownMenu(
                    expanded = audioOpen,
                    onDismissRequest = { audioOpen = false },
                ) {
                    val automatic = if (audioLanguageHint == null) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                    DropdownMenuItem(
                        modifier = Modifier.vortxMenuChoice(automatic),
                        text = { Text(if (audioLanguageHint == null) "✓ Auto" else "Auto",
                            color = automatic?.ink ?: VortXTheme.colors.textPrimary) },
                        onClick = {
                            audioOpen = false
                            onAudioLanguageHintChange(null)
                        },
                    )
                    audioLanguageOptions.forEach { (code, name) ->
                        val language = if (audioLanguageHint == code) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                        DropdownMenuItem(
                            modifier = Modifier.vortxMenuChoice(language),
                            text = { Text(if (audioLanguageHint == code) "✓ $name" else name,
                                color = language?.ink ?: VortXTheme.colors.textPrimary) },
                            onClick = {
                                audioOpen = false
                                onAudioLanguageHintChange(code)
                            },
                        )
                    }
                }
            }
        }
        item(key = "source-quick-filters") {
            SourceQuickFilterControls(
                filters = quickFilters,
                comparisonGroups = comparisonGroups,
                onChange = onQuickFiltersChange,
                button = { label, selected, click -> TvFilterChip(label = label, selected = selected, onClick = click,
                    idleAlpha = VortXGlass.sourceFillAlpha) },
            )
        }
    }
}

/// A tappable per-add-on header (name + source count + fold chevron) that folds its rows away, the collapsible
/// section head of the grouped list (Apple's `sectionHeader`, the phone `SourceGroupHeader`). Focusable so the
/// D-pad can collapse a noisy add-on from the couch.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvSourceGroupHeader(addon: String, count: Int, collapsed: Boolean, onToggle: () -> Unit, modifier: Modifier = Modifier) {
    val colors = VortXTheme.colors
    val fill = colors.artworkFill(VortXGlass.sourceFillAlpha)
    Surface(
        onClick = onToggle,
        modifier = modifier.fillMaxWidth().vortxControlLift(VortXShapes.chip),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.chip),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = colors.textPrimary,
            focusedContainerColor = fill,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = fill,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.01f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, VortXGlass.highlightBrush(0.28f)), shape = VortXShapes.chip),
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.textPrimary),
                shape = VortXShapes.chip,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(text = addon.displayLabel().uppercase(), style = VortXTheme.type.eyebrow.copy(color = colors.textPrimary),
                modifier = Modifier.weight(1f).semantics { heading() }, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(text = "$count", style = VortXTheme.type.label.copy(color = colors.textPrimary))
            Icon(
                imageVector = if (collapsed) VortXIcons.chevronDown else VortXIcons.chevronUp,
                contentDescription = stringResource(if (collapsed) R.string.addon_expand_sources else R.string.addon_collapse_sources,
                    addon.displayLabel()),
                tint = colors.textPrimary,
            )
        }
    }
}

/// One focusable source row with its ranker-derived badges (the edged quality pill, Cached "Instant", torrent
/// seeders, Pinned, the range and audio pills and the facts tail) and a long-press pin/download menu, the
/// couch analogue of the phone `StreamRowWithPinMenu`. Every badge/tag comes from the SAME [StreamRanking]
/// helpers the phone rows and the ranker itself use; long-press opens the pin/unpin/download menu
/// ([onPin]/[onUnpin]/[onDownload]), pinning through the SAME [DetailViewModel] seam so a pin floats this
/// source to the top on the next re-rank.
@OptIn(ExperimentalTvMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
private fun TvSourceDepthRow(
    source: StreamSource,
    explanation: String,
    countRevision: Any,
    previewFacts: SourceRowFacts?,
    // What this device remembers about a usenet release: "Unavailable" (listed last) or "Played fine", read by
    // the caller from the list state it renders.
    release: String?,
    pinned: Boolean,
    canPin: Boolean,
    resolving: Boolean,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    compact: Boolean,
    format: ShortlistSettings?,
    menuOpen: Boolean,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    onRecover: ((StreamSource) -> Unit)?,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
    onFocused: () -> Unit,
) = key(SourcePressKey(source)) {
    val colors = VortXTheme.colors
    val notice = source.archiveNotice
    if (notice != null) {
        var focused by remember { mutableStateOf(false) }
        Text(notice.displayLabel(multiline = true), color = if (focused) colors.textPrimary else colors.artworkDetail,
            modifier = Modifier.fillMaxWidth().vortxControlLift(VortXShapes.control)
                .background(colors.artworkFill(VortXGlass.sourceFillAlpha), VortXShapes.control)
                .onFocusChanged {
                    focused = it.isFocused
                    if (it.isFocused) onFocused()
                }.focusable().padding(12.dp))
    } else {
        val art = LocalBadgeArt.current
        // One reading per row, recomputed only when the source or the installed preference reading changes.
        val reading = StreamRanking.reading()
        val rawFacts = previewFacts ?: remember(source, reading, countRevision) { StreamRanking.badgeFacts(source, reading) }
        val facts = remember(rawFacts, format) { format?.present(rawFacts) ?: rawFacts }
        val arranged = art?.arranged(facts.quality, facts.pills, facts.facts)
        val cached = facts.showsCached
        val seeders = facts.seeders
        val size = facts.size
        // What a screen reader hears: the add-on, its own text, then the formats spelled out ("Dolby Vision",
        // "18.4 gigabytes", "212 seeders"), the same wording as the phone row. Instant, Pinned and the remembered
        // release stay a state; the label replaces the badge texts, so the release is spoken here.
        val spokenLabel = remember(source, facts, arranged) {
            sourceRowSpokenLabel(source.addon, sourceAuthoredText(source.title, source.description),
                arranged?.joinToString(", ") { it.spoken } ?: StreamRanking.spokenRowFacts(facts))
        }
        val route = if (source.hasServerDecoders) stringResource(R.string.jf_decoder_hint) else LocalTorrentLabel.current(source)
        val spokenState = listOfNotNull(
            route,
            "Instant".takeIf { cached },
            "Pinned".takeIf { pinned },
            release?.let(::sourceRowSpokenRelease),
            explanation.takeIf(String::isNotBlank),
        ).joinToString(", ")
        var focused by remember { mutableStateOf(false) }
        val fill = colors.artworkFill(VortXGlass.sourceFillAlpha)
        Box {
            Surface(
                onClick = { onPlay(source) },
                onLongClick = onOpenMenu,
                enabled = !resolving,
                modifier = Modifier
                    .fillMaxWidth()
                    .vortxControlLift(VortXShapes.control)
                    .semantics {
                        contentDescription = spokenLabel
                        if (spokenState.isNotEmpty()) stateDescription = spokenState
                    }
                    .onFocusChanged {
                        focused = it.isFocused
                        if (it.isFocused) onFocused()
                    },
                shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
                colors = ClickableSurfaceDefaults.colors(
                    containerColor = fill,
                    contentColor = colors.textPrimary,
                    focusedContainerColor = fill,
                    focusedContentColor = colors.textPrimary,
                    disabledContainerColor = fill,
                ),
                scale = ClickableSurfaceDefaults.scale(focusedScale = 1.02f),
                border = ClickableSurfaceDefaults.border(
                    border = Border(BorderStroke(1.dp, VortXGlass.highlightBrush(0.28f)), shape = VortXShapes.control),
                    focusedBorder = Border(
                        border = BorderStroke(2.dp, colors.textPrimary),
                        shape = VortXShapes.control,
                    ),
                ),
            ) {
                Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 12.dp)) {
                    tvSourceReleaseText(source, compact)?.let { releaseText ->
                        Text(text = releaseText, style = VortXTheme.type.body.copy(color = colors.textPrimary), modifier = Modifier.clearAndSetSemantics {})
                    }
                    // The meta line: the edged quality pill, then add-on, size and seeders (class and codec live
                    // in the facts tail below, never here).
                    val metaLine = listOfNotNull(
                        source.addon.displayLabel(),
                        size,
                        seeders?.let { StreamRanking.seedersText(it) },
                    ).joinToString("  ·  ")
                    if (arranged != null) {
                        Text(source.addon.displayLabel(), style = VortXTheme.type.label.copy(color = colors.textPrimary),
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                    } else if (art != null) {
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                            modifier = Modifier.padding(top = 2.dp),
                        ) {
                            facts.quality?.let { SourceBadge(art, "quality", it, spokenByRow = true) }
                            Text(source.addon.displayLabel(), style = VortXTheme.type.label.copy(color = colors.textPrimary),
                                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.align(Alignment.CenterVertically))
                            size?.let { SourceBadge(art, "fact", it, spokenByRow = true) }
                            seeders?.let { SourceBadge(art, "fact", StreamRanking.seedersText(it), spokenByRow = true) }
                        }
                    } else if (facts.quality != null || metaLine.isNotBlank()) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier.padding(top = 2.dp),
                        ) {
                            facts.quality?.let { quality ->
                                TvSourceBadge(
                                    text = quality,
                                    tint = colors.control,
                                    onTint = colors.textPrimary,
                                    edge = colors.accent,
                                )
                                Spacer(Modifier.width(8.dp))
                            }
                            Text(
                                text = metaLine,
                                style = VortXTheme.type.label.copy(color = colors.artworkDetail),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                        }
                    }
                    route?.let { Text(it, style = VortXTheme.type.label, maxLines = 1) }
                    if (explanation.isNotBlank()) {
                        Text(explanation, style = VortXTheme.type.label.copy(color = colors.textPrimary),
                            modifier = Modifier.clearAndSetSemantics {})
                    }
                    // Ranker-derived badges: the remembered usenet release, the Cached "Instant" mark, a Pinned mark,
                    // the range and audio pills (or a plain junk word), then the quiet facts tail (class, codec, Direct,
                    // language codes). It wraps inside the row, so the couch pane never scrolls a badge strip inside a
                    // focused row.
                    val hasFormats = arranged?.isNotEmpty() ?: (facts.pills.isNotEmpty() || facts.tvTail.isNotEmpty())
                    if (release != null || cached || pinned || hasFormats) {
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                            modifier = Modifier.padding(top = 6.dp),
                        ) {
                            // What this device remembers about a usenet release leads the line, as a neutral pill.
                            if (release != null) {
                                TvSourceBadge(
                                    text = release,
                                    tint = colors.control,
                                    onTint = colors.textPrimary,
                                )
                            }
                            if (cached && art != null && art.prefs.style != "classic") {
                                SourceBadge(art, "cached", "showsCached on Android TV", if (focused) colors.surface3 else colors.surface1, spokenByRow = true)
                            } else if (cached) {
                                TvSourceBadge(text = "Instant", tint = colors.control, onTint = colors.textPrimary)
                            }
                            if (pinned) {
                                TvSourceBadge(text = "Pinned", tint = colors.control, onTint = colors.textPrimary, edge = colors.accentBright)
                            }
                            if (art != null && arranged != null) {
                                arranged.forEach { item ->
                                    if (art.prefs.style == "classic") {
                                        TvSourceBadge(item.raw, colors.control, colors.textPrimary,
                                            edge = colors.accent.takeIf { item.kind == "quality" })
                                    } else PresentedSourceBadge(art, item)
                                }
                            } else if (art != null) {
                                facts.pills.forEach { pill ->
                                    SourceBadge(art, "pill", pill, spokenByRow = true) {
                                        TvSourceBadge(pill, colors.control, colors.textPrimary)
                                    }
                                }
                                facts.tvTail.forEach { SourceBadge(art, "fact", it, spokenByRow = true) }
                            } else facts.pills.forEach { pill ->
                                TvSourceBadge(
                                    text = pill,
                                    tint = colors.control,
                                    onTint = colors.textPrimary,
                                )
                            }
                            if (art == null && facts.tvTail.isNotEmpty()) {
                                Text(
                                    text = facts.tvTailLine,
                                    style = VortXTheme.type.label.copy(color = colors.artworkDetail),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.align(Alignment.CenterVertically),
                                )
                            }
                        }
                    }
                }
            }
            // The long-press menu starts with explicit, one-launch player choices for THIS source, then retains
            // the existing offline-download and pin actions.
            GlassDropdownMenu(expanded = menuOpen, onDismissRequest = onDismissMenu) {
                PlayerLaunchPolicy.sourceChoices(source, MpvEngineFactory.isBundled).forEach { choice ->
                    DropdownMenuItem(
                        text = { Text("Play with ${choice.label}") },
                        onClick = { onDismissMenu(); onPlayWithEngine(source, choice.preference) },
                    )
                }
                if (onDownload == null) return@GlassDropdownMenu
                DropdownMenuItem(
                    text = {
                        Text(if (source.isMediaServer) "Check offline availability"
                            else "Download for offline · " + StreamRanking.downloadSizeHint(source))
                    },
                    onClick = { onDismissMenu(); onDownload(source) },
                )
                val repair = RepairOptIn.local.state.collectAsStateWithLifecycle().value
                if (onRecover != null && RepairOptIn.local.current(repair) && RepairOptIn.offers(source)) {
                    DropdownMenuItem(
                        text = { Text("Repair a local download…") },
                        onClick = {
                            onDismissMenu()
                            if (RepairOptIn.local.current(repair)) onRecover(source)
                        },
                    )
                }
                if (canPin) {
                    DropdownMenuItem(
                        text = { Text("Pin for this $entryNoun") },
                        onClick = { onDismissMenu(); onPin(source, SourcePinScope.ENTRY) },
                    )
                    DropdownMenuItem(
                        text = { Text("Pin everywhere") },
                        onClick = { onDismissMenu(); onPin(source, SourcePinScope.GLOBAL) },
                    )
                }
                if (pin.hasEntry) {
                    DropdownMenuItem(
                        text = { Text("Unpin this $entryNoun") },
                        onClick = { onDismissMenu(); onUnpin(SourcePinScope.ENTRY) },
                    )
                }
                if (pin.hasGlobal) {
                    DropdownMenuItem(
                        text = { Text("Unpin everywhere") },
                        onClick = { onDismissMenu(); onUnpin(SourcePinScope.GLOBAL) },
                    )
                }
            }
        }
    }
}

/// A small pill badge for a source row's ranker signal (BEST / Instant / Pinned / quality / a range or audio
/// pill). Display-only. [edge] draws the thin solid accent edge only the quality pill carries.
@Composable
private fun TvSourceBadge(text: String, tint: Color, onTint: Color, edge: Color? = null) {
    Text(
        text = text.displayLabel(),
        style = VortXTheme.type.eyebrow.copy(color = onTint, fontWeight = FontWeight.SemiBold),
        maxLines = 1,
        modifier = Modifier
            .clip(VortXShapes.pill)
            .background(tint)
            .then(if (edge != null) Modifier.border(1.5.dp, edge, VortXShapes.pill) else Modifier)
            .padding(horizontal = 8.dp, vertical = 2.dp),
    )
}

/// How the streams inside each add-on group are ordered, mirroring the phone `sortedStreamsInGroup` and Apple
/// `iOSSourceList.SourceSort` exactly: Best leaves the engine ranking intact; Size and Seeders sort descending
/// WITHIN each group (so the add-on grouping survives), with unknown values sinking (sizeForSort 0 /
/// seedersForSort -1) via the SAME [StreamRanking] helpers the phone list uses.
private fun tvSortedStreamsInGroup(streams: List<StreamSource>, sort: String): List<StreamSource> =
    sortedSources(streams, sort)

/// A stable LazyColumn key for a rendered [TvSourceItem]: position-prefixed so a decorated / duplicate source
/// id can never collide, header vs row disambiguated by kind.
private fun tvSourceItemKey(index: Int, item: TvSourceItem): String = when (item) {
    is TvSourceItem.Header -> "h-${item.key}"
    is TvSourceItem.More -> "more-$index"
    is TvSourceItem.Row -> "r-${item.groupKey}-$index-${item.source.id}"
}

/// This choice belongs to one visit to the current title or episode.
private val TV_SOURCE_SORT_OPTIONS: List<Pair<String, String>> = listOf(
    "addon" to "Add-on",
    "best" to "Best",
    "size" to "Size",
    "seeders" to "Seeders",
)

/// The render window for the grouped source list: how many rows are built up front and the step "Show more"
/// grows it by, the couch analogue of the phone SOURCE_WINDOW_* / Apple's `sourceWindowStep`. Bounded so a
/// title returning thousands of sources never instantiates them all at once.
private val TV_SOURCE_WINDOW_INITIAL = com.vortx.android.sources.SourcePages(initial = 40, step = 40)
