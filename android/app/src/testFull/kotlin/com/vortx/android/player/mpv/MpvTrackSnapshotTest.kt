package com.vortx.android.player.mpv

import org.junit.Assert.*
import org.junit.Test

class MpvTrackSnapshotTest {
    @Test fun `invalid reads remain unknown rather than publishing empty tracks`() {
        for (json in listOf(null, "", "null", "{}", "[", "[null]", "[1]")) {
            assertNull("Unexpected authoritative snapshot for $json", parseMpvTrackSnapshot(json))
        }
        assertEquals(MpvTrackSnapshot(emptyList(), emptyList()), parseMpvTrackSnapshot("[]"))
    }

    @Test fun `malformed trailing entry never publishes a partial snapshot`() {
        assertNull(parseMpvTrackSnapshot("""[{"id":1,"type":"audio"},null]"""))
    }

    @Test fun `track metadata and forced subtitle disposition are retained`() {
        val result = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"video"},
          {"id":2,"type":"audio","lang":"eng","selected":true,"demux-channel-count":6},
          {"id":3,"type":"sub","title":"Signs","forced":true}
        ]"""))
        assertEquals(1, result.audio.size)
        assertEquals("eng", result.audio.single().title)
        assertEquals(6, result.audio.single().channels)
        assertTrue(result.audio.single().selected)
        assertEquals("Signs", result.subtitles.single().title)
        assertTrue(result.subtitles.single().forced)
    }
}

class MpvPrimarySubtitleVisibilityTest {
    // Writing `sid` mid-play makes mpv run a demuxer refresh-seek that discards the forward cache. Off and
    // turning the held track back on must be visibility-only writes.
    @Test fun `Off writes sub-visibility and never sid`() {
        assertEquals(listOf("sub-visibility" to "no"), mpvPrimarySubtitleWrites(currentSid = 3, track = null, visible = false))
    }

    @Test fun `On of the held track writes sub-visibility and never sid`() {
        assertEquals(listOf("sub-visibility" to "yes"), mpvPrimarySubtitleWrites(currentSid = 3, track = 3, visible = true))
    }

    @Test fun `a different embedded track is the only sid write`() {
        assertEquals(listOf("sid" to "5", "sub-visibility" to "yes"),
            mpvPrimarySubtitleWrites(currentSid = 3, track = 5, visible = true))
        assertEquals(listOf("sid" to "5", "sub-visibility" to "no"),
            mpvPrimarySubtitleWrites(currentSid = null, track = 5, visible = false))
    }

    @Test fun `a hidden primary is presented as Off while the secondary keeps its mark`() {
        val snapshot = MpvTrackSnapshot(emptyList(), listOf(
            com.vortx.android.player.PlayerTrack(1, "English", "eng", selected = true),
            com.vortx.android.player.PlayerTrack(2, "French", "fre", selected = true)))
        val hidden = snapshot.presentingPrimarySubtitle(primarySid = 1, visible = false)
        assertFalse(hidden.subtitles.first { it.id == 1 }.selected)
        assertTrue(hidden.subtitles.first { it.id == 2 }.selected)
        assertEquals(snapshot, snapshot.presentingPrimarySubtitle(primarySid = 1, visible = true))
    }
}
