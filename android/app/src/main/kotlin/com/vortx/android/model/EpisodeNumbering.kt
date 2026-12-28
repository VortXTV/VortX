package com.vortx.android.model

import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest

internal enum class AlternateOrder { AIRED, DVD, ABSOLUTE }

/** Titles, artwork and playback fields never enter the numbering UI or its saved choices. */
internal data class NumberedEpisode(
    val id: String, val season: Int?, val number: Int, val released: String?,
)

/** An optional, read-only projection of the selected metadata response. It grants no playback authority. */
@ConsistentCopyVisibility
data class EpisodeNumbering private constructor(
    internal val series: String,
    internal val source: String,
    internal val provider: List<NumberedEpisode>,
    internal val orders: Map<AlternateOrder, List<NumberedEpisode>>,
) {
    override fun toString() = "EpisodeNumbering"

    // A position is meaningful only in this exact pair of sorted inventories. Include missing and
    // unused records too, so a changed catalogue cannot silently reassign either end of a link.
    internal val stamp by lazy {
        val digest = MessageDigest.getInstance("SHA-256")
        fun record(value: String) = digest.update("${value.length}:$value".toByteArray())
        record(series)
        record(source)
        fun rows(list: List<NumberedEpisode>) {
            record(list.size.toString())
            for (row in list) {
                record(row.id)
                record(row.season.toString())
                record(row.number.toString())
                record(row.released.orEmpty())
            }
        }
        rows(provider)
        for (type in AlternateOrder.entries) {
            record(type.name)
            rows(orders[type].orEmpty())
        }
        digest.digest().toHexString()
    }

    internal fun matches(detail: MetaDetail): Boolean {
        if (detail.id != series || detail.type != MediaType.SERIES || detail.liveSource != source ||
            detail.liveEvidence || detail.hasEpisodeChoices || detail.numbering != this ||
            detail.videos.size != provider.size) return false
        val actual = detail.videos.associateBy { it.id }
        return provider.all { row ->
            val video = actual[row.id] ?: return@all false
            video.hasExplicitEpisode && video.hasExplicitSeason && video.season == row.season &&
                video.episode == row.number && video.released == row.released && video.mayAutoAdvance()
        }
    }

    internal companion object {
        private val safeId = Regex("""[A-Za-z0-9][A-Za-z0-9_.:-]{0,511}""")
        private val titleId = Regex("""tt[0-9]+""", RegexOption.IGNORE_CASE)
        private val sorted = compareBy<NumberedEpisode>({ it.season }, { it.number })
        private val denied = setOf("private", "isprivate", "restricted", "isrestricted", "live", "islive",
            "scheduled", "isscheduled", "hasscheduledvideos", "draft", "isdraft", "isdeleted", "deleted",
            "isunavailable", "unavailable", "unreleased", "isunreleased", "upcoming", "isupcoming", "partial",
            "ispartial", "hasmore", "truncated", "withdrawn", "removed", "blocked", "hidden", "ishidden",
            "istrailer", "trailer", "ispreview", "ispart", "iswithdrawn", "isremoved", "isblocked",
            "isunaired", "unaired", "islocked", "locked", "isexpired", "expired", "isdisabled", "disabled",
            "isplaceholder", "istruncated", "isextra", "isextras", "isclip", "issample")
        private val statusVeto = setOf("blocked", "deleted", "draft", "hidden", "live", "partial", "private",
            "removed", "restricted", "scheduled", "unavailable", "unreleased", "upcoming", "withdrawn", "unaired", "locked", "expired", "disabled")
        private val alternateFields = setOf("airedseason", "airedepisode", "airedepisodenumber", "dvdseason",
            "dvdepisode", "dvdepisodenumber", "absolutenumber")
        private fun key(value: String) = value.filter(Char::isLetterOrDigit).lowercase()

        /** Reject conflicting aliases before display coercions can turn them into equivalent rows. */
        private fun fields(
            row: JSONObject, title: String, id: String?, source: String, order: AlternateOrder? = null,
        ): Map<String, Int> {
            val numbers = mutableMapOf<String, Int>()
            fun inspect(obj: JSONObject) {
                for (name in obj.keys()) {
                    val field = key(name)
                    val value = obj.opt(name)
                    when (field) {
                        "behaviorhints", "behaviourhints" -> {
                            require(row === obj && value is JSONObject)
                            inspect(value)
                        }
                        "order", "episodeorder", "ordertype" -> require(value == (order?.name?.lowercase() ?: "provider"))
                        "episodeorders" -> require(id == null && order == null && row === obj && name == "episodeOrders")
                        "id" -> require(value == (id ?: title))
                        "type" -> require(value == "series" || id != null && value == "episode")
                        "titleid", "parentid", "metaid", "seriesid", "showid" -> require(value == title)
                        "episodeid", "videoid" -> require(id != null && value == id)
                        "providerid", "sourceid", "addonid", "source", "provider", "installationid" -> require(value == source)
                        "transporturl", "manifesturl", "addonurl", "addonbase", "providerurl", "sourceurl" -> {
                            require(value is String && value.length in 1..8192 &&
                                MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString() == source)
                        }
                        "season", "seasonnumber" -> require(value == row.opt("season"))
                        "episode", "episodenumber" -> require(value == row.opt("episode"))
                        "released" -> if (id != null) require(value is String && value == row.opt("released"))
                        "available", "isavailable", "complete", "iscomplete", "isreleased", "isaired",
                        "hasaired", "aired", "hasreleased", "enabled", "isenabled" -> require(value == true)
                        "status" -> require(value is String && key(value) !in statusVeto)
                        "partid", "partnumber", "partindex" -> error("Ambiguous episode part")
                        in denied -> require(value == false)
                        in alternateFields -> {
                            require(id != null && value is Int && value >= 0)
                            val canonical = if (field.endsWith("episodenumber")) field.removeSuffix("number") else field
                            require(numbers.getOrPut(canonical) { value } == value)
                        }
                    }
                }
            }
            inspect(row)
            return numbers
        }

        private fun position(type: AlternateOrder, fields: Map<String, Int>, id: String, date: String?): NumberedEpisode? {
            if (type == AlternateOrder.ABSOLUTE) {
                val number = fields["absolutenumber"] ?: return null
                require(number > 0)
                return NumberedEpisode(id, null, number, date)
            }
            val prefix = type.name.lowercase()
            val season = fields["${prefix}season"]
            val number = fields["${prefix}episode"]
            if (season == null && number == null) return null
            require(season != null && number != null && number > 0)
            return NumberedEpisode(id, season, number, date)
        }

        private fun inventory(
            rows: JSONArray, title: String, source: String, type: AlternateOrder?,
            alternates: MutableMap<AlternateOrder, MutableList<NumberedEpisode>>,
        ): List<NumberedEpisode> {
            require(rows.length() in 1..10_000)
            return List(rows.length()) { index ->
                val row = requireNotNull(rows.optJSONObject(index))
                val id = requireNotNull(row.opt("id") as? String)
                require(safeId.matches(id) && !titleId.matches(id) && id != title)
                val fields = fields(row, title, id, source, type)
                val date = row.opt("released") as? String
                require(date == null || date.isNotBlank() && Episode(id, "", 0, 1, released = date).mayAutoAdvance())
                if (type == null) {
                    for (order in AlternateOrder.entries) {
                        val alt = position(order, fields, id, date) ?: continue
                        alternates.getOrPut(order) { mutableListOf() }.add(alt)
                    }
                }
                if (type == AlternateOrder.ABSOLUTE) {
                    require(fields.size == 1 && !row.has("season") && !row.has("episode"))
                    val absolute = requireNotNull(position(type, fields, id, date))
                    require(':' !in id || id == "$title:${absolute.number}")
                    absolute
                } else {
                    require(type == null || fields.isEmpty())
                    val season = requireNotNull(row.opt("season") as? Int)
                    val number = requireNotNull(row.opt("episode") as? Int)
                    require(season >= 0 && number > 0)
                    require(':' !in id || id == "$title:$season:$number" ||
                        title.startsWith("kitsu:") && season == 1 && id == "$title:$number")
                    NumberedEpisode(id, season, number, date)
                }
            }
        }

        private fun unique(rows: List<NumberedEpisode>): List<NumberedEpisode> {
            require(rows.distinctBy { it.id }.size == rows.size)
            require(rows.distinctBy { it.season to it.number }.size == rows.size)
            return rows.sortedWith(sorted)
        }

        fun from(meta: JSONObject, root: JSONObject, source: String?): EpisodeNumbering? {
            if (source == null || meta.opt("type") != "series") return null
            val title = meta.opt("id") as? String ?: return null
            val videos = meta.optJSONArray("videos") ?: return null
            val items = root.optJSONArray("metaItems") ?: return null
            if (items.length() != 1 || !safeId.matches(title) || videos.length() !in 1..10_000) return null
            fun matches(path: JSONObject?) = path?.opt("resource") == "meta" && path.opt("type") == "series" &&
                path.opt("id") == title && path.optJSONArray("extra")?.length() == 0
            if (!matches(root.optJSONObject("selected")?.optJSONObject("metaPath")) ||
                !matches(items.optJSONObject(0)?.optJSONObject("request")?.optJSONObject("path"))) return null
            // Ordinary series provide only the provider order. Do not build a second inventory for them.
            if (!meta.has("episodeOrders") && (0 until videos.length()).none { index ->
                    val row = videos.optJSONObject(index) ?: return@none false
                    row.keys().asSequence().any { name -> key(name) in alternateFields }
                }) return null
            return try {
                fields(meta, title, null, source)
                val sets = mutableMapOf<AlternateOrder, MutableList<NumberedEpisode>>()
                val provider = unique(inventory(videos, title, source, null, sets))
                if (meta.has("episodeOrders")) {
                    val orders = requireNotNull(meta.optJSONArray("episodeOrders"))
                    require(orders.length() in 1..AlternateOrder.entries.size)
                    repeat(orders.length()) { i ->
                        val order = requireNotNull(orders.optJSONObject(i))
                        val type = AlternateOrder.entries.singleOrNull { it.name.lowercase() == order.opt("order") }
                        require(type != null && type !in sets && order.opt("seriesId") == title)
                        fields(order, title, null, source, type)
                        sets[type] = inventory(requireNotNull(order.optJSONArray("videos")), title, source, type, sets).toMutableList()
                    }
                }
                if (sets.isEmpty()) null else EpisodeNumbering(title, source, provider, sets.mapValues { unique(it.value) })
            } catch (_: IllegalArgumentException) {
                null
            } catch (_: IllegalStateException) {
                null
            }
        }
    }
}
