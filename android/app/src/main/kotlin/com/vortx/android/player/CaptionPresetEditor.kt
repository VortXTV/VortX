package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

/** Keep draft names and confirmation targets in this visit only. Never save them through Activity state. */
@Composable
internal fun CaptionPresetEditor(settings: CaptionSettings, close: () -> Unit) {
    if (settings.personal) key(settings.viewer) { EditableCaptionPresets(settings, close) }
}

@Composable
private fun EditableCaptionPresets(settings: CaptionSettings, close: () -> Unit) {
    val rows = settings.looks.named
    var renaming by remember { mutableStateOf<CaptionPreset?>(null) }
    var deleting by remember { mutableStateOf<CaptionPreset?>(null) }
    var draft by remember { mutableStateOf("") }
    var refused by remember { mutableStateOf(false) }
    val index = renaming?.let { rows.indexOf(it) }
    val full = index == null && rows.size >= CAPTION_PRESET_LIMIT
    val valid = rows.availableName(draft, index) != null
    val keyboard = LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val entry = remember { FocusRequester() }
    val done = remember { FocusRequester() }
    var focus by remember { mutableStateOf<FocusRequester?>(if (keyboard) done else null) }
    fun clear() { draft = ""; renaming = null; refused = false }
    fun complete(ok: Boolean) {
        if (ok) clear() else refused = true
        if (keyboard) focus = done
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val title = stringResource(R.string.caption_edit_named)
        LaunchedEffect(focus) {
            val target = focus ?: return@LaunchedEffect
            withFrameNanos { }
            target.requestFocus()
            focus = null
        }
        Column(
            Modifier.padding(16.dp).widthIn(max = 580.dp).fillMaxWidth()
                .background(colors.surface2, VortXShapes.control).padding(16.dp).semantics { paneTitle = title },
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(title, Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle)
                GlassButton(onClick = close, modifier = Modifier.focusRequester(done)) {
                    Text(stringResource(R.string.caption_done))
                }
            }
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.caption_local), style = VortXTheme.type.label, color = colors.textSecondary)
                if (!full) {
                    OutlinedTextField(
                        value = draft,
                        onValueChange = { if (it.length <= 256) { draft = it; refused = false } },
                        singleLine = true,
                        label = { Text(stringResource(R.string.caption_preset_name)) },
                        supportingText = { Text(stringResource(R.string.caption_name_rule)) },
                        isError = draft.isNotEmpty() && !valid,
                        modifier = Modifier.fillMaxWidth().focusRequester(entry),
                    )
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        GlassButton(enabled = valid, onClick = {
                            complete(if (index != null) settings.rename(index, draft) else settings.saveNamed(draft))
                        }) {
                            Text(stringResource(if (index != null) R.string.caption_rename else R.string.caption_save_current))
                        }
                        if (index != null) TextButton(onClick = ::clear) { Text(stringResource(R.string.caption_cancel)) }
                    }
                } else Text(stringResource(R.string.caption_full), style = VortXTheme.type.label)
                if (refused) Text(stringResource(R.string.caption_save_failed),
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = colors.textPrimary)
                rows.forEachIndexed { i, preset ->
                    key(preset.name) {
                        val target = remember { FocusRequester() }
                        val name = preset.name
                        fun move(step: Int) {
                            refused = !settings.move(i, step)
                            if (!refused && keyboard) focus = target
                        }
                        Column(Modifier.fillMaxWidth().background(colors.control, VortXShapes.control).padding(8.dp)) {
                            Text(name, style = VortXTheme.type.body, color = colors.textPrimary)
                            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                                PresetIcon(Icons.Filled.Edit, stringResource(R.string.caption_rename_named, name),
                                    modifier = Modifier.focusRequester(target)) {
                                    draft = name
                                    renaming = preset
                                    refused = false
                                    focus = entry
                                }
                                PresetIcon(Icons.Filled.KeyboardArrowUp, stringResource(R.string.caption_earlier, name),
                                    enabled = i > 0) { move(-1) }
                                PresetIcon(Icons.Filled.KeyboardArrowDown, stringResource(R.string.caption_later, name),
                                    enabled = i < rows.lastIndex) { move(1) }
                                PresetIcon(Icons.Filled.Delete, stringResource(R.string.caption_delete_named, name)) {
                                    deleting = preset
                                }
                            }
                        }
                    }
                }
            }
        }
        deleting?.let { preset ->
            AlertDialog(
                onDismissRequest = { deleting = null },
                title = { Text(stringResource(R.string.caption_delete_named, preset.name)) },
                text = { Text(stringResource(R.string.caption_delete_detail)) },
                confirmButton = { TextButton(onClick = {
                    complete(settings.delete(rows.indexOf(preset)))
                    deleting = null
                }) { Text(stringResource(R.string.caption_delete)) } },
                dismissButton = { TextButton(onClick = { deleting = null }) { Text(stringResource(R.string.caption_cancel)) } },
            )
        }
    }
}

@Composable
private fun PresetIcon(
    icon: ImageVector, label: String, enabled: Boolean = true, modifier: Modifier = Modifier, action: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    IconButton(onClick = action, enabled = enabled,
        modifier = modifier.size(48.dp).onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(3.dp, colors.textPrimary, CircleShape) else Modifier)) {
        Icon(icon, contentDescription = label, tint = if (enabled) colors.textPrimary else colors.textTertiary)
    }
}
