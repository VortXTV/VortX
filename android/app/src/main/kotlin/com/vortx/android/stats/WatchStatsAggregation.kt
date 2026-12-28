package com.vortx.android.stats

import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneOffset
import kotlin.math.max
import kotlin.math.min

/**
 * The PURE, dependency-free core of Watch Stats: the normalized watch record, the computed stats, and
 * the deterministic aggregation that turns records into the numbers the screen renders. The Android
 * port of Apple `app/SourcesShared/WatchStatsAggregation.swift`.
 *
 * Nothing here touches the engine, the profile store, the file system, `org.json`, or any observable
 * state, so it is trivially unit-testable in isolation (see `test/.../stats/WatchStatsAggregationTest`).
 * [WatchStatsModel] owns the engine-coupled orchestration (which buckets / overlay / live models to
 * read) and funnels the decoded values through these pure helpers. Kept `java.time`-only ON PURPOSE:
 * it carries its OWN tolerant ISO-8601 parse rather than reusing an app formatter, so the aggregation
 * compiles and runs with no app types in scope.
 */

// MARK: - Value types

/** One completed or in-progress unit in a title. Group only after selecting a year. */
data class WatchRecord(
    val id: String,
    /** "movie" | "series". */
    val type: String,
    val name: String,
    val poster: String?,
    /** Only an independently measured duration may populate this value. */
    val watchSeconds: Double,
    /** Only measured plays. A watched mark, including an import, never supplies a play count. */
    val plays: Int,
    /** The UTC update time of this unit. Undated evidence belongs to all time only. */
    val lastWatched: Instant?,
    val unitId: String = id,
    /** Native history supplies true for a mark and false for progress. Measured summaries omit it. */
    val marked: Boolean? = null,
) {
    val isSeries: Boolean get() = type == "series"
    val isMovie: Boolean get() = type == "movie"
}

/** Fold numeric padding only after an exact, accepted series parent. Absolute episodes remain
 * distinct from seasonal ones. Opaque IDs, signs, overflow and extra components retain their spelling. */
internal fun normalizedEpisodeId(parent: String, unit: String): String {
    if (!unit.startsWith("$parent:") || ":0" !in unit) return unit
    val start = parent.length + 1
    val divider = unit.indexOf(':', start)
    fun number(from: Int, end: Int): Int? {
        if (from >= end || !(from until end).all { unit[it] in '0'..'9' }) return null
        return unit.substring(from, end).toIntOrNull()
    }
    val episode = number(if (divider < 0) start else divider + 1, unit.length)?.takeIf { it > 0 } ?: return unit
    if (divider < 0) return "$parent:$episode"
    val season = number(start, divider) ?: return unit
    return "$parent:$season:$episode"
}

/** One genre's share of watch time within the current scope. */
data class GenreStat(val name: String, val seconds: Double, val titles: Int = 0)

/** The single title the user sank the most into (the "longest binge"). */
data class BingeStat(val name: String, val type: String, val seconds: Double, val episodes: Int)

/** One row of the "most watched" list. */
data class TitleStat(
    val id: String,
    val name: String,
    val type: String,
    val poster: String?,
    val seconds: Double,
    val plays: Int,
    val lastWatched: Instant? = null,
)

/** The fully computed stats for one scope (all time, or one year). Pure output; the view only formats it. */
data class WatchStats(
    val scopeLabel: String,
    val totalWatchSeconds: Double,
    val titlesCount: Int,
    val moviesCount: Int,
    val seriesCount: Int,
    val episodesCount: Int,
    val topGenres: List<GenreStat>,
    /** How many scoped titles had a locally known genre (so the view can caption the genre card honestly). */
    val genreCoverage: Int,
    val longestBinge: BingeStat?,
    val topTitles: List<TitleStat>,
    val recordCount: Int,
    val markCount: Int,
) {
    /** True when there is anything at all to show. */
    val hasData: Boolean get() = titlesCount > 0

    companion object {
        /** How many titles to surface in the "most watched" list and the internal work caps. */
        const val TOP_TITLES_LIMIT = 8
        const val TOP_GENRES_LIMIT = 6

        /**
         * Corruption ceiling for a single title and the displayed all-series total. One million watched
         * episodes is already far beyond a human lifetime, while keeping the value small enough that every
         * aggregate remains mechanically non-trapping even when a producer hands us Int.MAX_VALUE.
         */
        const val MAXIMUM_PLAY_COUNT = 1_000_000

        /**
         * The VOD content types this screen counts. Live TV / channels and the internal "other" docs are
         * excluded (they are not "titles watched").
         */
        fun isVODType(type: String): Boolean = type == "movie" || type == "series"

        /** The app's own internal library docs (e.g. the `stremiox:profiles` sync doc) must never count. */
        fun isInternalID(id: String): Boolean = id.startsWith("stremiox:") || id.startsWith("vortx:")

        /**
         * Corruption guard: keep a finite, non-negative value and cap it at an absurdly high ceiling so a
         * single bad accumulator can never dominate the total. Real values sit far below this.
         */
        fun clampSeconds(seconds: Double): Double {
            if (!seconds.isFinite() || seconds <= 0.0) return 0.0
            return min(seconds, 500_000.0 * 3600.0)
        }

        fun clampPlayCount(value: Int): Int = min(max(value, 0), MAXIMUM_PLAY_COUNT)

        /** The UTC year of an instant (year-in-review buckets by UTC so a title's year is stable device-to-device). */
        fun yearOf(instant: Instant): Int = instant.atZone(ZoneOffset.UTC).year

        /**
         * Tolerant ISO-8601 parse for a stored `lastWatched`. The engine writes up to nanosecond fractional
         * seconds (e.g. "2026-05-13T05:50:02.786798226Z"), so try the offset-date-time and instant forms
         * first (both accept up to nanoseconds) and finally fall back to the leading calendar day. Only the
         * year is load-bearing (year-in-review scoping), so pinning a UTC day when the full timestamp is
         * over-precise is enough; null when absent / unparseable.
         */
        fun parseISODate(raw: String?): Instant? {
            if (raw.isNullOrEmpty()) return null
            runCatching { OffsetDateTime.parse(raw).toInstant() }.getOrNull()?.let { return it }
            runCatching { Instant.parse(raw) }.getOrNull()?.let { return it }
            if (raw.length >= 10) {
                runCatching {
                    LocalDate.parse(raw.substring(0, 10)).atStartOfDay(ZoneOffset.UTC).toInstant()
                }.getOrNull()?.let { return it }
            }
            return null
        }

        /**
         * Compute the stats over already-scoped records. Pure and deterministic (no I/O), so it is trivially
         * testable and cheap enough to run on every scope change.
         */
        fun compute(
            records: List<WatchRecord>,
            genresByTitle: Map<Pair<String, String>, List<String>>,
            scopeLabel: String,
            topTitles: Int,
            topGenres: Int,
            checkActive: () -> Unit = {},
        ): WatchStats {
            // Scope by UTC year before combining episodes. One series contributes one title,
            // one ranking and one genre allocation, however many dated units it contains.
            // Keep one accumulator per title. Avoid materializing every episode group and
            // sorting a second full-size list just to show the first few titles.
            val byTitle = HashMap<Pair<String, String>, WatchRecord>()
            val units = HashMap<Triple<String, String, String>, WatchRecord>()
            var episodes = 0
            var marks = 0
            var counted = 0
            for ((i, source) in records.withIndex()) {
                if (i % 512 == 0) checkActive()
                if (!isVODType(source.type) || source.id.isBlank() || isInternalID(source.id) ||
                    source.unitId.isBlank() || isInternalID(source.unitId)) continue
                // Import fields such as runtime, playhead and times watched cannot become elapsed time.
                // Resolve repeated units before counting marks, independently of input order.
                val row = if (source.marked == null) {
                    if (source.isSeries) episodes = boundedPlayTotal(episodes, source.plays)
                    counted++
                    source
                } else {
                    val id = if (source.isSeries) normalizedEpisodeId(source.id, source.unitId) else source.id
                    val unit = Triple(source.type, source.id, id)
                    val old = units[unit]
                    if (old != null) {
                        val order = compareValues(old.lastWatched, source.lastWatched)
                        if (order > 0 || order == 0 && old.marked == true) continue
                    } else counted++
                    val change = (if (source.marked) 1 else 0) - (if (old?.marked == true) 1 else 0)
                    marks += change
                    if (source.isSeries && source.unitId != source.id) episodes += change
                    units[unit] = source
                    if (source.plays == 0 && source.watchSeconds == 0.0) source else source.copy(plays = 0, watchSeconds = 0.0)
                }
                val key = row.type to row.id
                val previous = byTitle[key]
                val latest = if (previous != null && (previous.lastWatched ?: Instant.MIN) >
                    (row.lastWatched ?: Instant.MIN)) previous else row
                val seconds = clampSeconds((previous?.watchSeconds ?: 0.0) + clampSeconds(row.watchSeconds))
                val plays = boundedPlayTotal(previous?.plays ?: 0, row.plays)
                byTitle[key] = if (previous == null && seconds == row.watchSeconds && plays == row.plays) row else
                    latest.copy(poster = latest.poster ?: previous?.poster ?: row.poster, watchSeconds = seconds, plays = plays)
            }
            var movies = 0
            var series = 0
            var totalSeconds = 0.0
            var covered = 0
            val genreSeconds = java.util.TreeMap<String, Double>(String.CASE_INSENSITIVE_ORDER)
            val genreTitles = java.util.TreeMap<String, Int>(String.CASE_INSENSITIVE_ORDER)
            val descending = compareByDescending<WatchRecord> { it.watchSeconds }.thenByDescending { it.plays }
                .thenByDescending { it.lastWatched }.thenBy { it.type }.thenBy { it.id }
            val ranked = java.util.PriorityQueue(descending.reversed())
            var bestSeries: WatchRecord? = null
            var bestMovie: WatchRecord? = null
            val bingeOrder = compareBy<WatchRecord>({ it.plays }, { it.watchSeconds }, { it.id })
            for ((i, entry) in byTitle.entries.withIndex()) {
                if (i % 512 == 0) checkActive()
                val record = entry.value
                totalSeconds += record.watchSeconds
                if (record.isSeries) {
                    series++
                    if (bestSeries == null || bingeOrder.compare(record, bestSeries) > 0) bestSeries = record
                } else if (record.isMovie) {
                    movies++
                    if (bestMovie == null || record.watchSeconds > bestMovie.watchSeconds) bestMovie = record
                }
                if (topTitles > 0 && (record.marked != null || record.watchSeconds > 0 || record.plays > 0) &&
                    (ranked.size < topTitles || descending.compare(record, ranked.peek()) < 0)) {
                    if (ranked.size == topTitles) ranked.poll()
                    ranked.add(record)
                }
                val genres = genresByTitle[entry.key]?.map(String::trim)?.filter(String::isNotEmpty)
                    ?.distinctBy { it.lowercase() }
                if (genres.isNullOrEmpty()) continue
                covered++
                val share = record.watchSeconds / genres.size.toDouble()
                for (genre in genres) {
                    genreSeconds[genre] = (genreSeconds[genre] ?: 0.0) + share
                    genreTitles[genre] = (genreTitles[genre] ?: 0) + 1
                }
            }
            val genres = genreTitles.map { GenreStat(it.key, genreSeconds.getValue(it.key), it.value) }
                .sortedWith(compareByDescending<GenreStat> { it.seconds }.thenByDescending { it.titles }.thenBy { it.name })
                .take(topGenres)

            // Longest binge: the series with the most watched episodes (tiebreak on time). With no series,
            // the movie with the most watch time stands in.
            val topSeries = bestSeries
            val topMovie = bestMovie
            val binge: BingeStat? = when {
                topSeries != null && topSeries.plays > 0 ->
                    BingeStat(topSeries.name, topSeries.type, topSeries.watchSeconds, topSeries.plays)
                topMovie != null && topMovie.watchSeconds > 0.0 ->
                    BingeStat(topMovie.name, topMovie.type, topMovie.watchSeconds, 0)
                else -> null
            }

            return WatchStats(
                scopeLabel = scopeLabel,
                totalWatchSeconds = totalSeconds,
                titlesCount = byTitle.size,
                moviesCount = movies,
                seriesCount = series,
                episodesCount = clampPlayCount(episodes),
                topGenres = genres,
                genreCoverage = covered,
                longestBinge = binge,
                topTitles = ranked.sortedWith(descending).map {
                    TitleStat(it.id, it.name, it.type, it.poster, it.watchSeconds, it.plays, it.lastWatched)
                },
                recordCount = counted,
                markCount = marks,
            )
        }

        /** Saturating add for the all-series episode total, capped at [MAXIMUM_PLAY_COUNT]. */
        private fun boundedPlayTotal(current: Int, next: Int): Int {
            val remaining = MAXIMUM_PLAY_COUNT - min(max(current, 0), MAXIMUM_PLAY_COUNT)
            return MAXIMUM_PLAY_COUNT - max(remaining - clampPlayCount(next), 0)
        }
    }
}
