package com.vortx.android.home

import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.model.permitsPublicRelease
import com.vortx.android.model.previewFacts
import com.vortx.android.ui.HomeRowItem
import java.net.URI
import java.time.Clock

private const val SHELF_PREFIX = "vortx.home.discover."
private const val SHELF_SIZE = 20

internal fun isHomeProjectedShelf(id: String) = isHomeReleaseRail(id) || id.startsWith(SHELF_PREFIX)

private val coordinate = Regex("[a-zA-Z0-9][a-zA-Z0-9._:-]{0,95}")

/** A catalogue URL may point to a personal installation even when its display name looks ordinary. */
internal fun publicDiscoverCatalogue(id: String, title: String, type: String?, genre: String? = null): Boolean {
    if (!GroupPool.ordinaryCatalogue(id, title, type)) return false
    val origin = id.substringBeforeLast("|$type|", "")
    val catalogue = id.substringAfterLast("|$type|", "")
    if (!coordinate.matches(catalogue) || !HomeLayout.validName(catalogue) ||
        genre != null && (!HomeLayout.validName(genre) || !GroupPool.ordinaryCatalogue(id, genre, type))) return false
    val uri = try { URI(origin) } catch (_: java.net.URISyntaxException) { return false }
    val host = uri.host?.lowercase()?.trimEnd('.') ?: return false
    return uri.scheme.equals("https", true) && uri.rawPath == "/manifest.json" && uri.rawUserInfo == null &&
        uri.rawQuery == null && uri.rawFragment == null && uri.port in setOf(-1, 443) &&
        '.' in host && host.last().isLetter() &&
        host.substringAfterLast('.') !in setOf("local", "lan", "internal", "localhost", "localdomain", "home", "arpa")
}

private class Candidate(val source: Catalog, val item: MetaItem)

/** Only the visible, expanded board may contribute. Retain source cards and never consume a page token. */
internal fun projectDiscoverShelves(
    rows: List<HomeRowItem>, saved: List<SavedDiscoverDraw>, snapshot: RecommendationSnapshot, region: String?,
    clock: () -> Clock, visible: (String) -> Boolean, current: () -> Boolean, accepts: (Catalog, MetaItem) -> Boolean,
): List<HomeRowItem> {
    val selected = saved.filter { it.home && it.valid() && GroupPreview.publicLabel(it.name, HomeLayout::validName) }
    fun live() = current() && snapshot.owner.current()
    if (selected.isEmpty() || !live()) return rows
    val now = clock().let { Clock.fixed(it.instant(), it.zone) }
    val candidates = linkedMapOf<String, Candidate?>()
    var slot = -1
    for ((index, row) in rows.withIndex()) {
        if (row !is HomeRowItem.CatalogRow || row.releases != null || !visible(row.key)) continue
        val catalog = row.catalog
        if (!CatalogLayoutPolicy.isAddonCatalog(catalog) || catalog.readOnly ||
            catalog.engineIndex == null && catalog.pageGeneration == null ||
            !publicDiscoverCatalogue(catalog.id, catalog.title, catalog.type)) continue
        if (slot < 0) slot = index
        if (!live()) return rows
        for ((n, item) in snapshot.related(catalog.items).withIndex()) {
            if (n % 64 == 0 && !current()) return rows
            val id = item.publicHomeTitleKey() ?: HomeProjection.identity(item.type.id, item.id.removePrefix("imdb:")) ?: continue
            val first = candidates[id]
            if (first == null && id in candidates) continue
            val evidence = item.groupPreview
            val facts = item.previewFacts
            val prior = first?.item
            if (item.type.id != catalog.type || evidence == null || evidence.sensitive || !evidence.visibleIn(region) ||
                facts == null || !facts.eligibleType || facts.restricted || item.liveEvidence ||
                item.inferredEditorialType || item.serverTitleOnly || item.watched || item.progress != null ||
                item.resumeSeconds != null || item.preferredEpisode != null || item.continueWatchingActivityAtMillis != null ||
                item.continueWatchingAdmission != null || item.continueWatchingPermit != null || item.continueWatchingUnavailableMessage != null ||
                item.name == item.id || !GroupPreview.publicLabel(item.name, HomeLayout::validName) ||
                item.genres.any { !GroupPreview.publicLabel(it) } || !accepts(catalog, item) ||
                prior != null && (prior.name != item.name || prior.description != item.description || prior.genres != item.genres ||
                    prior.previewFacts != facts || prior.groupPreview != evidence)) {
                candidates[id] = null
            } else if (first == null) candidates[id] = Candidate(catalog, item)
        }
    }
    if (slot < 0 || !live()) return rows
    val matches = candidates.values.filterNotNull()
    val additions = mutableListOf<HomeRowItem.CatalogRow>()
    for (entry in selected) {
        val chosen = mutableListOf<Candidate>()
        for ((index, candidate) in matches.withIndex()) {
            if (index % 64 == 0 && !current()) return rows
            if (entry.query.matches(candidate.item, now, strict = true) && entry.query.permitsPublicRelease(candidate.item, now))
                chosen.add(candidate)
            if (chosen.size == SHELF_SIZE) break
        }
        if (chosen.isEmpty()) continue
        val key = SHELF_PREFIX + HomeLayout.ownerKey(snapshot.owner.slot, entry.name)
        val shelf = Catalog(key, entry.name, chosen.map { it.item })
        val publication = HomeProjectedShelf(shelf, chosen.map { it.source }, snapshot.owner.native) { source, item ->
            val time = clock()
            live() && accepts(source, item) && entry.query.matches(item, time, strict = true) &&
                entry.query.permitsPublicRelease(item, time)
        }
        additions.add(HomeRowItem.CatalogRow(shelf, publication))
    }
    if (additions.isEmpty() || !live()) return rows
    // Do not insert a generated row inside an expanded folder.
    val source = (rows[slot] as HomeRowItem.CatalogRow).catalog
    val folder = rows.indexOfFirst { it is HomeRowItem.FolderRow && it.members.any { member -> member === source } }
    return rows.toMutableList().apply { addAll(if (folder >= 0) folder else slot, additions) }
}
