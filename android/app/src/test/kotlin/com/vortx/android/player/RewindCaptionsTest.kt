package com.vortx.android.player

import com.vortx.android.model.TrackPreferences
import com.vortx.android.profile.LayoutMemoryPreferences
import org.junit.Assert.*
import org.junit.Test

class RewindCaptionsTest {
    private val session = ReplaySession()
    private var revision = 0L
    private var changes = 0
    private var visible = false
    private var restores = 0
    private var shows = 0
    private var seeks = 0
    private val commands = ReplayCommands(
        seek = { seeks++; ++revision },
        captions = {
            check(!visible)
            val request = changes
            visible = true
            shows++
            ReplayCaption({ request == changes }) {
                if (request == changes) {
                    visible = false
                    restores++
                }
            }
        },
    )

    private fun at(position: Long) = ReplayClock(position, 120_000, revision)
    private fun issue(before: ReplayClock, target: Long?) {
        val choice = changes
        session.userSeek(before, ++revision, target) {
            if (choice != changes) null else commands.captions()
        }
    }
    private fun tick(clock: ReplayClock, muted: Boolean = false) = session.advance(clock, muted, commands)
    private fun landed(position: Long) = at(position).copy(landingMs = position)

    @Test fun noReceiptNoSubtitlesEvenWhenPlaybackMovesBackwards() {
        tick(at(65_000))
        revision++
        tick(landed(55_000))
        repeat(4) { tick(at(50_000)) }
        assertFalse(session.status.active)
        session.userSeek(at(60_000), revision, 50_000, commands.captions)
        tick(landed(50_000))
        assertEquals(0, shows)
        assertEquals(0, seeks)
    }

    @Test fun oneSecondThroughThirtySecondsAndAClampedStartAreEligible() {
        for ((from, target) in listOf(1_000L to 0L, 9_000L to 0L, 80_000L to 50_000L)) {
            issue(at(from).copy(scrubbing = true), target)
            assertFalse(visible)
            tick(landed(target))
            assertTrue(visible)
            tick(at(from))
            assertFalse(visible)
        }
        assertEquals(3, shows)
        assertEquals(3, restores)
        assertEquals(0, seeks)
    }

    @Test fun forwardTinyLongUnknownAndUnrelatedPendingOrBufferingRequestsNeverBorrow() {
        for (target in listOf(null, -1L, 70_000L, 60_000L, 59_001L, 29_999L)) {
            issue(at(60_000), target)
            tick(landed(target ?: 50_000))
        }
        for (before in listOf(at(60_000).copy(busy = true), at(60_000).copy(seeking = true),
            at(60_000).copy(durationMs = 0), at(120_000), at(-1))) {
            issue(before.copy(revision = revision), 50_000)
            tick(landed(50_000))
        }
        assertEquals(0, shows)
        assertFalse(session.status.active)
    }

    @Test fun awaitAConfirmedLandingAndUseMediaTimeEvenWhenPausedBufferedOrPlayingFast() {
        issue(at(60_000), 50_000)
        assertFalse(session.status.followClock)
        assertEquals(15_000L, session.status.rewindDeadlineMs)
        tick(at(50_000).copy(seeking = true, targetMs = 50_000))
        tick(landed(50_000).copy(busy = true))
        assertFalse(visible)
        tick(at(54_000).copy(landingMs = 52_200, targetMs = 50_000, paused = true))
        assertTrue(visible)
        assertNull(session.status.rewindDeadlineMs)
        tick(at(59_999).copy(paused = true, nowMs = 90_000))
        tick(at(59_999).copy(busy = true))
        assertTrue(visible)
        tick(at(61_000))
        assertFalse(visible)
        assertFalse(session.status.active)
        assertEquals(1, shows)
        assertEquals(1, restores)
    }

    @Test fun wrongOrStaleDestinationLateReceiptAndChangedDurationAreRejected() {
        for (bad in listOf(landed(40_000), landed(60_000), landed(50_000).copy(targetMs = 40_000),
            landed(50_000).copy(durationMs = 110_000), landed(50_000).copy(nowMs = 15_000),
            at(50_000), at(60_000).copy(seeking = true, nowMs = 15_000))) {
            issue(at(60_000), 50_000)
            tick(bad.copy(revision = revision))
            tick(landed(50_000))
            assertFalse(session.status.active)
        }
        assertEquals(0, shows)
    }

    @Test fun boundaryAppliesToBothTheRequestedAndTheConfirmedMovement() {
        for (landing in listOf(59_999L, 59_500L, 59_001L)) {
            issue(at(60_000), 59_000)
            tick(landed(landing))
            assertFalse(visible)
        }
        issue(at(60_000), 30_000)
        tick(landed(29_999))
        assertEquals(0, shows)
    }

    @Test fun aRewindFromBeyondTheLoopEndCanAlwaysReachItsOriginalPosition() {
        assertTrue(session.pick(ReplayAction.START, at(20_000), commands))
        assertTrue(session.pick(ReplayAction.END, at(40_000), commands))
        tick(landed(20_000))
        issue(at(40_500).copy(paused = true), 30_500)
        tick(landed(30_500))
        tick(at(40_100))
        assertTrue(visible)
        assertNull(session.endMs)
        tick(at(40_500))
        assertFalse(visible)
        assertEquals(1, seeks)
    }

    @Test fun speculativePositionDuringBufferingOrDraggingDoesNotEndTheBorrow() {
        issue(at(45_000), 35_000)
        tick(landed(35_000))
        tick(at(45_000).copy(busy = true))
        tick(at(45_000).copy(scrubbing = true))
        assertTrue(visible)
        tick(at(45_000))
        assertEquals(1, restores)
    }

    @Test fun repeatedGesturesResolveOnlyTheNewestTicketAndKeepTheFirstReturnPoint() {
        issue(at(90_000), 70_000)
        issue(at(90_000).copy(seeking = true, busy = true, targetMs = 70_000), 50_000)
        tick(at(70_000).copy(seeking = true, targetMs = 50_000))
        assertFalse(visible)
        tick(landed(50_000))
        assertTrue(visible)
        issue(at(56_000), 46_000)
        tick(landed(46_000))
        tick(at(70_000))
        assertTrue(visible)
        tick(at(90_000))
        assertFalse(visible)
        assertEquals(1, shows)
        assertEquals(1, restores)
    }

    @Test fun explicitChoiceBeforeOrAfterLandingAlwaysWinsAndCannotBeRetriedByATick() {
        issue(at(30_000), 20_000)
        changes++
        tick(landed(20_000))
        tick(landed(20_000))
        assertEquals(0, shows)
        issue(at(30_000), 20_000)
        tick(landed(20_000))
        changes++
        tick(at(30_000))
        session.close()
        assertTrue(visible)
        assertEquals(0, restores)
        assertFalse(session.status.active)
    }

    @Test fun forwardOrChapterOrSceneSeekOptOutAndRetirementReleaseOnlyTheAutomaticHold() {
        for (action in 0..4) {
            issue(at(40_000), 30_000)
            tick(landed(30_000))
            assertTrue(visible)
            when (action) {
                0 -> { issue(at(32_000), 36_000); tick(landed(36_000)) }
                1 -> { revision++; tick(landed(25_000)) }
                2 -> tick(at(34_000).copy(durationMs = 125_000))
                3 -> session.cancelRewind()
                else -> session.close()
            }
            assertFalse(visible)
        }
        issue(at(40_000), 30_000)
        tick(landed(30_000))
        assertEquals(5, shows)
        assertEquals(5, restores)
    }

    @Test fun ordinaryMuteDoesNothingAndOptionalMuteKeepsItsIndependentHold() {
        tick(at(60_000), muted = true)
        assertFalse(visible)
        assertTrue(session.pick(ReplayAction.MUTE, at(60_000), commands))
        tick(at(60_000), muted = true)
        issue(at(60_000), 50_000)
        tick(landed(50_000), muted = true)
        tick(at(56_000), muted = false)
        assertTrue(visible)
        tick(at(60_000), muted = true)
        assertTrue(visible)
        tick(at(61_000), muted = false)
        assertFalse(visible)
        assertEquals(1, shows)
        assertEquals(1, restores)
    }

    @Test fun explicitReplayTakesOverAndSurvivesOptOutWithoutAnotherAutomaticSeek() {
        issue(at(60_000), 50_000)
        tick(landed(50_000))
        assertTrue(session.pick(ReplayAction.SUBTITLES, at(55_000), commands))
        session.cancelRewind()
        tick(landed(45_000))
        tick(at(55_000))
        assertTrue(visible)
        tick(at(60_000))
        assertFalse(visible)
        assertEquals(1, seeks)
        assertEquals(1, shows)
        assertEquals(1, restores)
    }

    @Test fun previousEligibleTrackWinsOnlyInItsLoadAndCannotBecomeADifferentTrackById() {
        val input = RewindInput()
        val english = PlayerTrack(1, "English", "en")
        val spanish = PlayerTrack(2, "Spanish", "es")
        val preferences = TrackPreferences(listOf("en"), listOf("en"), TrackPreferences.ForcedPolicy.OFF, emptyList())
        fun pick(load: Long, vararg tracks: PlayerTrack) = replayCandidate(tracks.toList(), preferences, input.previous(load))
        assertEquals(english, pick(1, english, spanish))
        input.rememberTrack(1, spanish.copy(selected = true))
        assertEquals(spanish, pick(1, english, spanish))
        assertEquals(english, pick(2, english, spanish))
        assertEquals(english, pick(1, english, spanish.copy(title = "Other")))
        assertNull(pick(1, english.copy(forced = true), english.copy(title = "Forced signs"),
            english.copy(disposition = TrackDisposition(commentary = true))))
        assertNull(pick(1))
    }

    @Test fun onlyNewPersonalRecordsEnableRewindByDefaultAndSavedOffSurvives() {
        val file = LayoutMemoryPreferences()
        val viewer = CaptionViewer(requireNotNull(CaptionViewer.key("a", "one")), 1, Any(), Any(),
            binding = captionScopeDigest("slot"))
        val other = viewer.copy(key = requireNotNull(CaptionViewer.key("a", "two")))
        val plain = SubtitleStyle.defaults()
        val original = CaptionLooks(first = plain, named = listOf(CaptionPreset("Home", plain)))
        assertFalse(original.captionsOnRewind)
        assertFalse(CaptionLooks.read("""{"captionsOnRewind":"true"}""").captionsOnRewind)
        assertTrue(file.captionLooks(viewer).captionsOnRewind)
        assertFalse(file.captionLooks(null).captionsOnRewind)
        assertFalse(file.captionLooks(viewer.copy(personal = false)).captionsOnRewind)
        file.edit().putString(viewer.key, "{}").apply()
        assertFalse(file.captionLooks(viewer).captionsOnRewind)
        file.saveCaptionLooks(viewer, "a", original)
        assertFalse(file.captionLooks(viewer).captionsOnRewind)
        var active = viewer
        fun settings() = CaptionSettings(plain, file.captionLooks(active), active, { active }, { file.captionLooks(active) },
            { plain }, { file.saveCaptionLooks(active, "a", it) }, { it() })
        val stale = settings()
        assertTrue(settings().setRewindCaptions(true))
        assertEquals(original.copy(captionsOnRewind = true), file.captionLooks(viewer))
        assertTrue(file.captionLooks(other).captionsOnRewind)
        assertFalse(file.captionLooks(viewer.copy(binding = "different")).captionsOnRewind)
        assertFalse(stale.setRewindCaptions(false))
        val menu = settings()
        active = viewer.copy(selection = Any())
        assertFalse(menu.setRewindCaptions(false))
        active = viewer.copy(personal = false)
        assertFalse(file.captionLooks(active).captionsOnRewind)
        assertFalse(settings().setRewindCaptions(true))
        forgetCaptionLooks(file, "one", "a", personalOnly = true)
        assertFalse(file.captionLooks(viewer).captionsOnRewind)
        assertEquals(plain, file.captionLooks(viewer).first)
    }

    private class Video : PlayerEngine {
        val english = PlayerTrack(1, "English", "en")
        val french = PlayerTrack(2, "French", "fr")
        val choices = SubtitleSelectionAuthority().apply { beginSource() }
        override val state = kotlinx.coroutines.flow.MutableStateFlow(PlayerState(
            positionMs = 44_000, durationMs = 90_000, subtitleTracks = listOf(english, french), seekLoad = 7,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
        ))
        var available = listOf(english, french)
        var borrowed: PlayerTrack? = null
        override var hasUnlistedPrimarySubtitle = false
        override fun replaySubtitleTracks() = available
        override fun captureSubtitleSelection() = choices.capture()
        override fun isSubtitleSelectionCurrent(request: PlayerSubtitleSelection) = choices.isCurrent(request)
        override fun showReplaySubtitle(track: PlayerTrack, request: PlayerSubtitleSelection): ReplayCaption {
            assertTrue(isSubtitleSelectionCurrent(request))
            assertTrue(track in available)
            borrowed = track
            return ReplayCaption({ choices.isCurrent(request) }) { if (choices.isCurrent(request)) borrowed = null }
        }
        override fun load(playable: com.vortx.android.model.Playable) = error("No load")
        override fun play() = error("No play")
        override fun pause() = error("No pause")
        override fun togglePause() = error("No toggle")
        override fun seekTo(positionMs: Long) = error("No second seek")
        override fun setPlaybackSpeed(speed: Float) = error("No rate change")
        override fun selectAudioTrack(id: Int) = error("No audio change")
        override fun selectSubtitleTrack(id: Int?) = error("No saved selection")
        override fun addExternalSubtitle(url: String) = error("No search")
        override fun setSubtitleDelay(seconds: Double) = error("No timing edit")
        override fun onEnterBackground() = Unit
        override fun onEnterForeground() = Unit
        override fun release() = Unit
        @androidx.compose.runtime.Composable
        override fun VideoSurface(modifier: androidx.compose.ui.Modifier, emberArgb: Int, scaleMode: VideoScaleMode) = Unit
    }

    @Test fun transportUsesTheExactEligibleSelectionAndRevalidatesBothSidesOfTheSeek() {
        val preferences = TrackPreferences(listOf("en"), listOf("en"), TrackPreferences.ForcedPolicy.OFF, emptyList())
        for (change in 0..8) {
            val video = Video()
            val input = RewindInput()
            input.rememberTrack(7, video.french.copy(selected = true))
            var enabled = true
            fun capture() = input.prepare(video, 7, preferences) { enabled }
            val reveal = requireNotNull(capture())
            when (change) {
                0 -> {
                    val borrowed = requireNotNull(reveal())
                    assertEquals(video.french, video.borrowed)
                    borrowed.restore()
                }
                1 -> video.choices.beginChoice()
                2 -> video.state.value = video.state.value.copy(seekLoad = 8)
                3 -> video.hasUnlistedPrimarySubtitle = true
                4 -> video.state.value = video.state.value.copy(subtitleTracks = listOf(video.english.copy(selected = true)))
                5 -> enabled = false
                6 -> video.available = listOf(video.english)
                7 -> video.available = emptyList()
                else -> video.choices.retire()
            }
            if (change != 0) assertNull(reveal())
            if (change in listOf(2, 3, 4, 5, 7, 8)) assertNull(capture())
            assertNull(video.borrowed)
        }
    }
}
