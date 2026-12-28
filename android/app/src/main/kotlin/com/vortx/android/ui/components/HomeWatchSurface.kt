package com.vortx.android.ui.components

import android.content.Context
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import coil3.request.CachePolicy
import coil3.request.ImageRequest
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeWatchedVisibility
import com.vortx.android.home.MoviePlayCounts
import com.vortx.android.home.HomeWatchBoard
import com.vortx.android.home.HomeWatchLabels
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.home.recommendationBoard
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.flow.map

internal class HomeWatchDisplay(
    val board: HomeWatchBoard, val owner: ContinueWatchingOwner,
    val moviePlays: MoviePlayCounts.Projection?, val current: () -> Boolean,
)
internal val LocalHomeWatch = compositionLocalOf<HomeWatchDisplay?> { null }

internal fun HomeWatchDisplay?.canOpen(catalog: Catalog?) = catalog?.id != HOME_RECENT_ID || this?.current?.invoke() == true

/** Filtered grids observe the same admitted board and page cursor as their Home rail. */
internal fun useHomeWatchSnapshot(context: Context): Boolean {
    val store = HomeRailPreferences.shared(context).homeLayout
    val owner = store.owner() ?: return false
    return store.read(owner).watch.needsHistory
}

/** Distinguish an unavailable history from a first observation that has not yet returned. */
private class HomeWatchResult(val admission: NativeCatalogRepository.HomeWatchAdmission?)

/** Equal replacements may carry different action permissions. Retain history, but replace their card projection. */
private class PublishedHomeRows(private val source: List<Catalog>) {
    override fun equals(other: Any?) = other is PublishedHomeRows && source === other.source
    override fun hashCode() = System.identityHashCode(source)
}

/** The backing board stays intact for resume, dismissal, suggestions, and non-Home surfaces. */
@Composable
internal fun HomeWatchSurface(
    viewModel: HomeViewModel, rows: List<Catalog>, projected: List<Catalog> = rows,
    content: @Composable (List<Catalog>) -> Unit,
) {
    val access = rememberHomeLayout()
    HomeLayoutDialogHost(access) { HomeWatchRows(viewModel, rows, projected, access, content) }
}

@Composable
private fun HomeWatchRows(
    viewModel: HomeViewModel, rows: List<Catalog>, projected: List<Catalog>, access: HomeLayoutAccess?,
    content: @Composable (List<Catalog>) -> Unit,
) {
    val options = access?.layout?.watch ?: HomeWatchOptions()
    val repository = (LocalContext.current.applicationContext as? VortXApplication)?.catalogRepository as? NativeCatalogRepository
    // Release-only choices need the same native admission, with no history read or block on ordinary rows.
    val watching = options != HomeWatchOptions()
    val counts = rememberMovieSnapshot()?.takeIf { it.enabled && it.hasRepeats && options.watched != HomeWatchedVisibility.HIDE }
    // The same history projection serves the board and repeat badges. Never dim a row just to read it.
    val readOptions = if (counts != null && !options.needsHistory)
        options.copy(watched = HomeWatchedVisibility.DIM) else options
    val releaseSources = rememberReleaseLayout(access)?.layout?.releaseSources.orEmpty()
    val display = if (access != null && (watching || counts != null || releaseSources.isNotEmpty()) && repository != null) {
        val owner = viewModel.homeWatchOwner.collectAsStateWithLifecycle().value
        val generation = viewModel.contentOwnerGeneration.collectAsStateWithLifecycle().value
        if (owner == null || !access.owner.admitsNative(owner.principal, owner.profileId)) null
        else key(access, viewModel, repository, owner, generation, readOptions) {
            val observation = remember {
                repository.homeWatchUpdates(owner, readOptions) { mount, profile ->
                    viewModel.homeWatchOwnerCurrent(owner, generation) && access.admits(mount, profile)
                }.map(::HomeWatchResult)
            }
            val result = observation.collectAsStateWithLifecycle(initialValue = null).value
            if (result == null && watching) return LoadingRail()
            val admitted = result?.admission
            if (admitted == null || !admitted.current()) null else {
                if (!viewModel.homeWatchCurrent(rows, owner, generation)) return LoadingRail()
                val labels = HomeWatchLabels(stringResource(R.string.home_watch_movies), stringResource(R.string.home_watch_series),
                    stringResource(R.string.home_watch_other), stringResource(R.string.home_watch_recent))
                val plays = remember(admitted, counts, owner) {
                    counts?.takeIf { it.owner.native == owner }?.projection(admitted.history, options.watched)
                }
                remember(PublishedHomeRows(rows), PublishedHomeRows(projected), admitted, labels, plays) {
                    HomeWatchDisplay(options.project(projected, admitted.history, labels), owner, plays) {
                        admitted.current() && viewModel.homeWatchCurrent(rows, owner, generation)
                    }
                }
            }
        }
    } else null
    val board = display?.board?.rows ?: projected
    val owner = viewModel.homeWatchOwner.collectAsStateWithLifecycle().value
    val generation = viewModel.contentOwnerGeneration.collectAsStateWithLifecycle().value
    val edits = rememberRecommendations()?.takeIf {
        owner != null && it.snapshot.owner.native == owner && viewModel.homeWatchCurrent(rows, owner, generation)
    }
    // Project only the rendered board. The backing Home snapshot still owns its actions and paging.
    val shown = remember(PublishedHomeRows(board), edits, repository, owner) {
        if (repository == null) board else edits?.snapshot.recommendationBoard(board, owner)
    }
    CompositionLocalProvider(
        LocalHomeWatch provides display,
        LocalHomeRecommendations provides edits,
        LocalCardTrailerAdmission provides { _, expected ->
            owner == expected && viewModel.homeWatchCurrent(rows, owner, generation)
        },
    ) {
        ContinueShelfSurface(owner, shown,
            current = { owner != null && viewModel.homeWatchCurrent(rows, owner, generation) },
            access = access, content = content)
    }
    RecommendationUndo(edits)
}

/** A history card can reuse previously cached artwork, but never consults posters, ratings or metadata services. */
@Composable
internal fun BoxScope.HomeHistoryArt(item: MetaItem) {
    CachedPosterArt(item, ContentScale.Crop)
    SavedPosterBadge(item.type.id, item.id)
}

@Composable
internal fun BoxScope.CachedPosterArt(item: MetaItem, contentScale: ContentScale) {
    DefaultPosterArt(item.name)
    val context = LocalContext.current
    item.poster?.let { poster ->
        val request = remember(context, poster) {
            ImageRequest.Builder(context).data(poster).networkCachePolicy(CachePolicy.DISABLED)
                .diskCachePolicy(CachePolicy.READ_ONLY).memoryCachePolicy(CachePolicy.READ_ONLY).build()
        }
        AsyncImage(request, item.name.displayLabel(), Modifier.fillMaxSize(), contentScale = contentScale)
    }
}
