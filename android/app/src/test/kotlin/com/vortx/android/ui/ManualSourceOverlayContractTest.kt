package com.vortx.android.ui

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class ManualSourceOverlayContractTest {
    private fun overlay(): String {
        val path = "src/main/kotlin/com/vortx/android/ui/VortXApp.kt"
        val source = listOf(File(path), File("app/$path"), File("android/app/$path"))
            .first(File::isFile).readText()
        assertTrue(source.contains("internal fun ManualSourcePickOverlay("))
        return source.substringAfter("internal fun ManualSourcePickOverlay(")
    }

    @Test fun `failed-source controls take visible focus and restore it after resolution`() {
        val source = overlay()
        assertTrue(source.contains("LaunchedEffect(sources.firstOrNull()?.id, resolving)"))
        assertTrue(source.indexOf("withFrameNanos") < source.indexOf("firstSourceFocus.requestFocus()"))
        assertTrue(source.contains("else closeFocus.requestFocus()"))
        assertTrue(source.contains("manualSourceControlFocus(if (source.id == sources.firstOrNull()?.id) firstSourceFocus else null)"))
        assertTrue(source.contains(".onFocusChanged { focused = it.isFocused }"))
    }

    @Test fun bothHostsKeepTheChooserBoundToThePlayingOwner() {
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val relative = "src/main/kotlin/com/vortx/android/$path"
            val app = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
                .first(File::isFile).readText()
            val chooser = app.substringAfter("ManualSourcePickOverlay(").substringBefore("onClose = ")
            assertTrue(path, chooser.contains("manualSourceOptions()"))
            assertTrue(path, chooser.contains("if (ownsReplacement())"))
            assertTrue(path, chooser.contains(".play(it)"))
            assertTrue(path, app.contains("playing === playable"))
            assertTrue(path, app.contains("repo.continueWatchingOwner() == historyOwnerToken"))
            val idle = app.substringAfter("= retryPlayback) {").substringAfter("Playback.Idle ->")
                .substringBefore("else -> Unit")
            assertTrue(path, idle.contains(".playback.value === Playback.Idle"))
            assertTrue(path, idle.contains("ownsReplacement()"))
            assertTrue(path, idle.contains("manualSourcePick = "))
        }
    }

    @Test fun `cancel loading stays clickable while source actions are disabled`() {
        val source = overlay()
        assertTrue(source.contains(".clickable(enabled = !resolving, onClick = onRefind)"))
        assertTrue(source.contains(".clickable(onClick = onClose)"))
        assertTrue(!source.contains(".clickable(enabled = !resolving, onClick = onClose)"))
    }
}
