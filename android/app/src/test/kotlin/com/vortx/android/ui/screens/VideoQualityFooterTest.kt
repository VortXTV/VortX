package com.vortx.android.ui.screens

import com.vortx.android.BuildConfig
import com.vortx.android.model.VideoUpscaling
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class VideoQualityFooterTest {
    @Test
    fun `the footer says Anime4K runs where the build offers it`() {
        val withAnime4K = videoQualityFooter(VideoUpscaling.entries.toList())

        assertTrue(withAnime4K.contains("Anime4K"))
        assertFalse(withAnime4K.contains("not implemented"))
    }

    @Test
    fun `the footer never mentions Anime4K where the build has no libmpv`() {
        val withoutAnime4K = videoQualityFooter(VideoUpscaling.entries.filterNot { it == VideoUpscaling.ANIME4K })

        assertFalse(withoutAnime4K.contains("Anime4K"))
    }

    @Test
    fun `the footer names the player without naming an engine`() {
        val withAnime4K = videoQualityFooter(VideoUpscaling.entries.toList())
        val withoutAnime4K = videoQualityFooter(VideoUpscaling.entries.filterNot { it == VideoUpscaling.ANIME4K })

        for (footer in listOf(withAnime4K, withoutAnime4K)) {
            assertFalse(footer.contains("libmpv", ignoreCase = true))
            assertFalse(footer.contains("mpv", ignoreCase = true))
            assertTrue(footer.contains("VortX Player"))
        }
    }

    @Test
    fun `this build's footer matches the presets it offers`() {
        val footer = videoQualityFooter()

        assertFalse(footer.contains("not implemented"))
        assertTrue(footer.contains("Anime4K") == (BuildConfig.FLAVOR == "full"))
    }

    @Test
    fun `the playback settings screen shows the derived footer`() {
        val screen = listOf(
            File("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt"),
            File("app/src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt"),
            File("android/app/src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt"),
        ).firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate PlaybackSettingsScreen.kt from ${File(".").absolutePath}")

        assertTrue(screen.contains("footer = videoQualityFooter(),"))
        assertFalse(screen.contains("not implemented"))
    }
}
