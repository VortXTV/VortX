package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.engine.HomeGenreRow
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.CatalogLayoutPolicy
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.home.applyHomeLayout
import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.screens.PosterGrid
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

/** Keep one filtered page owner for the rail and its grid. Only composed, expanded rows start requests. */
internal class HomeGenreBoard(
    val catalogs: List<Catalog>,
    private val pages: Map<String, HomeGenreRow> = emptyMap(),
    private val filtered: Set<String> = emptySet(),
    private val more: (HomeGenreRow, Catalog) -> Unit = { _, _ -> },
) {
    fun displaying(rows: List<Catalog>) = if (rows === catalogs) this else HomeGenreBoard(rows, pages, filtered, more)
    fun filtered(catalog: Catalog) = catalog.id in filtered
    fun accepts(catalog: Catalog, item: MetaItem) = !filtered(catalog) || pages[catalog.id]?.accepts(catalog, item) == true
    fun page(catalog: Catalog, ordinary: (Catalog) -> Unit) {
        if (!filtered(catalog)) ordinary(catalog) else pages[catalog.id]?.let { more(it, catalog) }
    }

    @Composable
    fun Load(catalog: Catalog) {
        val row = pages[catalog.id] ?: return
        LaunchedEffect(row) { row.startWhenVisible() }
    }
}

/** Apply watch visibility after genre paging. Only the original board proves ownership for this visit. */
@Composable
internal fun HomeGenreSurface(
    viewModel: HomeViewModel, base: List<Catalog>, surface: HomeRailSurface,
    content: @Composable (HomeGenreBoard) -> Unit,
) {
    val genres = rememberHomeGenreBoard(base, viewModel, surface)
    HomeWatchSurface(viewModel, base, genres.catalogs) { shown -> content(genres.displaying(shown)) }
}

@Composable
internal fun rememberHomeGenreBoard(base: List<Catalog>, viewModel: HomeViewModel, surface: HomeRailSurface): HomeGenreBoard {
    val access = rememberHomeLayout() ?: return HomeGenreBoard(base)
    if (access.layout.genres.isEmpty()) return HomeGenreBoard(base)
    // A synced hide can arrive a frame before the ViewModel publishes the replacement board.
    val layout = remember(access) { access.layout.copy(hidden = access.hiddenRowsAndFolders) }
    val context = LocalContext.current.applicationContext
    val preferences = remember(context) { HomeRailPreferences.shared(context) }
    val rails by preferences.state.collectAsStateWithLifecycle()
    val visible = remember(access) { layout.genres.filterKeys(access::visible) }
    if (HomeRail.ADDON_CATALOGS in rails.hidden || visible.isEmpty())
        return HomeGenreBoard(base.filterNot { HomeLayout.rowKey(it.id) in layout.genres })
    fun unavailableBoard() = HomeGenreBoard(layout.applyHomeLayout(base),
        filtered = base.mapNotNullTo(hashSetOf()) { it.id.takeIf { id -> HomeLayout.rowKey(id) in visible } })
    // Retire old pages synchronously, without reading the account checkpoint on each composition.
    // Page admission still checks native ownership on the repository's IO dispatcher.
    val owner = viewModel.homeWatchOwner.collectAsStateWithLifecycle().value
    val generation = viewModel.contentOwnerGeneration.collectAsStateWithLifecycle().value
    if (owner == null || !access.isSnapshotCurrent() || !access.owner.admitsNative(owner.principal, owner.profileId) ||
        !viewModel.homeWatchCurrent(base, owner, generation)) return unavailableBoard()
    val repository = (context as? VortXApplication)?.catalogRepository as? NativeCatalogRepository
        ?: return unavailableBoard()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var inventory by remember(access, lifecycle, owner, generation) { mutableStateOf<Map<String, HomeGenreRow>?>(null) }
    LaunchedEffect(access, lifecycle, repository, owner, generation) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            repository.ctxUpdates().flowOn(Dispatchers.IO).collectLatest {
                val visit = currentCoroutineContext()
                fun current() = visit.isActive && access.isSnapshotCurrent() &&
                    viewModel.homeWatchOwnerCurrent(owner, generation) &&
                    HomeRail.ADDON_CATALOGS !in preferences.state.value.hidden
                if (!current()) return@collectLatest
                val entries = withContext(Dispatchers.Default) {
                    val installed = repository.homeCatalogAddons().getOrNull().orEmpty()
                    CatalogLayoutEditor.inventory(installed) { visit.ensureActive() }.entries
                }
                if (!current()) return@collectLatest
                val slots = Semaphore(3)
                inventory = entries.mapNotNull { entry ->
                    val choice = visible[entry.localId] ?: return@mapNotNull null
                    val genre = entry.genres[choice] ?: return@mapNotNull null
                    entry.key to HomeGenreRow(entry, genre, ::current) {
                        slots.withPermit { repository.homeGenrePage(entry.localId, access, ::current) }
                    }
                }.toMap()
                try { awaitCancellation() } finally { inventory = null }
            }
        }
    }
    val pages = inventory
    val loading = stringResource(R.string.home_layout_genre_loading)
    val unavailable = stringResource(R.string.home_layout_genre_unavailable)
    val filtered = mutableMapOf<String, Catalog>()
    val existing = remember(base) { base.associateBy { HomeLayout.rowKey(it.id) } }
    for ((id, row) in pages.orEmpty()) key(row) {
        val catalog by row.state.collectAsStateWithLifecycle()
        val status = when {
            row.pending || catalog.pageLoading -> loading
            catalog.pagePrompt == CatalogPagePrompt.RETRY -> stringResource(R.string.home_layout_genre_failed)
            row.limited -> stringResource(R.string.home_layout_genre_page_limit)
            catalog.items.isEmpty() -> stringResource(R.string.home_layout_no_results)
            else -> null
        }
        filtered[HomeLayout.rowKey(id)] = catalog.copy(statusMessage = status)
    }
    for (id in visible.keys) {
        val original = existing[id] ?: continue
        filtered.putIfAbsent(id, Catalog(original.id, original.title, emptyList(), type = original.type,
            statusMessage = if (pages == null) loading else unavailable))
    }
    // An empty default catalogue may have a nonempty genre. Its installed descriptor supplies the slot.
    val extra = filtered.filterKeys { it !in existing }.values
    val ordered = if (extra.isEmpty()) base else {
        val synced = CatalogLayoutStore.shared(context).state.value
        preferences.arrange(CatalogLayoutPolicy.applyToHome(base + extra, synced).rows, surface, rails)
    }
    val scope = key(pages) { rememberCoroutineScope() }
    return HomeGenreBoard(layout.applyHomeLayout(ordered, filtered), pages.orEmpty(),
        filtered.values.mapTo(hashSetOf()) { it.id }) { page, catalog ->
        scope.launch { page.load(catalog) }
    }
}

/** Keep filtered and personalised rows on the same admitted Home visit, including their live page cursor. */
@Composable
internal fun HomeGenreGrid(
    board: HomeGenreBoard, catalog: Catalog, onClose: () -> Unit, rowLandscape: Boolean? = null,
    onPage: (Catalog) -> Unit = {}, onItem: (MetaItem) -> Unit,
) {
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding()) {
            Row(Modifier.fillMaxWidth().padding(VortXTheme.spacing.edge), verticalAlignment = Alignment.CenterVertically) {
                Text(catalog.title.displayLabel(allowed = HomeLayout::validLabel), Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle)
                XperienceAction(stringResource(R.string.xperience_back), false, onClick = onClose)
            }
            if (catalog.items.isNotEmpty() || catalog.hasNextPage) catalog.statusMessage?.let {
                Text(it, Modifier.padding(horizontal = VortXTheme.spacing.edge).semantics { liveRegion = LiveRegionMode.Polite })
            }
            PosterGrid(items = catalog.items, homeCatalog = catalog, rowLandscape = rowLandscape, onItem = { if (board.accepts(catalog, it)) { onClose(); onItem(it) } }, showMenu = true,
                emptyHint = catalog.statusMessage ?: stringResource(R.string.home_layout_no_results),
                footer = if (catalog.hasNextPage) ({
                    XperienceAction(stringResource(if (catalog.pagePrompt == CatalogPagePrompt.RETRY)
                        R.string.xperience_retry else R.string.xperience_more), false,
                        modifier = Modifier.testTag("home-genre-grid-more")) { board.page(catalog, onPage) }
                }) else null)
        }
    }
}
