package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.GroupPool
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Preserve the exact rendered publication. Equal replacement rows can have different action grants. */
private class GroupBoard(val source: List<Catalog>, val rows: List<HomeRowItem>) {
    override fun equals(other: Any?) = other is GroupBoard && other.source === source && other.rows === rows
    override fun hashCode() = System.identityHashCode(rows)
}

@Composable
internal fun HomePickTogether(
    viewModel: HomeViewModel, base: List<Catalog>, rows: List<HomeRowItem>, genres: HomeGenreBoard,
    onItem: (MetaItem) -> Unit, tv: Boolean,
) {
    // This admission also checks the native maturity ceiling, even for a non-kids profile.
    val edits = LocalHomeRecommendations.current ?: return
    val access = rememberHomeLayout() ?: return
    val watch = LocalHomeWatch.current
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val repository = app.catalogRepository as? NativeCatalogRepository ?: return
    val owner = viewModel.homeWatchOwner.collectAsStateWithLifecycle().value ?: return
    val generation = viewModel.contentOwnerGeneration.collectAsStateWithLifecycle().value
    val prefs = remember(app) { HomeRailPreferences.shared(app) }
    val rails by prefs.state.collectAsStateWithLifecycle()
    if (HomeRail.ADDON_CATALOGS in rails.hidden || access.layout.watch.needsHistory && watch == null) return

    fun admittedBoard() = edits.snapshot.owner.native == owner && edits.current() && access.isSnapshotCurrent() &&
        access.owner.admitsNative(owner.principal, owner.profileId) && viewModel.homeWatchCurrent(base, owner, generation) &&
        HomeRail.ADDON_CATALOGS !in prefs.state.value.hidden && watch?.current?.invoke() != false
    if (!admittedBoard()) return

    val focus = remember { FocusRequester() }
    var returning by remember { mutableStateOf(false) }
    var region by remember(edits, access, generation) { mutableStateOf<String?>(null) }
    GroupButton(stringResource(R.string.group_title), tv, modifier = Modifier.testTag("group-start").focusRequester(focus)) {
        if (admittedBoard()) region = DiscoverRegion.effective(app)
    }
    LaunchedEffect(returning) {
        if (returning) {
            withFrameNanos { }
            try { focus.requestFocus() } catch (_: IllegalStateException) { /* Home was replaced. */ }
            returning = false
        }
    }
    val original = region ?: return
    fun close() { region = null; returning = true }
    fun current() = region == original && DiscoverRegion.effective(app) == original && admittedBoard()
    DisposableEffect(app, original) {
        val stop = HomeDiscoverPreferences(app).observeChanges { if (DiscoverRegion.effective(app) != original) close() }
        onDispose { stop() }
    }
    if (tv) TvAmbientBlocker()
    val pool = remember(GroupBoard(base, rows), edits, access) {
        GroupPool.sample(rows.asSequence().take(GroupPool.ROW_LIMIT).filterIsInstance<HomeRowItem.CatalogRow>()
            .filter { it.releases == null && access.visible(it.key) }.map { it.catalog }, original) { edits.snapshot.related(it) }
    }
    PickTogetherDialog(tv, pool, ::current, onOpen = { title ->
        fun valid() = current() && genres.accepts(title.row, title.item)
        val admitted = withContext(Dispatchers.IO) {
            title.admitted(::valid) { row ->
                repository.admitClientHomeRows(listOf(row), owner).getOrNull()?.singleOrNull()
            }
        }
        if (admitted == null || !valid()) false else {
            region = null
            onItem(admitted)
            true
        }
    }, close = ::close, accepts = { genres.accepts(it.row, it.item) })
}
