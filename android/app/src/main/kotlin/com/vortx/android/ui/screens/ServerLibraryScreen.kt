package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.mediaserver.LibraryRequestLimited
import com.vortx.android.mediaserver.ServerBrowseCursor
import com.vortx.android.mediaserver.ServerBrowseFilter
import com.vortx.android.mediaserver.ServerLibrary
import com.vortx.android.mediaserver.ServerPage
import com.vortx.android.mediaserver.ServerRow
import com.vortx.android.mediaserver.ServerShelf
import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerScreen
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

private data class LibraryLocation(
    val title: String,
    val shelves: List<ServerShelf>,
    val parent: LibraryLocation? = null,
    val selected: Int = 0,
    val views: List<LibraryView> = shelves.map { LibraryView() },
)

private class LibraryView {
    var cursor by mutableStateOf(ServerBrowseCursor())
    var filters by mutableStateOf(ServerBrowseFilter())
    private var original = ServerBrowseFilter()

    fun apply(next: ServerBrowseFilter, destination: ServerBrowseCursor?) {
        if (destination?.term != null && cursor.term == null) original = filters
        if (destination != null) cursor = destination
        if (next != filters) {
            if (destination == null) {
                cursor.firstVisible = 0
                cursor.scrollOffset = 0
            }
            cursor.focused = 0
            filters = next
        }
    }

    fun endSearch() {
        cursor = cursor.returnTo ?: return
        filters = original
    }
}

private class ReplayRequest(val row: ServerRow)

/** Keep only one page visible. Going back re-reads the original page with the current grant. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ServerLibraryScreen(name: String, library: ServerLibrary, onBack: () -> Unit, modifier: Modifier) {
    var location by remember(library) { mutableStateOf(LibraryLocation(name, library.shelves)) }
    val here = location
    val view = here.views[here.selected]
    val cursor = view.cursor
    val filters = view.filters
    var editing by remember(here, cursor) { mutableStateOf(false) }
    var refresh by remember(here) { mutableStateOf(0) }
    var page by remember(here, cursor, refresh) { mutableStateOf<ServerPage?>(null) }
    var failure by remember(here, cursor, refresh) { mutableStateOf<String?>(null) }
    var requested by remember(here, cursor, refresh) { mutableStateOf<ReplayRequest?>(null) }
    var playback by remember(here, cursor, refresh) { mutableStateOf<Playable?>(null) }
    var replayFailed by remember(here, cursor, refresh) { mutableStateOf(false) }
    val revision = refresh
    val shelf = here.shelves[here.selected]
    fun mounted() = location === here && cursor === view.cursor && refresh == revision && library.current()
    fun back() {
        if (requested != null) {
            requested = null
            playback?.playbackLease?.close()
            playback = null
            return
        }
        if (cursor.returnTo != null && mounted()) {
            view.endSearch()
            return
        }
        val parent = here.parent
        if (parent == null || !library.current()) onBack() else location = parent
    }
    BackHandler { back() }
    DisposableEffect(here, cursor, revision) {
        onDispose {
            requested = null
            playback?.playbackLease?.close()
        }
    }
    LaunchedEffect(here, cursor, revision, requested) {
        val request = requested ?: return@LaunchedEffect
        val row = request.row
        val action = row.replay ?: return@LaunchedEffect
        val original = page ?: return@LaunchedEffect
        fun replayMounted() = requested === request && mounted() && original === page &&
            original.rows.any { it === row }
        val selected = action.open(::replayMounted)
        if (!replayMounted()) {
            selected?.playbackLease?.close()
        } else if (selected != null) {
            playback = selected
        } else {
            requested = null
            replayFailed = true
        }
    }
    LaunchedEffect(here, cursor, refresh) {
        try {
            val result = shelf.read(cursor.offset, cursor.term)
            if (mounted()) {
                if (shelf.browsable) cursor.index(result)
                library.displayed(shelf, cursor, result)
                page = result
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: LibraryRequestLimited) {
            failure = "The server received too many requests. Wait before refreshing this page."
        } catch (_: Exception) {
            failure = "Couldn’t read this page. Check the server and refresh."
        }
    }
    // Expire finished programmes locally. Only a viewer action may request another TV page.
    val result = page
    val today = LocalDate.now(ZoneOffset.UTC)
    var visibleRows by remember(result, filters, today) {
        mutableStateOf(filters.applyTo(result?.rows.orEmpty(), today))
    }
    LaunchedEffect(result, filters, today) {
        for (end in result?.rows.orEmpty().mapNotNull { it.endsAt }.distinct().sorted()) {
            delay(Duration.between(Instant.now(), end).toMillis() + 1)
            val now = Instant.now()
            visibleRows = visibleRows.filter { it.endsAt == null || it.endsAt > now }
        }
    }
    val playing = playback
    if (playing != null) {
        PlayerScreen(playable = playing, onBack = { if (playback === playing) back() }, onError = {
            if (playback === playing) { replayFailed = true; back() }
        },
            isTvPlayer = LocalContext.current.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_LEANBACK))
        return
    }
    if (editing && result != null && shelf.browsable) {
        ServerBrowseDialog(result, cursor, filters, shelf.canSearchServer, onDismiss = { editing = false }) { next, destination ->
            editing = false
            if (mounted() && result === page && filters == view.filters) view.apply(next, destination)
        }
    }
    val colors = VortXTheme.colors
    val gap = VortXTheme.spacing.sm
    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text(here.title, style = VortXTheme.type.cardTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = ::back) { NavigationBackIcon(contentDescription = "Back") }
                },
                actions = {
                    IconButton(onClick = { refresh++ }, enabled = failure != null || page != null) {
                        Icon(VortXIcons.refresh, contentDescription = "Refresh this page")
                    }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = Modifier.fillMaxSize().padding(padding).padding(horizontal = VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(gap),
        ) {
            if (here.parent != null) {
                Text(name, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
            if (here.shelves.size > 1) {
                Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(gap)) {
                    here.shelves.forEachIndexed { index, destination ->
                        ServerBrowseChip(label = destination.label, selected = here.selected == index, onClick = {
                            if (mounted() && here.selected != index) location = here.copy(selected = index)
                        })
                    }
                }
            }
            if (shelf.television) {
                Text("Replay is checked on request for completed recordings. Manage recordings on your server.",
                    style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
            result?.notice?.let { note ->
                Text(note, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
            shelf.archive?.let { archive ->
                ServerBrowseChip(archive.label, selected = false, onClick = {
                    if (mounted()) {
                        location = LibraryLocation(here.title, listOf(archive), parent = here)
                    }
                })
            }
            if (replayFailed) {
                Text("Replay unavailable. Check your access and refresh the recording. No live channel was opened.",
                    style = VortXTheme.type.label)
            }
            if (shelf.browsable || cursor.previous != null || result?.next != null) {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(gap),
                    verticalAlignment = Alignment.CenterVertically) {
                    if (shelf.browsable) {
                        ServerBrowseChip(stringResource(R.string.server_browse_refine), selected = filters != ServerBrowseFilter(),
                            enabled = result != null) { if (mounted() && result === page) editing = true }
                    }
                    if (cursor.returnTo != null) {
                        ServerBrowseChip(stringResource(R.string.server_browse_end_search)) { if (mounted()) view.endSearch() }
                    }
                    if (cursor.previous != null || result?.next != null) {
                        ServerBrowseChip(stringResource(R.string.server_browse_previous), enabled = cursor.previous != null) {
                            if (mounted()) cursor.previous?.let { view.cursor = it }
                        }
                        ServerBrowseChip(stringResource(R.string.server_browse_next), enabled = result?.next != null) {
                            if (mounted() && result != null && result === page) cursor.next(result)?.let { view.cursor = it }
                        }
                        val total = result?.total
                        Text(if (total != null && total > cursor.offset) stringResource(R.string.server_browse_start,
                            cursor.offset + 1, total) else stringResource(R.string.server_browse_page, cursor.pageNumber),
                            style = VortXTheme.type.label)
                    }
                    if (filters != ServerBrowseFilter()) {
                        ServerBrowseChip(stringResource(R.string.server_browse_clear)) {
                            if (mounted()) view.apply(ServerBrowseFilter(), null)
                        }
                    }
                }
            }
            if (shelf.browsable && (cursor.term != null || filters != ServerBrowseFilter())) {
                val summary = listOfNotNull(
                    cursor.term?.let { stringResource(R.string.server_browse_searching, it) },
                    result?.let { stringResource(R.string.server_browse_count, visibleRows.size, it.rows.size) },
                )
                Text(summary.joinToString(" · "), style = VortXTheme.type.label.copy(color = colors.textSecondary),
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            when {
                failure != null -> Text(failure.orEmpty(), style = VortXTheme.type.body)
                requested != null -> Text("Checking this recording… Press Back to cancel.", style = VortXTheme.type.body)
                result == null -> CircularProgressIndicator(color = colors.accent)
                visibleRows.isEmpty() -> Text(
                    if (shelf.browsable && (cursor.term != null || filters != ServerBrowseFilter()))
                        stringResource(R.string.server_browse_empty) else result.emptyMessage, style = VortXTheme.type.body)
                else -> key(here, cursor, refresh, filters) {
                    val state = remember { LazyListState(cursor.firstVisible.coerceAtMost(visibleRows.lastIndex), cursor.scrollOffset) }
                    val focus = remember { FocusRequester() }
                    var restore by remember { mutableStateOf(cursor.focused?.coerceAtMost(visibleRows.lastIndex)) }
                    val keyboard = LocalInputModeManager.current.inputMode == InputMode.Keyboard
                    DisposableEffect(state) {
                        onDispose {
                            if (cursor !== view.cursor || filters == view.filters) {
                                cursor.firstVisible = state.firstVisibleItemIndex
                                cursor.scrollOffset = state.firstVisibleItemScrollOffset
                            }
                        }
                    }
                    LazyColumn(state = state, verticalArrangement = Arrangement.spacedBy(gap)) {
                        itemsIndexed(visibleRows) { index, row ->
                            val target = keyboard && index == restore
                            if (target) LaunchedEffect(row) {
                                focus.requestFocus()
                                restore = null
                            }
                            LibraryCard(row, if (target) Modifier.focusRequester(focus) else Modifier,
                                onFocused = { cursor.focused = index }) {
                                if (requested == null && mounted() && result === page && filters == view.filters) {
                                    if (row.replay != null) {
                                        replayFailed = false
                                        requested = ReplayRequest(row)
                                    } else location = LibraryLocation(row.title, row.shelves, parent = here)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun LibraryCard(row: ServerRow, modifier: Modifier, onFocused: () -> Unit, open: () -> Unit) {
    var focused by remember(row) { mutableStateOf(false) }
    var expanded by remember(row) { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val folder = row.shelves.isNotEmpty()
    val interaction = when {
        row.replay != null -> Modifier.clickable(onClickLabel = "Replay recording", onClick = open)
        folder -> Modifier.clickable(onClickLabel = row.openLabel, onClick = open)
        row.summary != null -> Modifier.clickable(onClickLabel = if (expanded) "Show less" else "Show more") { expanded = !expanded }
        else -> Modifier.focusable()
    }
    SurfaceCard(modifier = modifier.fillMaxWidth().onFocusChanged {
        focused = it.isFocused
        if (focused) onFocused()
    }
        .then(if (focused) Modifier.border(2.dp, colors.accent, VortXShapes.card) else Modifier).then(interaction)) {
        Column(modifier = Modifier.padding(VortXTheme.spacing.md), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(row.title, style = VortXTheme.type.cardTitle)
            if (row.replay != null) Text("Replay recording", style = VortXTheme.type.label.copy(color = colors.accentBright))
            Text(if (folder) "${row.detail} · ${row.openLabel}" else row.detail,
                style = VortXTheme.type.label.copy(color = if (folder) colors.accentBright else colors.textSecondary))
            row.facts?.let { ServerBrowseMetadata(it) }
            row.summary?.let {
                Text(it, style = VortXTheme.type.body, maxLines = if (expanded) Int.MAX_VALUE else 2,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}
