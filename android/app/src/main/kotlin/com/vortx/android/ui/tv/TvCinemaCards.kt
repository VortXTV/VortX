package com.vortx.android.ui.tv

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items as railItems
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.ContinueShelfHeader
import com.vortx.android.ui.components.ContinueShelfArt
import com.vortx.android.ui.components.continueCard
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.VortXApplication
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.canOfferCardTrailer
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.PosterQuickActionMenu
import com.vortx.android.ui.components.cinemaCardFacts
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.search.SearchResultSection
import com.vortx.android.ui.search.searchResultItemKey
import com.vortx.android.ui.search.searchResultSectionHeaderKey
import com.vortx.android.ui.search.searchResultSections
import com.vortx.android.ui.search.titleResourceId
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource

/** A single remote target containing existing wide artwork, preview facts and synopsis. */
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvCinemaCard(
    item: MetaItem,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    width: Dp? = null,
    viewportWidth: Float? = null,
    onFocused: () -> Unit = {},
    onBlurred: () -> Unit = {},
    focusRequester: FocusRequester? = null,
    continueWatching: Boolean = false,
    onRemoveFromContinueWatching: (() -> Unit)? = null,
    onDetails: () -> Unit = onClick,
) {
    val colors = VortXTheme.colors
    val appContext = LocalContext.current.applicationContext
    val card = if (continueWatching) continueCard(item, tv = true) else null
    val hasMenu = continueWatching || canOfferCardTrailer(item)
    var menuOpen by remember(item) { mutableStateOf(false) }
    val trailerTrigger = focusRequester ?: remember(item) { FocusRequester() }
    val continueWatchingWidth = if (continueWatching) {
        if (viewportWidth == null) {
            TvPosterLayoutPolicy.continueWatchingWidth()
        } else {
            TvPosterLayoutPolicy.continueWatchingWidth(viewportWidth)
        }
    } else {
        null
    }
    Box(
        modifier = modifier.then(
            when {
                continueWatchingWidth != null -> Modifier.width(continueWatchingWidth)
                width == null -> Modifier.fillMaxWidth()
                else -> Modifier.width(width)
            },
        ),
    ) {
        if (hasMenu) {
            PosterQuickActionMenu(
                item = item,
                menu = if (continueWatching) PosterCardMenu.CONTINUE_WATCHING else PosterCardMenu.TRAILER_ONLY,
                expanded = menuOpen,
                onDismiss = { menuOpen = false },
                trailerTrigger = trailerTrigger,
                onDetails = onDetails,
                onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                repository = { (appContext as? VortXApplication)?.catalogRepository },
            )
        }
        Surface(
            onClick = onClick,
            onLongClick = if (hasMenu) ({ menuOpen = true }) else null,
            modifier = Modifier
                .fillMaxWidth()
                .semantics {
                    contentDescription = card?.accessibleName ?:
                        listOfNotNull(item.name.displayLabel(), cinemaCardFacts(item)?.displayLabel(), item.resumeLabel).joinToString(". ")
                }
                .onFocusChanged { if (it.isFocused) onFocused() else onBlurred() }
                .focusRequester(trailerTrigger),
            shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.card),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                contentColor = colors.textPrimary,
                focusedContainerColor = colors.control,
                focusedContentColor = colors.textPrimary,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = if (continueWatching && VortXTheme.reducedMotion) 1f else 1.035f),
            border = ClickableSurfaceDefaults.border(
                border = Border(BorderStroke(1.dp, colors.hairline), shape = VortXShapes.card),
                focusedBorder = Border(BorderStroke(TvDimens.focusBorder, colors.accentBright), shape = VortXShapes.card),
            ),
        ) {
            Column {
                Box(modifier = Modifier.fillMaxWidth().aspectRatio(16f / 9f)) {
                    if (card != null) ContinueShelfArt(item, card) { TvPosterArt(item, landscape = true) }
                    else TvPosterArt(item, landscape = true)
                    val status = when {
                        card != null -> null
                        continueWatching -> item.resumeLabel?.let { "Resume $it" }
                        item.watched -> "Watched"
                        else -> null
                    }
                    status?.let {
                        Box(modifier = Modifier.fillMaxSize().background(VortXGlass.episodeShade))
                        Text(it, style = VortXTheme.type.label.copy(color = colors.textPrimary, shadow = VortXGlass.inkShadow),
                            modifier = Modifier.align(Alignment.BottomStart).padding(12.dp))
                    }
                    item.progress?.takeIf { it in 0f..1f }?.let { progress ->
                        Box(modifier = Modifier.align(Alignment.BottomStart).fillMaxWidth().height(4.dp).background(colors.surface3)) {
                            Box(modifier = Modifier.fillMaxWidth(progress).fillMaxSize().background(colors.accent))
                        }
                    }
                }
                if (card?.options?.labels != false) Column(
                    modifier = Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text(item.name.displayLabel(), style = VortXTheme.type.cardTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    (item.continueWatchingUnavailableMessage ?: cinemaCardFacts(item))?.let {
                        Text(it.displayLabel(), style = VortXTheme.type.label.copy(color = colors.textSecondary), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    card?.notes?.let {
                        Text(it, style = VortXTheme.type.label.copy(color = colors.textSecondary),
                            maxLines = 3, overflow = TextOverflow.Ellipsis)
                    }
                    if (!continueWatching) {
                        Text(
                            item.description?.takeIf(String::isNotBlank)?.displayLabel(multiline = true)
                                ?: item.genres.take(3).joinToString(" · ") { it.displayLabel() },
                            style = VortXTheme.type.label.copy(color = colors.textTertiary),
                            minLines = 2,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

/** Search keeps its content-type sections while presenting each result as a large landscape card. */
@Composable
internal fun TvCinemaGrid(
    items: List<MetaItem>,
    onItem: (MetaItem) -> Unit,
    emptyHint: String,
    modifier: Modifier = Modifier,
    sectioned: Boolean = false,
) {
    if (items.isEmpty()) {
        TvEmpty(emptyHint, modifier)
        return
    }
    val deduped = remember(items) { items.distinctBy(::searchResultItemKey) }
    val sections = remember(deduped, sectioned) {
        if (sectioned) searchResultSections(deduped) else listOf(SearchResultSection(null, deduped))
    }
    LazyVerticalGrid(
        columns = GridCells.Adaptive(280.dp),
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(TvDimens.edge),
        horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
        verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
    ) {
        sections.forEach { section ->
            section.kind?.let { kind ->
                item(key = searchResultSectionHeaderKey(kind), span = { GridItemSpan(maxLineSpan) }) {
                    Text(stringResource(kind.titleResourceId), style = VortXTheme.type.sectionTitle)
                }
            }
            items(section.items, key = ::searchResultItemKey) { item -> TvCinemaCard(item, onClick = { onItem(item) }) }
        }
    }
}

/** Home and Library use the same geometry, facts, resume label and long-press behavior. */
@Composable
internal fun TvContinueWatchingRail(
    items: List<MetaItem>,
    onItem: (MetaItem) -> Unit,
    onRemove: (MetaItem) -> Unit,
    onDetails: (MetaItem) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Column(modifier = Modifier.padding(horizontal = TvDimens.edge)) {
            Text("Pick up where you left off", style = VortXTheme.type.eyebrow)
            Text("Continue Watching", style = VortXTheme.type.sectionTitle)
        }
        ContinueShelfHeader("continue", tv = true)
        BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
            // Library's TV rail is measured at the point where it is rendered. The card itself retains the
            // 390-unit Apple baseline on a normal TV, but this measured width bounds split-screen/narrow TV
            // layouts without changing its artwork, resume, focus or remove semantics.
            val viewportWidth = maxWidth.value
            LazyRow(
                contentPadding = PaddingValues(horizontal = TvDimens.edge),
                horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
            ) {
                railItems(tvHomeItems(items), key = ::tvHomeItemKey) { item ->
                    TvCinemaCard(
                        item,
                        onClick = { onItem(item) },
                        viewportWidth = viewportWidth,
                        continueWatching = true,
                        onDetails = { onDetails(item) },
                        onRemoveFromContinueWatching = { onRemove(item) },
                    )
                }
            }
        }
    }
}
