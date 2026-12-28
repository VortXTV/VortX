package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.State
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.home.HomeWatchedVisibility
import com.vortx.android.home.MoviePlayCounts
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.profile.ProfileStore
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

/** Same unlocked adult, native slot and account lifetime as the other local Home choices.
 * Keep consent out of shared layout exports, backup and imported settings. */
@Composable
internal fun rememberMovieSnapshot(editor: Boolean = false): MoviePlayCounts.Snapshot? {
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val preferences = HomeRailPreferences.shared(LocalContext.current)
    val store = preferences.moviePlays
    val revision by store.revision.collectAsStateWithLifecycle()
    if (!editor) {
        val roster = profiles.pickerRoster.collectAsStateWithLifecycle().value ?: return null
        // Absence can skip the native read. A stored key alone never authorizes access.
        if (roster.needsSelection || !remember(roster, revision) {
                preferences.hasMoviePlaySetting(RecommendationOwner.slot(roster.account.id, roster.account.generation, roster.activeID))
            }) return null
    }
    val viewer = rememberRecommendations()?.snapshot?.owner ?: return null
    return remember(store, viewer, revision) { store.snapshot(viewer) }?.takeIf { it.current() }
}

@Composable
internal fun MoviePlaySetting(tv: Boolean, visibility: HomeWatchedVisibility) {
    val from = rememberMovieSnapshot(editor = true) ?: return
    val store = HomeRailPreferences.shared(LocalContext.current).moviePlays
    val title = stringResource(R.string.movie_plays_title)
    Text(title, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
    Text(stringResource(R.string.movie_plays_help), style = VortXTheme.type.body)
    if (visibility == HomeWatchedVisibility.HIDE) {
        Text(stringResource(R.string.movie_plays_hidden), style = VortXTheme.type.label)
    }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for (enabled in listOf(false, true)) {
            val label = stringResource(if (enabled) R.string.movie_plays_on else R.string.movie_plays_off)
            val selected = from.enabled == enabled
            val change = { if (!selected) store.enable(from, enabled); Unit }
            val tag = Modifier.testTag("movie-plays-$enabled")
            if (tv) TvFilterChip(label, selected, change, tag, stateDescription = title)
            else Chip(label, selected, change, tag, stateDescription = title)
        }
    }
}

/** The authenticated read may finish after the history effect mounts. Its original viewer must
 * still own this exact play when the terminal receipt arrives, even after the screen has gone. */
@Composable
internal fun rememberMovieCompletion(
    playable: Playable, expected: ContinueWatchingOwner?,
): State<MoviePlayCounts.Completion?> = key(playable, expected) {
    val original = remember { PlaybackOwnerEpoch.capture() }
    val snapshot = if (expected != null && playable.privateSession == null && !playable.isTrailer && !playable.isLive &&
        playable.playbackContext?.type == "movie" && original != null && PlaybackOwnerEpoch.isCurrent(original))
        rememberMovieSnapshot() else null
    val completion = if (snapshot?.enabled == true) {
        val store = HomeRailPreferences.shared(LocalContext.current).moviePlays
        remember(snapshot) { store.capture(snapshot, expected, playable) }
    } else null
    rememberUpdatedState(completion)
}

private val LocalLibraryPlays = compositionLocalOf<MoviePlayCounts.Projection?> { null }

/** The history read is only a visibility check. It can suppress stale badges on a removed,
 * rewound or currently playing movie, but can never supply even one play. */
@Composable
private fun rememberVisibleMoviePlays(snapshot: MoviePlayCounts.Snapshot): MoviePlayCounts.Projection? {
    if (!snapshot.enabled || !snapshot.hasRepeats) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val repository = app.catalogRepository as? NativeCatalogRepository ?: return null
    val access = rememberHomeLayout() ?: return null
    val owner = snapshot.owner.native
    if (!access.owner.admitsNative(owner.principal, owner.profileId) || access.layout.watch.watched == HomeWatchedVisibility.HIDE)
        return null
    return key(snapshot, access, repository) {
        val observation = remember {
            repository.homeWatchUpdates(owner, HomeWatchOptions(watched = HomeWatchedVisibility.DIM)) { mount, profile ->
                snapshot.current() && access.admits(mount, profile)
            }
        }
        val admitted = observation.collectAsStateWithLifecycle(initialValue = null).value
        if (admitted == null || !admitted.current()) null else remember(admitted) {
            snapshot.projection(admitted.history, access.layout.watch.watched)
        }
    }
}

@Composable
internal fun LibraryMoviePlays(
    expected: ContinueWatchingOwner?, active: ContinueWatchingOwner?, content: @Composable () -> Unit,
) {
    val snapshot = if (expected != null && active == expected)
        rememberMovieSnapshot()?.takeIf { it.owner.native == expected } else null
    val plays = snapshot?.let { rememberVisibleMoviePlays(it) }
    CompositionLocalProvider(
        LocalLibraryPlays provides plays,
        LocalCardTrailerAdmission provides { _, owner -> owner == expected && owner == active },
        content = content,
    )
}

@Composable
internal fun BoxScope.MoviePlayBadge(item: MetaItem) {
    val plays = LocalLibraryPlays.current ?: LocalHomeWatch.current?.takeIf { it.current() }?.moviePlays ?: return
    val count = plays.count(item) ?: return
    val label = pluralStringResource(R.plurals.movie_plays_local, count, count)
    Text(stringResource(R.string.movie_plays_badge, count), color = Color.White, style = VortXTheme.type.label,
        maxLines = 1, modifier = Modifier.align(Alignment.CenterStart).padding(6.dp)
            .background(Color.Black.copy(alpha = 0.88f), VortXShapes.pill)
            .padding(horizontal = 7.dp, vertical = 3.dp).clearAndSetSemantics { contentDescription = label })
}

@Composable
internal fun MoviePlayDetail(detail: MetaDetail, viewModel: DetailViewModel, modifier: Modifier = Modifier) {
    if (detail.type != MediaType.MOVIE || !viewModel.isRouteAdmissionCurrent()) return
    val original = remember(viewModel) { PlaybackOwnerEpoch.capture() } ?: return
    if (!PlaybackOwnerEpoch.isCurrent(original)) return
    val snapshot = rememberMovieSnapshot() ?: return
    val count = rememberVisibleMoviePlays(snapshot)?.count(detail.type, detail.id) ?: return
    Text(pluralStringResource(R.plurals.movie_plays_local, count, count), modifier, style = VortXTheme.type.label)
}
