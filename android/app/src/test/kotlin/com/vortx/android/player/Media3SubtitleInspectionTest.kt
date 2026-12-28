package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.TrackGroup
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import org.junit.Assert.*
import org.junit.Test

class Media3SubtitleInspectionTest {
    @Test
    @UnstableApi
    fun media3MappedInventoryKeepsSidecarsSeparateAndExcludesBlockedFormats() {
        fun group(id: String, mime: String, support: Int, selected: Boolean): Tracks.Group {
            val format = Format.Builder().setId(id).setSampleMimeType(mime).setLanguage("pt-BR")
                .setCodecs(if (mime == "application/x-media3-cues") "application/pgs" else null).build()
            return Tracks.Group(TrackGroup(format), false, intArrayOf(support), booleanArrayOf(selected))
        }
        val mapped = mapMedia3Tracks(Tracks(listOf(
            group("first", "application/x-media3-cues", C.FORMAT_HANDLED, true),
            group("vortx-sidecar:second", "text/vtt", C.FORMAT_HANDLED, false),
            group("blocked", "application/x-subrip", C.FORMAT_UNSUPPORTED_DRM, false),
        )), false)
        assertTrue(mapped.unsupportedSubs)
        assertEquals(2, mapped.subs.size)
        assertEquals(true, mapped.subs.single { it.selected }.inspection?.bitmap)
        assertEquals(false, mapped.subs.last().inspection?.embedded)
        assertEquals("WebVTT", mapped.subs.last().inspection?.codec)
    }
}
