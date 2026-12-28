package com.vortx.android.stats

import java.time.Instant
import java.time.LocalDate
import java.time.YearMonth
import java.util.Locale
import java.util.concurrent.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WatchCalendarTest {
    private fun entry(
        id: String = "show", unit: String = "show:1:1", name: String = "Quiet Bay",
        whenUtc: String? = "2024-02-29T23:59:59Z", mark: Boolean = true, type: String = "series",
    ) = WatchRecord(id, type, name, null, 0.0, 0, whenUtc?.let(Instant::parse), unit, mark)

    @Test fun leapDayMidnightAndUnknownCoverageAreSeparate() {
        val leap = entry()
        val march = entry(unit = "show:1:2", whenUtc = "2024-03-01T00:00:00Z", mark = false)
        val newYear = entry(unit = "show:2:1", whenUtc = "2025-01-01T00:00:00Z")
        val unknown = entry(unit = "show:3:1", whenUtc = null)
        val calendar = WatchCalendar(listOf(leap, march, unknown, newYear))
        assertEquals(listOf(2025, 2024), calendar.years)
        assertEquals(listOf(newYear, march, leap, unknown), calendar.records)
        assertEquals(listOf(march, leap), calendar.inYear(2024))
        assertEquals(LocalDate.of(2025, 1, 1), calendar.latest)
        assertEquals(listOf(leap), calendar.onDay(LocalDate.of(2024, 2, 29)))
        assertEquals(listOf(march), calendar.onDay(LocalDate.of(2024, 3, 1)))
        assertEquals(1, calendar.dayCount(LocalDate.of(2024, 2, 29)))
        assertTrue(calendar.onDay(LocalDate.of(2024, 2, 28)).isEmpty())
        assertEquals(1, calendar.undated)
        assertEquals(3, calendar.activeDays(null))
        assertEquals(2, calendar.activeDays(2024))
        assertEquals(0, calendar.activeDays(2030))
        assertNull(WatchCalendar(listOf(unknown)).latest)
        assertTrue(WatchCalendar(emptyList()).years.isEmpty())
    }

    @Test fun exactCoordinatesDoNotGuessFromForeignOrOpaqueUnits() {
        assertEquals(EpisodePosition(0, 4), entry(unit = "show:0:4").episode)
        for (unit in listOf("show", "show:0", "show:01", "show:1:0", "show:01:1", "other:1:1",
                "show:1:2:3", "show:1:-2", "show:2147483648:2", "show:foo:2")) {
            assertNull(unit, entry(unit = unit).episode)
        }
        assertNull(entry(type = "movie").episode)
        assertEquals(EpisodePosition(2, 3), entry(id = "tmdb:77", unit = "tmdb:77:2:3").episode)
    }

    @Test fun titleAndEpisodeSearchUsesExactTermsAndPreservesOwnerScopedIdentity() {
        val movie = entry(type = "movie", unit = "show")
        val one = entry()
        val two = entry(unit = "show:1:2")
        val other = entry(id = "other", unit = "other:10:1", name = "Quiet Bay")
        val calendar = WatchCalendar(listOf(movie, one, two, other))
        assertEquals(listOf(one, two), calendar.search("  QUIET  s01 "))
        assertEquals(listOf(one), calendar.search("quiet bay S1E01"))
        assertEquals(listOf(two), calendar.search("e2"))
        assertEquals(listOf(one, two), calendar.search("", "series" to "show"))
        assertEquals(listOf(movie), calendar.search("", "movie" to "show"))
        assertEquals(listOf(other), calendar.search("S10E1"))
        assertTrue(calendar.search("quiet s2").isEmpty())
    }

    @Test fun yearlySummaryCountsMarksAndSavedProgressWithoutInventingSessions() {
        val rows = listOf(entry(), entry(unit = "show:1:2", mark = false),
            entry(unit = "show"), entry(unit = "show", type = "movie"))
        val stats = WatchStats.compute(rows, mapOf(("series" to "show") to listOf("Drama", "Comedy"),
            ("movie" to "show") to listOf("Drama")), "All time", 8, 6)
        assertEquals(2, stats.titlesCount)
        assertEquals(4, stats.recordCount)
        assertEquals(3, stats.markCount)
        assertEquals(1, stats.episodesCount)
        assertEquals(2, stats.topGenres.first().titles)
        assertEquals(2, stats.topTitles.size)
        assertEquals(0.0, stats.totalWatchSeconds, 0.0)
        assertNull(stats.longestBinge)
    }

    @Test fun firstWeekdayAndMonthNavigationUseRealCalendarDates() {
        val february = YearMonth.of(2024, 2)
        assertEquals(4, firstDayOffset(february, Locale.US))
        assertEquals(3, firstDayOffset(february, Locale.UK))
        val calendar = WatchCalendar(listOf(entry(), entry(unit = "show:1:2", whenUtc = "2025-01-16T00:00:00Z")))
        assertEquals(LocalDate.of(2024, 2, 29), calendar.initialDay(february))
        assertEquals(LocalDate.of(2025, 1, 16), calendar.initialDay(YearMonth.of(2025, 1)))
        assertEquals(LocalDate.of(2024, 11, 1), calendar.initialDay(YearMonth.of(2024, 11)))
    }

    @Test fun absoluteEpisodesRemainSearchableWithoutAssigningASeason() {
        val item = entry(id = "kitsu:122", unit = "kitsu:122:41")
        val calendar = WatchCalendar(listOf(item))
        assertEquals(41, item.episode?.number)
        assertNull(item.episode?.season)
        assertEquals(listOf(item), calendar.search("E41"))
        assertTrue(calendar.search("S1 E41").isEmpty())
        assertEquals(1, calendar.dayMarks(LocalDate.of(2024, 2, 29)))
    }

    @Test fun largeHistoryIndexesOnceAndSelectionIsCancellable() {
        val rows = List(100_000) { number ->
            val id = "title-${number / 2}"
            entry(id = id, unit = "$id:1:${number % 2 + 1}", name = "Example $number")
                .copy(lastWatched = Instant.ofEpochSecond(1_735_689_600L - number * 300L))
        }
        val calendar = WatchCalendar(rows)
        assertEquals(100_000, calendar.records.size)
        assertEquals(288, calendar.dayCount(LocalDate.of(2024, 12, 31)))
        assertEquals(2, calendar.search("S1", "series" to "title-49999").size)
        assertEquals(1, calendar.search("example 99999 s01e02").size)
        assertEquals(50_000, WatchStats.compute(calendar.records, emptyMap(), "All time", 8, 6).titlesCount)
        assertThrows(CancellationException::class.java) { calendar.search("hello") { throw CancellationException() } }
        assertThrows(CancellationException::class.java) { WatchCalendar(rows) { throw CancellationException() } }
    }
}
