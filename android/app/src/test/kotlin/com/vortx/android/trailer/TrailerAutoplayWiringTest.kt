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
