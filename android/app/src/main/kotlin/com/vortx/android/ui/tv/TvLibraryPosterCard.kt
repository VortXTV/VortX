package com.vortx.android.ui.tv

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenuItem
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.ui.components.CardTrailerMenu
import com.vortx.android.ui.components.MoviePlayBadge
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.theme.VortXTheme

/// A D-pad-focusable Library poster tile with a long-press quick-action menu, the 10-foot analogue of
/// Apple `SourcesTV/LibraryView.swift`'s `.contextMenu(menu: .library)` on the focused card: press-and-hold
/// Select opens Mark as Watched / Mark as Unwatched / Remove from Library. It reuses the SAME [PosterArt]
/// slot + tv `Surface` focus model as [TvPosterCard]; the library-specific menu is why it is a dedicated
/// tile rather than [TvPosterCard] (whose menu is fixed to the Catalog / Continue-Watching cases).
///
/// [onFocused] drives the Library hero off the focused tile; [onRemove] fires the engine remove
/// ([com.vortx.android.ui.viewmodel.LibraryViewModel.remove]); [onMarkWatched] flips the whole-title watched
/// flag through the repository's card-level mark (the engine's `MetaItemMarkAsWatched`).
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvLibraryPosterCard(
    item: MetaItem,
    onClick: () -> Unit,
    onFocused: () -> Unit,
    onRemove: (com.vortx.android.integrations.TrackerLibraryChoice?) -> Unit,
    onMarkWatched: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    focusRequester: FocusRequester? = null,
    timeLabel: String? = null,
) {
    val colors = VortXTheme.colors
    val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val layout = TvPosterLayoutPolicy.layout(posterStyle)
    val cardShape = if (layout.cornerRadius == 0.dp) RectangleShape else RoundedCornerShape(layout.cornerRadius)
    var focused by remember { mutableStateOf(false) }
    var menuOpen by remember(item) { mutableStateOf(false) }
    val trailerTrigger = focusRequester ?: remember(item) { FocusRequester() }
    var removing by remember(item) { mutableStateOf(false) }
    if (removing) com.vortx.android.ui.components.TrackerLibraryRemoval(item, { removing = false }, onRemove)
    Column(modifier = modifier.fillMaxWidth()) {
        CardTrailerMenu(item, menuOpen, onDismiss = { menuOpen = false }, trigger = trailerTrigger) {
            DropdownMenuItem(
                text = { Text(stringResource(R.string.library_action_mark_watched)) },
                onClick = {
                    menuOpen = false
                    onMarkWatched(true)
                },
            )
            DropdownMenuItem(
                text = { Text(stringResource(R.string.library_action_mark_unwatched)) },
                onClick = {
                    menuOpen = false
                    onMarkWatched(false)
                },
            )
            DropdownMenuItem(
                text = { Text(stringResource(R.string.library_action_remove)) },
                onClick = {
                    menuOpen = false
                    removing = true
                },
            )
        }
        Surface(
            onClick = onClick,
            onLongClick = { menuOpen = true },
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(layout.aspectRatio)
                .semantics { contentDescription = timeLabel?.let { "${item.name.displayLabel()}, $it" } ?: item.name.displayLabel() }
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
            TvPosterArt(item = item, landscape = posterStyle.landscape)
            if (item.watched) {
                Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)))
                Icon(
                    imageVector = VortXIcons.checkmarkCircle,
                    contentDescription = stringResource(R.string.library_watched_badge),
                    tint = colors.accentBright,
                    modifier = Modifier.align(Alignment.TopEnd).padding(8.dp).size(24.dp),
                )
            }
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
        }
        if (timeLabel != null) Text(timeLabel, style = VortXTheme.type.label, color = colors.textSecondary)
    }
}
