package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.CatalogRepository
import com.vortx.android.home.CatalogLayout
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.model.InstalledAddon

/**
 * The add-on catalog section of Customize Home, shared by phone and TV. Edits go through the active
 * profile's [CatalogLayoutStore], so Home repaints at once and the layout syncs like Apple's.
 */
@Stable
class CatalogLayoutEditorState internal constructor(
    private val store: CatalogLayoutStore,
    private val repository: CatalogRepository,
    layout: State<CatalogLayout>,
) {
    /** Null while the installed add-ons are loading. */
    var addons: List<InstalledAddon>? by mutableStateOf(null)
        private set
    var loadFailed: Boolean by mutableStateOf(false)
        private set
    /** Why the catalogs could not be listed, or null while they load or once they have. */
    val loadProblem: LoadProblem? get() = if (loadFailed) LoadProblem.FAILED else null

    enum class LoadProblem { FAILED, SIGN_IN }

    /** Bumped by Try again; the section reloads whenever it changes. */
    var loadRequest: Int by mutableStateOf(0)
        private set

    fun retry() = Unit
    /** The last edit the Undo prompt can take back. */
    var lastChange: CatalogLayoutEditor.Change? by mutableStateOf(null)
        private set

    private val layout by layout

    val entries: List<CatalogLayoutEditor.Entry>
        get() = addons?.let { CatalogLayoutEditor.entries(it, layout) }.orEmpty()

    val hasSavedOrder: Boolean get() = layout.order.isNotEmpty()

    suspend fun load() {
        repository.installedAddons()
            .onSuccess { addons = it; loadFailed = false }
            .onFailure { loadFailed = true }
    }

    fun toggle(entry: CatalogLayoutEditor.Entry) {
        lastChange = CatalogLayoutEditor.toggle(store, entry)
    }

    fun move(index: Int, delta: Int) {
        CatalogLayoutEditor.move(store, entries.map { it.key }, index, delta)
        lastChange = null
    }

    fun groupByAddon() {
        lastChange = CatalogLayoutEditor.groupByAddon(store, entries.map { it.key }, addons.orEmpty().map { it.transportUrl })
    }

    fun resetOrder() {
        lastChange = CatalogLayoutEditor.resetOrder(store)
    }

    fun undo() {
        CatalogLayoutEditor.undo(store, lastChange)
        lastChange = null
    }

    fun dismissUndo() {
        lastChange = null
    }
}

/** Null in previews and anywhere the app's repository is unavailable; the section is then left out. */
@Composable
fun rememberCatalogLayoutEditorState(): CatalogLayoutEditorState? {
    val context = LocalContext.current.applicationContext
    val app = context as? VortXApplication ?: return null
    val store = remember(app) { CatalogLayoutStore.shared(app) }
    val layout = store.state.collectAsState()
    val state = remember(store) { CatalogLayoutEditorState(store, app.catalogRepository, layout) }
    LaunchedEffect(state) { state.load() }
    return state
}

/**
 * The catalog's title with its type ('Popular Movies', 'Popular Shows'), so two catalogs that share a name
 * stay apart in the list. Apple's catalog editor titles them the same way.
 */
@Composable
fun catalogLayoutTitle(entry: CatalogLayoutEditor.Entry): String {
    val label = when (entry.type.lowercase()) {
        "movie" -> stringResource(R.string.catalog_layout_type_movie)
        "series" -> stringResource(R.string.catalog_layout_type_series)
        "channel" -> stringResource(R.string.catalog_layout_type_channel)
        "tv" -> stringResource(R.string.catalog_layout_type_tv)
        else -> null
    }
    return CatalogLayoutEditor.title(entry.name, entry.type, label)
}

/** What the Undo prompt says about [change]. */
@Composable
fun catalogLayoutChangeMessage(change: CatalogLayoutEditor.Change): String = when (change) {
    is CatalogLayoutEditor.Change.Hid ->
        stringResource(R.string.catalog_layout_hidden_message, catalogLayoutTitle(change.entry))
    is CatalogLayoutEditor.Change.Reordered -> stringResource(
        if (change.grouped) R.string.catalog_layout_grouped_message else R.string.catalog_layout_reset_message,
    )
}
