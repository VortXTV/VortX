package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastAudience
import com.vortx.android.person.CastCredits
import com.vortx.android.person.CastMatchBook
import com.vortx.android.person.CastPage
import com.vortx.android.person.castBasis
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val openedCasts = CastMatchBook()

internal class CastMatchState(
    val page: CastPage, val edits: RecommendationEdits, val admits: (MetaItem) -> Boolean,
)

/** Collect at the Detail level, even when the viewer never scrolls far enough to compose the row. */
@Composable
internal fun rememberCastMatches(
    viewModel: DetailViewModel, detail: MetaDetail?, credits: CastCredits?, mount: PlaybackOwnerToken?,
): CastMatchState? {
    val edits = rememberDetailRecommendations(viewModel) ?: return null
    RecommendationUndo(edits)
    if (mount == null || detail == null || credits == null || viewModel.choosingDownloadSource ||
        detail.type != viewModel.routeType) return null
    val repo = (LocalContext.current.applicationContext as? VortXApplication)?.catalogRepository ?: return null
    val viewer = remember(edits, mount) { CastAudience(edits.snapshot, mount, edits::current) }
    val basis = remember(detail.id, detail.type, detail.name, detail.releaseInfo, detail.cast, detail.castCredits, detail.genres) {
        detail.castBasis()
    }
    fun admitted(): Boolean {
        val current = (viewModel.meta.value as? UiState.Success)?.data ?: return false
        return viewer.current() && viewModel.isRouteAdmissionCurrent() && (current === detail || current.castBasis() == basis)
    }
    var result by remember(viewer, basis, credits) { mutableStateOf<CastPage?>(null) }
    LaunchedEffect(viewer, basis, credits) {
        if (!admitted()) return@LaunchedEffect
        val page = withContext(Dispatchers.Default) { openedCasts.visit(viewer, basis, viewModel.routeId, credits) }
        if (admitted()) result = page
    }
    val page = result?.takeIf { it.current() && admitted() } ?: return null
    return CastMatchState(page, edits) { item ->
        // Re-admit this one exact target at the original viewer boundary immediately before navigation.
        val row = Catalog("cast-match", detail.name, listOf(item))
        admitted() && repo.admitClientHomeRows(listOf(row), viewer.snapshot.owner.native)
            .getOrNull()?.singleOrNull()?.items?.singleOrNull() == item && admitted()
    }
}

@Composable
internal fun CastMatchShelf(
    page: CastPage,
    tv: Boolean,
    onOpen: (MetaItem) -> Unit,
    onHide: ((MetaItem) -> Unit)? = null,
) {
    if (!page.current()) return
    val space = VortXTheme.spacing
    val edge = if (tv) TvDimens.edge else space.edge
    val type = VortXTheme.type
    val colors = VortXTheme.colors
    val inset = Modifier.padding(horizontal = edge)
    var chosen by remember(page) { mutableStateOf(emptyList<String>()) }
    val shown = remember(page, chosen) { page.filtered(chosen) }
    Column(Modifier.fillMaxWidth().padding(top = if (tv) TvDimens.rowGap else 0.dp),
        verticalArrangement = Arrangement.spacedBy(space.sm)) {
        Text(stringResource(R.string.cast_match_title), modifier = inset.semantics { heading() }, style = type.sectionTitle)
        val hint = when {
            !page.hasCast -> R.string.cast_match_no_cast
            page.cards.isEmpty() -> R.string.cast_match_no_titles
            page.performers.size > 1 -> R.string.cast_match_choose
            else -> R.string.cast_match_session
        }
        var hintFocused by remember { mutableStateOf(false) }
        val hintModifier = if (tv && shown.isEmpty()) inset
            .border(2.dp, if (hintFocused) colors.textPrimary else colors.canvas, VortXShapes.control)
            .onFocusChanged { hintFocused = it.isFocused }.focusable().padding(space.xs) else inset
        Text(stringResource(hint), modifier = hintModifier, color = colors.textSecondary, style = type.body)
        if (page.performers.size > 1) {
            LazyRow(Modifier.focusGroup(), contentPadding = PaddingValues(horizontal = edge),
                horizontalArrangement = Arrangement.spacedBy(space.sm)) {
                item {
                    CastFilter(stringResource(R.string.cast_match_all), chosen.isEmpty()) { chosen = emptyList() }
                }
                items(page.performers, key = { it }) { name ->
                    CastFilter(name.displayLabel(), name in chosen) { chosen = page.toggle(chosen, name) }
                }
            }
        }
        if (shown.isEmpty() && chosen.isNotEmpty()) {
            Text(stringResource(R.string.cast_match_no_pair), modifier = inset, style = type.body)
        }
        if (shown.isNotEmpty()) LazyRow(
            modifier = Modifier.focusGroup(),
            contentPadding = PaddingValues(horizontal = edge),
            horizontalArrangement = Arrangement.spacedBy(space.md),
        ) {
            items(shown, key = { it.item.id }) { match ->
                val item = match.item
                val format = stringResource(if (item.type == MediaType.SERIES) R.string.cast_match_series else R.string.cast_match_film)
                val names = (chosen + match.performers).distinct().take(3).joinToString(", ") { it.displayLabel() }
                var focused by remember { mutableStateOf(false) }
                Column(Modifier.width(if (tv) 316.dp else 254.dp)) {
                    Column(
                        Modifier.fillMaxWidth().clip(VortXShapes.card)
                            .background(if (focused) colors.surface3 else colors.surface1)
                            .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, VortXShapes.card)
                            .onFocusChanged { focused = it.isFocused }
                            .clickable(role = Role.Button, onClickLabel = stringResource(R.string.cast_match_open)) {
                                if (page.accepts(match)) onOpen(item)
                            }.padding(space.md),
                        verticalArrangement = Arrangement.spacedBy(space.sm),
                    ) {
                        Text(listOfNotNull(format, item.year).joinToString(" · "), style = type.label, color = colors.textSecondary)
                        Text(item.name.displayLabel(), style = if (tv) type.sectionTitle else type.cardTitle)
                        Text(stringResource(R.string.cast_match_with, names), style = type.body)
                        if (match.genres.isNotEmpty()) Text(
                            stringResource(R.string.cast_match_genres, match.genres.joinToString(", ") { it.displayLabel() }),
                            style = type.label, color = colors.textSecondary,
                        )
                    }
                    if (onHide != null) RecommendationAction(item, { if (page.accepts(match)) onHide(item) })
                }
            }
        }
    }
}

@Composable
private fun CastFilter(name: String, active: Boolean, toggle: () -> Unit) {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    Text(
        name,
        modifier = Modifier.heightIn(min = 48.dp).clip(VortXShapes.pill)
            .background(if (active) colors.accent else colors.surface2)
            .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, VortXShapes.pill)
            .onFocusChanged { focused = it.isFocused }
            .semantics { selected = active }
            .clickable(role = Role.Button, onClick = toggle)
            .padding(horizontal = 18.dp, vertical = 14.dp),
        color = if (active) colors.onAccent else colors.textPrimary,
        style = VortXTheme.type.label,
    )
}
