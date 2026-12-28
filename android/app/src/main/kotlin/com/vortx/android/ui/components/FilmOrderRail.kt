package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.collection
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.screens.CollectionRail
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvCollectionRail
import com.vortx.android.ui.tv.TvDimens
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

@Composable
internal fun FilmOrderRail(
    match: FilmWatchOrders.Match,
    viewModel: DetailViewModel,
    tv: Boolean,
    onOpen: (MetaItem) -> Unit,
    modifier: Modifier = Modifier,
) {
    val profiles = ProfileStore.sharedOrNull() ?: return
    val viewer by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    if (!viewModel.currentFilmGuide(match, viewer)) return
    val release by viewModel.releaseOrder.collectAsStateWithLifecycle()
    val guide = remember(match, release) { match.collection(release) }
    val position = guide.parts.indexOfFirst { it.id == guide.currentPartId }.coerceAtLeast(0)
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.edge
    val spacing = VortXTheme.spacing.sm
    // Capture the rendered lifetime, not the latest value of a Compose State in an old click.
    val owner = viewer
    val open: (MetaItem) -> Unit = { if (viewModel.currentFilmGuide(match, owner)) onOpen(it) }
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(spacing)) {
        Column(Modifier.padding(horizontal = edge)) {
            Text(match.name, style = VortXTheme.type.sectionTitle)
            Text("Film " + (position + 1) + " of " + guide.parts.size + "  ·  " +
                match.completed.size + " watched", style = VortXTheme.type.eyebrow)
        }
        LazyRow(contentPadding = PaddingValues(horizontal = edge), horizontalArrangement = Arrangement.spacedBy(spacing)) {
            items(2) { index ->
                val byRelease = index == 1
                val label = if (byRelease) "Release order" else "Story order"
                val select = { viewModel.setReleaseOrder(match, owner, byRelease) }
                if (tv) TvFilterChip(label, byRelease == release, select)
                else Chip(label, byRelease == release, select)
            }
        }
        key(match.current.imdb, release) {
            if (tv) TvCollectionRail(guide, open, filmPosition = position)
            else CollectionRail(guide, open, filmPosition = position)
        }
    }
}
