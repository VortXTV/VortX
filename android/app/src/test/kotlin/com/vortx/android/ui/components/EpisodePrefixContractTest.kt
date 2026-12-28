package com.vortx.android.ui.components

import com.vortx.android.engine.TvSeriesPlan
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.io.File
import java.time.Instant
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class EpisodePrefixContractTest {
    private fun source(file: String) = listOf("", "app/", "android/app/").map {
        File("${it}src/main/kotlin/com/vortx/android/ui/$file.kt")
    }.first(File::isFile).readText()

    @Test fun closedStaleOrRepeatedConfirmationCannotStartABatch() {
        val anchor = Episode("s:1:2", "Anchor", 1, 2, released = "2025-03-05")
        val earlier = anchor.copy(id = "s:1:1", episode = 1)
        val detail = MetaDetail("s", MediaType.SERIES, "Show", videos = listOf(anchor, earlier))
        val receipt = JSONObject("""{"profileId":"one","watchedTitles":{},"watchedVideoIdsByTitle":{},
            "history":[],"continueWatching":[],"resumeById":{}}""")
        val now = Instant.parse("2026-01-01T00:00:00Z")
        val owner = VortxNativeOwner(VortxAccountScope("fixture", "one"), "one", 1)
        val whole = TvSeriesPlan.preview(owner, detail, receipt, now, JSONObject())
        val prefix = whole.throughEpisode(anchor, now)!!
        var admitted = true
        fun open() = EpisodePrefixReview(detail, anchor) { admitted }
        val closed = open()
        closed.close()
        assertFalse(closed.current())
        assertFalse(closed.claim(prefix))
        val pending = open()
        assertFalse(pending.claim(whole))
        assertFalse(pending.claim(whole.throughEpisode(earlier, now)!!))
        admitted = false
        assertFalse(pending.claim(prefix))
        admitted = true
        assertFalse(pending.current())
        val accepted = open()
        assertTrue(accepted.claim(prefix))
        assertFalse(accepted.claim(prefix))
        assertTrue(accepted.current())
        accepted.close()
        assertFalse(accepted.current())
    }

    @Test fun ambiguousRowsCannotCollideInThePhoneRailOrTabletGrid() {
        val source = source("screens/DetailScreen")
        assertFalse(source.contains("items(episodes, key = { it.id })"))
        assertFalse(source.contains("""key = { row -> "episode-row-" + row.first().id }"""))
        assertTrue(source.contains("if (distinctEpisodeIds) episode.id else index"))
        assertTrue(source.contains("""if (distinctEpisodeIds) "episode-row-" + row.first().id else "duplicate-episode-row-"""))
    }

    @Test fun bothCardSurfacesUseTheSameExplicitReviewAndKeepExistingActions() {
        for (file in listOf("screens/DetailScreen", "tv/TvDetailScreen")) {
            assertTrue(file, source(file).contains("rememberEpisodePrefixAction("))
        }
        for (file in listOf("components/CinemaEpisodeCard", "tv/TvDetailSections")) {
            val card = source(file)
            assertTrue(file, card.contains("onToggleWatched"))
            assertTrue(file, card.contains("onMarkThrough"))
            assertTrue(file, card.contains("onPlayDownloaded"))
        }
    }

    @Test fun confirmationIsBoundToTheVisitAndOnlyTheGuardedBatchMayWrite() {
        val action = source("components/EpisodePrefixAction")
        assertTrue(action.contains("onDismissRequest"))
        assertTrue(action.contains("cancel.requestFocus()"))
        assertTrue(action.contains("LiveRegionMode.Polite"))
        assertTrue(action.contains("pluralStringResource("))
        assertTrue(action.contains("Lifecycle.Event.ON_PAUSE"))
        val repo = source("../engine/NativeCatalogRepository")
        assertTrue(repo.contains("throughEpisode("))
        assertTrue(repo.contains("tvPlan?.requireCurrent("))
        assertTrue(repo.contains("if (tvPlan?.prefix != null) tvPlan.requireRawPrefix(raw)"))
        assertTrue(action.contains("viewModel.inspectTvSeries(request.shown, request.episode)"))
        assertTrue(action.contains("viewModel.applyTvSeries("))
        for (forbidden in listOf("setVideoWatched(", "setWatched(", "setSeasonWatched(", "selectEpisode(", "playBest(")) {
            assertFalse(forbidden, action.contains(forbidden))
        }
        val vm = source("viewmodel/DetailViewModel").substringAfter("internal fun canMarkThrough(")
            .substringBefore("/// Mark the whole title")
        assertTrue(vm.contains("!choosingDownloadSource"))
        assertTrue(vm.contains("liveStation == null"))
        assertTrue(vm.contains("isKids == false"))
        assertTrue(vm.contains("preparedPlaybackAccess"))
        assertTrue(vm.contains("isRouteAdmissionCurrent()"))
        assertTrue(vm.contains("native.applyTvSeries(plan)"))
    }
}
