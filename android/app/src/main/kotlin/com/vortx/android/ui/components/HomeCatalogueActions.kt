package com.vortx.android.ui.components

import android.content.ActivityNotFoundException
import android.content.ContentResolver
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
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
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.engine.HomeCataloguePage
import com.vortx.android.home.CatalogLayoutEditor.Entry
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.homeFolderExport
import com.vortx.android.library.LibraryTransfer
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.screens.chooseLibraryDocument
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** No request on entry, typing, focus or changing sources. A click selects one installed catalogue. */
@Composable
internal fun BingeCatBrowser(
    tv: Boolean, search: Boolean, entries: List<Entry>, onBack: () -> Unit, onItem: (MetaItem) -> Unit,
    load: suspend (String, String?) -> Result<HomeCataloguePage>,
) {
    var query by remember { mutableStateOf("") }
    var selected by remember { mutableStateOf<Entry?>(null) }
    val source = selected
    val focus = remember { FocusRequester() }
    val sourceFocus = remember { FocusRequester() }
    val list = rememberLazyListState()
    var returning by remember { mutableStateOf<String?>(null) }
    fun back() {
        if (source == null) onBack()
        else { returning = source.localId; selected = null }
    }
    BackHandler(onBack = ::back)
    LaunchedEffect(source, tv) {
        if (!tv) return@LaunchedEffect
        withFrameNanos { }
        try {
            if (source == null && returning != null) sourceFocus.requestFocus() else focus.requestFocus()
        } catch (_: IllegalStateException) { /* Another catalogue replaced the focused row. */ }
    }
    Column(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding().padding(if (tv) 32.dp else 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(if (source != null) catalogLayoutTitle(source)
                else stringResource(if (search) R.string.home_layout_search else R.string.home_layout_browse),
                Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle)
            XperienceAction(stringResource(R.string.xperience_back), tv, modifier = Modifier.focusRequester(focus), onClick = ::back)
        }
        if (source == null) {
            if (search) {
                OutlinedTextField(query, { if (it.length <= 256) query = it }, singleLine = true,
                    label = { Text(stringResource(R.string.home_layout_query)) },
                    modifier = Modifier.fillMaxWidth().testTag("bingecat-query"))
                Text(stringResource(R.string.home_layout_query_detail), style = VortXTheme.type.label)
            }
            LazyColumn(Modifier.weight(1f), state = list, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(entries, key = { it.localId }) { entry ->
                    val origin = entry.installation?.let { stringResource(R.string.home_layout_install_number, entry.addonName, it) }
                        ?: entry.addonName
                    XperienceAction(catalogLayoutTitle(entry), tv, enabled = !search || query.trim().length in 2..256,
                        detail = origin, modifier = Modifier.fillMaxWidth().testTag("bingecat-source-${entry.localId}")
                            .then(if (returning == entry.localId) Modifier.focusRequester(sourceFocus) else Modifier)) {
                        selected = entry
                    }
                }
            }
        } else {
            BingeCatResults(tv, onItem) { load(source.localId, if (search) query.trim() else null) }
        }
    }
}

@Composable
private fun BingeCatResults(tv: Boolean, onItem: (MetaItem) -> Unit, load: suspend () -> Result<HomeCataloguePage>) {
    var items by remember { mutableStateOf(emptyList<MetaItem>()) }
    var page by remember { mutableStateOf<HomeCataloguePage?>(null) }
    var pending by remember { mutableStateOf(true) }
    var failed by remember { mutableStateOf(false) }
    var limited by remember { mutableStateOf(false) }
    LaunchedEffect(pending) {
        if (!pending) return@LaunchedEffect
        failed = false
        val result = (page?.next ?: load).invoke()
        currentCoroutineContext().ensureActive()
        val next = result.getOrNull()
        if (next == null || !next.current()) failed = true
        else {
            val merged = (items + next.items).distinctBy { it.type to it.id }
            limited = merged.size > 2000 || merged.size == 2000 && next.next != null
            items = merged.take(2000)
            page = next
        }
        pending = false
    }
    LazyColumn(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        itemsIndexed(items, key = { _, item -> "${item.type}|${item.id}" }) { index, item ->
            XperienceAction(item.name, tv, detail = item.year, modifier = Modifier.fillMaxWidth().testTag("bingecat-item-$index")) {
                if (page?.current?.invoke() == true) onItem(item) else failed = true
            }
        }
        item {
            when {
                pending -> CircularProgressIndicator()
                failed -> XperienceAction(stringResource(R.string.xperience_retry), tv,
                    detail = stringResource(R.string.home_layout_provider_error)) { pending = true }
                limited -> Text(stringResource(R.string.home_layout_result_limit))
                page?.next != null -> XperienceAction(stringResource(R.string.xperience_more), tv) { pending = true }
                items.isEmpty() -> Text(stringResource(R.string.home_layout_no_results))
            }
        }
    }
}

/** Reuse the system file picker and bounded file writer. The original profile must survive both IO hops. */
@Composable
internal fun HomeFolderExportAction(tv: Boolean, access: HomeLayoutAccess, editor: CatalogLayoutEditorState) {
    if (access.layout.folders.isEmpty()) return
    val context = LocalContext.current
    val repository = (context.applicationContext as? VortXApplication)?.catalogRepository ?: return
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val scope = rememberCoroutineScope()
    var status by remember(access, editor.inventory) { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    XperienceAction(stringResource(R.string.home_layout_export), tv, enabled = !busy,
        detail = stringResource(R.string.home_layout_export_detail), modifier = Modifier.testTag("layout-export")) {
        val original = editor.addons ?: return@XperienceAction
        if (busy || !access.isSnapshotCurrent()) return@XperienceAction
        busy = true
        status = null
        scope.launch {
            val caller = currentCoroutineContext()
            fun current() = caller.isActive && access.isSnapshotCurrent() && editor.addons === original
            try {
                val plan = withContext(Dispatchers.Default) {
                    homeFolderExport(access.layout, original, access.syncedHidden) { caller.ensureActive() }
                }
                val bytes = plan.bytes
                if (bytes == null) {
                    if (current()) status = context.getString(R.string.home_layout_export_empty, plan.omitted)
                    return@launch
                }
                val uri = chooseLibraryDocument(registry, "Home folders.json", ::current) ?: return@launch
                check(uri.scheme == ContentResolver.SCHEME_CONTENT)
                withContext(Dispatchers.IO) {
                    check(current() && repository.homeCatalogAddons().getOrThrow() == original)
                    LibraryTransfer.writeExport(bytes, ::current) { context.contentResolver.openOutputStream(uri, "wt") }
                }
                if (current()) status = context.getString(R.string.home_layout_export_complete, plan.included, plan.omitted)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: ActivityNotFoundException) {
                status = context.getString(R.string.home_layout_picker_missing)
            } catch (_: Exception) {
                status = context.getString(R.string.home_layout_export_error)
            } finally { busy = false }
        }
    }
    if (busy) CircularProgressIndicator()
    status?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label) }
}
