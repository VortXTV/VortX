package com.vortx.android.trailer

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class TrailerAutoplayWiringTest {
    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/$name.kt").readText()

    @Test fun bothSettingsHostsAndHeroesUseTheSameViewerPreferences() {
        val settings = source("ui/screens/PlaybackSettingsScreen")
        val phone = source("ui/screens/HomeScreen")
        val tv = source("ui/tv/TvAmbientHero")
        assertTrue("trackStore.trailerAutoplay" in settings)
        for (field in listOf("phoneEnabled", "sound", "order", "teasersOnly")) {
            assertTrue(field, "autoplay.$field" in settings)
        }
        assertTrue("HeroTrailerLayer(" in phone && "visibleItemsInfo" in phone)
        assertTrue("HeroTrailerLayer(" in tv.substringBefore("fun HeroTrailerLayer("))
        assertTrue("trackStore.trailerAutoplay" in tv)
        assertTrue("LocalWindowInfo.current.isWindowFocused" in tv)
        assertTrue("Lifecycle.State.RESUMED" in tv)
    }

    @Test fun aNewlyRestrictedPreviewDropsThePreviousPlayerEvenIfTheTitleIdIsUnchanged() {
        val layer = source("ui/tv/TvAmbientHero").substringAfter("fun HeroTrailerLayer(")
        assertTrue("!item.mayAutoplayTrailer()" in layer.substringBefore("rememberHeroTrailerPlayable("))
    }

    @Test fun aFocusedTvPosterAndTheVisiblePhoneHeroCanBothDiscoverMissingClips() {
        val surface = source("ui/tv/TvHeroAmbientTrailer")
        val lookup = surface.substringAfter("resolveAfterDwell(options.delay").substringBefore("TrailerCoordinator.trailerPlayable(")
        assertTrue("both hosts must discover sparse catalogue cards after dwell", "discoverMissing = true" in lookup)
        val home = source("ui/screens/HomeScreen")
        assertTrue("don't rotate the phone hero while its bounded lookup runs", "chrome.preparing" in home)
        assertTrue("idle must be based on rendered video", "renderedOutputBufferCount" in surface)
        assertTrue("an idle or silent preview may never loop", "REPEAT_MODE_ALL" !in surface)
    }

    @Test fun bothDetailHostsUseTheHomeAdmissionAndKeepManualDiscoverySeparate() {
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val screen = source(path)
            assertTrue(path, "DetailTrailerLayer(" in screen)
            assertTrue(path, "viewModel.detailTrailerCard(" in screen)
        }
        val layer = source("ui/tv/TvAmbientHero").substringAfter("fun DetailTrailerLayer(").substringBefore("fun HeroTrailerLayer(")
        assertTrue("HeroTrailerLayer(" in layer && "rememberReducedMotion()" in layer)
        val model = source("ui/viewmodel/DetailViewModel")
        val manual = model.substringAfter("fun playTrailer()").substringBefore("internal suspend fun preshowTrailer")
        assertTrue("catalogueTrailerId(" in manual)
        assertTrue("canPublishPlaybackResolve(resolveLease)" in manual)
        assertTrue("allowsAutomaticTrailers" !in manual && "saving" !in manual)
    }

    @Test fun failedTrailersNeverInvokeTheFeatureSourceLadder() {
        val ladder = source("player/PlayerScreen").substringAfter("var sourceFailureDispatched by")
            .substringBefore("sourceOptions.observations?.failed(")
        assertTrue("a failed clip must not play the movie", "currentPlayable.isTrailer" in ladder)
    }

    @Test fun trailerOnlyWatchdogsUsePictureAndAudioEvidenceWithoutRoutingFilmPlayback() {
        val media3 = source("player/ExoPlayerEngine")
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        for (host in listOf(media3, mpv)) {
            assertTrue("isTrailer" in host && "TrailerPictureProgress(" in host)
        }
        assertTrue("renderedOutputBufferCount" in media3 && "videoDecoderCounters" in media3)
        assertTrue("audio-pts" in mpv && "PROP_TIME_POS" in mpv)
    }

    @Test fun ambientPlaybackHonoursDwellMuteAndLifecycleWithoutChangingManualPlayback() {
        val ambient = source("ui/tv/TvHeroAmbientTrailer")
        val afterDwell = ambient.substringAfter("resolveAfterDwell(options.delay", "")
        val dwell = source("trailer/PreviewPresentation").substringAfter("fun <T> resolveAfterDwell(")
        assertTrue("delay(dwell.millis)" in dwell.substringBefore("val id = lookup()"))
        assertTrue("autoplayTrailerId(" in afterDwell.substringBefore("TrailerCoordinator.trailerPlayable("))
        assertTrue("autoplay = true" in afterDwell)
        assertTrue("volume = 0f" in ambient)
        assertTrue("player.volume" in ambient && "sound" in ambient)
        assertTrue("player.release()" in ambient.substringAfter("onDispose {"))
        assertTrue("setHandleAudioBecomingNoisy(true)" in ambient)
        val manual = source("ui/viewmodel/DetailViewModel")
        assertTrue("detail.trailerYouTubeId" in manual && "autoplayTrailerId(" !in manual)
    }
}
