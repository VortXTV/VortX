package com.vortx.android.ui.randompick

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import com.vortx.android.model.Episode

/** The same episode preview and localized guidance on phone, tablet and TV. */
@Composable
internal fun RandomEpisodePickControls(
    state: RandomEpisodePickState,
    season: Int,
    visible: (Episode) -> Boolean,
    onConfigure: (EpisodeShuffleOptions) -> Unit,
    onPick: () -> Unit,
    onOpen: () -> Unit,
    onPlay: (() -> Unit)?,
    onPrivatePlay: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
    tv: Boolean = false,
    playEnabled: Boolean = true,
    pickEnabled: Boolean = true,
    current: () -> Boolean = { true },
) {
    val preview = state.episode?.takeIf { pickEnabled }?.let {
        val label = if (visible(it)) it.title else stringResource(R.string.episode_find_hidden)
        stringResource(R.string.random_episode_pick_preview, state.seriesName.orEmpty(), it.season, it.episode, label)
    }
    val message = state.notice?.let {
        stringResource(when (it) {
            RandomEpisodePickNotice.EMPTY -> R.string.random_pick_empty_episodes
            RandomEpisodePickNotice.PROFILE_LOCKED -> R.string.random_pick_profile_locked
            RandomEpisodePickNotice.LOAD_ERROR -> R.string.random_pick_episode_error
            RandomEpisodePickNotice.PICK_UNAVAILABLE -> R.string.random_pick_episode_changed
        })
    }
    val options = state.options
    val filters = buildList {
        add(stringResource(R.string.episode_shuffle_show) to options.copy(season = null))
        if (season > 0) add(stringResource(R.string.episode_shuffle_season, season) to options.copy(season = season))
        add(stringResource(R.string.episode_shuffle_repeats) to options.copy(avoidRepeats = !options.avoidRepeats))
    }
    fun admitted(action: () -> Unit): () -> Unit = { if (current()) action() }
    RandomPickControls(
        title = stringResource(R.string.random_episode_pick_title),
        preview = preview,
        message = message,
        loading = state.loading,
        guidance = stringResource(when {
            !pickEnabled -> R.string.episode_shuffle_filters_unavailable
            options.avoidRepeats -> R.string.episode_shuffle_unwatched
            else -> R.string.episode_shuffle_guide
        }),
        filters = filters.mapIndexed { index, (label, choice) ->
            label to if (index == filters.lastIndex) options.avoidRepeats else choice == options
        },
        onFilter = { if (current()) onConfigure(filters[it].second) },
        onPick = admitted(onPick),
        onOpen = admitted(onOpen),
        onPlay = onPlay?.let(::admitted),
        onPrivatePlay = onPrivatePlay?.let(::admitted),
        modifier = modifier,
        tv = tv,
        playEnabled = playEnabled && pickEnabled,
        pickEnabled = pickEnabled,
        dialog = onPlay == null,
    )
}
