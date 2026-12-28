package com.vortx.android.data

import com.vortx.android.model.MetaItem
import java.util.UUID
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

/** An ephemeral control for one source of the current query. Never expose an add-on URL. */
internal data class SearchPageAction(val generation: UUID, val title: String, val retry: Boolean) {
    val label: String get() = if (retry) "Retry $title" else "More from $title"
}

internal data class SearchPageSnapshot(
    val items: List<MetaItem>,
    val loading: Boolean,
    val actions: List<SearchPageAction> = emptyList(),
    val peopleAllowed: Boolean = true,
)

internal class SearchSavedTitles(
    val items: List<MetaItem> = emptyList(),
    val current: () -> Boolean = { false },
)

internal typealias SearchAdmission = (mount: Any, profile: String) -> Boolean

internal interface PagedCatalogSearch {
    fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission? = null): Flow<SearchPageSnapshot>
}

internal fun CatalogRepository.searchPagesForDisplay(
    query: String, requests: Flow<SearchPageAction>, hidden: Set<String> = emptySet(), admits: SearchAdmission? = null,
): Flow<SearchPageSnapshot> =
    if (this is com.vortx.android.engine.NativeCatalogRepository) searchVisiblePages(query, requests, hidden, admits)
    else if (this is PagedCatalogSearch) searchPages(query, requests, admits)
    else searchUpdates(query).map { (items, loading) -> SearchPageSnapshot(items, loading) }
