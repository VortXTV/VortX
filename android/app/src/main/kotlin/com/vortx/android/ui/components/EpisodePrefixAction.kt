package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.engine.TvSeriesPlan
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.tv.TvProfileButton
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.launch

internal class EpisodePrefixAction(private val title: String, private val open: (Episode, FocusRequester) -> Unit) {
    fun forEpisode(row: Episode): ((FocusRequester) -> Unit)? =
        if (TvSeriesPlan.canMarkThrough(title, row)) ({ trigger -> open(row, trigger) }) else null
}

@Composable
internal fun EpisodePrefixButton(code: String, tv: Boolean, open: (FocusRequester) -> Unit) {
    val trigger = remember(code) { FocusRequester() }
    val label = stringResource(R.string.episode_prefix_action)
    val modifier = Modifier.focusRequester(trigger).semantics { contentDescription = "$label, $code" }
    if (tv) TvFilterChip(stringResource(R.string.episode_prefix_short), false, { open(trigger) }, modifier)
    else Chip(label, false, { open(trigger) }, modifier.heightIn(min = 48.dp))
}

private class PrefixRequest(val review: EpisodePrefixReview, val trigger: FocusRequester)

/** Own the dialog above the lazy cards. A recycled row cannot change the endpoint or confirm a new visit. */
@Composable
internal fun rememberEpisodePrefixAction(
    viewModel: DetailViewModel,
    detail: MetaDetail,
    visit: EpisodeVisit,
    viewer: Any?,
    tv: Boolean,
    visitCurrent: () -> Boolean,
): EpisodePrefixAction? {
    if (!viewModel.canMarkThrough(detail, viewer)) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val input = LocalInputModeManager.current
    var pending by remember(visit) { mutableStateOf<PrefixRequest?>(null) }
    var restore by remember(visit) { mutableStateOf<FocusRequester?>(null) }
    LaunchedEffect(restore) {
        val trigger = restore ?: return@LaunchedEffect
        withFrameNanos { }
        if (pending == null && visitCurrent()) {
            try {
                trigger.requestFocus()
            } catch (_: IllegalStateException) {
                // The grid page may have been recycled while closing the dialog.
            }
        }
        restore = null
    }
    pending?.let { prompt -> key(prompt) {
        val request = prompt.review
        val scope = rememberCoroutineScope()
        var plan by remember { mutableStateOf<TvSeriesPlan?>(null) }
        var checking by remember { mutableStateOf(true) }
        var saving by remember { mutableStateOf(false) }
        var failed by remember { mutableStateOf(false) }
        fun close() {
            request.close()
            if (pending !== prompt) return
            pending = null
            if (tv || input.inputMode == InputMode.Keyboard) restore = prompt.trigger
        }
        DisposableEffect(lifecycle) {
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) close() }
            lifecycle.addObserver(observer)
            onDispose {
                request.close()
                lifecycle.removeObserver(observer)
            }
        }
        LaunchedEffect(request) {
            if (!request.current()) return@LaunchedEffect close()
            plan = viewModel.inspectTvSeries(request.shown, request.episode)
            if (!request.current()) return@LaunchedEffect close()
            failed = plan == null
            checking = false
        }

        val reviewed = plan
        val count = reviewed?.ids?.size ?: 0
        val confirm = !checking && !saving && !failed && count > 0
        Dialog(onDismissRequest = ::close) {
            val colors = VortXTheme.colors
            val cancel = remember { FocusRequester() }
            Column(Modifier.fillMaxWidth().background(colors.canvas, VortXShapes.card)
                .verticalScroll(rememberScrollState()).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text(stringResource(R.string.episode_prefix_endpoint, request.episode.season, request.episode.episode),
                    Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
                val message = when {
                    checking -> stringResource(R.string.episode_prefix_checking)
                    saving -> stringResource(R.string.episode_prefix_saving)
                    failed -> stringResource(R.string.episode_prefix_error)
                    count == 0 -> stringResource(R.string.episode_prefix_empty)
                    else -> pluralStringResource(R.plurals.episode_prefix_count, count, count)
                }
                Text(message, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    style = VortXTheme.type.body, color = colors.textPrimary)
                if (!checking && !saving && !failed) {
                    Text(stringResource(R.string.episode_prefix_scope), style = VortXTheme.type.body, color = colors.textSecondary)
                    if (reviewed?.prefix?.gaps == true) {
                        Text(stringResource(R.string.episode_prefix_gaps), style = VortXTheme.type.body, color = colors.textPrimary)
                    }
                }
                val closeLabel = stringResource(if (failed || (!checking && count == 0)) android.R.string.ok else android.R.string.cancel)
                if (tv) TvProfileButton(closeLabel, modifier = Modifier.focusRequester(cancel), dialog = true, onClick = ::close)
                else Chip(closeLabel, false, ::close, Modifier.focusRequester(cancel).heightIn(min = 48.dp), dialog = true)
                LaunchedEffect(saving) { withFrameNanos { }; cancel.requestFocus() }
                if (confirm && reviewed != null) {
                    val save = save@{
                        if (saving || failed || plan !== reviewed) return@save
                        if (!request.claim(reviewed)) return@save close()
                        saving = true
                        scope.launch {
                            val saved = viewModel.applyTvSeries(request.shown, reviewed, request::current)
                            if (saved != null || !request.current()) close()
                            else {
                                failed = true
                                saving = false
                            }
                        }
                    }
                    val label = stringResource(R.string.episode_prefix_confirm)
                    if (tv) TvProfileButton(label, dialog = true, onClick = save)
                    else Chip(label, false, save, Modifier.heightIn(min = 48.dp), dialog = true)
                }
            }
        }
    } }
    return EpisodePrefixAction(detail.id) { episode, trigger ->
        if (pending == null && lifecycle.currentState == Lifecycle.State.RESUMED &&
            visitCurrent() && viewModel.canMarkThrough(detail, viewer)) {
            val request = EpisodePrefixReview(detail, episode) {
                visitCurrent() && viewModel.canMarkThrough(detail, viewer)
            }
            pending = PrefixRequest(request, trigger)
        }
    }
}
