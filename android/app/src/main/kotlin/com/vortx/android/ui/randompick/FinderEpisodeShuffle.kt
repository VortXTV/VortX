package com.vortx.android.ui.randompick

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.ui.components.chartFocus
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.episodes.shuffleExclusionsOrNull
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

internal class FinderShuffle(
    val detail: MetaDetail,
    val playing: String,
    val excluded: Set<String>,
    val filters: EpisodeChoiceSnapshot,
    val current: () -> Boolean,
)

/** In the player a shuffle, like a search, can only position a card. Switching needs a separate press. */
@Composable
internal fun FinderEpisodeShuffle(
    navigation: EpisodeNavigation, shuffle: FinderShuffle, tv: Boolean,
    onJump: (Episode) -> Unit, dismiss: () -> Unit,
) {
    val latest by rememberUpdatedState(shuffle)
    val scope = rememberCoroutineScope()
    val owner = remember(shuffle.detail.id, shuffle.detail.videos, shuffle.detail.watchedVideoIds,
        shuffle.playing, shuffle.filters, navigation.season) { Any() }
    fun current() = latest.current() && latest.filters === shuffle.filters && shuffle.filters.current()
    val picker = remember(owner) {
        RandomEpisodePickModel(scope, currentOwner = { owner.takeIf { current() } },
            readDetail = { latest.detail }, currentEpisodeId = { latest.playing })
    }
    DisposableEffect(picker) { onDispose { picker.invalidate() } }
    val state by picker.state.collectAsState()
    val back = remember { FocusRequester() }
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(
            Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp)
                .widthIn(max = 580.dp).fillMaxWidth().heightIn(max = 500.dp)
                .background(VortXTheme.colors.surface1, VortXShapes.card).padding(12.dp)
                .playerSheetBackKeys(owner, dismiss).verticalScroll(rememberScrollState()),
        ) {
            IconButton(onClick = dismiss, modifier = Modifier.focusRequester(back).chartFocus()) {
                Icon(VortXIcons.back, stringResource(R.string.episode_shuffle_close), tint = VortXTheme.colors.textPrimary)
            }
            LaunchedEffect(Unit) { back.requestFocus() }
            val rendered = state
            RandomEpisodePickControls(
                state = rendered, season = navigation.season, visible = navigation::visible, tv = tv,
                onConfigure = picker::configure, current = { picker.state.value === rendered && current() },
                pickEnabled = shuffle.filters.shuffleReady,
                onPick = {
                    shuffle.filters.shuffleExclusionsOrNull()?.let { viewer ->
                        picker.pick(viewer + shuffle.excluded, ::current)
                    }
                },
                onOpen = {
                    picker.forAction { _, episode, _ ->
                        if (current() && episode.mayAutoAdvance()) onJump(episode)
                    }
                },
                onPlay = null,
            )
        }
    }
}
