package com.vortx.android.engine

import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WatchCalendarEvidenceTest {
    private val day = 1_735_689_600L

    private fun row(unit: String, time: Any, mark: Boolean = true, id: String = "show") =
        JSONObject().put("metaId", id).put("type", "series").put("videoId", unit)
            .put("name", "Example").put("updatedAt", time).put("watched", mark)
            .put("offsetMs", if (mark) 0 else 42_000).put("durationMs", 120_000)
            .put("timesWatched", 327)

    private fun records(
        history: List<JSONObject>, progress: List<JSONObject> = emptyList(),
        library: JSONObject = JSONObject(), points: JSONObject = JSONObject(),
    ) = NativeWatchStatsProjection.records(JSONObject().put("history", JSONArray(history))
        .put("continueWatching", JSONArray(progress)).put("resumeById", points), library)

    @Test fun runtimeImportsAndResumePointsNeverProduceMeasuredTimeOrPlays() {
        val movie = row("film", day, id = "film").put("type", "movie")
        val records = records(listOf(movie, row("show:4:27", day)), listOf(row("show:4:28", day, false)))
        assertEquals(3, records.size)
        assertTrue(records.all { it.watchSeconds == 0.0 && it.plays == 0 })
    }

    @Test fun newestActiveEvidenceWinsBeforeBucketing() {
        val mark = row("show:1:1", day - 1)
        val progress = row("show:1:1", day, false)
        val result = records(listOf(mark), listOf(progress))
        assertEquals(Instant.ofEpochSecond(day), result.single().lastWatched)
    }

    @Test fun invalidAndFutureClocksAreNeverDated() {
        val rows = listOf(0L, -1L, false, "1735689600", 1.5, 1_735_689_600_000L, Instant.now().epochSecond + 3600)
        val result = records(rows.mapIndexed { index, time -> row("show:2:${index + 1}", time) })
        assertTrue(result.all { it.lastWatched == null })
    }

    @Test fun unconfirmedHistoryAndEmptyRailAreNotActivity() {
        val history = listOf(row("show:1:1", day, false), row("show:1:2", day).apply { remove("watched") })
        val rail = listOf(row("show:1:3", day), row("show:1:4", day, false).put("offsetMs", 0))
        assertTrue(records(history, rail).isEmpty())
    }

    @Test fun staleTombstonesApplyToBothHistoryAndProgressIncludingAliases() {
        val aliases = JSONObject().put("old", "show")
        val library = JSONObject().put("resumeVault", JSONObject().put("aliases", aliases))
            .put("watchLog", JSONObject().put("old:1:1", JSONObject().put("reset_at", day))
                .put("show:1:2", JSONObject().put("removed_at", day)))
        val mark = row("show:1:1", day)
        val rail = row("old:1:2", day - 1, false, "old")
        assertTrue(records(listOf(mark), listOf(rail), library).isEmpty())
        assertEquals(1, records(listOf(mark.put("updatedAt", day + 1)), library = library).size)
    }

    @Test fun invalidIdentityAndPrivateAddressesStayOutOfTheCalendar() {
        val bad = listOf(row("show:1:1", day, id = "vortx:profile"),
            row("show:1:2", day, id = "https://invalid.test/secret"), row("show:1:3", day, id = "null"),
            row("show:1:4", day).put("type", "tv"))
        assertTrue(records(bad).isEmpty())
        val name = records(listOf(row("show:1:5", day).put("name", "https://invalid.test/secret"))).single().name
        assertTrue(name.isEmpty())
    }

    @Test fun aliasedUnitOnlyJoinsItsOwnParentAndKinds() {
        val left = row("opaque", day, id = "a")
        val right = row("opaque", day, id = "b")
        assertEquals(2, records(listOf(left, right)).size)
    }

    @Test fun absoluteEpisodeHonoursTitleAliasesAndMatchingTombstones() {
        val aliases = JSONObject().put("tt8", "tmdb:33")
        val library = JSONObject().put("resumeVault", JSONObject().put("aliases", aliases))
        val older = row("tt8:4", day - 1, id = "tt8")
        val newer = row("tmdb:33:4", day, id = "tmdb:33")
        assertEquals("tmdb:33:4", records(listOf(older, newer), library = library).single().unitId)
        library.put("watchLog", JSONObject().put("tmdb:33:4", JSONObject().put("removed_at", day)))
        assertTrue(records(listOf(older), library = library).isEmpty())
    }

    @Test fun undatedResumeNeverBorrowsADateFromADifferentPosition() {
        val signal = JSONObject().put("resume_at", day).put("resume_ms", 20)
        val context = row("show:2:4", day, false)
        val library = JSONObject().put("watchLog", JSONObject().put("show:2:4", signal))
            .put("watchContexts", JSONObject().put("show:2:4", context))
        val point = JSONObject().put("offsetMs", 100)
        val points = JSONObject().put("show:2:4", point)
        fun loaded() = records(emptyList(), library = library, points = points)
        assertTrue(loaded().all { it.lastWatched == null })
        signal.put("resume_ms", 100)
        assertEquals(day, loaded().single().lastWatched?.epochSecond)
        point.put("updatedAt", day + 2)
        assertEquals(day + 2, loaded().single().lastWatched?.epochSecond)
    }

    @Test fun retainedPointCannotBorrowAnUnrelatedParentOrEpisode() {
        val context = row("show:2:4", day, false)
        val library = JSONObject().put("watchContexts", JSONObject().put("show:2:4", context))
        for (conflict in listOf(context.putCopy("metaId", "other"), context.putCopy("videoId", "show:1:4"),
            context.putCopy("type", "movie"))) {
            val points = JSONObject().put("show:2:4", conflict)
            assertTrue(records(emptyList(), library = library, points = points).isEmpty())
        }
    }

    private fun JSONObject.putCopy(key: String, value: Any) = JSONObject(toString()).put(key, value)

    @Test fun completeProjectionHandlesOneHundredThousandDatedUnitsAndCancellation() {
        val history = JSONArray()
        repeat(100_000) { i ->
            history.put(JSONObject().put("metaId", "collection").put("type", "series")
                .put("videoId", "collection:1:${i + 1}").put("watched", true).put("updatedAt", day - i))
        }
        val payload = JSONObject().put("history", history).put("continueWatching", JSONArray())
        val rows = NativeWatchStatsProjection.records(payload, JSONObject())
        assertEquals(100_000, rows.size)
        assertEquals(100_000, rows.count { it.marked == true && it.lastWatched != null && it.plays == 0 })
        var calls = 0
        org.junit.Assert.assertThrows(java.util.concurrent.CancellationException::class.java) {
            NativeWatchStatsProjection.records(payload, JSONObject()) {
                if (++calls == 3) throw java.util.concurrent.CancellationException()
            }
        }
    }
}
