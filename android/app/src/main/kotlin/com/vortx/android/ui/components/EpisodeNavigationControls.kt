package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ratings.EpisodeScores
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.randompick.FinderEpisodeShuffle
import com.vortx.android.ui.randompick.FinderShuffle
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun rememberEpisodeVisit(path: Any, title: String, season: Int): EpisodeVisit {
    val viewer = ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val ratings = remember(viewer, path, title) { mutableMapOf<Int, Map<Int, EpisodeScores>>() }
    val visit = remember(viewer, path, title, season) { EpisodeVisit(viewer, path, title, season, ratings) }
    DisposableEffect(visit) { onDispose(visit::retire) }
    return visit
}

internal fun EpisodeVisit.admits(path: Any, title: String, season: Int) =
    current(ProfileStore.sharedOrNull()?.preparedPlaybackAccess, path, title, season)

/** Cancelling a queued play can publish a return-to-the-old-episode anchor. A deliberate
 * browse owns its position, so consume just that new request before jumping to a different card. */
internal fun DetailViewModel.beginEpisodeBrowse(manual: () -> Boolean): Boolean {
    val previous = episodeBrowseAnchor.value?.revision
    if (!manual()) return false
    episodeBrowseAnchor.value?.takeIf { !it.showSources && it.revision != previous }
        ?.let { consumeEpisodeBrowseAnchor(it.revision) }
    return true
}

@Composable
internal fun EpisodeNavigationControls(
    navigation: EpisodeNavigation,
    visit: EpisodeVisit,
    order: EpisodeOrder,
    tv: Boolean,
    isCurrent: () -> Boolean,
    onOrder: (EpisodeOrder) -> Unit,
    onJump: (Episode) -> Unit,
    modifier: Modifier = Modifier,
    numbering: com.vortx.android.ui.episodes.EpisodeOrderAccess? = null,
) {
    if (navigation.all.isEmpty()) return
    SideEffect { visit.observeScores(navigation) }
    var finding by remember(visit) { mutableStateOf(false) }
    var chartOpen by remember(visit) { mutableStateOf(false) }
    val chartTrigger = remember(visit) { FocusRequester() }
    val input = LocalInputModeManager.current
    var restoreChartFocus by remember(visit) { mutableStateOf(false) }
    LaunchedEffect(restoreChartFocus) {
        if (restoreChartFocus) {
            withFrameNanos { }
            if (isCurrent()) {
                try {
                    chartTrigger.requestFocus()
                } catch (_: IllegalStateException) {
                    // The host may have recycled the lazy row while the window was closing.
                }
            }
            restoreChartFocus = false
        }
    }
    LazyRow(
        modifier = modifier.fillMaxWidth(),
        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (navigation.all.size > 1) item {
            val label = stringResource(R.string.episode_find)
            val open = { if (isCurrent()) finding = true }
            if (tv) TvFilterChip(label, false, open, leadingIcon = VortXIcons.search)
            else Chip(label, false, open, leadingIcon = VortXIcons.search)
        }
        item(key = "episode-chart") {
            val label = stringResource(R.string.episode_chart)
            val open = { if (isCurrent()) chartOpen = true }
            val trigger = Modifier.focusRequester(chartTrigger)
            if (tv) TvFilterChip(label, false, open, trigger, leadingIcon = VortXIcons.starFill)
            else Chip(label, false, open, trigger.chartFocus(), leadingIcon = VortXIcons.starFill)
        }
        if (numbering != null) item(key = "episode-numbering") {
            com.vortx.android.ui.episodes.EpisodeOrderControl(numbering, visit, tv, isCurrent, onJump)
        }
        orderChips(navigation, order, tv, dialog = false) { if (isCurrent()) onOrder(it) }
    }
    if (finding) EpisodeFinderDialog(navigation, tv, onJump = onJump, dismiss = { finding = false },
        order = order, onOrder = { if (isCurrent()) onOrder(it) })
    if (chartOpen) {
        if (!isCurrent()) SideEffect { chartOpen = false }
        else EpisodeSeasonChartDialog(navigation, visit, tv,
            dismiss = {
                chartOpen = false
                restoreChartFocus = tv || input.inputMode == InputMode.Keyboard
            },
            onJump = { target ->
                chartOpen = false
                if (isCurrent()) onJump(target)
            },
        )
    }
}

private fun LazyListScope.orderChips(
    navigation: EpisodeNavigation, order: EpisodeOrder, tv: Boolean, dialog: Boolean, select: (EpisodeOrder) -> Unit,
) {
    if (navigation.natural.size < 2) return
    for (choice in EpisodeOrder.entries) {
        if (choice == EpisodeOrder.RATING && !navigation.canRate) continue
        item(key = choice.name) {
            val label = stringResource(when (choice) {
                EpisodeOrder.ASCENDING -> R.string.episode_order_first
                EpisodeOrder.DESCENDING -> R.string.episode_order_last
                EpisodeOrder.RATING -> R.string.episode_order_rating
                EpisodeOrder.UNWATCHED -> R.string.episode_order_unwatched
                EpisodeOrder.OLDEST -> R.string.episode_order_oldest
                EpisodeOrder.NEWEST -> R.string.episode_order_newest
            })
            if (tv) TvFilterChip(label, choice == order, { select(choice) }, dialog = dialog)
            else Chip(label, choice == order, { select(choice) }, Modifier.chartFocus(), dialog = dialog)
        }
    }
}

/** A separate window keeps typing, Back and remote navigation local to the finder. */
@Composable
internal fun EpisodeFinderDialog(
    navigation: EpisodeNavigation,
    tv: Boolean,
    onJump: (Episode) -> Unit,
    dismiss: () -> Unit,
    order: EpisodeOrder = EpisodeOrder.ASCENDING,
    onOrder: (EpisodeOrder) -> Unit,
    shuffle: FinderShuffle? = null,
) {
    val field = remember { FocusRequester() }
    var query by remember { mutableStateOf("") }
    var shuffling by remember { mutableStateOf(false) }
    val index = key(navigation, order) {
        produceState<EpisodeFinderIndex?>(null) {
            value = withContext(Dispatchers.Default) { EpisodeFinderIndex(navigation, order) }
        }.value
    }
    val rendered = query
    val results = remember(index, rendered) { index?.find(rendered) }
    // Two different queries can produce structurally equal lists. Retire callbacks by visit
    // and query revision, independently of result equality.
    val revision = remember(navigation, rendered, order) { Any() }
    val latestRevision by rememberUpdatedState(revision)
    var open by remember { mutableStateOf(true) }
    DisposableEffect(Unit) { onDispose { open = false } }
    fun close() {
        if (!open) return
        open = false
        dismiss()
    }
    fun jump(row: Episode) {
        if (!open || query != rendered || latestRevision !== revision) return
        close()
        onJump(row)
    }
    if (shuffling && shuffle != null) {
        FinderEpisodeShuffle(navigation, shuffle, tv, onJump = ::jump, dismiss = { shuffling = false })
        return
    }
    Dialog(onDismissRequest = ::close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val keyboard = LocalSoftwareKeyboardController.current
        val colors = VortXTheme.colors
        Column(
            Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp)
                .widthIn(max = 580.dp).fillMaxWidth().heightIn(max = 500.dp)
                .background(colors.surface1, VortXShapes.card).padding(12.dp)
                .playerSheetBackKeys(navigation, ::close),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = ::close) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.episode_find_close))
                }
                OutlinedTextField(
                    value = query,
                    onValueChange = { query = it },
                    singleLine = true,
                    label = { Text(stringResource(R.string.episode_find_season, navigation.season), maxLines = 1) },
                    placeholder = { Text(stringResource(R.string.episode_find_hint), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    trailingIcon = if (query.isNotEmpty()) ({
                        IconButton(onClick = { query = ""; field.requestFocus() }) {
                            Icon(Icons.Default.Clear, stringResource(R.string.episode_find_clear))
                        }
                    }) else null,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                    keyboardActions = KeyboardActions(onSearch = { keyboard?.hide() }),
                    modifier = Modifier.weight(1f).focusRequester(field),
                )
            }
            LaunchedEffect(Unit) { field.requestFocus() }
            if (shuffle != null || navigation.natural.size > 1) {
                LazyRow(contentPadding = PaddingValues(6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (shuffle != null) item(key = "shuffle") {
                        val label = stringResource(R.string.episode_shuffle)
                        val action = {
                            if (open && shuffle.current()) {
                                keyboard?.hide()
                                shuffling = true
                            }
                        }
                        if (tv) TvFilterChip(label, false, action, dialog = true)
                        else Chip(label, false, action, Modifier.chartFocus(), dialog = true)
                    }
                    orderChips(navigation, order, tv, dialog = true) {
                        if (open && latestRevision === revision) onOrder(it)
                    }
                }
            }
            if (results == null) {
                LinearProgressIndicator(Modifier.fillMaxWidth())
            } else if (results.isEmpty()) {
                Text(stringResource(R.string.episode_find_empty), color = colors.textSecondary,
                    modifier = Modifier.padding(12.dp).semantics { liveRegion = LiveRegionMode.Polite })
            } else key(rendered, order) {
                LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false)) {
                    if (rendered.isBlank() && !index?.ranges.isNullOrEmpty()) item {
                        LazyRow(contentPadding = PaddingValues(6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(index.ranges) { range ->
                                val label = stringResource(R.string.episode_find_range, range.first, range.last)
                                if (tv) TvFilterChip(label, false, { jump(range.target) }, dialog = true)
                                else Chip(label, false, { jump(range.target) }, dialog = true)
                            }
                        }
                    }
                    items(results, key = { it.id }) { row ->
                        val visible = navigation.visible(row)
                        val go = stringResource(R.string.episode_find_jump, row.season, row.episode)
                        var focused by remember { mutableStateOf(false) }
                        Column(
                            Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
                                .then(if (focused) Modifier.border(2.dp, colors.accentBright, VortXShapes.card) else Modifier)
                                .clickable(role = Role.Button, onClickLabel = go) { jump(row) }
                                .heightIn(min = 52.dp).padding(12.dp),
                            verticalArrangement = Arrangement.Center,
                        ) {
                            val label = if (visible) row.title.displayLabel() else stringResource(R.string.episode_find_hidden)
                            Text("S${row.season} E${row.episode} · $label", style = VortXTheme.type.cardTitle,
                                maxLines = 1, overflow = TextOverflow.Ellipsis)
                            navigation.synopsis(row)?.takeIf { it.isNotBlank() }?.let { synopsis ->
                                Text(synopsis.displayLabel(multiline = true), color = colors.textSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }
            }
        }
    }
}
