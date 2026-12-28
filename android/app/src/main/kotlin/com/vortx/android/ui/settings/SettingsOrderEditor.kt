package com.vortx.android.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun SettingsOrderControls(
    state: SettingsOrderState,
    menu: SettingsMenu<*>,
    searching: Boolean = false,
    clearSearch: () -> Unit = {},
    row: @Composable (String, String, FocusRequester, () -> Unit) -> Unit,
) {
    val keyboard = state.tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val viewer = LocalViewerLayout.current
    if (viewer != null) {
        SimpleViewControls(viewer, state, menu, keyboard, searching, clearSearch, row)
        if (viewer.value.simple && !viewer.expanded) return
    }
    val editFocus = remember { FocusRequester() }
    val showFocus = remember { FocusRequester() }
    var editing by remember(state) { mutableStateOf(false) }
    var restore by remember(state) { mutableStateOf(false) }
    row(stringResource(R.string.settings_order_edit), stringResource(R.string.settings_order_detail), editFocus) {
        editing = true
    }
    if (viewer?.value?.simple != true && !searching && menu.ids.any { it in state.layout.hidden }) {
        row(
            stringResource(if (state.showAll) R.string.settings_order_collapse else R.string.settings_order_all),
            stringResource(R.string.settings_order_preview), showFocus,
        ) { state.showAll = !state.showAll }
    }
    if (editing) SettingsOrderEditor(state, menu) {
        editing = false
        restore = keyboard
    }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            editFocus.requestFocus()
            restore = false
        }
    }
}

private enum class OrderTarget { PIN, UP, DOWN }

@Composable
private fun SettingsOrderEditor(state: SettingsOrderState, menu: SettingsMenu<*>, dismiss: () -> Unit) {
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val title = stringResource(R.string.settings_order_edit)
        val keyboard = state.tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
        var draft by remember(state) { mutableStateOf(state.layout) }
        var error by remember(state) { mutableStateOf(false) }
        val ids = menu.ids
        val active = draft.rows(ids)
        val rows = active + ids.filter { it in draft.hidden }
        var refocus by remember(state) {
            mutableStateOf(rows.firstOrNull()?.takeIf { keyboard }?.let { it to OrderTarget.PIN })
        }
        val scroll = rememberScrollState()
        var reset by remember { mutableStateOf(false) }
        LaunchedEffect(reset) {
            if (reset) {
                scroll.scrollTo(0)
                reset = false
            }
        }
        Column(
            modifier = Modifier.padding(12.dp).widthIn(max = 620.dp).fillMaxWidth().heightIn(max = 680.dp)
                .background(colors.surface1, VortXShapes.card).padding(14.dp)
                .semantics { paneTitle = title }
                .onPreviewKeyEvent {
                    if (it.key != Key.Escape) false else {
                        if (it.type == KeyEventType.KeyUp) dismiss()
                        true
                    }
                },
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f, fill = false).verticalScroll(scroll)) {
                Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                Text(
                    stringResource(if (state.temporary) R.string.settings_order_temporary else R.string.settings_order_local),
                    style = VortXTheme.type.label, color = colors.textSecondary,
                )
                Text(stringResource(R.string.settings_order_hint), style = VortXTheme.type.label, color = colors.textSecondary)
                val pinnedCount = active.count { it in draft.pinned }
                rows.forEachIndexed { index, slot ->
                    val hidden = slot in draft.hidden
                    val pinned = slot in draft.pinned
                    if (index == 0 || index == pinnedCount || index == active.size) {
                        val heading = when {
                            hidden -> R.string.settings_order_hidden
                            pinned -> R.string.settings_order_pinned
                            else -> R.string.settings_order_sections
                        }
                        Text(stringResource(heading), style = VortXTheme.type.cardTitle,
                            modifier = Modifier.padding(top = 12.dp, bottom = 4.dp).semantics { heading() })
                    }
                    key(slot) {
                        val label = menu[slot].title
                        val pinFocus = remember { FocusRequester() }
                        val upFocus = remember { FocusRequester() }
                        val downFocus = remember { FocusRequester() }
                        val anchor = remember { BringIntoViewRequester() }
                        val first = if (pinned) 0 else pinnedCount
                        val last = if (pinned) pinnedCount - 1 else active.lastIndex
                        fun change(next: SettingsOrder, target: OrderTarget = OrderTarget.PIN) {
                            draft = next
                            if (keyboard) refocus = slot to target
                        }
                        val target = refocus?.takeIf { it.first == slot }?.second
                        LaunchedEffect(target, index, hidden, pinned) {
                            if (target != null) {
                                withFrameNanos { }
                                // Keep repeated D-pad moves on the same arrow. At a group boundary it
                                // becomes disabled, so use the pin instead of losing keyboard focus.
                                val requester = when {
                                    target == OrderTarget.UP && !hidden && index > first -> upFocus
                                    target == OrderTarget.DOWN && !hidden && index < last -> downFocus
                                    else -> pinFocus
                                }
                                requester.requestFocus()
                                anchor.bringIntoView()
                                refocus = null
                            }
                        }
                        BoxWithConstraints(
                            Modifier.fillMaxWidth().bringIntoViewRequester(anchor)
                                .semantics { isTraversalGroup = true },
                        ) {
                            val compact = maxWidth < 380.dp
                            val actions: @Composable () -> Unit = {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    if (!hidden) {
                                        OrderIcon(Icons.Filled.KeyboardArrowUp, stringResource(R.string.settings_order_up, label),
                                            Modifier.focusRequester(upFocus), enabled = index > first) {
                                            change(draft.move(ids, slot, -1), OrderTarget.UP)
                                        }
                                        OrderIcon(Icons.Filled.KeyboardArrowDown, stringResource(R.string.settings_order_down, label),
                                            Modifier.focusRequester(downFocus), enabled = index < last) {
                                            change(draft.move(ids, slot, 1), OrderTarget.DOWN)
                                        }
                                    }
                                    OrderIcon(
                                        if (pinned) Icons.Filled.PushPin else Icons.Outlined.PushPin,
                                        stringResource(if (pinned) R.string.settings_order_unpin else R.string.settings_order_pin, label),
                                        Modifier.focusRequester(pinFocus),
                                    ) { change(draft.pin(slot)) }
                                    if (slot.canHide) {
                                        OrderIcon(
                                            if (hidden) Icons.Filled.Visibility else Icons.Filled.VisibilityOff,
                                            stringResource(if (hidden) R.string.settings_order_show else R.string.settings_order_hide, label),
                                        ) { change(draft.hide(slot)) }
                                    } else Spacer(Modifier.width(48.dp))
                                }
                            }
                            if (compact) {
                                Column(Modifier.fillMaxWidth().padding(top = 6.dp)) {
                                    Text(label, style = VortXTheme.type.body)
                                    actions()
                                }
                            } else {
                                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                    Text(label, Modifier.weight(1f), style = VortXTheme.type.body)
                                    actions()
                                }
                            }
                        }
                    }
                }
            }
            if (error) Text(stringResource(R.string.settings_order_failed), style = VortXTheme.type.label,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                GlassButton(onClick = { draft = SettingsOrder.Default; reset = true }) {
                    Text(stringResource(R.string.settings_order_reset))
                }
                GlassButton(onClick = dismiss) { Text(stringResource(R.string.settings_order_cancel)) }
                GlassButton(onClick = { if (state.save(draft)) dismiss() else error = true }) {
                    Text(stringResource(R.string.settings_order_apply))
                }
            }
        }
    }
}

@Composable
private fun OrderIcon(
    icon: ImageVector,
    description: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    IconButton(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.size(48.dp).onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(3.dp, colors.textPrimary, CircleShape) else Modifier),
    ) {
        Icon(icon, contentDescription = description,
            tint = if (enabled) colors.textPrimary else colors.textTertiary.copy(alpha = .45f))
    }
}
