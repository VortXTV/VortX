package com.vortx.android.player

import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.*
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
import com.vortx.android.ui.theme.vortxPlayerPanel

internal val PlayerShortcut.icon: ImageVector
    get() = when (this) {
        PlayerShortcut.SOURCES -> Icons.Filled.Tune
        PlayerShortcut.AUDIO -> Icons.Filled.Audiotrack
        PlayerShortcut.SUBTITLES -> Icons.Filled.Subtitles
        PlayerShortcut.QUALITY -> Icons.Filled.HighQuality
        PlayerShortcut.EPISODES -> Icons.Filled.VideoLibrary
        PlayerShortcut.VOLUME -> Icons.AutoMirrored.Filled.VolumeUp
        PlayerShortcut.INFO -> Icons.Filled.Info
        PlayerShortcut.SPEED -> Icons.Filled.Speed
        PlayerShortcut.CHAPTERS -> Icons.AutoMirrored.Filled.List
        PlayerShortcut.ASPECT -> Icons.Filled.AspectRatio
        PlayerShortcut.SHARE -> Icons.Filled.Share
        PlayerShortcut.SLEEP -> Icons.Filled.Schedule
    }

@StringRes
internal fun PlayerShortcut.label(tv: Boolean): Int = when (this) {
    PlayerShortcut.SOURCES -> R.string.player_sources
    PlayerShortcut.AUDIO -> R.string.player_controls_audio
    PlayerShortcut.SUBTITLES -> R.string.player_controls_subtitles
    PlayerShortcut.QUALITY -> R.string.player_quality
    PlayerShortcut.EPISODES -> R.string.player_episodes
    PlayerShortcut.VOLUME -> if (tv) R.string.player_gesture_volume else R.string.player_controls_levels
    PlayerShortcut.INFO -> R.string.playback_info_title
    PlayerShortcut.SPEED -> R.string.player_controls_speed
    PlayerShortcut.CHAPTERS -> R.string.player_chapters
    PlayerShortcut.ASPECT -> R.string.player_controls_aspect
    PlayerShortcut.SHARE -> R.string.player_controls_share
    PlayerShortcut.SLEEP -> R.string.player_sleep_timer
}

@StringRes
internal fun PlayerShortcut.description(tv: Boolean): Int = when (this) {
    PlayerShortcut.SOURCES -> R.string.player_sources_action_description
    PlayerShortcut.QUALITY -> R.string.player_quality_action_description
    PlayerShortcut.CHAPTERS -> R.string.player_chapters_action_description
    else -> label(tv)
}

@Composable
internal fun PlayerControlEditor(
    tv: Boolean,
    store: PlayerControlStore,
    available: (PlayerShortcut) -> Boolean = { true },
    onDismiss: () -> Unit,
) {
    val mounted = remember { store }
    if (mounted !== store || !store.editable) {
        LaunchedEffect(Unit) { onDismiss() }
        return
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val title = stringResource(R.string.player_controls_edit)
        val layout by store.layout.collectAsState()
        val toolbar = layout.toolbar(available)
        val pinned = layout.pinned
        val rows = pinned + (PlayerShortcut.entries - pinned.toSet())
        val replacing = pinned.lastOrNull()?.takeIf { pinned.size == PlayerControlLayout.LIMIT }
        val replacement = replacing?.let { stringResource(it.label(tv)) }
        val keyboard = tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
        val toggles = remember { PlayerShortcut.entries.associateWith { FocusRequester() } }
        var focusAfterEdit by remember { mutableStateOf(rows.first().takeIf { keyboard }) }
        LaunchedEffect(focusAfterEdit) {
            val target = focusAfterEdit ?: return@LaunchedEffect
            withFrameNanos { }
            toggles.getValue(target).requestFocus()
            focusAfterEdit = null
        }
        fun update(action: PlayerShortcut, next: PlayerControlLayout, refocus: Boolean = true) {
            if (!store.save(next)) onDismiss()
            else if (keyboard && refocus) focusAfterEdit = action
        }
        Column(
            modifier = Modifier.padding(12.dp).widthIn(max = 560.dp).fillMaxWidth().heightIn(max = 660.dp)
                .vortxPlayerPanel(VortXShapes.card).padding(12.dp)
                .semantics { paneTitle = title }
                .onPreviewKeyEvent {
                    if (it.key != Key.Escape) false else {
                        if (it.type == KeyEventType.KeyUp) onDismiss()
                        true
                    }
                },
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            val summary = toolbar.map { stringResource(it.label(tv)) } + stringResource(R.string.player_controls_more)
            val spoken = stringResource(R.string.player_controls_preview, summary.joinToString(", "))
            Row(
                modifier = Modifier.fillMaxWidth().background(colors.surface2, VortXShapes.control).padding(10.dp)
                    .clearAndSetSemantics { contentDescription = spoken; liveRegion = LiveRegionMode.Polite },
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(stringResource(R.string.player_controls_toolbar), Modifier.weight(1f), style = VortXTheme.type.cardTitle)
                toolbar.forEach { Icon(it.icon, null, tint = colors.textPrimary) }
                Icon(Icons.Filled.MoreHoriz, null, tint = colors.textPrimary)
            }
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                Text(stringResource(R.string.player_controls_hint), style = VortXTheme.type.label, color = colors.textSecondary)
                rows.forEachIndexed { index, action ->
                    if (index == pinned.size) {
                        Text(stringResource(R.string.player_controls_more), style = VortXTheme.type.cardTitle,
                            modifier = Modifier.padding(top = 12.dp).semantics { heading() })
                        if (replacement != null) Text(stringResource(R.string.player_controls_full, replacement),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                    }
                    key(action) {
                        val label = stringResource(action.label(tv))
                        val selected = index < pinned.size
                        Row(Modifier.fillMaxWidth().heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
                            if (!selected) Icon(action.icon, null, Modifier.padding(end = 8.dp).size(20.dp), tint = colors.textSecondary)
                            Column(Modifier.weight(1f)) {
                                Text(label, style = VortXTheme.type.body)
                                if (!available(action)) Text(stringResource(R.string.player_controls_unavailable),
                                    style = VortXTheme.type.label, color = colors.textSecondary)
                                if (!selected && action == PlayerShortcut.SLEEP) Text(stringResource(R.string.player_controls_settings),
                                    style = VortXTheme.type.label, color = colors.textSecondary)
                            }
                            if (selected) {
                                EditorIcon(Icons.Filled.KeyboardArrowUp, stringResource(R.string.player_controls_earlier, label),
                                    enabled = index > 0) { update(action, layout.move(action, -1), index == 1) }
                                EditorIcon(Icons.Filled.KeyboardArrowDown, stringResource(R.string.player_controls_later, label),
                                    enabled = index < pinned.lastIndex) { update(action, layout.move(action, 1), index == pinned.lastIndex - 1) }
                            }
                            val toggleLabel = when {
                                selected && action == PlayerShortcut.SLEEP -> stringResource(R.string.player_controls_remove_sleep)
                                selected -> stringResource(R.string.player_controls_remove, label)
                                replacement != null -> stringResource(R.string.player_controls_replace, label, replacement)
                                else -> stringResource(R.string.player_controls_add, label)
                            }
                            EditorIcon(if (selected) Icons.Filled.Remove else Icons.Filled.Add, toggleLabel,
                                modifier = Modifier.focusRequester(toggles.getValue(action))) {
                                update(action, layout.toggle(action))
                            }
                        }
                    }
                }
            }
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                GlassButton(onClick = { if (!store.save(PlayerControlLayout.Default)) onDismiss() }) {
                    Text(stringResource(R.string.player_controls_reset))
                }
                GlassButton(onClick = onDismiss) { Text(stringResource(R.string.player_controls_done)) }
            }
        }
    }
}

@Composable
private fun EditorIcon(
    icon: ImageVector,
    description: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    IconButton(
        modifier = modifier.size(48.dp).onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(3.dp, colors.textPrimary, CircleShape) else Modifier),
        enabled = enabled,
        onClick = onClick,
    ) {
        Icon(icon, contentDescription = description, tint = if (enabled) colors.textPrimary else colors.textTertiary.copy(alpha = .45f))
    }
}
