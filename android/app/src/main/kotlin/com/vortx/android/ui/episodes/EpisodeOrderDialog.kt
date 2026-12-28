package com.vortx.android.ui.episodes

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import com.vortx.android.model.AlternateOrder
import com.vortx.android.model.Episode
import com.vortx.android.model.NumberedEpisode
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.chartFocus
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private enum class Page { LIST, RECORD, FIRST, SECOND, REVIEW, REMOVE, RESET }

@Composable
private fun orderName(order: AlternateOrder) = stringResource(when (order) {
    AlternateOrder.AIRED -> R.string.numbering_aired
    AlternateOrder.DVD -> R.string.numbering_dvd
    AlternateOrder.ABSOLUTE -> R.string.numbering_absolute
})

@Composable
private fun NumberedEpisode.code() = if (season == null) stringResource(R.string.numbering_absolute_number, number)
    else stringResource(R.string.numbering_number, season, number)

@Composable
private fun Label(text: String, heading: Boolean = false, notice: Boolean = false) {
    Text(text, Modifier.semantics {
        if (heading) heading()
        if (notice) liveRegion = LiveRegionMode.Polite
    }, style = if (heading) VortXTheme.type.cardTitle else VortXTheme.type.body,
        color = if (heading || notice) VortXTheme.colors.textPrimary else VortXTheme.colors.textSecondary)
}

@Composable
private fun Action(text: String, tv: Boolean, selected: Boolean = false, enabled: Boolean = true, click: () -> Unit) {
    if (tv) TvFilterChip(text, selected, click, enabled = enabled, dialog = true)
    else Chip(text, selected, click, Modifier.heightIn(min = 48.dp).chartFocus(), enabled = enabled, dialog = true)
}

@Composable
private fun NumberRow(row: NumberedEpisode, secondary: String?, checked: Boolean?, enabled: Boolean, click: () -> Unit) {
    val colors = VortXTheme.colors
    Row(Modifier.fillMaxWidth().background(colors.surface2, VortXShapes.control).chartFocus()
        .semantics(mergeDescendants = true) { if (checked != null) selected = checked }
        .clickable(enabled = enabled, role = Role.Button, onClick = click)
        .heightIn(min = 56.dp).padding(horizontal = 14.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
        if (checked != null) Checkbox(checked, onCheckedChange = null, enabled = enabled)
        Column(Modifier.weight(1f)) {
            Text(row.code(), color = if (enabled) colors.textPrimary else colors.textSecondary, style = VortXTheme.type.cardTitle)
            if (secondary != null) Text(secondary, color = colors.textSecondary, style = VortXTheme.type.label)
        }
    }
}

@Composable
internal fun EpisodeOrderDialog(
    access: EpisodeOrderAccess, tv: Boolean, mounted: () -> Boolean, dismiss: () -> Unit, onJump: (Episode) -> Unit,
) {
    var session by remember { mutableStateOf<EpisodeOrderSession?>(null) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var page by remember { mutableStateOf(Page.LIST) }
    var fromProvider by remember { mutableStateOf(true) }
    var selection by remember { mutableStateOf(OrderSelection()) }
    var position by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(access) {
        if (!access.hasEvidence || !mounted()) return@LaunchedEffect
        try {
            val opened = access.open(mounted)
            if (mounted()) {
                session = opened
                failed = opened == null
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    }
    fun back() {
        if (busy || failed || page == Page.LIST) return dismiss()
        page = when (page) {
            Page.REVIEW -> Page.SECOND
            Page.SECOND -> {
                selection = if (fromProvider) OrderSelection(provider = selection.provider)
                    else OrderSelection(alternate = selection.alternate)
                Page.FIRST
            }
            Page.FIRST, Page.REMOVE -> Page.RECORD
            else -> Page.LIST
        }
    }

    Dialog(onDismissRequest = ::back, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        val anchor = remember { FocusRequester() }
        val input = LocalInputModeManager.current
        val keyboard = LocalSoftwareKeyboardController.current
        val colors = VortXTheme.colors
        Column(Modifier.windowInsetsPadding(WindowInsets.safeDrawing).imePadding().padding(12.dp)
            .widthIn(max = if (tv) 820.dp else 620.dp).fillMaxWidth().heightIn(max = 660.dp)
            .background(colors.surface1, VortXShapes.card).padding(14.dp).playerSheetBackKeys(access, ::back),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(::back, Modifier.focusRequester(anchor).chartFocus()) {
                    Icon(VortXIcons.back, stringResource(if (page == Page.LIST || failed) R.string.numbering_close
                        else R.string.numbering_back), tint = colors.textPrimary)
                }
                Text(stringResource(R.string.numbering_title), Modifier.weight(1f).semantics { heading() },
                    style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
            }
            LaunchedEffect(page, failed, fromProvider, position) {
                if (tv || input.inputMode == InputMode.Keyboard) {
                    withFrameNanos { }
                    anchor.requestFocus()
                }
            }

            val ready = session
            if (failed || !access.hasEvidence || ready == null) {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Label(stringResource(when {
                        failed -> R.string.numbering_failed
                        !access.hasEvidence -> R.string.numbering_absent
                        else -> R.string.numbering_loading
                    }), notice = true)
                }
                return@Column
            }
            var book by remember(ready) { mutableStateOf(ready.initial) }
            var order by remember(ready) { mutableStateOf(ready.proof.orders.keys.first()) }
            val review = remember(ready, order, book) { EpisodeOrderReview(ready.proof, order, book) }
            val provider = stringResource(R.string.numbering_provider)
            val other = orderName(order)
            val first = page != Page.SECOND
            val left = if (first) fromProvider else !fromProvider
            val rows = if (left) review.provider else review.alternate
            val peers = if (left) review.alternate else review.provider
            val side = if (left) provider else other
            val opposite = if (left) other else provider
            val picked = if (left) selection.provider else selection.alternate
            val picking = page == Page.FIRST || page == Page.SECOND
            val link = review.lookup(fromProvider, position)
            val list = rememberLazyListState()
            fun valid() = mounted() && ready.current()
            fun act(action: suspend () -> Boolean) {
                if (busy || failed || !mounted()) return
                busy = true
                scope.launch {
                    try {
                        if (!valid() || !action()) failed = true
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { failed = true }
                    finally { busy = false }
                }
            }
            fun save(next: OrderBook?, destination: Page) = act {
                if (next == null || !ready.save(review, next) || !valid()) return@act false
                if (page == Page.REVIEW) position = picked.first()
                book = next
                page = destination
                selection = OrderSelection()
                true
            }
            fun locate(group: OrderLink, index: Int) = act {
                val row = ready.locate(review, group, index) ?: return@act false
                if (!valid()) return@act false
                onJump(row)
                true
            }

            if (busy) Label(stringResource(R.string.numbering_saving), notice = true)
            key(page, order, left, position) {
                var query by remember { mutableStateOf("") }
                val indices = remember(review, left, query) { review.find(left, query) }
                val state = if (page == Page.LIST) list else rememberLazyListState()
                LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state = state,
                    contentPadding = PaddingValues(4.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    item {
                        Label(stringResource(R.string.numbering_source, ready.label))
                    }
                    if (page == Page.LIST) {
                        if (review.stale) item {
                            Label(stringResource(R.string.numbering_stale), notice = true)
                        } else item {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Label(stringResource(R.string.numbering_scope))
                                if (ready.proof.orders.size > 1) {
                                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        for (option in ready.proof.orders.keys) {
                                            Action(orderName(option), tv, option == order, !busy) { order = option }
                                        }
                                    }
                                }
                                Label(stringResource(R.string.numbering_count, provider, review.provider.size))
                                Label(stringResource(R.string.numbering_count, other, review.alternate.size))
                                if (review.provider.size != review.alternate.size) {
                                    Label(stringResource(R.string.numbering_different), notice = true)
                                }
                                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Action(stringResource(R.string.numbering_first, provider), tv, fromProvider, !busy) {
                                        fromProvider = true
                                    }
                                    Action(stringResource(R.string.numbering_first, other), tv, !fromProvider, !busy) {
                                        fromProvider = false
                                    }
                                }
                                val count = rows.size - review.links.sumOf { if (left) it.provider.size else it.alternate.size }
                                Label(stringResource(R.string.numbering_unlinked_count, count))
                            }
                        }
                        if (book.links.isNotEmpty()) item {
                            Action(stringResource(R.string.numbering_reset), tv, enabled = !busy) { page = Page.RESET }
                        }
                    }
                    if (picking) item {
                        Label(stringResource(R.string.numbering_choose_side, side), heading = true)
                        Label(stringResource(R.string.numbering_choose_hint))
                    }
                    if ((picking || page == Page.LIST) && !review.stale) {
                        if (rows.size > 12) item {
                            OutlinedTextField(query, { query = it.take(32) }, Modifier.fillMaxWidth(), singleLine = true,
                                label = { Text(stringResource(R.string.numbering_search)) },
                                placeholder = { Text(stringResource(R.string.numbering_search_hint)) },
                                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                                keyboardActions = KeyboardActions(onDone = { keyboard?.hide() }))
                        }
                        if (indices.isEmpty()) item { Label(stringResource(R.string.numbering_empty), notice = true) }
                        items(indices, key = { it }) { index ->
                            val existing = review.lookup(left, index)
                            val updated = if (picking) selection.toggle(review, left, index) else null
                            val secondary = when {
                                picking && existing != null -> stringResource(R.string.numbering_reserved)
                                picking && updated == null -> stringResource(R.string.numbering_incompatible)
                                picking -> null
                                existing == null -> stringResource(R.string.numbering_unlinked)
                                else -> {
                                    val targets = if (left) existing.alternate else existing.provider
                                    val code = peers[targets.first()].code()
                                    stringResource(R.string.numbering_summary, opposite,
                                        if (targets.size == 1) code else stringResource(R.string.numbering_more, code, targets.size - 1))
                                }
                            }
                            NumberRow(rows[index], secondary, if (picking) index in picked else null,
                                !busy && (!picking || updated != null)) {
                                if (picking && updated != null) selection = updated
                                else if (!picking) {
                                    keyboard?.hide()
                                    position = index
                                    page = Page.RECORD
                                }
                            }
                        }
                    }
                    if (page == Page.RECORD) item {
                        Label(stringResource(R.string.numbering_summary, side, rows[position].code()), heading = true)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            for (offset in listOf(-1, 1)) {
                                val adjacent = review.adjacent(left, position, offset) ?: continue
                                val label = if (offset < 0) R.string.numbering_earlier else R.string.numbering_later
                                Action(stringResource(label, rows[adjacent].code()), tv, enabled = !busy) {
                                    position = adjacent
                                }
                            }
                        }
                        if (link == null) {
                            Label(stringResource(R.string.numbering_unlinked))
                            val seed = OrderSelection().toggle(review, left, position)
                            if (seed == null) Label(stringResource(R.string.numbering_unavailable))
                            else Action(stringResource(R.string.numbering_choose), tv, enabled = !busy) {
                                selection = seed
                                page = Page.FIRST
                            }
                        }
                    }
                    if (page == Page.REVIEW || page == Page.REMOVE || page == Page.RECORD && link != null) {
                        val a = link?.provider ?: selection.provider.sorted()
                        val b = link?.alternate ?: selection.alternate.sorted()
                        item {
                            Label(stringResource(when {
                                a.size > 1 -> R.string.numbering_combined
                                b.size > 1 -> R.string.numbering_split
                                else -> R.string.numbering_one
                            }), heading = true)
                            val x = review.provider[a.first()]
                            val y = review.alternate[b.first()]
                            if (x.number != y.number || x.season != y.season) {
                                Label(stringResource(R.string.numbering_mismatch))
                            }
                        }
                        items(a) { i ->
                            val code = review.provider[i].code()
                            Label(stringResource(R.string.numbering_summary, provider, code))
                            if (page == Page.RECORD && link != null) {
                                Action(stringResource(R.string.numbering_show, code), tv, enabled = !busy) { locate(link, i) }
                            }
                        }
                        items(b) { i -> Label(stringResource(R.string.numbering_summary, other, review.alternate[i].code())) }
                        if (page == Page.RECORD) item {
                            Action(stringResource(R.string.numbering_remove), tv, enabled = !busy) { page = Page.REMOVE }
                        }
                    }
                    if (page == Page.REMOVE || page == Page.RESET || page == Page.REVIEW) item {
                        Label(stringResource(when (page) {
                            Page.RESET -> R.string.numbering_reset_prompt
                            Page.REMOVE -> R.string.numbering_remove_prompt
                            else -> R.string.numbering_confirm
                        }), heading = true)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Action(stringResource(R.string.numbering_cancel), tv, enabled = !busy, click = ::back)
                            when (page) {
                                Page.RESET -> Action(stringResource(R.string.numbering_reset), tv, enabled = !busy) {
                                    save(review.reset(), Page.LIST)
                                }
                                Page.REMOVE -> Action(stringResource(R.string.numbering_remove), tv, enabled = !busy) {
                                    save(link?.let(review::remove), Page.RECORD)
                                }
                                else -> Action(stringResource(R.string.numbering_save), tv, enabled = !busy) {
                                    save(review.add(selection.provider, selection.alternate), Page.RECORD)
                                }
                            }
                        }
                    }
                }
                if (picking) {
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp),
                        itemVerticalAlignment = Alignment.CenterVertically) {
                        Label(stringResource(R.string.numbering_selected, picked.size), notice = true)
                        Action(stringResource(if (first) R.string.numbering_next else R.string.numbering_confirm),
                            tv, enabled = !busy && picked.isNotEmpty()) {
                            keyboard?.hide()
                            page = if (first) Page.SECOND else Page.REVIEW
                        }
                    }
                }
            }
        }
    }
}
