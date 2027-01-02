package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.person.CastMember
import com.vortx.android.person.PersonSeed
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.ui.viewmodel.PersonViewModel
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.SearchPageAction
import com.vortx.android.home.CollectionsHubLabel
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.LoadingRail
import com.vortx.android.ui.components.PosterRail
import com.vortx.android.ui.components.CollectionsBrowseScreen
import com.vortx.android.ui.components.SearchCollectionsRail
import com.vortx.android.ui.components.rememberDiscoverHub
import com.vortx.android.ui.search.SearchResultSectionKind
import com.vortx.android.ui.search.SearchResultSection
import com.vortx.android.ui.search.isSearchQueryEligible
import com.vortx.android.ui.search.searchCollectionTiles
import com.vortx.android.ui.search.searchEmptyMessage
import com.vortx.android.ui.search.exactTitleFirst
import com.vortx.android.ui.search.searchResultSections
import com.vortx.android.ui.search.textResourceId
import com.vortx.android.ui.search.titleResourceId
import com.vortx.android.ui.search.RefinedTitleRail
import com.vortx.android.ui.search.SearchRefinementBar
import com.vortx.android.ui.search.rememberSearchTitleRefinement
import com.vortx.android.ui.search.visibleTitles
import com.vortx.android.ui.viewmodel.SearchViewModel
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.launch

/** Search shares Home's poster rails; arriving results stay usable while other add-ons settle. */
@Composable
internal fun SearchResultRails(
    query: String,
    controls: SearchViewModel.Controls,
    items: List<MetaItem>,
    isLoading: Boolean,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    listState: LazyListState = rememberLazyListState(),
    errorMessage: String? = null,
    pageActions: List<SearchPageAction> = emptyList(),
    liveRow: (@Composable () -> Unit)? = null,
    onPage: (SearchPageAction) -> Unit = {},
) {
    val collections = if (isSearchQueryEligible(query)) rememberDiscoverHub() else null
    val snapshot = collections?.snapshot?.collectAsStateWithLifecycle()?.value
    val browse = collections?.browse?.collectAsStateWithLifecycle()?.value
    val scope = rememberCoroutineScope()
    LaunchedEffect(query, collections) { collections?.closeBrowse() }
    if (collections != null && browse?.target != null) {
        CollectionsBrowseScreen(
            state = browse,
            onBack = collections::closeBrowse,
            onItem = onItem,
            onCategory = { scope.launch { collections.selectCategory(it) } },
            onRetry = { scope.launch { collections.retry() } },
            onLoadMore = { scope.launch { collections.loadMore() } },
            modifier = modifier,
        )
        return
    }
    val context = LocalContext.current
    val collectionTiles = snapshot?.let { value -> searchCollectionTiles(query, value) { label ->
        when (label) {
            is CollectionsHubLabel.Resource -> context.getString(label.resourceId)
            is CollectionsHubLabel.Literal -> label.value
        }
    } }.orEmpty()
    val collectionsLoading = snapshot?.streamingLoading == true
    val access = rememberSearchTitleRefinement(query, controls, items)
    val refinement = access.state
    val saved = access.saved
    val sections = if (refinement.applied.active) {
        searchResultSections(refinement.display(access.eligible, saved.visibleTitles()))
            .exactTitleFirst(refinement.applied.title.ifBlank { query })
    } else searchResultSections(items).exactTitleFirst(query)
    val openTitle: (MetaItem) -> Unit = { item ->
        if ((!refinement.applied.active || access.current()) && controls.acceptsTitle(item, saved)) {
            refinement.activate(item, controls.unfilteredTitles(saved), onItem)
        }
    }
    if (refinement.conflict) com.vortx.android.ui.search.SearchEditionConflict(tv = false, dismiss = refinement::dismissConflict)
    val people = if (controls.acceptsPeople()) key(query, controls.viewerGeneration) {
        rememberPeopleResults(query)
    } else emptyList()
    // A tapped person opens their page in place of the results (back returns here); a filmography title
    // opens through [onItem] like any other result. Mirrors Apple search pushing a `PersonRoute`.
    var personTarget by remember(query, controls.viewerGeneration) { mutableStateOf<PersonSeed?>(null) }
    personTarget?.takeIf { controls.acceptsPeople() }?.let { seed ->
        val personVm: PersonViewModel = viewModel(key = "search-person-${seed.id}", factory = PersonViewModel.Factory(seed.id))
        BackHandler { personTarget = null }
        PersonScreen(viewModel = personVm, seed = seed, onBack = { personTarget = null }, onOpenTitle = onItem, modifier = modifier)
        return
    }
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        state = listState,
        contentPadding = PaddingValues(vertical = VortXTheme.spacing.md),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg),
    ) {
        if (isSearchQueryEligible(query)) item("search-refine") {
            SearchRefinementBar(refinement, access.eligible, saved, query, people, available = access.current(), onPerson = { person ->
                if (controls.acceptsPeople()) personTarget = PersonSeed(person.id, person.name, person.profileUrl)
            }, tv = false)
        }
        if (liveRow != null) item("search-live-stations") { liveRow() }
        items(sections.filter { it.kind != SearchResultSectionKind.OTHER }, key = { "search-rail:${it.kind}" }) { section ->
            if (refinement.applied.active) RefinedTitleRail(section, query, refinement.applied, tv = false, openTitle)
            else SearchPosterResultRail(section, isLoading, openTitle)
        }
        if (isLoading && sections.isEmpty()) {
            item("search-pending-movies") { LoadingRail(stringResource(SearchResultSectionKind.MOVIES.titleResourceId)) }
            item("search-pending-series") { LoadingRail(stringResource(SearchResultSectionKind.SERIES.titleResourceId)) }
        }
        if (collectionTiles.isNotEmpty() && collections != null) {
            item("search-collections") {
                SearchCollectionsRail(collectionTiles) { target -> scope.launch { collections.open(target) } }
            }
        } else if (collectionsLoading) {
            item("search-pending-collections") { LoadingRail(stringResource(R.string.collections_title)) }
        }
        items(sections.filter { it.kind == SearchResultSectionKind.OTHER }, key = { "search-rail:${it.kind}" }) { section ->
            if (refinement.applied.active) RefinedTitleRail(section, query, refinement.applied, tv = false, openTitle)
            else SearchPosterResultRail(section, isLoading, openTitle)
        }
        if (people.isNotEmpty()) {
            item("search-people") {
                Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Text(
                        text = stringResource(R.string.search_people_title),
                        style = VortXTheme.type.sectionTitle,
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                    )
                    CastRail(people) { if (controls.acceptsPeople()) personTarget = it }
                }
            }
        }
        if (pageActions.isNotEmpty()) item("catalog-page-actions") {
            LazyRow(
                contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            ) {
                items(pageActions) { action ->
                    Chip(action.label, selected = false, enabled = !isLoading, onClick = { onPage(action) })
                }
            }
        }
        if (errorMessage != null) {
            item("search-addon-error") {
                Text(errorMessage, style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
            }
        } else if (!refinement.applied.active && liveRow == null && !isLoading && !collectionsLoading && pageActions.isEmpty() && sections.isEmpty() && collectionTiles.isEmpty()) {
            item("search-empty") {
                searchEmptyMessage(query, UiState.Success(items))?.let {
                    EmptyState(stringResource(it.textResourceId))
                }
            }
        }
    }
}

@Composable
private fun SearchPosterResultRail(section: SearchResultSection, isLoading: Boolean, onItem: (MetaItem) -> Unit) {
    PosterRail(
        catalog = Catalog(
            id = "search-rail:${section.kind}",
            title = stringResource(requireNotNull(section.kind).titleResourceId),
            items = section.items,
            statusMessage = "Searching more add-ons…".takeIf { isLoading },
        ),
        onItem = onItem,
    )
}

/// The search request already settled and passed the viewer check. Editing the query or
/// changing viewer disposes this lookup and immediately drops its prior results.
@Composable
internal fun rememberPeopleResults(query: String): List<CastMember> {
    val trimmed = query.trim()
    val people by produceState(emptyList<CastMember>(), trimmed) {
        if (trimmed.length < 2) {
            value = emptyList()
            return@produceState
        }
        value = TMDBPersonClient.searchPeople(trimmed)
    }
    return people
}
