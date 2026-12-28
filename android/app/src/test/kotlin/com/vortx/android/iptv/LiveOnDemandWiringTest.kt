package com.vortx.android.iptv

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveOnDemandWiringTest {
    private fun source(path: String) = listOf("", "app/", "android/app/").map {
        File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
    }.first(File::isFile).readText()

    @Test fun bothShellsOfferTheSameOnDemandAndGatedLocalTransferAndKeepTheGuide() {
        for (screen in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen")) {
            val code = source(screen)
            for (token in listOf("LiveOnDemandBrowser(", "LiveTransferPanel(", "LiveSettingsGate(",
                "rememberLiveBackupAccess(", "R.string.live_vod_title", "R.string.live_transfer_title", "LiveGuideScreen("))
                assertTrue("$screen $token", token in code)
        }
    }

    @Test fun scopedTitlesCannotUseOrdinarySavesOrQueueActions() {
        val detail = source("ui/viewmodel/DetailViewModel")
        for (name in listOf("toggleWatchlist", "launchDetailMutation", "inspectTvSeries", "applyTvSeries", "download")) {
            assertTrue(name, "!titleActionsAllowed" in detail.substringAfter("fun $name(").substringBefore("\n    }"))
        }
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(path, "val downloadTitleIds = if (viewModel.titleActionsAllowed)" in source(path))
        }
    }

    @Test fun scopedPlaybackCannotAutoAddSignalOrOpenUnscopedPostPlay() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val shell = source(path)
            for (metadata in listOf("loadedMeta", "metadata")) {
                assertTrue(path, "playingMeta = $metadata.takeIf { detailVm.titleActionsAllowed }" in shell)
            }
            assertTrue(path, "it.titleActionsAllowed" in shell.substringAfter("browseHost = ").substringBefore("PlayerBrowseHost("))
        }
    }

    @Test fun exactEpisodeAndLiveProtectionFollowTheOriginalSelection() {
        val detail = source("ui/viewmodel/DetailViewModel")
        assertTrue("liveStationStreams(type, metaId, liveStation, ep)" in detail)
        assertTrue("liveStation" in detail.substringAfter("suspend fun warmNextEpisode(").substringBefore("repo.openSourcePreparation"))
        val repo = source("engine/NativeCatalogRepository")
        assertTrue("station.onDemand" in repo)
        assertTrue("acceptsVodMetadata" in repo)
        assertTrue("acceptsVodDetail" in repo)
        assertTrue("source.liveEvidence" in repo && "playable.isLive" in repo)
    }
}
