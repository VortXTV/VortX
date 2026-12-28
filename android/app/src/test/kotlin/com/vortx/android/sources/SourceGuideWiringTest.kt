package com.vortx.android.sources

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class SourceGuideWiringTest {
    private fun source(name: String) = listOf("", "app/", "android/app/")
        .map { File("${it}src/main/kotlin/com/vortx/android/$name.kt") }.first(File::isFile).readText()

    @Test fun sourceExplanationsAreAnOptInDisplayPreference() {
        val store = source("sources/SourcePreferences")
        assertTrue(store.contains("prefs.getBoolean(SHOW_EXPLANATIONS_KEY, false)"))
        assertTrue(store.contains("putBoolean(SHOW_EXPLANATIONS_KEY, value)"))
        assertTrue(source("backup/SettingsBackup").contains("\"vortx.streams.showSourceExplanations\""))
        val settings = source("ui/screens/SourcesSettingsScreen")
        assertTrue(settings.contains("checked = ui.showSourceExplanations"))
        assertTrue(settings.contains("mutate { showSourceExplanations = value }"))
        val guide = source("ui/components/SourceGuidePresentation")
        assertTrue(guide.contains("if (!showExplanations) return \"\""))
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvSourceList", "player/PlayerChrome")) {
            assertTrue(path, source(path).contains("if (guide.showExplanations)"))
        }
    }

    @Test fun detailAndPlayerUseTheSameGuideOnBothFormFactors() {
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvSourceList", "player/PlayerChrome")) {
            val screen = source(path)
            assertTrue(path, screen.contains("rememberSourceGuide("))
            assertTrue(path, screen.contains("guide.explain("))
            assertTrue(path, screen.contains("guide.compatibleOnly"))
        }
    }

    @Test fun fallbackRetainsTheCurrentMenuAndOwnerGuards() {
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val overlay = source(host).substringAfter("ManualSourcePickOverlay(").substringBefore("onClose = ")
            assertTrue(host, overlay.contains("menu = playerSourceOptions"))
            assertTrue(host, overlay.contains("if (ownsReplacement())"))
        }
        val screen = source("ui/VortXApp").substringAfter("internal fun ManualSourcePickOverlay(")
        assertTrue(screen.contains("guide.explain("))
        assertTrue(screen.contains("guide.accepts("))
    }

    @Test fun confirmedAndFailedReceiptsRespectTheMountAndTerminalFences() {
        val detail = source("ui/viewmodel/DetailViewModel")
        val confirm = detail.substringAfter("fun confirmPresentedSource(").substringBefore("fun recordBingeDimensions(")
        val gate = confirm.indexOf("if (!presentation.confirms(video, progressOwner)) return")
        assertTrue(gate >= 0 && confirm.indexOf("sourceObservations.started(") > gate)
        assertTrue(detail.contains("sourcePresentation?.failedRow(video)"))
        val attempt = detail.substringAfter("val nextPlayback = result.fold(")
        val published = attempt.indexOf("if (!publishPlaybackResolve(resolveLease, nextPlayback, chosen)) return@launch")
        assertTrue(published >= 0 && attempt.indexOf("sourceObservations.openFailed(") > published)
        val player = source("player/PlayerScreen").substringAfter("var sourceFailureDispatched by")
            .substringBefore("sourceFailureDispatched = true")
        val terminal = player.indexOf("sourceTerminalFence.suppress(")
        val failed = player.indexOf("sourceOptions.observations?.failed(")
        assertTrue(terminal >= 0 && failed > terminal && failed < player.indexOf("val dispatch = currentOnSourceFailed"))
    }
}
