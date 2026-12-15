package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.time.Instant
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TvSeriesPlanTest {
    private val owner = VortxNativeOwner(VortxAccountScope("fixture", "viewer"), "viewer", 1)
    private val now = Instant.parse("2026-01-01T00:00:00Z")
    private fun episode(id: String, number: Int) = Episode(id, id, 1, number, released = "2025-01-01T00:00:00Z")
    private val detail = MetaDetail("series", MediaType.SERIES, "Series", videos = listOf(
        episode("prior", 1), episode("paused", 2), episode("hidden", 3), episode("new", 4),
        episode("special", 5).copy(season = 0), episode("unknown", 6).copy(released = null),
        episode("future", 7).copy(released = "2026-01-01T00:00:01Z"),
    ), watchedVideoIds = setOf("prior"))
    private fun proof() = JSONObject("""{"profileId":"viewer","watchedTitles":{},"watchedVideoIdsByTitle":{"series":["prior"]},
        "history":[{"metaId":"series","videoId":"prior","updatedAt":9}],
        "continueWatching":[{"metaId":"series","videoId":"paused","offsetMs":100}],
        "resumeById":{"paused":{"offsetMs":100},"hidden":{"offsetMs":80}}}""")

    @Test fun hiddenResumesSpecialsFutureAndCompletedItemsSurviveBothDirections() {
        val before = proof()
        val plan = TvSeriesPlan.preview(owner, detail, before, now)
        assertEquals(listOf("new"), plan.ids)
        val after = proof().apply {
            getJSONObject("watchedVideoIdsByTitle").getJSONArray("series").put("new")
            getJSONArray("history").put(JSONObject("""{"metaId":"series","videoId":"new","updatedAt":10}"""))
        }
        val undo = plan.verifyCandidate(after)
        assertFalse(undo.mark)
        assertEquals(plan.ids, undo.ids)
        undo.requireCurrent(owner, detail, after)
        undo.verifyCandidate(before)
        after.getJSONArray("history").getJSONObject(1).put("updatedAt", 12)
        assertThrows(IllegalStateException::class.java) { undo.requireCurrent(owner, detail, after) }
    }

    @Test fun dateOnlyReleasesMustBeStrictlyBeforeToday() {
        val dated = listOf("2025-12-31", "2026-01-01", "2026-01-02", "2025-02-29", "2025").mapIndexed { i, date ->
            episode("dated$i", 8 + i).copy(released = date)
        }
        val plan = TvSeriesPlan.preview(owner, detail.copy(videos = detail.videos + dated), proof(), now)
        assertEquals(listOf("new", "dated0"), plan.ids)
    }

    @Test fun replacementViewerChangedProgressOrInventoryAndLostReceiptsAreRefused() {
        val plan = TvSeriesPlan.preview(owner, detail, proof(), now)
        fun refused(block: () -> Unit) = assertThrows(IllegalStateException::class.java) { block() }
        refused { plan.requireCurrent(owner.copy(revision = 2), detail, proof()) }
        refused { plan.requireCurrent(owner.copy(profileID = "other"), detail, proof()) }
        refused { plan.requireCurrent(owner, detail.copy(videos = detail.videos.drop(1)), proof()) }
        refused { plan.requireCurrent(owner, detail, proof().apply {
            getJSONObject("resumeById").put("new", JSONObject().put("offsetMs", 10))
        }) }
        refused { plan.requireCurrent(owner, detail, proof().apply {
            getJSONObject("resumeById").getJSONObject("hidden").put("offsetMs", 2)
        }) }
        refused { TvSeriesPlan.preview(owner, detail, proof().apply {
            put("watchedTitles", JSONObject().put("new", 1))
        }, now) }
        refused { TvSeriesPlan.preview(owner, detail, proof().apply {
            getJSONArray("history").put(JSONObject().put("metaId", "new").put("updatedAt", 12))
        }, now) }
        refused { plan.verifyCandidate(proof()) }
        refused { TvSeriesPlan.preview(owner, detail.copy(videos = detail.videos + episode("repeat", 2)), proof(), now) }
        refused { TvSeriesPlan.preview(owner, detail.copy(videos = detail.videos + episode("other:1:9", 9)), proof(), now) }
        refused { TvSeriesPlan.preview(owner, detail.copy(videos = detail.videos + episode("series:1:3", 9)), proof(), now) }
    }
}
