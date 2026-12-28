package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LocalCardTrailerAdmission
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.SignedOutState
import com.vortx.android.ui.viewmodel.DiscoverViewModel
import com.vortx.android.ui.viewmodel.SearchViewModel

/// The combined Discover + Search surface (SD-2, `HomeDiscoverPreferences.mergeDiscoverSearch`), the
/// Android port of Apple's merged mode (iOSRootView.swift:2629-2666): one search field pinned above the
/// browse, so the tab bar can drop the standalone Search tab. Below the field, the query length is the
/// switch -- fewer than two characters shows the normal [DiscoverScreen] browse (type/catalog/genre chips
/// + catalog grid); two or more characters REPLACE the browse with the same grouped Movies/Series/Collections/Other
/// result rails the Search tab renders, with the long-press catalog menu and watched badges. Submitting
/// runs the search immediately (the field's own IME action skips the debounce). Fully reversible: turning
/// the pref off restores the Search tab and returns Discover to a plain browse.
@Composable
fun MergedDiscoverSearchScreen(
    discoverViewModel: DiscoverViewModel,
    searchViewModel: SearchViewModel,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    signedIn: Boolean = true,
    hideLive: Boolean = false,
    reselectSignal: Int = 0,
    quickActions: (@Composable () -> Unit)? = null,
    onLiveItem: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    val searchState = searchViewModel.screenState.collectAsStateWithLifecycle().value
    val controls = searchViewModel.controls(searchState)
    val suggestions by searchViewModel.suggestions.collectAsStateWithLifecycle()
    val query = searchState.query
    // The engine's own two-character gate (Apple `hasSearchQuery`): below it, browse; at it, grouped
    // results. So a one-character query keeps the Discover browse on screen, never a misleading "No matches".
    val hasQuery = query.trim().length >= 2

    if (!signedIn) {
        Column(modifier = modifier.fillMaxSize()) {
            quickActions?.invoke()
            SignedOutState(modifier = Modifier.fillMaxSize())
        }
        return
    }

    val openItem: (MetaItem) -> Unit = {
        if (controls.open()) onItem(it)
    }
    val liveRow = com.vortx.android.ui.components.rememberLiveSearchRow(searchViewModel, searchState, false, onLiveItem)

    @Composable
    fun BrowseOrResults(contentModifier: Modifier) {
        if (hasQuery || liveRow != null) {
            CompositionLocalProvider(LocalCardTrailerAdmission provides { _, _ -> controls.acceptsResult() }) {
                SearchResultRails(
                    controls = controls,
                    query = query,
                    items = (searchState.content as? UiState.Success)?.data.orEmpty(),
                    isLoading = searchState.isLoading,
                    pageActions = searchState.pageActions,
                    onPage = searchViewModel::loadSearchPage,
                    liveRow = liveRow,
                    onItem = openItem,
                    modifier = contentModifier,
                    errorMessage = (searchState.content as? UiState.Error)?.message,
                )
            }
        } else {
            // The plain Discover browse fills the space beneath the field.
            DiscoverScreen(
                viewModel = discoverViewModel,
                onItem = onItem,
                modifier = contentModifier,
                signedIn = true,
                hideLive = hideLive,
                reselectSignal = reselectSignal,
            )
        }
    }

    // On a phone held landscape (and on compact tablets), a top-pinned field leaves too little height
    // for filter chips and a meaningful result grid. Keep the same field, query gate, and Discover owner,
    // but give browse/results a wide reading pane. Portrait remains the familiar vertical composition.
    BoxWithConstraints(modifier = modifier.fillMaxSize()) {
        val useLandscapePane = maxWidth >= 600.dp && maxWidth > maxHeight
        if (useLandscapePane) {
            Row(modifier = Modifier.fillMaxSize()) {
                Column(
                    modifier = Modifier.widthIn(max = 360.dp).fillMaxHeight(),
                ) {
                    quickActions?.invoke()
                    SearchField(
                        query = query,
                        onQueryChange = controls::type,
                        onSubmit = controls::submit,
                        onClear = { controls.type("") },
                    )
                    SearchSuggestionsRow(suggestions, controls::pick)
                }
                BrowseOrResults(Modifier.weight(1f))
            }
        } else {
            Column(modifier = Modifier.fillMaxSize()) {
                quickActions?.invoke()
                SearchField(
                    query = query,
                    onQueryChange = controls::type,
                    onSubmit = controls::submit,
                    onClear = { controls.type("") },
                )
                SearchSuggestionsRow(suggestions, controls::pick)
                BrowseOrResults(Modifier.weight(1f))
            }
        }
    }
}
