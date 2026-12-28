package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.home.HomeWatchedVisibility
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip

@Composable
internal fun HomeWatchControls(tv: Boolean, options: HomeWatchOptions, save: (HomeWatchOptions) -> Unit) {
    @Composable fun choices(title: Int, help: Int?, vararg entries: Triple<String, Int, HomeWatchOptions>) {
        val group = stringResource(title)
        Text(group, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
        if (help != null) Text(stringResource(help), style = VortXTheme.type.body)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            entries.forEach { (tag, resource, selection) ->
                val label = stringResource(resource)
                val selected = selection == options
                val activate = { if (!selected) save(selection) }
                val modifier = Modifier.testTag("watch-$tag")
                if (tv) TvFilterChip(label, selected, activate, modifier, stateDescription = group)
                else Chip(label, selected, activate, modifier, stateDescription = group)
            }
        }
    }
    choices(R.string.home_watch_heading, R.string.home_watch_help,
        Triple("show", R.string.home_watch_show, options.copy(watched = HomeWatchedVisibility.SHOW)),
        Triple("dim", R.string.home_watch_dim, options.copy(watched = HomeWatchedVisibility.DIM)),
        Triple("hide", R.string.home_watch_hide, options.copy(watched = HomeWatchedVisibility.HIDE)))
    choices(R.string.home_watch_continue, null,
        Triple("together", R.string.home_watch_together, options.copy(split = false)),
        Triple("split", R.string.home_watch_split, options.copy(split = true)))
    choices(R.string.home_watch_recent, R.string.home_watch_recent_help,
        Triple("no-recent", R.string.home_watch_hide, options.copy(recent = false)),
        Triple("recent", R.string.home_watch_show, options.copy(recent = true)))
    MoviePlaySetting(tv, options.watched)
    XperienceAction(stringResource(R.string.home_watch_reset), tv, enabled = options != HomeWatchOptions(),
        modifier = Modifier.testTag("watch-reset")) { save(HomeWatchOptions()) }
}
