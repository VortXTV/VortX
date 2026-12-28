package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.key
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.metadata.LocalizedMetadataStore
import com.vortx.android.metadata.PosterArtwork
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.home.isHomeContinue
import com.vortx.android.home.isRecommendationRow
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.trailer.offersReadOnlyTrailers
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.PosterViewportGeometryPolicy
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlass

internal val LocalSavedPosters = compositionLocalOf<Set<Pair<String, String>>> { emptySet() }

/** One observer per shell. A replacement picker publication starts empty, even on the same profile. */
@Composable
internal fun rememberSavedPosters(repo: CatalogRepository, roster: AdmittedPickerRoster?): Set<Pair<String, String>> {
    if (repo !is NativeCatalogRepository || roster == null || roster.needsSelection ||
        roster.profiles.singleOrNull { it.id == roster.activeID }?.isKids != false) return emptySet()
    return key(repo, roster) {
        val updates = remember { repo.savedPosterUpdates(roster.mount, roster.activeID) }
        updates.collectAsStateWithLifecycle(initialValue = emptySet()).value
    }
}

@Composable
internal fun BoxScope.SavedPosterBadge(type: String, id: String) {
    if ((type to id) !in LocalSavedPosters.current) return
    Icon(
        imageVector = VortXIcons.bookmarkFill,
        contentDescription = "Saved in Library",
        tint = Color.White,
        modifier = Modifier.align(Alignment.TopEnd).padding(top = 36.dp, end = 6.dp)
            .size(22.dp).background(VortXTheme.colors.control, CircleShape).padding(3.dp),
    )
}

/// [PosterCard]'s `art` slot loads catalog posters through the app-wide Coil image loader.
/// If the localized or ratings image fails, it can still show the original provider's image.
///
/// When [id] is supplied it routes the poster URL through [PosterArtwork] (the Kotlin port of Apple's
/// poster router): a localized-title poster override first (item 9, gated off for English), then the
/// baked-rating poster service (poster.vortx.tv / ERDB, default on) with the original art carried as
/// `fb=` for fail-soft. A [CardRatingBadge] is overlaid ONLY when the visible art is NOT itself baked
/// (a non-`tt`/`tmdb` id, or the feature off), so a baked poster is never double-badged.
@Composable
fun BoxScope.PosterArt(
    posterUrl: String?,
    title: String,
    id: String? = null,
    type: String = "movie",
    showRatingBadge: Boolean = true,
    fallbackUrl: String? = null,
    fallbackIMDb: String? = null,
) {
    // Observe the localized-metadata store so a poster override that resolves after first paint re-renders.
    val l10nEntries by LocalizedMetadataStore.entries.collectAsStateWithLifecycle()
    val localizedPoster = remember(id, l10nEntries) { id?.let { LocalizedMetadataStore.poster(it) } }
    val base = localizedPoster?.takeIf(String::isNotBlank) ?: posterUrl?.takeIf(String::isNotBlank)
    val landscapeCard = LocalPosterCardLandscape.current
    val resolved = if (id != null && !landscapeCard) PosterArtwork.poster(id, base) else base

    FallbackArtwork(
        urls = listOf(resolved, base, posterUrl, fallbackUrl),
        contentDescription = title.displayLabel(),
        modifier = Modifier.fillMaxSize(),
        placeholder = { DefaultPosterArt(title) },
    )
    // The rating badge sits over CLEAN art only: when the active provider will actually bake a rating onto
    // this id's poster, suppress it (no double badge). Placed top-start so it never collides with the
    // watched checkmark (top-end) or the Continue-Watching progress track (bottom).
    if (showRatingBadge && id != null && (id.startsWith("tt") || fallbackIMDb != null)) {
        CardRatingBadge(
            id = id,
            type = type,
            fallbackIMDb = fallbackIMDb,
            active = if (landscapeCard) PosterArtwork.bakesRatings else !PosterArtwork.bakesRatings(forId = id),
            modifier = Modifier.align(Alignment.TopStart).padding(6.dp).padding(end = 28.dp),
        )
    }
    if (id != null) SavedPosterBadge(type, id)
}

/** Wide Cinema art with a readable poster inset when the provider supplied only portrait artwork. */
@Composable
fun BoxScope.CinemaLandscapeArt(item: MetaItem, showStatus: Boolean = true) {
    val backdrop = cinemaLandscapeArtwork(item).takeIf { !item.background.isNullOrBlank() }
    val poster = item.poster?.trim()?.takeIf { it.isNotEmpty() && it != backdrop?.trim() }
    val scrim = if (item.resumeLabel != null) VortXGlass.episodeShade
        else Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.45f)))
    ArtworkOverFallback(
        preferred = listOf(backdrop),
        contentDescription = null,
        fallback = {
            FallbackArtwork(
                urls = listOf(poster),
                contentDescription = null,
                modifier = Modifier.fillMaxSize(),
                placeholder = { DefaultPosterArt(item.name) },
            )
            if (poster != null) {
                FallbackArtwork(
                    urls = listOf(poster),
                    contentDescription = null,
                    modifier = Modifier.align(Alignment.Center).fillMaxHeight().aspectRatio(2f / 3f),
                    contentScale = ContentScale.Fit,
                )
            }
            Box(Modifier.fillMaxSize().background(scrim))
        },
        preferredOverlay = { Box(Modifier.fillMaxSize().background(scrim)) },
    )
    item.resumeLabel?.takeIf { showStatus }?.let { label ->
        Badge(label, modifier = Modifier.align(Alignment.BottomEnd).padding(8.dp), style = BadgeStyle.Status)
    }
    // The wide art here is never baked, so the title's scores ride on it as the live badge.
    if (item.id.startsWith("tt") || item.imdbRating != null) {
        CardRatingBadge(
            id = item.id,
            type = item.type.id,
            fallbackIMDb = item.imdbRating,
            active = PosterArtwork.badgesBackdrops,
            modifier = Modifier.align(Alignment.TopStart).padding(6.dp).padding(end = 28.dp),
        )
    }
    SavedPosterBadge(item.type.id, item.id)
}

/// Eyebrow kicker + section title, the shared header for every rail (DESIGN-SYSTEM.md §2 typography
/// "eyebrow"/"section title" roles) — the same two-line editorial header the tvOS `RailHeader` uses,
/// so rows read with hierarchy, not a flat list of titles.
@Composable
fun RailHeader(title: String, eyebrow: String? = null, modifier: Modifier = Modifier) {
    Column(modifier = modifier.padding(start = VortXTheme.spacing.edge, bottom = VortXTheme.spacing.sm)) {
        if (eyebrow != null) {
            androidx.compose.material3.Text(text = eyebrow.displayLabel().uppercase(), style = VortXTheme.type.eyebrow)
        }
        androidx.compose.material3.Text(text = title.displayLabel(), style = VortXTheme.type.sectionTitle,
            modifier = Modifier.semantics { heading() })
    }
}

internal fun showEmptyCatalogContinuation(catalog: Catalog, nativeMode: Boolean = true): Boolean =
    nativeMode && catalog.hasNextPage && (catalog.items.isEmpty() || catalog.pagePrompt != null)

internal fun posterMenuFor(catalog: Catalog): PosterCardMenu = when {
    catalog.readOnly -> PosterCardMenu.NONE
    isHomeContinue(catalog.id) -> PosterCardMenu.CONTINUE_WATCHING
    else -> PosterCardMenu.CATALOG
}

/// A titled horizontal rail of [PosterCard]s, the core building block of Home and Discover. [eyebrow]
/// adds the editorial kicker over the title (e.g. "Pick up where you left off" on Continue Watching).
@Composable
fun PosterRail(
    catalog: Catalog,
    onItem: (MetaItem) -> Unit,
    onRemoveFromContinueWatching: ((MetaItem) -> Unit)? = null,
    eyebrow: String? = null,
    onEndReached: (() -> Unit)? = null,
    onSeeAll: (() -> Unit)? = null,
    onQuickView: ((MetaItem) -> Unit)? = null,
    modifier: Modifier = Modifier,
    rowLandscape: Boolean? = null,
    onContinueDetails: (MetaItem) -> Unit = onItem,
) {
    // Poster width preset (item 5): the rail card width follows the user's Poster Style choice (Balanced
    // = 168dp compact / 224dp regular), read live so a change re-lays out the rail. Also enqueue this page
    // of ids for a localized-metadata resolve (item 9), a cheap no-op for English / when the feature is off.
    val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val watch = LocalHomeWatch.current
    val menu = if (catalog.offersReadOnlyTrailers()) PosterCardMenu.TRAILER_ONLY else posterMenuFor(catalog)
    val edits = LocalHomeRecommendations.current?.takeIf { catalog.isRecommendationRow() }
    val releaseDay = LocalHomeReleaseDay.current
    LaunchedEffect(catalog.items, releaseDay) {
        if (releaseDay == null && !catalog.readOnly && !isHomeContinue(catalog.id)) {
            val ids = catalog.items.mapNotNull { if (it.serverTitleOnly) null else it.id }
            if (ids.isNotEmpty()) LocalizedMetadataStore.resolve(ids)
        }
    }
    Column(modifier = modifier) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            RailHeader(title = catalog.title, eyebrow = eyebrow, modifier = Modifier.weight(1f))
            onSeeAll?.let { seeAll ->
                androidx.compose.material3.TextButton(
                    onClick = seeAll,
                    modifier = Modifier.padding(end = VortXTheme.spacing.edge),
                ) { androidx.compose.material3.Text("See all") }
            }
        }
        if (isHomeContinue(catalog.id) && !catalog.readOnly) ContinueShelfHeader(catalog.id, tv = false)
        catalog.statusMessage?.let { message ->
            androidx.compose.material3.Text(message, style = VortXTheme.type.label,
                modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
        }
        if (onEndReached != null && showEmptyCatalogContinuation(catalog)) {
            androidx.compose.material3.TextButton(onClick = onEndReached, modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) {
                androidx.compose.material3.Text(catalog.pagePrompt?.label ?: "Continue catalog")
            }
        }
        // Measure the actual rail viewport so compact phones/narrow tablets use the compact ladder while
        // regular tablets use the Apple-aligned regular ladder. Catalog and Continue Watching share a width
        // when they share an orientation; CW additionally carries its landscape, progress and action semantics.
        BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
            val cardKind = if (isHomeContinue(catalog.id)) {
                PosterViewportGeometryPolicy.CardKind.CONTINUE_WATCHING
            } else {
                PosterViewportGeometryPolicy.CardKind.CATALOG
            }
            val geometry = PosterViewportGeometryPolicy.resolve(
                viewportWidth = maxWidth.value,
                widthPreset = posterStyle.width,
                surface = PosterViewportGeometryPolicy.Surface.TOUCH,
                cardKind = cardKind,
                landscape = (rowLandscape ?: posterStyle.landscape) || cardKind == PosterViewportGeometryPolicy.CardKind.CONTINUE_WATCHING,
            )
            val rowState = androidx.compose.foundation.lazy.rememberLazyListState()
            BrowseMotion(rowState) {
            LazyRow(
                state = rowState,
                contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
                horizontalArrangement = Arrangement.spacedBy(geometry.cardGap.dp),
            ) {
                itemsIndexed(catalog.items, key = { index, item ->
                    if (catalog.id.startsWith("search-rail:")) com.vortx.android.ui.search.indexedSearchResultKey(index, item)
                    else "${item.type.name}|${item.id}"
                }) { index, item ->
                    if (onEndReached != null && catalog.pagePrompt == null && index == catalog.items.lastIndex) {
                        LaunchedEffect(catalog.engineIndex, catalog.items.size, item.type, item.id) {
                            onEndReached()
                        }
                    }
                    val continueWatching = isHomeContinue(catalog.id)
                    val card = if (continueWatching && !catalog.readOnly) continueCard(item, tv = false) else null
                    val movieFocus = rememberMovieFocus(item, inCatalog = releaseDay == null && !continueWatching && !catalog.readOnly)
                    val edition = com.vortx.android.ui.search.searchEditionLine(item)
                    RecommendationPoster(item, edits, Modifier.width(geometry.cardWidth.dp)) {
                        PosterCard(
                            title = item.name,
                            subtitle = item.continueWatchingUnavailableMessage ?: cinemaCardFacts(item),
                            editionLabel = edition.takeIf { item.continueWatchingUnavailableMessage == null },
                            onClick = {
                                if (watch.canOpen(catalog) && releaseDay?.accepts(item) != false && edits?.current() != false) {
                                    movieFocus?.open(); onItem(item)
                                }
                            },
                            // Continue Watching items carry a watched fraction; the card draws its accent
                            // progress track for them (null on plain catalog items = no track).
                            moviePlayItem = item.takeUnless { continueWatching },
                            progress = item.progress,
                            watched = item.watched || watch?.board?.dimmed(releaseDay?.source(item) ?: catalog, item) == true,
                            menuItem = item.takeIf { menu != PosterCardMenu.NONE },
                            menu = menu,
                            onDetails = if (menu == PosterCardMenu.CONTINUE_WATCHING) ({ onContinueDetails(item) }) else null,
                            onRemoveFromContinueWatching = if (
                                menu == PosterCardMenu.CONTINUE_WATCHING && onRemoveFromContinueWatching != null
                            ) ({ onRemoveFromContinueWatching(item) }) else null,
                            onQuickView = onQuickView?.let { quickView -> { quickView(item) } },
                            art = {
                                if (releaseDay != null || catalog.id == HOME_RECENT_ID) HomeHistoryArt(item)
                                else if (item.serverTitleOnly) DefaultPosterArt(item.name)
                                else if (card != null) ContinueShelfArt(item, card) { CinemaLandscapeArt(item, showStatus = false) }
                                else if (continueWatching) CinemaLandscapeArt(item)
                                else if (rowLandscape == true) CinemaLandscapeArt(item, showStatus = false)
                                else PosterArt(item.poster, item.name, id = item.id, type = item.type.id,
                                    fallbackUrl = item.background, fallbackIMDb = item.imdbRating)
                                if (!continueWatching) TraktWatchedBadge(item)
                            },
                            cinema = true,
                            landscape = if (continueWatching) true else rowLandscape,
                            reserveLabelSpace = continueWatching,
                            showLabels = card?.options?.labels,
                            description = card?.notes,
                            // The policy width is the artwork/card width. Keep the inter-card rhythm in the
                            // LazyRow arrangement so the measured card never loses pixels to an end inset.
                            modifier = Modifier.width(geometry.cardWidth.dp).then(movieFocus?.modifier ?: Modifier)
                                .then(if (edition != null) Modifier.semantics { contentDescription = "${item.name.displayLabel()}, $edition" }
                                    else if (card != null) Modifier.semantics { contentDescription = card.accessibleName } else Modifier),
                        )
                    }
                }
            }
            }
        }
    }
}

/// Skeleton rail shown while add-ons are still answering — the shimmer loading state (DESIGN-SYSTEM.md
/// §3 "skeleton shimmer for loading, never a bare spinner as the whole state").
@Composable
fun LoadingRail(title: String = "Loading your library", modifier: Modifier = Modifier) {
    Column(modifier = modifier) {
        RailHeader(title = title)
        LazyRow(contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge)) {
            items(List(6) { it }) {
                androidx.compose.foundation.layout.Box(
                    modifier = Modifier
                        .width(124.dp)
                        .padding(end = VortXTheme.spacing.sm)
                        .aspectRatio(2f / 3f)
                        .clip(VortXShapes.card)
                        .shimmer(),
                )
            }
        }
    }
}

/// The badge edge distinguishes quality from neutral and status labels.
enum class BadgeStyle { Neutral, Status, Quality }

/// A small capsule label, e.g. the add-on name or a "TORRENT" tag on a source row: now the VortX glass
/// badge (warm translucent fill, lit top edge) rather than a flat `surface2` pill. It is chrome only,
/// used on source / episode rows and the sources list, NEVER painted over poster or backdrop art.
@Composable
fun Badge(text: String, modifier: Modifier = Modifier, style: BadgeStyle = BadgeStyle.Neutral) {
    val colors = VortXTheme.colors
    val tint = colors.control
    androidx.compose.material3.Text(
        text = text.displayLabel().uppercase(),
        style = VortXTheme.type.eyebrow.copy(
            color = colors.textPrimary,
            shadow = if (style == BadgeStyle.Status) VortXGlass.inkShadow else null,
            fontWeight = FontWeight.SemiBold,
        ),
        modifier = modifier
            .then(
                when (style) {
                    BadgeStyle.Neutral -> Modifier.vortxGlass(
                        shape = VortXShapes.pill,
                        fillAlpha = VortXGlass.badgeFillAlpha,
                        shadow = VortXGlass.Shadow.flat,
                    )
                    BadgeStyle.Status -> Modifier.background(tint, VortXShapes.pill)
                    BadgeStyle.Quality -> Modifier
                        .background(tint, VortXShapes.pill)
                        .border(1.dp, colors.accent, VortXShapes.pill)
                },
            )
            .padding(horizontal = 10.dp, vertical = 4.dp),
    )
}
