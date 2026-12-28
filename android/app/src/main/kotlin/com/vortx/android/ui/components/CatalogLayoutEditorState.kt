package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.AddonAccountSetupRequiredException
import com.vortx.android.data.CatalogRepository
import com.vortx.android.home.CatalogLayout
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.home.HomeLayout
import com.vortx.android.model.InstalledAddon
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.displayLabel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.withContext

/**
 * The add-on catalog section of Customize Home, shared by phone and TV. Edits go through the active
 * profile's [CatalogLayoutStore], so Home repaints at once and the layout syncs like Apple's.
 */
@Stable
class CatalogLayoutEditorState internal constructor(
    private val store: CatalogLayoutStore,
    private val repository: CatalogRepository,
    layout: State<CatalogLayout>,
    private val allowed: () -> Boolean = { true },
) {
    enum class LoadProblem { FAILED, SIGN_IN }

    /** Null while the add-ons are loading; in the order Home lists their catalogs. */
    var addons: List<InstalledAddon>? by mutableStateOf(null)
        private set
    /** Why the catalogs could not be listed: null while they load and once they have. */
    var loadProblem: LoadProblem? by mutableStateOf(null)
        private set
    /** Bumped by Try again; the section loads again whenever it changes. */
    var loadRequest: Int by mutableIntStateOf(0)
        private set
    /** The last edit the Undo prompt can take back. */
    var lastChange: CatalogLayoutEditor.Change? by mutableStateOf(null)
        private set

    private val layout by layout
    /** Every Home catalog, read from the manifests once per load. */
    internal var inventory: CatalogLayoutEditor.Inventory? by mutableStateOf(null)
        private set
    private val catalogs get() = inventory?.entries
    /** The list last arranged and what it was arranged from, so repeated reads in a frame or an edit never redo it. */
    private var arranged: Triple<List<CatalogLayoutEditor.Entry>, CatalogLayout, List<CatalogLayoutEditor.Entry>>? = null

    val entries: List<CatalogLayoutEditor.Entry>
        get() {
            val catalogs = catalogs ?: return emptyList()
            val layout = layout
            arranged?.let { (from, under, list) -> if (from === catalogs && under == layout) return list }
            return CatalogLayoutEditor.arranged(catalogs, layout).also { arranged = Triple(catalogs, layout, it) }
        }

    val hasSavedOrder: Boolean get() = layout.order.isNotEmpty()

    private var generation = 0L

    suspend fun load() {
        val request = ++generation
        if (!allowed()) {
            addons = null
            inventory = null
            lastChange = null
            loadProblem = LoadProblem.SIGN_IN
            return
        }
        loadProblem = null
        val response = repository.homeCatalogAddons()
        currentCoroutineContext().ensureActive()
        if (request != generation || !allowed()) return
        val failure = response.exceptionOrNull()
        if (failure != null) {
            if (failure is CancellationException) throw failure
            addons = null
            inventory = null
            lastChange = null
            loadProblem = if (failure is AddonAccountSetupRequiredException) LoadProblem.SIGN_IN else LoadProblem.FAILED
            return
        }
        val loaded = response.getOrThrow()
        if (loaded == addons) return
        val scanned = withContext(Dispatchers.Default) {
            val job = currentCoroutineContext()
            CatalogLayoutEditor.inventory(loaded) { job.ensureActive() }
        }
        currentCoroutineContext().ensureActive()
        if (request != generation || !allowed()) return
        inventory = scanned
        addons = loaded
        lastChange = null
    }

    /** Try again after a failed load. */
    fun retry() {
        loadRequest++
    }

    fun toggle(entry: CatalogLayoutEditor.Entry) {
        if (!allowed()) return
        lastChange = CatalogLayoutEditor.toggle(store, entry)
    }

    fun move(index: Int, delta: Int) {
        if (!allowed()) return
        CatalogLayoutEditor.move(store, entries.map { it.key }, index, delta)
        lastChange = null
    }

    fun groupByAddon() {
        if (!allowed()) return
        lastChange = CatalogLayoutEditor.groupByAddon(store, entries.map { it.key }, addons.orEmpty().map { it.transportUrl })
    }

    fun resetOrder() {
        if (!allowed()) return
        lastChange = CatalogLayoutEditor.resetOrder(store)
    }

    fun undo() {
        if (!allowed()) return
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
    val local = rememberHomeLayout()
    val owner = local?.owner
    val state = remember(store, owner) {
        CatalogLayoutEditorState(store, app.catalogRepository, layout) { local?.isCurrent() == true }
    }
    if (owner == null && ProfileStore.sharedOrNull()?.active?.isKids == true) return null
    LaunchedEffect(state, state.loadRequest) { state.load() }
    if (owner != null) LaunchedEffect(state) {
        app.catalogRepository.ctxUpdates().flowOn(Dispatchers.IO).drop(1).collectLatest { state.load() }
    }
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
    return CatalogLayoutEditor.title(entry.name, entry.type, label).displayLabel(allowed = HomeLayout::validLabel)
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
