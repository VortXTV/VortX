package com.vortx.android.ui.search

import com.vortx.android.home.HomeLayout
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.distinctSearchTitles
import com.vortx.android.search.normalizeForSuggestion
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import java.text.Normalizer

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

private val searchSeparators = Regex("""[^\p{L}\p{N}]+""")
private fun foldedTitle(name: String) = normalizeForSuggestion(Normalizer.normalize(name, Normalizer.Form.NFKC))
private fun titleWords(name: String) = foldedTitle(name).split(searchSeparators).filter(String::isNotEmpty)

// The first movie can be an adaptation of the show. A film carrying
// the complete series name keeps its place, as does any exact title.
private fun SearchResultSection.leadsFilms(films: SearchResultSection, query: String): Boolean {
    val term = titleWords(query)
    val names = films.items.map { titleWords(it.name) }
    val first = names.firstOrNull() ?: return false
    if (term.isEmpty() || first == term) return false
    if (term.size > 1 && term.last() in setOf("anime", "series")) return true
    val typed = term.joinToString(" ")
    return items.take(3).any { item ->
        val show = titleWords(item.name)
        show.isNotEmpty() && show.size < first.size && first.take(show.size) == show &&
            typed in show.joinToString(" ") && show !in names
    }
}

internal fun List<SearchResultSection>.exactTitleFirst(query: String): List<SearchResultSection> {
    val term = foldedTitle(query)
    if (term.isEmpty()) return this
    fun MetaItem.exact() = foldedTitle(name) == term
    val ordered = map { section ->
        val first = section.items.indexOfFirst { it.exact() }
        if (first <= 0) section else {
            val (exact, others) = section.items.partition { it.exact() }
            section.copy(items = exact + others)
        }
    }.sortedByDescending { it.items.firstOrNull()?.exact() == true }
    if (ordered.firstOrNull()?.items?.firstOrNull()?.exact() == true) return ordered
    val films = ordered.firstOrNull { it.kind == SearchResultSectionKind.MOVIES } ?: return ordered
    val shows = ordered.firstOrNull { it.kind == SearchResultSectionKind.SERIES } ?: return ordered
    return if (shows.leadsFilms(films, query)) listOf(shows) + (ordered - shows) else ordered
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
