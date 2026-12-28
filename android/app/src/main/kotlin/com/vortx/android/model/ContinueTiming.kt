package com.vortx.android.model

import org.json.JSONObject

private const val UTC_DAY = 86_400_000L

internal data class ContinueAir(
    val lastAt: Long?, val left: Int?, val next: PreferredEpisode?, val nextAt: Long?, val daysUntilNext: Long?,
)

/** The display parser may skip malformed rows or substitute missing coordinates. Check the original list
 * before using it for a count. Nothing in this projection can select an episode for playback. */
@ConsistentCopyVisibility
data class ContinueSchedule internal constructor(
    private val title: String, private val rows: List<Pair<PreferredEpisode, Long>>,
) {
    override fun toString() = "ContinueSchedule"

    internal fun releasedAt(id: String, episode: PreferredEpisode): Long? {
        if (title != id || episode.season == 0) return null
        val origin = episode.copy(upNext = false)
        return rows.firstOrNull { it.first == origin }?.second
    }

    internal fun watched(index: JSONObject?): Set<String>? {
        if (index == null) return null
        if (!index.has(title)) return emptySet()
        val seen = index.optJSONArray(title) ?: return null
        if (seen.length() > 10_000) return null
        val ids = rows.mapTo(hashSetOf()) { it.first.videoIdentity }
        val watched = hashSetOf<String>()
        for (i in 0 until seen.length()) {
            val id = seen.opt(i) as? String ?: return null
            if (id !in ids || !watched.add(id)) return null
        }
        return watched
    }

    internal fun air(now: Long, watched: Set<String>?, anchor: PreferredEpisode): ContinueAir {
        var left = 0
        var latest: Long? = null
        var next: Pair<PreferredEpisode, Long>? = null
        for (row in rows) {
            if (row.first.season == 0) continue
            if (row.second > now) {
                if (next == null || row.second < next.second) next = row
            } else {
                if (latest == null || row.second > latest) latest = row.second
                // A live rewatch still needs finishing. An Up Next card names its completed predecessor.
                val current = row.first.videoIdentity == anchor.videoIdentity
                if (if (current) !anchor.upNext else watched != null && row.first.videoIdentity !in watched) left++
            }
        }
        return ContinueAir(latest, left.takeIf { watched != null }, next?.first, next?.second,
            next?.let { Math.floorDiv(it.second, UTC_DAY) - Math.floorDiv(now, UTC_DAY) })
    }

    internal companion object {
        private val denied = setOf("private", "isprivate", "isdraft", "draft", "live", "islive", "unavailable",
            "isunavailable", "withdrawn", "removed", "hasmore", "partial", "ispartial", "truncated", "hasscheduledvideos",
            "istrailer", "ispreview", "hidden", "ishidden", "scheduled", "isscheduled", "isupcoming", "upcoming",
            "isunreleased", "unreleased", "isdeleted", "isremoved", "iswithdrawn", "ispart", "multipart", "ismultipart",
            "isextras", "isextra", "isteaser", "issample", "blocked", "isblocked", "issplit", "isunaired", "unaired")
        private val affirmative = setOf("available", "isavailable", "complete", "iscomplete", "isreleased", "isaired", "aired")
        private val statuses = setOf("unreleased", "unavailable", "withdrawn", "deleted", "removed", "private", "scheduled",
            "upcoming", "blocked", "draft", "unaired", "live", "trailer", "preview", "partial")
        private fun canonical(key: String) = key.filter(Char::isLetterOrDigit).lowercase()

        // Providers use both camel case and snake case, including inside their behavior hints. Check every
        // spelling separately so a valid primary field cannot conceal a contradictory alias.
        private fun suitable(raw: JSONObject, title: String, unit: String? = null): Boolean {
            fun fields(obj: JSONObject): Boolean {
                for (key in obj.keys()) {
                    val value = obj.opt(key)
                    val valid = when (canonical(key)) {
                        "behaviorhints", "behaviourhints" -> obj === raw && value is JSONObject && fields(value)
                        "id" -> value == (unit ?: title)
                        "metaid", "parentid", "seriesid", "showid", "titleid" -> value == title
                        "videoid", "episodeid" -> value == unit
                        "season", "seasonnumber" -> unit == null || value == raw.opt("season")
                        "episode", "episodenumber" -> unit == null || value == raw.opt("episode")
                        "released" -> value is String && value == raw.opt("released")
                        "type" -> value == "series" || unit != null && value == "episode"
                        "special", "isspecial" -> value == false || value == true && raw.opt("season") == 0
                        "episodetype" -> value is String && canonical(value) in setOf("regular", "standard", "episode",
                            "finale", "seasonfinale", "seriesfinale", "midseason", "premiere")
                        "status" -> value is String && canonical(value) !in statuses
                        "part", "parts", "partnumber", "partcount", "partindex", "partid" -> false
                        in denied -> value == false
                        in affirmative -> value == true
                        else -> true
                    }
                    if (!valid) return false
                }
                return true
            }
            return fields(raw)
        }

        fun from(meta: JSONObject): ContinueSchedule? {
            if (meta.opt("type") != "series") return null
            val id = (meta.opt("id") as? String)?.takeIf { it.isNotBlank() && it.length <= 512 } ?: return null
            if (!suitable(meta, id)) return null
            val videos = meta.optJSONArray("videos") ?: return null
            if (videos.length() !in 1..10_000) return null
            val ids = hashSetOf<String>()
            val seasons = mutableMapOf<Int, MutableSet<Int>>()
            val rows = List(videos.length()) { index ->
                val row = videos.optJSONObject(index) ?: return null
                val unit = (row.opt("id") as? String)?.takeIf { it.length in 1..512 && it.isNotBlank() } ?: return null
                val season = row.opt("season") as? Int ?: return null
                val episode = row.opt("episode") as? Int ?: return null
                if (season < 0 || episode < 1 || !suitable(row, id, unit) || unit == id ||
                    (':' in unit && unit != "$id:$season:$episode") || !ids.add(unit) ||
                    !seasons.getOrPut(season) { hashSetOf() }.add(episode)) return null
                val raw = row.opt("released") as? String ?: return null
                val time = Episode(unit, "", season, episode, released = raw).automaticReleaseAtMs
                    ?.takeIf { it != Long.MAX_VALUE } ?: return null
                PreferredEpisode(season, episode, unit) to time
            }
            val regular = seasons.filterKeys { it > 0 }
            if (regular.isEmpty() || regular.keys.max() != regular.size || regular.values.any { it.max() != it.size }) return null
            for (key in meta.keys()) {
                when (canonical(key)) {
                    "numberofepisodes", "episodecount", "totalepisodes" ->
                        if (meta.opt(key) != regular.values.sumOf { it.size }) return null
                    "numberofseasons", "seasoncount", "totalseasons" -> if (meta.opt(key) != regular.size) return null
                }
            }
            return ContinueSchedule(id, rows.sortedWith(compareBy({ it.first.season }, { it.first.episode })))
        }
    }
}

/** Local only. Preserve exact input milliseconds, never reverse a rounded progress fraction. */
@ConsistentCopyVisibility
data class ContinueTiming internal constructor(
    private val id: String, private val type: MediaType, private val episode: PreferredEpisode?,
    private val at: Long?, private val offsetMs: Long?, private val durationMs: Long?,
    private val schedule: ContinueSchedule? = null, private val watched: Set<String>? = null,
    private val releasedAt: Long? = null,
) {
    override fun toString() = "ContinueTiming"

    private fun matches(item: MetaItem) = id == item.id && type == item.type && item.preferredEpisode == episode &&
        at == item.continueWatchingActivityAtMillis && item.continueWatchingUnavailableMessage == null && !item.serverTitleOnly

    internal fun remaining(item: MetaItem, now: Long): Long? {
        if (!matches(item) || releasedAt != null && releasedAt > now || item.watched || episode?.upNext == true || at == null || at !in 1..now ||
            durationMs == null || durationMs !in 1..31_536_000_000L || offsetMs == null || offsetMs !in 0 until durationMs ||
            item.resumeSeconds != offsetMs / 1000.0 || item.progress?.let { it !in 0f..<1f } == true) return null
        return durationMs - offsetMs
    }

    internal fun withSchedule(item: MetaItem, source: ContinueSchedule?, index: JSONObject?): ContinueTiming {
        if (source == null || !matches(item) || episode == null) return this
        val release = source.releasedAt(id, episode) ?: return this
        return copy(schedule = source, watched = source.watched(index), releasedAt = release)
    }

    internal fun air(item: MetaItem, now: Long): ContinueAir? =
        if (matches(item) && episode != null && releasedAt != null && releasedAt <= now)
            schedule?.air(now, watched, episode) else null

    internal companion object {
        private fun exact(value: Any?): Long? = when (value) {
            is Long -> value
            is Int -> value.toLong()
            else -> null
        }

        /** Local playback publishes seconds. Retain already-normalized modern millisecond snapshots. */
        fun activityMillis(value: Any?): Long? {
            val clock = exact(value) ?: return null
            return when (clock) {
                in 1L..253_402_300_799L -> clock * 1000L
                in 1_000_000_000_000L..253_402_300_799_999L -> clock
                else -> null
            }
        }

        fun from(item: MetaItem, raw: JSONObject, legacy: Boolean = false): ContinueTiming? {
            val state = if (legacy) raw.optJSONObject("state") ?: return null else raw
            val video = if (legacy) state.opt("video_id") ?: state.opt("videoId") else raw.opt("videoId")
            if (item.id.isBlank() || raw.opt("type") != item.type.id ||
                !legacy && activityMillis(raw.opt("updatedAt")) != item.continueWatchingActivityAtMillis) return null
            when (item.type) {
                MediaType.MOVIE -> if (video != null && video != JSONObject.NULL && video != item.id) return null
                MediaType.SERIES -> {
                    val target = item.preferredEpisode ?: return null
                    if (video != "${item.id}:${target.season}:${target.episode}" || target.videoIdentity != video) return null
                }
                else -> return null
            }
            val offset = if (raw.has("watched") && raw.opt("watched") != false) null
                else exact(state.opt(if (legacy) "timeOffset" else "offsetMs"))
            return ContinueTiming(item.id, item.type, item.preferredEpisode, item.continueWatchingActivityAtMillis,
                offset, exact(state.opt(if (legacy) "duration" else "durationMs")))
        }
    }
}
