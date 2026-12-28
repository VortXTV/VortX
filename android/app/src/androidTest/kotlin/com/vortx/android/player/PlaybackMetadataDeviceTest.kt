package com.vortx.android.player

import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.model.StreamSource
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.sources.SourceCodecFacet
import com.vortx.android.sources.SourceRangeFacet
import com.vortx.android.sources.sourceQuickFilterFacts
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

/** Run these parsers on Android. A literal closing brace accepted on the host can fail on ART. */
@RunWith(AndroidJUnit4::class)
class PlaybackMetadataDeviceTest {
    @Test fun providerPlaceholdersDoNotBecomeReportedFormats() {
        val source = StreamSource(id = "episode", addon = "Provider",
            title = "{HDR10 {HEVC}} SDR AV1", isTorrent = false)
        val facts = sourceQuickFilterFacts(source)
        assertEquals(setOf(SourceRangeFacet.SDR), facts.ranges)
        assertEquals(setOf(SourceCodecFacet.AV1), facts.codecs)
    }

    @Test fun viewerSubtitleCanReadAStyledSamiTrack() {
        val file = """
            <SAMI><HEAD><STYLE TYPE="text/css">
            .ENCC { Name: English; lang: en-US; SAMIType: CC; }
            </STYLE></HEAD><BODY>
            <SYNC Start=100><P Class=ENCC>Welcome
            <SYNC Start=800><P Class=ENCC>&nbsp;
            </BODY></SAMI>
        """.trimIndent()
        val result = ViewerSubtitleFile.load(file.toByteArray(), "episode.smi") as ViewerSubtitleFile.Result.Loaded
        assertEquals(ViewerSubtitleFile.Format.SAMI, result.format)
        val cue = result.cues.single()
        assertEquals("Welcome", cue.text)
    }
}
