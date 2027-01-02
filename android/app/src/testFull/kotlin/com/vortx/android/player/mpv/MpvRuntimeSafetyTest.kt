package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.EngineFailureCoordinator
import com.vortx.android.player.EngineFailureResolution
import com.vortx.android.player.EngineFallbackReason
import com.vortx.android.player.PlayerState
import com.vortx.android.player.requestEngineFallback
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MpvRuntimeSafetyTest {
    @Test fun aLoadedMatroskaCacheFrontierIsNotAFileLengthEvenWhenDurationArrivedFirst() {
        val source = Playable("https://fixture.invalid/show", "Show", expectedDurationMs = 700_000L)
        for (format in listOf("matroska,webm", "mkv", "webm")) for (early in listOf(false, true)) {
            val facts = mapOf("file-format" to format, "demuxer-cache-state" to """{"eof":false}""")
            val identity = MpvMetadataLoadIdentity().apply { begin(7L); commandReturned(7L, 41L); started(41L) }
            val prior = MpvDurationEvidence()
            assertTrue(identity.acceptsClock(7L))
            if (early) prior.observe(29_953L, 0L)
            identity.loaded()
            val input = MpvPlayer.readAheadDuration(29.953, 29.950, facts::get) ?: prior
            if (!early) input.observe(29_953L, 0L)
            val atCut = PlayerState(positionMs = 29_900L, durationMs = 29_953L,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            val sample = input.publishDuration(atCut, 29_953L, source.expectedDurationMs, 0L)
            assertTrue(sample.durationEstimated)
            assertEquals(700_000L, sample.durationMs)
            assertEquals(29_953L, input.provisionalMs)
            assertFalse(sample.canPublishMpvEnd(source))
            fun confirm(offset: Long, seconds: Double, position: Long): Long? {
                val packet = facts + mapOf("file-size" to "900000", "stream-pos" to offset.toString(),
                    "duration" to seconds.toString(), "time-pos" to (position / 1000.0).toString(),
                    "demuxer-cache-time" to seconds.toString(), "demuxer-cache-state" to """{"eof":true}""")
                identity.observeFileEnd(7L, { 41L }, packet::get)
                return input.confirmEnd(position, identity.readToEnd(7L, requireFinalPacket = true))
            }
            assertNull(confirm(40_000L, 29.953, atCut.positionMs))
            input.observe(699_988L, 699_800L)
            assertEquals(699_988L, confirm(899_995L, 699.988, 699_800L))
            val complete = input.publishDuration(sample.copy(positionMs = 699_800L), 699_988L, source.expectedDurationMs, 0L)
            assertFalse(complete.durationEstimated)
            assertTrue(complete.reachedMpvEnd(source))
        }
    }

    @Test fun aCacheEofAloneCannotPromoteAPartialReadOrAMissingHeader() {
        fun read(sample: Double? = 29.953, cache: Double? = 29.95, format: String = "mkv",
                 eof: String? = """{"eof":true}""", size: String? = "900000", offset: String? = "900000") =
            MpvPlayer.readAheadDuration(sample, cache, mapOf("file-format" to format,
                "demuxer-cache-state" to eof, "file-size" to size, "stream-pos" to offset)::get)
        assertNull(read())
        assertNull(read(offset = "899995"))
        assertNull(read(cache = 7.0))
        assertNull(read(cache = null))
        assertNull(read(cache = Double.NaN))
        assertNull(read(sample = 0.5, cache = -0.1))
        for (format in listOf("mp4", "hls", "mpegts")) assertNull(read(format = format, eof = null))
        for (input in listOf(read(sample = null), read(eof = null), read(eof = """{"eof-cached":true,"eof":false}"""),
            read(offset = "420000"), read(offset = "900001"), read(offset = null), read(size = null),
            read(size = "0"), read(size = "unknown"), read(cache = 28.953, eof = null))) {
            val evidence = requireNotNull(input)
            val partial = evidence.publishDuration(PlayerState(positionMs = 29_900L), 29_953L, 700_000L, 0L)
            assertTrue(partial.durationEstimated)
            assertNull(evidence.confirmEnd(29_900L, readToEnd = false))
        }
    }

    @Test
    fun decoderClearingTheDurationDoesNotDiscardTheLoadedOrMeasuredLength() {
        val evidence = MpvDurationEvidence()
        val state = PlayerState(durationMs = 1_860_000L)
        val held = evidence.publishDuration(state, 0L, 0L, 0L)
        assertEquals(state.durationMs, held.durationMs)
        assertFalse(held.durationEstimated)
        assertEquals(1_866_000L, evidence.publishDuration(held, 0L, 0L, 1_866_000L).durationMs)
    }

    @Test
    fun anEarlyReadAheadClockCannotBecomeAHeaderAfterAResumeToACutFile() {
        val evidence = MpvDurationEvidence()
        evidence.loadedDuration(29_953L)
        evidence.observe(619_647L, 600_000L)
        val sample = evidence.publishDuration(PlayerState(positionMs = 619_500L), 619_647L, 700_000L, 0L)
        assertTrue(sample.durationEstimated)
        assertEquals(700_000L, sample.durationMs)
        assertNull(evidence.confirmEnd(619_500L, readToEnd = false))
    }

    @Test
    fun overrunCanSampleTheLastPacketWithoutAdmittingAnEstimatedEnd() {
        val evidence = MpvDurationEvidence().apply {
            loadedDuration(29_953L)
            observe(699_988L, 696_083L)
        }
        val state = PlayerState(positionMs = 696_083L, durationMs = 700_000L, durationEstimated = true,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        assertEquals(699_638L, evidence.tailSeekMs(state, 700_000L) { true })
        assertNull(evidence.tailSeekMs(state, 700_000L) { false })
        assertNull(evidence.tailSeekMs(state, 686_000L) { true })
        assertNull(evidence.tailSeekMs(state.copy(durationEstimated = false), 700_000L) { true })
        assertNull(evidence.tailSeekMs(state.copy(positionMs = 620_000L), 700_000L) { true })
        assertNull(evidence.tailSeekMs(state.copy(positionMs = 699_850L), 700_000L) { true })
        assertNull(evidence.confirmEnd(699_638L, readToEnd = false))
        assertFalse(state.copy(seekPending = true, seekTargetMs = 700_000L)
            .canPublishMpvEnd(Playable("https://fixture.invalid/episode.mkv", "Episode")))
    }

    @Test
    fun movingOrLateDurationCannotRetireRecoveryOrPublishADroppedEpisodeAsFinished() {
        val show = Playable("https://fixture.invalid/show.mkv", "Show")
        val cut = PlayerState(positionMs = 314_000L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        for (earlySamples in listOf(listOf(0L, 14_000L, 90_000L, 218_000L), emptyList())) {
            val duration = MpvDurationEvidence()
            for (sample in earlySamples) duration.observe(sample, (sample - 2_000L).coerceAtLeast(0L))
            duration.observe(314_100L, cut.positionMs)
            duration.observe(0L, cut.positionMs)
            assertEquals(314_100L, duration.provisionalMs)
            assertNull(duration.confirmEnd(cut.positionMs, readToEnd = false))
            assertFalse(cut.canPublishMpvEnd(show))
            assertFalse(cut.reachedMpvEnd(show))
            for (failed in listOf(true, false)) {
                val coordinator = EngineFailureCoordinator<PlayerState>()
                val check = requireNotNull(coordinator.beginAudioCheck())
                val terminal = cut.copy(hasEnded = cut.canPublishMpvEnd(show), hasError = !cut.canPublishMpvEnd(show))
                assertEquals(EngineFailureResolution.None, coordinator.onTerminal(terminal, cut.reachedMpvEnd(show)))
                val failure = EngineFallbackReason.AUDIO_OUTPUT_FAILED.takeIf { failed }
                val result = coordinator.completeOpportunity(check, failure)
                if (failure != null) assertEquals(EngineFailureResolution.Demote(failure), result)
                else assertEquals(EngineFailureResolution.CommitTerminal(cut.copy(hasError = true)), result)
            }
        }
    }

    @Test
    fun measuredInputCanFinishAnEpisodeShorterThanTheCatalogueButAGrowingLengthCannot() {
        val source = Playable("https://fixture.invalid/episode.mkv", "Episode", expectedDurationMs = 3_600_000L)
        val evidence = MpvDurationEvidence()
        evidence.noDeclaredLength()
        val opening = evidence.publishDuration(PlayerState(), 0L, source.expectedDurationMs, 0L)
        assertTrue(opening.durationEstimated)
        assertEquals(source.expectedDurationMs, opening.durationMs)
        evidence.observe(20_000L, 10_000L)
        evidence.observe(2_580_000L, 2_579_800L)
        val current = PlayerState(positionMs = 2_579_800L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val estimate = evidence.publishDuration(current, 2_580_000L, source.expectedDurationMs, 0L)
        assertTrue(estimate.durationEstimated)
        assertEquals(source.expectedDurationMs, estimate.durationMs)
        assertFalse(estimate.canPublishMpvEnd(source))
        assertFalse(estimate.copy(positionMs = estimate.durationMs, seekPending = true,
            seekTargetMs = estimate.durationMs).canPublishMpvEnd(source))
        assertNull(evidence.confirmEnd(current.positionMs, readToEnd = false))
        assertNull(evidence.confirmEnd(1_290_000L, readToEnd = true))
        val complete = requireNotNull(evidence.confirmEnd(current.positionMs, readToEnd = true))
        val finished = evidence.publishDuration(estimate, complete, source.expectedDurationMs, 0L)
        assertFalse(finished.durationEstimated)
        assertEquals(2_580_000L, finished.durationMs)
        assertTrue(finished.reachedMpvEnd(source))
    }

    @Test fun aSecondClockDoesNotProveTheFileWasCompleteWithoutItsBytes() {
        val check = MpvEndCheck(700_000L, 0L).also { it.seekRevision = 6L }
        val end = PlayerState(seekLoad = 5, seekRevision = 6, seekLandingMs = check.resumeMs,
            positionMs = 700_000L, durationMs = 977_000L, durationEstimated = true)
        val input = MpvDurationEvidence()
        fun accepted() = check.confirms(end, 977_000L, input.missingTail, input.readAllBytes)
        input.opened(null)
        assertFalse(accepted())
        assertTrue(check.confirms(end, 760_000L, input.missingTail, input.readAllBytes))
        input.opened(100_000L)
        input.readTo(45_000L)
        assertFalse(accepted())
        assertFalse(check.confirms(end, 700_000L, input.missingTail, input.readAllBytes))
        input.readTo(99_995L)
        assertFalse(accepted())
        input.readTo(100_000L)
        assertTrue(accepted())
        assertFalse(check.confirms(end.copy(seekRevision = 7), 977_000L, false, true))
        assertFalse(check.confirms(end.copy(seekLandingMs = end.positionMs), 977_000L, false, true))
        assertFalse(check.confirms(end.copy(durationEstimated = false), 977_000L, false, true))
    }

    @Test
    fun aLongHeaderCanBeCorrectedByReadAheadWellBeforeTheLastPicture() {
        for ((header, at) in listOf(697_880L to 678_629L, 692_980L to 676_546L, 695_046L to 676_500L)) {
            val resume = MpvDurationEvidence()
            resume.loadedDuration(header)
            resume.observe(header, 676_000L)
            resume.observe(700_034L, at)
            assertEquals(0L, resume.provisionalMs)
            for (corrected in listOf(at, header / 2)) {
                val clock = MpvDurationEvidence()
                clock.observe(header, 0L)
                clock.observe(700_034L, corrected)
                clock.observe(700_034L, 699_879L)
                assertEquals(0L, clock.provisionalMs)
            }
        }
    }

    @Test
    fun anUnboundedOrLateClockStillNeedsEvidenceOfTheEnd() {
        for ((first, position) in listOf(692_980L to 689_000L, 90_000L to 0L, 692_980L to 633_000L)) {
            val clock = MpvDurationEvidence()
            clock.observe(first, position)
            val sample = first + 2_500L
            clock.observe(sample, if (position == 0L) first / 2 else first)
            assertEquals(sample, clock.provisionalMs)
            assertNull(clock.confirmEnd(sample, false))
        }
        val growing = MpvDurationEvidence()
        growing.observe(692_980, 0)
        repeat(15) { growing.observe(693_000L + it * 1_000L, 692_900L + it * 1_000L) }
        assertEquals(707_000L, growing.provisionalMs)
        assertNull(growing.confirmEnd(707_000, false))
    }

    @Test
    fun aRepeatedCutWithoutAFileSizeCannotShortenAKnownEpisode() {
        val input = MpvDurationEvidence()
        input.opened(null)
        val check = MpvEndCheck(676_000L, 0L).also { it.seekRevision = 6 }
        val cut = PlayerState(seekLoad = 5, seekRevision = 6, seekLandingMs = check.resumeMs,
            positionMs = 676_000L, durationMs = 700_000L)
        assertFalse(check.confirms(cut, 700_000L, input.missingTail))
        val known = MpvEndCheck(676_000L, 700_000L).also { it.seekRevision = 6 }
        assertFalse(known.confirms(cut.copy(durationMs = 0L), 700_000L, input.missingTail))
        assertFalse(known.confirms(cut.copy(durationMs = 676_000L), 0L, input.missingTail))
        val tail = MpvEndCheck(693_000L, 700_000L).also { it.seekRevision = 6 }
        val end = cut.copy(positionMs = 693_000L, seekLandingMs = tail.resumeMs)
        assertTrue(tail.confirms(end, 700_000L, input.missingTail))
        assertFalse(tail.confirms(end.copy(positionMs = 692_999L), 700_000L, input.missingTail))
    }

    @Test
    fun onlyARepeatedEndAfterTheReopenedClockCanConfirmAnUnstatedLength() {
        val check = MpvEndCheck(700_000L, 0L)
        val end = PlayerState(seekLoad = 5, seekRevision = 6, seekLandingMs = check.resumeMs, positionMs = 700_000L)
        assertFalse(check.confirms(end, 700_000L, false))
        check.seekRevision = 6
        assertTrue(check.confirms(end, 700_000L, false))
        assertTrue(check.confirms(end.copy(positionMs = 702_000L), 700_000L, false))
        assertFalse(check.confirms(end.copy(positionMs = 702_001L), 700_000L, false))
        assertFalse(check.confirms(end.copy(seekRevision = 7), 700_000L, false))
        assertFalse(check.confirms(end.copy(seekLandingMs = 700_000L), 700_000L, false))
        assertFalse(check.confirms(end.copy(durationMs = 900_000L), 700_000L, false))
        assertFalse(check.confirms(end, 900_000L, false))
        val input = MpvDurationEvidence()
        input.opened(100_000L)
        input.readTo(96_500L)
        assertFalse(check.confirms(end, 700_000L, input.missingTail))
        input.readTo(99_995L)
        assertTrue(check.confirms(end, 700_000L, input.missingTail))
    }

    @Test
    fun aStableLengthSurvivesRoundingAndAClearOnAFreshLoad() {
        val duration = MpvDurationEvidence()
        duration.observe(700_000L, 0L)
        duration.observe(700_100L, 699_900L)
        duration.observe(0L, 699_900L)
        assertEquals(0L, duration.provisionalMs)
        val source = Playable("https://fixture.invalid/show.mkv", "Show")
        val state = PlayerState(positionMs = 699_900L, durationMs = 700_100L,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        assertTrue(state.reachedMpvEnd(source))
        for (stale in listOf(state.copy(isPaused = true), state.copy(hasEnded = true), state.copy(hasError = true),
            state.copy(engineFallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED))) {
            assertFalse(stale.reachedMpvEnd(source))
            assertFalse(stale.canPublishMpvEnd(source))
        }
        assertFalse(state.copy(seekPending = true, seekTargetMs = null).reachedMpvEnd(source))
    }

    @Test
    fun liveDisconnectKeepsRecoveryOpenEvenAtTheEndOfThePlaylist() {
        val channel = Playable("https://fixture.invalid/channel", "Live", isLive = true)
        for (duration in listOf(0L, 15_000L)) {
            val state = PlayerState(positionMs = 15_000L, durationMs = duration,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            val coordinator = EngineFailureCoordinator<PlayerState>()
            val check = requireNotNull(coordinator.beginAudioCheck())
            val terminal = state.copy(hasEnded = true)
            assertEquals(EngineFailureResolution.None, coordinator.onTerminal(terminal, state.reachedMpvEnd(channel)))
            assertEquals(EngineFailureResolution.Demote(EngineFallbackReason.AUDIO_OUTPUT_FAILED),
                coordinator.completeOpportunity(check, EngineFallbackReason.AUDIO_OUTPUT_FAILED))
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun terminalUsesThePendingSeekTargetAndNeverRetiresAudioForALostConnection() {
        val source = Playable("https://fixture.invalid/show", "Show", expectedDurationMs = 2_700_000L)
        val middle = PlayerState(positionMs = 800_000L, durationMs = 2_700_000L,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val end = middle.copy(positionMs = 2_699_900L)
        assertFalse(middle.reachedMpvEnd(source))
        assertFalse(end.reachedMpvEnd(null))
        assertFalse(end.copy(startupEvidence = PlaybackStartupEvidence.AWAITING).reachedMpvEnd(source))
        assertTrue(end.reachedMpvEnd(source))
        assertTrue(middle.copy(seekPending = true, seekTargetMs = end.positionMs).reachedMpvEnd(source))
        assertFalse(end.copy(seekPending = true, seekTargetMs = 0L).reachedMpvEnd(source))
        val coordinator = EngineFailureCoordinator<PlayerState>()
        val token = requireNotNull(coordinator.beginAudioCheck())
        val verdict = middle.copy(hasEnded = true)
        assertEquals(EngineFailureResolution.None, coordinator.onTerminal(verdict, middle.reachedMpvEnd(source)))
        assertEquals(EngineFailureResolution.Demote(EngineFallbackReason.AUDIO_OUTPUT_FAILED),
            coordinator.completeOpportunity(token, EngineFallbackReason.AUDIO_OUTPUT_FAILED))
    }

    @Test
    fun acceptedEofRetiresQueuedAndRunningAudioChecksUntilTheNextLoad() =
        runTest(StandardTestDispatcher()) {
            for (started in listOf(false, true)) {
                val coordinator = EngineFailureCoordinator<PlayerState>()
                val events = mutableListOf<EngineFailureResolution<PlayerState>>()
                val publish: (EngineFailureResolution<PlayerState>) -> Unit = {
                    if (it !== EngineFailureResolution.None) events.add(it)
                }
                val eof = PlayerState(hasEnded = true, seekLoad = 1, seekRevision = 3, seekPending = true)
                val gate = MpvTerminalGate { ended, error, buffering, terminal ->
                    if (!terminal) coordinator.reset()
                    else publish(coordinator.onTerminal(eof.copy(hasEnded = ended, hasError = error,
                        isBuffering = buffering), endOfFile = ended))
                }
                gate.beginFirstLoad()
                val finish = CompletableDeferred<Unit>()
                val pending = launchMpvAudioCheck(null, coordinator, publish) { token ->
                    check(started)
                    finish.await()
                    publish(coordinator.completeOpportunity(token, EngineFallbackReason.AUDIO_OUTPUT_FAILED))
                } ?: error("audio check refused")
                if (started) runCurrent()
                assertTrue(pending.isActive)

                gate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF))
                assertEquals(listOf(EngineFailureResolution.CommitTerminal(eof)), events)
                assertNull(launchMpvAudioCheck(pending, coordinator, publish) { error("late rearm") })
                runCurrent()
                assertEquals(1, events.size)

                gate.beginReplacementLoad()
                gate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF)) // retiring entry
                gate.onSourceStarted()
                finish.complete(Unit)
                runCurrent()
                assertTrue(pending.isCompleted)
                assertEquals(1, events.size)
                val replacement = launchMpvAudioCheck(null, coordinator, publish) { token ->
                    publish(coordinator.completeOpportunity(token, EngineFallbackReason.AUDIO_OUTPUT_FAILED))
                } ?: error("next file needs its own audio check")
                runCurrent()
                assertTrue(replacement.isCompleted)
                gate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF))
                assertEquals(listOf(EngineFailureResolution.CommitTerminal(eof),
                    EngineFailureResolution.Demote(EngineFallbackReason.AUDIO_OUTPUT_FAILED)), events)
            }
        }

    @Test
    fun eofRetiresEveryAudioTokenButStillWaitsForSurfaceAndSubtitleSafety() {
        val eof = PlayerState(hasEnded = true)
        for (failure in listOf(null, EngineFallbackReason.SURFACE_ATTACH_FAILED,
            EngineFallbackReason.SUBTITLE_RETIREMENT_UNCONFIRMED)) {
            val coordinator = EngineFailureCoordinator<PlayerState>()
            val first = requireNotNull(coordinator.beginAudioCheck())
            val safety = coordinator.beginOpportunity()
            val second = requireNotNull(coordinator.beginAudioCheck())
            assertEquals(EngineFailureResolution.None, coordinator.onTerminal(eof, endOfFile = true))
            assertNull(coordinator.beginAudioCheck())
            for (token in listOf(first, second))
                assertEquals(EngineFailureResolution.None,
                    coordinator.completeOpportunity(token, EngineFallbackReason.AUDIO_OUTPUT_FAILED))
            val expected = if (failure == null) EngineFailureResolution.CommitTerminal(eof)
                else EngineFailureResolution.Demote(failure)
            assertEquals(expected, coordinator.completeOpportunity(safety, failure))
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun replacingAudioCheckBeforeDispatchKeepsErrorHeldUntilTheSuccessorDecides() =
        runTest(StandardTestDispatcher()) {
            for (failure in listOf(null, EngineFallbackReason.AUDIO_OUTPUT_FAILED)) {
                val coordinator = EngineFailureCoordinator<PlayerState>()
                val failureState = PlayerState(hasError = true)
                val events = mutableListOf<EngineFailureResolution<PlayerState>>()
                val publish: (EngineFailureResolution<PlayerState>) -> Unit = { events.add(it) }
                val first = launchMpvAudioCheck(null, coordinator, publish) {
                    error("cancelled check must never start")
                } ?: error("audio check refused")
                assertEquals(EngineFailureResolution.None, coordinator.onTerminal(failureState))

                val finish = CompletableDeferred<Unit>()
                val second = launchMpvAudioCheck(first, coordinator, publish) { token ->
                    try {
                        finish.await()
                    } finally {
                        publish(coordinator.completeOpportunity(token, failure))
                    }
                } ?: error("replacement check refused")
                runCurrent()
                assertTrue(first.isCancelled && first.isCompleted)
                assertTrue(second.isActive)
                assertTrue(events.isEmpty())

                finish.complete(Unit)
                runCurrent()
                assertTrue(second.isCompleted)
                val expected = if (failure == null) EngineFailureResolution.CommitTerminal(failureState)
                    else EngineFailureResolution.Demote(failure)
                assertEquals(listOf(expected), events)
                assertEquals(EngineFailureResolution.None, coordinator.onTerminal(failureState))
            }
        }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun cancellingTheOnlyQueuedCheckReleasesErrorUnlessTheSourceWasReset() =
        runTest(StandardTestDispatcher()) {
            for (reset in listOf(false, true)) {
                val coordinator = EngineFailureCoordinator<PlayerState>()
                val failureState = PlayerState(hasError = true)
                val events = mutableListOf<EngineFailureResolution<PlayerState>>()
                val check = launchMpvAudioCheck(null, coordinator, { events.add(it) }) {
                    error("cancelled check must never start")
                } ?: error("audio check refused")
                assertEquals(EngineFailureResolution.None, coordinator.onTerminal(failureState))
                if (reset) coordinator.reset()
                check.cancel()
                runCurrent()
                assertTrue(check.isCancelled && check.isCompleted)
                if (reset) {
                    assertTrue(events.isEmpty())
                    assertEquals(EngineFailureResolution.CommitTerminal(failureState), coordinator.onTerminal(failureState))
                } else {
                    assertEquals(listOf(EngineFailureResolution.CommitTerminal(failureState)), events)
                    assertEquals(EngineFailureResolution.None, coordinator.onTerminal(failureState))
                }
            }
        }

    @Test
    fun `audio health remains pending until an observed track list proves audio presence`() {
        assertEquals(
            MpvAudioTrackListHealthAction.PENDING_TRACK_LIST,
            mpvAudioTrackListHealthAction(
                trackListObserved = false,
                hasAudioTrack = false,
                timedOut = false,
            ),
        )
        assertEquals(
            MpvAudioTrackListHealthAction.CHECK_AUDIO_OUTPUT,
            mpvAudioTrackListHealthAction(
                trackListObserved = true,
                hasAudioTrack = true,
                timedOut = false,
            ),
        )
    }

    @Test
    fun `audio health accepts no audio only after a valid track list arrival`() {
        assertEquals(
            MpvAudioTrackListHealthAction.NO_AUDIO_TRACK,
            mpvAudioTrackListHealthAction(
                trackListObserved = true,
                hasAudioTrack = false,
                timedOut = false,
            ),
        )
        assertEquals(
            MpvAudioTrackListHealthAction.UNAVAILABLE,
            mpvAudioTrackListHealthAction(
                trackListObserved = false,
                hasAudioTrack = false,
                timedOut = true,
            ),
        )
    }

    @Test
    fun `stale generation track list cannot rearm audio health`() {
        assertFalse(
            shouldRearmMpvAudioHealthForTrackList(
                loadedGeneration = 9L,
                callbackGeneration = 8L,
                trackListPreviouslyObserved = false,
                trackListPreviouslyHadAudio = false,
                hasAudioTrack = true,
            ),
        )
    }

    @Test
    fun `audio arrival rearms once then preserves one recovery limit`() {
        assertTrue(
            shouldRearmMpvAudioHealthForTrackList(
                loadedGeneration = 9L,
                callbackGeneration = 9L,
                trackListPreviouslyObserved = true,
                trackListPreviouslyHadAudio = false,
                hasAudioTrack = true,
            ),
        )
        assertFalse(
            shouldRearmMpvAudioHealthForTrackList(
                loadedGeneration = 9L,
                callbackGeneration = 9L,
                trackListPreviouslyObserved = true,
                trackListPreviouslyHadAudio = true,
                hasAudioTrack = true,
            ),
        )
        assertEquals(
            MpvAudioOutputHealthAction.RETRY_DECODED_STEREO,
            mpvAudioOutputHealthAction(true, null, null, recoveryAttempted = false),
        )
        assertEquals(
            MpvAudioOutputHealthAction.FAIL_SOURCE,
            mpvAudioOutputHealthAction(true, null, null, recoveryAttempted = true),
        )
    }

    @Test
    fun `audio health ignores files without an audio track`() {
        assertEquals(
            MpvAudioOutputHealthAction.NONE,
            mpvAudioOutputHealthAction(false, null, null, recoveryAttempted = false),
        )
    }

    @Test
    fun `named ao or opened output channels prove audio output health`() {
        assertEquals(
            MpvAudioOutputHealthAction.NONE,
            mpvAudioOutputHealthAction(true, "audiotrack", null, recoveryAttempted = false),
        )
        assertEquals(
            MpvAudioOutputHealthAction.NONE,
            mpvAudioOutputHealthAction(true, null, 2, recoveryAttempted = false),
        )
    }

    @Test
    fun `missing ao retries once then fails source`() {
        assertEquals(
            MpvAudioOutputHealthAction.RETRY_DECODED_STEREO,
            mpvAudioOutputHealthAction(true, "null", 0, recoveryAttempted = false),
        )
        assertEquals(
            MpvAudioOutputHealthAction.FAIL_SOURCE,
            mpvAudioOutputHealthAction(true, null, null, recoveryAttempted = true),
        )
    }

    @Test
    fun `terminal first still resolves failed AO to exactly one engine demotion`() {
        val coordinator = EngineFailureCoordinator<PlayerState>()
        val opportunity = coordinator.beginOpportunity()
        val terminal = PlayerState(positionMs = 37_000L, hasError = true)
        assertEquals(EngineFailureResolution.None, coordinator.onTerminal(terminal))

        val aoVerdict = mpvAudioOutputHealthAction(
            hasAudioTrack = true,
            currentAo = null,
            outputChannelCount = null,
            recoveryAttempted = true,
        )
        val resolution = coordinator.completeOpportunity(
            opportunity,
            fallbackReason = if (aoVerdict == MpvAudioOutputHealthAction.FAIL_SOURCE) {
                EngineFallbackReason.AUDIO_OUTPUT_FAILED
            } else {
                null
            },
        )
        assertEquals(
            EngineFailureResolution.Demote(EngineFallbackReason.AUDIO_OUTPUT_FAILED),
            resolution,
        )
        val replacementState = terminal.requestEngineFallback(EngineFallbackReason.AUDIO_OUTPUT_FAILED)
        assertEquals(37_000L, replacementState.positionMs)
        assertFalse(replacementState.hasError)
        assertEquals(
            EngineFailureResolution.None,
            coordinator.onTerminal(terminal.copy(positionMs = 38_000L)),
        )
        assertEquals(
            EngineFailureResolution.None,
            coordinator.completeOpportunity(opportunity, EngineFallbackReason.AUDIO_OUTPUT_FAILED),
        )
    }

    @Test
    fun `teardown resets held audio opportunity before cancellation completion`() {
        val coordinator = EngineFailureCoordinator<PlayerState>()
        val opportunity = coordinator.beginOpportunity()
        val terminal = PlayerState(positionMs = 42_000L, hasError = true)
        assertEquals(EngineFailureResolution.None, coordinator.onTerminal(terminal))

        // Mirrors release(): reset the coordinator before cancelling the coroutine whose finally block
        // completes its held opportunity. That completion must not revive the pending terminal or demote.
        coordinator.reset()
        assertEquals(
            EngineFailureResolution.None,
            coordinator.completeOpportunity(opportunity, EngineFallbackReason.AUDIO_OUTPUT_FAILED),
        )
    }

    @Test
    fun `failure resolution obtained during teardown is not published`() {
        assertTrue(shouldPublishMpvFailureResolution(released = false))
        // Models a health job which woke naturally after release's CAS and obtained a coordinator
        // resolution before its cancellation was observed.
        assertFalse(shouldPublishMpvFailureResolution(released = true))
    }

    @Test
    fun `healthy AO explicitly releases pending genuine terminal`() {
        val coordinator = EngineFailureCoordinator<PlayerState>()
        val opportunity = coordinator.beginOpportunity()
        val terminal = PlayerState(positionMs = 19_000L, hasError = true)
        assertEquals(EngineFailureResolution.None, coordinator.onTerminal(terminal))

        val aoVerdict = mpvAudioOutputHealthAction(
            hasAudioTrack = true,
            currentAo = "audiotrack",
            outputChannelCount = 2,
            recoveryAttempted = false,
        )
        val resolution = coordinator.completeOpportunity(
            opportunity,
            fallbackReason = if (aoVerdict == MpvAudioOutputHealthAction.FAIL_SOURCE) {
                EngineFallbackReason.AUDIO_OUTPUT_FAILED
            } else {
                null
            },
        )
        assertEquals(EngineFailureResolution.CommitTerminal(terminal), resolution)
    }

    @Test
    fun `safe audio retry clears passthrough before reopening a stereo ao`() {
        assertEquals(
            listOf(
                "audio-spdif" to "",
                "audio-channels" to "stereo",
                "ao" to "audiotrack,opensles,",
                "aid" to "auto",
            ),
            safeMpvAudioRecoveryProperties(),
        )
    }

    @Test
    fun `frame capture rejects direct hwdec and permits readable decoders`() {
        assertFalse(canSafelyCaptureMpvFrame(null))
        assertFalse(canSafelyCaptureMpvFrame("mediacodec"))
        assertTrue(canSafelyCaptureMpvFrame("mediacodec-copy"))
        assertTrue(canSafelyCaptureMpvFrame("no"))
    }
}
