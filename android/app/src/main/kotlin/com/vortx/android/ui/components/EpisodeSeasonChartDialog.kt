package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Only built on demand. Neither a page change nor a chart jump selects a source. */
@Composable
internal fun EpisodeSeasonChartDialog(
    navigation: EpisodeNavigation,
    visit: EpisodeVisit,
    tv: Boolean,
    dismiss: () -> Unit,
    onJump: (Episode) -> Unit,
) {
    val chart = key(navigation, visit) {
        produceState<EpisodeSeasonChart?>(null) {
            val known = visit.scoreSnapshot()
            value = withContext(Dispatchers.Default) { EpisodeSeasonChart(navigation, visit.title, known) }
        }.value
    }
    val latest by rememberUpdatedState(chart)
    var open by remember { mutableStateOf(true) }
    DisposableEffect(Unit) { onDispose { open = false } }
    fun close() {
        if (!open) return
        open = false
        dismiss()
    }
    fun jump(cell: EpisodeSeasonChart.Cell) {
        if (!open || chart !== latest) return
        val target = chart?.target(cell) ?: return
        open = false
        onJump(target)
    }

    Dialog(onDismissRequest = ::close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val back = remember { FocusRequester() }
        Column(
            Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp)
                .widthIn(max = 860.dp).fillMaxWidth().heightIn(max = 660.dp)
                .background(colors.surface1, VortXShapes.card).padding(12.dp)
                .onPreviewKeyEvent {
                    if (it.type != KeyEventType.KeyDown || it.key != Key.Escape) false
                    else {
                        if (it.nativeKeyEvent.repeatCount == 0) close()
                        true
                    }
                },
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = ::close, modifier = Modifier.focusRequester(back).chartFocus()) {
                    Icon(VortXIcons.back, stringResource(R.string.episode_chart_close), tint = colors.textPrimary)
                }
                Text(stringResource(R.string.episode_chart), Modifier.semantics { heading() },
                    style = VortXTheme.type.sectionTitle)
            }
            LaunchedEffect(Unit) { back.requestFocus() }
            when {
                chart == null -> Text(stringResource(R.string.episode_chart_loading),
                    modifier = Modifier.padding(12.dp), style = VortXTheme.type.body)
                chart.seasons.isEmpty() -> Text(stringResource(R.string.episode_chart_empty),
                    modifier = Modifier.padding(12.dp), style = VortXTheme.type.body)
                else -> LazyColumn(
                    Modifier.fillMaxWidth().weight(1f, fill = false),
                    contentPadding = PaddingValues(6.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    item {
                        Text(stringResource(R.string.episode_chart_scope),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                    }
                    items(chart.seasons, key = { it.number }) { row ->
                        SeasonRow(row, tv, ::jump)
                    }
                }
            }
        }
    }
}

@Composable
private fun SeasonRow(row: EpisodeSeasonChart.Season, tv: Boolean, jump: (EpisodeSeasonChart.Cell) -> Unit) {
    val title = if (row.number == 0) stringResource(R.string.episode_chart_specials)
        else stringResource(R.string.episode_chart_season, row.number)
    val progress = if (row.total == 0) stringResource(R.string.episode_chart_none)
        else stringResource(R.string.episode_chart_progress, row.watched, row.total)
    var selected by rememberSaveable(row.number) { mutableIntStateOf(0) }
    val page = selected.coerceIn(0, row.pageCount - 1)
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        FlowRow(Modifier.semantics(mergeDescendants = true) { heading() },
            horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(title, style = VortXTheme.type.cardTitle)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (row.watched > 0) Icon(VortXIcons.checkmarkCircle, null, Modifier.size(16.dp), tint = VortXTheme.colors.textPrimary)
                Text(progress, style = VortXTheme.type.cardTitle, color = VortXTheme.colors.textSecondary)
            }
        }
        if (row.total > 0) ChartBar(row.watched.toFloat() / row.total)
        if (row.pageCount > 1) {
            LazyRow(contentPadding = PaddingValues(vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                items(row.pageCount) { index ->
                    val range = row.page(index)
                    val label = stringResource(R.string.episode_chart_range, range.first().number, range.last().number)
                    val spoken = stringResource(R.string.episode_find_range, range.first().number, range.last().number)
                    if (tv) TvFilterChip(label, index == page, { selected = index }, stateDescription = spoken, dialog = true)
                    else Chip(label, index == page, { selected = index }, Modifier.chartFocus(), stateDescription = spoken, dialog = true)
                }
            }
        }
        key(page) {
            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                items(row.page(page), key = { it.number }) { cell ->
                    EpisodeCell(row.number, title, cell, tv) { jump(cell) }
                }
            }
        }
    }
}

@Composable
private fun EpisodeCell(season: Int, title: String, cell: EpisodeSeasonChart.Cell, tv: Boolean, jump: () -> Unit) {
    val colors = VortXTheme.colors
    val value = when (cell.status) {
        ChartStatus.RATED -> stringResource(R.string.episode_chart_rating, requireNotNull(cell.score))
        ChartStatus.NO_SCORE -> stringResource(R.string.episode_chart_missing)
        ChartStatus.HIDDEN -> stringResource(R.string.episode_chart_hidden)
        ChartStatus.UPCOMING -> stringResource(R.string.episode_chart_upcoming)
        ChartStatus.UNAVAILABLE -> stringResource(R.string.episode_chart_unavailable)
    }
    val enabled = cell.available
    val spoken = if (cell.score == null) value else stringResource(R.string.episode_chart_rating_spoken, value)
    val status = if (!enabled) spoken else stringResource(R.string.episode_chart_status, spoken,
        stringResource(if (cell.watched) R.string.episode_chart_watched else R.string.episode_chart_unwatched))
    val description = stringResource(R.string.episode_chart_cell, title, cell.number, status)
    val go = stringResource(R.string.episode_find_jump, season, cell.number)
    Column(
        Modifier.widthIn(min = if (tv) 92.dp else 74.dp).width(IntrinsicSize.Max)
            .background(colors.surface2, VortXShapes.chip).chartFocus()
            .then(if (enabled) Modifier.clickable(role = Role.Button, onClickLabel = go, onClick = jump)
                else Modifier.focusable())
            .clearAndSetSemantics {
                contentDescription = description
                if (!enabled) disabled()
            }
            .heightIn(min = 64.dp).padding(horizontal = 10.dp, vertical = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterVertically),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            if (cell.watched) Icon(VortXIcons.checkmarkCircle, null, Modifier.size(16.dp), tint = colors.textPrimary)
            Text(stringResource(R.string.episode_chart_code, cell.number), style = VortXTheme.type.cardTitle)
        }
        Text(value, style = if (tv) VortXTheme.type.cardTitle else VortXTheme.type.label,
            color = if (cell.score == null) colors.textSecondary else colors.textPrimary)
        if (cell.score != null) ChartBar((cell.score / 10.0).toFloat())
    }
}

@Composable
private fun ChartBar(fraction: Float) {
    Box(Modifier.fillMaxWidth().height(4.dp).background(VortXTheme.colors.surface3, VortXShapes.pill)) {
        Box(Modifier.fillMaxWidth(fraction).fillMaxHeight().background(VortXTheme.colors.accentBright, VortXShapes.pill))
    }
}

@Composable
internal fun Modifier.chartFocus(): Modifier {
    var focused by remember { mutableStateOf(false) }
    return onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(3.dp, VortXTheme.colors.textPrimary, VortXShapes.chip) else Modifier)
}
