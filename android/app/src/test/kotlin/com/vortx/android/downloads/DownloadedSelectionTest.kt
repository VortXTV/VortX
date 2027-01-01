package com.vortx.android.downloads

import com.vortx.android.home.localContinueWatchingAdmission
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerEpoch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class DownloadedSelectionTest {
    private val owner = PlaybackContext.Owner("same-profile", true)
    private val record = DownloadRecord(id = "saved", contentId = "show", videoId = "show:1:1", type = "series",
        name = "Show", season = 1, episode = 1, remoteURL = "https://example.invalid/media",
        localFilename = "saved.mp4", state = DownloadState.COMPLETED)
    private val target = record.playbackContext(owner)
    private val next = target.copy(videoId = "show:1:2", episode = 2)

    @Test fun pickerOrPinChangeCannotRenewAnOldTapEvenWhenTheEpochAndProfileStayTheSame() = runBlocking {
        val token = checkNotNull(PlaybackOwnerEpoch.capture())
        val first = Any()
        var access: Any? = first
        val selection = DownloadedSelection(token, owner, first) { access }
        val policy = DownloadedPlaybackPolicy(false, setOf(target, next)) { true }
        val admitted = checkNotNull(selection.admit(target, record.id) { policy })
        assertSame(selection, admitted.selection)
        access = null
        assertFalse(selection.isCurrent())
        access = Any()
        assertSame(token, PlaybackOwnerEpoch.capture())
        assertFalse(checkNotNull(admitted.policyWitness).isCurrent())
        for (candidate in listOf(target, next)) {
            assertNull(admitted.selection.admit(candidate, record.id) { error("Stale tap read a fresh policy") })
        }
        val newTap = DownloadedSelection(token, owner, checkNotNull(access)) { access }
        assertNotNull(newTap.admit(target, record.id) { policy })
    }

    @Test fun onlyTheSameDownloadCanConfirmAnUpdatedPosition() = runBlocking {
        val card = MetaItem("film", MediaType.MOVIE, "Film", resumeSeconds = 12.0, progress = .1f)
        var row: MetaItem? = card
        val admission = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), card,
            row = { row }, viewer = { true })
        val pressed = card.copy(continueWatchingAdmission = admission)
        val file = Playable("file", "Saved", startPositionMs = 12_000)
        val reads = mutableListOf<Long?>()
        val delivered = currentDownloadedResume(pressed, { true }) { expected ->
            reads += expected
            row = card.copy(resumeSeconds = 90.0)
            file.copy(startPositionMs = checkNotNull(expected))
        }
        assertEquals(listOf(12_000L, 90_000L), reads)
        assertEquals(90_000L, delivered?.startPositionMs)
        assertNull(currentDownloadedResume(pressed, { true }) { file })
        assertNull(currentDownloadedResume(pressed, { false }) { error("Cancelled lookup") })
        assertNull(currentDownloadedResume(pressed, { true }) { row = null; file })
    }

    @Test fun selectionCannotChangeWhilePolicyIsBeingRead() = runBlocking {
        val token = checkNotNull(PlaybackOwnerEpoch.capture())
        var access = Any()
        val selection = DownloadedSelection(token, owner, access) { access }
        assertNull(selection.admit(target, record.id) {
            access = Any()
            DownloadedPlaybackPolicy(false, setOf(target)) { true }
        })
        assertSame(token, PlaybackOwnerEpoch.capture())
    }

    @Test fun nativePolicyMayRefreshForTheSameSelectionAndMustStillPermitTheTarget() = runBlocking {
        var firstCurrent = true
        val access = Any()
        val selection = DownloadedSelection(checkNotNull(PlaybackOwnerEpoch.capture()), owner, access) { access }
        val initial = checkNotNull(selection.admit(target, record.id) {
            DownloadedPlaybackPolicy(false, setOf(target)) { firstCurrent }
        })
        firstCurrent = false
        assertFalse(checkNotNull(initial.policyWitness).isCurrent())
        val renewed = checkNotNull(initial.selection.admit(target, record.id) {
            DownloadedPlaybackPolicy(true, setOf(target)) { true }
        })
        assertSame(selection, renewed.selection)
        assertTrue(checkNotNull(renewed.policyWitness).isCurrent())
        assertNull(renewed.selection.admit(next, "next") { DownloadedPlaybackPolicy(true, setOf(target)) { true } })
        assertNull(renewed.selection.admit(next, "next") { DownloadedPlaybackPolicy(false, setOf(next)) { false } })
        assertNotNull(renewed.selection.admit(next, "next") { DownloadedPlaybackPolicy(true, setOf(next)) { true } })
    }
}
