package com.vortx.android.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.prefs.PosterStylePreferences
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.graphics.toArgb
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXMotion
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxShadow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

enum class PosterCardMenu {
    NONE,
    TRAILER_ONLY,
    CATALOG,
    CONTINUE_WATCHING,
}

/// True while a [PosterCard] draws its art at 16:9. A portrait poster cropped to 16:9 loses the baked rating
/// block at its foot, so [PosterArt] then shows the clean poster with the live rating badge instead.
val LocalPosterCardLandscape = staticCompositionLocalOf { false }

/// The canonical poster card (DESIGN-SYSTEM.md §3 "Poster card"): 2:3 art, card radius, `rest` shadow,
/// title below in label style. Press/focus: lift + scale(~1.03) + glow + title brightens to
/// textPrimary. [watched] dims the art and shows a check badge; [progress] (0f..1f, null = not in
/// progress) draws a 3px accent track under the art. [art] is a placeholder-friendly slot — until Coil
/// lands, it defaults to [DefaultPosterArt]; a real image loader drops in behind the same slot
/// with no call-site changes.
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun PosterCard(
    title: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    watched: Boolean = false,
    progress: Float? = null,
    enabled: Boolean = true,
    /// The catalog item behind this card, for the long-press quick-action menu (Mark as Watched /
    /// Mark as Unwatched / Add to Library). Null (the default) attaches no menu, so a plain card
    /// keeps its tap-only behavior -- the exact contract of Apple's `PosterContextMenu` `.none`
    /// case (iOSRootView.swift:4222). Actions fire straight at the app's one [com.vortx.android.
    /// data.CatalogRepository] (the Android twin of the menu firing at `CoreBridge.shared`); the
    /// affected surfaces refresh on their own through the repository's ctx tick.
    menuItem: MetaItem? = null,
    menu: PosterCardMenu = if (menuItem == null) PosterCardMenu.NONE else PosterCardMenu.CATALOG,
    onDetails: (() -> Unit)? = null,
    onRemoveFromContinueWatching: (() -> Unit)? = null,
    onQuickView: (() -> Unit)? = null,
    /** Touch presentation opts into the direct-accent cinema frame; TV retains its focus/elevation style. */
    cinema: Boolean = false,
    /** Cinema result/CW frames are wide even when the general poster preset remains portrait. */
    landscape: Boolean? = null,
    showLabels: Boolean? = null,
    description: String? = null,
    reserveLabelSpace: Boolean = false,
    moviePlayItem: MetaItem? = null,
    /** The search edition line already contains validated, isolated labels. */
    editionLabel: String? = null,
    art: @Composable BoxScope.() -> Unit = { DefaultPosterArt(title) },
) {
    val colors = VortXTheme.colors
    // Poster Style presentation prefs (item 5), on Apple's exact keys: corner-radius preset, hide-labels,
    // and the landscape 16:9 vs portrait 2:3 aspect. Reading the live StateFlow re-lays the card out the
    // moment a preset changes in the Poster Style screen.
    val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val cardShape = RoundedCornerShape(posterStyle.radius.radius)
    val aspect = if (landscape ?: posterStyle.landscape) 16f / 9f else 2f / 3f
    val interactionSource = remember { MutableInteractionSource() }
    val pressed by interactionSource.collectIsPressedAsState()
    val reduced = VortXTheme.reducedMotion
    val active = pressed && enabled
    val scale by animateFloatAsState(
        targetValue = if (active) VortXMotion.POSTER_FOCUS_SCALE else 1f,
        animationSpec = VortXMotion.heroAware(reduced),
        label = "posterScale",
    )
    val elevationSpec = if (active) VortXTheme.elevation.glow(colors.accent) else VortXTheme.elevation.rest

    val hasMenu = menuItem != null && menu != PosterCardMenu.NONE &&
        (menu != PosterCardMenu.TRAILER_ONLY || canOfferCardTrailer(menuItem))
    var menuOpen by remember(menuItem, menu, LocalHomeReleaseDay.current) { mutableStateOf(false) }
    val appContext = LocalContext.current.applicationContext

    Column(
        modifier = modifier
            .scale(scale)
            .combinedClickable(
                enabled = enabled,
                interactionSource = interactionSource,
                indication = null,
                onClick = onClick,
                // Long-press opens the quick-action menu only when a [menuItem] is attached; a card
                // without one behaves exactly as before (combinedClickable with a null onLongClick
                // is a plain clickable).
                onLongClickLabel = if (hasMenu && menu == PosterCardMenu.TRAILER_ONLY)
                    stringResource(R.string.card_play_trailer) else null,
                onLongClick = if (hasMenu) {
                    { menuOpen = true }
                } else {
                    null
                },
            ),
    ) {
        if (menuItem != null && hasMenu) {
            PosterQuickActionMenu(
                item = menuItem,
                menu = menu,
                expanded = menuOpen,
                onDismiss = { menuOpen = false },
                onDetails = onDetails,
                onRemoveFromContinueWatching = onRemoveFromContinueWatching,
                onQuickView = onQuickView,
                repository = { (appContext as? VortXApplication)?.catalogRepository },
            )
        }
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(aspect)
                .then(if (cinema) Modifier else Modifier.vortxShadow(elevationSpec, cardShape))
                .clip(cardShape)
                .then(
                    if (cinema) Modifier.border(
                        width = if (active) 2.dp else 1.dp,
                        color = if (active) colors.accent else colors.hairline.copy(alpha = 0.82f),
                        shape = cardShape,
                    ) else Modifier,
                ),
        ) {
            CompositionLocalProvider(LocalPosterCardLandscape provides (landscape ?: posterStyle.landscape)) { art() }
            if (watched) {
                Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)))
                Icon(
                    imageVector = VortXIcons.checkmarkCircle,
                    contentDescription = "Watched",
                    tint = colors.accentBright,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(6.dp)
                        .size(20.dp),
                )
            }
            moviePlayItem?.let { MoviePlayBadge(it) }
            if (progress != null && progress in 0f..1f) {
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .fillMaxWidth()
                        .height(3.dp)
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
        // Hide-labels preset (item 5): the poster art carries the identity, so the title/subtitle rows are
        // dropped when the user opts in. Labels shown is the default, today's look.
        if (showLabels ?: !posterStyle.hideLabels) {
            Text(
                text = title.displayLabel(),
                style = VortXTheme.type.cardTitle.copy(color = if (active) colors.textPrimary else colors.textPrimary.copy(alpha = 0.92f)),
                maxLines = 2,
                minLines = if (reserveLabelSpace) 2 else 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = 6.dp),
            )
            val caption = editionLabel ?: subtitle?.displayLabel()
            if (caption != null) {
                Text(
                    text = caption,
                    style = VortXTheme.type.label.copy(color = colors.textTertiary, fontSize = 12.sp),
                    maxLines = if (description != null || reserveLabelSpace) 2 else 1,
                    minLines = if (reserveLabelSpace) 2 else 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            description?.takeIf(String::isNotBlank)?.let {
                Text(
                    text = it.displayLabel(multiline = true),
                    style = VortXTheme.type.body.copy(color = colors.textSecondary),
                    maxLines = 3,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = 6.dp),
                )
            }
        }
    }
}

/// The card's long-press quick actions, ported from Apple's catalog-card context menu
/// (iOSRootView.swift:4253-4268 `PosterContextMenu.catalog`): Add to Library, Mark as Watched, Mark
/// as Unwatched -- same actions, same order. Watched marks go through the repository's card-level
/// `setCatalogWatched` (the engine's `MetaItemMarkAsWatched`, which creates a temporary library item
/// when none exists), NOT the detail screen's open-meta `setWatched`, because no detail page is open
/// from a card. Fire-and-forget on a process-lifetime scope so a rail scrolling the card out of
/// composition can never cancel the engine write mid-flight.
@Composable
internal fun PosterQuickActionMenu(
    item: MetaItem,
    menu: PosterCardMenu,
    expanded: Boolean,
    onDismiss: () -> Unit,
    onDetails: (() -> Unit)? = null,
    onRemoveFromContinueWatching: (() -> Unit)? = null,
    onQuickView: (() -> Unit)? = null,
    repository: () -> CatalogRepository?,
    trailerTrigger: FocusRequester? = null,
) {
    val releaseDay = LocalHomeReleaseDay.current
    val owner = if (releaseDay == null) null else releaseDay.discoveryOwner ?: LocalHomeWatch.current?.owner
    val targets = if (expanded && menu == PosterCardMenu.CATALOG) trackerCardTargets(item, add = true) else null
    // A null watched flag is the explicit Add to Library action.
    fun fire(watched: Boolean?, choice: com.vortx.android.integrations.TrackerLibraryChoice? = null) {
        val repo = repository() ?: return
        onDismiss()
        posterActionScope.launch {
            try {
                if (choice?.current?.invoke() == false) return@launch
                com.vortx.android.integrations.TrackerLibraryChoice.run(choice) {
                    if (releaseDay == null) {
                        if (watched == null) repo.saveToLibrary(item) else repo.setCatalogWatched(item, watched)
                    } else if (owner != null && repo is NativeCatalogRepository && releaseDay.accepts(item)) {
                        if (watched == null) repo.saveLibraryCard(item, owner) { releaseDay.accepts(item) }
                        else repo.markLibraryCard(item, watched, owner) { releaseDay.accepts(item) }
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // The menu has dismissed. The next owner-scoped update remains authoritative.
            }
        }
    }
    CardTrailerMenu(item, expanded, onDismiss, onlyTrailer = menu == PosterCardMenu.TRAILER_ONLY,
        trigger = trailerTrigger) {
        when (menu) {
            PosterCardMenu.NONE, PosterCardMenu.TRAILER_ONLY -> Unit
            PosterCardMenu.CATALOG -> {
                onQuickView?.let { quickView ->
                    DropdownMenuItem(
                        text = { Text("Quick view") },
                        onClick = { onDismiss(); if (releaseDay?.accepts(item) != false) quickView() },
                    )
                }
                DropdownMenuItem(
                    text = {
                        Text(if (targets == null || targets.names.isEmpty()) "Add to Library"
                            else androidx.compose.ui.res.stringResource(com.vortx.android.R.string.tracker_card_add, targets.names))
                    },
                    onClick = { targets?.confirm { fire(watched = null, choice = it) } },
                )
                DropdownMenuItem(
                    text = { Text("Mark as Watched") },
                    onClick = { fire(watched = true) },
                )
                DropdownMenuItem(
                    text = { Text("Mark as Unwatched") },
                    onClick = { fire(watched = false) },
                )
            }
            PosterCardMenu.CONTINUE_WATCHING -> {
                onDetails?.let { details ->
                    DropdownMenuItem(
                        text = { Text("Details") },
                        onClick = {
                            onDismiss()
                            details()
                        },
                    )
                }
                onRemoveFromContinueWatching?.let { remove ->
                    // Destructive, so it sits behind a separator in the danger colour, as on Apple. It dismisses
                    // the title from Continue Watching only; the saved Library entry and history stay.
                    if (onDetails != null) HorizontalDivider(color = VortXTheme.colors.hairline)
                    DropdownMenuItem(
                        text = { Text("Remove from Continue Watching") },
                        colors = MenuDefaults.itemColors(textColor = VortXTheme.colors.danger),
                        onClick = {
                            onDismiss()
                            remove()
                        },
                    )
                }
            }
        }
    }
}

/// Process-lifetime scope for the quick-action engine writes (the same pattern as the shell's
/// `appScope`): a menu action must complete even if the card leaves composition the next frame, so
/// it must not ride a `rememberCoroutineScope`. SupervisorJob so one failed write cancels nothing
/// else; Dispatchers.Default because the repository calls are JNI + JSON work, never main-thread.
private val posterActionScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

/// Deterministic brand-tinted gradient placeholder, seeded by [title] so a grid of unloaded posters
/// still reads as intentional/varied rather than identical gray boxes (the load-time placeholder
/// behind a real image once Coil lands).
@Composable
fun DefaultPosterArt(title: String) {
    val accent = VortXTheme.colors.accent
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(posterBrush(title, accent)),
    ) {
        Text(
            text = title.displayLabel(),
            style = VortXTheme.type.label.copy(color = Color.White.copy(alpha = 0.92f)),
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.align(Alignment.BottomStart).padding(10.dp),
        )
    }
}

/// Deterministic two-stop gradient from a seed string, hued around the live accent so a whole grid of
/// placeholders stays in the current theme's family while every card still differs.
private fun posterBrush(seed: String, accent: Color): Brush {
    val hsv = FloatArray(3)
    android.graphics.Color.colorToHSV(accent.toArgb(), hsv)
    val h = seed.hashCode()
    val hueShift = ((h ushr 8) % 60) - 30
    val hue = ((hsv[0] + hueShift) % 360f + 360f) % 360f
    val top = Color(android.graphics.Color.HSVToColor(floatArrayOf(hue, 0.45f, 0.30f)))
    val bottom = Color(android.graphics.Color.HSVToColor(floatArrayOf(hue, 0.55f, 0.14f)))
    return Brush.verticalGradient(listOf(top, bottom))
}
