package com.vortx.android.ui.components

import com.vortx.android.model.Episode
import com.vortx.android.model.browseRelease
import com.vortx.android.ratings.EpisodeScores
import java.text.Normalizer
import java.time.Instant
import java.util.Locale

internal enum class EpisodeOrder { ASCENDING, DESCENDING, RATING, UNWATCHED, OLDEST, NEWEST }

/** The input remains the owner's list. These projections are only for browsing. */
internal class EpisodeNavigation(
    val all: List<Episode>,
    val season: Int,
    private val protect: Boolean = false,
    private val watched: Set<String> = emptySet(),
    private val revealed: Set<String> = emptySet(),
    private val scores: Map<Int, EpisodeScores> = emptyMap(),
    private val hideSynopsis: Boolean = false,
) {
    val natural = all.filter { it.season == season }.sortedBy { it.episode }
    val canRate = scores.isNotEmpty() && natural.any { score(it) != null }

    fun isWatched(episode: Episode) = episode.id in watched
    fun visible(episode: Episode) = !protect || isWatched(episode) || episode.id in revealed

    fun synopsis(episode: Episode) = episode.overview?.takeIf { !hideSynopsis && visible(episode) }

    fun score(episode: Episode, known: Map<Int, Map<Int, EpisodeScores>> = emptyMap()): EpisodeScores? {
        if (!visible(episode)) return null
        val seasonScores = if (episode.season == season && scores.isNotEmpty()) scores
            else known[episode.season] ?: return null
        return seasonScores[episode.episode]?.takeIf { row ->
            row.headline?.let { it.isFinite() && it > 0 && it <= 10 } == true
        }
    }

    fun retainScores(known: MutableMap<Int, Map<Int, EpisodeScores>>) {
        if (scores.isNotEmpty()) known[season] = scores
    }

    fun ordered(order: EpisodeOrder): List<Episode> = when (order) {
        EpisodeOrder.ASCENDING -> natural
        EpisodeOrder.DESCENDING -> natural.sortedByDescending { it.episode }
        EpisodeOrder.RATING -> if (canRate) natural.sortedByDescending { score(it)?.headline } else natural
        EpisodeOrder.UNWATCHED -> natural.sortedBy(::isWatched)
        EpisodeOrder.OLDEST, EpisodeOrder.NEWEST -> {
            // Parse once per row. The stable sort leaves ties and undated rows in episode order.
            val dates = natural.map { it to it.browseRelease() }
            val byDate = if (order == EpisodeOrder.OLDEST) naturalOrder<Instant>() else reverseOrder()
            dates.sortedWith(compareBy(nullsLast(byDate)) { it.second }).map { it.first }
        }
    }
}

/** Keep an explicit jump or resume card anchored by ID across list, grid and page reordering. */
internal fun episodeOrderTarget(rows: List<Episode>, restored: String?, selected: String?): String? =
    restored?.takeIf { id -> rows.any { it.id == id } }
        ?: selected?.takeIf { id -> rows.any { it.id == id } }
        ?: rows.firstOrNull()?.id

internal data class EpisodeRange(val first: Int, val last: Int, val target: Episode)

/** Construct only when the finder opens. Hidden metadata never enters the text index. */
internal class EpisodeFinderIndex(navigation: EpisodeNavigation, order: EpisodeOrder = EpisodeOrder.ASCENDING) {
    private val counts = navigation.all.groupingBy { it.id }.eachCount()
    private fun unique(row: Episode) = row.id.isNotBlank() && counts[row.id] == 1
    private val all = navigation.all.filter(::unique)
    private val natural = navigation.natural.filter(::unique)
    private val season = if (order == EpisodeOrder.ASCENDING) natural else navigation.ordered(order).filter(::unique)
    private val searchable = season.filter(navigation::visible).associate { row ->
        row.id to (fold(row.title) + "\n" + fold(navigation.synopsis(row).orEmpty()))
    }
    val ranges: List<EpisodeRange> = if (season.size <= 100) emptyList() else {
        val end = natural.last().episode.toLong()
        natural.asSequence().filter { it.hasExplicitEpisode && it.episode > 0 }
            .distinctBy { (it.episode - 1) / 100 }
            .map { row ->
                val start = (row.episode - 1) / 100 * 100 + 1
                EpisodeRange(start, minOf(start + 99L, end).toInt(), row)
            }.toList()
    }

    fun find(query: String): List<Episode> {
        val text = fold(query.trim())
        if (text.isEmpty()) return season
        val address = standard.matchEntire(text) ?: compact.matchEntire(text)
        if (address != null) {
            val s = address.groupValues[1].toIntOrNull() ?: return emptyList()
            val e = address.groupValues[2].toIntOrNull() ?: return emptyList()
            return all.filter { it.hasExplicitSeason && it.hasExplicitEpisode && it.season == s && it.episode == e }
        }
        if (text.startsWith('#')) {
            val e = text.drop(1).trim().toIntOrNull()?.takeIf { it >= 0 } ?: return emptyList()
            return season.filter { it.hasExplicitEpisode && it.episode == e }
        }
        val number = text.toIntOrNull()?.takeIf { it >= 0 }
        val matches = season.filter {
            (number != null && it.hasExplicitEpisode && (it.episode == number || text in it.episode.toString())) ||
                searchable[it.id]?.contains(text) == true
        }
        return if (number == null) matches else matches.sortedByDescending { it.hasExplicitEpisode && it.episode == number }
    }

    private companion object {
        val standard = Regex("""s\s*([0-9]+)\s*e\s*([0-9]+)""")
        val compact = Regex("""([0-9]+)\s*x\s*([0-9]+)""")
        val marks = Regex("""\p{M}+""")
        fun fold(value: String) = Normalizer.normalize(value.lowercase(Locale.ROOT), Normalizer.Form.NFD)
            .replace(marks, "")
    }
}

/** A retained click from an old dialog must not navigate a new visit, even after switching back. */
internal class EpisodeVisit(
    private val viewer: Any?, private val path: Any, val title: String, private val season: Int,
    private val ratings: MutableMap<Int, Map<Int, EpisodeScores>> = mutableMapOf(),
) {
    // Shared only across seasons of this mounted title and viewer. No user progress is retained.
    fun observeScores(navigation: EpisodeNavigation) {
        if (mounted && navigation.season == season) navigation.retainScores(ratings)
    }

    fun scoreSnapshot() = if (mounted) ratings.toMap() else emptyMap()

    private var mounted = true
    fun retire() { mounted = false }
    fun current(viewer: Any?, path: Any, title: String, season: Int) =
        mounted && this.viewer === viewer && this.path === path && this.title == title && this.season == season
}
