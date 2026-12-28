package com.vortx.android.ui.components

import com.vortx.android.model.Episode
import com.vortx.android.ratings.EpisodeScores

internal enum class ChartStatus { RATED, NO_SCORE, HIDDEN, UPCOMING, UNAVAILABLE }

/** A cell contains only display-safe data. Exact provider rows stay behind the current chart's lookup. */
internal class EpisodeSeasonChart(
    navigation: EpisodeNavigation,
    title: String,
    known: Map<Int, Map<Int, EpisodeScores>> = emptyMap(),
    nowMs: Long = System.currentTimeMillis(),
) {
    class Cell(val number: Int, val watched: Boolean, val status: ChartStatus, val score: Double? = null) {
        val available get() = status != ChartStatus.UPCOMING && status != ChartStatus.UNAVAILABLE
    }

    class Season(val number: Int, val cells: List<Cell>) {
        val watched = cells.count { it.watched }
        val total = cells.count { it.available }
        val pageCount = if (cells.isEmpty()) 0 else (cells.size - 1) / PAGE_SIZE + 1

        // Page by real rows rather than allocating gaps up to the largest episode number.
        fun page(index: Int): List<Cell> {
            if (index !in 0 until pageCount) return emptyList()
            val start = index * PAGE_SIZE
            return cells.subList(start, start + minOf(cells.size - start, PAGE_SIZE))
        }

        private companion object { const val PAGE_SIZE = 25 }
    }

    private val targets = HashMap<Cell, Episode>()
    fun target(cell: Cell): Episode? = targets[cell]

    val seasons: List<Season>

    init {
        // Count before filtering. A second occurrence with missing coordinates still makes an ID unsafe.
        val idCount = navigation.all.groupingBy { it.id }.eachCount()
        val listed = navigation.all.filter {
            it.hasExplicitSeason && it.hasExplicitEpisode && it.season >= 0 && it.episode >= 0
        }
        seasons = listed.groupBy { it.season }.toSortedMap().map { (season, rows) ->
            val cells = rows.groupBy { it.episode }.toSortedMap().map { (number, group) ->
                val episode = group.singleOrNull()
                val release = episode?.automaticReleaseAtMs
                when {
                    episode == null || episode.id.isBlank() || episode.id.trim() != episode.id ||
                        episode.id.any(Char::isISOControl) || idCount[episode.id] != 1 ||
                        !episode.matchesChartTitle(title) || release == Long.MAX_VALUE ->
                        Cell(number, false, ChartStatus.UNAVAILABLE)
                    release != null && release > nowMs -> Cell(number, false, ChartStatus.UPCOMING)
                    else -> {
                        val visible = navigation.visible(episode)
                        val score = navigation.score(episode, known)?.headline
                        val status = when {
                            !visible -> ChartStatus.HIDDEN
                            score == null -> ChartStatus.NO_SCORE
                            else -> ChartStatus.RATED
                        }
                        Cell(number, navigation.isWatched(episode), status, score).also { targets[it] = episode }
                    }
                }
            }
            Season(season, cells)
        }
    }
}

private val kitsuChartTitle = Regex("""kitsu:[1-9][0-9]{0,11}""")

/** A provider ID may be opaque. An explicit title:season:episode must agree with the full
 * parent ID and both listed coordinates before its watch mark can reveal a score. */
internal fun Episode.matchesChartTitle(title: String): Boolean {
    if (title.isBlank() || id == title) return false
    val head = id.substringBeforeLast(':', "")
    val seasonPart = head.substringAfterLast(':')
    val numberPart = id.substringAfterLast(':')
    // Kitsu also admits an absolute first-season number, as in animeReleaseTarget.
    if (head == title && kitsuChartTitle.matches(title)) {
        return season == 1 && episode in 1..999_999 && numberPart == episode.toString()
    }
    if (':' !in head || !seasonPart.all(Char::isDigit) || !numberPart.all(Char::isDigit)) {
        return !id.startsWith("$title:")
    }
    return head.substringBeforeLast(':') == title && seasonPart.toIntOrNull() == season &&
        numberPart.toIntOrNull() == episode
}
