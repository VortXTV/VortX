package com.vortx.android.ui

import com.vortx.android.ui.components.sourceAuthoredText
import com.vortx.android.ui.components.sourceRowSpokenLabel
import org.junit.Assert.assertEquals
import org.junit.Test

class AddonDisplaySourceTest {
    @Test fun authoredLinesAndSpeechUseTheSameHumanLabels() {
        val title = "R&amp;amp;D &#x1F4FA;"
        val description = "One &amp; Two\r\n👤 999\nA&#39;s"
        val shown = sourceAuthoredText(title, description)
        assertEquals("R&D 📺\nOne & Two\n👤 999\nA's", shown)
        assertEquals("Salt & Sea source, R&D 📺\nOne & Two\n \nA's, 4K, 21 seeders",
            sourceRowSpokenLabel("Salt &amp; Sea", shown, "4K, 21 seeders"))
        assertEquals("R&amp;amp;D &#x1F4FA;", title)
    }

    @Test fun cleanedDuplicatesAreNotRepeatedAndSpeechOmitsUntrustedSeederCounts() {
        assertEquals("Tea & Cake", sourceAuthoredText("Tea &amp; Cake", "Tea &#38; Cake"))
        val line = sourceAuthoredText("الموسم &#50; 👤 999", null)
        assertEquals("عين source, الموسم 2, 17 seeders", sourceRowSpokenLabel("عين", line, "17 seeders"))
    }
}
