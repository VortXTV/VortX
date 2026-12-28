package com.vortx.android.ui.components

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.iptv.LiveCustomGroup
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveStationBoard.Listing
import com.vortx.android.iptv.LiveStationBoard.Rail
import com.vortx.android.iptv.LiveStationDraft
import com.vortx.android.iptv.LiveTVLibraryPolicy
import com.vortx.android.iptv.MAX_STATION_LABEL
import com.vortx.android.iptv.MAX_STATION_MEMBERS
import com.vortx.android.iptv.displayName
import com.vortx.android.iptv.guideDigest
import com.vortx.android.iptv.key
import com.vortx.android.iptv.labelAvailable
import com.vortx.android.iptv.mergeStationOrder
import com.vortx.android.iptv.stripPrefix
import com.vortx.android.iptv.validStationLabel
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal sealed interface StationTool {
    class Label(val id: String, val original: String, val listing: Listing?) : StationTool
    class Custom(val group: LiveCustomGroup?) : StationTool
    data object Prefix : StationTool
    data object Favourites : StationTool
}

@Composable
internal fun StationControls(content: @Composable () -> Unit) {
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(5.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp)) { content() }
}

@Composable
private fun StationForm(
    tv: Boolean, title: String, error: Int?, close: () -> Unit, apply: () -> Unit,
    actions: @Composable () -> Unit = {}, fields: LazyListScope.() -> Unit,
) {
    val focus = remember { FocusRequester() }
    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(title, style = VortXTheme.type.sectionTitle, maxLines = 2)
        StationControls {
            EditAction(tv, stringResource(R.string.live_layout_cancel), Modifier.focusRequester(focus), click = close)
            EditAction(tv, stringResource(R.string.live_station_apply), selected = true, click = apply)
            actions()
        }
        if (error != null) Text(stringResource(error), style = VortXTheme.type.body,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive })
        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp), content = fields)
    }
    LaunchedEffect(Unit) { if (tv) focus.requestFocus() }
}

@Composable
private fun StationField(value: String, label: Int, number: Boolean = false, update: (String) -> Unit) {
    OutlinedTextField(value, { update(it.take(if (number) 5 else MAX_STATION_LABEL + 1)) },
        modifier = Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(label)) },
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false,
            keyboardType = if (number) KeyboardType.Number else KeyboardType.Text))
}

@Composable
internal fun StationEditorTool(
    tv: Boolean, board: LiveStationBoard, source: String, groups: List<Rail>, draft: LiveStationDraft,
    favourites: List<String>, numbers: Map<String, Int>, tool: StationTool, close: () -> Unit,
    done: (LiveStationDraft) -> Unit,
) {
    GuideDialog(close) {
        key(tool) {
            when (tool) {
                is StationTool.Label -> StationDetails(tv, board, source, groups, draft, tool, close, done)
                is StationTool.Custom -> CustomGroupForm(tv, source, groups, draft, tool.group, numbers, close, done)
                StationTool.Prefix -> PrefixForm(tv, groups, draft, close, done)
                StationTool.Favourites -> FavouriteOrder(tv, board, favourites, draft, close, done)
            }
        }
    }
}

@Composable
private fun StationDetails(
    tv: Boolean, board: LiveStationBoard, source: String, groups: List<Rail>, draft: LiveStationDraft,
    tool: StationTool.Label, close: () -> Unit, done: (LiveStationDraft) -> Unit,
) {
    val layout = draft.layout
    val station = tool.listing != null
    val names = if (station) layout.channelNames else layout.groupNames
    var label by remember { mutableStateOf(names[tool.id].orEmpty()) }
    var digits by remember { mutableStateOf(layout.stationNumbers[tool.id]?.toString().orEmpty()) }
    var error by remember { mutableStateOf<Int?>(null) }
    fun apply() {
        val name = label.trim()
        if (name.isNotEmpty() && name != names[tool.id] && !layout.labelAvailable(groups, name,
                station = tool.id.takeIf { station }, group = tool.id.takeUnless { station })) {
            error = R.string.live_station_bad_name
            return
        }
        val renamed = if (name.isEmpty()) names - tool.id else names + (tool.id to name)
        if (!station) return done(draft.copy(layout = layout.copy(groupNames = renamed)))
        val number = digits.toIntOrNull()
        if (digits.isNotEmpty() && (number == null || digits.length > 4 || digits.any { it !in '0'..'9' } ||
                number != layout.stationNumbers[tool.id] && !board.canNumber(source, layout, tool.id, number))) {
            error = R.string.live_station_bad_number
            return
        }
        val changed = if (number == null) layout.stationNumbers - tool.id else layout.stationNumbers + (tool.id to number)
        done(draft.copy(layout = layout.copy(channelNames = renamed, stationNumbers = changed)))
    }
    StationForm(tv, guideListingText(tool.original), error, close, ::apply, actions = {
        EditAction(tv, stringResource(R.string.live_station_defaults)) {
            label = ""
            digits = ""
            error = null
        }
    }) {
        item { Text(stringResource(R.string.live_station_blank), style = VortXTheme.type.label) }
        item { StationField(label, R.string.live_station_label) { label = it; error = null } }
        if (station) item { StationField(digits, R.string.live_station_number, number = true) { digits = it; error = null } }
    }
}

@Composable
private fun PrefixForm(
    tv: Boolean, groups: List<Rail>, draft: LiveStationDraft, close: () -> Unit, done: (LiveStationDraft) -> Unit,
) {
    var value by remember { mutableStateOf(draft.layout.prefix.orEmpty()) }
    val text = value.trim().ifEmpty { null }
    val error = if (text != null && !validStationLabel(text)) R.string.live_station_bad_name else null
    val layout = draft.layout.copy(prefix = text)
    val preview = key(text) {
        produceState<List<Pair<String, String>>?>(null) {
            this.value = withContext(Dispatchers.Default) {
                if (text == null || error != null) return@withContext emptyList()
                groups.asSequence().filterNot { layout.groupHidden(it.id) }.flatMap { it.items.asSequence() }.mapNotNull { listing ->
                    ensureActive()
                    if (listing.channel.stationKey in layout.hiddenChannels || listing.channel.stationKey in layout.channelNames) return@mapNotNull null
                    val original = listing.item.name
                    val renamed = layout.stripPrefix(original)
                    if (original == renamed) null else original to renamed
                }.distinct().take(6).toList()
            }
        }.value
    }
    StationForm(tv, stringResource(R.string.live_station_prefix), error, close,
        { if (error == null) done(draft.copy(layout = layout)) }, actions = {
            EditAction(tv, stringResource(R.string.live_station_defaults)) { value = "" }
        }) {
        item { Text(stringResource(R.string.live_station_prefix_hint), style = VortXTheme.type.label) }
        item { StationField(value, R.string.live_station_leading) { value = it } }
        if (text != null && preview?.isEmpty() == true) item {
            Text(stringResource(R.string.live_station_no_prefix), style = VortXTheme.type.label)
        }
        preview?.forEach { (before, after) ->
            item { Text(guideListingText(before) + "  →  " + guideListingText(after), style = VortXTheme.type.body) }
        }
    }
}

private fun List<String>.moved(index: Int, step: Int): List<String> {
    if (index !in indices || index + step !in indices) return this
    return toMutableList().apply { add(index + step, removeAt(index)) }
}

@Composable
private fun FavouriteOrder(
    tv: Boolean, board: LiveStationBoard, keys: List<String>, draft: LiveStationDraft, close: () -> Unit,
    done: (LiveStationDraft) -> Unit,
) {
    val choices = draft.choices
    val visible = remember(keys) { board.saved(keys).associateBy { it.channel.stationKey } }
    var order by remember { mutableStateOf(choices.favouriteOrder) }
    val shown = remember(order, visible) {
        order.filter { it in visible } + (visible.keys - order.toSet())
    }
    StationForm(tv, stringResource(R.string.live_station_favourites), null, close,
        { done(draft.copy(choices = choices.copy(favouriteOrder = order))) }, actions = {
            EditAction(tv, stringResource(R.string.live_station_defaults)) { order = emptyList() }
        }) {
        if (shown.isEmpty()) item { Text(stringResource(R.string.live_no_favourites), style = VortXTheme.type.body) }
        itemsIndexed(shown, key = { _, id -> id }) { index, id ->
            val label = guideStationText(visible.getValue(id).channel)
            Text(label, style = VortXTheme.type.cardTitle)
            StationControls {
                StationMove(tv, label, index, shown.size) { step ->
                    val moved = shown.moved(index, step)
                    // Retain unavailable favourite slots but discard stations that left Favourites.
                    val retained = order.filter { it in visible || "station.$it" in keys }
                    order = mergeStationOrder(retained, visible.keys, moved).take(LiveTVLibraryPolicy.FAVOURITE_LIMIT)
                }
            }
        }
    }
}

@Composable
private fun CustomGroupForm(
    tv: Boolean, source: String, groups: List<Rail>, draft: LiveStationDraft, existing: LiveCustomGroup?,
    numbers: Map<String, Int>, close: () -> Unit, done: (LiveStationDraft) -> Unit,
) {
    val layout = draft.layout
    val eligible = remember(layout, groups) {
        groups.filter { !layout.groupHidden(it.id) && it.items.any { row -> row.channel.stationKey !in layout.hiddenChannels } }
    }
    val visible = remember(eligible) {
        val result = linkedMapOf<String, Listing>()
        for (group in eligible) for (item in group.items) {
            val id = item.channel.stationKey
            if (id !in layout.hiddenChannels) result.putIfAbsent(id, item)
        }
        result
    }
    var title by remember { mutableStateOf(existing?.title.orEmpty()) }
    var follows by remember { mutableStateOf(existing?.follow != null) }
    var target by remember { mutableStateOf(existing?.follow) }
    var order by remember { mutableStateOf(existing?.members.orEmpty().filter { it in visible }) }
    var query by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<Int?>(null) }
    val selected = remember(order) { order.toSet() }
    val available = remember(query, visible, selected) {
        val text = query.trim()
        visible.keys.filter { id ->
            id !in selected && (text.isEmpty() || layout.displayName(visible.getValue(id)).contains(text, ignoreCase = true) ||
                visible.getValue(id).item.name.contains(text, ignoreCase = true))
        }
    }
    fun apply() {
        val label = title.trim()
        if (label != existing?.title && !layout.labelAvailable(groups, label, group = existing?.id)) {
            error = R.string.live_station_bad_name
            return
        }
        val id = existing?.id ?: guideDigest(UUID.randomUUID().toString())
        val base = LiveCustomGroup(id, label, members = existing?.members.orEmpty())
        val edited = if (follows) {
            if (eligible.none { it.id == target } && (target == null || target != existing?.follow)) {
                error = R.string.live_station_choose_group
                return
            }
            LiveCustomGroup(id, label, follow = target)
        } else {
            base.withVisibleMembers(visible.keys, order).also {
                if (it.members.isEmpty()) {
                    error = R.string.live_station_choose_members
                    return
                }
            }
        }
        val updated = if (existing == null) layout.customGroups + edited
            else layout.customGroups.map { if (it.id == id) edited else it }
        if (updated.sumOf { it.members.size } > MAX_STATION_MEMBERS) {
            error = R.string.live_station_limit
            return
        }
        done(draft.copy(layout = layout.copy(customGroups = updated)))
    }
    StationForm(tv, stringResource(if (existing == null) R.string.live_station_create else R.string.live_station_group),
        error, close, ::apply, actions = {
            if (existing != null) EditAction(tv, stringResource(R.string.live_station_delete)) {
                done(draft.deleteGroup(source, existing.id))
            }
        }) {
        item { StationField(title, R.string.live_station_group_name) { title = it; error = null } }
        item {
            StationControls {
                EditAction(tv, stringResource(R.string.live_station_manual), selected = !follows) { follows = false; error = null }
                EditAction(tv, stringResource(R.string.live_station_follow), selected = follows) { follows = true; error = null }
            }
            Text(stringResource(if (follows) R.string.live_station_follow_hint else R.string.live_station_manual_hint),
                style = VortXTheme.type.label)
        }
        if (follows) {
            if (eligible.isEmpty() || target != null && eligible.none { it.id == target }) item {
                Text(stringResource(R.string.live_station_unavailable), style = VortXTheme.type.body)
            }
            itemsIndexed(eligible, key = { _, rail -> rail.id }) { index, rail ->
                val label = guideListingText(layout.groupNames[rail.id] ?: rail.title)
                EditAction(tv, "${index + 1} · $label", selected = target == rail.id) { target = rail.id; error = null }
            }
        } else {
            item { StationField(query, R.string.live_layout_find_channel) { query = it } }
            item {
                Text(stringResource(R.string.live_station_count, order.size), style = VortXTheme.type.label)
                StationControls {
                    EditAction(tv, stringResource(R.string.live_station_all),
                        enabled = available.isNotEmpty() && order.size + available.size <= MAX_STATION_MEMBERS) {
                        order = order + available
                        error = null
                    }
                    EditAction(tv, stringResource(R.string.live_station_clear), enabled = order.isNotEmpty()) { order = emptyList() }
                }
                if (existing?.members?.any { it !in visible } == true) {
                    Text(stringResource(R.string.live_station_retained), style = VortXTheme.type.label)
                }
            }
            itemsIndexed(order, key = { _, id -> id }) { index, id ->
                val listing = visible.getValue(id)
                val label = guideListingText(layout.displayName(listing))
                StationControls {
                    val number = layout.stationNumbers[id] ?: numbers[listing.channel.key]
                    EditAction(tv, if (number != null) "$number · $label" else label, selected = true,
                        description = stringResource(R.string.live_layout_toggle, stringResource(R.string.live_station_unselect), label)) {
                        order = order - id
                    }
                    StationMove(tv, label, index, order.size) { order = order.moved(index, it) }
                }
            }
            if (available.isEmpty() && order.isEmpty()) item {
                Text(stringResource(R.string.live_layout_empty), style = VortXTheme.type.body)
            }
            itemsIndexed(available, key = { _, id -> id }) { _, id ->
                val listing = visible.getValue(id)
                val number = layout.stationNumbers[id] ?: numbers[listing.channel.key]
                val name = guideListingText(layout.displayName(listing))
                EditAction(tv, if (number != null) "$number · $name" else name, enabled = selected.size < MAX_STATION_MEMBERS) {
                    order = order + id
                    error = null
                }
            }
        }
    }
}
