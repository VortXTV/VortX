package com.vortx.android.stats

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveBackupChoice
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveViewing
import com.vortx.android.iptv.LiveViewingDirectory
import com.vortx.android.iptv.LiveViewingStations
import com.vortx.android.iptv.ViewingRange
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.GuideDialog
import com.vortx.android.ui.components.guideStationText
import com.vortx.android.ui.components.rememberLiveBoard
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.prefs.TabBarPrefs
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Never let an unavailable guide prevent this viewer from turning collection off or erasing it. */
@Composable
internal fun LiveViewingScreen(viewer: WatchStatsViewer, tv: Boolean, current: () -> Boolean) {
    val app = LocalContext.current.applicationContext as VortXApplication
    val repository = app.catalogRepository
    val owner = remember(viewer, repository) { repository.continueWatchingOwner() }
    val live = rememberLiveTVPreferences(owner)
    val memory by live.state.collectAsStateWithLifecycle()
    val original = remember(viewer, live) { memory }
    val tabs = remember(app) { TabBarPrefs(app) }
    val tabState by tabs.state.collectAsStateWithLifecycle()
    fun active() = current() && owner.usesEngineHistory && owner.profileId == viewer.profile &&
        live.historyCurrent(original) && live.layoutCurrent(original, owner) && repository.continueWatchingOwner() == owner
    if (memory.binding !== original.binding || !active()) {
        Note(stringResource(R.string.stats_unavailable))
        return
    }
    var loaded by remember { mutableStateOf(false) }
    var ledger by remember { mutableStateOf<LiveViewing?>(null) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var attempt by remember { mutableStateOf(0) }
    LaunchedEffect(attempt) {
        loaded = false
        failed = false
        ledger = readLocal { live.readViewing(original, owner) { isActive && active() } }
        loaded = true
    }
    if (!loaded) return Loading()
    val data = ledger
    val visible = original.historyEnabled && !tabState.hideLive && !tabs.state.value.hideLive
    val choices = if (!failed && visible && data?.token != null) {
        visibleStations(repository, live, original, owner) { active() && !tabs.state.value.hideLive }
    } else null
    val scope = rememberCoroutineScope()
    LiveViewingPanel(tv, data, choices, visible, busy, failed, retry = { attempt++ }, historyEnabled = original.historyEnabled) { enabled ->
        if (!busy && active() && (!enabled || !tabs.state.value.hideLive)) {
            busy = true
            scope.launch {
                val saved = readLocal {
                    live.resetViewing(original, owner, data, enabled) {
                        isActive && active() && (!enabled || !tabs.state.value.hideLive)
                    }
                } == true
                if (active()) {
                    failed = !saved
                    if (saved) attempt++
                    busy = false
                }
            }
        }
    }
}

private suspend fun <T> readLocal(block: suspend () -> T): T? = try {
    withContext(Dispatchers.IO) { block() }
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    null
}

@Composable
private fun visibleStations(
    repository: CatalogRepository, live: LiveTVPreferences, expected: LiveTVPreferences.State,
    owner: ContinueWatchingOwner, current: () -> Boolean,
): Map<String, LiveBackupChoice>? {
    val guide by LiveViewingDirectory.guides.collectAsStateWithLifecycle()
    val vm = guide.get() ?: return null
    val publication = vm.state.collectAsStateWithLifecycle().value as? UiState.Success ?: return null
    val publisher = vm.boardOwner.collectAsStateWithLifecycle().value ?: return null
    fun valid() = publisher == owner && current() && LiveViewingDirectory.existing(repository) === vm &&
        vm.isCurrentBoard(publication, publisher, expected.profileId)
    if (!valid()) return null
    val board = rememberLiveBoard(publication.data, live, expected, publisher, ::valid) ?: return null
    fun admitted() = valid() && live.liveLocks?.read(owner.accountSlot)?.rules === board.locks
    return key(vm, board, publisher) {
        var available by remember { mutableStateOf<LiveViewingStations?>(null) }
        LaunchedEffect(Unit) {
            available = readLocal {
                val (snapshot, index) = vm.localIndex(board, publication, publisher, ::admitted) ?: return@readLocal null
                LiveViewingStations(snapshot, index, ::admitted)
            }
        }
        available?.choices()?.takeIf { admitted() }
    }
}

@Composable
private fun viewingTime(ms: Long): String {
    val seconds = ms / 1_000
    return when {
        seconds >= 3_600 -> stringResource(R.string.stats_live_hours, seconds / 3_600, seconds / 60 % 60, seconds % 60)
        seconds >= 60 -> stringResource(R.string.stats_live_minutes, seconds / 60, seconds % 60)
        ms in 1..999 -> stringResource(R.string.stats_live_short)
        else -> stringResource(R.string.stats_live_seconds, seconds)
    }
}

@Composable
internal fun LiveViewingPanel(
    tv: Boolean, ledger: LiveViewing?, stations: Map<String, LiveBackupChoice>?, visible: Boolean,
    busy: Boolean, failed: Boolean, retry: () -> Unit, historyEnabled: Boolean = true, setEnabled: (Boolean) -> Unit,
) {
    val enabled = ledger?.token != null
    var confirm by remember(ledger) { mutableStateOf<Boolean?>(null) }
    var range by remember { mutableStateOf(ViewingRange.TODAY) }
    var day by remember { mutableStateOf(System.currentTimeMillis() / 86_400_000L) }
    LaunchedEffect(Unit) {
        while (isActive) {
            val now = System.currentTimeMillis()
            day = now / 86_400_000L
            delay(minOf(60_000L, 86_400_000L - now % 86_400_000L))
        }
    }
    val summary = remember(ledger, stations, range, day, visible) {
        if (visible && enabled && !stations.isNullOrEmpty()) ledger.summary(day, range, stations.keys) else null
    }
    LazyColumn(Modifier.fillMaxSize().testTag("live-time-list"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Heading(stringResource(R.string.stats_live_title)) }
        if (busy) {
            item { Loading() }
            return@LazyColumn
        }
        if (!failed && enabled && visible) {
            if (summary == null || stations == null) {
                item { ReadingBlock(tv) { Note(stringResource(R.string.stats_live_listing)) } }
            } else {
                item {
                    val labels = listOf(stringResource(R.string.stats_live_today), stringResource(R.string.stats_live_week),
                        stringResource(R.string.stats_live_month), stringResource(R.string.stats_live_all))
                    Picker(labels[range.ordinal], stringResource(R.string.stats_live_range), labels,
                        Modifier.fillMaxWidth().testTag("live-time-range")) { range = ViewingRange.entries[it] }
                }
                item { ReadingBlock(tv) {
                    Heading(stringResource(R.string.stats_live_total, viewingTime(summary.totalMs)))
                    if (summary.top.isEmpty()) Note(stringResource(R.string.stats_live_empty))
                } }
                if (summary.top.isNotEmpty()) item { Heading(stringResource(R.string.stats_live_top)) }
                items(summary.top.size) { index ->
                    val (id, elapsed) = summary.top[index]
                    val station = stations.getValue(id)
                    val channel = station.listing.channel
                    val name = guideStationText(channel)
                    val duplicate = name != channel.name || summary.top.any { (other, _) ->
                        other != id && stations.getValue(other).listing.channel.name.equals(name, ignoreCase = true)
                    }
                    val label = if (duplicate) stringResource(R.string.stats_live_station, name, station.playlist, station.position) else name
                    ReadingBlock(tv) {
                        Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}) {
                            Text(stringResource(R.string.stats_live_rank, index + 1, label), style = VortXTheme.type.cardTitle)
                            Note(viewingTime(elapsed))
                        }
                    }
                }
            }
        }
        item { ReadingBlock(tv) { Note(stringResource(R.string.stats_live_scope, LiveViewing.LIMIT)) } }
        if (!visible) item { ReadingBlock(tv) { Note(stringResource(if (historyEnabled) R.string.stats_live_hidden else R.string.stats_live_history_off)) } }
        if (visible) item { ReadingBlock(tv) { Note(stringResource(R.string.stats_live_limits)) } }
        if (ledger == null || failed) {
            item { ReadingBlock(tv) { Note(stringResource(R.string.stats_live_error)) } }
            item { Control(stringResource(R.string.stats_retry), Modifier.fillMaxWidth()) { if (!busy) retry() } }
        }
        if (enabled || ledger == null) {
            item { Control(stringResource(R.string.stats_live_off), Modifier.fillMaxWidth().testTag("live-time-off")) {
                confirm = false
            } }
            if (enabled && visible && !failed) item {
                Control(stringResource(R.string.stats_live_clear), Modifier.fillMaxWidth().testTag("live-time-clear")) {
                    confirm = true
                }
            }
        } else if (visible && !failed) item {
            Control(stringResource(R.string.stats_live_enable), Modifier.fillMaxWidth().testTag("live-time-enable")) {
                setEnabled(true)
            }
        }
    }
    confirm?.let { keep ->
        GuideDialog({ confirm = null }) {
            val focus = remember { FocusRequester() }
            val keyboard = LocalInputModeManager.current.inputMode == InputMode.Keyboard
            Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Heading(stringResource(R.string.stats_live_confirm))
                Note(stringResource(if (keep) R.string.stats_live_continue else R.string.stats_live_stop))
                Control(stringResource(R.string.stats_live_cancel), Modifier.fillMaxWidth().focusRequester(focus).testTag("live-time-cancel")) { confirm = null }
                Control(stringResource(R.string.stats_live_erase), Modifier.fillMaxWidth().testTag("live-time-confirm")) {
                    confirm = null
                    setEnabled(keep)
                }
            }
            LaunchedEffect(Unit) { if (tv || keyboard) focus.requestFocus() }
        }
    }
}
