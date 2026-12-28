package com.vortx.android.ui.screens

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import com.vortx.android.ui.keyedContent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.model.MetaItem
import com.vortx.android.notifications.EpisodeNotificationOwnerObservation.Mounted
import com.vortx.android.notifications.EpisodeReminderSettings
import com.vortx.android.notifications.NewEpisodeNotifications
import com.vortx.android.notifications.captureEpisodeNotificationOwner
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private class ReminderDraft(val mounted: Mounted, val settings: EpisodeReminderSettings?, val series: List<MetaItem>)

/** Nothing is fetched or read from the Library until the viewer explicitly opens the editor. */
@Composable
internal fun EpisodeReminderEntry(tv: Boolean, entry: @Composable (open: () -> Unit) -> Unit) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val profiles = ProfileStore.sharedOrNull() ?: return
    val manager = app.syncManager ?: return
    val session by manager.sessionUiState.collectAsStateWithLifecycle()
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, session) ?: return
    val selection by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val viewer = roster.profiles.singleOrNull { it.id == roster.activeID } ?: return
    if (viewer.isKids || roster.needsSelection || profiles.preparedPlaybackAccess !== selection) return
    keyedContent(roster, selection) {
        var open by remember { mutableStateOf(false) }
        entry { open = true }
        if (!open) return@keyedContent
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { open = false }
        var draft by remember { mutableStateOf<ReminderDraft?>(null) }
        var failed by remember { mutableStateOf(false) }
        LaunchedEffect(failed) {
            if (failed) return@LaunchedEffect
            draft = withContext(Dispatchers.IO) {
                try {
                    val current = captureEpisodeNotificationOwner(app) as? Mounted ?: return@withContext null
                    if (!current.belongsTo(roster)) return@withContext null
                    val series = current.savedSeries() ?: return@withContext null
                    val prefs = NewEpisodeNotifications.reminders(app).settings(current.owner)
                    var ready = false
                    current.publishIfCurrent { ready = current.belongsTo(roster) && NewEpisodeNotifications.isEnabled(app) }
                    if (ready) ReminderDraft(current, prefs, series) else null
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    null
                }
            }
            failed = draft == null
        }
        val edit = draft
        if (edit == null) {
            Dialog(onDismissRequest = { open = false }) {
                Surface(shape = VortXShapes.card, color = VortXTheme.colors.control, contentColor = VortXTheme.colors.textPrimary) {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(if (failed) R.string.reminders_unavailable else R.string.reminders_loading))
                        if (failed) GlassButton(onClick = { failed = false }) { Text(stringResource(R.string.reminders_retry)) }
                        GlassButton(onClick = { open = false }) { Text(stringResource(R.string.reminders_cancel)) }
                    }
                }
            }
        } else EpisodeReminderPanel(tv, viewer.name, edit.settings, edit.series, save = { next ->
            withContext(Dispatchers.IO) {
                val operation = currentCoroutineContext()
                val current = edit.mounted.refreshForScheduling() ?: return@withContext false
                if (!current.belongsTo(roster)) return@withContext false
                val savedSeries = current.savedSeries() ?: return@withContext false
                if (savedSeries.map { it.id }.toSet() != edit.series.map { it.id }.toSet()) return@withContext false
                val store = NewEpisodeNotifications.reminders(app)
                var saved = false
                current.publishIfCurrent {
                    operation.ensureActive()
                    if (current.belongsTo(roster) && profiles.preparedPlaybackAccess === selection &&
                        NewEpisodeNotifications.isEnabled(app)) saved = store.save(current.owner, edit.settings, next)
                }
                if (saved) {
                    NewEpisodeNotifications.applySchedules(app, current, null)
                    if (edit.settings == null || savedSeries.any { !edit.settings.enabled(it.id) && next.enabled(it.id) })
                        NewEpisodeNotifications.scheduleSweepIfEnabled(app)
                }
                saved
            }
        }, close = { open = false })
    }
}

@Composable
internal fun EpisodeReminderPanel(
    tv: Boolean, viewer: String, initial: EpisodeReminderSettings?, series: List<MetaItem>,
    save: suspend (EpisodeReminderSettings) -> Boolean, close: () -> Unit,
) {
    var draft by remember { mutableStateOf(initial ?: EpisodeReminderSettings()) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val first = remember { FocusRequester() }
    val cancel = remember { FocusRequester() }
    val colors = VortXTheme.colors
    Dialog(onDismissRequest = { if (!busy) close() }, properties = DialogProperties(
        securePolicy = SecureFlagPolicy.SecureOn, usePlatformDefaultWidth = false)) {
        Surface(Modifier.padding(12.dp).widthIn(max = 640.dp).fillMaxWidth().heightIn(max = 760.dp),
            shape = VortXShapes.card, color = colors.control, contentColor = colors.textPrimary) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(stringResource(R.string.reminders_title), style = VortXTheme.type.sectionTitle)
                LazyColumn(Modifier.weight(1f, fill = false).testTag("reminders-list"),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    item {
                        Text(stringResource(R.string.reminders_scope, viewer),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                        if (initial == null) Text(stringResource(R.string.reminders_invalid))
                    }
                    item {
                        Text(stringResource(R.string.reminders_limit), style = VortXTheme.type.cardTitle)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            for (cap in EpisodeReminderSettings.limits) {
                                val label = if (cap == 0) stringResource(R.string.reminders_unlimited) else cap.toString()
                                Chip(label, draft.limit == cap, { draft = draft.copy(limit = cap) },
                                    modifier = (if (cap == 0) Modifier.focusRequester(first) else Modifier)
                                        .reminderFocus().testTag("reminders-limit-$cap"),
                                    enabled = !busy, dialog = true)
                            }
                        }
                    }
                    item {
                        ReminderSwitch(stringResource(R.string.reminders_quiet), draft.quiet, !busy, "reminders-quiet") {
                            draft = draft.copy(quiet = it)
                        }
                    }
                    if (draft.quiet) {
                        item {
                            ReminderHour(true, draft.start, draft.end, !busy) { draft = draft.copy(start = it) }
                            ReminderHour(false, draft.end, draft.start, !busy) { draft = draft.copy(end = it) }
                        }
                    }
                    item {
                        Text(stringResource(R.string.reminders_series), style = VortXTheme.type.cardTitle)
                        if (series.isEmpty()) Text(stringResource(R.string.reminders_empty), style = VortXTheme.type.label)
                        else if (series.size > NewEpisodeNotifications.MAX_SERIES) Text(
                            stringResource(R.string.reminders_window, NewEpisodeNotifications.MAX_SERIES),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                    }
                    itemsIndexed(series, key = { _, item -> item.id }) { index, item ->
                        ReminderSwitch(item.name.ifBlank { item.id }, draft.enabled(item.id), !busy, "reminders-series-$index") {
                            draft = draft.withSeries(item.id, it)
                        }
                    }
                }
                if (failed) Text(stringResource(R.string.reminders_save_error),
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    GlassButton(onClick = {
                        if (!busy) {
                            busy = true
                            scope.launch {
                                try {
                                    if (save(draft)) close() else failed = true
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (_: Exception) {
                                    failed = true
                                } finally {
                                    busy = false
                                }
                            }
                        }
                    }, enabled = !busy, modifier = Modifier.testTag("reminders-save")) {
                        Text(stringResource(R.string.reminders_save))
                    }
                    GlassButton(close, Modifier.focusRequester(cancel).testTag("reminders-cancel"), enabled = !busy) {
                        Text(stringResource(R.string.reminders_cancel))
                    }
                }
            }
        }
        if (tv) LaunchedEffect(Unit) {
            // On small screens with very large text the first chip may still be off screen.
            try { first.requestFocus() } catch (_: IllegalStateException) { cancel.requestFocus() }
        }
    }
}

@Composable
private fun Modifier.reminderFocus(): Modifier {
    var focused by remember { mutableStateOf(false) }
    return onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier)
}

@Composable
private fun ReminderSwitch(label: String, checked: Boolean, enabled: Boolean, tag: String, change: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().testTag(tag).reminderFocus()
        .toggleable(checked, enabled = enabled, role = Role.Switch, onValueChange = change).padding(horizontal = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = VortXTheme.type.body)
        Switch(checked, onCheckedChange = null, enabled = enabled)
    }
}

@Composable
private fun ReminderHour(start: Boolean, hour: Int, other: Int, enabled: Boolean, change: (Int) -> Unit) {
    val label = stringResource(if (start) R.string.reminders_start else R.string.reminders_end, hour)
    val id = if (start) "start" else "end"
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = VortXTheme.type.body)
        for (step in listOf(-1, 1)) {
            val description = stringResource(if (step < 0) R.string.reminders_earlier else R.string.reminders_later, label)
            val direction = if (step < 0) "previous" else "next"
            GlassButton(onClick = {
                val next = (hour + step + 24) % 24
                change(if (next == other) (next + step + 24) % 24 else next)
            }, enabled = enabled, modifier = Modifier.testTag("reminders-$id-$direction")
                .semantics { contentDescription = description }) {
                Text(if (step < 0) "−" else "+")
            }
        }
    }
}
