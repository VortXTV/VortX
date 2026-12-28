package com.vortx.android.model

import com.vortx.android.home.GroupPreview
import com.vortx.android.home.HiddenRecommendation
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.home.recommendationIds
import com.vortx.android.ui.randompick.RandomPickPolicy
import java.text.Normalizer
import java.time.Clock
import java.time.DateTimeException
import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.Year
import java.time.ZoneId
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

internal enum class DiscoverStatus { RETURNING, RUNNING, ENDED, CANCELED, PLANNED, PRODUCTION, PILOT }
internal enum class DiscoverStage { ANNOUNCED, THEATRICAL, HOME }

private val spaces = Regex("[\\p{Z}\\s]+")
private fun normalized(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKC)
    .lowercase(Locale.ROOT).replace(spaces, " ").trim()

/** Literal comma-separated phrases. Each phrase must occur entirely within a single preview field. */
internal data class DiscoverRefinement(
    val all: String = "",
    val any: String = "",
    val exclude: String = "",
    val minVotes: Int? = null,
    val status: DiscoverStatus? = null,
    val stage: DiscoverStage? = null,
    val taste: DiscoverTaste = DiscoverTaste(),
) {
    private fun terms(value: String) = value.take(MAX_TEXT).split(',').map(::normalized).filter(String::isNotEmpty).distinct()
    private val required = terms(all)
    private val alternatives = terms(any)
    private val forbidden = terms(exclude)
    private val groups = listOf(required, alternatives, forbidden)
    val activeCount = groups.count { it.isNotEmpty() } + listOfNotNull(minVotes, status, stage).size + taste.activeCount
    val valid = taste.valid && (taste.kind != MediaType.MOVIE || status == null) &&
        (taste.kind != MediaType.SERIES || stage == null) && (minVotes == null || minVotes >= 0) && (stage == null || status == null) &&
        listOf(all, any, exclude).all { it.length <= MAX_TEXT && it.none(Char::isISOControl) }

    fun matches(item: MetaItem, clock: Clock): Boolean {
        if (!valid || !taste.matches(item, clock)) return false
        if (minVotes != null && (item.previewFacts?.votes ?: -1) < minVotes) return false
        if (status != null && (item.type != MediaType.SERIES || item.previewFacts?.status != status)) return false
        if (stage != null && (item.type != MediaType.MOVIE || item.previewFacts?.stage(clock) != stage)) return false
        if (groups.all { it.isEmpty() }) return true
        if (item.previewFacts?.conflictingText == true) return false
        val fields = buildList {
            fun field(value: String) {
                if (HomeLayout.validLabel(value)) add(normalized(value))
            }
            field(item.name)
            item.description?.let(::field)
            item.genres.forEach(::field)
            item.previewFacts?.keywords?.forEach(::field)
        }
        fun found(term: String) = fields.any { term in it }
        return forbidden.none(::found) && required.all(::found) && (alternatives.isEmpty() || alternatives.any(::found))
    }

    override fun toString() = "DiscoverRefinement"

    companion object { const val MAX_TEXT = 180 }
}

internal data class DiscoverQuery(
    val filters: AdvancedDiscoverFilters = AdvancedDiscoverFilters.EMPTY,
    val refinement: DiscoverRefinement = DiscoverRefinement(),
) {
    val activeCount get() = filters.activeCount + refinement.activeCount
    fun matches(
        item: MetaItem, clock: Clock, year: Int = Year.now(clock).value, strict: Boolean = refinement.activeCount > 0,
    ): Boolean {
        if (strict || refinement.activeCount > 0) with(filters) {
            val facts = item.previewFacts
            val preview = item.groupPreview
            if (facts?.eligibleType == false || preview?.sensitive == true) return false
            if (includedGenres.isNotEmpty() || excludedGenres.isNotEmpty()) {
                if (item.genres.none(String::isNotBlank) || facts?.conflictingGenres == true) return false
                if (excludedGenres.any { normalized(it) in facts?.extraGenres.orEmpty() }) return false
            }
            if ((minYear != null || maxYear != null) && (item.releaseYear == null ||
                    facts != null && facts.year != item.releaseYear)) return false
            if (upcomingOnly && facts?.upcoming(clock) != true) return false
            if (ageRatings.isNotEmpty() && (item.certificationLabel.isNullOrBlank() ||
                    preview != null && !item.certificationLabel.equals(preview.rating, ignoreCase = true))) return false
            if ((minMinutes != null || maxMinutes != null) && ((item.previewRuntimeMinutes ?: 0) <= 0 ||
                    preview != null && preview.minutes != item.previewRuntimeMinutes)) return false
            if ((minSeasons != null || maxSeasons != null) && (item.type != MediaType.SERIES ||
                    (item.previewSeasonCount ?: 0) <= 0 || facts != null && facts.seasons != item.previewSeasonCount)) return false
        }
        return (!filters.isActive || filters.matches(item, year)) && refinement.matches(item, clock)
    }
}

/** Date-only values follow the viewer's calendar. Timestamps always need an explicit offset. */
internal data class DiscoverMoment(val date: LocalDate?, val instant: Instant?) {
    fun at(zone: ZoneId): Instant = instant ?: requireNotNull(date).atStartOfDay(zone).toInstant()

    companion object {
        private val timestamp = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})""")
        fun parse(value: String): DiscoverMoment? = try {
            when {
                value.length == 10 -> LocalDate.parse(value).takeIf { it.year > 0 }?.let { DiscoverMoment(it, null) }
                value.length <= 40 && timestamp.matches(value) -> OffsetDateTime.parse(value)
                    .takeIf { it.year > 0 }?.let { DiscoverMoment(null, it.toInstant()) }
                else -> null
            }
        } catch (_: DateTimeException) { null }
    }
}

/** Only the admitted preview. Missing, malformed and contradictory evidence never satisfies a strict filter. */
@ConsistentCopyVisibility
data class DiscoverFacts internal constructor(
    internal val votes: Int? = null,
    internal val status: DiscoverStatus? = null,
    internal val eligibleType: Boolean = true,
    internal val year: Int? = null,
    internal val seasons: Int? = null,
    internal val extraGenres: Set<String> = emptySet(),
    internal val conflictingGenres: Boolean = false,
    internal val conflictingText: Boolean = false,
    internal val score: Double? = null,
    internal val restricted: Boolean = false,
    internal val keywords: Set<String> = emptySet(),
    private val supplied: DiscoverStage? = null,
    private val released: Boolean = false,
    private val theatre: DiscoverMoment? = null,
    private val digital: DiscoverMoment? = null,
    private val physical: DiscoverMoment? = null,
    private val premiere: DiscoverMoment? = null,
) {
    override fun toString() = "DiscoverFacts"

    /** Intersect each field independently. A later page cannot restore a disputed value. */
    internal fun intersect(other: DiscoverFacts, first: MetaItem, next: MetaItem): DiscoverFacts {
        val releaseAgrees = supplied == other.supplied && released == other.released && theatre == other.theatre &&
            digital == other.digital && physical == other.physical && premiere == other.premiere
        val genresDiffer = conflictingGenres || other.conflictingGenres || first.genres != next.genres ||
            extraGenres != other.extraGenres || keywords != other.keywords
        return copy(
            eligibleType = eligibleType && other.eligibleType && first.name == next.name,
            score = score?.takeIf { other.score != null && it == other.score },
            restricted = restricted || other.restricted,
            votes = votes.takeIf { it == other.votes }, status = status.takeIf { it == other.status },
            year = year.takeIf { it == other.year }, seasons = seasons.takeIf { it == other.seasons },
            extraGenres = extraGenres + other.extraGenres, conflictingGenres = genresDiffer,
            conflictingText = conflictingText || other.conflictingText || genresDiffer || first.description != next.description,
            supplied = supplied.takeIf { releaseAgrees }, released = released && releaseAgrees,
            theatre = theatre.takeIf { releaseAgrees }, digital = digital.takeIf { releaseAgrees },
            physical = physical.takeIf { releaseAgrees }, premiere = premiere.takeIf { releaseAgrees },
        )
    }

    internal fun nextBoundary(clock: Clock) = listOfNotNull(theatre, digital, physical, premiere)
        .map { it.at(clock.zone) }.filter { it > clock.instant() }.minOrNull()

    internal fun upcoming(clock: Clock): Boolean {
        val first = listOfNotNull(theatre, digital, physical, premiere).minOfOrNull { it.at(clock.zone) } ?: return false
        return first > clock.instant() && stage(clock) == DiscoverStage.ANNOUNCED
    }

    internal fun stage(clock: Clock): DiscoverStage? {
        val now = clock.instant()
        val cinema = theatre?.at(clock.zone)
        val home = listOfNotNull(digital, physical).minOfOrNull { it.at(clock.zone) }
        val first = premiere?.at(clock.zone)
        val alreadyOut = released || first != null && first <= now
        val upcoming = first != null && first > now
        val hasHome = home != null && home <= now || supplied == DiscoverStage.HOME
        val hasCinema = cinema != null && cinema <= now || supplied == DiscoverStage.THEATRICAL
        if (upcoming && (released || hasCinema || hasHome) || alreadyOut && supplied == DiscoverStage.ANNOUNCED ||
            hasHome && cinema != null && cinema > now || cinema != null && home != null && home < cinema) return null
        return when {
            home != null && home <= now -> DiscoverStage.HOME.takeIf { supplied == null || supplied == it }
            supplied == DiscoverStage.HOME -> supplied.takeIf { home == null }
            cinema != null && cinema <= now -> DiscoverStage.THEATRICAL.takeIf { supplied == null || supplied == it }
            supplied == DiscoverStage.THEATRICAL -> supplied.takeIf { cinema == null }
            !alreadyOut && (supplied == DiscoverStage.ANNOUNCED || cinema != null || home != null || upcoming) -> DiscoverStage.ANNOUNCED
            else -> null
        }
    }

    internal companion object {
        private val rating = Regex("""(?:[0-9](?:[.][0-9]{1,3})?|10(?:[.]0{1,3})?)""")
        private val seasonCount = Regex("""([1-9][0-9]{0,3})(?:\s+seasons?)?""", RegexOption.IGNORE_CASE)
        private val yearRange = Regex("""([1-9][0-9]{3})(?:\s*[-–—]\s*(?:[1-9][0-9]{3})?)?""")

        fun read(meta: JSONObject): DiscoverFacts {
            val movie = meta.opt("type") == "movie"
            if (!movie && meta.opt("type") != "series") return DiscoverFacts(eligibleType = false)
            var released = false
            val votes = Evidence<Int>()
            val score = Evidence<Double>()
            var restricted = false
            val keywords = linkedSetOf<String>()
            fun safeTag(label: Any?) = label is String && label.length <= 64 && GroupPreview.publicLabel(label)
            fun readKeyword(raw: Any?) {
                val label = when (raw) {
                    is String -> raw
                    is JSONObject -> if (GroupPreview.restrictedTag(raw)) null else raw.opt("name") as? String
                    else -> null
                }
                if (label == null || !safeTag(label) || keywords.size >= 64) restricted = true
                else keywords += normalized(label)
            }
            val year = Evidence<Int>()
            val seasons = Evidence<Int>()
            val status = Evidence<DiscoverStatus>()
            val stages = Evidence<DiscoverStage>()
            val theatre = Evidence<DiscoverMoment>()
            val digital = Evidence<DiscoverMoment>()
            val physical = Evidence<DiscoverMoment>()
            val premiere = Evidence<DiscoverMoment>()
            fun record(field: String, value: Any?) {
                if (value == null || value === JSONObject.NULL) return
                val text = (value as? String)?.trim().orEmpty()
                if (field.length > 32) return
                when (val key = GroupPreview.fieldName(field)) {
                    "genre", "genres" -> if (value is JSONArray) {
                        if (value.length() > 32 || (0 until value.length()).any { !safeTag(value.opt(it)) }) restricted = true
                    } else if (!safeTag(value)) restricted = true
                    "keyword", "keywords" -> if (value is JSONArray) {
                        if (value.length() > 64) restricted = true
                        else for (i in 0 until value.length()) readKeyword(value.opt(i))
                    } else readKeyword(value)
                    "imdb", "imdbrating" -> {
                        val raw = if (value is Number) value.toString() else text
                        score.add(raw.takeIf(rating::matches)?.toDoubleOrNull())
                    }
                    in GroupPreview.spoilerFlags -> if (value != false) restricted = true
                    "votecount", "votes", "imdbvotes" -> {
                        val number = if (value is Number) value.toString() else text
                        votes.add(number.takeIf { it.length in 1..10 && it.all { c -> c in '0'..'9' } }?.toIntOrNull())
                    }
                    "seriesstatus", "status" -> if (!movie) {
                        status.add(when (text.lowercase(Locale.ROOT)) {
                            "returning series", "returning" -> DiscoverStatus.RETURNING
                            "running" -> DiscoverStatus.RUNNING
                            "ended" -> DiscoverStatus.ENDED
                            "canceled", "cancelled" -> DiscoverStatus.CANCELED
                            "planned" -> DiscoverStatus.PLANNED
                            "in production" -> DiscoverStatus.PRODUCTION
                            "pilot" -> DiscoverStatus.PILOT
                            else -> null
                        })
                    } else if (key == "status") when (text.lowercase(Locale.ROOT)) {
                        "announced", "planned", "in production", "post production" -> stages.add(DiscoverStage.ANNOUNCED)
                        "released" -> released = true
                        "cancelled", "canceled", "rumored", "rumoured" -> stages.add(null)
                    }
                    "releasestage" -> stages.add(when (text.lowercase(Locale.ROOT)) {
                        "announced" -> DiscoverStage.ANNOUNCED
                        "theatrical", "in theaters", "in cinemas" -> DiscoverStage.THEATRICAL
                        "home", "home release", "digital", "physical" -> DiscoverStage.HOME
                        else -> null
                    })
                    "theatricalreleasedate", "theatricalrelease" -> theatre.add(DiscoverMoment.parse(text))
                    "digitalreleasedate", "digitalrelease", "homereleasedate", "homerelease" ->
                        digital.add(DiscoverMoment.parse(text))
                    "physicalreleasedate", "physicalrelease" -> physical.add(DiscoverMoment.parse(text))
                    "season", "seasons", "seasoncount", "numberofseasons" -> if (!movie) {
                        val raw = if (value is Int) value.toString() else text
                        seasons.add(seasonCount.matchEntire(raw)?.groupValues?.get(1)?.toIntOrNull())
                    }
                    "releaseinfo", "year", "released", "releasedate", "firstairdate" -> {
                        val raw = if (value is Int) value.toString() else text
                        val firstYear = yearRange.matchEntire(raw)?.groupValues?.get(1)?.toIntOrNull()
                        if (firstYear != null && (key == "releaseinfo" || key == "year")) year.add(firstYear)
                        else {
                            val moment = DiscoverMoment.parse(raw)
                            premiere.add(moment)
                            year.add(moment?.let { raw.take(4).toIntOrNull() })
                        }
                    }
                }
            }
            for (source in listOf(meta) + GroupPreview.hintKeys.mapNotNull(meta::optJSONObject)) {
                source.keys().forEach { record(it, source.opt(it)) }
            }
            meta.optJSONArray("links")?.let { links ->
                for (i in 0 until links.length()) {
                    val link = links.optJSONObject(i) ?: continue
                    val category = link.opt("category") as? String ?: continue
                    if (category.length > 32) continue
                    val key = GroupPreview.fieldName(category)
                    when (key) {
                        "genre", "genres", "keyword", "keywords" -> if (GroupPreview.restrictedTag(link)) restricted = true
                    }
                    record(key, link.opt("name"))
                }
            }
            val release = !year.invalid && !premiere.invalid && !stages.invalid && !theatre.invalid &&
                !digital.invalid && !physical.invalid
            val tags = meta.optJSONArray("genres")
            val extra = if (tags == null || tags.length() > 32) emptySet() else
                (0 until tags.length()).mapNotNull { (tags.opt(it) as? String)?.takeIf { tag -> tag.length <= 64 } }
                    .mapTo(hashSetOf(), ::normalized)
            return DiscoverFacts(votes.value, status.value, year = year.value, seasons = seasons.value, extraGenres = extra,
                score = score.value, restricted = restricted, keywords = keywords,
                supplied = stages.value.takeIf { movie && release }, released = released,
                theatre = theatre.value.takeIf { movie && release }, digital = digital.value.takeIf { movie && release },
                physical = physical.value.takeIf { movie && release }, premiere = premiere.value.takeIf { release })
        }
    }
}

private class Evidence<T> {
    var invalid = false
        private set
    var value: T? = null
        private set
    fun add(next: T?) {
        if (next == null || value != null && value != next) invalid = true
        value = next.takeUnless { invalid }
    }
}

private fun MetaItem.drawIdentity() = type to recommendationIds().first()

/** Keep the first card and route. A conflicting repeat, including a public alias, can only narrow a draw. */
internal fun mergeDiscoverPreviews(items: Iterable<MetaItem>, byIdOnly: Boolean = false): List<MetaItem> {
    val merged = linkedMapOf<Pair<MediaType?, String>, MetaItem>()
    for (item in items) {
        val key = if (byIdOnly) null to item.drawIdentity().second else item.drawIdentity()
        val first = merged[key]
        if (first == null) {
            merged[key] = item
            continue
        }
        val evidence = first.groupPreview?.let { original -> item.groupPreview?.let(original::intersect) }
        val facts = if (first.type == item.type && evidence != null && first.discoverFacts != null && item.discoverFacts != null)
            first.discoverFacts.intersect(item.discoverFacts, first, item) else DiscoverFacts(eligibleType = false)
        merged[key] = first.copy(groupPreview = evidence, discoverFacts = facts,
            liveEvidence = first.liveEvidence || item.liveEvidence,
            liveAliases = if (item.liveAliases.isEmpty()) first.liveAliases else first.liveAliases + item.liveAliases)
    }
    return merged.values.toList()
}

/** Re-evaluate on every press, including Open. Never transfer a previous draw to another grid or owner. */
internal class DiscoverDraw(
    private val shown: List<MetaItem>,
    private val query: DiscoverQuery,
    private val recommendations: RecommendationSnapshot,
    private val clock: () -> Clock,
    private val region: String?,
    private val current: () -> Boolean,
) {
    constructor(shown: List<MetaItem>, query: DiscoverQuery, recommendations: RecommendationSnapshot,
                clock: () -> Clock, current: () -> Boolean) : this(shown, query, recommendations, clock, null, current)

    private fun allowed() = current() && recommendations.owner.current()

    private fun eligible(publicPreview: Boolean = false): List<MetaItem> {
        if (!allowed()) return emptyList()
        val clock = clock()
        val time = Clock.fixed(clock.instant(), clock.zone)
        val candidates = linkedMapOf<Pair<MediaType, String>, MetaItem?>()
        for (item in recommendations.related(shown)) {
            val key = item.drawIdentity()
            val prior = candidates[key]
            if (prior == null && key in candidates) continue
            if (HiddenRecommendation.key(item) == null || item.name == item.id ||
                !GroupPreview.publicLabel(item.name, if (publicPreview) HomeLayout::validName else HomeLayout::validLabel) ||
                item.genres.any { !GroupPreview.publicLabel(it) } || item.previewFacts?.restricted == true ||
                item.groupPreview?.visibleIn(region) == false || item.watched || item.progress != null ||
                item.resumeSeconds != null || item.preferredEpisode != null || item.continueWatchingActivityAtMillis != null ||
                item.continueWatchingAdmission != null || item.continueWatchingPermit != null ||
                item.continueWatchingUnavailableMessage != null || prior != null && prior.name != item.name ||
                !query.matches(item, time, strict = true) || publicPreview &&
                (item.groupPreview?.sensitive != false || item.previewFacts?.restricted != false || item.liveEvidence ||
                    !query.permitsPublicRelease(item, time))) {
                candidates[key] = null
            } else if (prior == null) candidates[key] = item
        }
        return candidates.values.filterNotNull()
    }

    // The interactive grid keeps all pages, even when only twenty entries can be reviewed.
    internal fun tasteResults() = eligible().takeIf { allowed() }.orEmpty()

    internal fun publicMatches() = eligible(publicPreview = true).take(20).takeIf { allowed() }.orEmpty()

    private fun drawKey(item: MetaItem) = HiddenRecommendation.key(item, item.recommendationIds().first()).orEmpty()

    fun pick(previous: MetaItem?): MetaItem? =
        RandomPickPolicy.pick(eligible(), previous?.let(::drawKey), ::drawKey)
            ?.takeIf { allowed() }

    fun canReroll(item: MetaItem) = eligible().any { it.drawIdentity() != item.drawIdentity() } && allowed()

    fun accepts(item: MetaItem) = eligible().any { it === item } && allowed()
}
