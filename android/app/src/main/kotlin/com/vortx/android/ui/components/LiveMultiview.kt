package com.vortx.android.ui.components

import android.view.TextureView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.MultiviewSession
import com.vortx.android.iptv.WallAttempt
import com.vortx.android.iptv.WallAudio
import com.vortx.android.iptv.WallDecoder
import com.vortx.android.iptv.WallHardware
import com.vortx.android.iptv.WallIssue
import com.vortx.android.iptv.WallPane
import com.vortx.android.iptv.WallPhase
import com.vortx.android.iptv.WallReads
import com.vortx.android.iptv.WallState
import com.vortx.android.iptv.WallStation
import com.vortx.android.iptv.WallPublication
import com.vortx.android.iptv.wallPublication
import com.vortx.android.model.Catalog
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private class WallLineup(val publication: WallPublication, val hardware: WallHardware)
private val wallWindow = DialogProperties(usePlatformDefaultWidth = false, dismissOnClickOutside = false)

private fun Modifier.wallBack(back: () -> Unit) = onPreviewKeyEvent { event ->
    if (event.key != Key.Escape && event.key != Key.Back) false
    else {
        if (event.type == KeyEventType.KeyUp) back()
        true
    }
}

@Composable
internal fun LiveMultiview(
    vm: LiveViewModel, rows: UiState.Success<List<Catalog>>, board: LiveStationBoard,
    viewer: ContinueWatchingOwner, access: () -> Boolean, tv: Boolean, close: () -> Unit,
) {
    if (tv) TvAmbientBlocker()
    val context = LocalContext.current.applicationContext
    val repository = (context as? VortXApplication)?.catalogRepository
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val boardCurrent = LocalLiveBoardCurrent.current
    val epoch = remember { PlaybackOwnerEpoch.capture() }
    val scope = rememberCoroutineScope()
    var lineup by remember { mutableStateOf<WallLineup?>(null) }
    var problem by remember { mutableStateOf<Int?>(null) }

    fun current() = scope.isActive && epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) &&
        access() && boardCurrent()

    // Only local reads on entry. The initial grid is empty regardless of the focused channel.
    LaunchedEffect(board) {
        try {
            lineup = withContext(Dispatchers.Default) {
                if (!current() || repository == null) return@withContext null
                val publication = wallPublication(repository, vm, rows, board, viewer, ::current) ?: return@withContext null
                val hardware = WallHardware.probe(context) ?: error("No decoder")
                WallLineup(publication, hardware).takeIf { publication.current() }
            }
            if (lineup == null) problem = R.string.live_wall_empty
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            problem = R.string.live_wall_device
        }
    }
    val ready = lineup
    val wall = remember(ready) { ready?.let { MultiviewSession(it.hardware.capacity, it.publication.current) } }
    val audio = remember(wall) { wall?.let { WallAudio(context, it) } }
    fun leave() {
        wall?.close()
        audio?.close()
        close()
    }
    DisposableEffect(wall, lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_DESTROY) leave()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            wall?.close()
            audio?.close()
        }
    }
    if (ready == null || wall == null || audio == null) {
        Dialog(onDismissRequest = ::leave, properties = wallWindow) {
            val focus = remember { FocusRequester() }
            Column(Modifier.fillMaxSize().wallBack(::leave).background(VortXTheme.colors.canvas).safeDrawingPadding().padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                WallControl(tv, stringResource(R.string.live_guide_back), Modifier.focusRequester(focus), click = ::leave)
                Text(stringResource(problem ?: R.string.live_backup_loading), style = VortXTheme.type.body,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
            LaunchedEffect(Unit) { focus.requestFocus() }
        }
        return
    }
    LaunchedEffect(wall) {
        while (wall.admitted()) delay(500)
        leave()
    }
    val state by wall.state.collectAsStateWithLifecycle()
    LaunchedEffect(state.active) { if (state.active == 0) audio.close() }
    for (pane in state.panes.filterNotNull()) key(pane.attempt) {
        if (pane.phase == WallPhase.BUFFERING || pane.phase == WallPhase.TUNING) LaunchedEffect(pane.phase) {
            delay(25_000)
            wall.failed(pane.attempt)
        }
    }

    MultiviewPanel(wall, ready.publication.choices, tv, close = ::leave, sound = audio::request, start = { attempt ->
        val reads = WallReads(onLimit = { budget ->
            wall.observe(attempt, budget) { enforce -> scope.launch { enforce() } }
        }) { wall.permitted(attempt) }
        val job = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val delivery = withContext(Dispatchers.IO) {
                    if (!isActive || attempt.retired || !wall.admitted()) return@withContext null
                    ready.publication.read(attempt.station, reads::station)
                }
                if (delivery == null) wall.failed(attempt)
                else if (wall.admit(attempt, delivery)) {
                    val url = requireNotNull(delivery.url)
                    val decoder = WallDecoder(context, ready.hardware, reads, wall, attempt)
                    if (wall.attach(attempt, url, decoder)) decoder.start(url)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                wall.failed(attempt)
            }
        }
        attempt.cancel = { reads.close(); job.cancel() }
        job.start()
    })
}

@Composable
private fun WallControl(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false,
    enabled: Boolean = true, click: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected, click, modifier, enabled = enabled, dialog = true)
    else Chip(label, selected, click, modifier.heightIn(min = 48.dp), enabled = enabled, dialog = true)
}

@Composable
internal fun MultiviewPanel(
    wall: MultiviewSession, choices: List<WallStation>, tv: Boolean,
    start: (WallAttempt) -> Unit, close: () -> Unit, sound: () -> Boolean = { true },
) {
    val state by wall.state.collectAsStateWithLifecycle()
    var choosing by remember { mutableStateOf<Int?>(null) }
    var settings by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    val active = state.current
    fun play(index: Int, station: WallStation) {
        val attempt = wall.play(index, station) ?: return
        if (!state.muted && !sound()) wall.mute(true)
        start(attempt)
    }
    fun choose(index: Int?) {
        wall.picker(index != null)
        choosing = index
    }
    fun back() {
        when {
            choosing != null -> choose(null)
            settings -> settings = false
            state.fullscreen -> wall.fullscreen()
            else -> close()
        }
    }

    Dialog(onDismissRequest = ::back, properties = wallWindow) {
        val colors = VortXTheme.colors
        val full = state.fullscreen
        Column(Modifier.fillMaxSize().wallBack(::back).background(if (full) Color.Black else colors.canvas)
            .safeDrawingPadding().padding(if (full) 0.dp else if (tv) 18.dp else 6.dp)) {
            if (!full) {
                WallActions {
                    Text(stringResource(R.string.live_wall_title), style = VortXTheme.type.sectionTitle,
                        modifier = Modifier.semantics { heading() })
                    WallControl(tv, stringResource(R.string.live_guide_back), click = ::back)
                    WallControl(tv, stringResource(R.string.live_wall_count, state.active, state.limit)) { settings = true }
                    WallControl(tv, stringResource(R.string.live_wall_two), selected = state.panes.size == 2) { wall.layout(2) }
                    WallControl(tv, stringResource(R.string.live_wall_four), selected = state.panes.size == 4) { wall.layout(4) }
                }
                val issue = state.issue
                val message = when (issue) {
                    WallIssue.DEVICE -> R.string.live_wall_device
                    WallIssue.LIMIT -> R.string.live_wall_limit
                    WallIssue.PROVIDER -> R.string.live_wall_provider
                    WallIssue.DUPLICATE -> R.string.live_wall_duplicate
                    WallIssue.OCCUPIED -> R.string.live_wall_occupied
                    WallIssue.UNAVAILABLE -> R.string.live_wall_unavailable
                    null -> if (active == null) R.string.live_wall_explain else null
                }
                if (message != null) Text(stringResource(message), style = VortXTheme.type.label,
                    modifier = Modifier.padding(6.dp).semantics { liveRegion = LiveRegionMode.Polite })
            }
            WallGrid(state, Modifier.weight(1f), focus) { index ->
                if (full) wall.fullscreen()
                else if (state.panes[index] == null) choose(index)
                else wall.select(index)
            }
            if (!full && active != null) WallActions {
                if (active.phase == WallPhase.FAILED) WallControl(tv, stringResource(R.string.live_wall_retry)) {
                    play(state.selected, active.attempt.station)
                }
                WallControl(tv, stringResource(R.string.live_wall_replace)) { choose(state.selected) }
                WallControl(tv, stringResource(R.string.live_wall_remove)) { wall.remove(state.selected) }
                WallControl(tv, stringResource(if (state.muted) R.string.live_wall_unmute else R.string.live_wall_mute)) {
                    if (!state.muted || sound()) wall.mute(!state.muted)
                }
                WallControl(tv, stringResource(R.string.live_wall_fullscreen), click = wall::fullscreen)
                WallControl(tv, stringResource(if (state.enlarged) R.string.live_wall_equal else R.string.live_wall_resize),
                    click = wall::resize)
                if (state.selected != 0) WallControl(tv, stringResource(R.string.live_wall_swap), click = wall::swapFirst)
            }
        }
        LaunchedEffect(full, state.selected, state.panes.size, choosing, settings, active?.attempt) {
            if (choosing == null && !settings) focus.requestFocus()
        }
    }
    val target = choosing
    if (target != null) WallChooser(tv, choices, target, ::back) { station ->
        if (choosing == target) {
            choosing = null
            play(target, station)
            wall.picker(false)
        }
    }
    if (settings) WallLimit(tv, wall, state, ::back)
}

@Composable
private fun WallActions(content: @Composable () -> Unit) {
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).focusGroup().padding(7.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) { content() }
}

@Composable
private fun WallGrid(state: WallState, modifier: Modifier, focus: FocusRequester, select: (Int) -> Unit) {
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val columns = if (state.fullscreen || (state.panes.size == 2 && maxWidth < maxHeight)) 1 else 2
        val indices = if (state.fullscreen) listOf(state.selected) else state.panes.indices.toList()
        Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            for (row in indices.chunked(columns)) {
                val large = state.enlarged && state.selected in row
                Row(Modifier.fillMaxWidth().weight(if (large) 1.8f else 1f), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (index in row) {
                        val selected = index == state.selected
                        val cell = Modifier.weight(if (large && selected) 1.8f else 1f).fillMaxSize()
                        WallTile(index, state.panes[index], selected, state.muted || state.picking, state.fullscreen,
                            if (selected) cell.focusRequester(focus) else cell) { select(index) }
                    }
                }
            }
        }
    }
}

@Composable
private fun WallTile(
    index: Int, pane: WallPane?, chosen: Boolean, muted: Boolean, full: Boolean, modifier: Modifier, click: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val shape = VortXShapes.card
    val outline = if (full) Modifier else Modifier.clip(shape).border(if (focused) 4.dp else 2.dp, when {
        focused -> colors.textPrimary
        chosen -> colors.accentBright
        else -> colors.hairline
    }, shape)
    val label = when {
        full -> stringResource(R.string.live_wall_grid)
        pane != null -> stringResource(R.string.live_wall_select)
        else -> stringResource(R.string.live_wall_pick, index + 1)
    }
    Box(modifier.then(outline).background(if (pane == null) colors.surface1 else Color.Black)
        .onFocusChanged { focused = it.isFocused }.semantics { selected = chosen }
        .clickable(role = Role.Button, onClickLabel = label, onClick = click), contentAlignment = Alignment.Center) {
        if (pane == null) {
            Text(label, modifier = Modifier.padding(10.dp), style = VortXTheme.type.cardTitle)
        } else {
            val decoder = pane.attempt.player as? WallDecoder
            if (decoder != null) key(decoder) {
                AndroidView(
                    factory = { context -> TextureView(context).apply {
                        keepScreenOn = true
                        importantForAccessibility = android.view.View.IMPORTANT_FOR_ACCESSIBILITY_NO
                        decoder.display(this)
                    } },
                    modifier = Modifier.aspectRatio(decoder.aspect),
                    onRelease = decoder::detach,
                )
            }
            val title = guideStationText(pane.attempt.station.choice.listing.channel)
            val status = stringResource(when (pane.phase) {
                WallPhase.TUNING -> R.string.live_wall_tuning
                WallPhase.BUFFERING -> R.string.live_wall_buffering
                WallPhase.FAILED -> R.string.live_wall_failed
                WallPhase.PLAYING -> if (chosen && !muted) R.string.live_wall_audio else R.string.live_wall_silent
            })
            Column(Modifier.align(Alignment.BottomStart).fillMaxWidth().background(Color.Black.copy(alpha = 0.78f))
                .padding(horizontal = 10.dp, vertical = 6.dp)) {
                Text(title, style = VortXTheme.type.cardTitle.copy(color = Color.White), maxLines = 1, overflow = TextOverflow.Ellipsis)
                val text = if (pane.phase == WallPhase.PLAYING) stringResource(R.string.live_wall_playing) + " · " + status else status
                Text(if (full) "$text · $label" else text, style = VortXTheme.type.label.copy(color = Color.White),
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun WallLimit(tv: Boolean, wall: MultiviewSession, state: WallState, back: () -> Unit) {
    var draft by remember { mutableStateOf(state.limit) }
    Dialog(onDismissRequest = back, properties = wallWindow) {
        val focus = remember { FocusRequester() }
        LazyColumn(Modifier.fillMaxSize().wallBack(back).background(VortXTheme.colors.canvas).safeDrawingPadding(),
            contentPadding = PaddingValues(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { WallControl(tv, stringResource(R.string.live_layout_cancel), Modifier.focusRequester(focus), click = back) }
            item {
                Text(stringResource(R.string.live_wall_permission), style = VortXTheme.type.sectionTitle,
                    modifier = Modifier.semantics { heading() })
                Text(stringResource(R.string.live_wall_warning, wall.capacity), style = VortXTheme.type.body)
            }
            item {
                WallActions {
                    for (number in 1..wall.capacity) WallControl(tv, number.toString(), selected = draft == number,
                        enabled = number >= state.active) { draft = number }
                }
            }
            item {
                WallControl(tv, stringResource(R.string.live_wall_confirm, draft), selected = true) {
                    if (wall.confirm(draft)) back()
                }
            }
        }
        LaunchedEffect(Unit) { focus.requestFocus() }
    }
}

@Composable
private fun WallChooser(
    tv: Boolean, choices: List<WallStation>, target: Int, back: () -> Unit, play: (WallStation) -> Unit,
) {
    Dialog(onDismissRequest = back, properties = wallWindow) {
        val colors = VortXTheme.colors
        val keyboard = LocalSoftwareKeyboardController.current
        val input = LocalFocusManager.current
        val focus = remember { FocusRequester() }
        var query by remember { mutableStateOf("") }
        val visible = remember(choices, query) { choices.filter { it.matches(query) } }
        Column(Modifier.fillMaxSize().wallBack(back).background(colors.canvas).safeDrawingPadding().imePadding().padding(12.dp)) {
            WallActions {
                WallControl(tv, stringResource(R.string.live_layout_cancel), Modifier.focusRequester(focus), click = back)
                Text(stringResource(R.string.live_wall_picker, target + 1), style = VortXTheme.type.sectionTitle,
                    modifier = Modifier.semantics { heading() })
            }
            LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (choices.size > 6) item {
                    OutlinedTextField(value = query, onValueChange = { query = it }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                        label = { Text(stringResource(R.string.live_backup_search)) },
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { keyboard?.hide(); input.moveFocus(FocusDirection.Down) }))
                }
                if (visible.isEmpty()) item { Text(stringResource(R.string.live_layout_empty), style = VortXTheme.type.body) }
                items(visible, key = { it.key }) { station ->
                    val choice = station.choice
                    var focused by remember { mutableStateOf(false) }
                    Row(Modifier.fillMaxWidth().clip(VortXShapes.card).background(colors.surface1)
                        .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, VortXShapes.card)
                        .onFocusChanged { focused = it.isFocused }
                        .clickable(role = Role.Button) { play(station) }.heightIn(min = 56.dp).padding(12.dp),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        Column(Modifier.weight(1f)) {
                            Text(guideStationText(choice.listing.channel), style = VortXTheme.type.cardTitle, maxLines = 2,
                                overflow = TextOverflow.Ellipsis)
                            Text(stringResource(R.string.live_backup_location, choice.playlist, guideListingText(choice.group),
                                choice.position), style = VortXTheme.type.label.copy(color = colors.textSecondary))
                        }
                        Text(stringResource(R.string.live_wall_play), style = VortXTheme.type.label)
                    }
                }
            }
        }
        LaunchedEffect(Unit) { focus.requestFocus() }
    }
}
