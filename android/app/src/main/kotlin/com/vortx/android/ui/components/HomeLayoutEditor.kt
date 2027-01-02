package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.VortXApplication
import com.vortx.android.home.CatalogLayoutEditor.Entry
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.tv.TvFilterChip
import java.util.UUID

private fun FocusRequester.focusIfAttached() {
    try { requestFocus() } catch (_: IllegalStateException) { /* The original row was removed during the frame. */ }
}

@Composable
internal fun rememberHomeLayout(): HomeLayoutAccess? {
    val context = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val access by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val manager = context.syncManager
    val roster = rememberAdmittedPickerRoster(context, profiles, manager, null) ?: return null
    val store = remember(context) { HomeRailPreferences.shared(context).homeLayout }
    val revision by store.revision.collectAsStateWithLifecycle()
    val owner = store.owner()?.takeIf { it.access === access && roster.activeID == it.profile && roster.account.id == it.account } ?: return null
    val syncedStore = remember(context) { CatalogLayoutStore.shared(context) }
    val synced by syncedStore.state.collectAsStateWithLifecycle()
    return remember(store, owner, revision, synced, roster) {
        val original = synced
        HomeLayoutAccess(store, owner, revision, original.hidden.mapTo(hashSetOf(), HomeLayout::rowKey), roster.mount) {
            syncedStore.state.value == original && context.isPickerRosterCurrent(manager, roster)
        }
    }
}

private class HomeLayoutDialogState {
    data class Opening(
        val tv: Boolean, val onAddons: (() -> Unit)?, val onImport: (() -> Unit)?,
        val existing: CatalogLayoutEditorState?, val onItem: ((MetaItem) -> Unit)?,
    )
    var opening by mutableStateOf<Opening?>(null)
    var returning by mutableStateOf(false)
}

private val LocalHomeLayoutDialog = compositionLocalOf<HomeLayoutDialogState?> { null }

/** A layout edit can replace the entire Home board. Keep the dialog and its focus with the same viewer. */
@Composable
internal fun HomeLayoutDialogHost(access: HomeLayoutAccess?, content: @Composable () -> Unit) {
    val state = remember(access?.owner) { access?.let { HomeLayoutDialogState() } }
    CompositionLocalProvider(LocalHomeLayoutDialog provides state, content = content)
    if (access != null && state != null) HomeLayoutDialog(access, state)
}

@Composable
internal fun HomeLayoutButton(
    tv: Boolean,
    onAddons: (() -> Unit)?,
    onImport: (() -> Unit)?,
    modifier: Modifier = Modifier,
    existing: CatalogLayoutEditorState? = null,
    onItem: ((MetaItem) -> Unit)? = null,
) {
    val host = LocalHomeLayoutDialog.current
    val standalone = if (host == null) rememberHomeLayout() ?: return else null
    val state = host ?: remember(standalone?.owner) { HomeLayoutDialogState() }
    val label = stringResource(R.string.home_layout_edit)
    val trigger = remember { FocusRequester() }
    fun open() { state.opening = HomeLayoutDialogState.Opening(tv, onAddons, onImport, existing, onItem) }
    if (tv) TvFilterChip(label, false, ::open, modifier.focusRequester(trigger))
    else Chip(label, false, ::open, modifier)
    LaunchedEffect(state, state.returning) {
        if (tv && state.returning) {
            withFrameNanos { }
            trigger.focusIfAttached()
            state.returning = false
        }
    }
    if (standalone != null) HomeLayoutDialog(standalone, state)
}

@Composable
private fun HomeLayoutDialog(access: HomeLayoutAccess, state: HomeLayoutDialogState) {
    val (tv, onAddons, onImport, existing, onItem) = state.opening ?: return
    if (tv) TvAmbientBlocker()
    val editor = existing ?: rememberCatalogLayoutEditorState() ?: return
    val repository = (LocalContext.current.applicationContext as? VortXApplication)?.catalogRepository as? NativeCatalogRepository
    val inventory = editor.inventory
    val browseRows = remember(access, inventory) { inventory?.entries.orEmpty().filter { it.bingeCat && access.visible(it.localId) } }
    val searchRows = remember(repository, access, inventory) {
        if (inventory?.queries.isNullOrEmpty()) null else repository?.bingeCatSearchRows(access::admits)
    }?.collectAsStateWithLifecycle(initialValue = null)?.value
    val queries = remember(access, inventory, searchRows) {
        inventory?.queries.orEmpty().filter { access.visible(it.localId) && searchRows?.second?.contains(it.localId) == true }
    }
    val grouped = remember(browseRows) { browseRows.mapTo(linkedSetOf()) { it.localId } }
    var browsing by remember(access, inventory) { mutableStateOf<Boolean?>(null) }
    fun close() { state.opening = null; state.returning = tv }
    fun back() { if (browsing != null) browsing = null else close() }
    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val search = browsing
        if (inventory == null) {
            Column(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding().padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(when (editor.loadProblem) {
                    null -> R.string.catalog_layout_loading
                    CatalogLayoutEditorState.LoadProblem.SIGN_IN -> R.string.catalog_layout_sign_in
                    CatalogLayoutEditorState.LoadProblem.FAILED -> R.string.catalog_layout_load_failed
                }), style = VortXTheme.type.body)
                if (editor.loadProblem == CatalogLayoutEditorState.LoadProblem.FAILED)
                    XperienceAction(stringResource(R.string.catalog_layout_retry), tv, onClick = editor::retry)
                XperienceAction(stringResource(R.string.xperience_back), tv, onClick = ::close)
            }
        } else if (search != null && repository != null && onItem != null) {
            val sources = if (search) queries else browseRows
            val revision = if (search) searchRows?.first else null
            key(revision) {
                BingeCatBrowser(tv, search, sources, onBack = ::back, onItem = { item ->
                    if (access.isSnapshotCurrent() && inventory === editor.inventory) { close(); onItem(item) }
                }) { id, query ->
                    repository.bingeCatPage(id, query, revision) { mount, profile ->
                        access.admits(mount, profile) && access.visible(id) && inventory === editor.inventory
                    }
                }
            }
        } else {
            val edit = rememberReleaseLayout(access) ?: return@Dialog
            HomeLayoutEditor(tv, edit.layout, editor.entries, inventory.bingeCatInstalled, queries.count { it.localId !in grouped },
                bingeCatRows = grouped,
                onSave = { next -> inventory === editor.inventory && edit.save(next) },
                onAddons = onAddons?.let { { close(); it() } },
                onImport = onImport?.let { { close(); it() } },
                onClose = ::close,
                catalogueActions = {
                    if (repository != null && onItem != null) {
                        if (browseRows.isNotEmpty())
                            XperienceAction(stringResource(R.string.home_layout_browse), tv) { browsing = false }
                        if (queries.isNotEmpty())
                            XperienceAction(stringResource(R.string.home_layout_search), tv) { browsing = true }
                    }
                    HomeFolderExportAction(tv, access, editor)
                    HomeDiscoverShelfEditor(tv, access)
                })
        }
    }
}

private data class EditRow(
    val id: String, val entry: Entry?, val folder: HomeLayout.Folder?, val siblings: List<String>, val count: Int,
)

private fun editRows(layout: HomeLayout, entries: List<Entry>): List<EditRow> = buildList {
    val sections = layout.sections(entries.filterNot { it.hidden }, editor = true) { it.localId }
    val roots = sections.map { it.id }
    for (section in sections) {
        val folder = section.folder
        if (folder != null) add(EditRow(folder.id, null, folder, roots, section.rows.size))
        val siblings = if (folder == null) roots else section.rows.map { it.localId }
        section.rows.forEach { add(EditRow(it.localId, it, folder, siblings, 0)) }
    }
}

@Composable
internal fun HomeLayoutEditor(
    tv: Boolean, layout: HomeLayout, entries: List<Entry>, bingeCatInstalled: Boolean, searchOnly: Int,
    onSave: (HomeLayout) -> Boolean, onAddons: (() -> Unit)?, onImport: (() -> Unit)?, onClose: () -> Unit,
    bingeCatRows: Set<String>? = null, catalogueActions: @Composable () -> Unit = {},
) {
    val rows = remember(layout, entries) { editRows(layout, entries) }
    val missing = remember(layout, entries) { layout.genres.keys - entries.mapTo(hashSetOf()) { it.localId } }
    val bingeCat = remember(entries, bingeCatRows) {
        entries.filter { it.bingeCat && !it.hidden && (bingeCatRows == null || it.localId in bingeCatRows) }.map { it.localId }
    }
    val list = rememberLazyListState()
    var selected by remember { mutableStateOf<String?>(null) }
    var reset by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var restore by remember { mutableStateOf<String?>(null) }
    val focus = remember { FocusRequester() }
    val done = remember { FocusRequester() }
    LaunchedEffect(tv) { if (tv) { withFrameNanos { }; done.focusIfAttached() } }
    LaunchedEffect(restore, rows) {
        val key = restore ?: return@LaunchedEffect
        val index = rows.indexOfFirst { it.id == key }
        if (index >= 0) list.scrollToItem(index + 1) // Header has all setup actions.
        withFrameNanos { }
        if (tv) (if (index >= 0) focus else done).focusIfAttached()
        restore = null
    }
    fun save(next: HomeLayout, returnTo: String?) {
        val missingFolder = returnTo?.startsWith("f:") == true && next.folders.none { it.id == returnTo }
        failed = missingFolder || !onSave(next)
        selected = null
        restore = returnTo ?: "layout-done"
    }
    Column(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding().padding(if (tv) 32.dp else 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.home_layout_edit), Modifier.weight(1f).semantics { heading() },
                style = VortXTheme.type.sectionTitle)
            XperienceAction(stringResource(R.string.home_layout_done), tv, modifier = Modifier.testTag("layout-done").focusRequester(done), onClick = onClose)
        }
        if (failed) Text(stringResource(R.string.home_layout_error), modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        LazyColumn(Modifier.weight(1f).testTag("layout-list"), state = list, verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item(key = "layout-header") {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(stringResource(R.string.home_layout_intro), style = VortXTheme.type.body)
                    HomeWatchControls(tv, layout.watch) { options ->
                        failed = !onSave(layout.copy(watch = options))
                    }
                    Text(stringResource(R.string.home_style_title), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                    Text(stringResource(R.string.home_style_hide_help), style = VortXTheme.type.body)
                    XperienceAction(stringResource(if (layout.hideRepeats) R.string.home_style_hide_on else R.string.home_style_hide_off),
                        tv, modifier = Modifier.fillMaxWidth().testTag("layout-hide-repeats").semantics { this.selected = layout.hideRepeats }) {
                        failed = !onSave(layout.copy(hideRepeats = !layout.hideRepeats))
                    }
                    if (layout.rowStyles.isNotEmpty() || !layout.hideRepeats) {
                        XperienceAction(stringResource(R.string.home_style_reset), tv, modifier = Modifier.fillMaxWidth()
                            .testTag("layout-reset-styles")) { save(layout.resetRowStyles(), null) }
                    }
                    Text(stringResource(R.string.home_releases_heading), Modifier.semantics { heading() },
                        style = VortXTheme.type.sectionTitle)
                    Text(stringResource(R.string.home_releases_help), style = VortXTheme.type.body)
                    if (layout.releaseSources.isNotEmpty()) {
                        XperienceAction(stringResource(R.string.home_releases_clear), tv,
                            detail = stringResource(R.string.home_releases_count, layout.releaseSources.size),
                            modifier = Modifier.fillMaxWidth().testTag("layout-release-clear")) {
                            save(layout.copy(releaseSources = emptySet(), automaticReleases = false), null)
                        }
                    } else {
                        val label = if (layout.automaticReleases) R.string.home_releases_all_on else R.string.home_releases_all_off
                        XperienceAction(stringResource(label), tv, modifier = Modifier.fillMaxWidth()
                            .testTag("layout-release-auto").semantics { this.selected = layout.automaticReleases }) {
                            failed = !onSave(layout.copy(automaticReleases = !layout.automaticReleases))
                        }
                    }
                    if (entries.any { it.hidden }) Text(stringResource(R.string.home_layout_base_hidden), style = VortXTheme.type.label)
                    if (missing.isNotEmpty()) {
                        XperienceAction(stringResource(R.string.home_layout_genre_missing), tv,
                            detail = stringResource(R.string.home_layout_genre_missing_detail, missing.size),
                            modifier = Modifier.fillMaxWidth().testTag("layout-genre-missing")) {
                            save(layout.copy(genres = layout.genres - missing), null)
                        }
                    }
                    val brand = stringResource(R.string.home_layout_bingecat)
                    if (bingeCat.isNotEmpty()) {
                        XperienceAction(stringResource(R.string.home_layout_group), tv,
                            detail = stringResource(R.string.home_layout_bingecat_details, bingeCat.size, searchOnly),
                            modifier = Modifier.fillMaxWidth().testTag("layout-bingecat")) {
                            val name = layout.folders.firstOrNull { it.id == HomeLayout.bingeCat }?.name ?: brand
                            save(layout.group(HomeLayout.bingeCat, name, bingeCat), HomeLayout.bingeCat)
                        }
                    } else {
                        Text(stringResource(when {
                            !bingeCatInstalled -> R.string.home_layout_bingecat_setup
                            searchOnly > 0 -> R.string.home_layout_bingecat_search
                            else -> R.string.home_layout_bingecat_empty
                        }), style = VortXTheme.type.body)
                        onAddons?.let { XperienceAction(stringResource(R.string.home_layout_addons), tv, onClick = it) }
                    }
                    catalogueActions()
                    onImport?.let { XperienceAction(stringResource(R.string.home_layout_xperience), tv, onClick = it) }
                    XperienceAction(stringResource(R.string.home_layout_reset), tv, enabled = layout != layout.resetLayout()) { reset = true }
                    Text(stringResource(R.string.home_layout_preview), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                    if (rows.isEmpty()) Text(stringResource(R.string.catalog_layout_empty), style = VortXTheme.type.body)
                }
            }
            items(rows, key = { it.id }) { row ->
                val entry = row.entry
                val title = if (entry != null) catalogLayoutTitle(entry) else checkNotNull(row.folder).name
                val detail = buildList {
                    if (entry == null) add(if (row.count == 0) stringResource(R.string.home_layout_folder_missing)
                        else pluralStringResource(R.plurals.home_layout_count, row.count, row.count))
                    else {
                        row.folder?.let { add(it.name) }
                        add(entry.installation?.let { stringResource(R.string.home_layout_install_number, entry.addonName.displayLabel(allowed = HomeLayout::validLabel), it) }
                            ?: entry.addonName.displayLabel(allowed = HomeLayout::validLabel))
                    }
                    layout.rowStyles[row.id]?.let { add(homeRowSummary(it)) }
                    if (row.id in layout.releaseSources) add(stringResource(R.string.home_releases_heading))
                    layout.genres[row.id]?.let { selected ->
                        val genre = entry?.genres?.get(selected)
                        add(if (genre == null) stringResource(R.string.home_layout_genre_unavailable)
                            else stringResource(R.string.home_layout_genre_value, genre.displayLabel(allowed = HomeLayout::validLabel)))
                    }
                    if (row.id in layout.pinned) add(stringResource(R.string.home_layout_pinned))
                    if (row.id in layout.hidden || row.folder?.id in layout.hidden) add(stringResource(R.string.home_layout_hidden))
                }.joinToString(" • ")
                val inset = if (entry != null && row.folder != null) 24.dp else 0.dp
                XperienceAction(title, tv, detail = detail, modifier = Modifier.padding(start = inset).fillMaxWidth()
                    .testTag("layout-row-${row.id}").then(if (restore == row.id) Modifier.focusRequester(focus) else Modifier)) {
                    selected = row.id
                }
            }
        }
    }
    if (reset) AlertDialog(onDismissRequest = { reset = false },
        title = { Text(stringResource(R.string.home_layout_reset)) },
        text = { Text(stringResource(R.string.home_layout_reset_detail)) },
        confirmButton = { XperienceAction(stringResource(R.string.home_layout_reset), tv) { reset = false; save(layout.resetLayout(), null) } },
        dismissButton = { XperienceAction(stringResource(R.string.xperience_cancel), tv) { reset = false } })
    val row = rows.firstOrNull { it.id == selected }
    if (row != null) HomeLayoutRowActions(tv, layout, row, onDismiss = { selected = null; restore = row.id }, onSave = ::save)
}

@Composable
private fun HomeLayoutRowActions(
    tv: Boolean, layout: HomeLayout, row: EditRow, onDismiss: () -> Unit, onSave: (HomeLayout, String?) -> Unit,
) {
    val folder = row.folder
    val id = row.id
    val editingFolder = row.entry == null
    var choosing by remember(id) { mutableStateOf(false) }
    val selection = layout.genres[id]
    val options = row.entry?.genres.orEmpty()
    var naming by remember(id) { mutableStateOf(false) }
    val title = if (editingFolder) checkNotNull(folder).name else catalogLayoutTitle(checkNotNull(row.entry))
    var name by remember(id) { mutableStateOf(if (editingFolder) title else "") }
    val nameLabel = stringResource(if (editingFolder) R.string.home_layout_folder_rename else R.string.home_layout_folder_create)
    val pin = remember { FocusRequester() }
    val genreButton = remember { FocusRequester() }
    val styleButton = remember { FocusRequester() }
    var editingStyle by remember(id) { mutableStateOf(false) }
    var returnFocus by remember(id) { mutableStateOf<FocusRequester?>(null) }
    LaunchedEffect(tv, naming, choosing, editingStyle) {
        if (tv && !naming && !choosing && !editingStyle) {
            withFrameNanos { }
            (returnFocus ?: pin).focusIfAttached()
            returnFocus = null
        }
    }
    if (editingStyle) {
        HomeRowStyleDialog(tv, title, layout.rowStyles[id] ?: HomeRowStyle(),
            dismiss = { returnFocus = styleButton; editingStyle = false },
            save = { onSave(layout.setRowStyle(id, it), id) })
        return
    }
    if (choosing) {
        val clear = remember { FocusRequester() }
        LaunchedEffect(tv) { if (tv) { withFrameNanos { }; clear.focusIfAttached() } }
        fun back() { returnFocus = genreButton; choosing = false }
        AlertDialog(onDismissRequest = ::back,
            title = { Text(stringResource(R.string.home_layout_genre_for, title), maxLines = 2) },
            text = {
                LazyColumn(Modifier.heightIn(max = 400.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    item {
                        XperienceAction(stringResource(R.string.home_layout_genre_clear), tv,
                            detail = if (selection != null && selection !in options) stringResource(R.string.home_layout_genre_unavailable) else null,
                            modifier = Modifier.fillMaxWidth().focusRequester(clear).testTag("layout-genre-clear")
                                .semantics { selected = selection == null }) { onSave(layout.selectGenre(id, null), id) }
                    }
                    itemsIndexed(options.entries.toList(), key = { _, option -> option.key }) { index, option ->
                        val active = option.key == selection
                        XperienceAction(option.value.displayLabel(allowed = HomeLayout::validLabel), tv, enabled = selection != null || layout.genres.size < HomeLayout.MAX_GENRES,
                            detail = if (active) stringResource(R.string.home_layout_genre_selected) else null,
                            modifier = Modifier.fillMaxWidth().testTag("layout-genre-option-$index")
                                .semantics { selected = active }) { onSave(layout.selectGenre(id, option.key), id) }
                    }
                    if (selection == null && layout.genres.size >= HomeLayout.MAX_GENRES)
                        item { Text(stringResource(R.string.home_layout_genre_limit)) }
                }
            },
            confirmButton = { XperienceAction(stringResource(R.string.xperience_cancel), tv, onClick = ::back) })
        return
    }
    if (naming) {
        val valid = HomeLayout.validName(name.trim())
        AlertDialog(onDismissRequest = { naming = false }, title = { Text(nameLabel) },
            text = {
                OutlinedTextField(value = name, onValueChange = { name = it }, singleLine = true,
                    label = { Text(stringResource(R.string.home_layout_folder_name)) },
                    isError = name.isNotEmpty() && !valid,
                    supportingText = { if (name.isNotEmpty() && !valid) Text(stringResource(R.string.home_layout_folder_invalid)) },
                    modifier = Modifier.fillMaxWidth().testTag("layout-name"))
            },
            confirmButton = {
                XperienceAction(stringResource(R.string.home_layout_folder_save), tv, valid, modifier = Modifier.testTag("layout-save")) {
                    if (editingFolder) onSave(layout.rename(id, name), id)
                    else {
                        val created = HomeLayout.folderKey(UUID.randomUUID().toString())
                        onSave(layout.group(created, name, listOf(id)), created)
                    }
                }
            },
            dismissButton = { XperienceAction(stringResource(R.string.xperience_cancel), tv) { naming = false } })
        return
    }
    AlertDialog(onDismissRequest = onDismiss, title = { Text(title, maxLines = 2) }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            XperienceAction(stringResource(if (id in layout.pinned) R.string.home_layout_unpin else R.string.home_layout_pin),
                tv, modifier = Modifier.focusRequester(pin).testTag("layout-pin")) { onSave(layout.togglePin(id), id) }
            XperienceAction(stringResource(if (id in layout.hidden) R.string.home_layout_show else R.string.home_layout_hide),
                tv) { onSave(layout.toggleHidden(id), id) }
            if (row.entry?.type == "movie" || row.entry?.type == "series") {
                val available = id in layout.rowStyles || layout.rowStyles.size < HomeLayout.MAX_ROWS
                XperienceAction(stringResource(R.string.home_style_title), tv, enabled = available,
                    detail = if (available) homeRowSummary(layout.rowStyles[id] ?: HomeRowStyle())
                        else stringResource(R.string.home_style_limit),
                    modifier = Modifier.fillMaxWidth().focusRequester(styleButton).testTag("layout-style")) { editingStyle = true }
                val selected = id in layout.releaseSources
                val hidden = id in layout.hidden || folder?.id in layout.hidden
                val full = layout.releaseSources.size >= HomeLayout.MAX_RELEASE_SOURCES
                if (selected || !hidden) {
                    XperienceAction(stringResource(if (selected) R.string.home_releases_remove else R.string.home_releases_add),
                        tv, enabled = selected || !full,
                        detail = if (full && !selected) stringResource(R.string.home_releases_limit) else null,
                        modifier = Modifier.fillMaxWidth().testTag("layout-release-source")) {
                        onSave(layout.toggleReleaseSource(id), id)
                    }
                }
            }
            if (!editingFolder && (options.isNotEmpty() || selection != null)) {
                val detail = when {
                    selection == null -> stringResource(R.string.home_layout_genre_all)
                    selection in options -> stringResource(R.string.home_layout_genre_value, options.getValue(selection).displayLabel(allowed = HomeLayout::validLabel))
                    else -> stringResource(R.string.home_layout_genre_unavailable)
                }
                XperienceAction(stringResource(R.string.home_layout_genre), tv, detail = detail,
                    modifier = Modifier.focusRequester(genreButton).testTag("layout-genre")) { choosing = true }
            }
            for (delta in listOf(-1, 1)) {
                val next = layout.move(row.siblings, id, delta)
                XperienceAction(stringResource(if (delta < 0) R.string.catalog_layout_move_up else R.string.catalog_layout_move_down),
                    tv, enabled = next != layout) { onSave(next, id) }
            }
            if (editingFolder || layout.folders.size < HomeLayout.MAX_FOLDERS)
                XperienceAction(nameLabel, tv, modifier = Modifier.testTag(if (editingFolder) "layout-rename" else "layout-new")) { naming = true }
            else Text(stringResource(R.string.home_layout_limit))
            if (editingFolder) {
                XperienceAction(stringResource(R.string.home_layout_folder_remove), tv, modifier = Modifier.testTag("layout-remove")) {
                    onSave(layout.remove(id), folder?.members?.firstOrNull())
                }
            } else {
                if (folder != null) XperienceAction(stringResource(R.string.home_layout_folder_leave), tv) { onSave(layout.assign(id, null), id) }
                layout.folders.filterNot { it == folder }.forEach { target ->
                    XperienceAction(stringResource(R.string.home_layout_folder_move, target.name), tv) { onSave(layout.assign(id, target.id), id) }
                }
            }
        }
    }, confirmButton = { XperienceAction(stringResource(R.string.xperience_cancel), tv, onClick = onDismiss) })
}

@Composable
internal fun HomeFolderButton(
    row: HomeRowItem.FolderRow, tv: Boolean, expanded: Boolean, pinned: Boolean,
    modifier: Modifier = Modifier, onClick: () -> Unit,
) {
    val count = row.members.size
    val covers = row.covers
    val detail = buildList {
        add(pluralStringResource(R.plurals.home_layout_count, count, count))
        if (pinned) add(stringResource(R.string.home_layout_pinned))
        val titles = row.members.asSequence().map { it.title }.filter(HomeLayout::validLabel).take(3)
            .map { it.displayLabel(allowed = HomeLayout::validLabel) }.filter(String::isNotEmpty).toList()
        if (titles.isNotEmpty()) add(titles.joinToString(" • "))
    }.joinToString(" • ")
    val action = stringResource(if (expanded) R.string.home_layout_folder_close else R.string.home_layout_folder_open)
    XperienceAction(stringResource(R.string.home_layout_folder_expand, row.folder.name, action), tv, detail = detail,
        modifier = modifier.fillMaxWidth(),
        leading = if (covers.isEmpty()) null else ({ FolderCovers(covers, tv) }), onClick = onClick)
}
