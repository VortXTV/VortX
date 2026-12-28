package com.vortx.android.player

import com.vortx.android.player.subtitles.CaptionEpisode
import com.vortx.android.player.subtitles.SeasonCaptionDocument
import com.vortx.android.player.subtitles.SeasonCaptionReview
import com.vortx.android.player.subtitles.SeasonCaptionStore
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SeasonCaptionPlaybackTest {
    @get:Rule val temp = TemporaryFolder()

    @Test fun onlyTheCurrentVisitCanCommitEvenAfterReturningToTheSameConfirmation() {
        val removal = CaptionVisit(CaptionPage.REMOVE)
        val review = CaptionVisit(CaptionPage.REVIEW)
        assertTrue(removal.permitsCommit(removal, removing = true))
        assertFalse(removal.permitsCommit(removal, removing = false))
        assertTrue(review.permitsCommit(review, removing = false))
        assertFalse(review.permitsCommit(review, removing = true))
        for (page in CaptionPage.entries) {
            val next = CaptionVisit(page)
            assertFalse(removal.permitsCommit(next, removing = true))
            assertFalse(review.permitsCommit(next, removing = false))
        }
    }

    @Test fun retainedOriginalAndRetimedSeasonTracksHaveOnlyTheirGuardedRow() {
        val episode = CaptionEpisode.create("tt1234567", 1, 1, "tt1234567:1:1")!!
        val srt = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n".toByteArray()
        val document = SeasonCaptionDocument.parse("S01E01.srt", srt)
        val store = SeasonCaptionStore(temp.root, "owner", "viewer", "binding", episode)
        assertTrue(store.save(SeasonCaptionReview.start(listOf(episode), listOf(document)), store.snapshot()!!) { true })
        val saved = store.snapshot()!!.active!!
        val single = ViewerSubtitleFile.load(srt, "individual.srt") as ViewerSubtitleFile.Result.Loaded
        assertArrayEquals(single.srtBytes(), saved.srtBytes())
        assertNotEquals(single.subtitleKey, saved.subtitleKey)
        assertNotEquals(single.identityUrl, saved.identityUrl)
        assertEquals(saved.subtitleKey, store.snapshot()!!.active!!.subtitleKey)
        val ledger = SubtitleMountLedger()
        ledger.record(single.subtitleKey, SubtitleMountBase.Original, 2, 1)
        ledger.record(saved.subtitleKey, SubtitleMountBase.Original, 3, 1)
        ledger.record(saved.subtitleKey, SubtitleMountBase.EngineCorrected, 4, 1)
        val tracks = listOf(PlayerTrack(1, "Embedded"), PlayerTrack(2, "Individual"),
            PlayerTrack(3, "Saved"), PlayerTrack(4, "Corrected", selected = true))
        assertEquals(listOf(1, 2), ledger.presenting(tracks).map { it.id })
        assertTrue(store.forget(store.snapshot()!!) { true })
        assertEquals(listOf(1, 2), ledger.presenting(tracks.map { it.copy(selected = false) }).map { it.id })
    }
}
