package com.vortx.android.player

import org.junit.Assert.*
import org.junit.Test

class PlayerMiniPolicyTest {
    @Test fun onlyAnAdmittedLocalFilmOrEpisodeWithVideoCanDock() {
        fun allowed(adult: Boolean = true, privateSession: Boolean = false, live: Boolean = false,
                    trailer: Boolean = false, video: Boolean = true, solo: Boolean = true,
                    local: Boolean = true, current: Boolean = true) =
            canFloatVideo(adult, privateSession, live, trailer, video, solo, local, current)
        assertTrue(allowed())
        assertFalse(allowed(adult = false))
        assertFalse(allowed(privateSession = true))
        assertFalse(allowed(live = true))
        assertFalse(allowed(trailer = true))
        assertFalse(allowed(video = false))
        assertFalse(allowed(solo = false))
        assertFalse(allowed(local = false))
        assertFalse(allowed(current = false))
    }

    @Test fun phoneTabletTvAndNarrowWindowsKeepTheVideoAndControlsOutsideTheBrowser() {
        for ((w, h) in listOf(360 to 720, 320 to 480, 720 to 320, 1280 to 800, 960 to 540, 640 to 900)) {
            val layout = requireNotNull(miniPlayerLayout(w, h))
            assertEquals(w > h, layout.sideBySide)
            assertTrue(layout.videoWidth >= 3 * 48)
            assertTrue(layout.videoHeight >= 90)
            assertTrue(layout.videoWidth <= w && layout.top >= 0)
            assertTrue(layout.top + layout.videoHeight + layout.controlsHeight <= h)
            assertTrue(layout.controlsHeight >= 48)
            assertTrue(layout.browserWidth >= 240 && layout.browserHeight >= 200)
            if (layout.sideBySide) assertTrue(layout.videoWidth + layout.browserWidth <= w)
            else assertTrue(layout.videoHeight + layout.controlsHeight + layout.browserHeight <= h)
        }
        for ((w, h) in listOf(0 to 0, 200 to 500, 720 to 125, 290 to 242)) assertNull(miniPlayerLayout(w, h))
    }

    @Test fun openingAndRestoringNeverIssueTransportAndCloseIsSingleShot() {
        var paused = true
        var closes = 0
        var restores = 0
        fun visit() = MiniPlayerVisit({ true }, { paused = !paused }, { restores++ }, { closes++ })
        val first = visit()
        assertTrue(paused)
        first.perform(MiniAction.RESTORE)
        first.perform(MiniAction.CLOSE)
        assertTrue(paused)
        assertEquals(1, restores)
        assertEquals(0, closes)
        val second = visit()
        second.perform(MiniAction.TOGGLE)
        assertFalse(paused)
        second.perform(MiniAction.CLOSE)
        second.perform(MiniAction.CLOSE)
        second.perform(MiniAction.TOGGLE)
        assertFalse(paused)
        assertEquals(1, closes)
        assertEquals(1, restores)
    }

    @Test fun staleRoutesAndDisposedVisitsCannotOperateAnotherPlayer() {
        var live = true
        var calls = 0
        val call = { calls++; Unit }
        val lost = MiniPlayerVisit({ live }, call, call, call)
        live = false
        lost.perform(MiniAction.TOGGLE)
        live = true
        MiniAction.entries.forEach(lost::perform)
        val disposed = MiniPlayerVisit({ true }, call, call, call)
        disposed.retire()
        MiniAction.entries.forEach(disposed::perform)
        assertEquals(0, calls)
    }

    @Test fun remoteTraversesVisibleButtonsAndMirrorsDirection() {
        assertEquals(MiniAction.TOGGLE, MiniAction.RESTORE.move(-1, false))
        assertEquals(MiniAction.CLOSE, MiniAction.RESTORE.move(1, false))
        assertEquals(MiniAction.CLOSE, MiniAction.RESTORE.move(-1, true))
        assertEquals(MiniAction.TOGGLE, MiniAction.RESTORE.move(1, true))
        assertEquals(MiniAction.CLOSE, MiniAction.CLOSE.move(1, false))
    }

    @Test fun aNewDecoderOutputOrPhysicalLoadCannotAdoptAnOpenWindow() {
        val decoder = Any()
        val stamp = PictureSource(decoder, 100, 7)
        assertTrue(stamp.matches(decoder, 100, 7))
        assertFalse(PictureSource(decoder, 100, 7).matches(Any(), 100, 7))
        assertFalse(PictureSource(decoder, 100, 7).matches(decoder, 100, 8))
        assertFalse(stamp.matches(decoder, 101, 7))
        assertFalse(stamp.matches(decoder, 100, 7))
    }

    @Test fun oldSystemActionsNeverDriveANewSourceOrAnExpandedWindow() {
        var current = true
        val first = PictureLease { current }
        val next = PictureLease { true }
        assertNotEquals(first.id, next.id)
        assertTrue(first.accepts(first.id, inPip = true))
        assertFalse(first.accepts(first.id, inPip = false))
        assertFalse(first.accepts(null, inPip = true))
        assertFalse(next.accepts(first.id, inPip = true))
        current = false
        assertFalse(first.accepts(first.id, inPip = true))
        current = true
        assertFalse(first.accepts(first.id, inPip = true))
        next.retire()
        assertFalse(next.accepts(next.id, inPip = true))
    }
}
