package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.MetaDetail
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SeriesSubtitleMemory
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassPanel
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A local series override is separate from the profile settings and watch history. */
@Composable
internal fun SeriesSubtitleDetailControl(
    viewModel: DetailViewModel,
    detail: MetaDetail,
    tv: Boolean,
    manual: () -> Boolean,
    modifier: Modifier = Modifier,
) {
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val profiles = ProfileStore.sharedOrNull() ?: return
    val roster by profiles.pickerRoster.collectAsStateWithLifecycle()
    if (lifecycle != Lifecycle.State.RESUMED || roster == null || !viewModel.canReviewSeriesSubtitles(detail)) return

    val context = LocalContext.current
    val memory = remember(context) { SeriesSubtitleMemory(context) }
    val scope = rememberCoroutineScope()
    val latestDetail by rememberUpdatedState(detail)
    var revision by remember { mutableIntStateOf(0) }
    var shown by remember(viewModel, detail.id, roster) { mutableStateOf<SeriesSubtitleMemory.Review?>(null) }
    var confirm by remember(shown) { mutableStateOf(false) }
    var failed by remember(shown) { mutableStateOf(false) }
    var busy by remember(shown) { mutableStateOf(false) }
    LaunchedEffect(viewModel, detail.id, roster, revision) {
        val review = withContext(Dispatchers.Default) { memory.review(detail.id) }
        if (viewModel.canReviewSeriesSubtitles(latestDetail)) shown = review
    }

    val review = shown ?: return
    if (review.choice == null) {
        Text("Subtitles · Profile defaults", modifier, style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
        return
    }
    val label = "Series subtitles · ${review.summary}"
    val open = {
        if (manual() && viewModel.canReviewSeriesSubtitles(detail)) confirm = true
    }
    if (tv) TvFilterChip(label, false, open, modifier, leadingIcon = VortXIcons.subtitles)
    else Chip(label, false, open, modifier, leadingIcon = VortXIcons.subtitles)

    if (confirm) {
        val close = {
            if (!busy) {
                if (failed) revision++
                confirm = false
                failed = false
            }
        }
        val reset = reset@{
            if (busy || failed || !viewModel.canReviewSeriesSubtitles(detail)) return@reset
            val owner = PlaybackOwnerEpoch.capture() ?: return@reset
            val access = profiles.preparedPlaybackAccess ?: return@reset
            busy = true
            scope.launch {
                val saved = withContext(Dispatchers.IO) {
                    memory.reset(review, detail.id) {
                        isActive && PlaybackOwnerEpoch.isCurrent(owner) && profiles.preparedPlaybackAccess === access &&
                            profiles.pickerRoster.value === roster
                    }
                }
                if (saved) {
                    shown = null
                    revision++
                } else failed = true
                busy = false
            }
        }
        Dialog(onDismissRequest = close) {
            Column(
                Modifier.vortxGlassPanel(VortXShapes.card).verticalScroll(rememberScrollState()).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Text("Use profile defaults for subtitles?", style = VortXTheme.type.label, color = VortXTheme.colors.textPrimary)
                Text(if (failed) "Couldn’t reset subtitles. Check the current choice and try again."
                    else "This removes the ${review.summary} subtitle choice for ${detail.name} on this device. Your profile settings stay the same.",
                    style = VortXTheme.type.body, color = VortXTheme.colors.textSecondary)
                val cancel = if (failed) "Close" else "Cancel"
                if (tv) {
                    val focus = remember { FocusRequester() }
                    TvFilterChip(cancel, false, close, Modifier.focusRequester(focus), enabled = !busy)
                    LaunchedEffect(failed) { withFrameNanos { }; focus.requestFocus() }
                    if (!failed) TvFilterChip("Use profile defaults", false, reset, enabled = !busy)
                } else {
                    Chip(cancel, false, close, enabled = !busy)
                    if (!failed) Chip("Use profile defaults", false, reset, enabled = !busy)
                }
            }
        }
    }
}
