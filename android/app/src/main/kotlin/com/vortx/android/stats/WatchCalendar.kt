package com.vortx.android.stats

import java.time.LocalDate
import java.time.YearMonth
import java.time.temporal.WeekFields
import java.util.Locale

internal data class EpisodePosition(val season: Int?, val number: Int)

/** Require the exact parent, including any namespace. Never split a provider's opaque ID. */
internal val WatchRecord.episode: EpisodePosition?
    get() {
        if (!isSeries || unitId == id || !unitId.startsWith("$id:")) return null
        val start = id.length + 1
        val divider = unitId.indexOf(':', start)
        if (divider < 0) {
            val number = unitId.substring(start).toIntOrNull() ?: return null
            return if (number > 0 && unitId == "$id:$number") EpisodePosition(null, number) else null
        }
        val season = unitId.substring(start, divider).toIntOrNull() ?: return null
        val number = unitId.substring(divider + 1).toIntOrNull() ?: return null
        if (season < 0 || number <= 0 || unitId != "$id:$season:$number") return null
        return EpisodePosition(season, number)
    }

internal fun firstDayOffset(month: YearMonth, locale: Locale): Int =
    Math.floorMod(month.atDay(1).dayOfWeek.value - WeekFields.of(locale).firstDayOfWeek.value, 7)

/** One immutable date-ordered list. All day/year slices are views, including on a 100k-item import. */
internal class WatchCalendar(rows: List<WatchRecord>, checkActive: () -> Unit = {}) {
    val records: List<WatchRecord>
    private class Span(val start: Int, var end: Int, var days: Int = 0, var marks: Int = 0)
    private val dates = hashMapOf<LocalDate, Span>()
    private val byYear = linkedMapOf<Int, Span>()
    val years: List<Int>
    val latest: LocalDate?
    val undated: Int

    init {
        checkActive()
        val order = compareByDescending<WatchRecord> { it.lastWatched }.thenBy { it.type }
            .thenBy { it.id }.thenBy { it.unitId }
        var comparisons = 0
        records = rows.sortedWith { left, right ->
            if (++comparisons % 4096 == 0) checkActive()
            order.compare(left, right)
        }
        var count = 0
        for ((i, row) in records.withIndex()) {
            if (i % 512 == 0) checkActive()
            val instant = row.lastWatched ?: break
            val date = LocalDate.ofEpochDay(Math.floorDiv(instant.epochSecond, 86_400L))
            val year = byYear.getOrPut(date.year) { Span(i, i) }
            val day = dates.getOrPut(date) {
                year.days++
                Span(i, i)
            }
            count = i + 1
            year.end = count
            day.end = count
            if (row.marked == true) day.marks++
        }
        years = byYear.keys.toList()
        latest = records.firstOrNull()?.lastWatched?.let { LocalDate.ofEpochDay(Math.floorDiv(it.epochSecond, 86_400L)) }
        undated = records.size - count
    }

    fun activeDays(year: Int?) = if (year == null) dates.size else byYear[year]?.days ?: 0
    fun inYear(year: Int) = byYear[year]?.let { records.subList(it.start, it.end) }.orEmpty()
    fun dayCount(date: LocalDate) = dates[date]?.let { it.end - it.start } ?: 0
    fun dayMarks(date: LocalDate) = dates[date]?.marks ?: 0
    fun onDay(date: LocalDate) = dates[date]?.let { records.subList(it.start, it.end) }.orEmpty()
    fun initialDay(month: YearMonth): LocalDate {
        for (day in month.lengthOfMonth() downTo 1) {
            val date = month.atDay(day)
            if (dates.containsKey(date)) return date
        }
        return month.atDay(1)
    }

    /** Coordinate terms match whole numbers, so S1 never matches S10. */
    fun search(query: String, title: Pair<String, String>? = null, checkActive: () -> Unit = {}): List<WatchRecord> {
        if (query.isBlank() && title == null) return records
        val terms = query.trim().split(spaces).map { term ->
            val match = position.matchEntire(term)
            if (match == null) Query(term) else Query(term,
                match.groups[1]?.value?.toIntOrNull(), match.groups[2]?.value?.toIntOrNull())
        }
        return records.filterIndexed { i, row ->
            if (i % 256 == 0) checkActive()
            if (title != null && (title.first != row.type || title.second != row.id)) return@filterIndexed false
            terms.all { term ->
                if (term.season == null && term.episode == null) row.name.contains(term.text, ignoreCase = true)
                else row.episode?.let {
                    (term.season == null || term.season == it.season) &&
                        (term.episode == null || term.episode == it.number)
                } == true
            }
        }
    }

    private class Query(val text: String, val season: Int? = null, val episode: Int? = null)
    private companion object {
        val spaces = Regex("""\s+""")
        val position = Regex("""(?:s([0-9]+))?(?:e([0-9]+))?""", RegexOption.IGNORE_CASE)
    }
}
