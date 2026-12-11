package com.vortx.android.ui.screens

import com.vortx.android.BuildConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class AudioSettingsFooterTest {
    private val engineNames = listOf("libmpv", "mpv", "ExoPlayer", "AVPlayer", "KSPlayer", "AetherEngine")

    private fun assertNamesNoEngine(copy: String) {
        for (name in engineNames) {
            assertFalse("\"$copy\" names $name", copy.contains(name, ignoreCase = true))
        }
    }

    @Test
    fun `the audio output footer names VortX Player and says when it applies`() {
        val footer = audioOutputFooter(vortxPlayerBundled = true)

        assertNamesNoEngine(footer)
        assertTrue(footer.contains("VortX Player"))
        assertTrue(footer.contains("TV or receiver"))
        assertTrue(footer.contains("no effect"))
    }

    @Test
    fun `the audio output footer says it has no effect in an edition without VortX Player`() {
        val footer = audioOutputFooter(vortxPlayerBundled = false)

        assertNamesNoEngine(footer)
        assertTrue(footer.contains("does not include VortX Player"))
        assertTrue(footer.contains("no effect here"))
    }

    @Test
    fun `the loudness footer says what it does and names VortX Player`() {
        for (bundled in listOf(true, false)) {
            val footer = loudnessNormalizationFooter(vortxPlayerBundled = bundled)

            assertNamesNoEngine(footer)
            assertTrue(footer.startsWith("Evens out volume"))
            assertTrue(footer.contains("VortX Player"))
            assertEquals(!bundled, footer.contains("no effect here"))
        }
    }

    @Test
    fun `this build's footers match whether it bundles VortX Player`() {
        val bundled = BuildConfig.FLAVOR == "full"

        assertEquals(audioOutputFooter(vortxPlayerBundled = bundled), audioOutputFooter())
        assertEquals(loudnessNormalizationFooter(vortxPlayerBundled = bundled), loudnessNormalizationFooter())
    }

    @Test
    fun `phone and TV settings show the shared footers`() {
        val playback = source("ui/screens/PlaybackSettingsScreen.kt")
        val tv = source("ui/tv/TvSettingsScreen.kt")

        assertTrue(playback.contains("footer = audioOutputFooter(),"))
        assertTrue(playback.contains("footer = loudnessNormalizationFooter(),"))
        assertTrue(tv.contains("detail = loudnessNormalizationFooter(),"))
    }

    @Test
    fun `no settings screen string names a player engine`() {
        val settingsFiles = listOf("ui/screens", "ui/tv")
            .flatMap { dir -> sourceDir(dir).listFiles().orEmpty().toList() }
            .filter { it.isFile && it.name.endsWith(".kt") && it.name.contains("Settings") }
        assertTrue(settingsFiles.any { it.name == "PlaybackSettingsScreen.kt" })
        assertTrue(settingsFiles.any { it.name == "TvSettingsScreen.kt" })

        val literal = Regex("\"(?:[^\"\\\\\\n]|\\\\.)*\"")
        val offenders = settingsFiles.flatMap { file ->
            file.readLines().withIndex()
                .filterNot { (_, line) -> line.trimStart().let { it.startsWith("//") || it.startsWith("*") || it.startsWith("/*") } }
                .flatMap { (index, line) ->
                    literal.findAll(line.substringBefore(" // ")).map { it.value }
                        .filter { text -> engineNames.any { text.contains(it, ignoreCase = true) } }
                        .map { "${file.name}:${index + 1} $it" }
                }
        }

        assertEquals(emptyList<String>(), offenders)
    }

    private fun sourceDir(relative: String): File = listOf(
        File("src/main/kotlin/com/vortx/android/$relative"),
        File("app/src/main/kotlin/com/vortx/android/$relative"),
        File("android/app/src/main/kotlin/com/vortx/android/$relative"),
    ).firstOrNull(File::exists)
        ?: error("Could not locate $relative from ${File(".").absolutePath}")

    private fun source(relative: String): String = sourceDir(relative).readText()
}
