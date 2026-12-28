package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Checkbox
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun SceneCareNotice(notice: SceneNotice?, modifier: Modifier) {
    if (notice == null) return
    val text = when (notice) {
        SceneNotice.WARN -> R.string.scene_care_warning
        SceneNotice.MUTED -> R.string.scene_care_muted
        SceneNotice.SKIPPED -> R.string.scene_care_skipped
    }
    Text(stringResource(text), color = Color.White, style = VortXTheme.type.cardTitle,
        modifier = modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(16.dp)
            .background(Color.Black.copy(alpha = 0.90f), VortXShapes.control)
            .padding(horizontal = 14.dp, vertical = 9.dp).semantics { liveRegion = LiveRegionMode.Polite })
}

private val SceneAction.label get() = when (this) {
    SceneAction.WARN -> R.string.scene_care_warn
    SceneAction.MUTE -> R.string.scene_care_mute
    SceneAction.SKIP -> R.string.scene_care_skip
}

private class RangeDraft(val previous: SceneRange?, initial: SceneRange) {
    var start by mutableStateOf(sceneStamp(initial.startMs))
    var end by mutableStateOf(sceneStamp(initial.endMs))
    var action by mutableStateOf(initial.action)

    fun range(): SceneRange? {
        val first = sceneTime(start) ?: return null
        val last = sceneTime(end) ?: return null
        return SceneRange(first, last, action)
    }
}

@Composable
internal fun SceneCareEditor(menu: SceneMenu, tv: Boolean, dismiss: () -> Unit) {
    val edits = remember { SceneEdits(menu.plan) }
    var rows by remember { mutableStateOf(menu.plan.ranges) }
    var enabled by remember { mutableStateOf(menu.plan.enabled) }
    var masking by remember { mutableStateOf(menu.plan.maskWords) }
    var input by remember { mutableStateOf(menu.plan.words.joinToString(", ")) }
    var draft by remember { mutableStateOf<RangeDraft?>(null) }
    val entry = draft
    var error by remember { mutableIntStateOf(0) }
    val title = stringResource(R.string.scene_care_title)
    val colors = VortXTheme.colors
    val keyboard = tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val first = remember { FocusRequester() }
    val undo = remember { FocusRequester() }

    fun cancel() {
        if (draft == null) dismiss() else {
            draft = null
            error = 0
        }
    }

    Dialog(onDismissRequest = ::cancel, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        LaunchedEffect(entry, rows.size) {
            if (keyboard) {
                withFrameNanos { }
                val focus = if (entry == null && edits.canUndo) undo else first
                runCatching { if (!focus.requestFocus() && focus !== first) first.requestFocus() }
                    .onFailure { return@LaunchedEffect }
            }
        }
        Column(
            Modifier.padding(12.dp).widthIn(max = 590.dp).fillMaxWidth().heightIn(max = 690.dp)
                .imePadding().background(colors.surface1, VortXShapes.card).semantics { paneTitle = title }
                .playerSheetBackKeys(entry ?: menu.owner, ::cancel).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(title, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
            key(entry) {
                Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (entry == null) {
                        SceneHelp(R.string.scene_care_scope)
                        SceneToggle(R.string.scene_care_ranges, enabled, Modifier.focusRequester(first)) { enabled = it }
                        if (rows.isEmpty()) SceneHelp(R.string.scene_care_empty)
                        if (edits.canUndo) GlassButton(onClick = {
                            if (edits.undo()) rows = edits.plan.ranges
                        }, modifier = Modifier.focusRequester(undo)) { Text(stringResource(R.string.scene_care_undo)) }
                        rows.forEach { range ->
                            val summary = stringResource(R.string.scene_care_summary, stringResource(range.action.label),
                                sceneStamp(range.startMs), sceneStamp(range.endMs))
                            key(range) {
                                FlowRow(Modifier.fillMaxWidth().background(colors.surface2, VortXShapes.control).padding(10.dp),
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text(summary, Modifier.fillMaxWidth().padding(bottom = 5.dp),
                                        style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                                    val edit = stringResource(R.string.scene_care_edit_range, summary)
                                    val delete = stringResource(R.string.scene_care_remove_range, summary)
                                    GlassButton(onClick = { draft = RangeDraft(range, range); error = 0 },
                                        modifier = Modifier.semantics { contentDescription = edit }) {
                                        Text(stringResource(R.string.scene_care_edit))
                                    }
                                    GlassButton(onClick = {
                                        if (edits.remove(range)) rows = edits.plan.ranges
                                    }, modifier = Modifier.semantics { contentDescription = delete }) {
                                        Text(stringResource(R.string.scene_care_remove))
                                    }
                                }
                            }
                        }
                        GlassButton(onClick = {
                            val now = menu.position()
                            if (now == null) error = R.string.scene_care_failed else {
                                val start = minOf(now, menu.duration - 1000)
                                draft = RangeDraft(null, SceneRange(start, minOf(menu.duration, start + 10_000), SceneAction.WARN))
                                error = 0
                            }
                        }, enabled = rows.size < 32 && menu.duration >= 1000) {
                            Text(stringResource(R.string.scene_care_add))
                        }
                        SceneToggle(R.string.scene_care_mask, masking) { masking = it }
                        SceneHelp(if (menu.media3) R.string.scene_care_media3 else R.string.scene_care_local_text)
                        if (masking || input.isNotEmpty()) {
                            val valid = sceneWords(input)?.let { it.isNotEmpty() || !masking } == true
                            OutlinedTextField(
                                value = input, onValueChange = { input = it; error = 0 },
                                label = { Text(stringResource(R.string.scene_care_words)) },
                                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done),
                                modifier = Modifier.fillMaxWidth(), singleLine = true, isError = !valid,
                            )
                            SceneHelp(R.string.scene_care_words_hint)
                        }
                    } else {
                        Text(stringResource(R.string.scene_care_clock, sceneStamp(menu.duration)),
                            style = VortXTheme.type.body, color = colors.textSecondary)
                        SceneTimeField(R.string.scene_care_start, entry.start, menu, Modifier.focusRequester(first)) {
                            entry.start = it; error = 0
                        }
                        SceneTimeField(R.string.scene_care_end, entry.end, menu) { entry.end = it; error = 0 }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            for (action in SceneAction.entries) {
                                val active = entry.action == action
                                GlassButton(onClick = { entry.action = action; error = 0 },
                                    modifier = Modifier.semantics { selected = active }) {
                                    Text(if (active) "✓ " + stringResource(action.label) else stringResource(action.label))
                                }
                            }
                        }
                        SceneHelp(R.string.scene_care_rules)
                    }
                }
            }
            if (error != 0) Text(stringResource(error), color = colors.textPrimary, style = VortXTheme.type.label,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GlassButton(onClick = ::cancel) { Text(stringResource(android.R.string.cancel)) }
                if (entry != null) GlassButton(onClick = {
                    val range = entry.range()
                    if (range == null || !edits.put(entry.previous, range, menu.duration)) {
                        error = R.string.scene_care_bad_time
                    } else {
                        if (rows.isEmpty()) enabled = true
                        rows = edits.plan.ranges
                        draft = null
                        error = 0
                    }
                }) { Text(stringResource(R.string.scene_care_apply)) }
                else GlassButton(onClick = {
                    val words = sceneWords(input)
                    if (words == null || masking && words.isEmpty()) error = R.string.scene_care_bad_words
                    else if (!menu.save(ScenePlan(enabled && rows.isNotEmpty(), rows, masking, words))) {
                        error = R.string.scene_care_failed
                    } else dismiss()
                }) { Text(stringResource(R.string.scene_care_save)) }
            }
        }
    }
}

@Composable
private fun SceneHelp(message: Int) {
    Text(stringResource(message), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
}

@Composable
private fun SceneToggle(label: Int, value: Boolean, modifier: Modifier = Modifier, set: (Boolean) -> Unit) {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    Row(modifier.fillMaxWidth().heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(3.dp, colors.textPrimary, VortXShapes.control) else Modifier)
        .toggleable(value = value, role = Role.Checkbox, onValueChange = set).padding(8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Checkbox(checked = value, onCheckedChange = null)
        Text(stringResource(label), style = VortXTheme.type.cardTitle, color = colors.textPrimary)
    }
}

@Composable
private fun SceneTimeField(label: Int, value: String, menu: SceneMenu, modifier: Modifier = Modifier, set: (String) -> Unit) {
    val heading = stringResource(label)
    val parsed = sceneTime(value)
    OutlinedTextField(value, { set(it) }, label = { Text(heading) }, singleLine = true, modifier = modifier.fillMaxWidth(),
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done))
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        val now = stringResource(R.string.scene_care_current, heading)
        GlassButton(onClick = { menu.position()?.let { set(sceneStamp(it)) } },
            modifier = Modifier.semantics { contentDescription = now }) { Text(stringResource(R.string.scene_care_now)) }
        for (step in listOf(-1000L, 1000L)) {
            val text = stringResource(if (step < 0) R.string.scene_care_earlier else R.string.scene_care_later, heading)
            val target = parsed?.plus(step)?.takeIf { it in 0..menu.duration }
            GlassButton(onClick = { target?.let { set(sceneStamp(it)) } }, enabled = target != null,
                modifier = Modifier.semantics { contentDescription = text }) {
                Text(stringResource(if (step < 0) R.string.scene_care_less else R.string.scene_care_more))
            }
        }
    }
}
