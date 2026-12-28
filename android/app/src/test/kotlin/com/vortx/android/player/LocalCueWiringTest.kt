package com.vortx.android.player

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.*
import org.junit.Test

class LocalCueWiringTest {
    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/player/$name.kt").readText()

    @Test fun displayOnlyEvidenceNeverReopensAutomaticSelection() {
        val first = PlayerTrack(1, "First", selected = true)
        val phase = TrackSelectionPhases().observing(emptyList(), listOf(first))
            .apply(AutomaticTrackDefaults(false, true))
        val enriched = first.copy(inspection = SubtitleInspection.of("ass", external = false))
        assertSame(phase, phase.observing(emptyList(), listOf(enriched)))
    }

    @Test fun localGrantsAndCurrentSelectionFenceEveryPickerAction() {
        val screen = source("PlayerScreen")
        val chrome = source("PlayerChrome")
        assertTrue("uri.isLocalCueDocument()" in screen)
        assertTrue("ViewerSubtitleFile.loadLocal(bytes" in screen)
        assertTrue("subtitleTiming.isActive(it.subtitleKey)" in chrome)
        assertTrue("captionSettings.personal" in chrome)
        assertTrue("ControlSheet.CUE_PREVIEW" in chrome)
        assertTrue("SubtitleInspection.of(" in source("ExoPlayerEngine"))
        val panel = source("CuePreviewSheet")
        assertTrue("Intent.EXTRA_LOCAL_ONLY" in panel && "requireDocumentPicker(context)" in panel)
        assertTrue("SeasonCaptionBudget.local(" in panel && "uri.isLocalCueDocument()" in panel)
        assertTrue("owner.admit" in panel && "sheet.page === opening" in panel)
        assertTrue("Key.DirectionLeft" in panel && "Key.DirectionRight" in panel)
        assertTrue("tvOverlayFocusTrapModifier" in panel && "LiveRegionMode.Polite" in panel)
        assertTrue("R.string.cue_wave_silent" in panel)
        for (blocked in listOf("MediaExtractor", "MediaCodec", "MediaPlayer", "takePersistableUriPermission",
            "openConnection(", "originalCues(", "readingText(", "seekTo(", "userPause(")) assertFalse(blocked, blocked in panel)
    }

    @Test fun bothCataloguesCoverTheSameControlsAndArguments() {
        fun strings(folder: String): Map<String, List<String>> {
            val file = File("src/main/res/$folder/strings_cue_preview.xml")
            val tags = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).getElementsByTagName("string")
            return (0 until tags.length).associate {
                val element = tags.item(it) as org.w3c.dom.Element
                assertTrue(element.textContent.isNotBlank())
                element.getAttribute("name") to Regex("%[1-9]\\$[a-z]").findAll(element.textContent).map { it.value }.sorted().toList()
            }
        }
        val english = strings("values")
        assertEquals(english, strings("values-ru"))
        val used = Regex("R.string.(cue_[a-z_]+)").findAll(source("CuePreviewSheet") + source("PlayerChrome"))
            .map { it.groupValues[1] }.toSet()
        assertEquals(used, english.keys)
    }
}
