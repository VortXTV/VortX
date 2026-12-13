package com.vortx.android.player.extras

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class PlayerHandoffResultTest {
    private fun returned(ok: Boolean = true, knownDurationMs: Long = 0L, extras: Map<String, Any> = emptyMap()) =
        PlayerHandoff.returnedPositionMs(ok, extras::get, knownDurationMs)

    @Test fun `MX Player and Just Player report Int milliseconds`() {
        assertEquals(1_834_000L, returned(extras = mapOf("position" to 1_834_000, "duration" to 3_000_000)))
    }

    @Test fun `VLC reports its own Long keys`() {
        assertEquals(754_000L, returned(extras = mapOf("extra_position" to 754_000L, "extra_duration" to 3_000_000L)))
    }

    @Test fun `finished playback lands on the end`() {
        assertEquals(3_000_000L, returned(extras = mapOf("end_by" to "playback_completion", "position" to 12_000, "duration" to 3_000_000)))
        assertEquals(2_400_000L, returned(knownDurationMs = 2_400_000L, extras = mapOf("end_by" to "playback_completion")))
    }

    @Test fun `a position past the duration is clamped and the player's own duration wins`() {
        assertEquals(3_000_000L, returned(knownDurationMs = 1_000L, extras = mapOf("position" to 3_500_000, "duration" to 3_000_000)))
        assertEquals(2_000_000L, returned(knownDurationMs = 2_000_000L, extras = mapOf("position" to 2_500_000)))
    }

    @Test fun `nothing usable saves nothing`() {
        assertNull(returned(ok = false, extras = mapOf("position" to 900_000)))
        assertNull(returned(extras = mapOf("position" to 3_000)))
        assertNull(returned(extras = mapOf("position" to "900000")))
        assertNull(returned())
        assertNull(returned(extras = mapOf("end_by" to "playback_completion")))
    }

    @Test fun `the start is whole milliseconds only once it matters`() {
        assertNull(PlayerHandoff.startPositionMs(0L))
        assertNull(PlayerHandoff.startPositionMs(4_999L))
        assertEquals(5_000, PlayerHandoff.startPositionMs(5_000L))
        assertNull(PlayerHandoff.startPositionMs(Long.MAX_VALUE))
    }

    // The chosen subtitle travels only in the extras the players' own documentation names: MX Player's `subs`,
    // `subs.name` and `subs.enable` (mpv-android reads `subs` and `subs.enable`), and VLC's `subtitles_location`,
    // which takes a local file path only.

    @Test fun `a web subtitle is loaded and selected with its name`() {
        val extras = PlayerHandoff.subtitleExtras(HandoffSubtitle("https://subs.example.test/en.srt?k=a&b=c", "English"))
        assertEquals(listOf("https://subs.example.test/en.srt?k=a&b=c"), extras?.subs)
        assertEquals(listOf("English"), extras?.names)
        assertNull(extras?.localPath)
    }

    @Test fun `a subtitle with no name is still handed over, without a name`() {
        val extras = PlayerHandoff.subtitleExtras(HandoffSubtitle("http://192.168.1.5/en.srt", "  "))
        assertEquals(listOf("http://192.168.1.5/en.srt"), extras?.subs)
        assertEquals(emptyList<String>(), extras?.names)
    }

    @Test fun `a local file goes only to the path extra`() {
        val extras = PlayerHandoff.subtitleExtras(HandoffSubtitle("/storage/emulated/0/Movies/en.srt"))
        assertEquals("/storage/emulated/0/Movies/en.srt", extras?.localPath)
        assertEquals(emptyList<String>(), extras?.subs)
    }

    @Test fun `nothing another app cannot reach is handed over`() {
        listOf(
            "http://127.0.0.1:11470/sub.vtt", "http://localhost/sub.vtt", "http://[::1]/sub.vtt",
            "http://user@127.0.0.1/sub.vtt", "http://0.0.0.0/sub.vtt", "content://com.vortx/sub.srt",
            "data:text/vtt,WEBVTT", "file:///data/user/0/com.vortx/sub.srt", "/data/user/0/com.vortx/files/sub.srt",
            "https:///nohost.srt", "", "   ",
            "relative/en.srt",
        ).forEach { assertNull(it, PlayerHandoff.subtitleExtras(HandoffSubtitle(it))) }
        assertNull(PlayerHandoff.subtitleExtras(null))
    }

    @Test fun `the hand-off sends the documented subtitle extras and no others`() {
        val source = File("src/main/kotlin/com/vortx/android/player/extras/PlayerHandoff.kt").readText()
        listOf("\"subs\"", "\"subs.name\"", "\"subs.enable\"", "\"subtitles_location\"").forEach {
            assertTrue("missing $it", source.contains(it))
        }
        val chrome = File("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt").readText()
            .replace(Regex("\\s+"), " ")
        assertTrue(
            "the player's Open in another player row passes the chosen subtitle",
            chrome.contains("openInExternalPlayerForResult(context, playable, state.positionMs, subtitle = chosen)"),
        )
        assertTrue(
            "the chosen subtitle is the add-on subtitle on screen, named as its row",
            chrome.contains(
                "val chosen = addonSubtitles " +
                    ".firstOrNull { subtitleTiming.isActive(SubtitleTimingMemory.addonSubtitleKey(it.url)) } " +
                    "?.let { HandoffSubtitle(it.url, \"\${it.lang} · \${it.displayTitle}\") }",
            ),
        )
    }
}
