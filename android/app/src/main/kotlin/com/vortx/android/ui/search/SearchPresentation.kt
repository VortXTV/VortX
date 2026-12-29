package com.vortx.android.ui.search

import com.vortx.android.home.HomeLayout
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.distinctSearchTitles
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel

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

/** An exact series hit should lead a movie rail of partial matches (and vice versa). */
internal fun List<SearchResultSection>.exactTitleFirst(query: String): List<SearchResultSection> {
    val term = query.trim()
    if (term.isEmpty()) return this
    fun MetaItem.exact() = name.trim().equals(term, ignoreCase = true)
    return map { section ->
        val first = section.items.indexOfFirst { it.exact() }
        if (first <= 0) section else {
            val (exact, others) = section.items.partition { it.exact() }
            section.copy(items = exact + others)
        }
    }.sortedByDescending { it.items.firstOrNull()?.exact() == true }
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

// Recheck the source policy before using a decoded alias, region or edition.
internal fun String.searchDisplayLabel(): String? = displayLabel(allowed = { value ->
    HomeLayout.validLabel(value) && value.none { it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
}).ifBlank { null }

/** Keep edition and origin visible on the original card. No provider address or private ID is a label. */
internal fun searchEditionLine(item: MetaItem, savedLabel: String): String? {
    val facts = item.searchFacts ?: return null
    return listOfNotNull(
        facts.edition?.searchDisplayLabel(),
        facts.year?.toString(),
        if (facts.saved) savedLabel else facts.provider?.displayLabel(allowed = HomeLayout::validName)?.ifBlank { null },
        facts.regions.firstOrNull()?.searchDisplayLabel(),
        item.preferredEpisode?.let { "S${it.season} · E${it.episode}" },
        item.caption?.displayLabel(),
        item.previewRuntimeMinutes?.takeIf { it > 0 }?.let { "${it}m" },
        item.imdbRating?.let { "★ $it" },
    ).distinct().joinToString(" · ").ifBlank { null }
}
