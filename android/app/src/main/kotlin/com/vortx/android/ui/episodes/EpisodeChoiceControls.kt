package com.vortx.android.ui.episodes

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassPanel
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun EpisodeChoiceSettings(tv: Boolean) {
    var failed by remember { mutableStateOf(false) }
    val choices = rememberEpisodeChoices(onReadFailure = { failed = it })
    if (failed) Text(stringResource(R.string.whole_episode_read_error), color = VortXTheme.colors.textSecondary,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
    choices ?: return
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        EpisodeChoiceControls(choices, tv, manual = { true })
        Text(stringResource(R.string.whole_episode_guide), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    }
}

@Composable
internal fun EpisodeChoiceControls(
    choices: EpisodeChoices?, tv: Boolean, manual: () -> Boolean, modifier: Modifier = Modifier,
) {
    choices ?: return
    val index = choices.index
    FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        EpisodeEditorButton(choices, tv, manual, null)
        if (index?.hasHidden == true) {
            val label = stringResource(if (choices.reveal) R.string.whole_episode_hide_again else R.string.whole_episode_reveal)
            val toggle = { if (choices.current() && manual()) choices.reveal = !choices.reveal }
            if (tv) TvFilterChip(label, choices.reveal, toggle) else Chip(label, choices.reveal, toggle)
        }
    }
}

@Composable
internal fun EpisodeLabelAction(row: Episode, choices: EpisodeChoices?, tv: Boolean, manual: () -> Boolean) {
    if (choices != null && choices.index?.key(row) != null) EpisodeEditorButton(choices, tv, manual, row)
}

@Composable
private fun episodeLabel(kind: WholeKind?) = stringResource(when (kind) {
    WholeKind.RECAP -> R.string.whole_episode_recap
    WholeKind.FILLER -> R.string.whole_episode_filler
    null -> R.string.whole_episode_unlabelled
})

@Composable
private fun EpisodeEditorButton(choices: EpisodeChoices, tv: Boolean, manual: () -> Boolean, row: Episode?) {
    val kind = row?.let { choices.index?.kind(it) }
    val label = when {
        row == null -> stringResource(R.string.whole_episode_title)
        kind == null -> stringResource(R.string.whole_episode_label)
        else -> episodeLabel(kind)
    }
    val anchor = remember { FocusRequester() }
    var open by remember(choices, row) { mutableStateOf(false) }
    var restore by remember { mutableStateOf(false) }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            restore = false
            try { anchor.requestFocus() } catch (_: IllegalStateException) { /* A hidden card can leave the grid. */ }
        }
    }
    val edit = { if (choices.current() && manual()) open = true }
    val code = row?.let { stringResource(R.string.whole_episode_number, it.season, it.episode) }
    val target = Modifier.focusRequester(anchor)
    if (tv) TvFilterChip(label, kind != null, edit, target, stateDescription = code)
    else Chip(label, kind != null, edit, target, stateDescription = code)
    if (open) {
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { open = false }
        EpisodeEditor(choices, row, code, tv) {
            open = false
            restore = true
        }
    }
}

@Composable
private fun EpisodeEditor(choices: EpisodeChoices, row: Episode?, code: String?, tv: Boolean, close: () -> Unit) {
    val index = choices.index
    val scope = rememberCoroutineScope()
    var draft by remember { mutableStateOf(choices.book) }
    var label by remember { mutableStateOf(row?.let { index?.kind(it) }) }
    var confirm by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val cancel = remember { FocusRequester() }
    val first = remember { FocusRequester() }
    fun save(next: EpisodeBook?) {
        if (busy || next == null || !choices.current()) return
        busy = true
        scope.launch {
            try {
                if (next == choices.book || choices.save(next)) close() else failed = true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                failed = true
            } finally {
                busy = false
            }
        }
    }
    Dialog(onDismissRequest = { if (!busy) close() },
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn)) {
        Column(Modifier.vortxGlassPanel(VortXShapes.card).verticalScroll(rememberScrollState()).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(code ?: stringResource(R.string.whole_episode_title), color = VortXTheme.colors.textPrimary,
                style = VortXTheme.type.cardTitle)
            when {
                confirm -> Text(stringResource(if (index == null) R.string.whole_episode_reset_confirm
                    else R.string.whole_episode_clear_confirm), color = VortXTheme.colors.textPrimary)
                row != null -> {
                    Text(stringResource(R.string.whole_episode_exact), color = VortXTheme.colors.textSecondary)
                    for (option in listOf(null, WholeKind.RECAP, WholeKind.FILLER)) {
                        val title = episodeLabel(option)
                        if (tv) TvFilterChip(title, option == label, { label = option },
                            if (option == null) Modifier.focusRequester(first) else Modifier, enabled = !busy, dialog = true)
                        else Chip(title, option == label, { label = option }, enabled = !busy, dialog = true)
                    }
                }
                else -> {
                    Text(stringResource(R.string.whole_episode_guide), color = VortXTheme.colors.textSecondary)
                    for (kind in WholeKind.entries) {
                        val rule = requireNotNull(draft.rule(kind))
                        val name = episodeLabel(kind)
                        fun change(value: EpisodeRule) {
                            draft = if (kind == WholeKind.RECAP) draft.copy(recap = value) else draft.copy(filler = value)
                        }
                        RuleSwitch(stringResource(R.string.whole_episode_hide, name), rule.hide, !busy,
                            if (kind == WholeKind.RECAP) Modifier.focusRequester(first) else Modifier) {
                            change(rule.copy(hide = it))
                        }
                        RuleSwitch(stringResource(R.string.whole_episode_omit, name), rule.omit, !busy) {
                            change(rule.copy(omit = it))
                        }
                    }
                    if (index?.hasLabels ?: (choices.book != EpisodeBook())) {
                        GlassButton({ confirm = true }, enabled = !busy) {
                            Text(stringResource(if (index == null) R.string.whole_episode_reset else R.string.whole_episode_clear))
                        }
                    }
                }
            }
            if (failed) Text(stringResource(R.string.whole_episode_error), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                color = VortXTheme.colors.textPrimary)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                GlassButton(close, Modifier.focusRequester(cancel), enabled = !busy) {
                    Text(stringResource(android.R.string.cancel))
                }
                GlassButton({
                    save(when {
                        confirm -> index?.clearSeries() ?: EpisodeBook()
                        row != null -> index?.edited(row, label)
                        else -> draft
                    })
                }, enabled = !busy) {
                    Text(stringResource(if (confirm) R.string.whole_episode_remove else R.string.whole_episode_save))
                }
            }
            if (tv || confirm) LaunchedEffect(confirm) {
                withFrameNanos { }
                if (confirm) cancel.requestFocus() else first.requestFocus()
            }
        }
    }
}

@Composable
private fun RuleSwitch(label: String, checked: Boolean, enabled: Boolean, modifier: Modifier = Modifier, change: (Boolean) -> Unit) {
    var focused by remember { mutableStateOf(false) }
    Row(modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier)
        .toggleable(checked, enabled = enabled, role = Role.Switch, onValueChange = change).padding(horizontal = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
        Switch(checked, onCheckedChange = null, enabled = enabled)
    }
}
