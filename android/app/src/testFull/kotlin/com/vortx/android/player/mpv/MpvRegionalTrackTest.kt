package com.vortx.android.player.mpv

import com.vortx.android.model.TrackPreferences
import com.vortx.android.player.TrackSelector
import org.junit.Assert.*
import org.junit.Test

class MpvRegionalTrackTest {
    @Test fun ignoresAmbiguousAndInvalidSelectorsWithoutReindexingOtherStreams() {
        val tracks = requireNotNull(parseMpvTrackSnapshot("""[
            {"type":"audio","id":1,"lang":"pt-BR"},
            {"type":"audio","id":1,"lang":"en"},
            {"type":"sub","id":1,"lang":"pt-PT"},
            {"type":"sub","id":2.2,"lang":"pt-BR"},
            {"type":"sub","id":"3","lang":"pt-BR"},
            {"type":"sub","id":0,"lang":"pt-BR"},
            {"type":"sub","id":11,"lang":"pob"},
            {"type":"audio","id":37,"lang":"pt-BR","original":true}
        ]"""))
        assertEquals(listOf(37), tracks.audio.map { it.id })
        assertEquals(true, tracks.audio.single().disposition.original)
        assertEquals(listOf(1, 11), tracks.subtitles.map { it.id })
        val selected = TrackSelector.select(tracks.audio, tracks.subtitles, TrackPreferences(
            listOf("pt-BR"), listOf("pt-BR"), TrackPreferences.ForcedPolicy.ALWAYS, emptyList()))
        assertEquals(37, selected.audioId)
        assertEquals(11, selected.subtitleId)
    }
}
