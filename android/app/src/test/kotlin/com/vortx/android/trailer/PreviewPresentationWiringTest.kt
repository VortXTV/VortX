package com.vortx.android.trailer

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PreviewPresentationWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun expansionIsASeparateExplicitActionAndKeepsTheCurrentPlayer() {
        val surface = source("ui/tv/TvHeroAmbientTrailer")
        val hero = source("ui/tv/TvAmbientHero")
        val phone = source("ui/screens/HomeScreen")
        for (screen in listOf(phone, hero)) assertTrue(screen.contains("ExpandPreview("))
        assertTrue("PreviewTarget.BACKDROP" in surface && "PreviewTarget.EXPANDED" in surface)
        assertTrue("PlayerView.switchTargetView(player, inline" in surface)
        assertTrue("PlayerView.switchTargetView(player, full" in surface)
        assertFalse("seekTo(" in surface)
        assertTrue("previewFrame(" in surface && "onVideoSizeChanged" in surface)
    }

    @Test fun onlyHomeAndDiscoverFadeTheirPage() {
        for (screen in listOf("ui/screens/HomeScreen", "ui/tv/TvHomeScreen", "ui/tv/TvDiscoverScreen")) {
            assertTrue(screen, "fadesPage = true" in source(screen))
        }
        for (screen in listOf("ui/tv/TvLibraryScreen", "ui/tv/TvDetailScreen", "ui/screens/DetailScreen", "ui/tv/TvAmbientHero")) {
            assertFalse(screen, "fadesPage = true" in source(screen))
        }
        assertTrue("fadesPage: Boolean = false" in source("ui/tv/TvAmbientHero"))
        assertTrue("PreviewExpansion(player, chrome.fadesPage)" in source("ui/tv/TvHeroAmbientTrailer"))
    }

    @Test fun optionsDriveTheSharedPipelineAndMissingFocusRetiresIt() {
        val screen = source("ui/screens/PlaybackSettingsScreen")
        val hero = source("ui/tv/TvAmbientHero")
        for (key in listOf("delay", "framing", "focal")) {
            assertTrue(key, "autoplay.$key" in screen && "autoplay.$key" in hero)
        }
        val home = source("ui/tv/TvHomeScreen")
        assertTrue("heroFocus == focusState.focused" in home)
        for (name in listOf("TvHomeScreen", "TvLibraryScreen", "TvDiscoverScreen")) {
            assertTrue(name, "previewFocus" in source("ui/tv/$name"))
        }
        val surface = source("ui/tv/TvHeroAmbientTrailer")
        assertTrue("resolveAfterDwell(" in surface)
        assertTrue("PlaybackOwnerEpoch.isCurrent" in hero)
        assertTrue("player.pause()" in surface && "player.release()" in surface)
    }

    @Test fun deviceRenderingChoicesStayOnThisDeviceAcrossCloudRestoresAndDirectTransfers() {
        val filename = "vortx_browsing_effects"
        assertTrue(filename in source("ui/prefs/VisualEffects"))
        for ((rule, count) in listOf("backup_rules" to 1, "data_extraction_rules" to 2)) {
            val xml = File("src/main/res/xml/$rule.xml").readText()
            val exclusion = """<exclude domain="sharedpref" path="$filename.xml" />"""
            assertEquals(rule, count, xml.windowed(exclusion.length).count { it == exclusion })
        }
    }

    @Test fun lifecycleLossAndWindowLossStopPlaybackEvenWithoutAnotherFrame() {
        val surface = source("ui/tv/TvHeroAmbientTrailer")
        assertTrue("Lifecycle.Event.ON_PAUSE) stop()" in surface)
        assertTrue("OnWindowFocusChangeListener { if (!it) stop() }" in surface)
        assertTrue("val tree = host.viewTreeObserver" in surface)
        assertTrue("if (tree.isAlive) tree.removeOnWindowFocusChangeListener" in surface)
        assertTrue("expansion.retire()" in surface)
        assertTrue("C.TRACK_TYPE_VIDEO" in surface)
    }

    @Test fun explicitPreloadedCoversKeepTheirOriginalRequestDimensions() {
        assertTrue("maxDecodePx = PICKER_ARTWORK_DECODE_PX" in source("ui/profilepicker/ProfilePickerPresentation"))
        assertTrue("maxDecodePx = 1_280" in source("player/PlayerStartupCover"))
        val artwork = source("ui/components/ArtworkFallback")
        assertTrue("if (maxDecodePx == null) LocalVisualEffects.current else null" in artwork)
        val tv = source("ui/tv/TvComponents").substringAfter("fun TvBackdrop(")
        assertTrue("effects.hdArtworkOnly && effects.artworkLimitPx == null" in tv)
    }

    @Test fun bothSettingsHostsAndActualCoilRequestsUseTheBudget() {
        for (name in listOf("screens/AppearanceScreen", "tv/TvSettingsScreen")) {
            assertTrue(name, "BrowsingEffectsSettings(" in source("ui/$name"))
        }
        val art = source("ui/components/ArtworkFallback")
        assertTrue("artworkDecodeSize(" in art && "size(" in art && "Scale.FIT" in art)
        assertTrue("remember(" in art)
        assertTrue("Intent.ACTION_BATTERY_CHANGED" in source("ui/prefs/VisualEffects"))
    }
}
