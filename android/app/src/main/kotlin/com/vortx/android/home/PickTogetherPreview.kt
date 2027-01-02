package com.vortx.android.home

import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.iptv.episodeCalendarHints
import com.vortx.android.model.DiscoverFacts
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import java.time.LocalDate
import org.json.JSONObject

/** A display hint can be approximate. Group limits need complete, agreeing values from this preview. */
@ConsistentCopyVisibility
data class GroupPreview internal constructor(
    val rating: String?, val minutes: Int?, val sensitive: Boolean = false,
    internal val extraGenres: Set<ForYouGenre> = emptySet(),
    private val allowed: Set<String>? = null,
    private val blocked: Set<String> = emptySet(),
    internal val earliest: LocalDate? = null,
    internal val shelfFacts: DiscoverFacts? = null,
) {
    internal fun visibleIn(region: String?): Boolean {
        if (allowed == null && blocked.isEmpty()) return true
        val market = region?.uppercase()?.takeIf(code::matches) ?: return false
        return market !in blocked && (allowed == null || market in allowed)
    }

    // Catalogue limits narrow visibility only. A row has no authority over a title's age or runtime.
    internal fun withinCatalogue(row: GroupPreview?): GroupPreview {
        if (row == null) return this
        val restricted = row.sensitive || row.shelfFacts?.restricted == true
        if (!restricted && row.allowed == null && row.blocked.isEmpty()) return this
        return copy(sensitive = sensitive || restricted,
            allowed = if (allowed == null) row.allowed else row.allowed?.intersect(allowed) ?: allowed,
            blocked = blocked + row.blocked)
    }

    internal fun intersect(other: GroupPreview) = GroupPreview(
        rating.takeIf { it == other.rating }, minutes.takeIf { it == other.minutes }, sensitive || other.sensitive,
        extraGenres + other.extraGenres,
        if (allowed == null) other.allowed else other.allowed?.intersect(allowed) ?: allowed, blocked + other.blocked,
        when {
            earliest == null -> other.earliest
            other.earliest == null -> earliest
            else -> maxOf(earliest, other.earliest)
        },
        shelfFacts.takeIf { it == other.shelfFacts },
    )

    internal companion object {
        private val separators = Regex("""[ _-]""")

        fun genres(raw: List<String>): Set<ForYouGenre> = buildSet {
            for (label in raw) when (val key = label.trim().lowercase().replace(separators, "")) {
                "sciencefiction" -> add(ForYouGenre.SCIFI)
                "action&adventure" -> { add(ForYouGenre.ACTION); add(ForYouGenre.ADVENTURE) }
                "scifi&fantasy" -> { add(ForYouGenre.SCIFI); add(ForYouGenre.FANTASY) }
                else -> ForYouGenre.fromKey(key)?.let(::add)
            }
        }

        private val code = Regex("[A-Z]{2}")
        internal fun fieldName(key: String) = key.trim().lowercase().replace(separators, "")

        private val denied = listOf(
            "ageRestricted", "isAgeRestricted", "adult", "isAdult", "sensitive", "isSensitive", "explicit", "nsfw", "isNSFW", "hidden", "isHidden",
            "live", "isLive", "hasScheduledVideos", "isScheduled", "scheduled", "regionBlocked", "geoBlocked", "blocked", "restricted",
            "private", "isPrivate", "dismissed", "unavailable", "watched", "watchlist", "inLibrary", "personalized",
            "isBlocked", "isRestricted", "isUnavailable", "isWatched", "isDismissed", "isExplicit", "isRegionBlocked",
        )
        private val required = listOf("visible", "isVisible", "available", "isAvailable", "regionAllowed", "regionAvailable", "availableInRegion")
        private val territories = setOf("allowedregions", "availableregions", "blockedregions", "excludedregions")

        private fun hasOneIdentity(meta: JSONObject): Boolean {
            val id = meta.opt("id") ?: meta.opt("_id")
            return id is String && id.length in 1..4096 && id.isNotBlank() && id == id.trim() &&
                id.none(Char::isISOControl) && (!meta.has("_id") || meta.opt("_id") == id)
        }

        private fun regionCodes(source: JSONObject, field: String): Set<String>? {
            val array = source.optJSONArray(field) ?: return null
            if (array.length() > 256) return null
            return buildSet {
                for (index in 0 until array.length()) {
                    val raw = array.opt(index) as? String ?: return null
                    if (raw.length != 2 || !code.matches(raw.uppercase())) return null
                    add(raw.uppercase())
                }
            }
        }

        private val ratingFields = listOf("certification", "mpaa", "contentRating", "ageRating", "rated", "mpaaRating",
            "certificate", "maturityRating", "ageCertification", "minimumAge")
        private val timeFields = listOf("runtime", "duration", "runtimeMinutes", "durationMinutes")
        private val ratingLinks = ratingFields.mapTo(hashSetOf()) { it.lowercase() }
        private val timeLinks = timeFields.mapTo(hashSetOf()) { it.lowercase() }
        private val blockedLinks = denied.mapTo(hashSetOf()) { it.lowercase() }
        private val visibilityLinks = required.mapTo(hashSetOf()) { it.lowercase() }
        private val adultRatings = setOf("X", "NC-17", "R18", "18", "18A")
        private val minuteFormat = Regex("""([0-9]{1,4})\s*(?:m(?:in(?:ute)?s?)?)?""")
        private val hourFormat = Regex("""([0-9]{1,2})\s*h(?:rs?|ours?)?(?:\s*([0-5]?[0-9])\s*m(?:in(?:ute)?s?)?)?""")
        private val restricted = Regex(
            """(?<![\p{L}\p{N}])(?:adults?|xxx|nsfw|porn(?:ography)?|hentai|erotica|explicit|для взрослых|эротика)(?![\p{L}\p{N}])|18\+""",
            RegexOption.IGNORE_CASE,
        )
        fun sensitive(text: String) = restricted.containsMatchIn(text)

        // Validate every display pass without ever replacing provider text or matching on a decoded value.
        fun publicLabel(text: String, valid: (String) -> Boolean = HomeLayout::validLabel) =
            text.length <= 1024 && text.displayLabel(allowed = { valid(it) && !sensitive(it) }).isNotBlank()

        val hintKeys = listOf("behaviorHints", "behavior_hints", "behaviourHints", "behaviour_hints")

        internal val spoilerFlags = setOf("spoiler", "isspoiler", "hasspoilers", "containsspoilers", "spoilers")

        // A named genre or keyword cannot grant broader permission than its enclosing metadata.
        internal fun restrictedTag(tag: JSONObject): Boolean {
            for (field in tag.keys()) {
                if (field.length > 32 || tag.isNull(field)) continue
                when (fieldName(field)) {
                    in blockedLinks, in spoilerFlags -> if (tag.opt(field) != false) return true
                    in visibilityLinks -> if (tag.opt(field) != true) return true
                    in territories, "behaviorhints", "behaviourhints" -> return true
                }
            }
            return false
        }

        private fun minutes(value: Any?): Int? {
            if (value is Int) return value.takeIf { it in 1..1440 }
            if (value !is String || value.length > 32) return null
            val raw = value.trim().lowercase()
            val hours = hourFormat.matchEntire(raw)
            val duration = if (hours == null) minuteFormat.matchEntire(raw)?.groupValues?.get(1)?.toInt()
                else hours.groupValues[1].toInt() * 60 + (hours.groupValues[2].toIntOrNull() ?: 0)
            return duration?.takeIf { it in 1..1440 }
        }

        private val releaseFields = setOf("releaseinfo", "releasedate", "released", "year", "firstairdate")
        private val yearLabel = Regex("""([1-9][0-9]{3})(?:\s*[-–—]\s*(?:[1-9][0-9]{3})?)?""")

        // Preserve later release constraints even when the displayed preview came from an earlier result.
        private fun latestRelease(sources: List<JSONObject>): LocalDate? {
            var date: LocalDate? = null
            for (source in sources) for (field in source.keys()) {
                if (field.length > 32 || fieldName(field) !in releaseFields || source.isNull(field)) continue
                val label = when (val raw = source.opt(field)) {
                    is Int -> raw.toString()
                    is String -> if (raw.length <= 40) raw.trim() else return LocalDate.MAX
                    else -> return LocalDate.MAX
                }
                if (label.isEmpty()) continue
                val year = yearLabel.matchEntire(label)?.groupValues?.get(1)?.toInt()
                val next = if (year != null) LocalDate.of(year, 1, 1)
                    else runCatching { LocalDate.parse(label.take(10)) }.getOrNull() ?: return LocalDate.MAX
                if (date == null || next > date) date = next
            }
            return date
        }

        fun from(meta: JSONObject): GroupPreview {
            val links = meta.optJSONArray("links")
            val tags = meta.optJSONArray("genres")
            if (meta.opt("type") != "movie" && meta.opt("type") != "series" || !hasOneIdentity(meta) ||
                (links?.length() ?: 0) > 128 || !meta.isNull("links") && links == null ||
                hintKeys.any { !meta.isNull(it) && meta.optJSONObject(it) == null } ||
                !meta.isNull("genres") && tags == null || (tags?.length() ?: 0) > 32) return GroupPreview(null, null, true)
            var allowed: Set<String>? = null
            var blocked = emptySet<String>()
            val calendar = meta.episodeCalendarHints()
            val sources = listOf(meta) + hintKeys.mapNotNull(meta::optJSONObject)
            val extra = if (tags == null) emptySet() else {
                val labels = List(tags.length()) { i ->
                    val label = tags.opt(i) as? String ?: return GroupPreview(null, null, true)
                    if (label.length > 64 || !publicLabel(label)) return GroupPreview(null, null, true)
                    label
                }
                genres(labels)
            }
            var rating: String? = null
            var time: Int? = null
            var ambiguousRating = false
            var ambiguousTime = false
            var restricted = false
            fun addRating(raw: Any?) {
                val value = (raw as? String)?.takeIf { it.length <= 24 }?.trim()?.uppercase()
                if (value == null || value.isEmpty() || rating != null && rating != value) ambiguousRating = true
                if (raw is Number && raw.toDouble() >= 18 ||
                    raw is String && raw.isNotBlank() && !publicLabel(raw) { it.trim().uppercase() !in adultRatings })
                    restricted = true
                rating = value
            }
            fun addTime(raw: Any?) {
                val value = minutes(raw)
                if (value == null || time != null && time != value) ambiguousTime = true
                time = value
            }
            for (source in sources) for (field in source.keys()) {
                if (field.length > 32 || source.isNull(field)) continue
                if (source === calendar && field == "hasScheduledVideos") continue
                val value = source.opt(field)
                when (val name = fieldName(field)) {
                    in ratingLinks -> addRating(value)
                    in timeLinks -> addTime(value)
                    in blockedLinks -> if (value != false) restricted = true
                    in visibilityLinks -> if (value != true) restricted = true
                    in territories -> {
                        val codes = regionCodes(source, field) ?: return GroupPreview(null, null, true)
                        if (name == "blockedregions" || name == "excludedregions") blocked = blocked + codes
                        else allowed = allowed?.intersect(codes) ?: codes
                    }
                }
            }
            if (links != null) for (index in 0 until links.length()) {
                val link = links.optJSONObject(index) ?: continue
                val category = (link.opt("category") as? String)?.takeIf { it.length <= 32 }?.trim()?.lowercase()
                when (category?.replace(separators, "")) {
                    in ratingLinks -> addRating(link.opt("name"))
                    in timeLinks -> addTime(link.opt("name"))
                    in blockedLinks -> if (link.opt("name") != false) restricted = true
                    in visibilityLinks -> if (link.opt("name") != true) restricted = true
                }
            }
            return GroupPreview(rating.takeUnless { ambiguousRating }, time.takeUnless { ambiguousTime }, restricted, extra, allowed, blocked,
                latestRelease(sources), if (restricted) null else DiscoverFacts.read(meta))
        }
    }
}

/** A repeated identity can revoke a group choice. Keep the original Home card and its display hints. */
internal fun MetaItem.withGroupEvidence(other: MetaItem): MetaItem {
    val live = liveEvidence || other.liveEvidence
    // A later page may withdraw a station or reuse its ID for a different channel.
    val combined = if (live && (name != other.name || groupPreview?.sensitive == true || other.groupPreview?.sensitive == true))
        GroupPreview(null, null, true)
    else groupPreview?.let { first ->
        other.groupPreview?.takeIf { name == other.name && genres == other.genres &&
            (liveSource == null || year == other.year) }?.let(first::intersect)?.let { shared ->
            if (description == other.description) shared else shared.copy(shelfFacts = null)
        }
    } ?: if (groupPreview != null || other.groupPreview != null) {
        // A conflicting merge is an explicit veto. A null preview denotes ordinary local content.
        GroupPreview(null, null, sensitive = true)
    } else null
    val aliases = if (other.liveAliases.isEmpty()) liveAliases else liveAliases + other.liveAliases
    val denySearch = searchDenied || other.searchDenied
    return if (groupPreview == combined && liveEvidence == live && liveAliases == aliases && searchDenied == denySearch) this
        else copy(groupPreview = combined, liveEvidence = live, liveAliases = aliases, searchDenied = denySearch)
}

internal fun mergeHomePreviews(
    original: List<MetaItem>, next: List<MetaItem>, limit: Int = Int.MAX_VALUE,
): List<MetaItem> {
    val items = linkedMapOf<Pair<MediaType, String>, MetaItem>()
    for (item in original.asSequence() + next.asSequence()) {
        val key = item.type to item.id
        items[key] = items[key]?.withGroupEvidence(item) ?: item
        if (items.size >= limit) break
    }
    return items.values.toList()
}
