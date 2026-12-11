package com.vortx.android.ui

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.ui.components.sourceAuthoredText
import com.vortx.android.ui.components.sourceRowSpokenLabel
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SourcePresentationTest {
    @Test fun `authored formatting and unicode are retained`() {
        val name = "📺 Provider\n4K"
        val description = "  🎬 release.mkv\n\n🇫🇷 Français • 🇬🇧 English\n💾 12 GB  "
        assertEquals("$name\n$description", sourceAuthoredText(name, description))
    }

    @Test fun `description fallback already used as title is not repeated`() {
        assertEquals("file.mkv", sourceAuthoredText("file.mkv", "file.mkv"))
        assertEquals("name", sourceAuthoredText("name", null))
        assertEquals("name", sourceAuthoredText("name", " \n"))
        assertEquals("description", sourceAuthoredText("", "description"))
    }

    @Test fun `a source row label names the add-on, keeps its own text and spells the formats out`() {
        val source = StreamSource(
            id = "label",
            addon = "Harborline",
            title = "Harborline 4K",
            description = "Saltwater.Meridian.2026.2160p.WEB-DL.DV.HDR10P.DDP5.1.Atmos.HEVC-GRP\n💾 18.4 GB 👤 212",
            infoHash = "0".repeat(40),
            isTorrent = true,
        )
        val facts = StreamRanking.rowFacts(source, SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en")))
        val label = sourceRowSpokenLabel(
            source.addon,
            sourceAuthoredText(source.title, source.description),
            StreamRanking.spokenRowFacts(facts),
        )

        assertTrue(label, label.startsWith("Harborline source, Harborline 4K\nSaltwater.Meridian.2026"))
        assertTrue(label, label.contains("4K, Dolby Vision, HDR10 plus, Dolby Atmos 5.1, WEB, HEVC"))
        assertTrue(label, label.contains("18.4 gigabytes, 212 seeders"))
        assertFalse(label, label.contains(", DV,"))
        assertEquals("Harborline source, Harborline 4K", sourceRowSpokenLabel("Harborline", "Harborline 4K", null))
        assertEquals("Harborline source", sourceRowSpokenLabel("Harborline", " ", ""))
    }

    @Test fun `phone and TV main source lists keep the authored description wired`() {
        fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first(File::isFile).readText()
        val prefix = "src/main/kotlin/com/vortx/android/ui/"
        assertTrue(read(prefix + "screens/DetailScreen.kt").contains("description = source.description"))
        assertTrue(read(prefix + "components/SourceRow.kt").contains("sourceAuthoredText(title, description)"))
        assertTrue(read(prefix + "tv/TvSourcePresentationPolicy.kt").contains("sourceAuthoredText(source.title, source.description)"))
        assertTrue(read(prefix + "tv/TvSourceList.kt").contains("tvSourceReleaseText(source, compact)"))
    }
}
