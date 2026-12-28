package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRank
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.homeRowsWithFolders
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.projectHomeRows
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXTheme

/** Watch, policy and genre filtering precede the display-only ordering. Keep release sources independent. */
@Composable
internal fun rememberPresentedHomeRows(
    base: List<HomeRowItem>, access: HomeLayoutAccess?, expanded: String?, genres: HomeGenreBoard,
): List<HomeRowItem> {
    val expandedRows = remember(base, access, expanded) {
        if (access == null) base else homeRowsWithFolders(base,
            access.layout.copy(hidden = access.hiddenRowsAndFolders), expanded)
    }
    val released = rememberHomeReleaseRows(expandedRows, access, genres::accepts)
    val layout = rememberReleaseLayout(access)?.layout ?: return released
    if (!layout.hideRepeats && layout.rowStyles.isEmpty() && layout.folders.isEmpty()) return released
    val context = LocalContext.current.applicationContext
    val configuration = LocalConfiguration.current
    var region by remember(context, configuration, access?.owner) { mutableStateOf(DiscoverRegion.effective(context)) }
    DisposableEffect(context, configuration, access?.owner) {
        val stop = HomeDiscoverPreferences(context).observeChanges { region = DiscoverRegion.effective(context) }
        onDispose { stop() }
    }
    return remember(released, layout, region) { projectHomeRows(released, layout, region) }
}

@Composable
private fun rankName(rank: HomeRank) = stringResource(when (rank) {
    HomeRank.PROVIDER -> R.string.home_style_provider
    HomeRank.LATEST -> R.string.home_style_latest
    HomeRank.EARLIEST -> R.string.home_style_earliest
})

@Composable
private fun orientationName(landscape: Boolean?) = stringResource(when (landscape) {
    null -> R.string.home_style_profile
    true -> R.string.home_style_landscape
    false -> R.string.home_style_portrait
})

@Composable
internal fun homeRowSummary(style: HomeRowStyle) = stringResource(R.string.home_style_summary,
    rankName(style.rank), orientationName(style.landscape))

@Composable
private fun RowStyleChoice(tv: Boolean, label: String, tag: String, active: Boolean, modifier: Modifier = Modifier, action: () -> Unit) {
    XperienceAction(if (active) stringResource(R.string.home_style_selected, label) else label, tv,
        modifier = modifier.fillMaxWidth().testTag("layout-style-$tag").semantics { selected = active },
        onClick = action)
}

@Composable
internal fun HomeRowStyleDialog(
    tv: Boolean, title: String, initial: HomeRowStyle, dismiss: () -> Unit, save: (HomeRowStyle) -> Unit,
) {
    var draft by remember(initial) { mutableStateOf(initial) }
    val profile by PosterStylePreferences.state.collectAsStateWithLifecycle()
    val wide = draft.landscape ?: profile.landscape
    val focus = remember { FocusRequester() }
    LaunchedEffect(tv) {
        if (tv) {
            withFrameNanos { }
            try { focus.requestFocus() } catch (_: IllegalStateException) { /* The viewer left. */ }
        }
    }
    AlertDialog(onDismissRequest = dismiss, title = { Text(title, maxLines = 2) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.home_style_order), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                Text(stringResource(R.string.home_style_order_help), style = VortXTheme.type.body)
                for (rank in HomeRank.entries) {
                    RowStyleChoice(tv, rankName(rank), rank.name.lowercase(), rank == draft.rank,
                        if (rank == initial.rank) Modifier.focusRequester(focus) else Modifier) { draft = draft.copy(rank = rank) }
                }
                Text(stringResource(R.string.home_style_art), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                RowStyleChoice(tv, orientationName(null), "profile", draft.landscape == null) { draft = draft.copy(landscape = null) }
                RowStyleChoice(tv, orientationName(false), "portrait", draft.landscape == false) { draft = draft.copy(landscape = false) }
                RowStyleChoice(tv, orientationName(true), "landscape", draft.landscape == true) { draft = draft.copy(landscape = true) }
                Column(Modifier.fillMaxWidth().testTag("layout-style-preview").semantics(mergeDescendants = true) {
                    liveRegion = LiveRegionMode.Polite
                }, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(stringResource(R.string.home_style_preview, homeRowSummary(draft)), style = VortXTheme.type.body)
                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        repeat(3) {
                            Box(Modifier.size(if (wide) 48.dp else 26.dp, if (wide) 27.dp else 39.dp)
                                .background(VortXTheme.colors.control, RoundedCornerShape(4.dp))
                                .border(1.dp, VortXTheme.colors.accentBright, RoundedCornerShape(4.dp)))
                        }
                    }
                }
                XperienceAction(stringResource(R.string.home_style_defaults), tv, modifier = Modifier.fillMaxWidth()
                    .testTag("layout-style-defaults")) { draft = HomeRowStyle() }
            }
        },
        confirmButton = {
            XperienceAction(stringResource(R.string.home_style_save), tv, modifier = Modifier.testTag("layout-style-save")) {
                if (draft == initial) dismiss() else save(draft)
            }
        },
        dismissButton = {
            XperienceAction(stringResource(R.string.xperience_cancel), tv, modifier = Modifier.testTag("layout-style-cancel"), onClick = dismiss)
        })
}

/** Only the title posters already admitted to this folder. No badge, rating, metadata or network request. */
@Composable
internal fun FolderCovers(items: List<MetaItem>, tv: Boolean) {
    val width = if (tv) 40.dp else 28.dp
    Row(Modifier.padding(end = 10.dp).clearAndSetSemantics { }, horizontalArrangement = Arrangement.spacedBy(-width / 2),
        verticalAlignment = Alignment.CenterVertically) {
        items.forEach { item ->
            val shape = RoundedCornerShape(4.dp)
            Box(Modifier.size(width, width * 1.5f).clip(shape).border(1.dp, VortXTheme.colors.hairline, shape)) {
                CachedPosterArt(item, ContentScale.Crop)
            }
        }
    }
}
