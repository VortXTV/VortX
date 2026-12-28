package com.vortx.android.ui.library

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.model.FinishTime
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip

@Composable
private fun duration(minutes: Long) = when {
    minutes < 60 -> stringResource(R.string.finish_minutes, minutes)
    minutes % 60 == 0L -> stringResource(R.string.finish_hours, minutes / 60)
    else -> stringResource(R.string.finish_hours_minutes, minutes / 60, minutes % 60)
}

@Composable
internal fun finishLabel(time: FinishTime?): String {
    if (time == null) return stringResource(R.string.finish_time_unknown)
    val length = duration(time.minutes)
    val episode = time.episode ?: return stringResource(R.string.finish_time_left, length)
    return stringResource(R.string.finish_episode_left, episode.season, episode.episode, length)
}

@Composable
internal fun FinishWithinControls(
    selected: FinishWithin,
    matching: Int,
    unknown: Int,
    tv: Boolean,
    modifier: Modifier = Modifier,
    offline: OfflineTimePlan? = null,
    onSelect: (FinishWithin) -> Unit,
) {
    val title = stringResource(R.string.finish_within)
    val style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary)
    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        if (offline != null && offline.times.isNotEmpty()) {
            val total = offline.totalMs
            Text(
                if (total == null) stringResource(R.string.finish_offline_unknown, unknown)
                else stringResource(R.string.finish_offline_known, duration((total + 59_999) / 60_000), unknown),
                style = VortXTheme.type.cardTitle,
            )
        }
        Text(title, style = style)
        Row(
            modifier = Modifier.horizontalScroll(rememberScrollState()).padding(VortXTheme.spacing.xs),
            horizontalArrangement = Arrangement.spacedBy(if (tv) VortXTheme.spacing.sm else VortXTheme.spacing.xs),
        ) {
            FinishWithin.entries.forEach { choice ->
                val label = if (choice == FinishWithin.OFF) stringResource(R.string.finish_off)
                    else stringResource(R.string.finish_minutes, choice.minutes)
                val chip = Modifier.testTag("finish-${choice.minutes}").semantics { contentDescription = "$title, $label" }
                if (tv) TvFilterChip(label, selected == choice, onClick = { onSelect(choice) }, modifier = chip)
                else Chip(label, selected == choice, onClick = { onSelect(choice) }, modifier = chip)
            }
        }
        if (selected != FinishWithin.OFF) {
            Text(stringResource(R.string.finish_matches, matching, unknown), style = style,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            Text(stringResource(if (offline == null) R.string.finish_series else R.string.finish_replay), style = style)
        }
    }
}
