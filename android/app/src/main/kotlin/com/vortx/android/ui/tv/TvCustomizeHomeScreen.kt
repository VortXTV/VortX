package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeCatalogLayout
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.ui.components.HomeLayoutButton
import com.vortx.android.ui.components.CatalogLayoutEditorState
import com.vortx.android.ui.components.catalogLayoutChangeMessage
import com.vortx.android.ui.components.catalogLayoutTitle
import com.vortx.android.ui.components.rememberCatalogLayoutEditorState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvCustomizeHomeScreen(
    preferences: HomeRailPreferences,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onAddons: (() -> Unit)? = null,
    onImportedCollections: (() -> Unit)? = null,
    onItem: ((com.vortx.android.model.MetaItem) -> Unit)? = null,
) {
    BackHandler(onBack = onBack)
    val layout by preferences.state.collectAsStateWithLifecycle()
    val tasteRevision by preferences.taste.revision.collectAsStateWithLifecycle()
    val taste = preferences.taste.choice(tasteRevision)
    val rails = remember(layout) { preferences.ordered(HomeRailSurface.TV) }
    val catalogs = rememberCatalogLayoutEditorState()

    LazyColumn(
        modifier = modifier.fillMaxSize().background(VortXTheme.colors.canvas),
        contentPadding = PaddingValues(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Text("Customize Home", style = VortXTheme.type.screenTitle)
                Text(
                    "Move or hide Home rows. Continue Watching always stays first.",
                    style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                )
                HomeLayoutButton(true, onAddons, onImportedCollections, existing = catalogs, onItem = onItem)
                com.vortx.android.ui.components.RecommendationSettings(
                    com.vortx.android.ui.components.rememberRecommendations(), tv = true)
                if (taste != null) {
                    TvHomeEditorAction(
                        label = if (taste.enabled) "History recommendations on" else "History recommendations off",
                        selected = taste.enabled,
                        enabled = true,
                        onClick = { preferences.taste.set(taste, !taste.enabled) },
                    )
                    Text(
                        "Use this profile’s history and Library with TMDB and Cinemeta for Top Picks and Because You Watched.",
                        style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                    )
                }
                Text("Catalog layout", style = VortXTheme.type.cardTitle)
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    TvHomeEditorAction(
                        label = "Rails",
                        enabled = true,
                        selected = layout.catalogLayout == HomeCatalogLayout.RAILS,
                        onClick = { preferences.setCatalogLayout(HomeCatalogLayout.RAILS) },
                    )
                    TvHomeEditorAction(
                        label = "Poster wall",
                        enabled = true,
                        selected = layout.catalogLayout == HomeCatalogLayout.WALL,
                        onClick = { preferences.setCatalogLayout(HomeCatalogLayout.WALL) },
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    TvHomeEditorAction("Done", enabled = true, onClick = onBack)
                    TvHomeEditorAction("Reset to default", enabled = true, onClick = preferences::reset)
                }
            }
        }
        item(key = "tv-favourite-apps") { TvFavouriteAppsEditor() }
        item {
            Row(
                modifier = Modifier.fillMaxWidth().padding(VortXTheme.spacing.md),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("Continue Watching", style = VortXTheme.type.cardTitle, modifier = Modifier.weight(1f))
                Text(
                    "Always first",
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                )
            }
        }
        itemsIndexed(rails, key = { _, rail -> rail.key }) { index, rail ->
            val shown = rail !in layout.hidden
            Row(
                modifier = Modifier.fillMaxWidth().focusGroup().padding(vertical = VortXTheme.spacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            ) {
                Text("${index + 1}", style = VortXTheme.type.label, modifier = Modifier.width(36.dp))
                Text(
                    rail.title,
                    style = VortXTheme.type.cardTitle.copy(
                        color = if (shown) VortXTheme.colors.textPrimary else VortXTheme.colors.textTertiary,
                    ),
                    modifier = Modifier.weight(1f),
                )
                TvHomeEditorAction(
                    label = if (shown) "Shown" else "Hidden",
                    enabled = true,
                    onClick = { preferences.setHidden(rail, hidden = shown) },
                )
                TvHomeEditorAction(
                    label = "Up",
                    enabled = index > 0,
                    onClick = { preferences.move(rail, -1, HomeRailSurface.TV) },
                )
                TvHomeEditorAction(
                    label = "Down",
                    enabled = index < rails.lastIndex,
                    onClick = { preferences.move(rail, 1, HomeRailSurface.TV) },
                )
            }
        }
        catalogs?.let { catalogLayoutItems(it) }
        item { Spacer(Modifier.width(1.dp)) }
    }
}

/** Per-catalog hide and order for this profile, the same synced layout Apple's catalog editor writes. */
private fun androidx.compose.foundation.lazy.LazyListScope.catalogLayoutItems(editor: CatalogLayoutEditorState) {
    item(key = "catalog-layout-header") {
        Column(
            modifier = Modifier.padding(top = VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text(
                stringResource(R.string.catalog_layout_section_title),
                style = VortXTheme.type.sectionTitle,
                modifier = Modifier.semantics { heading() },
            )
            Text(
                stringResource(R.string.catalog_layout_section_body),
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )
            val problem = editor.loadProblem.takeIf { editor.addons == null }
            val status = when {
                problem == CatalogLayoutEditorState.LoadProblem.SIGN_IN -> R.string.catalog_layout_sign_in
                problem != null -> R.string.catalog_layout_load_failed
                editor.addons == null -> R.string.catalog_layout_loading
                editor.entries.isEmpty() -> R.string.catalog_layout_empty
                else -> null
            }
            val groupFocus = remember { FocusRequester() }
            if (status != null) {
                Text(stringResource(status), style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                // Signing in happens elsewhere; Customize Home loads again when the viewer comes back.
                if (problem == CatalogLayoutEditorState.LoadProblem.FAILED) {
                    TvHomeEditorAction(
                        label = stringResource(R.string.catalog_layout_retry),
                        description = stringResource(R.string.catalog_layout_retry_description),
                        enabled = true,
                        onClick = editor::retry,
                    )
                }
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    TvHomeEditorAction(stringResource(R.string.catalog_layout_group), enabled = true,
                        onClick = editor::groupByAddon, modifier = Modifier.focusRequester(groupFocus))
                    TvHomeEditorAction(stringResource(R.string.catalog_layout_reset), enabled = editor.hasSavedOrder,
                        onClick = editor::resetOrder)
                }
            }
            // The header undoes its own group and reset actions; a hidden catalog's Undo is on that catalog's row.
            (editor.lastChange as? CatalogLayoutEditor.Change.Reordered)?.let { change ->
                // Inline, not a snackbar: on TV the Undo button has to be reachable with the remote.
                val message = catalogLayoutChangeMessage(change)
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                ) {
                    Text(
                        message,
                        style = VortXTheme.type.body,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    )
                    TvHomeEditorAction(
                        label = stringResource(R.string.catalog_layout_undo),
                        description = stringResource(R.string.catalog_layout_undo_description, message),
                        enabled = true,
                        // The Undo leaves once used, so hand focus back to the header's first action.
                        onClick = { editor.undo(); runCatching { groupFocus.requestFocus() } },
                    )
                }
            }
        }
    }
    val entries = editor.entries
    itemsIndexed(entries, key = { _, entry -> "catalog:${entry.localId}" }) { index, entry ->
        val title = catalogLayoutTitle(entry)
        val shown = !entry.hidden
        val toggleFocus = remember { FocusRequester() }
        // Right after hiding, the Undo sits on this row, one press right of the toggle that still has focus.
        val undoHere = CatalogLayoutEditor.undoRowKey(editor.lastChange) == entry.key
        Row(
            modifier = Modifier.fillMaxWidth().focusGroup().padding(vertical = VortXTheme.spacing.xs),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text("${index + 1}", style = VortXTheme.type.label, modifier = Modifier.width(36.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    title,
                    style = VortXTheme.type.cardTitle.copy(
                        color = if (shown) VortXTheme.colors.textPrimary else VortXTheme.colors.textTertiary,
                    ),
                )
                Text(entry.addonName.displayLabel(allowed = HomeLayout::validLabel), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
                if (undoHere) {
                    // This row is on screen with focus, so TalkBack hears the change here.
                    Text(
                        stringResource(R.string.catalog_layout_hidden_message, title),
                        style = VortXTheme.type.label,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
            }
            TvHomeEditorAction(
                label = stringResource(if (shown) R.string.catalog_layout_shown_label else R.string.catalog_layout_hidden_label),
                description = stringResource(
                    if (shown) R.string.catalog_layout_hide_description else R.string.catalog_layout_show_description, title,
                ),
                enabled = true,
                onClick = { editor.toggle(entry) },
                modifier = Modifier.focusRequester(toggleFocus),
            )
            if (undoHere) {
                TvHomeEditorAction(
                    label = stringResource(R.string.catalog_layout_undo),
                    description = stringResource(R.string.catalog_layout_undo_description,
                        stringResource(R.string.catalog_layout_hidden_message, title)),
                    enabled = true,
                    // The Undo leaves once used, so hand focus back to this row's toggle.
                    onClick = { editor.undo(); runCatching { toggleFocus.requestFocus() } },
                )
            }
            TvHomeEditorAction(
                label = stringResource(R.string.catalog_layout_move_up),
                description = stringResource(R.string.catalog_layout_move_up_description, title),
                enabled = index > 0,
                onClick = { editor.move(index, -1) },
            )
            TvHomeEditorAction(
                label = stringResource(R.string.catalog_layout_move_down),
                description = stringResource(R.string.catalog_layout_move_down_description, title),
                enabled = index < entries.lastIndex,
                onClick = { editor.move(index, 1) },
            )
        }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvHomeEditorAction(
    label: String,
    enabled: Boolean,
    selected: Boolean = false,
    description: String? = null,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    Surface(
        onClick = onClick,
        enabled = enabled,
        modifier = if (description == null) modifier else modifier.semantics { contentDescription = description },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = colors.control,
            contentColor = if (selected) colors.accentBright else colors.textPrimary,
            focusedContainerColor = colors.control,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
            disabledContentColor = colors.textTertiary,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.04f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, if (selected) colors.accentBright else Color.Transparent),
                shape = VortXShapes.control),
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Text(label, style = VortXTheme.type.label, modifier = Modifier.padding(horizontal = 18.dp, vertical = 12.dp))
    }
}
