package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONObject

internal enum class HomeWatchedVisibility { SHOW, DIM, HIDE }

internal data class HomeWatchLabels(val movies: String, val series: String, val other: String, val recent: String)

internal const val HOME_RECENT_ID = "vortx.home.recentlyWatched"
private const val RECENT_LIMIT = 20
private const val MOVIES = "vortx.home.continue.movies"
private const val SERIES = "vortx.home.continue.series"
private const val OTHER = "vortx.home.continue.other"

// The split keys exist in presentation only. Playback, dismissal and synchronization retain the original row.
internal fun isHomeContinue(id: String) = id == HomeRail.CONTINUE_CATALOG_ID || id == MOVIES || id == SERIES || id == OTHER
internal fun isHomeWatchRail(id: String) = isHomeContinue(id) || id == HOME_RECENT_ID

internal data class HomeWatchOptions(
    val watched: HomeWatchedVisibility = HomeWatchedVisibility.SHOW,
    val split: Boolean = false,
    val recent: Boolean = false,
) {
    val needsHistory get() = recent || watched != HomeWatchedVisibility.SHOW

    fun encode() = JSONObject().put("watched", watched.name).put("split", split).put("recent", recent)

    companion object {
        fun decode(value: JSONObject?) = HomeWatchOptions(
            watched = HomeWatchedVisibility.entries.firstOrNull { it.name == value?.opt("watched") } ?: HomeWatchedVisibility.SHOW,
            split = value?.opt("split") == true,
            recent = value?.opt("recent") == true,
        )
    }

    /** Already selected, ordered and admitted Home rows only. Never change a card passed to an action. */
    fun project(rows: List<Catalog>, history: HomeWatchHistory, labels: HomeWatchLabels): HomeWatchBoard {
        if (this == HomeWatchOptions()) return HomeWatchBoard(rows)
        val distinct = rows.distinctBy { it.id }
        val continuing = distinct.asSequence().filter {
            isHomeContinue(it.id) || it.id == HomeRail.TRAKT_CONTINUE_WATCHING.catalogId
        }.flatMap { it.items.asSequence() }.mapTo(hashSetOf()) { it.type to it.id }
        val completed = when {
            watched == HomeWatchedVisibility.SHOW -> emptySet()
            continuing.isEmpty() -> history.finished
            else -> history.finished - continuing
        }
        val result = buildList {
            for (row in distinct) {
                when {
                    split && row.id == HomeRail.CONTINUE_CATALOG_ID -> {
                        if (row.items.isEmpty()) {
                            if (row.statusMessage != null || row.hasNextPage) add(row)
                            continue
                        }
                        val groups = row.items.distinctBy { it.type to it.id }.groupBy {
                            when (it.type) {
                                MediaType.MOVIE -> MOVIES
                                MediaType.SERIES -> SERIES
                                else -> OTHER
                            }
                        }
                        for ((id, label) in listOf(MOVIES to labels.movies, SERIES to labels.series, OTHER to labels.other)) {
                            val items = groups[id] ?: continue
                            add(row.copy(id = id, title = "${row.title} · $label", items = items))
                        }
                    }
                    watched == HomeWatchedVisibility.HIDE && completed.isNotEmpty() && row.filtersWatched() -> {
                        val kept = row.items.filterNot { it.finishedIn(completed) }
                        when {
                            kept.size == row.items.size -> add(row)
                            kept.isNotEmpty() || row.hasNextPage || row.statusMessage != null -> {
                                // The final visible item can be unchanged after an entirely hidden next page.
                                // Keep the exact cursor and a manual continuation instead of refetching in a loop.
                                val prompt = row.pagePrompt ?: CatalogPagePrompt.CONTINUE.takeIf {
                                    row.hasNextPage && kept.lastOrNull() !== row.items.lastOrNull()
                                }
                                add(row.copy(items = kept, pagePrompt = prompt))
                            }
                        }
                    }
                    else -> add(row)
                }
            }
            if (recent && rows.none { it.id == HOME_RECENT_ID }) {
                val titles = history.recent.asSequence().filterNot { (it.type to it.id) in continuing }
                    .take(RECENT_LIMIT).toList()
                if (titles.isNotEmpty()) add(indexOfLast { isHomeContinue(it.id) } + 1,
                    Catalog(HOME_RECENT_ID, labels.recent, titles, readOnly = true))
            }
        }
        return HomeWatchBoard(result, if (watched == HomeWatchedVisibility.DIM) completed else emptySet())
    }
}

internal class HomeWatchBoard(val rows: List<Catalog>, private val dim: Set<Pair<MediaType, String>> = emptySet()) {
    fun dimmed(catalog: Catalog, item: MetaItem) = dim.isNotEmpty() && catalog.filtersWatched() && item.finishedIn(dim)
}

private fun Catalog.filtersWatched(): Boolean {
    if (isHomeWatchRail(id)) return false
    return when (HomeRail.forCatalog(this)) {
        HomeRail.FOR_YOU, HomeRail.TOP_PICKS, HomeRail.BECAUSE_YOU_WATCHED, HomeRail.EDITORIAL_COLLECTIONS -> true
        HomeRail.ADDON_CATALOGS -> type == MediaType.MOVIE.id
        else -> false
    }
}

private fun MetaItem.finishedIn(finished: Set<Pair<MediaType, String>>) =
    !inferredEditorialType && !serverTitleOnly && preferredEpisode == null && continueWatchingPermit == null &&
        (progress == null || progress == 0f) && (resumeSeconds == null || resumeSeconds == 0.0) && (type to id) in finished
