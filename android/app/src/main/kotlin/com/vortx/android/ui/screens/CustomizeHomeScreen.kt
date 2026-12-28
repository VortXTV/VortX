package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.DragHandle
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.toMutableStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.ui.components.HomeLayoutButton
import com.vortx.android.ui.components.CatalogLayoutEditorState
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.components.catalogLayoutChangeMessage
import com.vortx.android.ui.components.catalogLayoutTitle
import com.vortx.android.ui.components.rememberCatalogLayoutEditorState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CustomizeHomeScreen(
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
    val rails = remember(layout) { preferences.ordered(HomeRailSurface.PHONE) }
    val order = remember(rails) { rails.toMutableStateList() }
    var draggingKey by remember { mutableStateOf<String?>(null) }
    var dragOffset by remember { mutableStateOf(0f) }
    val rowHeightPx = with(LocalDensity.current) { (ROW_HEIGHT_DP + ROW_GAP_DP).dp.toPx() }
    val catalogs = rememberCatalogLayoutEditorState()
    val snackbars = remember { SnackbarHostState() }
    val change = catalogs?.lastChange
    val changeMessage = change?.let { catalogLayoutChangeMessage(it) }
    val undoLabel = stringResource(R.string.catalog_layout_undo)
    LaunchedEffect(change) {
        // A newer edit restarts this effect, which replaces the older prompt.
        val editor = catalogs ?: return@LaunchedEffect
        val message = changeMessage ?: return@LaunchedEffect
        val result = snackbars.showSnackbar(message, actionLabel = undoLabel, withDismissAction = true,
            duration = SnackbarDuration.Long)
        when {
            result == SnackbarResult.ActionPerformed -> editor.undo()
            editor.lastChange == change -> editor.dismissUndo()
        }
    }

    Scaffold(
        snackbarHost = { SnackbarHost(snackbars) },
        topBar = {
            TopAppBar(
                title = { Text("Customize Home", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        NavigationBackIcon(contentDescription = "Back")
                    }
                },
                actions = {
                    TextButton(onClick = preferences::reset) { Text("Reset") }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(ROW_GAP_DP.dp),
        ) {
            Text(
                "Drag rows into your preferred order or turn them off. Continue Watching always stays first.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(bottom = VortXTheme.spacing.sm),
            )
            HomeLayoutButton(false, onAddons, onImportedCollections, existing = catalogs, onItem = onItem)
            PinnedContinueWatchingRow()
            com.vortx.android.ui.components.RecommendationSettings(
                com.vortx.android.ui.components.rememberRecommendations(), tv = false)
            if (taste != null) {
                SurfaceCard(modifier = Modifier.fillMaxWidth()) {
                    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text("History recommendations", style = VortXTheme.type.cardTitle)
                            Text(
                                "Use this profile’s history and Library with TMDB and Cinemeta for Top Picks and Because You Watched.",
                                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                            )
                        }
                        Switch(
                            checked = taste.enabled,
                            onCheckedChange = { preferences.taste.set(taste, it) },
                            modifier = Modifier.semantics { contentDescription = "History recommendations on this device" },
                        )
                    }
                }
            }
            order.forEach { rail ->
                key(rail.key) {
                    val dragging = draggingKey == rail.key
                    val shown = rail !in layout.hidden
                    SurfaceCard(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(ROW_HEIGHT_DP.dp)
                            .zIndex(if (dragging) 1f else 0f)
                            .graphicsLayer { translationY = if (dragging) dragOffset else 0f },
                    ) {
                        Row(
                            modifier = Modifier.fillMaxSize().padding(horizontal = VortXTheme.spacing.md),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                        ) {
                            Text(rail.title, style = VortXTheme.type.cardTitle, modifier = Modifier.weight(1f))
                            Switch(
                                checked = shown,
                                onCheckedChange = { preferences.setHidden(rail, hidden = !it) },
                                modifier = Modifier.semantics {
                                    contentDescription = if (shown) "Hide ${rail.title}" else "Show ${rail.title}"
                                },
                            )
                            Icon(
                                imageVector = Icons.Filled.DragHandle,
                                contentDescription = "Reorder ${rail.title}",
                                tint = VortXTheme.colors.textTertiary,
                                modifier = Modifier.pointerInput(rail.key) {
                                    detectDragGestures(
                                        onDragStart = {
                                            draggingKey = rail.key
                                            dragOffset = 0f
                                        },
                                        onDrag = { change, amount ->
                                            change.consume()
                                            dragOffset += amount.y
                                            val from = order.indexOfFirst { it.key == rail.key }
                                            if (from < 0) return@detectDragGestures
                                            val target = (from + (dragOffset / rowHeightPx).roundToInt())
                                                .coerceIn(0, order.lastIndex)
                                            if (target != from) {
                                                order.add(target, order.removeAt(from))
                                                dragOffset -= (target - from) * rowHeightPx
                                            }
                                        },
                                        onDragEnd = {
                                            draggingKey = null
                                            dragOffset = 0f
                                            preferences.setOrder(order.toList())
                                        },
                                        onDragCancel = {
                                            draggingKey = null
                                            dragOffset = 0f
                                            order.clear()
                                            order.addAll(preferences.ordered(HomeRailSurface.PHONE))
                                        },
                                    )
                                },
                            )
                        }
                    }
                }
            }
            catalogs?.let { CatalogLayoutSection(it) }
        }
    }
}

/** Per-catalog hide and order for this profile, the same synced layout Apple's catalog editor writes. */
@Composable
private fun CatalogLayoutSection(editor: CatalogLayoutEditorState) {
    val entries = editor.entries
    Column(
        modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.lg),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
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
            entries.isEmpty() -> R.string.catalog_layout_empty
            else -> null
        }
        if (status != null) {
            Text(stringResource(status), style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            // Signing in happens elsewhere; Customize Home loads again when the viewer comes back.
            if (problem == CatalogLayoutEditorState.LoadProblem.FAILED) {
                val retryDescription = stringResource(R.string.catalog_layout_retry_description)
                TextButton(onClick = editor::retry, modifier = Modifier.semantics { contentDescription = retryDescription }) {
                    Text(stringResource(R.string.catalog_layout_retry))
                }
            }
            return@Column
        }
        Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            TextButton(onClick = editor::groupByAddon) { Text(stringResource(R.string.catalog_layout_group)) }
            TextButton(onClick = editor::resetOrder, enabled = editor.hasSavedOrder) {
                Text(stringResource(R.string.catalog_layout_reset))
            }
        }
        entries.forEachIndexed { index, entry ->
            key(entry.localId) { CatalogLayoutRow(editor, entry, index, isLast = index == entries.lastIndex) }
        }
    }
}

@Composable
private fun CatalogLayoutRow(editor: CatalogLayoutEditorState, entry: com.vortx.android.home.CatalogLayoutEditor.Entry,
                             index: Int, isLast: Boolean) {
    val title = catalogLayoutTitle(entry)
    val shown = !entry.hidden
    val rowDescription = stringResource(
        if (shown) R.string.catalog_layout_row_description else R.string.catalog_layout_row_hidden_description,
        title, entry.addonName.displayLabel(allowed = HomeLayout::validLabel),
    )
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(start = VortXTheme.spacing.md, end = VortXTheme.spacing.xs,
                top = VortXTheme.spacing.xs, bottom = VortXTheme.spacing.xs),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Column(modifier = Modifier.weight(1f).semantics { contentDescription = rowDescription }) {
                Text(
                    title,
                    style = VortXTheme.type.cardTitle.copy(
                        color = if (shown) VortXTheme.colors.textPrimary else VortXTheme.colors.textTertiary,
                    ),
                )
                Text(entry.addonName.displayLabel(allowed = HomeLayout::validLabel), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
            }
            IconButton(onClick = { editor.move(index, -1) }, enabled = index > 0) {
                Icon(VortXIcons.chevronUp,
                    contentDescription = stringResource(R.string.catalog_layout_move_up_description, title))
            }
            IconButton(onClick = { editor.move(index, 1) }, enabled = !isLast) {
                Icon(VortXIcons.chevronDown,
                    contentDescription = stringResource(R.string.catalog_layout_move_down_description, title))
            }
            val toggleDescription = stringResource(
                if (shown) R.string.catalog_layout_hide_description else R.string.catalog_layout_show_description, title,
            )
            Switch(
                checked = shown,
                onCheckedChange = { editor.toggle(entry) },
                modifier = Modifier.semantics { contentDescription = toggleDescription },
            )
        }
    }
}

@Composable
private fun PinnedContinueWatchingRow() {
    SurfaceCard(modifier = Modifier.fillMaxWidth().height(ROW_HEIGHT_DP.dp)) {
        Row(
            modifier = Modifier.fillMaxSize().padding(horizontal = VortXTheme.spacing.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Continue Watching", style = VortXTheme.type.cardTitle, modifier = Modifier.weight(1f))
            Text("Always first", style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        }
    }
}

private const val ROW_HEIGHT_DP = 68
private const val ROW_GAP_DP = 10
