package com.vortx.android.player

import android.hardware.input.InputManager
import android.view.InputDevice
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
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
import com.vortx.android.ui.theme.vortxPlayerPanel

/** Resolve printed labels while the editor is open. Never capture a key or retain a device identifier. */
@Composable
private fun playbackKeyLabels(): Map<PlaybackKey, String> {
    val manager = LocalContext.current.getSystemService(InputManager::class.java)
    var revision by remember { mutableIntStateOf(0) }
    DisposableEffect(manager) {
        val listener = object : InputManager.InputDeviceListener {
            override fun onInputDeviceAdded(deviceId: Int) { revision++ }
            override fun onInputDeviceChanged(deviceId: Int) { revision++ }
            override fun onInputDeviceRemoved(deviceId: Int) { revision++ }
        }
        manager?.registerInputDeviceListener(listener, null)
        onDispose { manager?.unregisterInputDeviceListener(listener) }
    }
    val devices = remember(manager, revision) {
        manager?.inputDeviceIds?.asList()?.mapNotNull { manager.getInputDevice(it) }?.filterNot { it.isVirtual }.orEmpty()
    }
    val families = devices.filter { it.supportsSource(InputDevice.SOURCE_GAMEPAD) }
        .map { ControllerGlyphFamily.forUsbDevice(it.vendorId, it.productId) }.distinct()
        .ifEmpty { listOf(ControllerGlyphFamily.GENERIC) }
    val keyboards = devices.filter { it.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC }
    return PlaybackKey.entries.associateWith { key ->
        when (key) {
            PlaybackKey.MEDIA_TOGGLE -> stringResource(R.string.playback_keys_media)
            PlaybackKey.MEDIA_PLAY -> stringResource(R.string.player_transport_play)
            PlaybackKey.MEDIA_PAUSE -> stringResource(R.string.player_transport_pause)
            PlaybackKey.MEDIA_REWIND -> stringResource(R.string.playback_keys_rewind)
            PlaybackKey.MEDIA_FORWARD -> stringResource(R.string.playback_keys_ff)
            PlaybackKey.SPACE -> stringResource(R.string.playback_keys_space)
            else -> if (key.button != null) {
                families.map { ControllerGlyphs.glyph(key.button, it).label }.distinct().joinToString(" / ")
            } else {
                val printed = keyboards.mapNotNull { keyboard ->
                    runCatching { keyboard.keyCharacterMap.getDisplayLabel(key.code) }.getOrNull()
                }.filterNot { it.isISOControl() || it.isWhitespace() }.distinct().joinToString(" / ")
                printed.ifEmpty {
                    when (key) {
                        PlaybackKey.LEFT_BRACKET -> "["
                        PlaybackKey.RIGHT_BRACKET -> "]"
                        else -> key.name
                    }
                }
            }
        }
    }
}

@Composable
private fun assignmentLabel(action: PlaybackAction, playback: GamepadContext?): String {
    val label = stringResource(action.label)
    return if (playback != null && playback.hintLabel(action) == null) {
        "$label · ${stringResource(R.string.player_controls_unavailable)}"
    } else label
}

@Composable
private fun ShortcutChoice(
    label: String, modifier: Modifier = Modifier, detail: String? = null,
    checked: Boolean? = null, enabled: Boolean = true, onClick: () -> Unit,
) {
    GlassButton(onClick = onClick, enabled = enabled, shape = VortXShapes.control,
        modifier = modifier.fillMaxWidth().heightIn(min = 48.dp)
            .semantics { if (checked != null) selected = checked }) {
        Column(Modifier.weight(1f)) {
            Text(label, style = VortXTheme.type.cardTitle)
            if (detail != null) Text(detail, style = VortXTheme.type.label)
        }
        if (checked == true) Icon(Icons.Filled.Check, contentDescription = null)
    }
}

@Composable
internal fun PlaybackKeyEditor(
    tv: Boolean, store: PlayerControlStore, controllerEnabled: Boolean,
    pipAvailable: Boolean = true, playback: GamepadContext? = null, onDismiss: () -> Unit,
) {
    val mounted = remember { store }
    if (mounted !== store || !store.editable) {
        LaunchedEffect(Unit) { onDismiss() }
        return
    }
    var saved by remember { mutableStateOf(store.keys.value) }
    var draft by remember { mutableStateOf(saved) }
    var stale by remember { mutableStateOf(false) }
    var group by remember { mutableStateOf(if (tv) KeyGroup.REMOTE else KeyGroup.KEYBOARD) }
    var editing by remember { mutableStateOf<PlaybackKey?>(null) }
    var pickingHold by remember { mutableStateOf<Boolean?>(null) }
    var returnKey by remember { mutableStateOf<PlaybackKey?>(null) }
    var returnHold by remember { mutableStateOf(false) }
    var refocus by remember { mutableIntStateOf(0) }
    fun back() {
        when {
            pickingHold != null -> pickingHold = null
            editing != null -> editing = null
            else -> onDismiss()
        }
    }
    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val labels = playbackKeyLabels()
        val active = editing
        val hold = pickingHold
        val title = when {
            active == null -> stringResource(R.string.playback_keys_title)
            hold == null -> labels.getValue(active)
            else -> stringResource(if (hold) R.string.playback_keys_long_value else R.string.playback_keys_short_value,
                labels.getValue(active))
        }
        val conflicts = draft.conflicts
        val issue = if (active == null) conflicts.firstOrNull() else active.takeIf { it in conflicts }
        val focus = remember { FocusRequester() }
        val keyboard = tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
        fun target(condition: Boolean) = if (condition) Modifier.focusRequester(focus) else Modifier
        LaunchedEffect(group, active, hold, refocus) {
            if (keyboard) {
                withFrameNanos { }
                focus.requestFocus()
            }
        }
        val overview = key(group) { rememberScrollState() }
        val page = key(active, hold) { rememberScrollState() }
        LaunchedEffect(stale) { if (stale) overview.scrollTo(0) }
        Column(Modifier.padding(12.dp).widthIn(max = 600.dp).fillMaxWidth().heightIn(max = 680.dp)
            .vortxPlayerPanel(VortXShapes.card).padding(12.dp).semantics { paneTitle = title }
            .playerSheetBackKeys(Triple(group, active, hold), ::back), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Column(Modifier.weight(1f, fill = false).verticalScroll(if (active == null) overview else page),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                if (hold == null && (stale || issue != null)) {
                    val message = if (stale) stringResource(R.string.playback_keys_stale)
                        else stringResource(R.string.playback_keys_conflict, labels.getValue(checkNotNull(issue)))
                    Text(message, style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite; error(message) })
                }
                when {
                    active == null -> {
                        Text(stringResource(R.string.playback_keys_hint), style = VortXTheme.type.label)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            for (section in KeyGroup.entries) {
                                if (section == KeyGroup.CONTROLLER && !controllerEnabled) continue
                                val name = when (section) {
                                    KeyGroup.REMOTE -> R.string.playback_keys_remote
                                    KeyGroup.KEYBOARD -> R.string.playback_keys_keyboard
                                    KeyGroup.CONTROLLER -> R.string.pad_title
                                }
                                GlassButton(onClick = { returnKey = null; group = section },
                                    modifier = Modifier.heightIn(min = 48.dp).semantics { selected = group == section }) {
                                    if (group == section) Icon(Icons.Filled.Check, null)
                                    Text(stringResource(name))
                                }
                            }
                        }
                        val instructions = when (group) {
                            KeyGroup.REMOTE -> listOf(R.string.playback_keys_remote_hint)
                            KeyGroup.KEYBOARD -> listOfNotNull(R.string.playback_keys_keyboard_hint,
                                if (tv) R.string.playback_keys_arrows_tv else R.string.playback_keys_arrows,
                                R.string.playback_keys_pip.takeIf { pipAvailable })
                            KeyGroup.CONTROLLER -> listOf(R.string.playback_keys_controller_hint)
                        }
                        Text(instructions.map { stringResource(it) }.joinToString(" "), style = VortXTheme.type.label)
                        val rows = PlaybackKey.entries.filter { it.group == group }
                        for (row in rows) {
                            val value = draft[row]
                            val caption = buildList {
                                add(stringResource(R.string.playback_keys_short_value, assignmentLabel(value.tap, playback)))
                                value.hold?.let { add(stringResource(R.string.playback_keys_long_value, assignmentLabel(it, playback))) }
                                if (row in conflicts) add(stringResource(R.string.playback_keys_conflict, labels.getValue(row)))
                                else if (row in draft.overrides) add(stringResource(R.string.playback_keys_custom))
                            }
                            ShortcutChoice(labels.getValue(row), target(row == (returnKey ?: rows.first())),
                                detail = caption.joinToString("\n")) {
                                returnKey = row
                                returnHold = false
                                editing = row
                            }
                        }
                        if (!controllerEnabled) Text(stringResource(R.string.playback_keys_controller_off),
                            style = VortXTheme.type.label)
                        ShortcutChoice(stringResource(R.string.playback_keys_reset), enabled = draft != PlaybackKeys.Default) {
                            draft = PlaybackKeys.Default
                            refocus++
                        }
                        ShortcutChoice(stringResource(R.string.playback_keys_revert), enabled = stale || draft != saved) {
                            val latest = store.reloadKeys()
                            if (latest == null) onDismiss() else {
                                saved = latest
                                draft = latest
                                stale = false
                                refocus++
                            }
                        }
                    }
                    else -> {
                        val key: PlaybackKey = active
                        val binding = draft[key]
                        if (hold == null) {
                            ShortcutChoice(stringResource(R.string.playback_keys_short), target(!returnHold),
                                assignmentLabel(binding.tap, playback)) { returnHold = false; pickingHold = false }
                            ShortcutChoice(stringResource(R.string.playback_keys_long), target(returnHold),
                                binding.hold?.let { assignmentLabel(it, playback) } ?: stringResource(R.string.playback_keys_off)) {
                                returnHold = true
                                pickingHold = true
                            }
                            ShortcutChoice(stringResource(R.string.playback_keys_reset_key, labels.getValue(key)),
                                enabled = key in draft.overrides) {
                                draft = draft.reset(key)
                                refocus++
                            }
                        } else {
                            val chosen = if (hold) binding.hold else binding.tap
                            if (hold) ShortcutChoice(stringResource(R.string.playback_keys_off), target(chosen == null),
                                checked = chosen == null) {
                                draft = draft.edit(key, binding.copy(hold = null))
                                back()
                            }
                            for (action in PlaybackAction.entries) {
                                ShortcutChoice(assignmentLabel(action, playback), target(chosen == action), checked = chosen == action) {
                                    draft = draft.edit(key, if (hold) binding.copy(hold = action) else binding.copy(tap = action))
                                    back()
                                }
                            }
                        }
                    }
                }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GlassButton(onClick = ::back, modifier = Modifier.weight(1f).heightIn(min = 48.dp)) {
                    Text(stringResource(if (active == null) R.string.playback_keys_cancel else R.string.playback_keys_back))
                }
                if (active == null) GlassButton(
                    onClick = { if (store.saveKeys(draft, saved)) onDismiss() else stale = true },
                    enabled = !stale && draft != saved && conflicts.isEmpty(),
                    modifier = Modifier.weight(1f).heightIn(min = 48.dp),
                ) { Text(stringResource(R.string.playback_keys_save)) }
            }
        }
    }
}
