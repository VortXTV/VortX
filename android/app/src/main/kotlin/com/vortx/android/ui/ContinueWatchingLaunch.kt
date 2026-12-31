package com.vortx.android.ui

import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.downloads.DownloadedContinueWatchingRequest
import com.vortx.android.downloads.continueWatchingDownloadTarget
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.EpisodeResolutionBudget
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.ui.viewmodel.PreparedEpisodePick
import com.vortx.android.ui.viewmodel.PreparedUpNextStart
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/** Only an admitted local card tap can create a request. Nothing here survives recreation. */
internal data class ContinueWatchingRequest(
    val item: MetaItem,
    val generation: Long,
    val local: DownloadedContinueWatchingRequest?,
    val upNext: PreparedEpisodePick?,
    val localChecked: Boolean,
    private val profile: Any,
    private val settings: Long,
    private val credentials: Long,
) {
    fun matches(current: MetaItem, visit: Long): Boolean = generation == visit && current.type == item.type &&
        current.id == item.id && current.preferredEpisode == item.preferredEpisode &&
        current.continueWatchingAdmission === item.continueWatchingAdmission

    fun isCurrent() = profile === ProfileStore.sharedOrNull()?.preparedPlaybackAccess &&
        settings == SourceSettingsRevision.revision.value && credentials == DebridKeys.credentialRevision.value &&
        item.continueWatchingAdmission?.canStart() == true && local?.isCurrent() != false

    companion object {
        fun capture(context: Context, item: MetaItem, generation: Long): ContinueWatchingRequest? {
            val admission = item.continueWatchingAdmission ?: return null
            val profile = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return null
            if (admission.downloadedResumeOwner == null || !admission.canStart() ||
                item.continueWatchingUnavailableMessage != null || item.progress?.let { it !in 0f..<1f } == true ||
                item.resumeSeconds?.let { !it.isFinite() || it < 0 || it * 1000 >= Long.MAX_VALUE } == true) return null
            when (item.type) {
                MediaType.MOVIE -> if (item.watched || item.preferredEpisode != null) return null
                MediaType.SERIES -> if (item.preferredEpisode?.videoIdentity.isNullOrBlank()) return null
                else -> return null
            }
            val local = DownloadedContinueWatchingRequest.capture(item, generation)
            if (local == null && continueWatchingDownloadTarget(item) != null) return null
            return ContinueWatchingRequest(item, generation, local, PreparedUpNextStart.pickFor(context, item),
                local == null, profile, SourceSettingsRevision.revision.value, DebridKeys.credentialRevision.value)
                .takeIf { it.isCurrent() }
        }
    }
}

@Composable
internal fun ContinueWatchingProgress(cancel: () -> Unit) {
    BackHandler(onBack = cancel)
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE, onEvent = cancel)
    Column(Modifier.fillMaxSize().padding(VortXTheme.spacing.edge), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md, Alignment.CenterVertically)) {
        CircularProgressIndicator(color = VortXTheme.colors.accent)
        Text(stringResource(R.string.continue_watching_starting), style = VortXTheme.type.cardTitle,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        GlassButton(onClick = cancel) { Text(stringResource(android.R.string.cancel)) }
    }
}

/** Resolve behind a cancellable surface. Compose Detail only if the viewer needs to make a choice. */
@Composable
internal fun ContinueWatchingLaunch(
    request: ContinueWatchingRequest,
    viewModel: DetailViewModel,
    current: () -> Boolean,
    cancel: () -> Unit,
    finish: () -> Unit,
    play: (Playable, MetaDetail) -> Unit,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val ownsRoute by rememberUpdatedState(current)
    fun admitted() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && ownsRoute() && request.isCurrent()
    ContinueWatchingProgress {
        cancel()
        viewModel.abandonPlaybackRoute()
    }
    // A terminal error or file choice needs Detail immediately, even before the source deadline.
    LaunchedEffect(viewModel, request) {
        combine(viewModel.meta, viewModel.metaUnavailable, viewModel.streams, viewModel.movieFiles.shown) {
                meta, unavailable, rows, prompt ->
            unavailable || meta is UiState.Error || rows is UiState.Error || prompt != null
        }.first { it }
        finish()
    }
    LaunchedEffect(viewModel, request) {
        try {
            if (!admitted()) return@LaunchedEffect
            val ready = withTimeoutOrNull(EpisodeResolutionBudget.OUTER_MS) {
                viewModel.playContinueWatching(request.item, request.upNext, ::admitted)
            } ?: return@LaunchedEffect
            val detail = (viewModel.meta.value as? UiState.Success)?.data ?: return@LaunchedEffect
            if (viewModel.playback.value !== ready || !admitted() || !ready.isAdmitted()) return@LaunchedEffect
            viewModel.acceptPlayerMount(ready.playable, localCard = request.item)
            viewModel.clearPlayback()
            try {
                play(ready.playable, detail)
            } catch (failure: Throwable) {
                viewModel.abandonPlaybackRoute()
                throw failure
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // The original title remains available for a manual choice after a source error.
        } finally {
            val pending = viewModel.playback.value
            if (pending is Playback.Resolving || pending is Playback.Ready) viewModel.abandonPlaybackRoute()
            finish()
        }
    }
}
