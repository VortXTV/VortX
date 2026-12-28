package com.vortx.android.ui.library

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.seriesMixMetadata
import com.vortx.android.model.Episode
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.player.queue.PlaybackQueueAcceptedTarget
import com.vortx.android.player.queue.PlaybackQueueModel
import com.vortx.android.player.queue.PlaybackQueueState
import com.vortx.android.ui.UiState
import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SeriesMixPlaybackTest {
    private val owner = ContinueWatchingOwner("profile", "slot", "account", true, 1)
    private val series = MixSeries("tt42", "Show")
    private val other = MixSeries("tt43", "Other")
    private val mix = SeriesMix("After work", listOf(MixShow(series.key, MixMode.UNWATCHED), MixShow(other.key)))
    private val episode = Episode("opaque:42", "Title", 1, 2, released = "2020-01-01")
    private val saved = LibraryItemInfo("tt42", false, false, null, 0, 0, 0)
    private val detail = MetaDetail(series.id, MediaType.SERIES, series.title, videos = listOf(episode), libraryItem = saved)
    private val preview = MixPreview(mix, series, detail.mixEpisodes(series.id).single())

    @Test fun playAndQueueRequireAnEpisodeThatAgreesWithItsSeriesAndNumbers() {
        fun admitted(titleId: String, videoId: String): Boolean {
            val show = MixSeries(titleId, "First")
            val list = SeriesMix("Mix", listOf(MixShow(show.key), MixShow(other.key)))
            val meta = detail.copy(id = titleId, libraryItem = saved.copy(id = titleId),
                videos = listOf(episode.copy(id = videoId)))
            val rows = meta.mixEpisodes(titleId)
            val target = rows.eligibleFor(MixMode.ORDERED, titleId).singleOrNull() ?: return false
            val chosen = MixPreview(list, show, target)
            val queued = PlaybackQueueModel.add(PlaybackQueueState(owner = owner, ready = true), owner, chosen.item(),
                playNext = false, newId = "44444444-3333-4222-8111-000000000000")?.entries?.singleOrNull() ?: return false
            val play = SeriesMixLaunch(chosen, owner, { true }, { true }, SeriesMixStore { error("Never read") }, listOf(list)) {}
            return queued.item == play.item && queued.item.preferredEpisode == PreferredEpisode(1, 2, videoId) &&
                PlaybackQueueAcceptedTarget.matches(queued, meta, videoId, isTrailer = false) &&
                chosen.matches(titleId, videoId, rows) && play.acceptsMixEpisode(UiState.Success(meta), videoId)
        }
        val imdb = "tt1234567"
        val tmdb = "tmdb:tv:456"
        for (bad in listOf(imdb, "tt7654321:1:2", "imdb:tt7654321:1:2", "tt1234567:4:7",
            "tt1234567:1:3", "tt1234567:1:2:3", "tt1234567:1:2147483648", "opaque:4:7")) {
            assertFalse(bad, admitted(imdb, bad))
        }
        for (bad in listOf(tmdb, "tmdb:tv:555:1:2", "tmdb:555:1:2", "tmdb:movie:456:1:2",
            "tmdb:tv:456:5:2", "tt1234567:1:3")) assertFalse(bad, admitted(tmdb, bad))
        assertFalse(admitted("kitsu:87", "kitsu:88:2"))
        assertFalse(admitted("kitsu:87", "kitsu:87:3"))
        for (good in listOf("tt1234567:1:2", "tmdb:tv:456:1:2", "tmdb:456:1:2", "opaque:42")) {
            assertTrue(good, admitted(tmdb, good))
        }
        assertTrue(admitted(imdb, "tt1234567:1:2"))
        assertTrue(admitted("kitsu:87", "kitsu:87:2"))
    }

    @Test fun aForgedPreviewCannotBeConfirmedOrConvertedToAQueueItem() {
        val wrong = MixEpisode("tt99999:1:2", MixPoint(1, 2))
        val forged = preview.copy(episode = wrong)
        assertFalse(forged.matches(series.id, wrong.id, listOf(wrong)))
        assertTrue(runCatching { forged.item() }.isFailure)
    }

    @Test fun thePreviewAndConfirmationMustReferToTheSameRawApprovedInventory() {
        val inventory = SeriesMixInventory()
        assertFalse(inventory.confirms(preview, detail))
        assertEquals(detail.mixEpisodes(series.id), inventory.read(series.id, detail))
        assertTrue(inventory.confirms(preview, detail.copy()))
        assertFalse(inventory.confirms(preview, detail.copy(videos = listOf(episode.copy()))))
        assertFalse(inventory.confirms(preview, detail.copy(watchedVideoIds = setOf(episode.id))))
        inventory.read(series.id, null)
        assertFalse(inventory.confirms(preview, detail))
    }

    @Test fun rawLiveAndScheduledMetadataFailsBeforeThoseFlagsCanBeLost() {
        fun raw() = JSONObject().put("id", series.id).put("type", "series").put("videos", JSONArray().put(
            JSONObject().put("id", episode.id).put("season", 1).put("episode", 2)))
        assertTrue(raw().seriesMixMetadata(series.id))
        assertFalse(raw().seriesMixMetadata(other.id))
        for (video in listOf(true, false)) {
            fun marked(block: (JSONObject) -> Unit): JSONObject = raw().also {
                block(if (video) it.getJSONArray("videos").getJSONObject(0) else it)
            }
            assertFalse(marked { it.put("type", "channel") }.seriesMixMetadata(series.id))
            assertFalse(marked { it.put("behaviorHints", "unknown") }.seriesMixMetadata(series.id))
            assertFalse(marked { it.put("isLive", 1) }.seriesMixMetadata(series.id))
            if (video) {
                assertFalse(marked { it.put("type", "movie") }.seriesMixMetadata(series.id))
                assertFalse(marked { it.put("seriesId", other.id) }.seriesMixMetadata(series.id))
                assertFalse(marked { it.put("metaId", other.id) }.seriesMixMetadata(series.id))
                assertTrue(marked { it.put("seriesId", series.id).put("type", "episode") }.seriesMixMetadata(series.id))
            }
            for (field in listOf("live", "isLive", "hasScheduledVideos", "scheduled", "isScheduled")) {
                assertFalse(field, marked { it.put(field, true) }.seriesMixMetadata(series.id))
                assertFalse(field, marked { it.put("behaviorHints", JSONObject().put(field, true)) }.seriesMixMetadata(series.id))
                assertTrue(field, marked { it.put(field, false) }.seriesMixMetadata(series.id))
            }
        }
        assertFalse(raw().put("videos", JSONArray().put(5)).seriesMixMetadata(series.id))
    }

    @Test fun onlyTheExplicitSavedAiredEpisodeMayUseTheLibraryPlayGesture() {
        var live = true
        val launch = SeriesMixLaunch(preview, owner, { true }, { live }, SeriesMixStore { error("Never read") }, listOf(mix)) {}
        assertEquals(PreferredEpisode(1, 2, episode.id), launch.item.preferredEpisode)
        fun accepts(meta: MetaDetail, id: String? = episode.id) = launch.acceptsMixEpisode(UiState.Success(meta), id)
        assertTrue(accepts(detail))
        assertFalse(accepts(detail, null))
        assertFalse(accepts(detail, "other"))
        assertFalse(accepts(detail.copy(id = other.id)))
        assertFalse(accepts(detail.copy(type = MediaType.MOVIE)))
        assertFalse(accepts(detail.copy(watchedVideoIds = setOf(episode.id))))
        assertFalse(accepts(detail.copy(libraryItem = saved.copy(removed = true))))
        assertFalse(accepts(detail.copy(libraryItem = saved.copy(temp = true))))
        assertFalse(accepts(detail.copy(libraryItem = null)))
        assertFalse(accepts(detail.copy(libraryItem = saved.copy(id = other.id))))
        assertFalse(accepts(detail.copy(videos = listOf(episode.copy(hasExplicitEpisode = false)))))
        assertFalse(accepts(detail.copy(videos = listOf(episode.copy(released = "wrong")))))
        assertFalse(accepts(detail.copy(videos = listOf(episode.copy(released = "2999-12-31")))))
        assertFalse(accepts(detail.copy(videos = listOf(episode, episode.copy(id = "twin")))))
        assertFalse(launch.acceptsMixEpisode(UiState.Loading, episode.id))
        assertFalse(launch.acceptsMixEpisode(UiState.Success(detail), episode.id, detail.copy(id = other.id)))
        live = false
        assertFalse(accepts(detail))
    }

    @Test fun progressMovesOnFirstAcceptedMountAndCannotOverwriteALaterEditOrSurviveRevocation() = runBlocking<Unit> {
        val root = Files.createTempDirectory("mix-launch").toFile()
        try {
            val store = SeriesMixStore { File(root, "local") }
            val original = listOf(mix)
            var errors = 0
            var live = true
            fun request() = SeriesMixLaunch(preview, owner, { true }, { live }, store, original) { errors++ }
            assertTrue(store.replace(emptyList(), original) { true })
            val launch = request()
            assertTrue(launch.acceptsMixEpisode(UiState.Success(detail), episode.id))
            assertEquals(original, store.read())
            coroutineScope { launch.mounted(this); launch.mounted(this) }
            assertEquals(listOf(preview.advanced()), store.read())
            assertEquals(0, errors)
            val replacement = listOf(mix.copy(name = "Changed"))
            assertTrue(store.replace(store.read(), replacement) { true })
            coroutineScope { request().mounted(this) }
            assertEquals(1, errors)
            assertEquals(replacement, store.read())
            live = false
            coroutineScope { request().mounted(this) }
            assertEquals(1, errors)
            assertFalse(launch.acceptsMixEpisode(UiState.Success(detail), episode.id))
        } finally {
            root.deleteRecursively()
        }
    }
}
