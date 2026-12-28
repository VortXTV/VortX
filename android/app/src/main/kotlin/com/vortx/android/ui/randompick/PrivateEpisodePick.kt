package com.vortx.android.ui.randompick

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.episodes.episodeBookChanges
import com.vortx.android.ui.viewmodel.DetailViewModel
import java.time.Instant

private data class PrivateEpisodeRequest(val episode: Episode, val revision: Long, val options: EpisodeShuffleOptions)

/** A private pick opens the normal private confirmation for one exact foreground episode.
 * Never route a missing private choice to ordinary Play or carry the request across a viewer change. */
@Composable
internal fun rememberPrivateEpisodePick(
    vm: DetailViewModel, viewer: Any?, detail: MetaDetail?, selected: String?,
    begin: () -> Boolean, openPrivateChoices: () -> Unit,
): (() -> Unit)? {
    val profiles = ProfileStore.sharedOrNull() ?: return null
    if (viewer == null || profiles.active?.isKids != false || profiles.needsPicker || detail == null) return null
    var pending by remember(vm, viewer, detail.id) { mutableStateOf<PrivateEpisodeRequest?>(null) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val open by rememberUpdatedState(openPrivateChoices)
    fun current() = profiles.preparedPlaybackAccess === viewer && !profiles.needsPicker &&
        profiles.active?.isKids == false && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        vm.canUseEpisodeChoices(detail)
    val request = pending
    if (request != null) {
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { pending = null }
        val cancel = remember { FocusRequester() }
        AlertDialog(
            onDismissRequest = { pending = null },
            text = { Text(stringResource(R.string.episode_shuffle_private_pending)) },
            confirmButton = {
                TextButton(onClick = { pending = null }, modifier = Modifier.focusRequester(cancel)) {
                    Text(stringResource(R.string.private_play_cancel))
                }
                LaunchedEffect(Unit) { withFrameNanos { }; cancel.requestFocus() }
            },
        )
        LaunchedEffect(request, detail, selected) {
            val (episode, revision, options) = request
            if (!current() || vm.selectedEpisodeId.value != episode.id || episodeBookChanges.value != revision) {
                pending = null
                return@LaunchedEffect
            }
            // Selection and metadata have separate StateFlows. Wait for both before using the
            // matching private chooser, which is keyed to the Detail rendered on screen.
            if (selected != episode.id || (vm.meta.value as? UiState.Success)?.data !== detail) return@LaunchedEffect
            val allowed = vm.awaitPrivateEpisodeChoices(detail, episode)
            if (pending === request) {
                pending = null
                if (allowed && current() && episodeBookChanges.value == revision &&
                    episode in options.candidates(detail, Instant.now())) open()
            }
        }
    }
    return {
        if (pending == null && current() && begin()) {
            val revision = episodeBookChanges.value
            val options = vm.randomEpisodePickState.value.options
            vm.openRandomEpisode { episode ->
                if (current() && episodeBookChanges.value == revision) {
                    pending = PrivateEpisodeRequest(episode, revision, options)
                }
            }
        }
    }
}
