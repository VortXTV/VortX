package com.vortx.android.ui.episodes

import com.vortx.android.model.AlternateOrder
import com.vortx.android.model.Episode
import com.vortx.android.model.EpisodeNumbering
import com.vortx.android.model.MetaDetail

/** Indices are bound to the complete catalogue stamp, not to the current sort, filter or season. */
internal data class OrderLink(val order: AlternateOrder, val provider: List<Int>, val alternate: List<Int>)

internal data class OrderBook(val stamp: String = "", val links: List<OrderLink> = emptyList())

internal class EpisodeOrderReview(
    val proof: EpisodeNumbering, val order: AlternateOrder, val book: OrderBook,
) {
    val provider = proof.provider
    val alternate = proof.orders[order].orEmpty()
    private val providerIds = provider.mapTo(hashSetOf()) { it.id }
    private val alternateIds = proof.orders.mapValues { (_, rows) -> rows.mapTo(hashSetOf()) { it.id } }

    // Where the provider reuses the exact record in two orders, that row cannot be reassigned.
    // Distinct records need an explicit choice for every leg, even when their numbers coincide.
    private fun valid(link: OrderLink): Boolean {
        val other = proof.orders[link.order] ?: return false
        val a = link.provider
        val b = link.alternate
        if (minOf(a.size, b.size) != 1 || a != a.distinct().sorted() || b != b.distinct().sorted() ||
            a.any { it !in provider.indices } || b.any { it !in other.indices }) return false
        val shared = a.any { provider[it].id in alternateIds.getValue(link.order) } ||
            b.any { other[it].id in providerIds }
        return !shared || a.size == 1 && b.size == 1 && provider[a.first()].id == other[b.first()].id
    }

    private fun validBook(): Boolean {
        if (book.links.isEmpty()) return book.stamp.isEmpty()
        if (book.stamp != proof.stamp) return false
        val left = hashSetOf<Pair<AlternateOrder, Int>>()
        val right = hashSetOf<Pair<AlternateOrder, Int>>()
        return book.links.all { row ->
            valid(row) && row.provider.all { left.add(row.order to it) } &&
                row.alternate.all { right.add(row.order to it) }
        }
    }

    val stale = alternate.isEmpty() || !validBook()
    val links = if (stale) emptyList() else book.links.filter { it.order == order }
    private val providers = buildMap { for (link in links) for (i in link.provider) put(i, link) }
    private val alternates = buildMap { for (link in links) for (i in link.alternate) put(i, link) }

    fun lookup(fromProvider: Boolean, index: Int): OrderLink? = if (fromProvider) providers[index] else alternates[index]

    private val freeProvider = provider.indices.any { it !in providers && provider[it].id !in alternateIds[order].orEmpty() }
    private val freeAlternate = alternate.indices.any { it !in alternates && alternate[it].id !in providerIds }

    fun canComplete(fromProvider: Boolean, chosen: List<Int>): Boolean {
        fun shared(i: Int) = if (fromProvider) provider[i].id in alternateIds.getValue(order)
            else alternate[i].id in providerIds
        if (chosen.isEmpty()) return true
        if (chosen.any(::shared)) return chosen.size == 1
        return if (fromProvider) freeAlternate else freeProvider
    }

    fun adjacent(fromProvider: Boolean, index: Int, delta: Int): Int? {
        val rows = if (fromProvider) provider else alternate
        if (stale || index !in rows.indices || delta != 1 && delta != -1) return null
        return (index + delta).takeIf { it in rows.indices }
    }

    fun add(left: List<Int>, right: List<Int>): OrderBook? {
        if (stale || left.any { it in providers } || right.any { it in alternates }) return null
        val link = OrderLink(order, left.sorted(), right.sorted())
        return if (!valid(link)) null else OrderBook(proof.stamp, book.links + link)
    }

    fun remove(link: OrderLink): OrderBook? {
        if (links.none { it === link }) return null
        return if (book.links.size == 1) reset() else book.copy(links = book.links - link)
    }

    fun reset() = OrderBook()

    /** A confirmation can add one group, remove one group, or clear this title. Never replace a group in place. */
    fun permits(next: OrderBook): Boolean {
        if (next == reset()) return book.links.isNotEmpty()
        if (stale) return false
        return when (next.links.size - book.links.size) {
            1 -> next.links.last().let { add(it.provider, it.alternate) == next }
            -1 -> {
                val removed = book.links.indices.firstOrNull { book.links[it] != next.links.getOrNull(it) }
                removed != null && remove(book.links[removed]) == next
            }
            else -> false
        }
    }

    /** Navigation returns only the original episode card. Never return an alternate playback identity. */
    fun target(link: OrderLink, position: Int, detail: MetaDetail): Episode? {
        if (providers[position] !== link || !proof.matches(detail)) return null
        return detail.videos.singleOrNull { it.id == provider[position].id }
    }
}

private val seasonAndEpisode = Regex("""(?:[sс]\s*)?([0-9]+)\s*[exэх]\s*([0-9]+)""")

/** Search only numbers. Neither a hidden title nor an alternate provider synopsis can become a hit. */
internal fun EpisodeOrderReview.find(fromProvider: Boolean, query: String): List<Int> {
    val rows = if (fromProvider) provider else alternate
    val input = query.trim().lowercase()
    if (input.isEmpty()) return rows.indices.toList()
    val pair = seasonAndEpisode.matchEntire(input)
    val season = if (pair == null) null else pair.groupValues[1].toIntOrNull() ?: return emptyList()
    val number = (pair?.groupValues?.get(2) ?: input.removePrefix("#").removePrefix("№").trim()).toIntOrNull() ?: return emptyList()
    return rows.indices.filter { rows[it].number == number && (season == null || rows[it].season == season) }
}

internal data class OrderSelection(val provider: List<Int> = emptyList(), val alternate: List<Int> = emptyList()) {
    fun toggle(review: EpisodeOrderReview, fromProvider: Boolean, index: Int): OrderSelection? {
        val rows = if (fromProvider) review.provider else review.alternate
        if (review.stale || index !in rows.indices || review.lookup(fromProvider, index) != null) return null
        val selected = if (fromProvider) provider else alternate
        val next = if (index in selected) selected - index else selected + index
        val updated = if (fromProvider) copy(provider = next) else copy(alternate = next)
        if (updated.provider.isEmpty() || updated.alternate.isEmpty()) {
            if (!review.canComplete(fromProvider, next)) return null
        } else if (review.add(updated.provider, updated.alternate) == null) return null
        return updated
    }
}
