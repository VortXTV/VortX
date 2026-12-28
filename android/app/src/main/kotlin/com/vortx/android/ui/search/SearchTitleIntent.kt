package com.vortx.android.ui.search

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.search.normalizeForSuggestion

internal fun eligibleSearchTitles(items: List<MetaItem>, snapshot: RecommendationSnapshot?): List<MetaItem> =
    snapshot?.takeIf { it.owner.current() }?.related(items).orEmpty()

/** A local, conjunctive filter. Its text never goes through the query field or search history. */
internal data class SearchTitleFilter(
    val type: MediaType? = null,
    val year: Int? = null,
    val season: Int? = null,
    val region: String? = null,
    val title: String = "",
    val edition: String? = null,
    val includeSaved: Boolean = false,
) {
    private val needle = normalizeForSuggestion(title)
    val active = includeSaved || needle.isNotEmpty() || type != null || year != null || season != null ||
        region != null || edition != null

    fun matches(item: MetaItem): Boolean {
        val facts = item.searchFacts
        if (type != null && item.type != type || year != null && facts?.year != year ||
            region != null && region !in facts?.regions.orEmpty() || edition != null && edition != facts?.edition ||
            season != null && (item.type != MediaType.SERIES ||
                season !in facts?.seasons.orEmpty() && season != item.preferredEpisode?.season)) return false
        return needle.isEmpty() || needle in normalizeForSuggestion(item.name) ||
            facts?.aliases?.any { needle in normalizeForSuggestion(it) } == true
    }

    override fun toString() = "SearchTitleFilter"
}

/** Only the currently returned people qualify. Refuse ambiguous, short or excessively large inputs. */
internal fun nearbySearchPerson(query: String, people: List<CastMember>): CastMember? {
    if (query.length !in 5..96 || people.size !in 1..32) return null
    fun name(value: String) = normalizeForSuggestion(value).takeIf { it.count(Char::isLetter) >= 5 }
    val needle = name(query) ?: return null
    var result: CastMember? = null
    for (person in people) {
        if (!person.isTappable || person.name.length !in 5..96) continue
        val candidate = name(person.name) ?: continue
        if (candidate == needle) return null
        if (!oneNameEdit(needle, candidate)) continue
        if (result != null && person.id != result.id) return null
        result = person
    }
    return result
}

private fun oneNameEdit(a: String, b: String): Boolean {
    if (a.length > b.length) return oneNameEdit(b, a)
    if (b.length - a.length > 1) return false
    val first = a.indices.firstOrNull { a[it] != b[it] } ?: return a.length + 1 == b.length
    if (a.length < b.length) return a.substring(first) == b.substring(first + 1)
    if (a.substring(first + 1) == b.substring(first + 1)) return true
    return first + 1 < a.length && a[first] == b[first + 1] && a[first + 1] == b[first] &&
        a.substring(first + 2) == b.substring(first + 2)
}

/** A draft belongs to this query and viewer. Closing the dialog never commits its edits. */
internal class SearchTitleRefinement {
    var applied by mutableStateOf(SearchTitleFilter())
        private set
    var draft by mutableStateOf<SearchTitleFilter?>(null)
        private set

    var conflict by mutableStateOf(false)
        private set

    /** Detail can address a typed ID and an exact episode, but cannot choose a cut by display text. */
    fun activate(item: MetaItem, unfiltered: List<MetaItem>, open: (MetaItem) -> Unit) {
        val seen = com.vortx.android.model.SearchTitleFacts.RouteEvidence()
        conflict = unfiltered.any { other ->
            other.type == item.type && other.id == item.id && other.preferredEpisode == item.preferredEpisode &&
                other.searchFacts?.let(seen::conflictsWith) == true
        }
        if (!conflict) open(item)
    }
    fun dismissConflict() { conflict = false }

    fun edit() { draft = applied }
    fun change(value: SearchTitleFilter) { if (draft != null) draft = value }
    fun cancel() { draft = null }
    fun apply() {
        applied = draft ?: return
        cancel()
    }
    fun reset() {
        applied = SearchTitleFilter()
        cancel()
    }
    fun display(results: List<MetaItem>, saved: List<MetaItem>, filter: SearchTitleFilter = applied): List<MetaItem> {
        if (!filter.active) return results
        val candidates = if (filter.includeSaved) results + saved else results
        return candidates.filter(filter::matches)
    }
}
