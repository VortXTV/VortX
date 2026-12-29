package com.vortx.android.ui.search

import com.vortx.android.model.Catalog
import com.vortx.android.model.LiveTypes
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.search.normalizeForSuggestion

/** A projection of the viewer's existing search-admitted Home rows. Never searches a saved library. */
internal class SearchHomeIndex(rows: List<Catalog>, hidden: List<String>?) {
    private data class Entry(val item: MetaItem, val watching: Boolean, val name: String)
    private val entries = buildList {
        val seen = hashSetOf<Pair<MediaType, String>>()
        for (row in rows) {
            if (row.id in hidden.orEmpty() || row.type?.let(LiveTypes::contains) == true) continue
            for (item in row.items) {
                if (item.type != MediaType.MOVIE && item.type != MediaType.SERIES ||
                    item.liveEvidence || item.searchDenied || item.serverTitleOnly || item.inferredEditorialType ||
                    item.groupPreview?.sensitive == true || item.id.isBlank() || item.name.isBlank()) continue
                if (seen.add(item.type to item.id)) add(Entry(item, row.id == "continue", normalizeForSuggestion(item.name)))
            }
        }
    }

    fun matches(query: String): SearchHomeMatches {
        val needle = normalizeForSuggestion(query)
        if (needle.isEmpty() || entries.isEmpty()) return SearchHomeMatches()
        val single = needle.codePointCount(0, needle.length) == 1
        val hits = entries.asSequence()
            .filter { if (single) it.name.startsWith(needle) else needle in it.name }
            .sortedBy { when {
                it.name == needle -> 0
                it.name.startsWith(needle) -> 1
                else -> 2
            } }
        val results = mutableListOf<MetaItem>()
        val watching = mutableListOf<MetaItem>()
        var movies = 0
        var shows = 0
        for (entry in hits) {
            if (entry.item.type == MediaType.MOVIE) {
                if (movies >= LIMIT) continue
                movies++
            } else {
                if (shows >= LIMIT) continue
                shows++
            }
            results += entry.item
            if (entry.watching) watching += entry.item
            if (movies == LIMIT && shows == LIMIT) break
        }
        return SearchHomeMatches(results, watching)
    }

    private companion object {
        const val LIMIT = 16
    }
}

internal data class SearchHomeMatches(
    val titles: List<MetaItem> = emptyList(),
    val watching: List<MetaItem> = emptyList(),
) {
    /** Keep the provider's editions, routes and order when they arrive. Fill gaps from local matches. */
    fun merge(catalog: List<MetaItem>): List<MetaItem> {
        if (titles.isEmpty()) return catalog
        if (catalog.isEmpty()) return titles
        val resolved = catalog.mapTo(hashSetOf()) { it.type to it.id }
        return catalog + titles.filterNot { (it.type to it.id) in resolved }
    }
}
