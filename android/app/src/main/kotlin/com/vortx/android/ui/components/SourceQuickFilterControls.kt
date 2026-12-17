package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.sources.SourceComparisonPages
import com.vortx.android.sources.SourceCacheFacet
import com.vortx.android.sources.SourceCodecFacet
import com.vortx.android.sources.SourceQuickFilters
import com.vortx.android.sources.SourceRangeFacet
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.vortxMenuChoice

/** Phone/tablet and TV use their existing chip/focus style; only these local menus are shared. */
@Composable
internal fun SourceQuickFilterControls(
    filters: SourceQuickFilters,
    comparisonGroups: List<StreamGroup>,
    onChange: (SourceQuickFilters) -> Unit,
    button: @Composable (String, Boolean, () -> Unit) -> Unit,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs), verticalAlignment = Alignment.CenterVertically) {
        SourceQuickFilterMenu(
            label = "Cache: ${filters.cache.label}", active = filters.cache != SourceCacheFacet.ALL,
            choices = SourceCacheFacet.entries.map { it.label to it }, selected = filters.cache,
            onSelect = { onChange(filters.copy(cache = it)) }, button = button,
        )
        SourceQuickFilterMenu(
            label = "Reported range: ${filters.range?.label ?: "All"}", active = filters.range != null,
            choices = listOf<Pair<String, SourceRangeFacet?>>("All" to null) + SourceRangeFacet.entries.map { it.label to it }, selected = filters.range,
            onSelect = { onChange(filters.copy(range = it)) }, button = button,
        )
        SourceQuickFilterMenu(
            label = "Reported codec: ${filters.codec?.label ?: "All"}", active = filters.codec != null,
            choices = listOf<Pair<String, SourceCodecFacet?>>("All" to null) + SourceCodecFacet.entries.map { it.label to it }, selected = filters.codec,
            onSelect = { onChange(filters.copy(codec = it)) }, button = button,
        )
        if (filters.comparison != null) {
            button("Show all files", true) { onChange(filters.copy(comparison = null)) }
        } else if (comparisonGroups.count { it.streams.isNotEmpty() } > 1) {
            var open by remember { mutableStateOf(false) }
            Box {
                button("Compare routes", false) { open = true }
                if (open) {
                    var snapshot by remember { mutableStateOf<SourceComparisonPages?>(null) }
                    var page by remember { mutableStateOf(0) }
                    LaunchedEffect(Unit) {
                        snapshot = withContext(Dispatchers.Default) { SourceComparisonPages(comparisonGroups) }
                    }
                    GlassDropdownMenu(expanded = true, onDismissRequest = { open = false }) {
                        val menu = snapshot
                        when {
                            menu == null -> DropdownMenuItem(
                                text = { Text("Comparing files") }, enabled = false, onClick = {},
                            )
                            !menu.current(comparisonGroups) -> DropdownMenuItem(
                                text = { Text("Sources changed. Reopen to compare.") }, onClick = { open = false },
                            )
                            menu.choices.isEmpty() -> DropdownMenuItem(
                                text = { Text("No matching files across these add-ons") }, onClick = { open = false },
                            )
                            else -> {
                                if (page > 0) DropdownMenuItem(
                                    text = { Text("Previous files") }, onClick = { page-- },
                                )
                                for (index in menu.indices(page)) {
                                    val choice = menu.choices[index]
                                    DropdownMenuItem(
                                        text = { Text("File ${index + 1} · ${StreamRanking.qualityLabel(choice.first)} · ${choice.count} sources") },
                                        onClick = { open = false; onChange(filters.copy(comparison = choice)) },
                                    )
                                }
                                if (page < menu.lastPage) DropdownMenuItem(
                                    text = { Text("Next files · ${page + 2} of ${menu.lastPage + 1}") }, onClick = { page++ },
                                )
                            }
                        }
                    }
                }
            }
        }
        if (filters.active) button("Reset list filters", false) { onChange(SourceQuickFilters()) }
    }
}

@Composable
private fun <T> SourceQuickFilterMenu(
    label: String,
    active: Boolean,
    choices: List<Pair<String, T>>,
    selected: T,
    onSelect: (T) -> Unit,
    button: @Composable (String, Boolean, () -> Unit) -> Unit,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        button(label, active) { open = true }
        GlassDropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            choices.forEach { (title, value) ->
                val choice = if (value == selected) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                DropdownMenuItem(
                    modifier = Modifier.vortxMenuChoice(choice),
                    text = { Text(if (value == selected) "✓ $title" else title,
                        color = choice?.ink ?: VortXTheme.colors.textPrimary) },
                    onClick = { open = false; onSelect(value) },
                )
            }
        }
    }
}
