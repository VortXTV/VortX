package com.vortx.android.ui.viewmodel

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourceRequestFence
import org.junit.Assert.*
import org.junit.Test

class SourcePresentationTest {
    private val row = StreamSource("one", "Library", "Episode 2")
    private val fence = SourceRequestFence("viewer")
    private val original = fence.begin("viewer", "ep2")
    private var valid = true
    private var provider = true
    private val video = Playable("https://example.invalid/media", "Episode 2", watchPartyVideoId = "ep2",
        mountIdentity = Any(), providerAdmission = { provider })
    private fun pending(target: Playable = video) =
        SourcePresentation(row, target, null, explicit = true, continuation = false, resume = null, request = original) {
            valid && fence.accepts(it, "viewer")
        }

    @Test fun aRenewedLinkCanExpireAgainOnlyAfterTheNewPlayerShowsIt() {
        val proof = pending()
        val later = System.nanoTime() / 1_000_000L + 120_000L
        assertFalse(proof.mayRenewAgain(video, later))
        assertTrue(proof.confirms(video, "showing"))
        assertFalse(proof.mayRenewAgain(video))
        assertFalse(proof.mayRenewAgain(video, later - 61_000L))
        assertFalse(proof.mayRenewAgain(video.copy(mountIdentity = Any()), later))
        assertTrue(proof.mayRenewAgain(video, later))
        assertFalse(proof.confirms(video, "another"))
        provider = false
        assertFalse(proof.mayRenewAgain(video, later))
        provider = true
        valid = false
        assertFalse(proof.mayRenewAgain(video, later))
    }

    @Test fun onlyTheCurrentPresentedMountCanSupplyItsSeriesTitle() {
        val proof = pending()
        assertNull(proof.presentedSource())
        assertTrue(proof.confirms(video, "mount"))
        assertSame(row, proof.presentedSource())
        valid = false
        assertNull(proof.presentedSource())
        valid = true
        provider = false
        assertNull(proof.presentedSource())
        provider = true
        fence.begin("other", "ep3")
        assertNull(proof.presentedSource())
    }

    @Test fun delayedOldReceiptsNeverAdoptTheNextCutAtTheSameAddress() {
        repeat(100) { i ->
            val retired = video.copy(mountIdentity = Any())
            val staged = pending()
            assertFalse(staged.dimensions(retired, 3840, 2160))
            assertFalse(staged.confirms(retired, "stale"))
            assertFalse(staged.confirms(video.copy(watchPartyVideoId = "ep1"), "wrong"))
            assertFalse(staged.confirms(video.copy(url = "https://example.invalid/other"), "wrong"))
            assertFalse(staged.confirms(video, " "))
            assertNull(staged.progressOwner)
            assertNull(staged.pendingSize)
            assertFalse(staged.dimensions(video, 1920, 1080))
            assertEquals(1920 to 1080, staged.pendingSize)
            assertTrue(staged.confirms(video.copy(title = "Updated"), "player-$i"))
            assertFalse(staged.confirms(video, "player-$i"))
            assertFalse(staged.confirms(video, "other"))
            assertEquals("player-$i", staged.progressOwner)
            assertTrue(staged.dimensions(video, 1920, 1080))
            assertFalse(staged.dimensions(retired, 3840, 2160))
        }
    }

    @Test fun aFailedSwitchCanRestoreOnlyItsStillMountedEpisode() {
        val waiting = pending()
        val playing = pending()
        assertTrue(playing.confirms(video, "held"))
        assertFalse(waiting.dimensions(video, 1920, 1080))
        val replacement = fence.begin("viewer", "ep3")
        assertFalse(waiting.confirms(video, "held"))
        assertFalse(waiting.restore(replacement))
        assertFalse(playing.dimensions(video, 1920, 1080))
        assertFalse(waiting.restore(fence.begin("other", "ep2")))
        val stale = fence.begin("viewer", "ep2")
        val restored = fence.begin("viewer", "ep2")
        assertFalse(waiting.restore(stale))
        assertFalse(waiting.confirms(video, "held"))
        assertTrue(waiting.restore(restored))
        assertEquals(1920 to 1080, waiting.pendingSize)
        assertTrue(waiting.confirms(video, "held"))
        assertTrue(playing.restore(restored))
        assertTrue(playing.dimensions(video, 1920, 1080))
        assertFalse(playing.confirms(video, "replacement"))
        assertEquals("held", playing.progressOwner)
        valid = false
        assertFalse(playing.restore(fence.begin("viewer", "ep2")))
    }

    @Test fun onlyAnActiveFeatureCanConfirm() {
        for (invalid in listOf(video.copy(mountIdentity = null), video.copy(isLive = true), video.copy(isTrailer = true))) {
            assertFalse(pending(invalid).confirms(invalid, "player"))
        }
        val staged = pending()
        valid = false
        assertFalse(staged.confirms(video, "player"))
        assertFalse(staged.dimensions(video, 1280, 720))
        valid = true
        provider = false
        assertFalse(staged.confirms(video, "player"))
        assertFalse(staged.dimensions(video, 1280, 720))
        assertNull(staged.progressOwner)
        assertNull(staged.pendingSize)
    }
}
