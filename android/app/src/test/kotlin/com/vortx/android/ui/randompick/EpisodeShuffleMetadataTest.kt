package com.vortx.android.ui.randompick

import com.vortx.android.engine.EngineState
import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class EpisodeShuffleMetadataTest {
    private val now = Instant.parse("2026-04-01T10:00:00Z")
    private fun read(meta: JSONObject) = requireNotNull(EngineState.projectedMetaDetail(JSONObject()
        .put("metaItems", JSONArray().put(JSONObject().put("content",
            JSONObject().put("type", "Ready").put("content", meta))))))

    private fun series(rows: List<JSONObject>) = JSONObject().put("id", "tt123").put("type", "series")
        .put("name", "Show").put("videos", JSONArray(rows))

    private fun episode(number: Int) = JSONObject().put("id", "row-$number")
        .put("title", "Title").put("episode", number).put("season", 1)

    @Test fun rawRestrictionsVetoShuffleOnlyAndSurviveTheOriginalInventoryAndHintProjection() {
        val invalid = listOf("isReleased" to false, "isSpecial" to true, "special" to true,
            "isLive" to true, "live" to true, "isScheduled" to true, "hasScheduledVideos" to true,
            "isTrailer" to true, "type" to "live", "metaId" to "other", "seriesId" to "other",
            "parentId" to "other", "videoId" to "other", "partNumber" to 1, "isReleased" to "false",
            "is_released" to false, "is_special" to true, "is_trailer" to true, "trailer" to true,
            "is_part" to true, "isPart" to true, "part_number" to 1, "part_id" to "part", "partID" to "part",
            "is_live" to true, "is_scheduled" to true, "has_scheduled_videos" to true,
        ) + listOf("series", "meta", "title", "parent", "episode", "video").flatMap { field ->
            listOf("ID", "Id", "_id").map { suffix -> field + suffix to "wrong" }
        }
        for (nested in listOf(true, false)) {
            val rows = invalid.mapIndexed { i, (key, value) ->
                val row = episode(i + 1)
                if (nested) row.put("behaviorHints", JSONObject().put(key, value)) else row.put(key, value)
            } + episode(50).put("parentId", "tt123").put("isReleased", true).put("isSpecial", false)
            val detail = read(series(rows))
            assertEquals(rows.size, detail.videos.size)
            assertSame(detail.videos.last(), RandomPickPolicy.episodeCandidates(detail, now).single())
            assertEquals(listOf("row-50"), EpisodeShuffleOptions().candidates(detail, now).map { it.id })
        }
    }

    @Test fun liveSeriesAndConflictingMetadataCannotLendEligibilityToAnOtherwiseValidId() {
        val rows = listOf(episode(1), episode(2))
        for (flag in listOf("live", "isLive", "scheduled", "hasScheduledVideos")) {
            val live = read(series(rows).put("behaviorHints", JSONObject().put(flag, true)))
            assertTrue(RandomPickPolicy.episodeCandidates(live, now).isEmpty())
        }
        val duplicate = read(series(rows + episode(2).put("isSpecial", true)))
        assertEquals("row-1", RandomPickPolicy.episodeCandidates(duplicate, now).single().id)
    }

    @Test fun parentAndCoordinateConflictsCannotBeExploitedAsAnotherUnwatchedEpisode() {
        val rows = listOf(
            episode(1).put("id", "tt123"),
            episode(2).put("id", "tt999:1:2"),
            episode(3).put("id", "tt123:2:3"),
            episode(4).put("id", "alpha"), episode(4).put("id", "beta"),
            episode(5).put("id", "tt123:1:5"),
            episode(6).put("id", "opaque-six"),
            episode(7).put("id", "tt123:1:7"), episode(7).put("id", "future").put("released", "2099-11-10"),
        )
        val detail = read(series(rows))
        assertEquals(listOf("tt123:1:5", "opaque-six"), EpisodeShuffleOptions().candidates(detail, now).map { it.id })
        assertEquals(rows.size, detail.videos.size)
    }
}
