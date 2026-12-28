package com.vortx.android.ui.viewmodel

import com.vortx.android.engine.SourceListState
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourceRequestFence
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class DetailBestSourceFenceTest {
    @Test fun `a pending movie exposes row taps but neither hero may start the provisional winner`() {
        fun source(file: String) = File("src/main/kotlin/com/vortx/android/ui/$file.kt").readText()
        val phone = source("screens/DetailScreen")
        val tv = source("tv/TvDetailScreen")
        for (screen in listOf(phone, tv)) {
            assertTrue(screen.contains("viewModel.browsingMovie = !autoWatch"))
            assertTrue(screen.contains("viewModel.moviePartyActive = partyRoom?.session?.let { it::activeRoom }"))
            assertTrue(screen.contains("viewModel.manualMovieRowsOnly.collectAsStateWithLifecycle()"))
            assertTrue(screen.contains("viewModel.play(source)"))
        }
        assertTrue(phone.contains("watchEnabled = !manualMovieRowsOnly && viewModel.bestSource() != null"))
        assertTrue(phone.contains("playFromStartEnabled = !manualMovieRowsOnly &&"))
        assertTrue(phone.contains("streamsState, manualMovieRowsOnly, resolving, serverProgress?.pending)"))
        assertTrue(tv.contains("val hasSources = !manualMovieRowsOnly && !detail.hasEpisodeChoices"))
        assertTrue(tv.contains("enabled = hasSources && !resolving"))
        val vm = source("viewmodel/DetailViewModel")
        assertTrue(vm.contains("allowPartial = { !choosingDownloadSource && moviePartyActive?.invoke() != true }"))
        val best = vm.substringAfter("fun bestSource(): StreamSource? {").substringBefore("val ranked =")
        assertTrue(best.contains("if (_manualMovieRowsOnly.value) return null"))
        assertTrue(best.contains("previewRequest === request && !sourceModel.matchesSourceInputs(state)"))
        val rerank = vm.substringAfter("fun setSourceAudioLanguageHint(").substringBefore("sourceLoadJob?.cancel()")
        assertTrue(rerank.contains("val pendingPreview = _manualMovieRowsOnly.value && previewRequest === previousRequest"))
        assertTrue(rerank.contains("pendingPreview || movieCard?.let"))
        assertTrue(rerank.contains("sourceRequestFence.accepts(previousRequest, sourceSticky.currentProfileId())"))
    }

    @Test
    fun `episode B cannot reuse assembled best from episode A`() {
        val fence = SourceRequestFence("profile-a")
        val episodeA = fence.begin("profile-a", "show:1:1")
        val staleA = SourceListState(
            best = stream("episode-a"),
            requestGeneration = episodeA.generation,
            streamId = episodeA.targetId,
        )

        fence.begin("profile-a", "show:1:2")

        assertNull(currentAssembledBest(staleA, fence.currentToken()))
        assertEquals(
            "episode-b",
            bestSourceForCurrentRequest(
                state = staleA,
                request = fence.currentToken(),
                currentGroups = listOf(StreamGroup("Provider", listOf(stream("episode-b")))),
                rankCurrent = { it.single().streams.single() },
            )?.id,
        )
    }

    @Test
    fun `matching generation and target may use assembled best`() {
        val fence = SourceRequestFence("profile-a")
        val current = fence.begin("profile-a", "show:1:2")
        val episodeB = SourceListState(
            best = stream("episode-b"),
            requestGeneration = current.generation,
            streamId = current.targetId,
        )

        assertEquals("episode-b", currentAssembledBest(episodeB, current)?.id)
    }

    private fun stream(id: String) = StreamSource(
        id = id,
        addon = "Provider",
        title = id,
        url = "https://cdn.example/$id",
    )
}
