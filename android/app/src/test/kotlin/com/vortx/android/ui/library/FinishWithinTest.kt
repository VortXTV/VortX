package com.vortx.android.ui.library

import com.vortx.android.downloads.DownloadStore
import com.vortx.android.engine.NativeFinishTime
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.FinishTimes
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.ServerOriginalReference
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FinishWithinTest {
    private fun card(id: String, type: MediaType = MediaType.MOVIE) = MetaItem(id, type, id)
    private fun episode(number: Int) = DownloadRecord(id = "file$number", contentId = "show", videoId = "show:1:$number",
        type = "series", season = 1, episode = number, name = "Show", localFilename = "file$number.mp4", remoteURL = "",
        state = DownloadState.COMPLETED, bytesDone = 100, bytesTotal = 100)

    private fun point(id: String, duration: Long, offset: Long, video: String = id, at: Long = 100L, watched: Boolean = false) =
        JSONObject().put("metaId", id).put("videoId", video).put("type", if (video == id) "movie" else "series")
            .put("durationMs", duration).put("offsetMs", offset).put("updatedAt", at).put("watched", watched)

    private fun projection(vararg active: JSONObject, history: List<JSONObject> = emptyList(), library: JSONObject = JSONObject(),
                           retained: JSONObject = JSONObject()) = NativeFinishTime(JSONObject()
        .put("continueWatching", JSONArray(active.toList())).put("history", JSONArray(history)).put("resumeById", retained), library)

    @Test fun limitsAreInclusiveToTheMillisecondAndNeverDiscardUnknownsOrReorderCards() {
        val cards = listOf("long", "short", "missing", "hour", "two", "over").map { card(it) }
        val index = projection(point("short", 5_400_000, 3_600_000), point("long", 5_400_001, 3_600_000),
            point("hour", 3_600_000, 0), point("two", 7_200_000, 0), point("over", 7_200_001, 0))
        val times = index.library(cards) { null }
        fun plan(limit: FinishWithin) = limit.library(cards, times)
        assertSame(cards, plan(FinishWithin.OFF).items)
        assertEquals(listOf("short", "missing"), plan(FinishWithin.THIRTY).items.map { it.id })
        assertEquals(listOf("long", "short", "missing", "hour"), plan(FinishWithin.SIXTY).items.map { it.id })
        assertEquals(cards.dropLast(1), plan(FinishWithin.TWO_HOURS).items)
        assertEquals(1, plan(FinishWithin.THIRTY).unknown)
        assertEquals(1, plan(FinishWithin.THIRTY).matching)
        assertEquals(1_800_001L, times[MediaType.MOVIE to "long"]?.remainingMs)
        assertEquals(31L, times[MediaType.MOVIE to "long"]?.minutes)
        assertTrue(FinishWithin.THIRTY.library(listOf(cards.first()), times).items.isEmpty())
        assertEquals(0, FinishWithin.THIRTY.library(emptyList(), times).unknown)
    }

    @Test fun exactTypedMoviesAndOnlyCurrentUnfinishedEpisodesAreTimed() {
        val movie = card("show")
        val series = card("show", MediaType.SERIES).copy(previewRuntimeMinutes = 10)
        val cards = listOf(movie, series)
        val active = point("show", 2_700_000, 1_200_000, "show:1:2")
        val finished = point("show", 3_900_000, 0, watched = true)
        val times = projection(active, history = listOf(finished)).library(cards) { null }
        val chosen = FinishWithin.THIRTY.library(cards, times)
        assertEquals(listOf(series), chosen.items)
        assertEquals(2, chosen.times[series.type to series.id]?.episode?.episode)
        assertEquals(3_900_000L, times[movie.type to movie.id]?.remainingMs)
        for (row in listOf(active.put("watched", true), point("show", 100_000, 90_000, "show:1:2"),
            point("show", 100_000, 25_000, "other:1:2"), point("show", 100_000, 25_000, "opaque"))) {
            assertTrue(projection(row).library(listOf(series)) { null }.isEmpty())
        }
        val cached = MetaDetail("show", MediaType.MOVIE, "Cached", runtime = "1h 33m")
        assertEquals(5_580_000L, projection().library(cards) { cached }[movie.type to movie.id]?.remainingMs)
        assertTrue(projection().library(cards) { cached.copy(id = "other") }.isEmpty())
        assertEquals(1_800_000L, projection().library(listOf(movie.copy(previewRuntimeMinutes = 30))) { null }
            [movie.type to movie.id]?.remainingMs)
    }

    @Test fun staleRetainedPointsResetAndConflictingIdentitiesNeverBorrowAClock() {
        val row = episode(3)
        val point = point("show", 1_500_000, 900_000, row.videoId)
        val contexts = JSONObject().put(row.videoId, point)
        val library = JSONObject().put("watchContexts", contexts)
        val retained = JSONObject().put(row.videoId, point)
        fun retainedTime() = projection(library = library, retained = retained).downloads(listOf(row)) { null }[row]?.remainingMs
        assertEquals(600_000L, retainedTime())
        for ((field, value) in listOf("type" to "movie", "metaId" to "other", "videoId" to "show:1:4")) {
            retained.put(row.videoId, JSONObject(point.toString()).put(field, value))
            assertNull(retainedTime())
        }
        retained.put(row.videoId, point)
        assertTrue(projection(library = library, retained = retained).library(listOf(card("show", MediaType.SERIES))) { null }.isEmpty())
        for (field in listOf("reset_at", "removed_at")) {
            library.put("watchLog", JSONObject().put("show", JSONObject().put(field, 100L)))
            assertNull(retainedTime())
            assertTrue(projection(point, library = library).downloads(listOf(row)) { null }.isEmpty())
        }
        library.remove("watchLog")
        contexts.put(row.videoId, JSONObject().put("metaId", "other").put("videoId", row.videoId))
        assertNull(retainedTime())
        val incompatible = listOf(row.copy(contentId = "other"), row.copy(episode = 4), row.copy(videoId = "show:2:3"),
            row.copy(state = DownloadState.FAILED), row.copy(serverOriginal = ServerOriginalReference("same", "cut")))
        assertTrue(projection(point).downloads(incompatible) { null }.isEmpty())
    }

    @Test fun currentEpisodeAndRetainedRewatchesRespectSeparateUnitClocks() {
        val show = card("show", MediaType.SERIES)
        val active = point("show", 2_000_000, 1_000_000, "show:1:2")
        val earlier = point("show", 1_500_000, 0, "show:1:1", at = 102, watched = true)
        val later = point("show", 1_500_000, 500_000, "show:1:1", at = 103)
        val library = JSONObject().put("watchContexts", JSONObject().put("show:1:1", later))
        val index = projection(active, history = listOf(earlier), library = library,
            retained = JSONObject().put("show:1:1", later))
        assertEquals(2, index.library(listOf(show)) { null }.values.singleOrNull()?.episode?.episode)
        assertEquals(1_000_000L, index.downloads(listOf(episode(1))) { null }.values.single().remainingMs)
        val completed = earlier.put("videoId", active.getString("videoId"))
        assertTrue(projection(active, history = listOf(completed)).library(listOf(show)) { null }.isEmpty())
        val rewound = active.put("offsetMs", 0)
        assertEquals(2_000_000L, projection(rewound).library(listOf(show)) { null }.values.singleOrNull()?.remainingMs)
    }

    @Test fun aMovieCardNeedsEvidenceOfAnAlternateVideoIdentity() {
        val wrong = point("film", 5_400_000, 5_000_000, "unrelated").put("type", "movie")
        val index = projection(wrong)
        val movie = card("film")
        assertTrue(index.library(listOf(movie)) { null }.isEmpty())
        val bound = MetaDetail("film", MediaType.MOVIE, "Alternate", movieVideoId = "unrelated")
        assertEquals(5_400_000L, index.library(listOf(movie)) { bound }.values.single().remainingMs)
    }

    @Test fun invalidUnitsAndRewindsDoNotCreateFalseFits() {
        val movie = card("m")
        val points = listOf(point("m", 0, 0), point("m", -1, 0), point("m", Long.MAX_VALUE, 0),
            point("m", 60_000, -1), point("m", 60_000, 60_001), point("m", 60_000, 0).put("durationMs", "60000"))
        for (p in points) assertTrue(projection(p).library(listOf(movie)) { null }.isEmpty())
        val latest = projection(point("m", 4_500_000, 3_500_000, at = 95), point("m", 4_500_000, 0, at = 101))
        assertEquals(4_500_000L, latest.library(listOf(movie)) { null }.values.single().remainingMs)
        val replay = projection(point("m", 4_500_000, 3_500_000, at = 95),
            history = listOf(point("m", 4_500_000, 0, at = 105, watched = true)))
        assertEquals(4_500_000L, replay.library(listOf(movie)) { null }.values.single().remainingMs)
    }

    @Test fun onlyExplicitRuntimeFormatsAndBareMinutesCanEnterTheOfflineTotal() {
        val item = card("film")
        val file = episode(1).copy(contentId = item.id, videoId = item.id, type = "movie", season = null, episode = null)
        val index = projection()
        fun check(runtime: String, expected: Long?) {
            val movie = MetaDetail(item.id, item.type, item.name, runtime = runtime)
            val times = index.library(listOf(item)) { movie }
            assertEquals(runtime, expected, times[item.type to item.id]?.remainingMs)
            assertEquals(runtime, expected, index.downloads(listOf(file)) { movie }[file]?.remainingMs)
            val plan = FinishWithin.THIRTY.library(listOf(item), times)
            if (expected == null) {
                assertEquals(1, plan.unknown)
                assertEquals(listOf(item), plan.items)
            }
        }
        for (invalid in listOf("5 seconds", "-20 min", "2 discs", "5 mins + trailer", "9.5 min", "1h 75m",
            "12:60", "1:15:70", "1::02", "3 episodes", "999999999 min", "1h -5m")) check(invalid, null)
        for (valid in listOf("90", "90 min", "1h 30m", "1 hour 30 minutes", "1:30:00", "90:00")) check(valid, 5_400_000L)
        check("2 hrs", 7_200_000L)
        check("25 min", 1_500_000L)
    }

    @Test fun aSavedMovieBindsItsOwnRetainedPointWithoutContextAndNeverAnAmbiguousOrRetiredOne() {
        val item = card("film")
        val file = episode(1).copy(contentId = item.id, videoId = item.id, type = "movie", season = null, episode = null)
        val cached = MetaDetail(item.id, item.type, item.name, runtime = "90 min")
        val saved = JSONObject().put("id", item.id).put("type", "movie").put("kind", "standard")
        val items = JSONArray().put(saved)
        val library = JSONObject().put("items", items)
        val position = JSONObject().put("offsetMs", 4_200_000L).put("durationMs", 5_400_000L).put("updatedAt", 100L)
        val retained = JSONObject().put(item.id, position)
        fun check(expected: Long?) {
            val index = projection(library = library, retained = retained)
            val times = index.library(listOf(item)) { cached }
            assertEquals(expected, times[item.type to item.id]?.remainingMs)
            assertEquals(expected, index.downloads(listOf(file)) { cached }[file]?.remainingMs)
            assertEquals(if (expected == null) 0 else 1, FinishWithin.THIRTY.library(listOf(item), times).matching)
        }
        check(1_200_000L)
        library.put("watchContexts", JSONObject().put(item.id, JSONObject().put("metaId", item.id)))
        check(1_200_000L)
        library.remove("watchContexts")
        position.remove("updatedAt")
        check(null)
        library.put("watchLog", JSONObject().put(item.id, JSONObject().put("resume_at", 100)))
        check(1_200_000L)
        position.put("updatedAt", 100L)
        for (field in listOf("reset_at", "removed_at", "watched_at")) {
            library.put("watchLog", JSONObject().put(item.id, JSONObject().put(field, 100)))
            check(null)
        }
        library.remove("watchLog")
        library.put("watchContexts", JSONObject().put(item.id, JSONObject().put("metaId", "other").put("type", "movie")))
        check(null)
        library.remove("watchContexts")
        items.put(JSONObject(saved.toString()).put("type", "series"))
        check(null)
    }

    @Test fun explicitResumeRemovalDoesNotShortenAnOldRailMovieOrEpisode() {
        val item = card("film")
        val show = card("show", MediaType.SERIES)
        val video = episode(1)
        val movie = video.copy(id = "movie", contentId = item.id, videoId = item.id, type = "movie", season = null, episode = null)
        val removed = JSONObject().put(item.id, JSONObject.NULL).put(video.videoId, JSONObject.NULL)
        val index = projection(point(item.id, 5_400_000, 4_200_000), point("show", 2_700_000, 1_500_000, video.videoId),
            retained = removed)
        val times = index.library(listOf(item, show)) { null }
        assertEquals(5_400_000L, times[item.type to item.id]?.remainingMs)
        assertNull(times[show.type to show.id])
        assertEquals(listOf(show), FinishWithin.THIRTY.library(listOf(item, show), times).items)
        val offline = index.downloads(listOf(movie, video)) { null }
        assertEquals(5_400_000L, offline[movie]?.remainingMs)
        assertEquals(2_700_000L, offline[video]?.remainingMs)
    }

    @Test fun readyInventoryRequiresTheIndexedFileAndRealNonemptyBytesWithoutFollowingLinks() {
        val folder = java.nio.file.Files.createTempDirectory("planner").toFile()
        try {
            val rows = (1..6).map { i ->
                val id = java.util.UUID.randomUUID().toString()
                episode(i).copy(id = id, localFilename = "$id.mp4")
            }
            fun file(i: Int) = folder.resolve(rows[i].localFilename)
            file(0).writeBytes(ByteArray(100))
            file(1).writeBytes(ByteArray(99))
            file(2).writeBytes(ByteArray(0))
            java.nio.file.Files.createSymbolicLink(file(3).toPath(), file(0).toPath())
            file(4).writeBytes(ByteArray(100))
            java.nio.file.Files.createSymbolicLink(folder.resolve(file(4).name + ".part").toPath(), file(0).toPath())
            assertEquals(listOf(rows[0]), DownloadStore.readyInventory(rows, folder))
            assertTrue(DownloadStore.readyInventory(listOf(rows[0].copy(id = rows[1].id)), folder).isEmpty())
            assertTrue(DownloadStore.readyInventory(listOf(rows[0].copy(state = DownloadState.PAUSED)), folder).isEmpty())
            assertTrue(file(0).delete())
            assertTrue(DownloadStore.readyInventory(rows, folder).isEmpty())
        } finally { folder.deleteRecursively() }
    }

    @Test fun offlineSummaryUsesOnlyReadyRowsAndKeepsAllTransferActionsThroughMutations() {
        val rows = (1..6).map(::episode).toMutableList()
        rows[4] = rows[4].copy(state = DownloadState.PAUSED)
        rows[5] = rows[5].copy(state = DownloadState.FAILED)
        val index = projection(point("show", 4_200_000, 2_400_000, "show:1:1"),
            history = listOf(point("show", 3_600_000, 0, "show:1:2", watched = true)))
        val ready = DownloadStore.readyDownloads(rows) { it.episode != 4 }.flatMap { it.records }
        val times = index.downloads(ready) { null }
        val groups = DownloadStore.groupedDownloads(rows)
        val plan = FinishWithin.THIRTY.downloads(groups, ready, times)
        assertEquals(5_400_000L, plan.totalMs)
        assertEquals(1, plan.unknown)
        assertEquals(1, plan.matching)
        assertEquals(listOf(1, 3, 4, 5, 6), plan.groups.single().records.map { it.episode })
        assertSame(groups, FinishWithin.OFF.downloads(groups, ready, times).groups)
        val changed = rows.drop(1).map { it.copy(bytesDone = 25, state = DownloadState.DOWNLOADING) }
        val after = FinishWithin.THIRTY.downloads(DownloadStore.groupedDownloads(changed), ready, times)
        assertNull(after.totalMs)
        assertEquals(0, after.unknown)
        assertEquals(changed, after.groups.single().records)
        assertNull(FinishWithin.SIXTY.downloads(groups, ready, emptyMap()).totalMs)
        assertEquals(3, FinishWithin.SIXTY.downloads(groups, ready, emptyMap()).unknown)
        var live = true
        val receipt = FinishTimes(times) { live }
        assertEquals(times, receipt.current())
        live = false
        assertTrue(receipt.current().isEmpty())
    }
}
