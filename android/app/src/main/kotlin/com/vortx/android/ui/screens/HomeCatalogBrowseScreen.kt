package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.material3.IconButton
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import com.vortx.android.ui.components.ContinueShelfHeader
import com.vortx.android.ui.components.LocalContinueShelf
import com.vortx.android.ui.components.activate
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.home.isHomeContinue
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.HomeWatchSurface
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.HomeCatalogBrowseViewModel
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.HomeCatalogTarget

/** Client editorial rails already belong to HomeViewModel; observe that projection without a new request. */
@Composable
@OptIn(ExperimentalMaterial3Api::class)
fun HomeCatalogSnapshotBrowseScreen(
    viewModel: HomeViewModel,
    target: HomeCatalogTarget,
    onBack: () -> Unit,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
    onLocalResume: (MetaItem) -> Unit = onItem,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    Column(modifier.fillMaxSize().navigationBarsPadding()) {
        TopAppBar(
            title = { Text(target.title.displayLabel(), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() }) },
            navigationIcon = { IconButton(onClick = onBack) { NavigationBackIcon("Back") } },
        )
        when (val current = state) {
            is UiState.Loading -> ShimmerGrid()
            is UiState.Error -> ErrorState(current.message, onRetry = viewModel::load)
            is UiState.Success -> HomeWatchSurface(viewModel, current.data) { displayed ->
                val shelf = LocalContinueShelf.current
                val catalog = displayed.firstOrNull { it.id == target.id }
                if (catalog == null) {
                    ErrorState("${target.title.displayLabel()} is no longer available.")
                } else {
                    if (isHomeContinue(catalog.id) && !catalog.readOnly) ContinueShelfHeader(catalog.id, tv = false)
                    catalog.statusMessage?.let { Text(it, style = VortXTheme.type.label, modifier = Modifier.padding(VortXTheme.spacing.edge)) }
                    PosterGrid(catalog.items, { item ->
                        when {
                            !isHomeContinue(catalog.id) -> onItem(item)
                            !viewModel.isContinueWatchingTapCurrent(item) -> Unit
                            catalog.readOnly -> onItem(item)
                            else -> viewModel.localContinueWatchingResume(item)?.let {
                                shelf.activate(it, false, onLocalResume, onItem)
                            }
                        }
                    }, emptyHint = catalog.statusMessage ?: "This catalog has no titles right now.", showMenu = !catalog.readOnly,
                        homeCatalog = catalog,
                        onContinueDetails = if (isHomeContinue(catalog.id) && !catalog.readOnly) ({ item ->
                            if (viewModel.isContinueWatchingTapCurrent(item)) onItem(item)
                        }) else null,
                        onRemoveFromContinueWatching = if (isHomeContinue(catalog.id) && !catalog.readOnly)
                            viewModel::removeFromContinueWatching else null,
                        footer = if (catalog.hasNextPage) {
                            {
                                Chip(catalog.pagePrompt?.label ?: "Load more", selected = false,
                                    onClick = { viewModel.loadNextPage(catalog) }, enabled = !catalog.pageLoading)
                            }
                        } else null)
                }
            }
        }
    }
}

/** Full-grid counterpart of a Home rail. Pagination stays on the row's established repository action. */
@Composable
@OptIn(ExperimentalMaterial3Api::class)
fun HomeCatalogBrowseScreen(
    viewModel: HomeCatalogBrowseViewModel,
    title: String,
    onBack: () -> Unit,
    onItem: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    Column(modifier = modifier.fillMaxSize().navigationBarsPadding()) {
        TopAppBar(
            title = { Text(title, style = VortXTheme.type.screenTitle) },
            navigationIcon = {
                IconButton(onClick = onBack) {
                    NavigationBackIcon(contentDescription = "Back")
                }
            },
        )
        when (val current = state) {
            is UiState.Loading -> ShimmerGrid()
            is UiState.Error -> ErrorState(current.message, onRetry = viewModel::retry)
            is UiState.Success -> PosterGrid(
                items = current.data.items,
                onItem = onItem,
                emptyHint = "This catalog has no titles right now.",
                showMenu = true,
                footer = if (current.data.hasNextPage) {
                    {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(VortXTheme.spacing.md),
                            horizontalAlignment = androidx.compose.ui.Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.Center,
                        ) {
                            Chip(label = current.data.pagePrompt?.label ?: "Load more", selected = false, onClick = viewModel::loadNextPage)
                        }
                    }
                } else {
                    null
                },
            )
        }
    }
}
