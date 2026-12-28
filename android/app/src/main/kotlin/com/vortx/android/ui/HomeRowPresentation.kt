package com.vortx.android.ui

import com.vortx.android.home.CatalogLayoutPolicy
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRank
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.home.isHomeReleaseRail
import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.net.URI
import java.net.URISyntaxException
import java.time.DateTimeException
import java.time.LocalDate
import java.time.OffsetDateTime

private fun Catalog.ordinaryRow() = !readOnly && !isHomeReleaseRail(id) &&
    CatalogLayoutPolicy.isAddonCatalog(this) && (type == MediaType.MOVIE.id || type == MediaType.SERIES.id)

private fun MetaItem.ordinaryTitle(region: String?) = !serverTitleOnly && !inferredEditorialType && !liveEvidence &&
    preferredEpisode == null && continueWatchingPermit == null && continueWatchingAdmission == null &&
    continueWatchingActivityAtMillis == null && continueWatchingUnavailableMessage == null &&
    id.isNotBlank() && (type == MediaType.MOVIE || type == MediaType.SERIES) &&
    groupPreview?.let { !it.sensitive && it.visibleIn(region) } != false

private val displayYear = Regex("""([1-9][0-9]{3})(?:\s*[-–—]\s*(?:[0-9]{4})?)?""")

/** A year is a sorting hint only. It never becomes a release or availability claim. */
private fun MetaItem.sortDate(): LocalDate? {
    val value = previewRelease
    if (value != null && value.length in 10..40) {
        try {
            val date = if (value.length == 10) LocalDate.parse(value) else OffsetDateTime.parse(value).toLocalDate()
            if (date.year in 1000..9999) return date
        } catch (_: DateTimeException) { /* Some providers send a range or a non-date here. */ }
    }
    val raw = year?.takeIf { it.length <= 32 }?.trim() ?: return null
    val start = displayYear.matchEntire(raw)?.groupValues?.get(1)?.toInt() ?: return null
    return LocalDate.of(start, 1, 1)
}

private fun List<MetaItem>.ranked(rank: HomeRank, region: String?): List<MetaItem> {
    if (rank == HomeRank.PROVIDER || size < 2) return this
    // Only ordinary title slots move. Stable ties and undated titles retain provider order.
    val slots = indices.filter { this[it].ordinaryTitle(region) }
    if (slots.size < 2) return this
    val dates = if (rank == HomeRank.LATEST) reverseOrder<LocalDate>() else naturalOrder()
    val titles = slots.map { this[it] to this[it].sortDate() }.sortedWith(compareBy(nullsLast(dates)) { it.second })
    return toMutableList().apply { slots.forEachIndexed { index, slot -> this[slot] = titles[index].first } }
}

/** Only expanded, already visible rows participate. Headers, special rails and future pages never claim IDs. */
internal fun projectHomeRows(rows: List<HomeRowItem>, layout: HomeLayout, region: String? = null): List<HomeRowItem> {
    if (!layout.hideRepeats && layout.rowStyles.isEmpty() && layout.folders.isEmpty()) return rows
    val seen = if (layout.hideRepeats) hashSetOf<String>() else null
    return rows.mapNotNull { row ->
        if (row is HomeRowItem.FolderRow) return@mapNotNull row.copy(covers = homeFolderCovers(row.members, region))
        if (row !is HomeRowItem.CatalogRow || row.releases != null || !row.catalog.ordinaryRow()) return@mapNotNull row
        val source = row.catalog
        val style = layout.rowStyles[row.key] ?: if (seen != null) HomeRowStyle() else return@mapNotNull row
        val kept = if (seen == null) source.items else source.items.filter {
            !it.ordinaryTitle(region) || seen.add(homeCatalogItemKey(it))
        }
        if (kept.isEmpty() && source.items.isNotEmpty() && !source.hasNextPage &&
            !source.pageLoading && source.statusMessage == null) return@mapNotNull null
        // An invisible last page can leave the same tile at the end. Keep its original cursor actionable.
        val prompt = source.pagePrompt ?: CatalogPagePrompt.CONTINUE.takeIf {
            source.hasNextPage && kept.lastOrNull() !== source.items.lastOrNull()
        }
        val items = kept.ranked(style.rank, region)
        val shown = if (items == source.items) source else source.copy(items = items, pagePrompt = prompt)
        row.copy(catalog = shown, style = style)
    }
}

private val otherArtwork = Regex(
    """(?:^|/)(?:episodes?|stills?|screenshots?|thumbnails?|backdrops?|backgrounds?|logos?)(?:[/_.-]|$)""",
    RegexOption.IGNORE_CASE,
)

private fun MetaItem.hasCover(): Boolean {
    val url = poster ?: return false
    if (url.length !in 9..2048 || !url.startsWith("https://") || !HomeLayout.validLabel(name) ||
        !posterShape.isNullOrBlank() && !posterShape.equals("poster", ignoreCase = true)) return false
    val uri = try { URI(url) } catch (_: URISyntaxException) { return false }
    if (uri.host == null || uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null ||
        uri.path.isNullOrBlank() || otherArtwork.containsMatchIn(uri.path)) return false
    fun aliases(other: String?): Boolean {
        if (other.isNullOrBlank() || other.length > 4096) return false
        val path = other.trim().substringBefore('?').substringBefore('#')
        return try { URI(path).normalize() == uri.normalize() } catch (_: URISyntaxException) { false }
    }
    return !aliases(background) && !aliases(logo)
}

/** Prefer one cover per member before filling spare slots. Never use episode stills or backdrops. */
internal fun homeFolderCovers(members: List<Catalog>, region: String? = null): List<MetaItem> {
    val covers = mutableListOf<MetaItem>()
    val extras = mutableListOf<MetaItem>()
    fun distinct(item: MetaItem, from: List<MetaItem>) = from.none {
        it.poster == item.poster || it.type == item.type && it.id == item.id
    }
    for (catalog in members) {
        if (!catalog.ordinaryRow()) continue
        var represented = false
        for (item in catalog.items) {
            if (represented && extras.size >= 2) break
            if (!item.ordinaryTitle(region) || !distinct(item, covers) || !item.hasCover()) continue
            if (!represented) {
                covers.add(item)
                if (covers.size == 3) return covers
                represented = true
            } else if (distinct(item, extras)) extras.add(item)
        }
    }
    for (item in extras) if (covers.size < 3 && distinct(item, covers)) covers.add(item)
    return covers
}
