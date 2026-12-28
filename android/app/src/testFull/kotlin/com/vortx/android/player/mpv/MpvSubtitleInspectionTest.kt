package com.vortx.android.player.mpv

import org.junit.Assert.*
import org.junit.Test

class MpvSubtitleInspectionTest {
    @Test fun inventoryCarriesOnlyExplicitCaptionEvidenceThroughHiddenAndDualSelections() {
        val tracks = requireNotNull(parseMpvTrackSnapshot("""[
            {"id":1,"type":"audio","codec":"ass","external":false},
            {"id":1,"type":"sub","codec":"hdmv_pgs_subtitle","lang":"und","selected":true,"external":false},
            {"id":2,"type":"sub","codec":"ass","selected":true,"external":true},
            {"id":3,"type":"sub","title":"English","codec":"private/value","external":"false"}
        ]"""))
        assertNull(tracks.audio.single().inspection)
        val (primary, second, unknown) = tracks.subtitles
        assertEquals(true, primary.inspection?.bitmap)
        assertEquals(true, primary.inspection?.embedded)
        assertEquals(false, second.inspection?.bitmap)
        assertEquals(false, second.inspection?.embedded)
        assertNull(unknown.inspection?.embedded)
        assertNull(unknown.inspection?.codec)
        val hidden = tracks.presentingPrimarySubtitle(1, false)
        assertEquals(2, hidden.subtitles.single { it.selected }.id)
        assertEquals(primary.inspection, hidden.subtitles.first().inspection)
    }
}
