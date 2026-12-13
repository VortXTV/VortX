package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class SubtitleAppearanceWiringTest {
    private fun read(relative: String): String =
        listOf(File("src"), File("app/src"), File("android/app/src")).first { it.isDirectory }
            .resolve(relative).readText()
    private fun main(file: String) = read("main/kotlin/com/vortx/android/$file.kt")

    @Test fun phoneAndTvUseTheSameLivePreviewAndActions() {
        for (name in listOf("ui/screens/PlaybackSettingsScreen", "ui/tv/TvSettingsScreen")) {
            val source = main(name)
            assertTrue(name, "SubtitlePreview(" in source && "rememberCaptionSettings(" in source)
            assertTrue(name, "remember(captions.viewer)" in source)
            assertTrue(name, "captionGroups(" in source && "savedCaptionActions(" in source)
        }
    }

    @Test fun settingsReachBothNativeViewsAndFullRenderer() {
        val exo = main("player/ExoPlayerEngine")
        assertTrue("Media3 native and external", "listOfNotNull(playerView?.subtitleView, ownedSubtitleView)" in exo &&
            "setBottomPaddingFraction(" in exo && "style.adjustments.bold" in exo)
        val full = read("full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt")
        assertTrue("Full mount and live", full.split("SubtitleStyle.current(appContext).mpvOptions()").size == 3)
        val style = main("player/PlayerSettings")
        assertTrue("Full position, text and box", listOf("sub-pos", "sub-bold", "sub-border-style").all { it in style })
    }

    @Test fun playerControlsApplyWithoutChangingSelection() {
        val screen = main("player/PlayerScreen")
        assertTrue("save, clear and apply admitted by the original player",
            "rememberCaptionSettings().forPlayer(::admitCaptionAction)" in screen &&
                "engineHolder.get() === engine && action()" in screen.substringAfter("fun admitCaptionAction(").substringBefore("val captionSettings") &&
                "captionSettings = captionSettings," in screen)
        val change = screen.substringAfter("onChangeSubtitleStyle = { next ->").substringBefore("audioDelayAvailable =")
        assertTrue("style-only change", "SubtitleStyle.save(context, next)" in change &&
            "engine.applySubtitleStyle()" in change && "setSubtitleTrack(" !in change && "selectSubtitle(" !in change)
        val chrome = main("player/PlayerChrome")
        assertTrue("same controls", "captionGroups(" in chrome && "savedCaptionActions(" in chrome)
    }

    @Test fun localExtrasStayOutsideTransfersAndFollowConfirmedDeletion() {
        assertTrue("delete after acknowledgement", main("profile/ProfileStore")
            .substringAfter("nativeGateway).remove(profile.id)").contains("forgetCaptionLooks("))
        for ((file, count) in listOf("backup_rules" to 1, "data_extraction_rules" to 2)) {
            assertTrue(file, read("main/res/xml/$file.xml").split("vortx_caption_looks.xml").size == count + 1)
        }
    }
}
