package com.vortx.android.home

import com.vortx.android.engine.onDemandEpisode
import com.vortx.android.iptv.guideDigest
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.SearchTitleFacts
import java.time.DayOfWeek
import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.TemporalAdjusters
import java.util.Locale
import org.json.JSONObject

/** The published local list and linked-account session must both survive until selection. */
internal class ReleaseWatchlist(private val local: List<MetaItem>?, private val boundary: Long, remote: List<MetaItem>) {
    private val titles = (local.orEmpty() + remote).mapTo(hashSetOf()) { it.type to it.id }
    fun current(items: List<MetaItem>?, session: Long) = local === items && boundary == session
    fun contains(item: MetaItem) = (item.type to item.id) in titles
}

internal class ReleaseFeed(
    val owner: com.vortx.android.data.ContinueWatchingOwner,
    val profile: String,
    val generation: Long,
    val watchlist: ReleaseWatchlist,
    val events: List<ReleaseEvent>,
    val limited: Boolean,
    val failed: Boolean,
)

internal enum class ReleaseKind { EPISODE, MOVIE, PREMIERE, THEATRICAL, DIGITAL, PHYSICAL, BROADCAST }
internal data class ReleaseProvider(val key: String, val name: String)

/** Retain only the responding installation's opaque key and public label, never the request address. */
internal fun releaseProviders(addons: List<InstalledAddon>): Map<String, ReleaseProvider> {
    val enabled = addons.filter { it.providesMeta && !it.isDisabled }.sortedBy { it.presentationKey }
    val unique = enabled.groupBy { upcomingMetaBases(listOf(it)).singleOrNull() }
    val names = enabled.groupingBy { it.name.trim() }.eachCount()
    return buildMap {
        for ((index, addon) in enabled.withIndex()) {
            val base = upcomingMetaBases(listOf(addon)).singleOrNull() ?: continue
            if (unique[base]?.size != 1) continue
            val label = addon.name.trim().takeIf { it.length in 1..100 && GroupPreview.publicLabel(it) }
                ?: continue
            put(base, ReleaseProvider(addon.presentationKey, if (names[label] == 1) label else "$label · ${index + 1}"))
        }
    }
}

/** An all-day date belongs to the displayed civil calendar even after crossing a time zone. */
@ConsistentCopyVisibility
internal data class ReleaseDate private constructor(val instant: Instant?, private val civil: LocalDate?) {
    fun day(zone: ZoneId) = civil ?: checkNotNull(instant).atZone(zone).toLocalDate()
    fun order(zone: ZoneId) = instant ?: checkNotNull(civil).atStartOfDay(zone).toInstant()

    companion object {
        private val timestamp = Regex("""\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)""")
        fun parse(raw: Any?): ReleaseDate? {
            val value = (raw as? String)?.trim()?.takeIf { it.length in 10..40 } ?: return null
            return runCatching {
                when {
                    value.length == 10 -> ReleaseDate(null, LocalDate.parse(value))
                    timestamp.matches(value) -> ReleaseDate(OffsetDateTime.parse(value).toInstant(), null)
                    else -> null
                }
            }.getOrNull()
        }
    }
}

internal data class ReleasePeriod(val anchor: LocalDate, val monthly: Boolean, val first: DayOfWeek) {
    val start: LocalDate = if (monthly) anchor.withDayOfMonth(1) else anchor.with(TemporalAdjusters.previousOrSame(first))
    val end: LocalDate = if (monthly) start.plusMonths(1) else start.plusWeeks(1)
    operator fun contains(day: LocalDate) = day >= start && day < end
    fun step(count: Long) = copy(anchor = if (monthly) start.plusMonths(count) else start.plusWeeks(count))
}

internal data class ReleaseFilters(val kind: ReleaseKind? = null, val provider: String? = null, val region: String? = null) {
    fun accepts(row: ReleaseEvent) = (kind == null || row.kind == kind) &&
        (provider == null || row.provider?.key == provider) && (region == null || row.region == region)
    fun available(events: List<ReleaseEvent>) = ReleaseFilters(
        kind?.takeIf { value -> events.any { it.kind == value } },
        provider?.takeIf { key -> events.any { it.provider?.key == key } },
        region?.takeIf { code -> events.any { it.region == code } },
    )
}

private val movieOrSeries = Regex("""tt(?!0+$)\d{7,10}|tmdb:[1-9]\d{0,9}""")
private val coordinates = Regex("""(?:0|[1-9]\d{0,3}):[1-9]\d{0,4}""")

/** Matching across installations requires a canonical child ID. Local handles are not portable. */
internal fun releaseIdentity(type: MediaType, id: String, video: String?): String? {
    if (!movieOrSeries.matches(id)) return null
    if (type == MediaType.MOVIE && (video == null || video == id)) return guideDigest("movie/$id")
    if (type != MediaType.SERIES || video == null || !video.startsWith("$id:") ||
        !coordinates.matches(video.removePrefix("$id:"))) return null
    return guideDigest("series/$id/$video")
}

internal data class ReleaseEvent(
    val item: MetaItem, val date: ReleaseDate, val kind: ReleaseKind, val provider: ReleaseProvider?,
    val region: String?, val video: String?, val season: Int?, val episode: Int?, val episodeName: String?,
    val attributed: Boolean,
) {
    val programmeKey = if (attributed && (item.type != MediaType.SERIES || (season != null && episode != null &&
        video == "${item.id}:$season:$episode"))) releaseIdentity(item.type, item.id, video) else null
    val titleKey = guideDigest("${item.type.id}/${item.id}")
    val reminderKey = guideDigest("$titleKey/$programmeKey/$date/$kind/${provider?.key}/$region")
    override fun toString() = "ReleaseEvent($kind, $date)"
}

private val restrictedFlags = setOf(
    "private", "isprivate", "blocked", "isblocked", "withdrawn", "iswithdrawn", "disabled", "isdisabled",
    "hidden", "ishidden", "restricted", "isrestricted", "removed", "isremoved", "geoblocked", "isregionblocked",
) + GroupPreview.spoilerFlags
private val scheduleFlags = setOf("live", "islive", "scheduled", "isscheduled", "hasscheduledvideos")

/** Check original evidence before projection discards provider-specific flags. EPG rows are live by design. */
internal fun JSONObject.releaseAllowed(onDemand: Boolean): Boolean {
    if (!SearchTitleFacts.visible(this)) return false
    for (key in listOf("name", "title")) {
        val label = text(key) ?: continue
        if (!GroupPreview.publicLabel(label)) return false
    }
    fun accepts(row: JSONObject): Boolean {
        for (key in row.keys()) {
            val flag = GroupPreview.fieldName(key)
            if ((flag in restrictedFlags || (onDemand && flag in scheduleFlags)) &&
                !row.isNull(key) && row.opt(key) != false) return false
            if (flag in listOf("enabled", "ispublic", "visible", "regionavailable", "availableinregion") && !row.isNull(key) && row.opt(key) != true) return false
            if (flag in listOf("status", "visibility") && row.text(key)?.lowercase(Locale.ROOT) in restrictedFlags) return false
        }
        return true
    }
    return accepts(this) && GroupPreview.hintKeys.all { key ->
        isNull(key) || optJSONObject(key)?.let(::accepts) == true
    }
}

private fun JSONObject.matchesReleaseParent(type: MediaType, id: String): Boolean {
    fun agrees(vararg keys: String) = keys.all { key -> !has(key) || opt(key) == id }
    if (!agrees("titleId", "title_id", "metaId", "meta_id")) return false
    return when (type) {
        MediaType.SERIES -> agrees("seriesId", "series_id") && !has("movieId") && !has("movie_id")
        MediaType.MOVIE -> agreesWithReleaseMovie(id)
        else -> false
    }
}

// The dated release and the guide must agree with the original movie.
// A provider's own programme id is unrelated to the movie id.
internal fun JSONObject.agreesWithReleaseMovie(parent: String): Boolean {
    fun agrees(row: JSONObject): Boolean {
        for (key in row.keys()) when (GroupPreview.fieldName(key)) {
            "movieid", "imdbid", "titleid", "parentid", "metaid", "videoid" -> if (row.opt(key) != parent) return false
            "seriesid", "showid", "episodeid", "season", "seasonnumber", "episode", "episodenumber" -> return false
        }
        return true
    }
    return agrees(this) && GroupPreview.hintKeys.all { key -> optJSONObject(key)?.let(::agrees) != false }
}

// Secondary fields can veto an exact episode action, never supply its identity.
internal fun JSONObject.agreesWithReleaseEpisode(parent: String, video: String, season: Int, episode: Int): Boolean {
    fun agrees(row: JSONObject): Boolean {
        for (key in row.keys()) when (GroupPreview.fieldName(key)) {
            "seriesid", "showid", "titleid", "parentid", "metaid" -> if (row.opt(key) != parent) return false
            "movieid" -> return false
            "episodeid", "videoid" -> if (row.opt(key) != video) return false
            "season", "seasonnumber" -> if (row.coordinate(key) != season) return false
            "episode", "episodenumber" -> if (row.coordinate(key) != episode) return false
        }
        return true
    }
    return agrees(this) && GroupPreview.hintKeys.all { key -> optJSONObject(key)?.let(::agrees) != false }
}

internal fun JSONObject.releaseTitleAllowed(type: MediaType, id: String): Boolean {
    if ((has("id") && opt("id") != id) || (has("type") && opt("type") != type.id) ||
        !matchesReleaseParent(type, id) || !releaseAllowed(onDemand = true)) return false
    if (type != MediaType.MOVIE || isNull("videos")) return true
    val videos = optJSONArray("videos") ?: return false
    return videos.length() <= 10_000 && (0 until videos.length()).all { index ->
        videos.optJSONObject(index)?.releaseAllowed(onDemand = true) == true
    }
}

private val regions = Locale.getISOCountries().toSet()
private fun JSONObject.text(key: String) = (opt(key) as? String)?.trim()?.takeIf { it.isNotEmpty() }
private fun JSONObject.coordinate(key: String) = (opt(key) as? Number)?.toString()?.toIntOrNull()?.takeIf { it >= 0 }
private fun JSONObject.releaseRegion(): String? {
    val codes = listOf("releaseRegion", "releaseCountry", "iso_3166_1").mapNotNull { text(it)?.uppercase(Locale.ROOT) }
    return codes.distinct().singleOrNull()?.takeIf(regions::contains)
}

private fun JSONObject.movieKind() = when ((opt("releaseType") ?: opt("type"))?.toString()?.lowercase(Locale.ROOT)) {
    "1", "premiere" -> ReleaseKind.PREMIERE
    "2", "3", "theatrical", "cinema" -> ReleaseKind.THEATRICAL
    "4", "digital" -> ReleaseKind.DIGITAL
    "5", "physical" -> ReleaseKind.PHYSICAL
    "6", "tv", "broadcast" -> ReleaseKind.BROADCAST
    else -> ReleaseKind.MOVIE
}

internal const val RELEASE_DAYS = 45L

/** Project all dated rows in an existing response. The Home rail still takes a single card per title. */
internal fun releaseEvents(
    seed: MetaItem, meta: JSONObject, provider: ReleaseProvider?, now: Instant, zone: ZoneId,
): List<ReleaseEvent> {
    if (!meta.releaseTitleAllowed(seed.type, seed.id)) return emptyList()
    val name = meta.text("name") ?: seed.name
    if (!GroupPreview.publicLabel(name) || provider != null && !GroupPreview.publicLabel(provider.name)) return emptyList()
    val today = now.atZone(zone).toLocalDate()
    val end = today.plusDays(RELEASE_DAYS)
    val calendar = DateTimeFormatter.ofPattern("MMM d", Locale.getDefault())
    val verified = meta.opt("id") == seed.id && meta.opt("type") == seed.type.id && provider != null
    val series = seed.type == MediaType.SERIES
    val videos = if (series) meta.optJSONArray("videos") ?: return emptyList() else meta.optJSONArray("releaseDates")
    if (videos != null && videos.length() > 10_000) return emptyList()
    val rows = buildList {
        if (!series) add(meta)
        if (videos != null) for (index in 0 until videos.length()) videos.optJSONObject(index)?.let(::add)
    }
    val ids = if (series) rows.groupingBy { it.text("id") }.eachCount() else emptyMap()
    val numbers = if (series) rows.groupingBy { it.coordinate("season") to it.coordinate("episode") }.eachCount() else emptyMap()
    return rows.mapNotNull { row ->
        if (!row.releaseAllowed(onDemand = true) || !row.matchesReleaseParent(seed.type, seed.id) ||
            (series && !row.onDemandEpisode(seed.id))) return@mapNotNull null
        val date = ReleaseDate.parse(row.opt("released")) ?: if (series) null else
            ReleaseDate.parse(if (row === meta) row.opt("releaseInfo") else row.opt("release_date") ?: row.opt("date"))
        if (date == null || date.day(zone) !in today..<end) return@mapNotNull null
        val episode = if (series) row.coordinate("episode")?.takeIf { it > 0 } else null
        val season = if (series) row.coordinate("season") else null
        val title = if (series) row.text("title") else null
        val video = if (series) row.text("id") else null
        val certain = !series || (video != null && episode != null && season != null &&
            row.opt("id") == video && row.agreesWithReleaseEpisode(seed.id, video, season, episode) &&
            ids[video] == 1 && numbers[season to episode] == 1 && video == "${seed.id}:$season:$episode")
        val label = when {
            !series -> ""
            episode == null -> "${title ?: "New episode"} · "
            season != null -> "S${season}E$episode · "
            else -> "E$episode · "
        }
        val item = MetaItem(
            seed.id, seed.type, name,
            poster = row.text("thumbnail") ?: meta.text("poster") ?: seed.poster,
            description = (row.text("overview") ?: row.text("description") ?: meta.text("description") ?: seed.description)
                ?.takeIf { GroupPreview.publicLabel(it) },
            certificationLabel = seed.certificationLabel,
            caption = label + calendar.format(date.day(zone)),
        )
        ReleaseEvent(item, date, if (series) ReleaseKind.EPISODE else row.movieKind(), provider, row.releaseRegion(),
            video, season, episode, title, verified && certain)
    }.distinct().sortedBy { it.date.order(zone) }.take(180)
}
