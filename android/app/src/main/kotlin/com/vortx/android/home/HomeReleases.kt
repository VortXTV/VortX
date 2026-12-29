package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import java.time.Clock
import java.time.DateTimeException
import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneId

private const val TODAY = "vortx.home.releases.today"
private const val YESTERDAY = "vortx.home.releases.yesterday"
private const val DAY_LIMIT = 20
private val timestamp = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})""")
private val numericTitle = Regex("""(tmdb|tvdb|kitsu|anilist|mal|anidb):(?:(movie|series|tv|show):)?([1-9][0-9]{0,9})""")

internal fun isHomeReleaseRail(id: String) = id == TODAY || id == YESTERDAY

internal fun MetaItem.publicHomeTitleKey(): String? {
    if (inferredEditorialType || serverTitleOnly || preferredEpisode != null || continueWatchingPermit != null ||
        continueWatchingAdmission != null || type != MediaType.MOVIE && type != MediaType.SERIES) return null
    HomeProjection.identity(type.id, id)?.let { return it }
    val (provider, kind, number) = numericTitle.matchEntire(id)?.destructured ?: return null
    if (kind.isNotEmpty()) {
        if (provider != "tmdb" && provider != "tvdb") return null
        if (kind != type.id && !((kind == "tv" || kind == "show") && type == MediaType.SERIES)) return null
    }
    return "${type.id}:$provider:$number"
}

private fun releaseTime(value: String, zone: ZoneId): Instant? = try {
    when {
        value.length == 10 -> {
            val date = LocalDate.parse(value)
            date.atStartOfDay(zone).takeIf { it.toLocalDate() == date }?.toInstant()
        }
        value.length <= 40 && timestamp.matches(value) -> OffsetDateTime.parse(value).toInstant()
        else -> null
    }
} catch (_: DateTimeException) { null }

// Discover and release shelves use the same cached artwork, source permissions and action checks.
internal typealias HomeProjectedShelf = HomeReleaseDay

internal class HomeReleaseDay(
    val catalog: Catalog,
    private val sources: List<Catalog>,
    val discoveryOwner: ContinueWatchingOwner? = null,
    private val allowed: (Catalog, MetaItem) -> Boolean,
) {
    // Retain the original title and its precise source, including any genre page admission.
    fun source(item: MetaItem): Catalog? = sources.getOrNull(catalog.items.indexOfFirst { it === item })
    fun accepts(item: MetaItem) = source(item)?.let { allowed(it, item) } == true
}

internal class HomeReleaseBoard(val rows: List<HomeRowItem>, val days: List<HomeReleaseDay>, val nextChange: Instant)

private class Release(val key: String, val time: Instant, val catalog: Catalog, val item: MetaItem)

/** Only consume expanded, already admitted rows. Never traverse a folder header or request a missing page. */
internal fun projectHomeReleases(
    rows: List<HomeRowItem>, access: HomeLayoutAccess, currentClock: () -> Clock,
    todayLabel: String, yesterdayLabel: String, current: () -> Boolean, accepts: (Catalog, MetaItem) -> Boolean,
): HomeReleaseBoard {
    val clock = currentClock()
    val now = clock.instant()
    val zone = clock.zone
    val today = now.atZone(zone).toLocalDate()
    val start = today.atStartOfDay(zone).toInstant()
    val previous = today.minusDays(1).atStartOfDay(zone).toInstant()
    var next = today.plusDays(1).atStartOfDay(zone).toInstant()
    fun unchanged() = HomeReleaseBoard(rows, emptyList(), next)
    fun ready() = access.isReleaseCurrent() && current()
    val layout = access.layout
    if (!layout.releasesEnabled || !ready()) return unchanged()
    var slot = -1
    val recent = mutableListOf<Release>()
    val earlier = mutableListOf<Release>()
    val visited = hashSetOf<String>()
    for ((position, row) in rows.withIndex()) {
        if (row !is HomeRowItem.CatalogRow || (!layout.automaticReleases && row.key !in layout.releaseSources) ||
            !visited.add(row.key) || !access.visible(row.key)) continue
        val catalog = row.catalog
        if (!CatalogLayoutPolicy.isAddonCatalog(catalog) || catalog.readOnly ||
            catalog.type != MediaType.MOVIE.id && catalog.type != MediaType.SERIES.id) continue
        val coordinate = "|${catalog.type}|"
        val split = catalog.id.lastIndexOf(coordinate)
        if (split <= 0 || split + coordinate.length >= catalog.id.length) continue
        if (slot < 0) slot = position
        for ((index, item) in catalog.items.withIndex()) {
            if (index % 64 == 0 && !current()) return unchanged()
            if (item.type.id != catalog.type) continue
            val raw = item.previewRelease ?: continue
            val key = item.publicHomeTitleKey() ?: continue
            val time = releaseTime(raw, zone) ?: continue
            if (time < previous || !HomeLayout.validLabel(item.name)) continue
            if (time > now) {
                if (time < next) next = time
                continue
            }
            val day = if (time >= start) recent else earlier
            // Stable on ties. Reserve enough yesterday candidates to replace every overlap with today.
            val limit = if (day === recent) DAY_LIMIT else 2 * DAY_LIMIT
            if (day.size == limit && time <= day.last().time) continue
            val duplicate = day.firstOrNull { it.key == key }
            if (duplicate != null && duplicate.time >= time) continue
            if (!current()) return unchanged()
            if (!accepts(catalog, item)) continue
            if (duplicate != null) day.remove(duplicate)
            val at = day.indexOfFirst { it.time < time }
            day.add(if (at < 0) day.size else at, Release(key, time, catalog, item))
            if (day.size > limit) day.removeAt(limit)
        }
    }
    if (!ready()) return unchanged()
    // A tap or menu commit can run before the midnight timer or time-zone broadcast is delivered.
    fun currentWindow(): Boolean {
        val live = currentClock()
        if (live.zone != zone) return false
        val instant = live.instant()
        return instant >= now && instant < next
    }
    val days = buildList {
        fun addDay(id: String, label: String, cards: List<Release>) {
            if (cards.isEmpty()) return
            add(HomeReleaseDay(Catalog(id, label, cards.map { it.item }), cards.map { it.catalog }) { source, item ->
                ready() && currentWindow() && accepts(source, item)
            })
        }
        addDay(TODAY, todayLabel, recent)
        addDay(YESTERDAY, yesterdayLabel, earlier.filterNot { prior -> recent.any { it.key == prior.key } }.take(DAY_LIMIT))
    }
    if (days.isEmpty() || slot < 0) return unchanged()
    val result = rows.toMutableList().apply { addAll(slot, days.map { HomeRowItem.CatalogRow(it.catalog, it) }) }
    return HomeReleaseBoard(result, days, next)
}
