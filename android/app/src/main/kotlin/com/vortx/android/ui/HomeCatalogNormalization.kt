package com.vortx.android.ui

import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.home.isHomeWatchRail
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.CatalogLayoutPolicy
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem

/** Stable Compose identity for one poster inside a rail. */
internal fun homeCatalogItemKey(item: MetaItem): String = "${item.type.name}|${item.id}"

/** Keep the first engine-ranked occurrence of each type/id identity without reordering survivors. */
internal fun normalizeHomeItems(items: List<MetaItem>): List<MetaItem> =
    items.distinctBy(::homeCatalogItemKey)

/**
 * One normalization boundary shared by phone and TV Home. Catalog ids are Compose row keys, so a
 * duplicate must be removed before either LazyColumn sees it. First-wins preserves engine rank.
 */
internal fun normalizeHomeCatalogs(catalogs: List<Catalog>): List<Catalog> =
    catalogs.distinctBy { it.id }.map { catalog ->
        val items = normalizeHomeItems(catalog.items)
        if (items.size == catalog.items.size) catalog else catalog.copy(items = items)
    }

/**
 * The insertion index in [catalogs] where the Collections hub belongs, derived from the Customize-Home rail
 * [order]. The hub is not a catalog, so it cannot ride `HomeRailPreferences.arrange`; instead it slots right
 * after the last catalog whose rail is ordered before COLLECTIONS_HUB (Continue Watching is always pinned
 * first). Lets the phone + TV Home place the hub at its user-chosen slot instead of a hardcoded top pin.
 */
internal fun collectionsHubSlot(catalogs: List<Catalog>, order: List<HomeRail>): Int {
    val hubRank = order.indexOf(HomeRail.COLLECTIONS_HUB)
    if (hubRank < 0) return catalogs.size
    var index = 0
    for (catalog in catalogs) {
        if (isHomeWatchRail(catalog.id)) {
            index++
            continue
        }
        val rank = order.indexOf(HomeRail.forCatalog(catalog))
        if (rank in 0 until hubRank) index++ else break
    }
    return index
}

/** One Home LazyColumn row: an add-on / client catalog, or the Collections hub band placed at its slot. */
internal sealed interface HomeRowItem {
    data class CatalogRow(
        val catalog: Catalog, val releases: com.vortx.android.home.HomeReleaseDay? = null,
        val style: HomeRowStyle? = null,
    ) : HomeRowItem {
        val key = if (CatalogLayoutPolicy.isAddonCatalog(catalog)) HomeLayout.rowKey(catalog.id) else catalog.id
    }
    data class FolderRow(
        val folder: HomeLayout.Folder, val members: List<Catalog>, val covers: List<MetaItem> = emptyList(),
    ) : HomeRowItem
    data object HubRow : HomeRowItem
    /** "For you" heading with Tune, right above the first For You row. */
    data object ForYouHeader : HomeRowItem
    /** "Tell VortX what you like", at For You's slot when the profile has no interests to build rows from. */
    data object ForYouInvite : HomeRowItem
}

/**
 * Put the For You heading before the first For You row, or, with no For You rows and [showInvite], the
 * invite at For You's slot in the Customize-Home [order] (after Continue Watching and any section ordered
 * before it). Shared by phone and TV Home, like the hub slot.
 */
internal fun homeRowsWithForYou(rows: List<HomeRowItem>, order: List<HomeRail>, showInvite: Boolean): List<HomeRowItem> {
    val first = rows.indexOfFirst { it is HomeRowItem.CatalogRow && HomeRail.forCatalog(it.catalog) == HomeRail.FOR_YOU }
    if (first >= 0) return rows.toMutableList().apply { add(first, HomeRowItem.ForYouHeader) }
    if (!showInvite) return rows
    val rank = order.indexOf(HomeRail.FOR_YOU).takeIf { it >= 0 } ?: return rows
    var slot = 0
    for (row in rows) {
        val before = when (row) {
            is HomeRowItem.CatalogRow -> isHomeWatchRail(row.catalog.id) ||
                order.indexOf(HomeRail.forCatalog(row.catalog)) in 0 until rank
            HomeRowItem.HubRow -> order.indexOf(HomeRail.COLLECTIONS_HUB) in 0 until rank
            else -> false
        }
        if (before) slot++ else break
    }
    return rows.toMutableList().apply { add(slot, HomeRowItem.ForYouInvite) }
}

/** Interleave the hub band into the catalog list at [hubSlot] (null hides it). Shared by phone + TV Home. */
internal fun homeRowsWithHub(catalogs: List<Catalog>, hubSlot: Int?): List<HomeRowItem> = buildList {
    catalogs.forEachIndexed { index, catalog ->
        if (hubSlot != null && index == hubSlot) add(HomeRowItem.HubRow)
        add(HomeRowItem.CatalogRow(catalog))
    }
    if (hubSlot != null && hubSlot >= catalogs.size) add(HomeRowItem.HubRow)
}

/** Stable Compose key for a [HomeRowItem]. The hub keeps its historical key so its position animates. */
internal fun homeRowKey(row: HomeRowItem): String = when (row) {
    is HomeRowItem.CatalogRow -> row.key
    is HomeRowItem.FolderRow -> row.folder.id
    HomeRowItem.HubRow -> "vortx.home.collectionsHub"
    HomeRowItem.ForYouHeader -> "vortx.home.forYou.header"
    HomeRowItem.ForYouInvite -> "vortx.home.forYou.invite"
}

/** Insert a disclosure at the first real member, without creating a synthetic title or catalogue request. */
internal fun homeRowsWithFolders(rows: List<HomeRowItem>, layout: HomeLayout, expanded: String?): List<HomeRowItem> {
    if (layout.folders.isEmpty() && layout.hidden.isEmpty()) return rows
    val catalogs = rows.filterIsInstance<HomeRowItem.CatalogRow>().filter { CatalogLayoutPolicy.isAddonCatalog(it.catalog) }
    val members = hashMapOf<String, HomeRowItem.FolderRow>()
    val visible = hashSetOf<String>()
    layout.sections(catalogs) { it.key }.forEach { section ->
        section.rows.mapTo(visible) { it.key }
        val folder = section.folder ?: return@forEach
        val header = HomeRowItem.FolderRow(folder, section.rows.map { it.catalog })
        section.rows.forEach { members[it.key] = header }
    }
    val seen = hashSetOf<String>()
    return buildList {
        for (row in rows) {
            // A local edit can reach Compose one frame before the new admitted list.
            if (row is HomeRowItem.CatalogRow && CatalogLayoutPolicy.isAddonCatalog(row.catalog) && row.key !in visible) continue
            val header = (row as? HomeRowItem.CatalogRow)?.key?.let(members::get)
            if (header == null) add(row)
            else if (seen.add(header.folder.id)) {
                add(header)
                if (expanded == header.folder.id) header.members.forEach { add(HomeRowItem.CatalogRow(it)) }
            }
        }
    }
}

internal fun homeFolderReturnIndex(rows: List<HomeRowItem>, id: String): Int? =
    rows.indexOfFirst { it is HomeRowItem.FolderRow && it.folder.id == id }.takeIf { it >= 0 }

/** A folded final catalogue is still the pagination boundary, even if no poster is currently composed. */
internal fun homePagingIndex(rows: List<HomeRowItem>): Int =
    rows.indexOfLast { it is HomeRowItem.CatalogRow || it is HomeRowItem.FolderRow }
