package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.player.queue.PlaybackQueueState
import com.vortx.android.player.queue.PlaybackQueueStore
import com.vortx.android.playlists.PlaylistEntryAction
import com.vortx.android.playlists.SavedPlaylistCatalog
import com.vortx.android.playlists.SavedPlaylistDetail
import com.vortx.android.playlists.SavedPlaylistDraftCatalog
import com.vortx.android.playlists.SavedPlaylistDraftHandle
import com.vortx.android.playlists.SavedPlaylistDraftSummary
import com.vortx.android.playlists.SavedPlaylistDraftView
import com.vortx.android.playlists.SavedPlaylistEntryView
import com.vortx.android.playlists.SavedPlaylistHandle
import com.vortx.android.playlists.SavedPlaylistImportResult
import com.vortx.android.playlists.SavedPlaylistStatus
import com.vortx.android.playlists.SavedPlaylistStore
import com.vortx.android.playlists.SavedPlaylistSummary
import com.vortx.android.playlists.SavedPlaylistWriteResult
import com.vortx.android.playlists.edited
import com.vortx.android.ui.episodes.episodeBookChanges
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Owner-bound profile playlist library. Gateway-backed projections are always queried off the UI thread. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun SavedPlaylistScreen(
    store: SavedPlaylistStore,
    queue: PlaybackQueueStore,
    owner: ContinueWatchingOwner,
    ownerIsCurrent: Boolean,
    visibleQueue: PlaybackQueueState?,
    policyEpoch: Long,
    onOpenQueue: () -> Unit,
    onBack: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val ownerCurrentState by rememberUpdatedState(ownerIsCurrent)
    val changes by store.changes.collectAsStateWithLifecycle()
    val queueState by queue.state.collectAsStateWithLifecycle()
    val episodeRevision by episodeBookChanges.collectAsStateWithLifecycle()
    val queueReady = ownerIsCurrent && queueState.ready && queueState.owner == owner
    val localOrder = queueReady && queueState.order.active
    val canSaveQueue = queueReady && !localOrder && visibleQueue?.let {
        it.ready && it.owner == owner && it.revision == queueState.revision &&
            it.order.epoch == queueState.order.epoch && it.entries == queueState.entries
    } == true
    val nextAdded = stringResource(R.string.playlist_next_added)
    val entryUnavailable = stringResource(R.string.playlist_entry_unavailable)
    var saving by remember(owner, store) { mutableStateOf(false) }
    var adding by remember(owner, store) { mutableStateOf(false) }
    var catalog by remember(owner, store) { mutableStateOf<SavedPlaylistCatalog?>(null) }
    var drafts by remember(owner, store) { mutableStateOf<SavedPlaylistDraftCatalog?>(null) }
    var loadError by remember(owner, store) { mutableStateOf<String?>(null) }
    var selectedHandle by remember(owner, store) { mutableStateOf<SavedPlaylistHandle?>(null) }
    var selectedDetail by remember(owner, store, policyEpoch, episodeRevision) { mutableStateOf<SavedPlaylistDetail?>(null) }
    var selectedDraftHandle by remember(owner, store) { mutableStateOf<SavedPlaylistDraftHandle?>(null) }
    var selectedDraft by remember(owner, store, policyEpoch, episodeRevision) { mutableStateOf<SavedPlaylistDraftView?>(null) }
    var draftViewGeneration by remember(owner, store) { mutableStateOf(0L) }
    var newName by remember(owner, store) { mutableStateOf("") }
    var editedName by remember(owner, store) { mutableStateOf("") }
    var deleteConfirmationTarget by remember(owner, store) { mutableStateOf<SavedPlaylistDetail.Supported?>(null) }
    var replaceConfirmationTarget by remember(owner, store) { mutableStateOf<SavedPlaylistDetail.Supported?>(null) }
    var statusMessage by remember(owner, store) { mutableStateOf<String?>(null) }

    LaunchedEffect(store, owner) { store.requestReload() }
    var preview by remember(owner, store, selectedDetail?.handle) { mutableStateOf<List<SavedPlaylistEntryView>?>(null) }
    LaunchedEffect(store, owner, ownerIsCurrent, changes, policyEpoch, episodeRevision, selectedHandle, selectedDraftHandle) {
        if (!ownerIsCurrent) return@LaunchedEffect
        val snapshot = withContext(Dispatchers.IO) {
            Triple(store.catalog(owner), store.drafts(owner), store.loadError(owner))
        }
        if (ownerCurrentState) {
            catalog = snapshot.first
            drafts = snapshot.second
            loadError = snapshot.third
        }
        val handle = selectedHandle
        selectedDetail = if (ownerCurrentState && handle != null) {
            withContext(Dispatchers.IO) { store.detail(owner, handle) }
        } else null
        val draftHandle = selectedDraftHandle
        selectedDraft = if (ownerCurrentState && draftHandle != null) {
            withContext(Dispatchers.IO) { store.draft(owner, draftHandle) }
        } else null
    }

    fun statusText(status: SavedPlaylistStatus): String = when (status) {
        SavedPlaylistStatus.CloudUnknown -> "Cloud status unknown"
        SavedPlaylistStatus.LocalPending -> "Waiting for account sync"
        is SavedPlaylistStatus.CloudSaved -> "Saved to cloud"
    }

    fun writeResultText(result: SavedPlaylistWriteResult): String = when (result) {
        is SavedPlaylistWriteResult.Accepted -> when (result.status) {
            SavedPlaylistStatus.CloudUnknown -> "Saved on this profile. Cloud acceptance is unknown."
            SavedPlaylistStatus.LocalPending -> "Saved on this profile. Waiting for account sync."
            is SavedPlaylistStatus.CloudSaved -> "Saved and accepted by account sync."
        }
        SavedPlaylistWriteResult.DraftRetained -> "The change could not be confirmed. Your edit remains in unresolved edits."
        SavedPlaylistWriteResult.Superseded -> "The profile changed before the edit completed. Reopen Saved playlists to continue."
    }

    fun backFromDetail() {
        draftViewGeneration = Math.incrementExact(draftViewGeneration)
        selectedHandle = null
        selectedDetail = null
        selectedDraftHandle = null
        selectedDraft = null
    }

    fun commit(intent: SavedPlaylistStore.WriteIntent) {
        if (saving || adding || !ownerCurrentState) return
        val target = selectedHandle
        saving = true
        scope.launch {
            try {
                val result = store.commit(intent)
                if (ownerCurrentState && target == selectedHandle) {
                    statusMessage = writeResultText(result)
                    if (target != null && result !is SavedPlaylistWriteResult.Superseded) backFromDetail()
                    else if (result is SavedPlaylistWriteResult.Superseded) preview = null
                }
            } finally {
                saving = false
            }
        }
    }

    fun commitCaptured(intent: SavedPlaylistStore.WriteIntent?, failureMessage: String) {
        if (!ownerCurrentState) return
        if (intent == null) statusMessage = failureMessage else commit(intent)
    }

    fun importToQueue(handle: SavedPlaylistHandle, nextID: String? = null) {
        if (!ownerCurrentState || adding || saving || selectedHandle != handle || preview != null) return
        val intent = if (nextID == null) store.captureImport(owner, handle)
            else store.capturePlayNext(owner, handle, nextID)
        if (intent == null) {
            statusMessage = "This playlist cannot be added to the current queue. Nothing changed."
            return
        }
        adding = true
        scope.launch {
            try {
                val result = store.importIntoQueue(intent)
                if (ownerCurrentState && selectedHandle == handle) statusMessage = when (result) {
                    SavedPlaylistImportResult.LOCAL_QUEUE_WRITE_ADMITTED -> if (nextID != null) nextAdded
                        else "Added to your playback queue. Playback did not start."
                    SavedPlaylistImportResult.REJECTED -> "The queue could not accept every title. Nothing was added."
                    SavedPlaylistImportResult.SUPERSEDED -> "The profile or queue changed. Nothing was added."
                }
            } finally {
                adding = false
            }
        }
    }

    BackHandler(enabled = true) {
        when {
            deleteConfirmationTarget != null -> deleteConfirmationTarget = null
            replaceConfirmationTarget != null -> replaceConfirmationTarget = null
            preview != null -> preview = null
            selectedHandle != null || selectedDraftHandle != null -> backFromDetail()
            else -> onBack()
        }
    }

    Scaffold(
        modifier = Modifier.fillMaxSize(),
        topBar = {
            TopAppBar(
                title = {
                    Text(when {
                        !ownerIsCurrent -> "Saved playlists"
                        selectedDetail is SavedPlaylistDetail.Supported -> (selectedDetail as SavedPlaylistDetail.Supported).name
                        selectedDetail is SavedPlaylistDetail.ReadOnlyFuture -> "Newer playlist"
                        selectedDraft != null -> selectedDraft?.name ?: "Unresolved edit"
                        else -> "Saved playlists"
                    })
                },
                navigationIcon = {
                    IconButton(onClick = {
                        if (preview != null) preview = null
                        else if (selectedHandle != null || selectedDraftHandle != null) backFromDetail() else onBack()
                    }) { NavigationBackIcon(contentDescription = "Back") }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Transparent),
            )
        },
        bottomBar = {
            if (ownerIsCurrent && preview != null) {
                val rows = requireNotNull(preview)
                val detail = selectedDetail as? SavedPlaylistDetail.Supported
                Column(Modifier.fillMaxWidth().padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm)) {
                    Text(stringResource(if (rows.isEmpty()) R.string.playlist_clear_hint else R.string.playlist_save_hint),
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                        GlassButton(enabled = !saving && detail != null, onClick = {
                            if (detail != null && selectedHandle == detail.handle && preview === rows) {
                                val intent = store.captureEntryOrder(owner, detail.handle, rows.map { it.entryID })
                                if (intent == null) preview = null
                                commitCaptured(intent, entryUnavailable)
                            }
                        }) { Text(stringResource(R.string.playlist_save_edits)) }
                        TextButton(enabled = !saving, onClick = { preview = null }) {
                            Text(stringResource(R.string.playlist_cancel_edits))
                        }
                    }
                }
            } else if (ownerIsCurrent) {
                statusMessage?.let { message ->
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(
                            horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm,
                        ),
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                    ) {
                        Text(message, color = VortXTheme.colors.textSecondary,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        TextButton(onClick = { statusMessage = null }) { Text("Dismiss message") }
                    }
                }
            }
        },
    ) { padding ->
        if (!ownerIsCurrent) {
            Column(Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge)) {
                Text("This profile is no longer active. Its playlists are hidden until you open them again.")
            }
            return@Scaffold
        }

        val detail = selectedDetail
        val draft = selectedDraft
        when {
            detail is SavedPlaylistDetail.Supported -> SupportedPlaylistDetail(
                detail = detail,
                scaffoldPadding = padding,
                editedName = editedName,
                onNameChange = { editedName = it },
                statusText = ::statusText,
                onRename = { commitCaptured(store.captureRename(owner, detail.handle, editedName), "Enter a valid playlist name. Nothing changed.") },
                onReplace = { replaceConfirmationTarget = detail },
                onDelete = { deleteConfirmationTarget = detail },
                onImport = { importToQueue(detail.handle) },
                onPlayNext = { id -> importToQueue(detail.handle, id) },
                preview = preview,
                onEdit = { id, action ->
                    if (ownerCurrentState && selectedHandle == detail.handle && !adding && !saving) {
                        statusMessage = null
                        preview = (preview ?: detail.entries).edited(id, action).takeUnless { it == detail.entries }
                    }
                },
                onOpenQueue = onOpenQueue,
                localOrder = localOrder,
                busy = adding || saving,
                canReplace = canSaveQueue,
                queueReady = queueReady && !adding && !saving,
            )
            detail is SavedPlaylistDetail.ReadOnlyFuture -> Column(
                Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                Text("This playlist was saved by a newer version. It is preserved and cannot be edited here.")
                Text(statusText(detail.status), color = VortXTheme.colors.textSecondary)
            }
            draft != null -> DraftDetail(
                draft = draft,
                scaffoldPadding = padding,
                onReload = {
                    store.requestReload()
                    statusMessage = "Saved playlists reloaded. Your unresolved edit was kept."
                },
                onSaveCopy = {
                    val copyHandle = draft.copyHandle
                    commitCaptured(copyHandle?.let { store.captureDraftAsCopy(owner, it) },
                        "This edit cannot be copied in the current profile.")
                },
                onDiscard = {
                    val capturedOwner = owner
                    val capturedHandle = draft.handle
                    val capturedViewGeneration = draftViewGeneration
                    scope.launch {
                        val discarded = withContext(Dispatchers.IO) {
                            store.discardDraft(capturedOwner, capturedHandle)
                        }
                        if (ownerCurrentState && owner == capturedOwner && selectedDraftHandle == capturedHandle &&
                            draftViewGeneration == capturedViewGeneration
                        ) {
                            if (discarded) {
                                selectedDraftHandle = null
                                selectedDraft = null
                                statusMessage = "The unresolved edit was discarded. Saved playlist data was not changed."
                            } else {
                                statusMessage = "This edit could not be discarded while it is being saved or its original profile is unavailable."
                            }
                        }
                    }
                },
            )
            selectedHandle != null || selectedDraftHandle != null -> Column(
                Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                Text("This item is no longer available for the selected profile.")
            }
            catalog != null -> {
                val renderedCatalog = requireNotNull(catalog)
                PlaylistLibrary(
                catalog = renderedCatalog,
                drafts = drafts,
                scaffoldPadding = padding,
                newName = newName,
                onNameChange = { newName = it },
                queueReady = canSaveQueue && !adding && !saving,
                localOrder = localOrder,
                onOpenQueue = onOpenQueue,
                queueCount = visibleQueue?.entries?.size?.takeIf { canSaveQueue },
                loadError = loadError,
                statusText = ::statusText,
                onRefresh = { store.requestReload() },
                onSaveQueue = {
                    if (ownerCurrentState && canSaveQueue && queue.state.value === queueState) {
                        commitCaptured(store.captureCreateFromQueue(owner, renderedCatalog.creationHandle, newName),
                            "The queue could not be saved as a playlist. Nothing changed.")
                    }
                },
                onOpen = { summary ->
                    draftViewGeneration = Math.incrementExact(draftViewGeneration)
                    selectedHandle = summary.handle
                    editedName = summary.name
                    selectedDetail = null
                    statusMessage = null
                },
                onOpenDraft = { summary ->
                    draftViewGeneration = Math.incrementExact(draftViewGeneration)
                    selectedDraftHandle = summary.handle
                    selectedDraft = null
                    statusMessage = null
                },
                )
            }
            loadError != null -> Column(
                Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                Text(loadError ?: "Saved playlists are unavailable.")
                GlassButton(onClick = { store.requestReload() }) { Text("Try again") }
            }
            else -> Column(
                Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                CircularProgressIndicator()
                Text("Loading saved playlists…")
            }
        }
    }

    deleteConfirmationTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { deleteConfirmationTarget = null },
            title = { Text("Delete playlist?") },
            text = { Text("This removes the playlist from the selected profile when the change is accepted. Your queue and playback will not change.") },
            confirmButton = {
                TextButton(onClick = {
                    deleteConfirmationTarget = null
                    commitCaptured(store.captureDelete(owner, target.handle), "The playlist could not be deleted. Nothing changed.")
                }) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { deleteConfirmationTarget = null }) { Text("Cancel") } },
        )
    }
    replaceConfirmationTarget?.let { target ->
        val renderedQueue = queueState
        val count = visibleQueue?.entries?.size ?: 0
        AlertDialog(
            onDismissRequest = { replaceConfirmationTarget = null },
            title = { Text("Replace playlist from queue?") },
            text = { Text(when {
                !canSaveQueue -> "The queue has changed. Review it before replacing this playlist."
                count == 0 -> "The queue is empty. Replacing will clear every title from this playlist."
                else -> "This will replace the playlist with $count upcoming titles in queue order."
            }) },
            confirmButton = {
                TextButton(enabled = canSaveQueue && !adding && !saving, onClick = {
                    replaceConfirmationTarget = null
                    if (!ownerCurrentState || queue.state.value !== renderedQueue) return@TextButton
                    commitCaptured(store.captureReplaceFromQueue(owner, target.handle), "The queue could not replace this playlist. Nothing changed.")
                }) { Text("Replace") }
            },
            dismissButton = { TextButton(onClick = { replaceConfirmationTarget = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun PlaylistLibrary(
    catalog: SavedPlaylistCatalog,
    drafts: SavedPlaylistDraftCatalog?,
    scaffoldPadding: PaddingValues,
    newName: String,
    onNameChange: (String) -> Unit,
    queueReady: Boolean,
    localOrder: Boolean,
    onOpenQueue: () -> Unit,
    queueCount: Int?,
    loadError: String?,
    statusText: (SavedPlaylistStatus) -> String,
    onRefresh: () -> Unit,
    onSaveQueue: () -> Unit,
    onOpen: (SavedPlaylistSummary) -> Unit,
    onOpenDraft: (SavedPlaylistDraftSummary) -> Unit,
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(scaffoldPadding),
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Text("Playlists are saved for this profile. They contain catalog titles only.")
                OutlinedTextField(value = newName, onValueChange = onNameChange,
                    label = { Text("Playlist name") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                GlassButton(onClick = onSaveQueue, enabled = queueReady && !newName.isBlank()) {
                    Text(if (queueCount == null) "Save current queue" else "Save current queue ($queueCount titles)")
                }
                if (localOrder) {
                    Text("Turn off shuffle and repeat to save the remaining queue in its original order.")
                    TextButton(onClick = onOpenQueue) { Text("Open queue") }
                }
                Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    TextButton(onClick = onRefresh) { Text("Refresh") }
                    if (loadError != null) Text(loadError, color = VortXTheme.colors.textSecondary)
                }
            }
        }
        if (catalog.playlists.isEmpty()) item { Text("No saved playlists yet.", color = VortXTheme.colors.textSecondary) }
        items(catalog.playlists, key = { it.handle.field }) { summary ->
            Column(
                modifier = Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = "Open saved playlist") { onOpen(summary) }.padding(vertical = VortXTheme.spacing.sm),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            ) {
                Text(summary.name, style = VortXTheme.type.cardTitle)
                Text(summary.entryCount?.let { "$it titles · ${statusText(summary.status)}" }
                    ?: "Preserved read-only · ${statusText(summary.status)}", color = VortXTheme.colors.textSecondary)
            }
        }
        drafts?.drafts?.takeIf { it.isNotEmpty() }?.let { rows ->
            item { Text("Unresolved edits", style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() }) }
            items(rows, key = { "draft:${it.handle.editID}" }) { draft ->
                Column(
                    modifier = Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = "Open unresolved edit") { onOpenDraft(draft) }.padding(vertical = VortXTheme.spacing.sm),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    Text(draft.name, style = VortXTheme.type.cardTitle)
                    Text(if (draft.stale) "Kept from an earlier profile session · review or discard" else "Not yet confirmed",
                        color = VortXTheme.colors.textSecondary)
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SupportedPlaylistDetail(
    detail: SavedPlaylistDetail.Supported,
    scaffoldPadding: PaddingValues,
    editedName: String,
    onNameChange: (String) -> Unit,
    statusText: (SavedPlaylistStatus) -> String,
    onRename: () -> Unit,
    onReplace: () -> Unit,
    onDelete: () -> Unit,
    onImport: () -> Unit,
    onPlayNext: (String) -> Unit,
    preview: List<SavedPlaylistEntryView>?,
    onEdit: (String, PlaylistEntryAction) -> Unit,
    onOpenQueue: () -> Unit,
    localOrder: Boolean,
    busy: Boolean,
    canReplace: Boolean,
    queueReady: Boolean,
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(scaffoldPadding),
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Text("${(preview ?: detail.entries).size} titles · ${statusText(detail.status)}", color = VortXTheme.colors.textSecondary)
                OutlinedTextField(value = editedName, onValueChange = onNameChange, enabled = preview == null && !busy,
                    label = { Text("Playlist name") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                FlowRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    GlassButton(onClick = onRename, enabled = !busy && preview == null && editedName.isNotBlank() && editedName != detail.name) { Text("Save name") }
                    TextButton(onClick = onReplace, enabled = !busy && preview == null && canReplace) { Text("Replace from queue") }
                    TextButton(onClick = onDelete, enabled = !busy && preview == null) { Text("Delete") }
                }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    GlassButton(onClick = onImport, enabled = queueReady && preview == null && detail.entries.isNotEmpty()) { Text("Add all to queue") }
                    TextButton(onClick = onOpenQueue, enabled = queueReady && preview == null) { Text("Open queue") }
                }
                Text("Open the queue to shuffle, repeat or choose Play. Adding titles does not start playback.",
                    color = VortXTheme.colors.textSecondary)
                if (localOrder) Text("Turn off shuffle and repeat to replace this playlist with the remaining queue.")
            }
        }
        val rows = preview ?: detail.entries
        itemsIndexed(rows, key = { _, entry -> entry.entryID }) { index, entry ->
            val rowTitle = "${index + 1}. ${entry.title}"
            val label = listOfNotNull(rowTitle, entry.episodeLabel).joinToString(" · ")
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(rowTitle, style = VortXTheme.type.cardTitle, modifier = Modifier.semantics { heading() })
                entry.episodeLabel?.let { Text(it, color = VortXTheme.colors.textSecondary) }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    @Composable
                    fun action(text: Int, enabled: Boolean, click: () -> Unit) {
                        val title = stringResource(text)
                        TextButton(onClick = click, enabled = enabled,
                            modifier = Modifier.semantics { contentDescription = "$title · $label" }) { Text(title) }
                    }
                    action(R.string.playlist_play_next, queueReady && preview == null) { onPlayNext(entry.entryID) }
                    action(R.string.playlist_move_up, !busy && index > 0) { onEdit(entry.entryID, PlaylistEntryAction.UP) }
                    action(R.string.playlist_move_down, !busy && index < rows.lastIndex) { onEdit(entry.entryID, PlaylistEntryAction.DOWN) }
                    action(R.string.playlist_remove, !busy) { onEdit(entry.entryID, PlaylistEntryAction.REMOVE) }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DraftDetail(
    draft: SavedPlaylistDraftView,
    scaffoldPadding: PaddingValues,
    onReload: () -> Unit,
    onSaveCopy: () -> Unit,
    onDiscard: () -> Unit,
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(scaffoldPadding),
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Text(if (draft.stale) "This edit is retained from an earlier session." else "This edit has not been confirmed.")
                Text("Reload checks the saved version and keeps your edit. Save as copy creates a separate playlist.",
                    color = VortXTheme.colors.textSecondary)
                FlowRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    TextButton(onClick = onReload) { Text("Reload saved playlists") }
                    if (!draft.deleting) TextButton(onClick = onSaveCopy) { Text("Save as copy") }
                    TextButton(onClick = onDiscard) { Text("Discard edit") }
                }
            }
        }
        items(draft.entries, key = { it.entryID }) { entry ->
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(entry.title)
                entry.episodeLabel?.let { Text(it, color = VortXTheme.colors.textSecondary) }
            }
        }
    }
}
