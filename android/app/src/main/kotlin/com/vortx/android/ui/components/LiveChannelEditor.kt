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
import com.vortx.android.iptv.LiveStationBoard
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
    val saved = remember(board, source) { board.layouts[source] ?: LiveChannelLayout() }
    var draft by remember(saved, source) { mutableStateOf(saved) }
    var group by remember(board, source) { mutableStateOf<LiveStationBoard.Rail?>(null) }
    var saving by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(source, group?.id) { if (tv) focus.requestFocus() }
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
                                live.saveChannelLayout(expected, publisher, source, changes) { isActive && current() }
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
                EditAction(tv, stringResource(R.string.live_layout_reset), enabled = !saving) {
                    draft = LiveChannelLayout()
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
                    val title = board.playlists.getValue(id).first().title
                    EditAction(tv, stringResource(R.string.live_layout_source, index + 1, title)) {
                        if (current()) choice = id
                    }
                }
            }
        } else key(source, group?.id) {
            val groups = board.playlists.getValue(source)
            val title = if (playlists.size == 1) stringResource(R.string.live_manage_channels)
                else stringResource(R.string.live_layout_source, playlists.indexOf(source) + 1, groups.first().title)
            EditListing(tv, title, groups, group, draft, { group = it }) {
                if (!saving && current()) draft = it
            }
        }
    }
}

private class EditEntry(val id: String, val title: String, val rail: LiveStationBoard.Rail? = null)

@Composable
private fun EditListing(
    tv: Boolean, title: String, groups: List<LiveStationBoard.Rail>, group: LiveStationBoard.Rail?,
    draft: LiveChannelLayout, select: (LiveStationBoard.Rail) -> Unit, update: (LiveChannelLayout) -> Unit,
) {
    val focus = LocalFocusManager.current
    var search by remember { mutableStateOf("") }
    // A visibility tap only updates the visible rows. Do not rebuild the playlist or its index on every tap.
    val order = if (group == null) draft.groupOrder else draft.channelOrder[group.id]
    val entries = remember(order) {
        if (group == null) draft.groups(groups).map { EditEntry(it.id, it.title, it) }
        else draft.channels(group).map { EditEntry(it.channel.stationKey, it.item.name) }
    }
    val shown = remember(search, entries) {
        val query = search.trim()
        if (query.isEmpty()) entries else entries.filter { it.title.contains(query, ignoreCase = true) }
    }
    LazyColumn(contentPadding = PaddingValues(6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item(key = "title") {
            Text(group?.title ?: title, style = VortXTheme.type.sectionTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(stringResource(if (group == null) R.string.live_layout_description else R.string.live_layout_every_group),
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        }
        if (group == null) item(key = "hide-new") {
            val enabled = draft.knownGroups != null
            EditAction(tv, stringResource(if (enabled) R.string.live_layout_new_on else R.string.live_layout_new_off),
                selected = enabled) { update(draft.hideNew(!enabled, groups)) }
        }
        item(key = "filter") {
            OutlinedTextField(value = search, onValueChange = { search = it }, singleLine = true,
                label = { Text(stringResource(if (group == null) R.string.live_layout_find_group else R.string.live_layout_find_channel)) },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { focus.clearFocus() }), modifier = Modifier.fillMaxWidth())
        }
        if (shown.isEmpty()) item(key = "empty") {
            Text(stringResource(R.string.live_layout_empty), style = VortXTheme.type.body)
        }
        itemsIndexed(shown, key = { _, entry -> entry.id }) { index, entry ->
            val rail = entry.rail
            val hidden = if (rail != null) draft.groupHidden(entry.id) else entry.id in draft.hiddenChannels
            val status = when {
                hidden -> R.string.live_layout_hidden
                group != null && draft.groupHidden(group.id) -> R.string.live_layout_group_hidden
                else -> R.string.live_layout_visible
            }
            Column(Modifier.fillMaxWidth().background(VortXTheme.colors.control, VortXShapes.card).padding(10.dp)) {
                Text(entry.title, style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(stringResource(status), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
                Row(Modifier.horizontalScroll(rememberScrollState()).padding(5.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    val action = stringResource(if (hidden) R.string.live_layout_show else R.string.live_layout_hide)
                    EditAction(tv, action, description = stringResource(R.string.live_layout_toggle, action, entry.title),
                        status = stringResource(status)) {
                        update(if (rail == null) draft.toggleChannel(entry.id) else draft.toggleGroup(entry.id))
                    }
                    if (rail != null) {
                        EditAction(tv, stringResource(R.string.live_layout_channels, rail.items.size),
                            description = stringResource(R.string.live_layout_in_group, entry.title)) { select(rail) }
                    }
                    if (search.isBlank() && entries.size > 1) {
                        for (step in listOf(-1, 1)) {
                            val description = stringResource(if (step < 0) R.string.live_layout_up else R.string.live_layout_down, entry.title)
                            EditAction(tv, if (step < 0) "↑" else "↓", enabled = index + step in entries.indices,
                                description = description) {
                                update(draft.move(group?.id, entries.map { it.id }, index, step))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun EditAction(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false, enabled: Boolean = true,
    description: String? = null, status: String? = null, click: () -> Unit,
) {
    val control = modifier.heightIn(min = 48.dp).semantics { if (description != null) contentDescription = description }
    if (tv) TvFilterChip(label, selected, click, control, enabled = enabled, stateDescription = status, dialog = true)
    else Chip(label, selected, click, control, enabled = enabled, stateDescription = status, dialog = true)
}
