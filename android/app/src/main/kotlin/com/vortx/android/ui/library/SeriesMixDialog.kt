package com.vortx.android.ui.library

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.model.MediaType
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

private fun FocusRequester.focusIfAttached() {
    try { requestFocus() } catch (_: IllegalStateException) { /* The library changed during the frame. */ }
}

@Composable
internal fun SeriesMixButton(
    owner: ContinueWatchingOwner?,
    onMixPlay: ((SeriesMixLaunch) -> Boolean)?,
    tv: Boolean = false,
) {
    if (owner == null || onMixPlay == null) return
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val repo = app.catalogRepository as? NativeCatalogRepository ?: return
    val profiles = ProfileStore.sharedOrNull() ?: return
    val manager = app.syncManager ?: return
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, null) ?: return
    val profile = profiles.activeProfile.collectAsStateWithLifecycle().value ?: return
    val access by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val accountId = seriesMixAccount(owner.principal, roster.account.id) ?: return
    if (!owner.usesEngineHistory || profile.isKids || !continueWatchingOwnerIsKnown(owner, profile.id) || roster.needsSelection ||
        roster.activeID != profile.id || !profiles.isUnrestrictedAdult(roster)) return
    val current = remember(owner, profile, access, manager, roster.account) {
        val original = access
        {
            val live = profiles.pickerRoster.value
            live != null && !live.needsSelection && live.activeID == owner.profileId && live.account == roster.account &&
                profiles.active == profile && profiles.preparedPlaybackAccess === original &&
                profiles.isUnrestrictedAdult(live) &&
                !manager.pickerFileRecoveryPaused.value && app.isPickerRosterCurrent(manager, live) &&
                repo.continueWatchingOwner() == owner
        }
    }
    if (!current()) return
    var open by remember(current) { mutableStateOf(false) }
    var returning by remember(current) { mutableStateOf(false) }
    val trigger = remember { FocusRequester() }
    val title = stringResource(R.string.series_mix_title)
    val show = { if (current()) open = true }
    if (tv) TvFilterChip(title, false, show, Modifier.focusRequester(trigger))
    else Chip(title, false, show)
    LaunchedEffect(returning) {
        if (tv && returning) {
            withFrameNanos { }
            trigger.focusIfAttached()
            returning = false
        }
    }
    if (open) key(current) {
        if (tv) TvAmbientBlocker()
        SeriesMixDialog(app, repo, owner, accountId, current, tv, onMixPlay) { open = false; returning = true }
    }
}

private sealed interface MixPage {
    data object Home : MixPage
    data class Edit(val original: SeriesMix?) : MixPage
    data class Delete(val original: SeriesMix) : MixPage
    data class Watch(val mix: SeriesMix) : MixPage
}

@Composable
private fun SeriesMixDialog(
    app: VortXApplication,
    repo: NativeCatalogRepository,
    owner: ContinueWatchingOwner,
    accountId: String,
    current: () -> Boolean,
    tv: Boolean,
    onMixPlay: (SeriesMixLaunch) -> Boolean,
    close: () -> Unit,
) {
    val store = remember { SeriesMixStore { seriesMixFile(app.noBackupFilesDir, accountId, owner.profileId) } }
    val inventory = remember { SeriesMixInventory() }
    val picker = remember {
        SeriesMixPicker(current,
            readSaved = { repo.savedSeriesForMix(owner).getOrThrow().map { MixSeries(it.id, it.name) } },
            readEpisodes = { series ->
                inventory.read(series.id, repo.liveMeta(MediaType.SERIES, series.id, null, mixOwner = owner).getOrNull())
            },
        )
    }
    val scope = rememberCoroutineScope()
    var book by remember { mutableStateOf<List<SeriesMix>?>(null) }
    var saved by remember { mutableStateOf<Map<String, MixSeries>?>(null) }
    var page by remember { mutableStateOf<MixPage>(MixPage.Home) }
    var preview by remember { mutableStateOf<MixPreview?>(null) }
    var message by remember { mutableStateOf<Int?>(null) }
    var work by remember { mutableStateOf<Job?>(null) }
    var reload by remember { mutableStateOf(0) }
    var queued by remember { mutableStateOf(false) }

    fun back() {
        work?.cancel()
        work = null
        if (page == MixPage.Home) close() else {
            preview = null
            page = MixPage.Home
            message = null
        }
    }

    // Only local bookmarks and this viewer's file are read on entry. Never infer a save from history.
    LaunchedEffect(reload) {
        try {
            val rows = store.read()
            if (!current()) return@LaunchedEffect close()
            book = rows
            repo.ctxUpdates().collectLatest {
                val visible = picker.saved()
                saved = visible
                if (preview?.let { visible[it.series.key] != it.series } == true) {
                    preview = null
                    message = R.string.series_mix_changed
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            saved = null
            message = R.string.series_mix_load_error
        }
    }

    fun runAction(action: suspend () -> Unit) {
        if (work != null || !current()) return
        message = null
        work = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                action()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (current()) message = R.string.series_mix_error else close()
            } finally {
                if (work === currentCoroutineContext()[Job]) work = null
            }
        }
        work?.start()
    }

    fun save(before: SeriesMix?, after: SeriesMix?) = runAction {
        val snapshot = checkNotNull(book)
        val changed = snapshot.replaceMix(before, after)
        if (after != null && !picker.saved().keys.containsAll(after.shows.map { it.key })) {
            message = R.string.series_mix_changed
        } else if (store.replace(snapshot, changed, current) && current()) {
            book = changed
            page = MixPage.Home
        } else {
            message = R.string.series_mix_changed
            reload++
        }
    }

    fun draw(mix: SeriesMix) = runAction {
        page = MixPage.Watch(mix)
        val previous = preview
        preview = null
        queued = false
        val pick = picker.draw(mix, previous)
        currentCoroutineContext().ensureActive()
        if (!current()) close() else {
            preview = pick
            if (pick == null) message = R.string.series_mix_none
        }
    }

    fun confirm(pick: MixPreview, gesture: (() -> Boolean)?) = runAction {
        val snapshot = checkNotNull(book)
        val matches = pick.mix in snapshot && store.read() == snapshot && picker.admits(pick) &&
            inventory.confirms(pick, repo.peekMeta(MediaType.SERIES, pick.series.id))
        currentCoroutineContext().ensureActive()
        if (!matches || !current() || preview !== pick) {
            preview = null
            message = R.string.series_mix_changed
        } else if (gesture != null) {
            val launch = SeriesMixLaunch(pick, owner, gesture, current, store, snapshot) {
                Toast.makeText(app, R.string.series_mix_progress_error, Toast.LENGTH_LONG).show()
            }
            if (onMixPlay(launch)) close()
            else message = R.string.series_mix_error
        } else {
            queued = app.playbackQueue.add(owner, pick.item())
            message = if (queued) R.string.series_mix_queued else R.string.series_mix_queue_error
        }
    }

    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val initialFocus = remember { FocusRequester() }
        val busy = work != null
        val visible = saved
        val mixes = book
        val screen = page
        LaunchedEffect(screen) {
            if (tv) {
                withFrameNanos { }
                initialFocus.focusIfAttached()
            }
        }
        Box(Modifier.fillMaxSize().background(colors.canvas).systemBarsPadding().imePadding(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 840.dp).fillMaxWidth().padding(if (tv) 32.dp else 18.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                MixActions {
                    MixAction(tv, stringResource(if (screen == MixPage.Home) R.string.series_mix_close else R.string.series_mix_back),
                        modifier = Modifier.focusRequester(initialFocus), onClick = ::back)
                    if (screen == MixPage.Home && mixes != null && visible != null) {
                        MixAction(tv, stringResource(R.string.series_mix_new), enabled = mixes.size < SeriesMix.LIMIT && visible.size >= 2) {
                            page = MixPage.Edit(null)
                        }
                    }
                }
                Text(stringResource(R.string.series_mix_title), style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                message?.let { Text(stringResource(it), style = VortXTheme.type.body,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
                if (mixes == null || visible == null) {
                    if (message == null) MixHint(R.string.series_mix_loading)
                    else MixAction(tv, stringResource(R.string.series_mix_retry)) { message = null; reload++ }
                } else key(screen) {
                    when (screen) {
                        MixPage.Home -> LazyColumn(verticalArrangement = Arrangement.spacedBy(18.dp)) {
                            item { MixHint(if (visible.size < 2) R.string.series_mix_need_shows else R.string.series_mix_help) }
                            items(mixes, key = { it.name }) { mix ->
                                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text(mix.name, style = VortXTheme.type.sectionTitle)
                                    Text(mix.shows.mapNotNull { visible[it.key]?.title }.joinToString(" • "),
                                        style = VortXTheme.type.body, maxLines = 2)
                                    val canPlay = mix.shows.count { it.key in visible } >= 2
                                    if (!canPlay) MixHint(R.string.series_mix_repair)
                                    MixActions {
                                        MixAction(tv, stringResource(if (mix.lastShow == null) R.string.series_mix_start else R.string.series_mix_next),
                                            enabled = canPlay && !busy, context = mix.name) { draw(mix) }
                                        MixAction(tv, stringResource(R.string.series_mix_edit), context = mix.name) { page = MixPage.Edit(mix) }
                                        MixAction(tv, stringResource(R.string.series_mix_delete), context = mix.name) { page = MixPage.Delete(mix) }
                                    }
                                }
                            }
                        }
                        is MixPage.Edit -> SeriesMixEditor(screen.original, mixes, visible, tv, busy) { save(screen.original, it) }
                        is MixPage.Delete -> {
                            Text(stringResource(R.string.series_mix_confirm_delete, screen.original.name), style = VortXTheme.type.body)
                            MixActions {
                                MixAction(tv, stringResource(R.string.series_mix_cancel), onClick = ::back)
                                MixAction(tv, stringResource(R.string.series_mix_delete), enabled = !busy) { save(screen.original, null) }
                            }
                        }
                        is MixPage.Watch -> LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            item { Text(screen.mix.name, style = VortXTheme.type.sectionTitle) }
                            val pick = preview
                            if (busy) item { MixHint(R.string.series_mix_loading) }
                            if (pick != null) item {
                                Text(stringResource(R.string.series_mix_preview, pick.series.title, pick.episode.point.season,
                                    pick.episode.point.number), style = VortXTheme.type.body,
                                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                            }
                            item {
                                MixActions {
                                    if (pick != null) {
                                        MixAction(tv, stringResource(R.string.series_mix_play), enabled = !busy) {
                                            confirm(pick, captureProviderGesture())
                                        }
                                        MixAction(tv, stringResource(R.string.series_mix_queue), enabled = !busy && !queued) { confirm(pick, null) }
                                    }
                                    MixAction(tv, stringResource(if (pick != null) R.string.series_mix_redraw else R.string.series_mix_retry),
                                        enabled = !busy) { draw(screen.mix) }
                                }
                            }
                            item { MixHint(R.string.series_mix_watch_help) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun MixHint(message: Int) {
    Text(stringResource(message), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
}

@Composable
internal fun MixActions(content: @Composable () -> Unit) {
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) { content() }
}

@Composable
internal fun MixAction(
    tv: Boolean, label: String, selected: Boolean = false, enabled: Boolean = true, context: String? = null,
    modifier: Modifier = Modifier, onClick: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected, onClick, modifier, stateDescription = context, enabled = enabled, dialog = true)
    else Chip(label, selected, onClick, modifier, enabled = enabled, stateDescription = context, dialog = true)
}
