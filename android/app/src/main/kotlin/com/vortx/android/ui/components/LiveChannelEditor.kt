package com.vortx.android.ui.components

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveChannelLayout
import com.vortx.android.iptv.LiveHomeGroup
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveStationDraft
import com.vortx.android.iptv.LiveStationHistory
import com.vortx.android.iptv.MAX_STATION_GROUPS
import com.vortx.android.iptv.MAX_STATION_MEMBERS
import com.vortx.android.iptv.displayName
import com.vortx.android.iptv.editorGroups
import com.vortx.android.iptv.isStation
import com.vortx.android.iptv.key
import com.vortx.android.iptv.visibility
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The editor always uses the unfiltered membership of the same, already admitted board. */
@Composable
internal fun LiveChannelEditor(
    board: LiveStationBoard, live: LiveTVPreferences, expected: LiveTVPreferences.State,
    publisher: ContinueWatchingOwner, tv: Boolean, modifier: Modifier = Modifier, close: () -> Unit,
) {
    val current = LocalLiveBoardCurrent.current
    val scope = rememberCoroutineScope()
    val playlists = remember(board) { board.playlists.keys.toList() }
    var choice by remember(board) { mutableStateOf(playlists.singleOrNull()) }
    val source = choice
    val saved = remember(board, source) { LiveStationDraft(board.layouts[source] ?: LiveChannelLayout(), board.choices) }
    var history by remember(board, source) { mutableStateOf(LiveStationHistory(saved)) }
    val draft = history.now
    var group by remember(board, source) { mutableStateOf<String?>(null) }
    val numbers = rememberLiveNumbers(board.channels, live, expected, current)
    var saving by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(source, group) { if (tv) focus.requestFocus() }
    BackHandler {
        if (!saving) when {
            group != null -> group = null
            source != null && playlists.size > 1 && draft == saved -> choice = null
            else -> close()
        }
    }

    Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).imePadding()
        .padding(horizontal = VortXTheme.spacing.edge, vertical = 8.dp)) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (group != null) {
                EditAction(tv, stringResource(R.string.live_layout_groups), Modifier.focusRequester(focus)) { group = null }
            }
            EditAction(tv, stringResource(R.string.live_layout_cancel),
                if (group == null) Modifier.focusRequester(focus) else Modifier, enabled = !saving, click = close)
            if (source != null) {
                EditAction(tv, stringResource(R.string.live_layout_save), selected = draft != saved, enabled = !saving) {
                    if (draft == saved) return@EditAction close()
                    if (saving || !current()) return@EditAction
                    val changes = draft
                    saving = true
                    failed = false
                    scope.launch {
                        val success = try {
                            withContext(Dispatchers.Default) {
                                live.saveStationEdits(expected, publisher, source, changes) { isActive && current() }
                            }
                        } catch (cancel: CancellationException) {
                            throw cancel
                        } catch (_: Exception) {
                            false
                        }
                        saving = false
                        if (success) close() else failed = true
                    }
                }
                if (history.last != null) EditAction(tv, stringResource(R.string.live_station_undo), enabled = !saving) {
                    if (current()) history = history.undo()
                }
                EditAction(tv, stringResource(R.string.live_layout_reset), enabled = !saving) {
                    if (current()) history = history.change(draft.reset(source))
                    group = null
                }
            }
        }
        if (failed) {
            Text(stringResource(R.string.live_layout_error), style = VortXTheme.type.body,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive })
        }
        if (source == null) {
            LazyColumn(contentPadding = PaddingValues(8.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                item { Text(stringResource(R.string.live_layout_choose), style = VortXTheme.type.sectionTitle) }
                itemsIndexed(playlists, key = { _, id -> id }) { index, id ->
                    val first = board.playlists.getValue(id).first()
                    val title = guideListingText(board.layouts[id]?.groupNames?.get(first.id) ?: first.title)
                    EditAction(tv, stringResource(R.string.live_layout_source, index + 1, title)) {
                        if (current()) choice = id
                    }
                }
            }
        } else key(source, group) {
            val groups = board.playlists.getValue(source)
            val title = if (playlists.size == 1) stringResource(R.string.live_manage_channels)
                else stringResource(R.string.live_layout_source, playlists.indexOf(source) + 1,
                    guideListingText(draft.layout.groupNames[groups.first().id] ?: groups.first().title))
            EditListing(tv, title, board, source, groups, group, draft, numbers.byKey, expected.favourites, { group = it }) {
                if (!saving && current()) {
                    failed = false
                    history = history.change(it)
                }
            }
        }
    }
}

private class EditEntry(
    val id: String, val title: String, val original: String, val rail: LiveStationBoard.Rail? = null,
    val listing: LiveStationBoard.Listing? = null,
)

@Composable
private fun EditListing(
    tv: Boolean, title: String, board: LiveStationBoard, source: String, groups: List<LiveStationBoard.Rail>,
    groupId: String?, draft: LiveStationDraft, numbers: Map<String, Int>, favourites: List<String>,
    select: (String) -> Unit, update: (LiveStationDraft) -> Unit,
) {
    val layout = draft.layout
    val focus = LocalFocusManager.current
    val homeAllowed = LocalFixtureViewer.current?.active?.invoke() == true
    var search by remember { mutableStateOf("") }
    var selected by remember { mutableStateOf(emptySet<String>()) }
    var tool by remember { mutableStateOf<StationTool?>(null) }
    val group = remember(groupId) { groups.firstOrNull { it.id == groupId } }
    val custom = remember(layout.customGroups) { layout.customGroups.associateBy { it.id } }
    val entries = remember(layout.channelOrder, layout.groupOrder, custom, layout.channelNames, layout.groupNames,
        layout.prefix, if (group == null && custom.isNotEmpty()) layout else null) {
        if (group == null) layout.editorGroups(groups).map { EditEntry(it.id, layout.groupNames[it.id] ?: it.title, it.title, it) }
        else layout.channels(group).map { EditEntry(it.channel.stationKey, layout.displayName(it), it.item.name, listing = it) }
    }
    fun change(next: LiveChannelLayout) = update(draft.copy(layout = next))
    val shown = remember(search, entries, layout.stationNumbers, numbers) {
        val query = search.trim()
        if (query.isEmpty()) entries else entries.filter {
            it.title.contains(query, ignoreCase = true) || it.original.contains(query, ignoreCase = true) ||
                it.listing?.let { row -> (layout.stationNumbers[it.id] ?: numbers[row.channel.key])?.toString() == query } == true
        }
    }
    tool?.let { open ->
        StationEditorTool(tv, board, source, groups, draft, favourites, numbers, open, { tool = null }) {
            update(it)
            selected = emptySet()
            tool = null
        }
    }
    if (selected.isNotEmpty()) {
        Text(stringResource(R.string.live_station_count, selected.size),
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label)
        StationControls {
            for (hide in listOf(true, false)) {
                EditAction(tv, stringResource(if (hide) R.string.live_station_hide else R.string.live_station_show)) {
                    change(layout.visibility(selected, groups = group == null, hide = hide))
                    selected = emptySet()
                }
            }
            EditAction(tv, stringResource(R.string.live_station_all), enabled = shown.size in 1..MAX_STATION_MEMBERS) {
                selected = shown.mapTo(mutableSetOf()) { it.id }
            }
            EditAction(tv, stringResource(R.string.live_station_clear)) { selected = emptySet() }
        }
    }
    LazyColumn(contentPadding = PaddingValues(6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item(key = "title") {
            Text(group?.let { guideListingText(layout.groupNames[it.id] ?: it.title) } ?: title,
                style = VortXTheme.type.sectionTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(stringResource(if (group == null) R.string.live_layout_description else R.string.live_layout_every_group),
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        }
        if (group == null) item(key = "tools") {
            StationControls {
                EditAction(tv, stringResource(R.string.live_station_create), enabled = custom.size < MAX_STATION_GROUPS) {
                    tool = StationTool.Custom(null)
                }
                EditAction(tv, stringResource(R.string.live_station_prefix), selected = layout.prefix != null) {
                    tool = StationTool.Prefix
                }
                EditAction(tv, stringResource(R.string.live_station_favourites),
                    enabled = favourites.isNotEmpty() || draft.choices.favouriteOrder.isNotEmpty()) { tool = StationTool.Favourites }
                val enabled = layout.knownGroups != null
                EditAction(tv, stringResource(if (enabled) R.string.live_layout_new_on else R.string.live_layout_new_off),
                    selected = enabled) { change(layout.hideNew(!enabled, groups)) }
            }
        }
        item(key = "filter") {
            OutlinedTextField(value = search, onValueChange = { search = it.take(128) }, singleLine = true,
                label = { Text(stringResource(if (group == null) R.string.live_layout_find_group else R.string.live_layout_find_channel)) },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { focus.clearFocus() }), modifier = Modifier.fillMaxWidth())
        }
        if (shown.isEmpty()) item(key = "empty") {
            Text(stringResource(R.string.live_layout_empty), style = VortXTheme.type.body)
        }
        itemsIndexed(shown, key = { _, entry -> entry.id }) { index, entry ->
            val rail = entry.rail
            val local = custom[entry.id]
            val hidden = if (rail != null) layout.groupHidden(entry.id) else entry.id in layout.hiddenChannels
            val status = when {
                hidden -> R.string.live_layout_hidden
                group != null && layout.groupHidden(group.id) -> R.string.live_layout_group_hidden
                else -> R.string.live_layout_visible
            }
            val label = guideListingText(entry.title)
            val number = entry.listing?.let { layout.stationNumbers[entry.id] ?: numbers[it.channel.key] }
            val home = LiveHomeGroup(source, entry.id)
            val chosen = draft.choices.home == home
            Column(Modifier.fillMaxWidth().background(VortXTheme.colors.control, VortXShapes.card).padding(10.dp)) {
                Text(if (number != null) "$number · $label" else label, style = VortXTheme.type.cardTitle,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
                val kind = when {
                    local?.follow != null -> R.string.live_station_follow
                    local != null -> R.string.live_station_manual
                    else -> null
                }
                Text(listOfNotNull(stringResource(status), kind?.let { stringResource(it) },
                    if (chosen) stringResource(R.string.live_station_on_home) else null,
                    if (entry.title != entry.original) guideListingText(entry.original) else null).joinToString(" · "),
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
                StationControls {
                    val action = stringResource(if (hidden) R.string.live_layout_show else R.string.live_layout_hide)
                    EditAction(tv, action, description = stringResource(R.string.live_layout_toggle, action, label),
                        status = stringResource(status)) {
                        change(if (rail == null) layout.toggleChannel(entry.id) else layout.toggleGroup(entry.id))
                    }
                    if (rail != null && local == null) {
                        EditAction(tv, stringResource(R.string.live_layout_channels, rail.items.size),
                            description = stringResource(R.string.live_layout_in_group, label)) { select(rail.id) }
                    }
                    EditAction(tv, stringResource(R.string.live_station_edit),
                        description = stringResource(R.string.live_station_edit_entry, label)) {
                        tool = if (local != null) StationTool.Custom(local)
                        else StationTool.Label(entry.id, entry.original, entry.listing)
                    }
                    val picked = entry.id in selected
                    val pick = stringResource(if (picked) R.string.live_station_unselect else R.string.live_station_select)
                    EditAction(tv, pick, selected = picked, enabled = picked || selected.size < MAX_STATION_MEMBERS,
                        description = stringResource(R.string.live_layout_toggle, pick, label)) {
                        selected = if (picked) selected - entry.id else selected + entry.id
                    }
                    if (homeAllowed && rail != null && (chosen || !hidden && rail.items.any {
                            it.item.isStation() && it.channel.stationKey !in layout.hiddenChannels
                        })) {
                        val homeAction = stringResource(if (chosen) R.string.live_station_remove_home else R.string.live_station_home)
                        EditAction(tv, homeAction, selected = chosen,
                            description = stringResource(R.string.live_layout_toggle, homeAction, label)) {
                            update(draft.copy(choices = draft.choices.copy(home = if (chosen) null else home)))
                        }
                    }
                    if (search.isBlank() && entries.size > 1) StationMove(tv, label, index, entries.size) { step ->
                        change(layout.move(group?.id, entries.map { it.id }, index, step))
                    }
                }
            }
        }
    }
}

@Composable
internal fun StationMove(tv: Boolean, label: String, index: Int, size: Int, move: (Int) -> Unit) {
    for (step in listOf(-1, 1)) {
        val description = stringResource(if (step < 0) R.string.live_layout_up else R.string.live_layout_down, label)
        EditAction(tv, if (step < 0) "↑" else "↓", enabled = index + step in 0 until size,
            description = description) { move(step) }
    }
}

@Composable
internal fun EditAction(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false, enabled: Boolean = true,
    description: String? = null, status: String? = null, click: () -> Unit,
) {
    val control = modifier.heightIn(min = 48.dp).semantics { if (description != null) contentDescription = description }
    if (tv) TvFilterChip(label, selected, click, control, enabled = enabled, stateDescription = status, dialog = true)
    else Chip(label, selected, click, control, enabled = enabled, stateDescription = status, dialog = true)
}
