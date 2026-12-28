package com.vortx.android.player

import com.vortx.android.engine.automaticSuccessor
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.EpisodeNavigation
import java.text.BreakIterator
import java.util.Locale

internal enum class BrowseRow { EPISODES, SEASONS, FINDER, COLLECTION, RELATED }

/** The fallback picker keeps its status and retry rows ahead of a lazily composed season. */
internal fun episodeMenuFocusIndex(
    choices: List<PlayerEpisodeChoice>, target: String?, headers: Int, firstHeader: Int,
): Int {
    if (target != null) {
        val jump = choices.indexOfFirst { it.episode.id == target }
        if (jump >= 0) return headers + jump
    }
    if (firstHeader >= 0) return firstHeader
    val first = choices.indexOfFirst { !it.selected }
    return if (first < 0) -1 else headers + first
}

internal data class BrowseFocus(val row: BrowseRow, val id: String)

internal data class PlayerBrowseIndex(
    val episodes: List<Episode>,
    val current: String?,
    val anchor: Int,
) {
    val seasons = episodes.map { it.season }.distinct()
    val byId = episodes.associateBy { it.id }

    // A transitory focus reveal never makes an unwatched synopsis searchable.
    fun navigation(season: Int, watched: Set<String>, protect: Boolean) =
        EpisodeNavigation(episodes, season, protect, watched, setOfNotNull(current))

    fun seasonStart(season: Int): Int =
        if (episodes.getOrNull(anchor)?.season == season) anchor else episodes.indexOfFirst { it.season == season }

    fun concealed(id: String, watched: Set<String>, protect: Boolean, focus: BrowseFocus?): Boolean =
        protect && id != current && id !in watched && focus != BrowseFocus(BrowseRow.EPISODES, id)

    companion object {
        fun build(
            detail: MetaDetail, playing: String?, ref: MediaRef?, selected: String?,
            nowMs: Long = System.currentTimeMillis(),
        ): PlayerBrowseIndex {
            val all = detail.videos.takeIf { detail.type == MediaType.SERIES }.orEmpty()
            val counts = all.groupingBy { it.id }.eachCount()
            val rows = all.filter {
                it.id.isNotBlank() && counts[it.id] == 1 && it.season >= 0 && it.episode >= 0 &&
                    it.hasExplicitEpisode
            }.sortedWith(compareBy({ it.season }, { it.episode }, { it.id }))
            val current = rows.find { it.id == playing }
                ?: if (ref?.isSeries == true && ref.season != null && ref.episode != null) {
                    rows.singleOrNull { it.season == ref.season && it.episode == ref.episode }
                } else if (playing == null) rows.find { it.id == selected } else null
            val next = current?.let { automaticSuccessor(all, it.id, nowMs) }
            val index = rows.indexOfFirst { it.id == next?.id }.takeIf { it >= 0 }
                ?: rows.indexOfFirst { it.id == current?.id }.coerceAtLeast(0)
            return PlayerBrowseIndex(rows, current?.id, index)
        }
    }
}

/// Real media IDs form stable focus keys when a late metadata refresh inserts
/// rows. Scroll position alone never reveals anything on a phone or tablet.
internal class PlayerBrowseRows(
    val index: PlayerBrowseIndex,
    collection: List<MetaItem>,
    related: List<MetaItem>,
    currentPartId: String? = null,
    includeFinder: Boolean = false,
) {
    private val keys = buildMap<BrowseRow, List<String>> {
        if (index.episodes.isNotEmpty()) put(BrowseRow.EPISODES, index.episodes.map { it.id })
        if (index.seasons.size > 1) put(BrowseRow.SEASONS, index.seasons.map(Int::toString))
        if (includeFinder && index.episodes.size > 1) put(BrowseRow.FINDER, listOf("find"))
        if (collection.isNotEmpty()) put(BrowseRow.COLLECTION, collection.map { it.id })
        if (related.isNotEmpty()) put(BrowseRow.RELATED, related.map { it.id })
    }
    val collectionAnchor = keys[BrowseRow.COLLECTION]?.let { ids ->
        val current = ids.indexOf(currentPartId)
        (current + 1).coerceAtMost(ids.lastIndex)
    } ?: 0
    val rows = keys.keys.toList()
    fun ids(row: BrowseRow) = keys[row].orEmpty()
    fun contains(cell: BrowseFocus) = cell.id in ids(cell.row)
    fun initial(): BrowseFocus? = rows.firstOrNull()?.let { first ->
        val at = when (first) {
            BrowseRow.EPISODES -> index.anchor
            BrowseRow.COLLECTION -> collectionAnchor
            else -> 0
        }
        BrowseFocus(first, ids(first)[at])
    }

    // The last dismissal leaves selection at the normal initial anchor, never a stale episode action.
    fun afterHidingRelated(card: BrowseFocus): BrowseFocus? {
        if (card.row != BrowseRow.RELATED || !contains(card)) return null
        val ids = ids(BrowseRow.RELATED)
        val index = ids.indexOf(card.id)
        return (ids.getOrNull(index + 1) ?: ids.getOrNull(index - 1))?.let { BrowseFocus(BrowseRow.RELATED, it) }
    }

    // null signals Up back to the transport controls.
    fun move(from: BrowseFocus?, x: Int, y: Int, episode: String?): BrowseFocus? {
        if (from == null || !contains(from)) return initial()
        val dest = rows.indexOf(from.row) + y
        if (dest < 0) return null
        val row = rows.getOrNull(dest) ?: return from
        val ids = ids(row)
        val i = when {
            row == from.row -> (ids.indexOf(from.id) + x).coerceIn(ids.indices)
            row == BrowseRow.EPISODES -> ids.indexOf(episode).takeIf { it >= 0 } ?: index.anchor
            row == BrowseRow.SEASONS -> ids.indexOf(index.byId[episode]?.season?.toString()).coerceAtLeast(0)
            else -> 0
        }
        return BrowseFocus(row, ids[i])
    }
}

internal object PlayerBrowseText {
    private val words = Regex("""[^\s\p{Z}]+""")
    private val publicId = Regex("""tt[0-9]{5,12}|(?:tmdb|kitsu|tvdb):[1-9][0-9]{0,11}""")

    fun teaser(description: String?): String {
        val first = words.findAll(description.orEmpty()).take(6).map { it.value }.toList()
        val head = first.take(5).joinToString(" ")
        if (head.length <= 56) return if (first.size > 5) "$head…" else head
        val iterator = BreakIterator.getCharacterInstance(Locale.ROOT).apply { setText(head) }
        repeat(56) { if (iterator.next() == BreakIterator.DONE) return if (first.size > 5) "$head…" else head }
        return head.take(iterator.current()) + if (iterator.current() < head.length || first.size > 5) "…" else ""
    }

    fun catalog(id: String, type: MediaType): String? {
        if (type != MediaType.MOVIE && type != MediaType.SERIES) return null
        val kind = if (type == MediaType.MOVIE) "movie" else "tv"
        val normalized = if (id.startsWith("tmdb:$kind:")) "tmdb:" + id.removePrefix("tmdb:$kind:") else id
        return normalized.takeIf { publicId.matches(it) }
    }

    fun related(items: List<MetaItem>, excluded: Set<String>): List<MetaItem> {
        val seen = excluded.toMutableSet()
        return items.asSequence().filter { item ->
            item.name.isNotBlank() && catalog(item.id, item.type)?.let(seen::add) == true
        }.take(24).toList()
    }
}
