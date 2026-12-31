package com.vortx.android.ui.tv

import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.platform.LocalContext
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.ui.components.canOfferCardTrailer
import com.vortx.android.ui.components.ArtworkOverFallback
import com.vortx.android.ui.components.FallbackArtwork
import com.vortx.android.ui.components.preferredArtworkCandidates
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.model.Catalog
import com.vortx.android.ui.components.MoviePlayBadge
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.HomeHistoryArt
import com.vortx.android.ui.components.LocalHomeReleaseDay
import com.vortx.android.ui.components.LocalHomeWatch
import com.vortx.android.home.isRecommendationRow
import com.vortx.android.ui.components.LocalHomeRecommendations
import com.vortx.android.ui.components.RecommendationAction
import com.vortx.android.ui.components.canOpen
import com.vortx.android.model.StreamSource
import com.vortx.android.metadata.PosterArtwork
import com.vortx.android.ui.components.PosterArt
import com.vortx.android.ui.components.SavedPosterBadge
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.TraktWatchedBadge
import com.vortx.android.ui.components.PosterQuickActionMenu
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.search.SearchResultSection
import com.vortx.android.ui.search.searchResultItemKey
import com.vortx.android.ui.search.searchResultSectionHeaderKey
import com.vortx.android.ui.search.searchResultSections
import com.vortx.android.ui.search.titleResourceId
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.dialogControl
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.artworkDetail
import com.vortx.android.ui.theme.artworkFill

/// A D-pad-focusable poster tile for the TV Home rows, built on androidx.tv's `Surface` so focus brings
/// the couch-scale affordances for free: it scales up ([TvDimens.focusScale]), lights an accent-bright
/// ring, and fires [onClick] on the D-pad center key -- none of which a phone touch card needs. Reuses the
/// SAME [PosterArt] slot every phone poster goes through (Coil art with the brand-tinted placeholder
/// fallback), so there is no second image path. [onFocused] fires whenever this tile takes focus, letting
/// the Home screen drive its cinematic backdrop off whatever the viewer is pointing at. [focusRequester],
/// when set, lets the screen seed initial focus on the first tile.
/// [width] fixes the tile width for a horizontal browse row (the Home rails), or `null` to fill the parent
/// cell when [width] is null so the SAME tile also tessellates a [TvPosterGrid] (Discover / Library / Search)
/// without a second
/// poster component.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvPosterCard(
    item: MetaItem,
    onClick: () -> Unit,
    onFocused: () -> Unit,
    modifier: Modifier = Modifier,
    focusRequester: FocusRequester? = null,
    width: Dp? = Dp.Unspecified,
    menu: PosterCardMenu = PosterCardMenu.NONE,
    onDetails: (() -> Unit)? = null,
    onRemoveFromContinueWatching: (() -> Unit)? = null,
    showTraktHistory: Boolean = false,
    homeCatalog: Catalog? = null,
    rowLandscape: Boolean? = null,
    onNotInterested: (() -> Unit)? = null,
) {
    val watch = LocalHomeWatch.current
    val releaseDay = LocalHomeReleaseDay.current
    val edits = LocalHomeRecommendations.current?.takeIf { homeCatalog?.isRecommendationRow() == true }
    val colors = VortXTheme.colors
    val profileStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val posterStyle = if (rowLandscape == null) profileStyle else profileStyle.copy(landscape = rowLandscape)
    val layout = TvPosterLayoutPolicy.layout(posterStyle)
    val cardShape = if (layout.cornerRadius == 0.dp) RectangleShape else RoundedCornerShape(layout.cornerRadius)
    val appContext = LocalContext.current.applicationContext
    var focused by remember { mutableStateOf(false) }
    val edition = com.vortx.android.ui.search.searchEditionLine(item)
    val cardMenu = if (menu == PosterCardMenu.NONE && canOfferCardTrailer(item)) PosterCardMenu.TRAILER_ONLY else menu
    var menuOpen by remember(item, releaseDay) { mutableStateOf(false) }
    val trailerTrigger = focusRequester ?: remember(item) { FocusRequester() }
    Column(
        modifier = modifier.then(
            when {
                width == null -> Modifier.fillMaxWidth()
                width == Dp.Unspecified -> Modifier.width(layout.width)
                else -> Modifier.width(width)
            },
        ),
    ) {
        if (cardMenu != PosterCardMenu.NONE) {
            PosterQuickActionMenu(
                item = item,
                menu = cardMenu,
                expanded = menuOpen,
                onDismiss = { menuOpen = false },
                trailerTrigger = trailerTrigger,
                onDetails = onDetails,
                onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                repository = { (appContext as? VortXApplication)?.catalogRepository },
            )
        }
        Surface(
            onClick = { if (watch.canOpen(homeCatalog) && releaseDay?.accepts(item) != false && edits?.current() != false) onClick() },
            onLongClick = if (cardMenu != PosterCardMenu.NONE) ({ menuOpen = true }) else null,
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(layout.aspectRatio)
                .semantics { contentDescription = if (edition == null) item.name.displayLabel() else "${item.name.displayLabel()}, $edition" }
                .onFocusChanged {
                    focused = it.isFocused
                    if (it.isFocused) onFocused()
                }
                .focusRequester(trailerTrigger),
            shape = ClickableSurfaceDefaults.shape(shape = cardShape),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                contentColor = colors.textPrimary,
                focusedContainerColor = colors.control,
                focusedContentColor = colors.textPrimary,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = TvDimens.focusScale),
            border = ClickableSurfaceDefaults.border(
                focusedBorder = Border(
                    border = BorderStroke(TvDimens.focusBorder, colors.accentBright),
                    shape = cardShape,
                ),
            ),
        ) {
            if (releaseDay != null || homeCatalog?.id == HOME_RECENT_ID) HomeHistoryArt(item)
            else TvPosterArt(item = item, landscape = posterStyle.landscape)
            if (showTraktHistory) TraktWatchedBadge(item)
            if (item.watched || homeCatalog != null && watch?.board?.dimmed(releaseDay?.source(item) ?: homeCatalog, item) == true) {
                Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)))
                Icon(
                    imageVector = VortXIcons.checkmarkCircle,
                    contentDescription = "Watched",
                    tint = colors.accentBright,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                        .size(24.dp),
                )
            }
            // Continue Watching items carry a watched fraction; draw the accent progress track under the
            // art the same way the phone [com.vortx.android.ui.components.PosterCard] does.
            MoviePlayBadge(item)
            val progress = item.progress
            if (progress != null && progress in 0f..1f) {
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .fillMaxWidth()
                        .height(4.dp)
                        .background(colors.surface3.copy(alpha = 0.6f)),
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth(progress.coerceIn(0f, 1f))
                            .fillMaxSize()
                            .background(colors.accent),
                    )
                }
            }
        }
        if (layout.showLabels) {
            Text(
                text = item.name.displayLabel(),
                style = VortXTheme.type.cardTitle.copy(
                    color = if (focused) colors.textPrimary else colors.textPrimary.copy(alpha = 0.85f),
                ),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = 8.dp),
            )
            val subtitle = edition ?: (item.caption ?: listOfNotNull(item.year, item.type.label)
                .joinToString(" · ")).displayLabel()
            if (subtitle.isNotBlank()) {
                Text(
                    text = subtitle,
                    style = VortXTheme.type.label.copy(color = colors.textTertiary),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (onNotInterested != null) RecommendationAction(item, onNotInterested)
        else if (edits != null) RecommendationAction(item, { edits.hide(item) }, onFocused = onFocused)
    }
}

/// A D-pad-focusable source row for the TV Detail page's stream list. Same tv `Surface` focus model as the
/// poster tile (scale + accent ring + D-pad-center click), tuned flatter for a list row. Tapping it plays
/// that specific source through [DetailViewModel.play].
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvSourceRow(
    source: StreamSource,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    focusRequester: FocusRequester? = null,
) {
    val colors = VortXTheme.colors
    val fill = colors.artworkFill(VortXGlass.sourceFillAlpha)
    Surface(
        onClick = onClick,
        modifier = modifier
            .fillMaxWidth()
            .vortxControlLift(VortXShapes.control)
            .then(if (focusRequester != null) Modifier.focusRequester(focusRequester) else Modifier),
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
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.textPrimary),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp)) {
            Text(
                text = source.title.displayLabel(),
                style = VortXTheme.type.body.copy(color = colors.textPrimary),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            val meta = listOfNotNull(
                source.quality?.displayLabel(),
                source.addon.displayLabel(),
                if (source.isTorrent) "TORRENT" else null,
            ).joinToString(" · ")
            if (meta.isNotBlank()) {
                Text(
                    text = meta,
                    style = VortXTheme.type.label.copy(color = colors.artworkDetail),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = 2.dp),
                )
            }
            source.description?.takeIf { it.isNotBlank() }?.let {
                Text(
                    text = it.displayLabel(),
                    style = VortXTheme.type.label.copy(color = colors.artworkDetail),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/// The primary Watch/Resume call-to-action on the TV Detail page: a focusable accent pill that runs
/// [DetailViewModel.playBest]. Focus brightens the outline and scales it up.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvPlayButton(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    focusRequester: FocusRequester? = null,
) {
    val colors = VortXTheme.colors
    val action = colors.glassAction()
    val ink = if (enabled) action.ink else colors.artworkDetail
    Surface(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.vortxControlLift(VortXShapes.pill)
            .then(if (focusRequester != null) Modifier.focusRequester(focusRequester) else Modifier),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.pill),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = action.fill,
            contentColor = ink,
            focusedContainerColor = action.fill,
            focusedContentColor = ink,
            disabledContainerColor = colors.artworkFill(),
        ),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, colors.accentBright), shape = VortXShapes.pill),
            focusedBorder = Border(BorderStroke(3.dp, ink), shape = VortXShapes.pill),
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.05f),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 28.dp, vertical = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(imageVector = VortXIcons.playFill, contentDescription = null, tint = ink)
            Spacer(Modifier.width(10.dp))
            Text(
                text = label,
                style = VortXTheme.type.body.copy(color = ink, fontWeight = FontWeight.SemiBold),
            )
        }
    }
}

/// Full-bleed cinematic backdrop for the hero band and the detail page. A Coil image when [url] is
/// present, otherwise a deterministic brand-tinted gradient keyed by [seed] so an art-less title (an
/// unloaded preview, a still-hydrating engine row) still reads as an intentional panel rather than a black
/// bar. The caller layers scrims + content over it.
@Composable
fun TvBackdrop(url: String?, seed: String, modifier: Modifier = Modifier, fallbackUrls: List<String?> = emptyList()) {
    val effects = com.vortx.android.ui.prefs.currentVisualEffects()
    FallbackArtwork(
        urls = listOf(url) + fallbackUrls,
        contentDescription = null,
        modifier = modifier.background(backdropBrush(seed, VortXTheme.colors)),
        // Use the measured browsing limit when smaller than the ordinary HD cap.
        maxDecodePx = if (effects.hdArtworkOnly && effects.artworkLimitPx == null) HD_LONG_EDGE_PX else null,
    )
}

private const val HD_LONG_EDGE_PX = 1_920

/// A deterministic two-stop gradient hued around the live accent, seeded by a string so an art-less hero
/// stays in the current theme family. Mirrors the placeholder idea in
/// [com.vortx.android.ui.components.DefaultPosterArt] but sized/toned for a wide backdrop.
private fun backdropBrush(seed: String, colors: com.vortx.android.ui.theme.VortXColors): Brush {
    val hsv = FloatArray(3)
    android.graphics.Color.colorToHSV(colors.accent.toArgb(), hsv)
    val hueShift = ((seed.hashCode() ushr 8) % 40) - 20
    val hue = ((hsv[0] + hueShift) % 360f + 360f) % 360f
    val top = Color(android.graphics.Color.HSVToColor(floatArrayOf(hue, 0.40f, 0.22f)))
    return Brush.verticalGradient(listOf(top, colors.canvas))
}

/// Centered loading state (a bare spinner is acceptable for the TV slice's first paint; the phone shell's
/// skeleton shimmer is a later parity item).
@Composable
fun TvLoading(modifier: Modifier = Modifier) {
    Box(modifier = modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(color = VortXTheme.colors.accent)
    }
}

/// Centered error state with a focusable Retry, so a failed catalog/detail load on TV is a recoverable
/// card rather than a dead black screen.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvError(message: String, onRetry: () -> Unit, modifier: Modifier = Modifier) {
    val colors = VortXTheme.colors
    val retryFocus = remember { FocusRequester() }
    Column(
        modifier = modifier.fillMaxSize().padding(TvDimens.edge),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Text(
            text = message,
            style = VortXTheme.type.body.copy(color = colors.textSecondary),
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.height(TvDimens.rowGap))
        TvPlayButton(
            label = stringResource(R.string.action_retry),
            enabled = true,
            onClick = onRetry,
            focusRequester = retryFocus,
        )
    }
    androidx.compose.runtime.LaunchedEffect(Unit) {
        runCatching { retryFocus.requestFocus() }
    }
}

/// One focusable filter/recent chip for the TV browse surfaces (Discover type/catalog/genre pivots,
/// Library type/sort pivots, Search recents). Same tv `Surface` focus model as the poster/source tiles
/// (accent ring + D-pad-center click), pill-shaped. An accent rim marks the selection so the current pivot
/// reads from the couch. Focus thickens the outline. This is the 10-foot analogue of the phone
/// [com.vortx.android.ui.components.Chip], driven by the SAME option data.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvFilterChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    stateDescription: String? = null,
    enabled: Boolean = true,
    /** Optional leading glyph (the Trailer chip's clapperboard, as on Apple TV). */
    leadingIcon: ImageVector? = null,
    idleAlpha: Float = VortXGlass.pillFillAlpha,
    dialog: Boolean = false,
) {
    val colors = VortXTheme.colors
    val idle = if (dialog && enabled && !selected) colors.dialogControl() else null
    val selection = if (enabled && selected) colors.glassAction(VortXGlass.chipSelectedAlpha) else null
    val fill = idle?.fill ?: selection?.fill ?: colors.artworkFill(idleAlpha)
    val ink = idle?.ink ?: selection?.ink ?: if (enabled) colors.textPrimary else colors.artworkDetail
    val accessibilityStateDescription = stateDescription
    Surface(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.vortxControlLift(VortXShapes.pill).semantics {
            this.selected = selected
            accessibilityStateDescription?.let { this.stateDescription = it }
        },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.pill),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = ink,
            focusedContainerColor = fill,
            focusedContentColor = ink,
            disabledContainerColor = fill,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.05f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, if (selected) colors.accentBright else Color.White.copy(alpha = 0.18f)),
                shape = VortXShapes.pill),
            focusedBorder = Border(
                border = BorderStroke(3.dp, ink),
                shape = VortXShapes.pill,
            ),
        ),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 18.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            leadingIcon?.let { Icon(it, contentDescription = null, tint = ink, modifier = Modifier.size(20.dp)) }
            Text(
                text = label,
                style = VortXTheme.type.label.copy(color = ink),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/// A presentation-only chip descriptor so one [TvChipRow] serves every browse pivot: [value] is the opaque
/// string the caller acts on (a Discover/Library option's `requestJson`, or a Search recent's term).
data class TvChipModel(val label: String, val selected: Boolean, val value: String)

/// A horizontally D-pad-scrolling run of [TvFilterChip]s: the shared shape behind every TV filter row, the
/// analogue of the phone `ChipScrollRow`. [onChipClick] hands back the picked chip so the caller re-dispatches
/// its own `value` (never a reconstruction), exactly as the phone chips echo the engine's own `requestJson`.
@Composable
fun TvChipRow(chips: List<TvChipModel>, onChipClick: (TvChipModel) -> Unit, modifier: Modifier = Modifier) {
    LazyRow(
        modifier = modifier,
        contentPadding = PaddingValues(horizontal = TvDimens.edge),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        itemsIndexed(chips) { _, chip ->
            TvFilterChip(label = chip.label, selected = chip.selected, onClick = { onChipClick(chip) })
        }
    }
}

/// The dense D-pad poster grid shared by TV Discover / Library / Search, the 10-foot analogue of the phone
/// `PosterGrid`. Reuses the SAME [TvPosterCard] tile (width = null so it fills each cell) so there is one
/// poster path across the whole TV surface. [footer] renders a full-width trailing row (Discover's
/// "Load more"). Typed identities are de-duplicated defensively so a page-boundary duplicate cannot collide the
/// grid's `key`, matching the phone grid's belt-and-suspenders guard.
@Composable
fun TvPosterGrid(
    items: List<MetaItem>,
    onItem: (MetaItem) -> Unit,
    emptyHint: String,
    modifier: Modifier = Modifier,
    sectioned: Boolean = false,
    footer: (@Composable () -> Unit)? = null,
) {
    if (items.isEmpty()) {
        TvEmpty(emptyHint, modifier)
        return
    }
    val deduped = remember(items) { items.distinctBy(::searchResultItemKey) }
    val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val layout = TvPosterLayoutPolicy.layout(posterStyle)
    val sections = remember(deduped, sectioned) {
        if (sectioned) searchResultSections(deduped) else listOf(SearchResultSection(null, deduped))
    }
    LazyVerticalGrid(
        columns = GridCells.Adaptive(minSize = layout.width),
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(TvDimens.edge),
        horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
        verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
    ) {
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
                TvPosterCard(item = item, onClick = { onItem(item) }, onFocused = {}, width = null)
            }
        }
        if (footer != null) {
            item(span = { GridItemSpan(maxLineSpan) }) { footer() }
        }
    }
}

/** Uses a supplied wide backdrop in landscape mode, falling back to a safe crop of poster art. */
@Composable
internal fun androidx.compose.foundation.layout.BoxScope.TvPosterArt(item: MetaItem, landscape: Boolean) {
    if (item.serverTitleOnly) {
        com.vortx.android.ui.components.DefaultPosterArt(item.name)
        return
    }
    if (!landscape) {
        PosterArt(item.poster, item.name, id = item.id, type = item.type.id, fallbackIMDb = item.imdbRating)
        return
    }
    val backdrops = preferredArtworkCandidates(
        listOf(PosterArtwork.backdrop(item.id, item.background), item.background), item.poster,
    )
    ArtworkOverFallback(
        preferred = backdrops,
        contentDescription = item.name.displayLabel(),
        fallback = { PosterArt(item.poster, item.name, id = item.id, type = item.type.id, fallbackIMDb = item.imdbRating) },
        preferredOverlay = {
            SavedPosterBadge(item.type.id, item.id)
            if (item.id.startsWith("tt") || item.imdbRating != null) {
                com.vortx.android.ui.components.CardRatingBadge(
                    id = item.id,
                    type = item.type.id,
                    fallbackIMDb = item.imdbRating,
                    active = PosterArtwork.badgesBackdrops,
                    textSize = 15,
                    modifier = Modifier.align(Alignment.TopStart).padding(10.dp).padding(end = 48.dp),
                )
            }
        },
    )
}

/// Centered idle/empty message for a browse surface (an empty catalog, an untyped Search). Non-focusable
/// text, so a screen with nothing to show is a calm hint rather than a dead black panel.
@Composable
fun TvEmpty(message: String, modifier: Modifier = Modifier) {
    Box(modifier = modifier.fillMaxSize().padding(TvDimens.edge), contentAlignment = Alignment.Center) {
        Text(
            text = message,
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            textAlign = TextAlign.Center,
        )
    }
}

/// The 10-foot signed-out prompt (SD-8), the couch analogue of the phone
/// [com.vortx.android.ui.components.SignedOutState]: an account glyph, a title, and one line of guidance
/// pointing at the two ways to sign in. Non-focusable, so a signed-out Search / Discover reads as a calm
/// prompt rather than a dead panel; the Settings surface owns the actual sign-in flow.
@Composable
fun TvSignedOut(modifier: Modifier = Modifier) {
    Column(
        modifier = modifier.fillMaxSize().padding(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(
            imageVector = VortXIcons.account,
            contentDescription = null,
            tint = VortXTheme.colors.accent,
            modifier = Modifier.size(48.dp),
        )
        Text(
            text = stringResource(R.string.account_signed_out_title),
            style = VortXTheme.type.screenTitle,
            textAlign = TextAlign.Center,
        )
        Text(
            text = stringResource(R.string.account_signed_out_message),
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            textAlign = TextAlign.Center,
        )
    }
}
