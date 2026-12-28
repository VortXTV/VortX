package com.vortx.android.engine

import com.vortx.android.stats.WatchRecord
import com.vortx.android.stats.WatchStats
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeWatchStatsProjectionTest {
    private val midnight = 1_735_689_600L // 1 January 2025, UTC

    private fun unit(
        video: String?, at: Long, seconds: Long, kind: String = "series", count: Long = 1, id: String = "show",
    ) = JSONObject().put("metaId", id).put("videoId", video).put("name", "Fixture").put("type", kind)
        .put("updatedAt", at).put("durationMs", seconds * 1000).put("offsetMs", 0)
        .put("watched", true).put("timesWatched", count)

    private fun project(
        history: List<JSONObject>, rail: List<JSONObject> = emptyList(),
        points: JSONObject = JSONObject(), library: JSONObject = JSONObject(),
    ) = NativeWatchStatsProjection.records(
        JSONObject().put("history", JSONArray(history)).put("continueWatching", JSONArray(rail))
            .put("resumeById", points), library,
    )

    private fun stats(rows: List<WatchRecord>, year: Int? = null) = WatchStats.compute(
        rows.filter { year == null || it.lastWatched?.let { time -> WatchStats.yearOf(time) } == year },
        mapOf(("series" to "show") to listOf("Family", "Adventure")), year?.toString() ?: "All time", 8, 6,
    )

    @Test fun `scoping precedes title totals for completed and partial episodes across New Year`() {
        val early = unit("one", midnight - 1, 100)
        val later = unit("two", midnight, 120)
        val partial = unit("three", midnight + 1, 50).put("watched", false).put("offsetMs", 14_000)
        val rows = project(listOf(early, later), listOf(later, partial), JSONObject().put("three", partial))
        assertEquals(3, rows.size)
        assertEquals(listOf(2024, 2025), rows.mapNotNull { it.lastWatched?.let { time -> WatchStats.yearOf(time) } }.distinct().sorted())
        for ((year, count) in listOf(2024 to 1, 2025 to 2, null to 3)) {
            val result = stats(rows, year)
            assertEquals(1, result.seriesCount)
            assertEquals(if (year == null) 2 else 1, result.episodesCount)
            assertEquals(count, result.recordCount)
            assertEquals(0.0, result.totalWatchSeconds, 0.0)
            assertEquals(0.0, result.topTitles.single().seconds, 0.0)
            assertEquals(1, result.genreCoverage)
            assertEquals(1, result.topGenres.first().titles)
            assertEquals(result.episodesCount, result.markCount)
            assertNull(result.longestBinge)
        }
    }

    @Test fun `latest completion wins before scoping and a series with 227 episodes ranks once`() {
        val episodes = (1..227).map { unit("custom-video-$it", midnight, 100, count = 4) }
        val history = episodes + unit("custom-video-2", midnight - 1, 30) + episodes.first()
        for (order in listOf(history, history.reversed())) {
            val rows = project(order)
            assertEquals(227, rows.size)
            assertTrue(!stats(rows, 2024).hasData)
            val all = stats(rows)
            assertEquals(227, all.episodesCount)
            assertEquals(227, all.markCount)
            assertEquals(0.0, all.totalWatchSeconds, 0.0)
            assertEquals("show", all.topTitles.single().id)
        }
    }

    @Test fun `movie and series with the same id have independent clocks and genres`() {
        val rows = project(listOf(
            unit(null, midnight, 200, "movie", count = 3), unit("e1", midnight - 1, 60),
            unit("e2", midnight, 90), unit(null, midnight, 1500), unit(null, 1, 600, id = "vortx:internal"),
        ))
        val all = stats(rows)
        assertEquals(1, all.seriesCount)
        assertEquals(1, all.moviesCount)
        assertEquals(2, all.episodesCount)
        assertEquals(4, all.recordCount)
        assertEquals(0.0, all.totalWatchSeconds, 0.0)
        assertEquals(1, all.genreCoverage)
        assertEquals(1, all.topGenres.first().titles)
        assertEquals(listOf("movie", "series"), all.topTitles.map { it.type })
        assertEquals(3, stats(rows, 2025).markCount)
    }

    @Test fun `off rail progress retains its own year and cannot revive removed or completed units`() {
        val points = JSONObject()
        val contexts = JSONObject()
        val signals = JSONObject()
        for (name in listOf("saved", "ended", "dismissed", "reset", "wrong", "empty", "absent")) {
            points.put(name, JSONObject().put("offsetMs", if (name == "empty") 0 else 25_250).put("updatedAt", midnight - 2))
            if (name != "absent") contexts.put(name, unit(if (name == "wrong") "other" else name, midnight, 30))
        }
        signals.put("dismissed", JSONObject().put("removed_at", midnight))
        signals.put("reset", JSONObject().put("reset_at", midnight - 2))
        val library = JSONObject().put("watchContexts", contexts).put("watchLog", signals)
        val completed = unit("ended", midnight, 90)
        val rows = project(listOf(completed), listOf(completed), points, library)
        assertEquals(2, rows.size)
        assertEquals(1, stats(rows, 2024).recordCount)
        assertEquals(0, stats(rows, 2024).markCount)
        assertEquals(0, stats(rows, 2024).episodesCount)
        assertEquals(1, stats(rows, 2025).markCount)
        signals.put("show", JSONObject().put("removed_at", midnight - 1))
        assertTrue(project(emptyList(), points = points, library = library).isEmpty())
    }

    @Test fun `untyped title marks use sibling evidence without manufacturing a movie`() {
        val title = unit(null, midnight, 90).apply { remove("type") }
        val episode = unit("e1", midnight, 60)
        for (rows in listOf(listOf(title, episode), listOf(episode, title))) {
            val result = stats(project(rows))
            assertEquals(1, result.titlesCount)
            assertEquals(1, result.episodesCount)
            assertEquals(2, result.markCount)
        }
        val library = JSONObject().put("watchContexts", JSONObject().put("e1", episode))
        assertEquals("series", project(listOf(title), library = library).single().type)
    }

    @Test fun `typed saved titles may share ids and ambiguous marks must not break unrelated history`() {
        val library = JSONObject().put("items", JSONArray(listOf("movie", "series").map { kind ->
            JSONObject().put("kind", "standard").put("id", "show").put("name", kind).put("type", kind)
        }))
        val ambiguous = unit(null, midnight, 400).apply { remove("type") }
        val result = stats(project(listOf(
            unit("e1", midnight, 90), unit(null, midnight, 100, "movie"), ambiguous,
            unit(null, midnight, 110, "movie", id = "other"),
        ), library = library))
        assertEquals(2, result.moviesCount)
        assertEquals(1, result.seriesCount)
        assertEquals(1, result.episodesCount)
        assertEquals(3, result.recordCount)
    }

    @Test fun `resume lookup aliases do not duplicate active or completed units`() {
        val aliases = JSONObject().put("tmdb:123", "tt123").put("kitsu:1:2", "tt123:1:1")
        val contexts = JSONObject()
        val points = JSONObject()
        val library = JSONObject().put("watchContexts", contexts)
            .put("resumeVault", JSONObject().put("aliases", aliases))
        fun partial(id: String, video: String, millis: Long) = unit(video, midnight, 90, id = id)
            .put("offsetMs", millis).put("watched", false).also {
                contexts.put(video, it)
                points.put(video, JSONObject().put("updatedAt", midnight).put("offsetMs", millis))
            }
        val first = partial("tt123", "tt123:1:1", 61_234)
        partial("tmdb:123", "tmdb:123:1:1", 61_234)
        partial("tmdb:123", "kitsu:1:2", 61_234)
        partial("tmdb:123", "tmdb:123:1:2", 10_000)
        partial("tt123", "tt123:1:2", 10_000)
        for (rail in listOf(listOf(first), emptyList())) {
            val result = stats(project(emptyList(), rail, points, library))
            assertEquals(1, result.titlesCount)
            assertEquals(2, result.recordCount)
            assertEquals(0, result.markCount)
        }
        val done = unit("tt123:1:1", midnight, 90, id = "tt123")
        val complete = stats(project(listOf(done), listOf(first), points, library))
        assertEquals(1, complete.episodesCount)
        assertEquals(2, complete.recordCount)
        assertEquals(1, complete.markCount)
    }

    @Test fun `exact episode aliases are one unit even with unlinked parents and prefer the latest position`() {
        val alias = unit("kitsu:1:2", midnight, 90, id = "kitsu:1").put("watched", false).put("offsetMs", 1000)
        val raw = unit("tt123:1:1", midnight, 90, id = "tt123").put("watched", false).put("offsetMs", 1000)
        val linked = JSONObject().put("kitsu:1:2", alias).put("tt123:1:1", raw)
        val library = JSONObject().put("watchContexts", linked)
            .put("resumeVault", JSONObject().put("aliases", JSONObject().put("kitsu:1:2", "tt123:1:1")))
        assertEquals("tt123", project(emptyList(), points = linked, library = library).single().id)
        alias.put("updatedAt", midnight + 1).put("offsetMs", 8000)
        assertEquals(midnight + 1, project(emptyList(), points = linked, library = library).single().lastWatched?.epochSecond)
        for (rail in listOf(listOf(raw, alias), listOf(alias, raw))) {
            assertEquals(midnight + 1, project(emptyList(), rail, linked, library).single().lastWatched?.epochSecond)
        }
    }

    @Test fun parentRemovalRetiresOnlyExactEpisodeAliasesEvenWhenOneHasLeftTheRail() {
        val a = unit("kitsu:1:2", midnight, 90, id = "kitsu:1")
        val b = unit("tt123:1:1", midnight, 90, id = "tt123")
        for ((old, peer) in listOf(a to b, b to a)) {
            val library = JSONObject()
                .put("watchLog", JSONObject().put(old.getString("metaId"), JSONObject().put("removed_at", midnight)))
                .put("resumeVault", JSONObject().put("aliases", JSONObject().put("kitsu:1:2", "tt123:1:1")))
            assertTrue(project(listOf(peer, old), library = library).isEmpty())
            assertTrue(project(listOf(old, peer), library = library).isEmpty())
            library.put("watchContexts", JSONObject().put(old.getString("videoId"), old))
            assertTrue(project(listOf(peer), library = library).isEmpty())
            val sibling = unit(peer.getString("metaId") + ":4", midnight, 90, id = peer.getString("metaId"))
            assertEquals(1, project(listOf(peer, sibling), library = library).size)
            val newer = JSONObject(peer.toString()).put("updatedAt", midnight + 1)
            assertEquals(midnight + 1, project(listOf(newer), library = library).single().lastWatched?.epochSecond)
        }
    }

    @Test fun `unknown clock is all time only and a title only mark does not invent an episode`() {
        val rows = project(listOf(unit("one", 0, 75), unit(null, Long.MAX_VALUE, 15)))
        assertEquals(2, rows.size)
        assertNull(rows.first().lastWatched)
        assertTrue(rows.all { it.lastWatched == null })
        assertEquals(1, stats(rows).episodesCount)
        assertEquals(2, stats(rows).markCount)
        assertEquals(0.0, stats(rows).totalWatchSeconds, 0.0)
        assertTrue(!stats(rows, 2025).hasData)
    }

    @Test fun paddedEpisodesDoNotRepeatAcrossYearsOrSurviveTheOtherSpellingsReset() {
        for ((raw, canonical) in listOf("site:42:01:002" to "site:42:1:2", "site:42:003" to "site:42:3")) {
            val before = unit(raw, midnight - 1, 500, id = "site:42")
            val after = unit(canonical, midnight, 600, id = "site:42")
            val result = project(listOf(after, before)).single()
            assertEquals(canonical, result.unitId)
            assertEquals(midnight, result.lastWatched?.epochSecond)
            for ((mark, reset) in listOf(before to canonical, after to raw)) {
                val library = JSONObject().put("watchLog", JSONObject().put(reset, JSONObject().put("reset_at", midnight)))
                assertTrue(project(listOf(mark), library = library).isEmpty())
            }
        }
    }

    @Test fun paddedAliasesResolveOnlyAgainstTheAcceptedParentAndKeepOpaqueUnitsDistinct() {
        val aliases = JSONObject().put("site:42", "show").put("remote:95:5", "show:1:2")
        val library = JSONObject().put("resumeVault", JSONObject().put("aliases", aliases))
        val raw = unit("site:42:01:002", midnight, 80, id = "site:42")
        val alias = unit("remote:95:005", midnight - 1, 80, id = "remote:95")
        val local = unit("show:1:2", midnight + 1, 80)
        assertEquals("show:1:2", project(listOf(raw, alias, local), library = library).single().unitId)
        library.put("watchLog", JSONObject().put("site:42:01:002", JSONObject().put("removed_at", midnight + 1)))
        assertTrue(project(listOf(local), library = library).isEmpty())
        val other = listOf("other:01:002", "other:1:2", "site:42:1:+2", "site:42:alt:02",
            "site:42:alt:2", "site:42:0:0", "site:42:00:00", "site:42:2147483648:01")
        assertEquals(other.size, project(other.map { unit(it, midnight, 50, id = "site:42") }, library = library).size)
    }

    @Test fun anExplicitAliasWithAPaddedDestinationSharesMarksAndResetsInEitherDirection() {
        val aliases = JSONObject().put("other:01:04", "show:01:07")
        fun library() = JSONObject().put("resumeVault", JSONObject().put("aliases", aliases))
        val original = unit("show:1:7", midnight, 80)
        for (linkedUnit in listOf("other:01:04", "other:1:4")) {
            val linked = unit(linkedUnit, midnight - 1, 80, id = "other")
            val entries = listOf(linked, original)
            assertEquals("show:1:7", project(entries, library = library()).single().unitId)
            for (reset in listOf("show:1:7", "show:01:07", "other:1:4", "other:01:04", "other")) {
                val log = JSONObject().put(reset, JSONObject().put("reset_at", midnight))
                assertTrue(reset, project(entries, library = library().put("watchLog", log)).isEmpty())
            }
        }
    }
}
