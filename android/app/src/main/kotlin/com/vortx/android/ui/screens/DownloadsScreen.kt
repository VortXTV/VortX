package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import com.vortx.android.ui.components.activeDownloadLine
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.vortx.android.downloads.DownloadGroup
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadRetryAction
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadedPolicyWitness
import com.vortx.android.downloads.PeerDownload
import com.vortx.android.downloads.PeerReselection
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.openDownloadedPlayback
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.PrivatePlaybackAction
import com.vortx.android.ui.components.rememberPrivateDownloadPlayback
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.library.OfflineControls
import com.vortx.android.ui.library.OfflineTimeLabel
import com.vortx.android.ui.library.OfflineTimePlan
import com.vortx.android.ui.library.rememberOfflinePlanner
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassStrip
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/// Settings > Downloads: the device's offline downloads with per-item state (Downloading %, Queued, Paused,
/// Downloaded, Failed + error), a play-from-local action, a delete action, and the total storage used. Kotlin/Compose
/// port of the Apple `TVDownloadsView` / iOS `DownloadsView`, rendering the same folders from the same
/// [DownloadStore.groupedDownloads] derivation: each series is ONE folder holding its episodes sorted by season then
/// episode, and a movie is a standalone row.
///
/// It drives the [DownloadManager] / [DownloadStore] singletons directly, the way [MediaServersScreen] and
/// [IntegrationsScreen] drive theirs, so it needs no ViewModel.
///
/// Device-local only: a download is a physical file on ONE device plus a row in the local index. This screen never
/// syncs the list and never touches `libraryItem` documents.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DownloadsScreen(
    onBack: () -> Unit,
    onPlay: (Playable) -> Unit,
    modifier: Modifier = Modifier,
    // Opens the download QUEUE manager (reorder / pause / concurrency cap / storage), the Android port of
    // Apple's `DownloadQueueView`. Additive default keeps every existing call site unchanged.
    onManageQueue: () -> Unit = {},
    partyRoom: WatchPartyRoom? = null,
    readyOnly: Boolean = false,
    readyViewerIsCurrent: () -> Boolean = { false },
    onChooseSource: ((MetaItem) -> Unit)? = null,
) {
    val library = com.vortx.android.downloads.visibleDownloads()
    val records = library.orEmpty()
    // A local capability probe can update the index and replace the row that started it.
    // Keep this explicit launch alive for the screen, never past a viewer change or departure.
    val readyScope = rememberCoroutineScope()
    val context = LocalContext.current
    var readyLaunch by remember { mutableStateOf<Job?>(null) }
    // A previously tapped public download must not take over while private consent is on screen.
    var playGeneration by remember { mutableStateOf(0L) }
    val visit = playGeneration
    val openPublic: (Playable) -> Unit = { if (visit == playGeneration) onPlay(it) }
    val privatePlay = rememberPrivateDownloadPlayback(partyRoom, onPlay, { !readyOnly || readyViewerIsCurrent() }) {
        readyLaunch?.cancel()
        playGeneration++
    }
    val openReady: ((DownloadRecord) -> Unit)? = if (!readyOnly) null else ({ record ->
        readyLaunch?.cancel()
        val selection = captureDownloadedSelection()
        readyLaunch = readyScope.launch {
            if (selection == null || !readyViewerIsCurrent() || DownloadStore.record(record.id) != record) return@launch
            openDownloadedPlayback(context, record, selection)?.takeIf { readyViewerIsCurrent() }?.let(onPlay)
        }
    })
    val planner = rememberOfflinePlanner(records, readyOnly, readyViewerIsCurrent)
    val groups = planner.plan.groups
    val totalSize = remember(records) { DownloadStore.formattedTotalSize(records) }
    val colors = VortXTheme.colors

    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text(if (readyOnly) "Ready to watch" else "Downloads", style = VortXTheme.type.screenTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(VortXIcons.back, contentDescription = "Back")
                    }
                },
                actions = {
                    if (!readyOnly && records.isNotEmpty()) {
                        Text(
                            totalSize,
                            style = VortXTheme.type.label,
                            color = colors.textTertiary,
                            modifier = Modifier.padding(end = VortXTheme.spacing.xs),
                        )
                    }
                    // Manage queue: reorder pending downloads, pause / retry, and cap how many run at once
                    // (the DownloadQueueScreen). Always available so the concurrency + storage controls stay
                    // reachable even with an empty list.
                    if (library != null) IconButton(onClick = onManageQueue) {
                        Icon(VortXIcons.chevronUpDown, contentDescription = "Manage download queue")
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = Color.Transparent,
                    scrolledContainerColor = Color.Transparent,
                ),
                modifier = Modifier.vortxGlassStrip(),
            )
        },
    ) { padding ->
        if (library == null) {
            Text(com.vortx.android.downloads.DOWNLOADS_PROFILE_NOTICE,
                modifier = Modifier.padding(padding).padding(VortXTheme.spacing.edge), color = colors.textSecondary)
            return@Scaffold
        }
        if (readyOnly && planner.failed) {
            Box(Modifier.padding(padding).padding(VortXTheme.spacing.edge)) { OfflineControls(planner, tv = false) }
            return@Scaffold
        }
        if (readyOnly && planner.checking) {
            LinearProgressIndicator(modifier = Modifier.padding(padding).fillMaxWidth())
            return@Scaffold
        }
        if (readyOnly && planner.plan.times.isEmpty()) {
            Text(
                "No downloads are ready to watch on this device.",
                modifier = Modifier.padding(padding).padding(VortXTheme.spacing.edge),
                color = colors.textSecondary,
            )
            return@Scaffold
        }
        if (records.isEmpty()) {
            // Keep the auto-delete policy reachable even with an empty list: enabling it can EMPTY the list,
            // so hiding the toggle when empty would trap a viewer who wanted to turn it back off.
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                AutoDeleteWatchedToggle(
                    Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
                )
                EmptyDownloads(Modifier.fillMaxSize())
            }
            return@Scaffold
        }
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(padding).padding(horizontal = VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(vertical = VortXTheme.spacing.sm),
        ) {
            item(key = "download-time") { OfflineControls(planner, tv = false) }
            if (!readyOnly) item { AutoDeleteWatchedToggle() }
            item {
                // The eviction caption, always visible: Android reclaims app storage under pressure, so a saved
                // download is not guaranteed to persist. Apple shows the same warning on tvOS for the same reason.
                Text(
                    "Android can reclaim app storage when the device runs low, so a saved download may be removed " +
                        "by the system. Re-download it any time it is gone.",
                    style = VortXTheme.type.label,
                    color = colors.textTertiary,
                    modifier = Modifier.padding(bottom = VortXTheme.spacing.xs),
                )
            }
            items(groups, key = { it.id }) { group ->
                if (group.isShow) {
                    ShowFolder(group, openPublic, openReady, onChooseSource, planner.plan, privatePlay)
                } else {
                    group.records.firstOrNull()?.let { DownloadRow(it, null, openPublic, openReady, onChooseSource, planner.plan, privatePlay) }
                }
            }
        }
    }
}

/// Auto-delete watched downloads (SET-11, Apple `vortx.downloads.autoDeleteWatched`). A synced policy row.
/// The reclaim sweep is a separate port (see [DownloadManager.AUTO_DELETE_WATCHED_KEY]); this persists the
/// choice on Apple's exact key so it round-trips across devices and gates the sweep once that lands.
@Composable
private fun AutoDeleteWatchedToggle(modifier: Modifier = Modifier) {
    val context = LocalContext.current
    var enabled by remember { mutableStateOf(DownloadManager.isAutoDeleteWatchedEnabled(context)) }
    Column(modifier = modifier) {
        SettingsSection(
            title = "Storage",
            footer = "When on, a title is removed from downloads once you have finished watching it, to free space.",
        ) {
            ToggleRow(
                label = "Auto-delete watched downloads",
                detail = null,
                checked = enabled,
                onCheckedChange = {
                    enabled = it
                    DownloadManager.setAutoDeleteWatchedEnabled(context, it)
                },
            )
        }
    }
}

@Composable
private fun EmptyDownloads(modifier: Modifier) {
    val colors = VortXTheme.colors
    Column(
        modifier = modifier.padding(VortXTheme.spacing.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(
            VortXIcons.download,
            contentDescription = null,
            tint = colors.textTertiary,
            modifier = Modifier.size(44.dp),
        )
        Text("No downloads yet", style = VortXTheme.type.cardTitle, color = colors.textSecondary)
        Text(
            "Titles you save for offline viewing appear here.",
            style = VortXTheme.type.label,
            color = colors.textTertiary,
        )
    }
}

/// One show's downloads as a folder: a header (title + episode count + size) with its episodes listed underneath,
/// already sorted by season then episode. Always expanded, matching the Apple TV view: a collapsed section would hide
/// the per-episode actions behind an extra tap, and on a TV remote behind an extra focus stop.
@Composable
private fun ShowFolder(group: DownloadGroup, onPlay: (Playable) -> Unit, openReady: ((DownloadRecord) -> Unit)?,
                       onChooseSource: ((MetaItem) -> Unit)?, plan: OfflineTimePlan, privatePlay: (DownloadRecord) -> Unit) {
    val colors = VortXTheme.colors
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            modifier = Modifier.fillMaxWidth().padding(horizontal = VortXTheme.spacing.xs),
        ) {
            Icon(
                VortXIcons.library,
                contentDescription = null,
                tint = colors.accent,
                modifier = Modifier.size(26.dp),
            )
            Column(Modifier.weight(1f)) {
                Text(
                    group.title,
                    style = VortXTheme.type.cardTitle,
                    color = colors.textPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                val episodes = if (group.count == 1) "1 episode" else "${group.count} episodes"
                Text(
                    "$episodes  ·  ${DownloadStore.recordedSize(group.records)}",
                    style = VortXTheme.type.label,
                    color = colors.textTertiary,
                )
            }
        }
        Column(
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            modifier = Modifier.padding(start = VortXTheme.spacing.md),
        ) {
            group.records.forEach { record ->
                key(record.id) { DownloadRow(record, episodeTitle(record), onPlay, openReady, onChooseSource, plan, privatePlay) }
            }
        }
    }
}

/// The per-episode title inside a folder: "S1E2" (or "E2" with no season), falling back to the full display title for
/// a record with no episode numbering. The folder header already carries the show name, so repeating it per episode
/// would be noise.
private fun episodeTitle(record: DownloadRecord): String {
    val season = record.season
    val episode = record.episode
    return when {
        season != null && episode != null -> "S${season}E$episode"
        episode != null -> "E$episode"
        else -> record.displayTitle
    }
}

internal class DownloadRetryButton(val action: DownloadRetryAction, val onClick: () -> Unit)

/** Keep a non-destructive primary chip in place, including while the TV remote has focus on it. */
@Composable
internal fun rememberDownloadRetryAction(record: DownloadRecord, onChooseSource: ((MetaItem) -> Unit)?): DownloadRetryButton? {
    if (record.remoteURL == PeerDownload.MARKER) {
        if (onChooseSource == null || DownloadStore.retryAction(record) != DownloadRetryAction.CHOOSE_SOURCE) return null
        val token = PlaybackOwnerEpoch.capture() ?: return null
        val profiles = ProfileStore.sharedOrNull() ?: return null
        val access = profiles.preparedPlaybackAccess ?: return null
        val context = LocalContext.current
        val policy by produceState<DownloadedPolicyWitness?>(null, token, access) {
            value = null
            value = readyDownloadsAccess(context)
        }
        val viewer = policy ?: return null
        val admission = DownloadedPolicyWitness {
            profiles === ProfileStore.sharedOrNull() && profiles.preparedPlaybackAccess === access && viewer.isCurrent()
        }
        if (!admission.isCurrent()) return null
        return DownloadRetryButton(DownloadRetryAction.CHOOSE_SOURCE) {
            PeerReselection.open(record, token, admission)?.let(onChooseSource)
        }
    }
    if (!DownloadManager.supportsRowRetry(record)) return null
    val token = PlaybackOwnerEpoch.capture()
    return key(record, token) {
        var action by remember { mutableStateOf(DownloadRetryAction.CHECKING) }
        val scope = rememberCoroutineScope()
        suspend fun check(tapped: DownloadRetryAction?) {
            val observed = withContext(Dispatchers.IO) { DownloadStore.retryAction(record) }
            action = if (token != null && PlaybackOwnerEpoch.isCurrent(token)) {
                DownloadManager.retryFromRow(record, observed, tapped) ?: DownloadRetryAction.CHECKING
            } else {
                DownloadRetryAction.CHECK_ACCOUNT
            }
        }
        LaunchedEffect(Unit) { check(null) }
        val displayed = action
        DownloadRetryButton(displayed) {
            if (displayed != DownloadRetryAction.CHECKING && displayed == action) {
                action = DownloadRetryAction.CHECKING
                scope.launch { check(displayed) }
            }
        }
    }
}

/// One download row: a state glyph, the title + subtitle (quality / progress / error), a progress bar while active,
/// then the per-state action bar. Play for a completed row, Pause for an in-flight one, Resume for a paused or failed
/// one; Delete is always available.
@Composable
private fun DownloadRow(
    record: DownloadRecord,
    title: String?,
    onPlay: (Playable) -> Unit,
    openReady: ((DownloadRecord) -> Unit)?,
    onChooseSource: ((MetaItem) -> Unit)?,
    plan: OfflineTimePlan,
    privatePlay: (DownloadRecord) -> Unit,
) {
    val colors = VortXTheme.colors
    val retry = rememberDownloadRetryAction(record, onChooseSource)
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            modifier = Modifier.fillMaxWidth().padding(VortXTheme.spacing.sm),
        ) {
            Icon(
                stateIcon(record.state),
                contentDescription = null,
                tint = if (record.state == DownloadState.FAILED) colors.danger else colors.accent,
                modifier = Modifier.size(28.dp),
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    title ?: record.displayTitle,
                    style = VortXTheme.type.cardTitle,
                    color = colors.textPrimary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    subtitle(record),
                    style = VortXTheme.type.label,
                    color = colors.textTertiary,
                    maxLines = 3,
                    overflow = TextOverflow.Ellipsis,
                )
                OfflineTimeLabel(record, plan)
                retry?.action?.note?.let { Text(it, style = VortXTheme.type.label, color = colors.textSecondary) }
                if (record.state == DownloadState.DOWNLOADING || record.state == DownloadState.PAUSED) {
                    // An unknown total (bytesTotal == 0: every torrent loopback transfer, and any debrid link that
                    // streams without a Content-Length) renders INDETERMINATE. A determinate bar pinned at 0% would
                    // claim we know the size and are stuck, which is a different and false story.
                    if (record.bytesTotal > 0) {
                        LinearProgressIndicator(
                            progress = { record.fractionComplete.toFloat() },
                            color = colors.accent,
                            trackColor = colors.surface3,
                            modifier = Modifier.fillMaxWidth().padding(top = 2.dp),
                        )
                    } else if (record.state == DownloadState.DOWNLOADING) {
                        LinearProgressIndicator(
                            color = colors.accent,
                            trackColor = colors.surface3,
                            modifier = Modifier.fillMaxWidth().padding(top = 2.dp),
                        )
                    }
                }
            }
            if (openReady != null) {
                Chip(label = "Play", selected = false, leadingIcon = VortXIcons.playFill, onClick = { openReady(record) })
            } else {
                DownloadRowActions(record, retry, onPlay)
            }
        }
        if (record.state == DownloadState.COMPLETED && record.serverOriginal == null) {
            Box(Modifier.padding(start = VortXTheme.spacing.sm, bottom = VortXTheme.spacing.sm)) {
                PrivatePlaybackAction(tv = false, enabled = true) { privatePlay(record) }
            }
        }
        if (record.state == DownloadState.FAILED) {
            Box(Modifier.padding(start = VortXTheme.spacing.sm, bottom = VortXTheme.spacing.sm)) {
                DownloadReplacementAction(record)
            }
        }
    }
}

@Composable
private fun DownloadRowActions(record: DownloadRecord, retry: DownloadRetryButton?, onPlay: (Playable) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        when (record.state) {
            DownloadState.COMPLETED -> Chip(
                label = "Play",
                selected = false,
                leadingIcon = VortXIcons.playFill,
                onClick = play@{
                    val selection = captureDownloadedSelection() ?: return@play
                    scope.launch { openDownloadedPlayback(context, record, selection)?.let(onPlay) }
                },
            )
            DownloadState.DOWNLOADING -> Chip(
                label = "Pause",
                selected = false,
                onClick = { DownloadManager.pause(record.id) },
            )
            DownloadState.PAUSED, DownloadState.FAILED -> if (retry != null) {
                Chip(label = retry.action.label, selected = false, onClick = retry.onClick)
            }
            DownloadState.QUEUED -> Unit
        }
        Chip(
            label = "Delete",
            selected = false,
            leadingIcon = VortXIcons.delete,
            // The danger accent marks this as the destructive action, matching the Apple row's `.destructive` role.
            accent = VortXTheme.colors.danger,
            accentText = VortXTheme.colors.danger,
            onClick = { DownloadManager.cancel(record.id) },
        )
    }
}

private fun stateIcon(state: DownloadState) = when (state) {
    DownloadState.COMPLETED -> VortXIcons.playCircle
    DownloadState.FAILED -> VortXIcons.close
    DownloadState.PAUSED -> VortXIcons.arrowDownCircle
    else -> VortXIcons.download
}

@Composable
private fun subtitle(record: DownloadRecord): String {
    val parts = when (record.state) {
        DownloadState.COMPLETED -> listOfNotNull(
            record.sourceName,
            record.qualityText,
            DownloadStore.formatBytes(maxOf(record.bytesDone, record.bytesTotal)),
        )
        DownloadState.DOWNLOADING -> listOf(activeDownloadLine(record))
        DownloadState.PAUSED -> listOf(record.errorText ?: "Paused")
        DownloadState.FAILED -> listOf(record.errorText ?: "Failed")
        DownloadState.QUEUED -> listOf("Queued")
    }
    // The batch auto-retry note, when present, is appended rather than replacing the state line: the user should see
    // BOTH that the episode was retried and what it is doing now.
    return (parts + listOfNotNull(record.retryNote)).joinToString("  ·  ")
}
