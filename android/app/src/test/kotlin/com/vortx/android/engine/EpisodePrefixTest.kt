package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.time.Instant
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class EpisodePrefixTest {
    private val owner = VortxNativeOwner(VortxAccountScope("fixture", "one"), "one", 7)
    private val now = Instant.parse("2026-01-05T12:00:00Z")
    private fun row(season: Int, number: Int, id: String = "show:$season:$number") =
        Episode(id, "Hidden", season, number, released = "2025-01-01")
    private fun proof() = JSONObject("""{"profileId":"one","watchedTitles":{},"watchedVideoIdsByTitle":{},
        "history":[],"continueWatching":[],"resumeById":{}}""")
    private fun detail(vararg rows: Episode) = MetaDetail("show", MediaType.SERIES, "Show", videos = rows.toList())
    private fun preview(detail: MetaDetail, receipt: JSONObject = proof(), library: JSONObject = JSONObject()) =
        TvSeriesPlan.preview(owner, detail, receipt, now, library)

    @Test fun chronologicalPrefixIgnoresOrderAndNeverAddsUnlistedRows() {
        val through = row(3, 4)
        val first = row(1, 3, "opaque")
        val rows = listOf(through, row(4, 1), row(3, 9), row(0, 1), row(1, 4), first, row(3, 1))
        for (order in listOf(rows, rows.reversed(), rows.sortedByDescending { it.episode })) {
            val plan = preview(detail(*order.toTypedArray())).throughEpisode(through, now)!!
            assertTrue(plan.mark)
            assertEquals(listOf("opaque", "show:1:4", "show:3:1", "show:3:4"), plan.ids)
            assertTrue(plan.prefix!!.gaps)
        }
    }

    @Test fun marksAndEveryResumeAreProtectedEvenWhenTheAnchorWasAlreadyWatched() {
        val through = row(2, 1)
        val shown = detail(through, row(1, 3), row(1, 1), row(1, 2), row(1, 4))
            .copy(watchedVideoIds = setOf(through.id))
        val receipt = proof().apply {
            getJSONObject("watchedVideoIdsByTitle").append("show", through.id)
            getJSONArray("history").put(JSONObject("""{"metaId":"show","videoId":"show:1:4","updatedAt":22}"""))
            getJSONObject("resumeById").put("show:1:1", JSONObject().put("offsetMs", 700))
            getJSONArray("continueWatching").put(JSONObject("""{"metaId":"show","videoId":"show:1:2","offsetMs":8}"""))
        }
        val plan = preview(shown, receipt).throughEpisode(through, now)!!
        assertEquals(listOf("show:1:3"), plan.ids)
        assertFalse(plan.prefix!!.gaps)
        assertTrue(preview(shown, receipt).throughEpisode(row(1, 2), now)!!.ids.isEmpty())
        val after = JSONObject(receipt.toString()).apply {
            getJSONObject("watchedVideoIdsByTitle").append("show", "show:1:3")
            getJSONArray("history").put(JSONObject("""{"metaId":"show","videoId":"show:1:3","updatedAt":23}"""))
        }
        assertFalse(plan.verifyCandidate(after).mark)
        after.getJSONObject("resumeById").remove("show:1:1")
        assertThrows(IllegalStateException::class.java) { plan.verifyCandidate(after) }
    }

    @Test fun onlyExactReleasedRowsCanBeIncludedOrUsedAsEndpoints() {
        val rejected = listOf(row(0, 1), row(1, 0), row(1, 1).copy(released = null),
            row(1, 2).copy(released = "2026-01-05"), row(1, 3).copy(released = "2025-02-29"),
            row(1, 4).copy(released = "2026-01-05T13:00:01+01:00"), row(1, 5).copy(hasExplicitSeason = false),
            row(1, 6).copy(hasExplicitEpisode = false), row(1, 7, "show:1:7:part1"), row(1, 8, "show:8"),
            row(1, 9, " bad"), row(1, 10, "show:1:10a"), row(1, 11, "null"))
        val exact = row(1, 12).copy(released = "2026-01-05T13:00:00+01:00")
        val plan = preview(detail(*rejected.toTypedArray(), exact))
        for (row in rejected + listOf(exact.copy(season = 2), exact.copy(released = null), row(1, 13))) {
            assertNull(row.id, plan.throughEpisode(row, now))
        }
        val selected = plan.throughEpisode(exact, now)!!
        assertEquals(listOf(exact.id), selected.ids)
        assertTrue(selected.prefix!!.gaps)
        assertNull(plan.throughEpisode(exact, now.minusSeconds(1)))
    }

    @Test fun malformedReleasesAndCataloguePartSuffixesAreNeverInterpretedAsEpisodes() {
        val ambiguous = listOf(row(1, 1).copy(released = "2025-01-01T17:30Z"),
            row(1, 2, "show:1:2:part-one"), row(1, 3, "bad/part#1"),
            row(1, 4, "show:1:4a"), row(1, 5, "tt9876543"), row(1, 6, "part-1"))
        val last = row(1, 7)
        val plan = preview(detail(*(ambiguous + last).toTypedArray()))
        assertEquals(listOf(last.id), plan.throughEpisode(last, now)!!.ids)
    }

    @Test fun aStaleConfirmationCannotRetargetTheViewerInventoryOrProgress() {
        val through = row(1, 2)
        val shown = detail(through, row(1, 1), row(1, 3))
        val plan = preview(shown).throughEpisode(through, now)!!
        fun refused(block: () -> Unit) = assertThrows(IllegalStateException::class.java) { block() }
        plan.requireCurrent(owner, shown, proof(), JSONObject())
        refused { plan.requireCurrent(owner.copy(revision = 8), shown, proof(), JSONObject()) }
        refused { plan.requireCurrent(owner.copy(profileID = "new"), shown, proof(), JSONObject()) }
        refused { plan.requireCurrent(owner, shown.copy(videos = shown.videos.dropLast(1)), proof(), JSONObject()) }
        refused { plan.requireCurrent(owner, detail(through.copy(hasExplicitEpisode = false), row(1, 1), row(1, 3)), proof(), JSONObject()) }
        refused { plan.requireCurrent(owner, shown, proof().apply {
            getJSONObject("resumeById").put(through.id, JSONObject().put("offsetMs", 4))
        }, JSONObject()) }
        refused { preview(shown.withEpisodeChoices { listOf(through) }) }
        refused { preview(detail(through, through.copy(id = "other", released = null))) }
        refused { preview(detail(through, through.copy(episode = 3))) }
        refused { preview(detail(through, row(2, 1, "wrong:2:1"))) }
    }

    @Test fun invisibleResetsDismissalsContextsAndLinkedResumesAreNotOverwritten() {
        val through = row(1, 8)
        val shown = detail(row(1, 1), row(1, 2), row(1, 3, "opaque"), row(1, 4), row(1, 5),
            row(1, 6), row(1, 7), through)
        val library = JSONObject("""{
            "watchLog":{"show:1:1":{"reset_at":27},"alternate:1:2":{"removed_at":29}},
            "watchContexts":{"opaque":{"metaId":"another","videoId":"opaque"}},
            "resumeVault":{"aliases":{"alternate":"show"},"entries":{"show:1:7":{}}},
            "items":[{"kind":"standard","id":"show:1:6","type":"movie"}]
        }""")
        val receipt = proof().apply {
            getJSONObject("resumeById").put("alternate:1:4", JSONObject().put("offsetMs", 200))
            getJSONObject("watchedVideoIdsByTitle").append("alternate", "alternate:1:5")
        }
        val plan = preview(shown, receipt, library).throughEpisode(through, now)!!
        assertEquals(listOf(through.id), plan.ids)
        plan.requireCurrent(owner, shown, receipt, library)
        assertNull(TvSeriesPlan.preview(owner, shown, receipt, now).throughEpisode(through, now))
        assertThrows(IllegalStateException::class.java) { plan.requireCurrent(owner, shown, receipt) }
        library.getJSONObject("watchLog").put(through.id, JSONObject().put("removed_at", 42))
        assertThrows(IllegalStateException::class.java) { plan.requireCurrent(owner, shown, receipt, library) }
        library.getJSONObject("watchLog").remove(through.id)
        library.getJSONObject("resumeVault").getJSONObject("aliases").put(through.id, "another:10:7")
        assertThrows(IllegalStateException::class.java) { plan.requireCurrent(owner, shown, receipt, library) }
    }

    @Test fun equivalentProviderSpellingsOnlyExcludeAndNeverRewriteDispatchIds() {
        for ((title, other) in listOf("tt9" to "imdb:tt9", "tmdb:tv:7" to "tmdb:7", "tmdb:7" to "tmdb:series:7")) {
            val through = row(1, 2, "$title:1:2")
            val shown = detail(row(1, 1, "$title:1:1"), through).copy(id = title)
            val library = JSONObject().put("watchLog", JSONObject().put("$other:1:1", JSONObject().put("reset_at", 7)))
            assertEquals(listOf(through.id), preview(shown, proof(), library).throughEpisode(through, now)!!.ids)
            val unknownPause = proof().apply { getJSONObject("resumeById").put(other, JSONObject().put("offsetMs", 21)) }
            assertThrows(IllegalStateException::class.java) { preview(shown, unknownPause, library) }
        }
    }

    @Test fun titleWideDismissalsAndResetsProtectTheWholePrefixAcrossAliases() {
        val through = row(1, 2)
        val shown = detail(row(1, 1), through)
        for (field in listOf("reset_at", "removed_at")) for (key in listOf("show", "linked")) {
            val library = JSONObject("""{"resumeVault":{"aliases":{"linked":"show"}}}""")
            val earlier = preview(shown, proof(), library).throughEpisode(through, now)!!
            library.put("watchLog", JSONObject().put(key, JSONObject().put(field, 30)))
            assertThrows(IllegalStateException::class.java) { earlier.requireCurrent(owner, shown, proof(), library) }
            assertTrue(preview(shown, proof(), library).throughEpisode(through, now)!!.ids.isEmpty())
        }
    }

    @Test fun visibleResumeMustStillBeAccountedForInTheReview() {
        val through = row(1, 2)
        val shown = detail(row(1, 1), through).copy(
            libraryItem = LibraryItemInfo("show", false, false, "show:1:1", 900, 1200, 0))
        assertThrows(IllegalStateException::class.java) { preview(shown) }
        val receipt = proof().apply {
            getJSONObject("resumeById").put("show:1:1", JSONObject().put("offsetMs", 900))
        }
        assertEquals(listOf(through.id), preview(shown, receipt).throughEpisode(through, now)!!.ids)
    }

    @Test fun aliasesCannotCollapseTwoEpisodeKeysOrAStandaloneTitle() {
        val shown = detail(row(1, 1), row(1, 2))
        for (other in listOf("show", "show:1:1")) {
            val library = JSONObject().put("resumeVault", JSONObject().put("aliases",
                JSONObject().put("show:1:2", other)))
            assertThrows(IllegalStateException::class.java) { preview(shown, proof(), library) }
        }
    }

    @Test fun rawGuardRejectsLiveMismatchedOrCoercedVideoIdentities() {
        val row = JSONObject("""{"id":"show:1:1","season":1,"episode":1}""")
        val raw = JSONObject("""{"id":"show","type":"series"}""").append("videos", row)
        assertTrue(raw.seriesMixMetadata("show"))
        for ((field, value) in listOf("seriesId" to "other", "metaId" to "other", "isLive" to true,
            "behaviorHints" to JSONObject().put("scheduled", true), "type" to "movie")) {
            row.put(field, value)
            assertFalse(raw.seriesMixMetadata("show"))
            row.remove(field)
        }
        row.put("id", 12)
        assertFalse(raw.seriesMixMetadata("show"))
    }

    @Test fun confirmRejectsRawSpecialFlagsInvalidParentsAndSplitPartsLostInDisplayRows() {
        val through = row(1, 1)
        val plan = preview(detail(through)).throughEpisode(through, now)!!
        val video = JSONObject("""{"id":"show:1:1","season":1,"episode":1,"released":"2025-01-01"}""")
        val raw = JSONObject("""{"id":"show","type":"series"}""").append("videos", video)
        plan.requireRawPrefix(raw)
        for ((field, value) in listOf("parentId" to "another", "videoId" to "different", "isSpecial" to true,
            "special" to true, "isReleased" to false, "partId" to "part", "partNumber" to 2,
            "isTrailer" to true, "behaviorHints" to JSONObject().put("isSpecial", true),
            "behaviorHints" to JSONObject().put("metaId", "other"), "behaviorHints" to JSONObject().put("isTrailer", true))) {
            video.put(field, value)
            assertThrows(field, IllegalStateException::class.java) { plan.requireRawPrefix(raw) }
            video.remove(field)
        }
    }

    @Test fun sparseCoordinatesAndLargeInventoriesDoNotExpandIntoSyntheticRanges() {
        val end = row(Int.MAX_VALUE, Int.MAX_VALUE)
        val large = detail(end).copy(videos = listOf(end) + (9999 downTo 1).map { row(1, it) })
        val plan = preview(large).throughEpisode(end, now)!!
        assertEquals(10000, plan.ids.size)
        assertEquals("show:1:1", plan.ids.first())
        assertEquals(end.id, plan.ids.last())
        assertTrue(plan.prefix!!.gaps)
        assertThrows(IllegalStateException::class.java) { preview(large.copy(videos = large.videos + row(2, 1))) }
    }
}
