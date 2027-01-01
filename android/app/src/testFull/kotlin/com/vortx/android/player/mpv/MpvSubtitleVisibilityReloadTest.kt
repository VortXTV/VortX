package com.vortx.android.player.mpv

import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Off keeps the primary subtitle selected and hides it with `sub-visibility`. That is a global mpv option and, like
 * `sid`, it survives `loadfile`. A reload of the same source (the one reopen of the add-on link after a prepared
 * final link fails, or the next load on a carried engine before its own decision lands) does not run the subtitle
 * decision again, so a load that wrote visibility drew the track the viewer had hidden. A load now leaves it alone:
 * Off survives a reload the way `sid=no` always did, and a new file starts visible only when no Off is held. Every
 * path that brings a new subtitle writes visibility itself. Apple b62a940d1.
 */
class MpvSubtitleVisibilityReloadTest {
    private val player = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
    private val load = player.substringAfter("override fun load(playable: Playable) = load(playable, null)", "")
        .substringAfter("private fun load(playable: Playable, check: MpvEndCheck?) {", "")
        .substringBefore("private fun consumePendingResumeSeek()")

    @Test fun `a load never writes the primary subtitle visibility`() {
        assertTrue("the slice is the load", load.contains("mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())"))
        assertFalse("a load writes sub-visibility", load.contains("PROP_SUB_VISIBILITY"))
        assertFalse("a load writes sub-visibility", load.contains("\"sub-visibility\""))
    }

    @Test fun `the reopen of the add-on link is a plain load`() {
        val terminal = player.substringAfter("override fun eventTerminal(event: MpvTerminalEvent) {")
            .substringBefore("val applied = terminalGate.onTerminal(event)")
        val posted = terminal.substringAfter("mainHandler.post {").substringBefore("return")
        assertTrue(posted.contains("!released.get()"))
        assertTrue(posted.contains("subtitleLoadGeneration.get() == failedGeneration"))
        assertTrue(posted.contains("finalTransportOrigin === origin"))
        assertTrue(posted.contains("load(origin.copy(transportUrl = null))"))
        assertFalse(terminal.contains("PROP_SUB_VISIBILITY"))
        assertFalse(terminal.contains("\"sub-visibility\""))
    }

    @Test fun `the load decision writes the visibility it chose`() {
        val decision = player.substringAfter("override fun applySubtitleDecision(")
            .substringBefore("override fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection)")
        assertTrue(decision.contains("mpvPrimarySubtitleWrites(mpv.getPropertyInt(PROP_SID), track, visible)"))
        val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        assertTrue(screen.contains("engine.applySubtitleDecision(decision.track.takeIf { it >= 0 }, decision.visible, original)"))
    }

    @Test fun `Off survives a same-source reload and On afterwards only shows it again`() {
        val mpv = FakeMpv()
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, 3, visible = true))
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, null, visible = false))
        mpv.loadfile(sameTracks = true)
        assertEquals("no", mpv.visibility)
        assertEquals(3, mpv.sid)
        mpv.writes.clear()
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, 3, visible = true))
        assertEquals("On after a reload never writes sid", listOf(listOf("sub-visibility", "yes")), mpv.writes)
    }

    @Test fun `the end recheck restores an external subtitle without undoing Off`() {
        val mpv = FakeMpv()
        val key = "addon:A"
        val base = SubtitleMountBase.Original
        MpvSubtitleMounts(SubtitleMountLedger()).mount(mpv, key, base, "/cache/a.srt", 10) { true }
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, null, visible = false))
        mpv.loadfile(sameTracks = true)
        mpv.writes.clear()
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        fun reload() = mounts.mount(mpv, key, base, "/cache/a.srt", 10, visible = mpv.visibility != "no") { true }
        assertEquals(MpvSubtitleMounts.Result.Mounted(11), reload())
        assertEquals(MpvSubtitleMounts.Result.Reselected(11), reload())
        assertFalse(mpv.writes.contains(listOf("sub-visibility", "yes")))
        assertEquals("no", mpv.visibility)
        assertEquals(11, mounts.reselect(mpv, key, base))
        assertEquals("yes", mpv.visibility)
    }

    @Test fun `a new file starts visible when no Off is held`() {
        val mpv = FakeMpv()
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, 3, visible = true))
        mpv.loadfile(sameTracks = false)
        assertEquals("yes", mpv.visibility)
    }

    @Test fun `a new file under a held Off stays hidden until its own choice shows a subtitle`() {
        val mpv = FakeMpv()
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, 3, visible = true))
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, null, visible = false))
        mpv.loadfile(sameTracks = false)
        assertEquals("no subtitle flashes before the decision", "no", mpv.visibility)
        // The new file's decision picks a track to show.
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, 2, visible = true))
        assertEquals("yes", mpv.visibility)
        // Or, with no track of its own, an added file is drawn even though the earlier Off hid subtitles.
        mpv.apply(mpvPrimarySubtitleWrites(mpv.sid, null, visible = false))
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(MpvSubtitleMounts.Result.Mounted(10), mounts.mount(mpv, "addon:A", SubtitleMountBase.Original,
            "/cache/a.srt", 10) { true })
        assertEquals("yes", mpv.visibility)
    }

    /** mpv's global subtitle options as a `loadfile` leaves them: `sid` and `sub-visibility` both carry over. */
    private class FakeMpv : MpvSubtitlePort {
        val writes = mutableListOf<List<String>>()
        var sid: Int? = null
        var visibility = "yes"
        private var nextExternal = 10
        private val externals = mutableListOf<Pair<Int, String>>()

        fun apply(list: List<Pair<String, String>>) = list.forEach { (name, value) -> setProperty(name, value) }

        /** A reload of the same file keeps its track layout; any load drops the previous file's external tracks. */
        fun loadfile(sameTracks: Boolean) {
            externals.clear()
            if (!sameTracks) sid = sid?.takeIf { it < 10 }
        }

        override fun command(args: Array<String>) {
            writes += args.toList()
            if (args[0] == "sub-add") {
                val id = nextExternal++
                externals += id to args[1]
                if (args.getOrNull(2) == "select") sid = id
            }
        }

        override fun setProperty(name: String, value: String) {
            writes += listOf(name, value)
            when (name) {
                "sid" -> sid = value.toIntOrNull()
                "sub-visibility" -> visibility = value
            }
        }

        override fun trackList(): String = JSONArray(externals.map { (id, path) ->
            JSONObject().put("id", id).put("type", "sub").put("external", true).put("external-filename", path)
        }).toString()

        override fun sid(): Int? = sid
    }
}
