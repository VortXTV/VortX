package com.vortx.android.model

import com.vortx.android.home.HomeLayout
import com.vortx.android.iptv.guideDigest
import org.json.JSONArray
import org.json.JSONObject

/** Display evidence from one admitted preview. Never persist it or use an alternate name as an ID. */
@ConsistentCopyVisibility
data class SearchTitleFacts internal constructor(
    internal val key: String?,
    internal val provider: String?,
    internal val year: Int?,
    internal val seasons: Set<Int>,
    internal val regions: Set<String>,
    internal val aliases: Set<String>,
    internal val edition: String?,
    internal val saved: Boolean,
    private val route: Map<String, String>,
) {
    override fun toString() = "SearchTitleFacts"

    /** Compare each known field across the whole route, including when the tapped row is sparse. */
    internal class RouteEvidence {
        private val seen = mutableMapOf<String, String>()
        private val labels = mutableSetOf<Set<String>>()
        private val ids = mutableSetOf<Set<String>>()

        // One row can carry both a language edition and a release cut. Compare complete
        // observations so a sparse middle row cannot hide two incompatible variants.
        private fun compatible(values: Set<String>, previous: MutableSet<Set<String>>): Boolean {
            if (values.isEmpty()) return true
            if (previous.any { !it.containsAll(values) && !values.containsAll(it) }) return false
            previous.add(values)
            return true
        }

        fun conflictsWith(item: SearchTitleFacts): Boolean {
            val claims = item.route
            if ("conflict" in claims || claims.any { (field, value) ->
                    seen.putIfAbsent(field, value)?.let { it != value } == true
                }) return true
            return !compatible(editionFields.mapNotNull(claims::get).toSet(), labels) ||
                !compatible(editionFields.mapNotNull { claims[it + "id"] }.toSet(), ids)
        }
    }

    internal companion object {
        private val unsafe = setOf("hidden", "ishidden", "private", "isprivate", "removed", "deleted", "hiddenfromsearch",
            "blocked", "isblocked", "restricted", "isrestricted", "agerestricted", "isagerestricted",
            "adult", "isadult", "nsfw", "isnsfw", "unavailable", "isunavailable", "regionblocked",
            "isspoiler", "spoiler", "sensitive", "issensitive", "explicit", "isexplicit")
        private val ageFields = setOf("certification", "mpaa", "contentrating", "agerating", "rated", "mpaarating",
            "certificate", "maturityrating", "agecertification", "minimumage")
        private val restrictedRatings = setOf("NC17", "X", "XX", "XXX", "R18", "18", "18A", "X18", "TVX")
        private val required = setOf("visible", "isvisible", "available", "isavailable", "regionallowed")
        private val routeFields = setOf("editionid", "versionid", "cutid", "defaultvideoid", "featuredvideoid", "episodenumbering",
            "numbering", "episodeorder", "videoid", "episode", "season")
        private val editionFields = listOf("edition", "cut", "version")
        private val versions = setOf("edition", "editionname", "cut", "cutname", "version", "versionname")
        private val aliases = setOf("originalname", "originaltitle", "alias", "aliases", "aka", "akas",
            "alternatename", "alternatenames", "alternatetitle", "alternatetitles", "alternativetitle",
            "alternativetitles", "alsoknownas", "transliteration", "transliterations", "romanizedtitle")
        private val regions = setOf("country", "countries", "region", "regions", "origincountry", "productioncountries")
        private val separators = Regex("[ _-]")
        private val seasonNumber = Regex("0|[1-9][0-9]{0,3}")
        private fun label(value: Any?) = (value as? String)?.takeIf { it.length <= 160 }?.trim()
            ?.takeIf { HomeLayout.validLabel(it) && it.none { c -> c in '\u202a'..'\u202e' || c in '\u2066'..'\u2069' } }

        // Artwork URLs and live ratings can change between two requests for the very same page.
        // Keep all unfamiliar fields, including provider-specific release and episode identifiers.
        private val presentation = setOf("poster", "posterurl", "background", "backdrop", "logo", "thumbnail",
            "rating", "imdbrating", "ratings", "votecount", "voteaverage", "popularity")
        fun identity(raw: JSONObject, source: String = ""): String {
            val stable = JSONObject()
            for (key in raw.keys().asSequence().sorted()) {
                if (key.length > 32 || key.lowercase().replace(separators, "") !in presentation) {
                    stable.put(key, raw.opt(key))
                }
            }
            return guideDigest("$source|$stable")
        }

        fun visible(raw: JSONObject): Boolean {
            fun allowed(key: String, value: Any?) = when (key.lowercase().replace(separators, "")) {
                in unsafe -> value == false || value == 0 || value == "false"
                in ageFields -> value.toString().uppercase().filter(Char::isLetterOrDigit) !in restrictedRatings
                in required -> value == true || value == 1 || value == "true"
                else -> true
            }
            for (source in listOfNotNull(raw, raw.optJSONObject("behaviorHints"), raw.optJSONObject("behavior_hints"),
                raw.optJSONObject("behaviourHints"), raw.optJSONObject("behaviour_hints"))) {
                for (key in source.keys()) if (key.length <= 40 && !allowed(key, source.opt(key))) return false
            }
            val links = raw.optJSONArray("links") ?: return true
            for (i in 0 until links.length()) {
                val link = links.optJSONObject(i) ?: continue
                val key = link.opt("category") as? String ?: continue
                if (key.length <= 40 && !allowed(key, link.opt("name"))) return false
            }
            return true
        }

        fun read(raw: JSONObject, source: String?, provider: String?, saved: Boolean = false): SearchTitleFacts {
            val names = linkedSetOf<String>()
            val places = linkedSetOf<String>()
            val seasons = sortedSetOf<Int>()
            val editions = mutableSetOf<String>()
            val series = raw.opt("type") == "series"
            val route = mutableMapOf<String, String>()
            // A tap cannot choose between two incompatible variants of the same bare route.
            // Record disagreements even within one response or between it and its hints.
            fun remember(field: String, value: String) {
                if (route.putIfAbsent(field, value)?.let { it != value } == true) route["conflict"] = "1"
            }
            fun identifier(value: Any?) = when (value) {
                is String -> value.takeIf(String::isNotBlank)
                is Int, is Long -> value.toString()
                else -> null
            }
            fun season(value: Any?) {
                if (!series || value !is Int && value !is String) return
                val text = value.toString()
                if (seasonNumber.matches(text)) seasons += text.toInt()
            }
            fun field(key: String, value: Any?) {
                if (key.length > 40 || value == null || value === JSONObject.NULL) return
                val category = key.lowercase().replace(separators, "")
                val slot = when (category) {
                    "seasonnumber" -> "season"
                    "episodenumber" -> "episode"
                    "featuredvideoid" -> "defaultvideoid"
                    "episodeorder", "numbering" -> "episodenumbering"
                    else -> category
                }
                if (slot in routeFields) identifier(value)?.let { remember(slot, guideDigest(it)) }
                if (category == "season" || category == "seasonnumber") return season(value)
                if (category in versions) {
                    val kind = category.removeSuffix("name")
                    val record = value as? JSONObject
                    if (record != null && !visible(record)) return
                    val name = if (record == null) value else record.opt("name") ?: record.opt("title") ?: record.opt("label")
                    label(name)?.let {
                        editions.add(it)
                        remember(kind, it.lowercase())
                    }
                    identifier(record?.opt("id"))?.let { remember(kind + "id", guideDigest(it)) }
                    return
                }
                val destination = when (category) {
                    in aliases -> names
                    in regions -> places
                    else -> return
                }
                fun add(entry: Any?) {
                    if (destination.size >= 24) return
                    if (entry is JSONObject && !visible(entry)) return
                    val text = if (entry is JSONObject) entry.opt("title") ?: entry.opt("name") else entry
                    label(text)?.let(destination::add)
                }
                if (value is JSONArray) repeat(minOf(24, value.length())) { add(value.opt(it)) } else add(value)
            }
            for (objectValue in listOfNotNull(raw, raw.optJSONObject("behaviorHints"), raw.optJSONObject("behavior_hints"),
                raw.optJSONObject("behaviourHints"), raw.optJSONObject("behaviour_hints"))) {
                objectValue.keys().asSequence().take(96).forEach { field(it, objectValue.opt(it)) }
            }
            raw.optJSONArray("links")?.let { links ->
                repeat(minOf(64, links.length())) {
                    val link = links.optJSONObject(it) ?: return@repeat
                    if (visible(link)) field(link.opt("category") as? String ?: return@repeat, link.opt("name"))
                }
            }
            if (series) for (key in listOf("videos", "seasons")) {
                val entries = raw.optJSONArray(key) ?: continue
                repeat(minOf(512, entries.length())) {
                    val entry = entries.optJSONObject(it)
                    if (entry != null && visible(entry)) {
                        val number = entry.opt("season") ?: entry.opt("season_number") ?: entry.opt("seasonNumber")
                            ?: if (key == "seasons") entry.opt("number") else null
                        season(number)
                        val episode = entry.opt("episode")
                        val id = entry.opt("id") as? String
                        if (key == "videos" && !id.isNullOrBlank() && seasonNumber.matches(number.toString()) &&
                            seasonNumber.matches(episode.toString())) {
                            val video = guideDigest(id)
                            val coordinates = "$number:$episode"
                            remember("video:$video", coordinates)
                            remember("at:$coordinates", video)
                        }
                    } else if (entry == null && key == "seasons") season(entries.opt(it))
                }
            }
            names.remove(raw.opt("name"))
            // Without an exact source and a well-formed identity, preserve every occurrence.
            val id = raw.opt("id") as? String
            val key = if (source != null && !id.isNullOrBlank() && (raw.isNull("_id") || raw.opt("_id") == id) &&
                (series || raw.opt("type") == "movie")) identity(raw, source) else null
            val year = DiscoverFacts.read(raw).year
            if (year != null) route["year"] = year.toString()
            val edition = editions.take(3).joinToString(" · ").ifBlank { null }
            return SearchTitleFacts(key, label(provider)?.takeIf(HomeLayout::validName),
                year, seasons, places, names, edition, saved, route)
        }
    }
}

/** The same provider record may overlap a later page. A similar name or a bare ID proves nothing. */
internal fun distinctSearchTitles(items: List<MetaItem>): List<MetaItem> {
    val seen = hashSetOf<String>()
    return items.filter { it.searchFacts?.key?.let(seen::add) != false }
}
