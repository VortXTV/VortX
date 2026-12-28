package com.vortx.android.home

import com.vortx.android.model.Catalog

/**
 * The one Home catalog identity every platform shares (test-fixtures/catalog-key.json): the add-on's
 * transport URL, the catalog type and the catalog id joined by [SEPARATOR], kept exactly as the add-on
 * wrote them. Apple builds the same string in CoreBridge.catalogKey, and the synced profile fields
 * `hiddenCatalogs` and `catalogOrder` hold these keys, so nothing here may normalise case or encoding.
 */
object CatalogLayoutKey {
    const val SEPARATOR = "|"

    fun of(base: String, type: String, id: String): String = "$base$SEPARATOR$type$SEPARATOR$id"

    /**
     * The index in [bases] of the add-on that owns [key]: the longest transport URL that the key starts
     * with and that the separator follows. Splitting on the first separator is wrong, because configured
     * add-on URLs can hold the separator themselves.
     */
    fun ownerIndex(key: String, bases: List<String>): Int? = bases.withIndex()
        .filter { (_, base) -> base.isNotEmpty() && key.startsWith(base + SEPARATOR) }
        .maxByOrNull { (_, base) -> base.length }
        ?.index
}

/**
 * Apple's Home board rule (CoreBridge.prepareNativeLegacyBoard), shared so Android Home and both
 * Customize screens order and hide catalogs exactly as Apple does.
 */
object CatalogLayoutPolicy {
    /** Hidden keys drop out; saved keys lead in saved order (the first copy wins); the rest keep [keys] order. */
    fun arrangeKeys(keys: List<String>, hidden: Set<String>, order: List<String>): List<String> =
        arrange(keys, hidden, order) { it }

    fun <T> arrange(rows: List<T>, hidden: Set<String>, order: List<String>, keyOf: (T) -> String): List<T> {
        val ranks = ranks(order)
        return rows.filterNot { keyOf(it) in hidden }
            .withIndex()
            .sortedWith(compareBy<IndexedValue<T>> { ranks[keyOf(it.value)] ?: Int.MAX_VALUE }.thenBy { it.index })
            .map { it.value }
    }

    /** Each add-on's catalogs together in add-on order; catalogs of an add-on that is gone keep their order last. */
    fun groupedByAddon(keys: List<String>, bases: List<String>): List<String> = keys.withIndex()
        .sortedWith(compareBy<IndexedValue<String>> { CatalogLayoutKey.ownerIndex(it.value, bases) ?: Int.MAX_VALUE }
            .thenBy { it.index })
        .map { it.value }

    /** Move one key within [keys]; null when either position is out of range or nothing would change. */
    fun moving(keys: List<String>, from: Int, to: Int): List<String>? {
        if (from !in keys.indices || to !in keys.indices || from == to) return null
        return keys.toMutableList().apply { add(to, removeAt(from)) }
    }

    /**
     * The order to save after an edit of the [visible] list. Keys saved earlier for catalogs this device
     * cannot see right now (an add-on still loading, or one turned off for this profile) keep their
     * relative order after the visible ones, so an edit here never throws away another device's choice.
     */
    fun savedOrder(visible: List<String>, previous: List<String>): List<String> {
        val shown = visible.toSet()
        return (visible + previous.filterNot { it in shown }).distinct()
    }

    /** Home rows after the layout, and how many add-on catalog rows the layout took off Home. */
    data class Applied(val rows: List<Catalog>, val hiddenCount: Int)

    /**
     * Apply [layout] to Home. Only add-on catalog rows are hidden or reordered, and they reorder among the
     * slots add-on catalogs already hold, so Continue Watching and every client rail keep their places.
     */
    fun applyToHome(rows: List<Catalog>, layout: CatalogLayout): Applied {
        if (layout.isEmpty) return Applied(rows, 0)
        val catalogRows = rows.filter(::isAddonCatalog)
        val arranged = arrange(catalogRows, layout.hidden, layout.order) { it.id }
        var next = 0
        val laidOut = rows.mapNotNull { row -> if (isAddonCatalog(row)) arranged.getOrNull(next++) else row }
        return Applied(laidOut, catalogRows.size - arranged.size)
    }

    fun isAddonCatalog(row: Catalog): Boolean =
        !isHomeWatchRail(row.id) && HomeRail.forCatalog(row) == HomeRail.ADDON_CATALOGS

    private fun ranks(order: List<String>): Map<String, Int> {
        val ranks = HashMap<String, Int>(order.size)
        order.forEachIndexed { index, key -> ranks.putIfAbsent(key, index) }
        return ranks
    }
}

/** One profile's Home catalog layout: the synced `hiddenCatalogs` and `catalogOrder` fields. */
data class CatalogLayout(val hidden: Set<String> = emptySet(), val order: List<String> = emptyList()) {
    val isEmpty: Boolean get() = hidden.isEmpty() && order.isEmpty()
}

/** Local folder order and visibility are applied only to the profile's existing add-on slots. */
internal fun HomeLayout.applyHomeLayout(rows: List<Catalog>) = applyHomeLayout(rows, emptyMap())

internal fun HomeLayout.applyHomeLayout(rows: List<Catalog>, filtered: Map<String, Catalog>): List<Catalog> {
    if (folders.isEmpty() && order.isEmpty() && pinned.isEmpty() && hidden.isEmpty() && genres.isEmpty()) return rows
    // The shared board also feeds Live. Never let its unfiltered posters or page handle enter a filtered Home slot.
    val admitted = rows.filter(CatalogLayoutPolicy::isAddonCatalog).map { row ->
        val id = HomeLayout.rowKey(row.id)
        if (id !in genres) row else filtered[id]?.takeIf { it.id == row.id }
            ?: Catalog(row.id, row.title, emptyList(), type = row.type)
    }
    val arranged = sections(admitted) { HomeLayout.rowKey(it.id) }.flatMap { it.rows }
    var next = 0
    return rows.mapNotNull { row -> if (CatalogLayoutPolicy.isAddonCatalog(row)) arranged.getOrNull(next++) else row }
}
