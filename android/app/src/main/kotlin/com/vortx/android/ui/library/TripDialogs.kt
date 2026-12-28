package com.vortx.android.ui.library

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadViewer
import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.downloads.visibleDownloads
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.captionFile
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.episodes.shuffleExclusionsOrNull
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.withContext

private fun Context.unmetered(): Boolean = runCatching {
    val manager = getSystemService(ConnectivityManager::class.java) ?: return false
    val network = manager.activeNetwork ?: return false
    val caps = manager.getNetworkCapabilities(network) ?: return false
    !manager.isActiveNetworkMetered && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) &&
        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) && manager.activeNetwork == network
}.getOrDefault(false)

private class TripAccess(val owner: TripOwner, val viewer: DownloadViewer, val current: () -> Boolean)

/** Both the device library policy and the exact account mount must still admit this adult. */
@Composable
private fun tripAccess(): TripAccess? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, manager.sessionUiState.collectAsStateWithLifecycle().value)
        ?: return null
    val selection = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    if (roster.needsSelection || roster.account.id.isBlank() || roster.activeID.isBlank() ||
        profiles.active?.isKids != false || profiles.needsPicker || profiles.active?.id != roster.activeID) return null
    val revision = DebridKeys.credentialRevision.collectAsStateWithLifecycle().value
    val epoch = PlaybackOwnerEpoch.capture() ?: return null
    val access by key(roster, selection, epoch, revision) {
        produceState<TripAccess?>(null) {
            val permission = readyDownloadsAccess(app) ?: return@produceState
            val transfer = DebridKeys.currentDownloadOwner()
            val viewer = DownloadViewer.current() ?: return@produceState
            value = TripAccess(TripOwner(viewer.owner, transfer?.identity, transfer?.generation, viewer.stamp), viewer) {
                PlaybackOwnerEpoch.isCurrent(epoch) && profiles.preparedPlaybackAccess === selection &&
                    !profiles.needsPicker && profiles.active?.isKids == false && profiles.active?.id == roster.activeID &&
                    app.isPickerRosterCurrent(manager, roster) && !manager.pickerFileRecoveryPaused.value &&
                    DebridKeys.credentialRevision.value == revision && DebridKeys.currentDownloadOwner() == transfer &&
                    permission.isCurrent()
            }
        }
    }
    return access?.takeIf { it.current() }
}

private class TripConditions(
    val free: Long?, val online: Boolean, val now: Long, val records: List<DownloadRecord>,
) {
    fun current() = DownloadStore.records.value === records
}

@Composable
private fun tripConditions(refresh: Int): TripConditions? {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val state by key(lifecycle, refresh) {
        produceState<TripConditions?>(null) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                try {
                    DownloadStore.records.collectLatest { records ->
                        val free = withContext(Dispatchers.IO) {
                            runCatching {
                                val directory = DownloadStore.downloadsDirectory()
                                (if (directory.exists()) directory else directory.parentFile)?.usableSpace
                            }.getOrNull()
                        }
                        value = TripConditions(free, context.unmetered(), System.currentTimeMillis(), records)
                    }
                } finally {
                    value = null
                }
            }
        }
    }
    return state
}

private fun FocusRequester.restore() {
    try { requestFocus() } catch (_: IllegalStateException) { /* Item left the visible rail. */ }
}

@Composable
private fun TripButton(
    label: String, tv: Boolean, modifier: Modifier = Modifier, manual: () -> Boolean,
    refreshEvidence: () -> Unit = {}, navigates: Boolean = false,
    content: @Composable (TripAccess, TripConditions, () -> Unit) -> Unit,
) {
    val access = tripAccess() ?: return
    val anchor = remember { FocusRequester() }
    val initial = remember { FocusRequester() }
    var open by remember(access) { mutableStateOf(false) }
    var returning by remember(access) { mutableStateOf(false) }
    val show = { if (access.current() && manual()) open = true }
    if (tv) TvFilterChip(label, false, show, modifier.focusRequester(anchor))
    else Chip(label, false, show, modifier.focusRequester(anchor))
    LaunchedEffect(returning) {
        if (returning) {
            withFrameNanos { }
            anchor.restore()
            returning = false
        }
    }
    if (!open) return
    if (tv) TvAmbientBlocker()
    val close = { open = false; returning = true }
    var refresh by remember { mutableStateOf(0) }
    val conditions = tripConditions(refresh)
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Box(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding(),
            contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 840.dp).fillMaxWidth().padding(if (tv) 30.dp else 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                MixActions {
                    MixAction(tv, stringResource(R.string.trip_close), modifier = Modifier.focusRequester(initial), onClick = close)
                    MixAction(tv, stringResource(R.string.trip_refresh)) {
                        if (access.current()) { refreshEvidence(); refresh++ }
                    }
                }
                Text(label, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                if (conditions == null) MixHint(R.string.trip_checking)
                else if (access.current()) content(access, conditions) {
                    if (navigates) open = false else close()
                }
            }
        }
        LaunchedEffect(Unit) {
            if (tv) { withFrameNanos { }; initial.restore() }
        }
    }
}

@Composable
private fun tripInventory(planner: OfflinePlanner, access: TripAccess, conditions: TripConditions): TripInventory {
    return remember(planner.records, planner.plan.times, planner.sizes, access, conditions) {
        TripInventory.build(DownloadStore.groupedDownloads(planner.records).flatMap { it.records },
            planner.plan.times, access.owner, conditions.free.takeIf { conditions.current() },
            conditions.records, planner.sizes)
    }
}

@Composable
private fun duration(minutes: Long) = stringResource(R.string.trip_duration, minutes / 60, minutes % 60)

@Composable
private fun TripTotal(time: TripTime, title: Int) {
    Text(stringResource(title, duration(time.runtimeMinutes), time.remainingMinutes, time.untimed),
        style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
internal fun TripPlannerButton(planner: OfflinePlanner, tv: Boolean) {
    if (planner.trip != null) {
        MixHint(R.string.trip_showing)
        MixAction(tv, stringResource(R.string.trip_clear)) { planner.applyTrip(null) }
    }
    val epoch = PlaybackOwnerEpoch.capture()
    val revision = DebridKeys.credentialRevision.collectAsStateWithLifecycle().value
    var budget by remember(epoch, revision, planner.trip) { mutableStateOf(planner.trip?.budget ?: TripBudget.Minutes(120)) }
    var reviewed by remember(epoch, revision, planner.trip) { mutableStateOf(planner.trip?.reviewed.orEmpty()) }
    var omitted by remember(epoch, revision, planner.trip) { mutableStateOf(planner.trip?.omitted.orEmpty()) }
    TripButton(stringResource(R.string.trip_plan), tv, manual = planner.current,
        refreshEvidence = planner.retry) { access, conditions, close ->
        if (planner.checking || planner.failed) {
            MixHint(if (planner.failed) R.string.trip_unavailable else R.string.trip_checking)
            return@TripButton
        }
        val inventory = tripInventory(planner, access, conditions)
        val plan = remember(inventory, budget, reviewed, omitted) { inventory.plan(budget, reviewed, omitted) }
        val selected = remember(plan) { plan.selected.mapTo(hashSetOf()) { it.id } }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(14.dp)) {
            item {
                TripTotal(inventory.readyTime, R.string.trip_ready_total)
                MixHint(R.string.trip_explain)
            }
            item {
                Text(stringResource(R.string.trip_time), style = VortXTheme.type.cardTitle)
                MixActions {
                    for (count in listOf(30, 60, 90, 120, 180, 240, 360, 480, 720)) {
                        val choice = TripBudget.Minutes(count)
                        MixAction(tv, duration(count.toLong()), budget == choice) { budget = choice }
                    }
                }
            }
            item {
                Text(stringResource(R.string.trip_size), style = VortXTheme.type.cardTitle)
                MixActions {
                    for (count in TripRule.budgets) {
                        val choice = TripBudget.Gigabytes(count)
                        MixAction(tv, stringResource(R.string.trip_gb, count), budget == choice) { budget = choice }
                    }
                }
            }
            item {
                Text(stringResource(R.string.trip_summary, plan.selected.size, plan.pending,
                    plan.bytes?.let(DownloadStore::formatBytes) ?: stringResource(R.string.trip_unknown_size), plan.unknown),
                    style = VortXTheme.type.cardTitle, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                TripTotal(plan.time, R.string.trip_total)
                if (plan.selected.any { !it.pending }) {
                    MixAction(tv, stringResource(R.string.trip_show)) {
                        if (access.current() && planner.current() && conditions.current()) {
                            planner.applyTrip(TripFilter(plan, budget, reviewed, omitted))
                            close()
                        }
                    }
                }
                if (inventory.available == null && inventory.entries.any { it.pending }) MixHint(R.string.trip_space)
                if (inventory.entries.isEmpty()) MixHint(R.string.trip_none)
            }
            items(inventory.entries, key = { it.id }) { entry ->
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    val title = entry.title.takeIf { OfflineSource.safeName(it) } ?: stringResource(R.string.offline_fallback)
                    Text(title, style = VortXTheme.type.cardTitle)
                    Text(listOf(stringResource(if (entry.pending) R.string.trip_pending else R.string.trip_ready),
                        entry.bytes?.let(DownloadStore::formatBytes) ?: stringResource(R.string.trip_unknown_size),
                        entry.time?.let { stringResource(R.string.trip_left, it.minutes) } ?: stringResource(R.string.trip_unknown_time),
                        stringResource(if (entry.id in selected) R.string.trip_in else R.string.trip_out)).joinToString(" · "),
                        style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
                    val included = if (entry.pending) entry.review in reviewed else entry.id !in omitted
                    val action = when {
                        entry.pending && !included -> R.string.trip_review_pending
                        included -> R.string.trip_exclude
                        else -> R.string.trip_include
                    }
                    MixAction(tv, stringResource(action), entry.id in selected, context = title) {
                        if (!access.current() || !planner.current()) return@MixAction
                        if (entry.pending) reviewed = if (included) reviewed - entry.review else reviewed + entry.review
                        else omitted = if (included) omitted + entry.id else omitted - entry.id
                    }
                }
            }
            if (tv && !planner.readyOnly) item { TripDeletion(access, tv = true) }
        }
    }
}

@Composable
internal fun TripDeletionSettings(modifier: Modifier = Modifier) {
    val access = tripAccess() ?: return
    Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        TripDeletion(access, tv = false)
    }
}

@Composable
private fun TripDeletion(access: TripAccess, tv: Boolean) {
    val context = LocalContext.current
    var enabled by remember(access) { mutableStateOf(DownloadManager.isAutoDeleteWatchedEnabled(context)) }
    var confirming by remember(access) { mutableStateOf(false) }
    fun set(value: Boolean) {
        if (!access.current()) return
        DownloadManager.setAutoDeleteWatchedEnabled(context, value, access.viewer)
        enabled = DownloadManager.isAutoDeleteWatchedEnabled(context)
        confirming = false
    }
    MixHint(R.string.trip_delete_help)
    MixActions {
        if (!confirming) {
            MixAction(tv, stringResource(if (enabled) R.string.trip_stop_delete else R.string.trip_start_delete), enabled) {
                if (enabled) set(false) else confirming = true
            }
        } else {
            MixAction(tv, stringResource(R.string.trip_cancel)) { confirming = false }
            MixAction(tv, stringResource(R.string.trip_confirm_delete)) { set(true) }
        }
    }
}

@Composable
internal fun TripDetailButton(
    vm: DetailViewModel, detail: MetaDetail, collection: CollectionClient.MovieCollection?, filters: EpisodeChoiceSnapshot?,
    room: WatchPartyRoom?, tv: Boolean, manual: () -> Boolean, openRelated: (MetaItem) -> Unit, showSources: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val phase = room?.session?.state?.collectAsStateWithLifecycle()?.value?.phase
    val series = detail.type == MediaType.SERIES
    fun current() = vm.canReviewDownloads(detail) && room?.session?.state?.value?.phase.let {
        it != Phase.CONNECTING && it != Phase.CONNECTED
    } && (!series || filters?.current?.invoke() == true)
    if (phase == Phase.CONNECTED || phase == Phase.CONNECTING || !current()) return
    val guide = detail.filmGuide?.forRoute(vm.routeId)
    val title = when {
        series -> R.string.trip_episodes
        guide != null || collection?.postPlayOrigin == detail.id -> R.string.trip_collection
        else -> R.string.trip_movie
    }
    val context = LocalContext.current
    TripButton(stringResource(title), tv, modifier, manual = { current() && manual() }, navigates = true) { access, conditions, leave ->
        val rows = visibleDownloads()
        if (rows == null) {
            MixHint(R.string.trip_checking)
            return@TripButton
        }
        val planner = rememberOfflinePlanner(rows)
        val inventory = tripInventory(planner, access, conditions)
        val excluded = if (series) filters.shuffleExclusionsOrNull() else emptySet()
        if (planner.failed || planner.checking || excluded == null) {
            MixHint(if (planner.failed || filters?.shuffleReady == false) R.string.trip_unavailable else R.string.trip_checking)
            if (planner.failed) MixAction(tv, stringResource(R.string.trip_refresh), onClick = planner.retry)
            return@TripButton
        }
        val latestCurrent by rememberUpdatedState(::current)
        val editor = remember(access, detail.id) {
            val file = captionFile(context)
            val key = tripRuleKey(access.viewer, detail.id.takeIf { series })
            TripRuleEditor({ access.current() && latestCurrent() }, { file.getString(key, null) }, { raw ->
                file.edit().apply { if (raw == TripRule().encode()) remove(key) else putString(key, raw) }.apply()
            })
        }
        var rule by remember(editor) { mutableStateOf(editor.load()) }
        var changed by remember { mutableStateOf(false) }
        val targets = remember(detail, inventory, excluded, rows, rule, conditions, collection) {
            if (series) tripEpisodes(detail, excluded, rows, inventory, rule, conditions.now)
            else tripMovies(detail, guide, collection, rows, inventory, conditions.now)
        }
        val selected = vm.selectedEpisodeId.collectAsStateWithLifecycle().value
        val shown = vm.streams.collectAsStateWithLifecycle().value
        val currentMovie = guide?.current?.imdb ?: collection?.currentPartId
        val selectedRow = targets.firstOrNull {
            if (series) it.episode?.id == selected else it.movie?.id == currentMovie
        }
        val previous = if (series) rows.filter {
            it.type == "series" && it.contentId == detail.id && it.id in inventory.byId &&
                it.tripViewer == access.owner.stamp && it.videoId != selected
        }.maxByOrNull { it.addedAt } else null
        val hint = remember(shown, selected, rule, conditions, inventory, selectedRow, detail) {
            if (!tripMaySuggest(detail, vm.routeId, selectedRow, currentMovie != null, rows)) null
            else tripSource(vm.tripRows(detail, selected, shown), rule, previous?.tripRelease, inventory.available,
                if (series) selectedRow?.remainingBytes else rule.gigabytes * TRIP_GB, conditions.online,
                previous?.qualityText?.let { StreamRanking.knownResolution(it.lowercase()) } ?: 0,
                previous?.sourceName, episode = selectedRow?.episode, installation = vm::tripInstallation)
        }
        fun save(next: TripRule) {
            if (editor.save(rule, next)) { rule = next; changed = false } else changed = true
        }
        fun admit() = access.current() && current() && conditions.current() && conditions.online && context.unmetered() &&
            inventory.available?.let { it > 0 } == true && manual() && access.current() && current()
        LazyColumn(verticalArrangement = Arrangement.spacedBy(14.dp)) {
            item {
                MixHint(R.string.trip_manual)
                if (series) MixHint(R.string.trip_keep_help)
                if (changed) MixHint(R.string.trip_changed)
            }
            if (series) item {
                Text(stringResource(R.string.trip_keep), style = VortXTheme.type.cardTitle)
                MixActions {
                    for (value in TripRule.counts) {
                        val label = if (value == 0) stringResource(R.string.trip_all) else stringResource(R.string.trip_next, value)
                        MixAction(tv, label, rule.keep == value) { save(rule.copy(keep = value)) }
                    }
                }
            }
            item {
                Text(stringResource(R.string.trip_quality), style = VortXTheme.type.cardTitle)
                MixActions {
                    for (height in TripRule.qualities) {
                        val label = if (height == 0) stringResource(R.string.trip_any) else stringResource(R.string.trip_floor, height)
                        MixAction(tv, label, rule.quality == height) { save(rule.copy(quality = height)) }
                    }
                }
                MixHint(R.string.trip_quality_help)
            }
            item {
                Text(stringResource(if (series) R.string.trip_keep_budget else R.string.trip_file_budget),
                    style = VortXTheme.type.cardTitle)
                MixActions {
                    for (count in TripRule.budgets) MixAction(tv, stringResource(R.string.trip_gb, count), rule.gigabytes == count) {
                        save(rule.copy(gigabytes = count))
                    }
                }
                if (!conditions.online) MixHint(R.string.trip_unmetered)
                if (inventory.available == null || inventory.available == 0L) MixHint(R.string.trip_space)
                else Text(stringResource(R.string.trip_free, DownloadStore.formatBytes(inventory.available)),
                    style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
                if (series && targets.isNotEmpty() && (targets.first().remainingBytes ?: 0L) == 0L) MixHint(R.string.trip_full)
            }
            item {
                val active = if (series) selectedRow?.episode?.let { stringResource(R.string.whole_episode_number, it.season, it.episode) }
                    else detail.name
                if (active != null) Text(active, style = VortXTheme.type.cardTitle)
                if (hint != null) {
                    val provider = hint.addon.takeIf { it.matches(Regex("""[\p{L}\p{N} ._+-]{1,56}""")) }
                        ?: stringResource(R.string.trip_source)
                    Text(stringResource(R.string.trip_hint, provider, StreamRanking.qualityLabel(hint),
                        DownloadStore.formatBytes(requireNotNull(hint.videoSize))), style = VortXTheme.type.body)
                    MixHint(R.string.trip_hint_help)
                    MixAction(tv, stringResource(R.string.trip_sources)) {
                        if (admit() && vm.tripRows(detail, selected, shown).any { it === hint }) {
                            leave()
                            showSources()
                        } else changed = true
                    }
                } else if (active != null && conditions.online) MixHint(R.string.trip_no_hint)
                if (series && targets.isEmpty()) MixHint(R.string.trip_finished)
                if (!series && targets.isNotEmpty() && guide == null) MixHint(R.string.trip_movie_ids)
            }
            items(targets, key = { it.episode?.id ?: requireNotNull(it.movie).id }) { target ->
                val label = target.episode?.let { stringResource(R.string.whole_episode_number, it.season, it.episode) }
                    ?: requireNotNull(target.movie).name
                val state = stringResource(when (target.state) {
                    TripState.READY -> R.string.trip_ready
                    TripState.PENDING -> R.string.trip_pending
                    TripState.WATCHED -> R.string.trip_watched
                    TripState.CHECK_DOWNLOADS -> R.string.trip_check_downloads
                    TripState.UNRELEASED -> R.string.trip_unreleased
                    TripState.REVIEW -> R.string.trip_review
                })
                val enabled = target.state == TripState.REVIEW && conditions.online &&
                    (inventory.available ?: 0L) > 0 && (!series || (target.remainingBytes ?: 0L) > 0)
                var focused by remember { mutableStateOf(false) }
                val row = if (tv && !enabled) Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
                    .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.textPrimary) else Modifier)
                    .focusable().padding(8.dp) else Modifier
                Column(row, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(label, style = VortXTheme.type.cardTitle)
                    Text(listOfNotNull(state, target.size?.let(DownloadStore::formatBytes)).joinToString(" · "),
                        style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
                    if (target.state == TripState.REVIEW) {
                        val same = target == selectedRow
                        val action = if (!series && !same) R.string.trip_open_film else R.string.trip_sources
                        MixAction(tv, stringResource(action), context = label, enabled = enabled) {
                            if (!admit()) { changed = true; return@MixAction }
                            leave()
                            when {
                                same -> showSources()
                                target.episode != null -> vm.showEpisodeSources(target.episode.id)
                                target.movie != null -> openRelated(target.movie)
                            }
                        }
                    }
                }
            }
        }
    }
}
