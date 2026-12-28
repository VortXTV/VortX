package com.vortx.android.iptv

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A playlist can use the same tt-prefixed ID as an unrelated saved movie or series. */
class LiveOnDemandDetailIsolationTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/ui/" + path + ".kt")
    }.first(File::isFile).readText()

    @Test fun scopedVisitsDoNotMountOrdinaryTitleControlsOrHistory() {
        for (name in listOf("screens/DetailScreen", "tv/TvDetailScreen")) {
            val page = source(name)
            for (call in listOf("com.vortx.android.ui.components.MoviePlayDetail(", "SeriesSubtitleDetailControl(",
                "rememberPlayedTracks(", "rememberTitleLanguageChips(", "partyRoom?.markManual(viewModel.")) {
                val rows = page.lineSequence().filter { call in it }.toList()
                assertTrue("$name $call", rows.isNotEmpty() && rows.all { "if (viewModel.titleActionsAllowed)" in it.substringBefore(call) })
            }
            assertTrue(name, "if (viewModel.titleActionsAllowed && options.showCredits())" in page)
            assertTrue(name, "val recommendations = if (viewModel.titleActionsAllowed)" in page)
            assertTrue(name, "viewModel.selectEpisode(" in page && "viewModel.play(source)" in page)
        }
        val downloads = source("screens/DownloadedDetailActions")
        assertTrue("if (contentIds.isEmpty()) return" in downloads.substringBefore("downloadRowsForTitlePolicy()"))
    }

    @Test fun phoneKeepsProviderEpisodesButWithholdsTheRouteAndMetadataFromOtherCatalogues() {
        val page = source("screens/DetailScreen")
        assertTrue("val routeId = viewModel.routeId.takeIf { viewModel.titleActionsAllowed }" in page)
        assertTrue("val catalogDetail = loadedMeta?.data?.takeIf { viewModel.titleActionsAllowed }" in page)
        for (field in listOf("id", "type", "genres", "name", "trailerYouTubeId"))
            assertTrue(field, "catalogDetail?.$field" in page)
        assertTrue("rememberMovieWatch(viewModel, catalogDetail," in page)
        assertTrue("val scoreId = seriesForScores?.id?.takeIf { viewModel.titleActionsAllowed }" in page)
        assertTrue("val id = scoreId ?: return@produceState" in page)
        assertTrue("EpisodeNavigation(seriesForScores?.videos.orEmpty()" in page)
        assertTrue("if (titleActionsAllowed) PosterArtwork.backdrop(" in page)
        assertTrue("if (titleActionsAllowed) resolvedLogo = PosterArtwork.resolvedLogo(" in page)
    }

    @Test fun tvKeepsProviderSeasonsWithoutLookingUpScoresPostersOrCreditsByLocalId() {
        val page = source("tv/TvDetailScreen")
        val section = source("tv/TvDetailSections")
        assertTrue("val catalogId = detail.id.takeIf { viewModel.titleActionsAllowed }" in page)
        assertTrue("rememberMovieWatch(viewModel, detail.takeIf { viewModel.titleActionsAllowed }" in page)
        assertTrue("catalogId = catalogId" in page.substringAfter("TvSeasonEpisodeSection("))
        for (client in listOf("TMDBPersonClient.credits", "SimilarClient.similar", "VortXRatingsClient.ratings",
            "WatchProvidersClient.availability", "FinancialsClient.financials", "CollectionClient.collection",
            "VortXRatingsClient.episodes", "TMDBPersonClient.seasonPosters")) {
            assertTrue(client, "$client(catalogId" in page + section)
            assertFalse(client, "$client(detail.id" in page + section)
        }
        assertTrue("EpisodeNavigation(detail.videos, activeSeason" in section)
    }

    @Test fun scopedRankingAndPublicationCannotReadOrAlterAnOrdinarySeries() {
        val vm = source("viewmodel/DetailViewModel")
        assertTrue("internal val titleActionsAllowed = liveStation?.onDemand != true" in vm.substringBefore("private val sourceModel ="))
        assertTrue("sourceSticky = sourceSticky.takeIf { titleActionsAllowed }" in vm)
        assertTrue("if (titleActionsAllowed && detail.type == MediaType.SERIES" in
            vm.substringAfter("private fun publishMeta(").substringBefore("refreshOfflineSeasonBoundary("))
        assertTrue("!titleActionsAllowed" in vm.substringAfter("fun animeReleaseAccess(").substringBefore("animeReleaseTarget("))
        assertTrue("if (titleActionsAllowed) sourcePins.ensureLoaded()" in vm)
        assertTrue("liveStationStreams(type, metaId, liveStation, ep)" in vm)
    }
}
