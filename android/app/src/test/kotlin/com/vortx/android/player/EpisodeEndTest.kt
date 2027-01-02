package com.vortx.android.player

import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipTimeline
import org.junit.Assert.*
import org.junit.Test

class EpisodeEndTest {
    private val next = Episode("second", "The reveal", 1, 2, "Secret", "https://images.invalid/reveal")
    private val end = PlayerState(100_000, 100_000, hasEnded = true, isPaused = true, seekRevision = 1, seekLoad = 2)
    private val credits = SkipSegment(SkipSegment.Kind.CREDITS, 90.0, 100.0)
    private val timeline = SkipTimeline(listOf(credits), 89.0)

    @Test fun independentlyConcealsEveryFieldBeforeRendering() {
        for (bits in 0..63) {
            val options = EpisodeEndOptions.decode(bits)
            assertEquals(bits, options.encode())
            val card = options.preview(next, protected = false)
            assertEquals(next.title.takeIf { options.title }, card.title)
            assertEquals(next.overview.takeIf { options.description }, card.description)
            assertEquals(next.thumbnail.takeIf { options.artwork }, card.artwork)
            val hidden = options.preview(next, protected = true)
            assertEquals(EpisodeEndPreview(1, 2, null, null, null), hidden)
            assertEquals(card.copy(title = null, description = null, artwork = null),
                options.preview(next.copy(title = " ", overview = "", thumbnail = "file:///invalid"), false))
        }
        assertEquals(EpisodeEndOptions(), EpisodeEndOptions.decode(null))
        assertFalse(EpisodeEndOptions.decode(90).autoplay)
        assertNull(EpisodeEndOptions.decode(90).preview(next, false).title)
    }

    @Test fun removingAProfileForgetsOnlyThatProfilesEndChoices() {
        val file = LayoutMemoryPreferences()
        val keys = listOf("one" to "adult", "one" to "viewer", "two" to "adult").map { (owner, person) ->
            episodeEndKey(requireNotNull(CaptionViewer.key(owner, person)))
        }
        keys.forEachIndexed { index, key -> file.edit().putInt(key, index).apply() }
        forgetCaptionLooks(file, "adult", "one")
        assertFalse(file.contains(keys.first()))
        assertEquals(1, file.getInt(keys[1], -1))
        assertEquals(2, file.getInt(keys[2], -1))
    }

    @Test fun countdownSpendsOnlyActiveTimeAndNeverCatchesUpAfterSuspension() {
        val timer = EpisodeEndClock()
        assertEquals(6, timer.tick(0, true))
        assertEquals(5, timer.tick(1_000, true))
        timer.tick(1_001, false)
        assertEquals(5, timer.tick(600_000, true))
        assertEquals(5, timer.tick(900_000, true))
        for (i in 1..4) assertEquals(5 - i, timer.tick(900_000L + i * 1_000L, true))
        assertFalse(timer.claim(EndChoice.AUTO, current = true))
        assertEquals(0, timer.tick(905_000, true))
        assertTrue(timer.claim(EndChoice.AUTO, current = true))
        assertFalse(timer.claim(EndChoice.PLAY, current = true))
    }

    @Test fun pausedOrDisabledAutoplayCannotOwnAChoiceAndReplayStartsFresh() {
        val timer = EpisodeEndClock()
        repeat(10) { timer.tick(it * 1_000L, false) }
        assertFalse(timer.claim(EndChoice.AUTO, true))
        assertTrue(timer.claim(EndChoice.SOURCES, true))
        assertFalse(timer.claim(EndChoice.PLAY, true))
        for (first in EndChoice.entries.filter { it != EndChoice.AUTO }) {
            val round = EpisodeEndClock()
            repeat(7) { round.tick(it * 1_000L, true) }
            assertTrue(round.claim(first, true))
            assertFalse(round.claim(EndChoice.AUTO, true))
        }
        val retired = EpisodeEndClock()
        assertFalse(retired.claim(EndChoice.SOURCES, false))
        assertFalse(retired.claim(EndChoice.PLAY, true))
    }

    @Test fun onlyTheMountedFinalCreditsPermitAnEarlyManualChoice() {
        val playing = end.copy(positionMs = 92_000, hasEnded = false, isPaused = false)
        assertTrue(timeline.canOfferCredits(playing, waiting = false))
        assertFalse(timeline.canOfferCredits(playing, waiting = true))
        assertFalse(timeline.copy(protectedUntil = 94.0).canOfferCredits(playing, false))
        assertFalse(timeline.copy(segments = listOf(credits.copy(end = 95.0))).canOfferCredits(playing, false))
        assertFalse(timeline.copy(segments = listOf(credits.copy(kind = SkipSegment.Kind.PREVIEW))).canOfferCredits(playing, false))
        for (invalid in listOf(end, playing.copy(hasError = true), playing.copy(seekPending = true),
            playing.copy(positionMs = 85_000), playing.copy(isBuffering = true), playing.copy(isPaused = true))) {
            assertFalse(timeline.canOfferCredits(invalid, false))
        }
    }

    @Test fun anUninterruptedReadToTheDeclaredEndMayHandoffButNeverReportsCompletion() {
        val empty = SkipTimeline(emptyList(), 0.0)
        for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) for (manual in listOf(true, false)) {
            val file = Playable("https://video.invalid/episode.mkv", "Episode", userForcedSource = manual,
                watchPartyVideoId = "second", mountIdentity = Any())
            val stop = end.copy(positionMs = 1_699_531, durationMs = 1_723_723, startupEvidence = evidence,
                seekLoad = 2, seekRevision = 2)
            val prior = stop.copy(positionMs = 1_699_120, hasEnded = false, isPaused = false)
            val earlier = prior.copy(positionMs = 1_698_910)
            fun checkEnd(terminal: PlayerState = stop, played: PlayerState = prior, before: PlayerState = earlier,
                         clip: Playable = file, markers: SkipTimeline = empty, pending: Boolean = false,
                         autoplay: Boolean = true, complete: Boolean = true, now: Long = 2_000): Boolean {
                val closing = EpisodeClosingFrames()
                closing.observe(before, false, 1_000)
                closing.observe(played, false, 1_500)
                closing.observe(terminal, false, now)
                return closing.canHandoff(terminal, clip, markers, pending, autoplay, now) { complete }
            }
            assertTrue(stop.isRejectedPlayerEnd(file))
            assertTrue(checkEnd())
            assertTrue(checkEnd(terminal = stop.copy(positionMs = prior.positionMs)))
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val progress = PlayerProgressTimeline("episode", null, { true }, { _, _ -> true }, { writes.add(it) })
            progress.local(prior.positionMs, prior.durationMs)
            progress.exit(stop, file)
            progress.exit(stop, file, viewerExit = true)
            assertEquals(prior.positionMs, writes.single().positionMs)
            assertTrue(writes.single().resumeOnly)
            assertEquals(0L, writes.single().historyDurationMs)
            assertFalse(checkEnd(complete = false))
            assertFalse(checkEnd(autoplay = false))
            assertFalse(checkEnd(pending = true))
            assertFalse(checkEnd(now = 4_001))
            assertFalse(checkEnd(before = prior))
            assertFalse(checkEnd(before = earlier.copy(seekLoad = 1)))
            assertFalse(checkEnd(played = prior.copy(isPaused = true)))
            assertFalse(checkEnd(played = prior.copy(isBuffering = true)))
            assertFalse(checkEnd(played = prior.copy(positionMs = 1_690_000)))
            assertFalse(checkEnd(markers = empty.copy(protectedUntil = 1_710.0)))
            assertFalse(checkEnd(markers = empty.copy(segments = listOf(credits.copy(start = 1690.0, end = 1705.0)))))
            for (bad in listOf(stop.copy(hasError = true), stop.copy(hasEnded = false), stop.copy(isBuffering = true),
                stop.copy(seekPending = true), stop.copy(seekLoad = 3), stop.copy(seekRevision = 3),
                stop.copy(durationMs = 1_724_500), stop.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
                stop.copy(engineFallbackReason = EngineFallbackReason.SURFACE_ATTACH_FAILED))) assertFalse(checkEnd(bad))
            for ((duration, position) in listOf(1_320_000L to 1_303_000L, 1_440_000L to 1_412_000L,
                600_000L to 588_000L, 599_999L to 589_999L, 1_000_000L to 979_999L, 1_720_000L to 1_689_999L)) {
                val last = prior.copy(positionMs = position - 100L, durationMs = duration)
                val finished = checkEnd(stop.copy(positionMs = position, durationMs = duration), last,
                    last.copy(positionMs = position - 500L))
                assertEquals(duration >= 600_000L && duration - position <= minOf(30_000L, duration / 50), finished)
            }
        }
    }

    @Test fun aLateDropoutCanOfferManualNextWithoutCertifyingCompletion() {
        val file = Playable("https://video.invalid/file", "Episode", userForcedSource = true)
        for (frame in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val stop = end.copy(positionMs = 1_699_531, durationMs = 1_723_723, startupEvidence = frame)
            assertTrue(stop.isRejectedPlayerEnd(file))
            fun offer(state: PlayerState, stalled: Boolean = false, admitted: Long = 0L) =
                state.canOfferRecoveryNext(file, stalled, admitted)
            assertTrue(offer(stop))
            val failed = stop.copy(hasEnded = false, hasError = true)
            assertTrue(offer(failed))
            assertTrue(offer(failed.copy(positionMs = 0), admitted = stop.positionMs))
            assertTrue(offer(failed.copy(seekPending = true), admitted = stop.positionMs))
            assertFalse(offer(failed.copy(seekPending = true, seekTargetMs = stop.durationMs), admitted = 20_000))
            assertTrue(offer(stop.copy(hasEnded = false), stalled = true))
            for (other in listOf(stop.copy(hasEnded = false), stop.copy(durationMs = 0),
                stop.copy(positionMs = stop.durationMs - 30_001), stop.copy(positionMs = 979_999, durationMs = 1_000_000),
                stop.copy(positionMs = 99_000, durationMs = 100_000), stop.copy(positionMs = stop.durationMs + 1),
                stop.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
                stop.copy(engineFallbackReason = EngineFallbackReason.SURFACE_ATTACH_FAILED))) {
                assertFalse(offer(other))
            }
            assertFalse(stop.canOfferRecoveryNext(file.copy(isLive = true), false, 0))
            assertFalse(stop.canOfferRecoveryNext(file.copy(isTrailer = true), false, 0))
        }
    }

    @Test fun aCleanLateEndNeedsTheSameLiveDecoderAndACompletedStoryBeforeItCanHandOff() {
        val file = Playable("https://video.invalid/file", "Episode")
        val marker = SkipSegment(SkipSegment.Kind.CREDITS, 1_650.0, 1_723.723)
        val safe = SkipTimeline(listOf(marker), 1_640.0)
        for (frame in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val stop = end.copy(positionMs = 1_699_531, durationMs = 1_723_723, startupEvidence = frame)
            val prior = stop.copy(positionMs = 1_699_120, hasEnded = false, isPaused = false)
            fun allowed(terminal: PlayerState = stop, played: PlayerState? = prior, clip: Playable = file,
                        markers: SkipTimeline = safe, pending: Boolean = false) =
                markers.canHandoffLateCredits(terminal, played, clip, pending)
            assertTrue(allowed())
            val playing = prior.lastPlayingFrame(null, failed = false)
            val buffered = prior.copy(isBuffering = true).lastPlayingFrame(playing, failed = false)
            assertTrue(allowed(played = stop.lastPlayingFrame(buffered, failed = false)))
            for (change in listOf(prior.copy(isPaused = true), prior.copy(hasError = true),
                prior.copy(seekPending = true), prior.copy(isBuffering = true, seekRevision = 9),
                prior.copy(isBuffering = true, seekLoad = 3),
                prior.copy(engineFallbackReason = EngineFallbackReason.SURFACE_ATTACH_FAILED))) {
                assertNull(change.lastPlayingFrame(buffered, failed = false))
            }
            assertNull(prior.lastPlayingFrame(playing, failed = true))
            assertFalse(allowed(clip = file.copy(userForcedSource = true)))
            assertFalse(allowed(pending = true))
            assertFalse(allowed(markers = safe.copy(segments = emptyList())))
            assertFalse(allowed(markers = safe.copy(protectedUntil = 1_705.0)))
            for (other in listOf(marker.copy(end = 1_701.0), marker.copy(manualOnly = true),
                marker.copy(serverPrompt = true), marker.copy(kind = SkipSegment.Kind.PREVIEW))) {
                assertFalse(allowed(markers = safe.copy(segments = listOf(other))))
            }
            for (other in listOf(stop.copy(hasError = true), stop.copy(hasEnded = false),
                stop.copy(seekPending = true), stop.copy(isBuffering = true), stop.copy(seekLoad = 3),
                stop.copy(seekRevision = 9), stop.copy(durationMs = 1_723_700),
                stop.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))) assertFalse(allowed(other))
            for (other in listOf(null, prior.copy(isPaused = true), prior.copy(hasError = true),
                prior.copy(seekPending = true), prior.copy(isBuffering = true), prior.copy(positionMs = 1_675_000),
                prior.copy(positionMs = 1_700_000))) assertFalse(allowed(played = other))
        }
    }

    @Test fun aLateDropoutRetriesOnceThenOffersNextAndTracksTheSwitch() {
        assertEquals(EpisodeStopAction.REFRESH, episodeStopAction(hasNext = true, cleanStop = false, forced = false))
        assertEquals(EpisodeStopAction.REFRESH, episodeStopAction(hasNext = true, cleanStop = false, forced = true))
        assertEquals(EpisodeStopAction.RETIRE, episodeStopAction(hasNext = false, cleanStop = true, forced = true))
        assertEquals(EpisodeStopAction.NEXT, episodeStopAction(hasNext = true, cleanStop = true, forced = true))
        assertEquals(EpisodeStopAction.NEXT, episodeStopAction(hasNext = true, cleanStop = true, forced = false))
        assertEquals(EpisodeRecoveryPanel.RECONNECTING, episodeRecoveryPanel(false, true, false))
        assertEquals(EpisodeRecoveryPanel.NEXT, episodeRecoveryPanel(false, false, true))
        assertEquals(EpisodeRecoveryPanel.SWITCHING, episodeRecoveryPanel(true, false, false))
        assertEquals(EpisodeRecoveryPanel.NEXT, episodeRecoveryPanel(false, false, true))
        assertEquals(EpisodeRecoveryPanel.SOURCES, episodeRecoveryPanel(false, false, false))
    }

    @Test fun anEndCannotAuthorizeTheNextLoadAnotherSeekOrRecovery() {
        assertTrue(end.stillEnded(end))
        val skipToEnd = end.copy(seekTargetMs = end.durationMs, seekPending = true)
        assertTrue(skipToEnd.stillEnded(skipToEnd))
        assertTrue(skipToEnd.stillEnded(end))
        assertFalse(skipToEnd.stillEnded(skipToEnd.copy(seekTargetMs = end.durationMs - 1)))
        for (changed in listOf(end.copy(seekLoad = 3), end.copy(seekRevision = 2), end.copy(hasEnded = false),
            end.copy(hasError = true), end.copy(seekPending = true), end.copy(durationMs = 0))) {
            assertFalse(end.stillEnded(changed))
        }
    }

    @Test fun theCurrentMountMustMatchTheRouteSelectionAndUnambiguousCoordinates() {
        val current = Episode("first", "First", 1, 1)
        val detail = MetaDetail("tt1001", MediaType.SERIES, "Series", videos = listOf(current, next))
        val video = Playable("https://media.invalid/a", "Series", watchPartyVideoId = "first",
            mediaRef = MediaRef(true, imdb = detail.id, season = 1, episode = 1))
        assertTrue(video.matchesEndSelection(detail, "first"))
        assertTrue(video.copy(watchPartyVideoId = null).matchesEndSelection(detail, "first"))
        assertFalse(video.matchesEndSelection(detail, "second"))
        assertFalse(video.copy(isTrailer = true).matchesEndSelection(detail, "first"))
        assertFalse(video.copy(isLive = true).matchesEndSelection(detail, "first"))
        assertFalse(video.copy(watchPartyVideoId = null, mediaRef = null).matchesEndSelection(detail, "first"))
        assertFalse(video.matchesEndSelection(detail.copy(videos = listOf(current, current)), "first"))
        assertFalse(video.matchesEndSelection(detail.copy(videos = listOf(current.copy(episode = 5))), "first"))
        assertFalse(video.matchesEndSelection(detail.copy(type = MediaType.MOVIE), "first"))
    }

    @Test fun anExplicitEpisodeIdMustBelongToThisShowAndSlotOnBothSidesOfTheHandoff() {
        val detail = MetaDetail("tt1234567", MediaType.SERIES, "Series")
        for ((id, valid) in listOf("first" to true, "tt1234567:1:1" to true, "tt7654321:1:1" to false,
            "tt1234567:4:7" to false, "tt1234567" to false)) {
            val episode = Episode(id, "First", 1, 1)
            val video = Playable("https://media.invalid/a", "Series", watchPartyVideoId = id,
                mediaRef = MediaRef(true, imdb = detail.id, season = 1, episode = 1))
            assertEquals(id, valid, video.matchesEndSelection(detail.copy(videos = listOf(episode, next)), id))
        }
        for ((id, valid) in listOf("second" to true, "tt1234567:1:2" to true, "tt7654321:1:2" to false,
            "tt1234567:4:7" to false, "tt1234567" to false)) {
            val destination = next.copy(id = id)
            assertEquals(id, valid, detail.copy(videos = listOf(destination)).acceptsEndDestination(destination))
            assertFalse(detail.copy(videos = listOf(destination, next)).acceptsEndDestination(destination))
        }
    }

    @Test fun rawHintsAndMalformedIdentifiersCannotBecomeAutomaticAfterProjection() {
        fun accepts(id: String, key: String, hints: String): Boolean {
            val json = """
                {"metaItems":[{"content":{"type":"Ready","content":{"id":"tt1234567","type":"series","name":"show",
                 "videos":[{"id":"$id","season":1,"episode":2,"title":"Second","$key":$hints}]}}}]}
            """.trimIndent()
            val parsed = requireNotNull(com.vortx.android.engine.EngineState.parseMetaDetail(json))
            return parsed.acceptsEndDestination(parsed.videos.single())
        }
        for (key in listOf("behaviorHints", "behavior_hints")) {
            val id = "tt1234567:1:2"
            assertTrue(accepts(id, key, """{"season":1,"episode":2,"parentId":"tt1234567"}"""))
            assertTrue(accepts("opaque", key, "{}"))
            assertTrue(accepts("tt1234567:2", key, "{}"))
            assertFalse(accepts("tt1234567:4", key, "{}"))
            assertFalse(accepts(id, key, """{"season":4,"episode":7}"""))
            assertFalse(accepts(id, key, """{"parentId":"tt7654321"}"""))
            for (flag in listOf("live", "isLive", "isScheduled", "hasScheduledVideos", "is_live", "is_scheduled", "has_scheduled_videos")) {
                assertFalse(accepts(id, key, """{"$flag":true}"""))
                assertTrue(accepts(id, key, """{"$flag":false}"""))
            }
            assertFalse(accepts(id, key, "true"))
            assertFalse(accepts("tt7654321:1:2:extra", key, "{}"))
        }
    }

    @Test fun anAbsoluteNumberAloneCannotProveAnEpisodeInAMultiSeasonCatalogue() {
        val candidate = next.copy(id = "kitsu:12:2")
        val detail = MetaDetail("kitsu:12", MediaType.SERIES, "Series", videos = listOf(candidate))
        assertTrue(detail.acceptsEndDestination(candidate))
        val other = Episode("kitsu:12:2:1", "New season", 2, 1)
        assertFalse(detail.copy(videos = listOf(candidate, other)).acceptsEndDestination(candidate))
    }

    @Test fun anOpaqueEpisodeIdCannotOverrideConflictingSeriesIdentity() {
        val row = Episode("first", "First", 1, 1)
        val detail = MetaDetail("tt1001", MediaType.SERIES, "Series", videos = listOf(row, next))
        val ref = MediaRef(true, imdb = "tt9999", tmdb = 99, season = 1, episode = 1)
        val video = Playable("https://media.invalid/a", "Series", watchPartyVideoId = row.id, mediaRef = ref)
        assertFalse(video.matchesEndSelection(detail, row.id))
        for (id in listOf("tmdb:10", "tmdb:tv:10", "10", "tmdb:movie:99")) {
            assertFalse(id, video.matchesEndSelection(detail.copy(id = id), row.id))
        }
        assertTrue(video.matchesEndSelection(detail.copy(id = "tmdb:tv:99"), row.id))
        assertTrue(video.copy(watchPartyVideoId = null).matchesEndSelection(detail.copy(id = "tmdb:tv:99"), row.id))
        assertTrue(video.copy(mediaRef = ref.copy(imdb = null)).matchesEndSelection(detail, row.id))
    }

    @Test fun aRecoveredSeriesRequiresTheMountedEffectiveIdAndTheOriginalCatalogue() {
        val row = Episode("first", "First", 1, 1)
        val detail = MetaDetail("tt1001", MediaType.SERIES, "Series", videos = listOf(row, next))
        val context = PlaybackContext(PlaybackContext.Owner("viewer", false), detail.id, row.id, "series", 1, 1,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null))
        val video = Playable("https://media.invalid/a", "Series", watchPartyVideoId = row.id,
            playbackContext = context, mediaRef = MediaRef(true, tmdb = 99, season = 1, episode = 1))
        assertTrue(video.matchesEndSelection(detail, row.id, "tmdb:tv:99"))
        assertFalse(video.matchesEndSelection(detail, row.id, "tmdb:tv:98"))
        assertFalse(video.matchesEndSelection(detail, row.id, "tt0002"))
        assertFalse(video.copy(playbackContext = null).matchesEndSelection(detail, row.id, "tmdb:tv:99"))
        assertFalse(video.matchesEndSelection(detail.copy(id = "tt2001"), row.id, "tmdb:tv:99"))
        assertFalse(video.copy(playbackContext = context.copy(hasExplicitSeason = false)).matchesEndSelection(detail, row.id))
    }

    @Test fun replayRevokesAnUnclaimedEndAndCannotDisturbAnInFlightReplacement() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val mount = coordinator.replaceOuterSession()
        val state = PlayerSourceSwitchState(mount, Playable("https://media.invalid/one", "One"), null)
        assertTrue(coordinator.offerEpisodeHandoff(mount))
        assertFalse(coordinator.offerEpisodeHandoff(mount))
        coordinator.withdrawEpisodeHandoff(mount)
        assertNull(coordinator.beginEpisodeRequest(state, next, fromEnd = true))
        assertTrue(coordinator.offerEpisodeHandoff(mount))
        val advance = requireNotNull(coordinator.beginEpisodeRequest(state, next, fromEnd = true))
        coordinator.withdrawEpisodeHandoff(mount)
        assertTrue(coordinator.isCurrent(advance))
        val other = coordinator.replaceOuterSession()
        assertTrue(coordinator.offerEpisodeHandoff(other))
        coordinator.withdrawEpisodeHandoff(mount)
        assertNotNull(coordinator.beginEpisodeRequest(state.copy(outerSessionId = other), next, fromEnd = true))
    }

    @Test fun exactDestinationAndMetadataAreRecheckedAtTheAction() {
        assertTrue(next.sameEndDestination(next.copy()))
        for (other in listOf(null, next.copy(id = "another"), next.copy(title = "later"), next.copy(episode = 3),
            next.copy(hasExplicitEpisode = false), next.copy(released = "invalid"))) {
            assertFalse(next.sameEndDestination(other))
        }
    }
}
