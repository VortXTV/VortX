package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeCatalogueSource
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MetaItem
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first

/** Re-resolve the opaque local choice against one enabled installation at dispatch time. */
internal fun homeGenreRequest(
    installed: List<VortxResourceAddon>, access: HomeLayoutAccess, row: String, checkActive: () -> Unit = {},
): Pair<VortxResourceRequest, List<VortxResourceAddon>>? {
    val option = access.layout.genres[row] ?: return null
    if (!access.visible(row) || !access.isSnapshotCurrent()) return null
    var match: Pair<VortxResourceRequest, List<VortxResourceAddon>>? = null
    for (addon in installed) {
        checkActive()
        val raw = addon.manifestJson ?: continue
        val manifest = HomeCatalogueSource.parse("""{"manifest":$raw}""", checkActive = checkActive)
        for (catalog in manifest.browse) {
            val key = CatalogLayoutKey.of(addon.transportUrl, catalog.type, catalog.id)
            if (HomeLayout.rowKey(key) != row) continue
            if (match != null || !HomeCatalogueSource.genreTransport(addon.transportUrl) ||
                installed.count { it.transportUrl == addon.transportUrl } != 1) return null
            val value = manifest.genreOptions(row, catalog)[option] ?: return null
            val request = VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, catalog.type, catalog.id, listOf("genre" to value))
            match = request to listOf(addon)
        }
    }
    return match?.takeIf { access.isSnapshotCurrent() }
}

/** One rendered Home visit. No prefetch on a collapsed folder. A stale button cannot page a newer rail. */
internal class HomeGenreRow(
    entry: CatalogLayoutEditor.Entry,
    genre: String,
    private val current: () -> Boolean,
    private val first: suspend () -> Result<HomeCataloguePage>,
) {
    private val initial = Catalog(entry.key, entry.name + " • " + genre, emptyList(),
        type = entry.type, pageGeneration = UUID.randomUUID())
    private val mutable = MutableStateFlow(initial)
    val state = mutable.asStateFlow()
    private var page: HomeCataloguePage? = null
    private var pages = 0
    val pending get() = state.value === initial
    var limited = false
        private set

    fun accepts(shown: Catalog, item: MetaItem): Boolean {
        val active = state.value
        return shown.pageGeneration == active.pageGeneration && item in active.items &&
            current() && page?.current?.invoke() == true
    }

    suspend fun startWhenVisible() {
        // A fast reopen can precede cancellation cleanup in the previous composition.
        val settled = state.first { !it.pageLoading }
        if (settled === initial) load(settled)
    }

    suspend fun load(shown: Catalog) {
        val before = mutable.value
        if (shown.pageGeneration != before.pageGeneration || before.pageLoading ||
            before !== initial && !before.hasNextPage || !current()) return
        val previous = page
        if (previous != null && !previous.current()) return
        val next = if (previous == null) first else previous.next ?: return
        val loading = before.copy(hasNextPage = false, pageLoading = true, pagePrompt = null)
        if (!mutable.compareAndSet(before, loading)) return
        try {
            val result = next()
            currentCoroutineContext().ensureActive()
            if (!current()) return
            val fetched = result.getOrNull()
            if (fetched == null) {
                mutable.value = before.copy(hasNextPage = true, pageGeneration = UUID.randomUUID(), pagePrompt = CatalogPagePrompt.RETRY)
                return
            }
            if (!fetched.current()) return
            val items = (before.items.asSequence() + fetched.items.asSequence()).distinctBy { it.type to it.id }
                .take(MAX_ITEMS + 1).toList()
            currentCoroutineContext().ensureActive()
            if (!current() || !fetched.current()) return
            page = fetched
            pages++
            limited = items.size > MAX_ITEMS || fetched.next != null && (items.size >= MAX_ITEMS || pages >= MAX_PAGES)
            val more = fetched.next != null && !limited
            mutable.value = before.copy(items = items.take(MAX_ITEMS), hasNextPage = more, pageGeneration = UUID.randomUUID(),
                pagePrompt = if (more) CatalogPagePrompt.CONTINUE else null)
        } finally {
            mutable.compareAndSet(loading, before)
        }
    }

    private companion object {
        const val MAX_ITEMS = 2000
        const val MAX_PAGES = 100
    }
}
