package com.vortx.android.ui.search

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.distinctSearchTitles
import com.vortx.android.ui.UiState

internal enum class SearchResultSectionKind { MOVIES, SERIES, OTHER }

internal data class SearchResultSection(
    val kind: SearchResultSectionKind?,
    val items: List<MetaItem>,
)

internal enum class SearchEmptyMessage { IDLE_GUIDANCE, NO_MATCHES }

internal fun isSearchQueryEligible(query: String): Boolean = query.trim().length >= MIN_SEARCH_QUERY_LENGTH

internal fun searchResultItemKey(item: MetaItem): String =
    item.searchFacts?.key ?: "search-result-item:${item.type.id}:${item.id}"

internal fun indexedSearchResultKey(index: Int, item: MetaItem): String =
    item.searchFacts?.key ?: "${searchResultItemKey(item)}:$index"

internal fun searchResultSectionHeaderKey(kind: SearchResultSectionKind): String =
    "search-result-section-header:${kind.name}"

internal fun searchResultSections(items: List<MetaItem>): List<SearchResultSection> {
    val deduped = distinctSearchTitles(items)
    return listOf(
        SearchResultSection(SearchResultSectionKind.MOVIES, deduped.filter { it.type == MediaType.MOVIE }),
        SearchResultSection(SearchResultSectionKind.SERIES, deduped.filter { it.type == MediaType.SERIES }),
        SearchResultSection(
            SearchResultSectionKind.OTHER,
            deduped.filter { it.type != MediaType.MOVIE && it.type != MediaType.SERIES },
        ),
    ).filter { it.items.isNotEmpty() }
}

internal fun searchEmptyMessage(query: String, state: UiState<List<MetaItem>>): SearchEmptyMessage? {
    val items = (state as? UiState.Success)?.data ?: return null
    if (items.isNotEmpty()) return null
    return if (isSearchQueryEligible(query)) {
        SearchEmptyMessage.NO_MATCHES
    } else {
        SearchEmptyMessage.IDLE_GUIDANCE
    }
}

private const val MIN_SEARCH_QUERY_LENGTH = 2

/** Keep edition and origin visible on the original card. No provider address or private ID is a label. */
internal fun searchEditionLine(item: MetaItem, savedLabel: String): String? {
    val facts = item.searchFacts ?: return null
    return listOfNotNull(
        facts.edition,
        facts.year?.toString(),
        if (facts.saved) savedLabel else facts.provider,
        facts.regions.firstOrNull(),
        item.preferredEpisode?.let { "S${it.season} · E${it.episode}" },
        item.caption,
        item.previewRuntimeMinutes?.takeIf { it > 0 }?.let { "${it}m" },
        item.imdbRating?.let { "★ $it" },
    ).distinct().joinToString(" · ").ifBlank { null }
}
