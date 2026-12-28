package com.vortx.android.ui.screens

import androidx.compose.foundation.border
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.mediaserver.ServerBrowseCursor
import com.vortx.android.mediaserver.ServerBrowseFacts
import com.vortx.android.mediaserver.ServerBrowseFilter
import com.vortx.android.mediaserver.ServerDateFilter
import com.vortx.android.mediaserver.ServerPage
import com.vortx.android.mediaserver.ServerPlayedFilter
import com.vortx.android.mediaserver.serverGenreChoices
import com.vortx.android.mediaserver.serverInitials
import com.vortx.android.mediaserver.validServerSearch
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.time.LocalDate
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

@Composable
internal fun ServerBrowseChip(
    label: String,
    selected: Boolean = false,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val edge = if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.chip) else Modifier
    Chip(label, selected, onClick, modifier.heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }.then(edge),
        enabled = enabled, dialog = true)
}

@Composable
private fun BrowseHeading(text: String) {
    Text(text, style = VortXTheme.type.cardTitle, modifier = Modifier.semantics { heading() })
}

@Composable
private fun <T> BrowseChoices(
    label: String, choices: List<T>, selected: T, name: @Composable (T) -> String, choose: (T) -> Unit,
) {
    BrowseHeading(label)
    LazyRow(Modifier.fillMaxWidth().focusGroup(), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        items(choices) { value ->
            val title = name(value)
            val spoken = if (title == "#") stringResource(R.string.server_browse_symbol) else title
            ServerBrowseChip(title, value == selected, Modifier.semantics { contentDescription = "$label · $spoken" }) {
                choose(value)
            }
        }
    }
}

/** The draft never goes to a service or saved state. Server search and paging are explicit actions. */
@Composable
internal fun ServerBrowseDialog(
    page: ServerPage,
    cursor: ServerBrowseCursor,
    applied: ServerBrowseFilter,
    canSearch: Boolean,
    onDismiss: () -> Unit,
    onApply: (ServerBrowseFilter, ServerBrowseCursor?) -> Unit,
) {
    var draft by remember(page, applied) { mutableStateOf(applied) }
    var position by remember(page) { mutableStateOf("") }
    val known = remember(page, cursor) { (cursor.initials + serverInitials(page.rows)).distinct().sorted() }
    val initials = remember(known, applied.initial, canSearch) {
        val letters = if (canSearch) ('A'..'Z').map(Char::toString) else emptyList()
        (known + listOfNotNull(applied.initial) + letters).distinct()
    }
    val letter = draft.initial
    val indexed = remember(page, cursor, letter) { letter?.let { cursor.jumpToInitial(it, page) } }
    val findLetter = canSearch && letter != null && letter != "#" && letter !in known && draft.query.isBlank()
    val genres = remember(page, applied.genre) {
        (serverGenreChoices(page.rows) + listOfNotNull(applied.genre?.takeIf { it.isNotBlank() })).distinct()
    }
    val today = LocalDate.now(ZoneOffset.UTC)
    val count = remember(draft, today, page) { draft.applyTo(page.rows, today).size }
    val colors = VortXTheme.colors
    val gap = VortXTheme.spacing.sm
    val hint = VortXTheme.type.label.copy(color = colors.textSecondary)
    val all = stringResource(R.string.server_browse_all)
    val unknown = stringResource(R.string.server_browse_unknown)
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(
            modifier = Modifier.imePadding().widthIn(max = 680.dp).fillMaxWidth().padding(gap),
            shape = VortXShapes.card, color = colors.surface1,
        ) {
            Column(Modifier.padding(VortXTheme.spacing.md), verticalArrangement = Arrangement.spacedBy(gap)) {
                BrowseHeading(stringResource(R.string.server_browse_refine))
                Column(
                    Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(gap),
                ) {
                    Text(stringResource(R.string.server_browse_local), style = hint)
                    OutlinedTextField(
                        value = draft.query,
                        onValueChange = { if (it.length <= 120) draft = draft.copy(query = it) },
                        singleLine = true, label = { Text(stringResource(R.string.server_browse_query)) },
                        modifier = Modifier.fillMaxWidth().testTag("server-browse-query"),
                    )
                    if (canSearch) {
                        val term = draft.query.trim()
                        ServerBrowseChip(stringResource(R.string.server_browse_server),
                            modifier = Modifier.testTag("server-browse-search"), enabled = validServerSearch(term)) {
                            onApply(draft.copy(query = term), cursor.search(term))
                        }
                        Text(stringResource(R.string.server_browse_server_note), style = hint)
                    }
                    BrowseChoices(stringResource(R.string.server_browse_initial), listOf(null) + initials,
                        draft.initial, { it ?: all }) { draft = draft.copy(initial = it) }
                    Text(stringResource(R.string.server_browse_index_hint), style = hint)
                    BrowseChoices(stringResource(R.string.server_browse_genre), listOf(null, "") + genres,
                        draft.genre, { when (it) { null -> all; "" -> unknown; else -> it } }) { draft = draft.copy(genre = it) }
                    BrowseChoices(stringResource(R.string.server_browse_date), ServerDateFilter.entries, draft.date, {
                        when (it) {
                            ServerDateFilter.ALL -> all
                            ServerDateFilter.ADDED -> stringResource(R.string.server_browse_added)
                            ServerDateFilter.RELEASED -> stringResource(R.string.server_browse_released)
                            ServerDateFilter.ADDED_UNKNOWN -> stringResource(R.string.server_browse_added_unknown)
                            ServerDateFilter.RELEASED_UNKNOWN -> stringResource(R.string.server_browse_released_unknown)
                        }
                    }) { draft = draft.copy(date = it) }
                    if (page.rows.any { it.facts?.watchAllowed == true }) {
                        Column(Modifier.testTag("server-browse-history"), verticalArrangement = Arrangement.spacedBy(gap)) {
                            BrowseChoices(stringResource(R.string.server_browse_status), ServerPlayedFilter.entries, draft.status, {
                                when (it) {
                                    ServerPlayedFilter.ALL -> all
                                    ServerPlayedFilter.PLAYED -> stringResource(R.string.server_browse_played)
                                    ServerPlayedFilter.UNWATCHED -> stringResource(R.string.server_browse_unwatched)
                                    ServerPlayedFilter.UNKNOWN -> unknown
                                }
                            }) { draft = draft.copy(status = it) }
                        }
                    }
                    Text(stringResource(R.string.server_browse_history), style = hint)
                    page.total?.takeIf { it > page.rows.size }?.let { total ->
                        val jump = cursor.jump(position, page)
                        Row(horizontalArrangement = Arrangement.spacedBy(gap), verticalAlignment = Alignment.CenterVertically) {
                            OutlinedTextField(value = position,
                                onValueChange = { if (it.length <= 10 && it.all { c -> c in '0'..'9' }) position = it },
                                label = { Text(stringResource(R.string.server_browse_position, total)) },
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                                singleLine = true, modifier = Modifier.weight(1f))
                            ServerBrowseChip(stringResource(R.string.server_browse_go), enabled = jump != null) {
                                if (jump != null) onApply(draft, jump)
                            }
                        }
                    }
                }
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(gap)) {
                    val action = when {
                        indexed != null -> stringResource(R.string.server_browse_jump_letter, letter.orEmpty())
                        findLetter -> stringResource(R.string.server_browse_search_letter, letter.orEmpty())
                        else -> stringResource(R.string.server_browse_apply, count)
                    }
                    ServerBrowseChip(action, selected = true,
                        modifier = Modifier.testTag("server-browse-apply").semantics { liveRegion = LiveRegionMode.Polite }) {
                        onApply(draft, if (findLetter) cursor.search(checkNotNull(letter)) else indexed)
                    }
                    ServerBrowseChip(stringResource(R.string.server_browse_cancel), modifier = Modifier.testTag("server-browse-cancel"),
                        onClick = onDismiss)
                    ServerBrowseChip(stringResource(R.string.server_browse_clear)) { draft = ServerBrowseFilter() }
                }
            }
        }
    }
}

@Composable
internal fun ServerBrowseMetadata(facts: ServerBrowseFacts) {
    val format = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM)
    val status = if (!facts.watchAllowed) null else stringResource(when (facts.played) {
        true -> R.string.server_browse_played
        false -> R.string.server_browse_unwatched
        null -> R.string.server_browse_unknown_played
    })
    val labels = listOfNotNull(
        facts.genres.takeIf { it.isNotEmpty() }?.take(3)?.joinToString(", "),
        facts.added?.let { stringResource(R.string.server_browse_row_added, format.format(it)) },
        facts.released?.let { stringResource(R.string.server_browse_row_released, format.format(it)) },
        status,
    )
    if (labels.isNotEmpty()) Text(labels.joinToString(" · "), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
}
