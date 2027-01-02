package com.vortx.android.player

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SeriesSourceSticky
import java.io.File
import java.util.concurrent.Executors
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The decoded-size check of an automatic binge pick at its first frame (Apple RC4). The incident's "1080p"
 * torrent decoded 640x480: a decoded class one or more rungs below the chosen floor rejects an automatic pick
 * once per advance, whatever its label claimed, and the player hops through its existing automatic source
 * switch. Manual picks, live and trailers do not acquire an automatic floor.
 */
class BingeQualityAdmissionTest {
    @Test fun aStableDirectHandoffStaysCoveredAndMutedUntilItsOwnPictureAndMainDecoderAgree() {
        val required = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val video = Playable("https://media.invalid/next", "Next", watchPartyVideoId = "two", mountIdentity = Any(),
            inheritedAudioIntent = required, bingeMeasuredHeight = 2160)
        val track = PlayerTrack(7, "Main", "eng", selected = true, fileAudio = true, channels = 2)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 7, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(track))
        val engine = Any()
        for (muted in listOf(false, true)) {
            val admission = PlayerMountAdmission(video, false, androidx.compose.runtime.mutableStateOf(null))
            val restored = mutableListOf<Boolean>()
            fun reveal(current: Any, state: PlayerState, terminal: Boolean) =
                admission.reveal(current, state, terminal, muted) { restored.add(it) }
            assertTrue(admission.initialMute(!muted))
            assertTrue(admission.pending.value)
            admission.audio = MountedAudioVerdict.ACCEPTED
            admission.checkedAudio(engine, frame.audioTracks)
            assertFalse(reveal(engine, frame, false))
            admission.pendingPicture = false
            assertFalse(reveal(engine, frame, true))
            assertFalse(reveal(Any(), frame, false))
            for (bad in listOf(frame.copy(metadata = PlaybackMetadata()), frame.copy(hasError = true), frame.copy(isBuffering = true),
                frame.copy(metadata = frame.metadata.copy(audioLanguage = "fr")),
                frame.copy(metadata = frame.metadata.copy(audioTrackId = 8)), frame.copy(seekPending = true),
                frame.copy(audioTracks = listOf(track.copy(fileAudio = false))),
                frame.copy(audioTracks = listOf(track.copy(title = "Commentary"))))) {
                assertFalse(admission.decoded(bad))
                assertFalse(reveal(engine, bad, false))
                assertTrue(admission.verifyingDecoder)
            }
            assertTrue(restored.isEmpty())
            assertTrue(reveal(engine, frame, false))
            assertEquals(listOf(muted), restored)
            assertFalse(admission.pending.value)
            assertFalse(reveal(engine, frame, false))
            assertTrue(admission.initialMute(muted))
            assertFalse(reveal(engine, frame, false))
            assertEquals(listOf(muted), restored)
            val explicit = PlayerMountAdmission(video.copy(userForcedSource = true, mountIdentity = Any()), false,
                androidx.compose.runtime.mutableStateOf(null))
            assertEquals(muted, explicit.initialMute(muted))
            assertFalse(explicit.verifyingDecoder)
            val next = PlayerMountAdmission(video.copy(mountIdentity = Any()), false,
                androidx.compose.runtime.mutableStateOf(null))
            assertTrue(next.initialMute(muted))
            assertTrue(next.verifyingDecoder)
            val ordinary = PlayerMountAdmission(video.copy(inheritedAudioIntent = null), false,
                androidx.compose.runtime.mutableStateOf(null))
            assertEquals(muted, ordinary.initialMute(muted))
            assertFalse(ordinary.verifyingDecoder)
        }
    }

    @Test fun missingTrackLanguageCanNeverLeaveAVerifiedNextEpisodeCovered() {
        for (language in listOf("en", "fr", null)) for (engineFrame in listOf(
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val intent = PlaybackAudioIntent(language, PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
            val clip = Playable("https://video.invalid/next", "Next", watchPartyVideoId = "two", mountIdentity = Any(),
                inheritedAudioIntent = intent, bingeMeasuredHeight = 2160)
            val engine = Any()
            val unknown = PlayerTrack(9, "Main", "und", selected = true, fileAudio = true, channels = 2)
            val tracks = listOf(unknown)
            val frame = PlayerState(startupEvidence = engineFrame, audioTracks = tracks,
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 9, audioLanguage = null,
                    audioCodec = "audio/aac", audioChannels = 2))
            val admission = PlayerMountAdmission(clip, false, androidx.compose.runtime.mutableStateOf(null))
            assertTrue(admission.initialMute(false))
            admission.pendingPicture = false
            admission.audio = inheritedAudioDecision(intent, tracks).verdict
            assertEquals(MountedAudioVerdict.ACCEPTED, admission.audio)
            admission.checkedAudio(engine, tracks)
            assertFalse(admission.decoded(frame.copy(seekPending = true)))
            assertFalse(admission.decoded(frame.copy(audioTracks = listOf(unknown.copy(title = "Commentary")))))
            assertTrue(admission.decoded(frame.copy(metadata = PlaybackMetadata())))
            assertTrue(admission.decoded(frame.copy(metadata = PlaybackMetadata(width = 3840, height = 2160))))
            assertTrue(admission.decoded(frame.copy(metadata = frame.metadata.copy(audioCodec = null))))
            assertFalse(admission.decoded(frame.copy(metadata = frame.metadata.copy(audioTrackId = 10))))
            if (language != null) {
                val preferred = unknown.copy(id = 10, lang = language, selected = false)
                val mixed = inheritedAudioDecision(intent, listOf(unknown, preferred))
                assertEquals(listOf(preferred), mixed.matches)
                assertEquals(MountedAudioVerdict.ACCEPTED, mixed.verdict)
            }
            if (language == "en") {
                assertFalse(admission.decoded(frame.copy(metadata = frame.metadata.copy(audioLanguage = "fr"))))
                assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(intent, listOf(unknown.copy(lang = "fr"))).verdict)
            }
            assertTrue(admission.decoded(frame))
            assertTrue(admission.reveal(engine, frame, false, false) { assertFalse(it) })
            assertFalse(admission.pending.value)
        }
    }

    @Test fun aVerifiedAlternativeMustBeAnActualMainTrackAndRestoreTheExistingMuteChoice() {
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val video = Playable("https://media.invalid/next", "Next", watchPartyVideoId = "two", mountIdentity = Any(),
            inheritedAudioIntent = intent, bingeMeasuredHeight = 2160)
        val other = PlayerTrack(4, "Main", "fr", selected = true, fileAudio = true, channels = 2)
        val spoken = other.copy(id = 5, lang = "en", selected = false)
        val unknown = other.copy(id = 6, lang = "und", selected = false)
        val tracks = listOf(other)
        val full = inheritedAudioDecision(intent, tracks + unknown + spoken)
        assertEquals(listOf(spoken), full.matches)
        assertEquals(MountedAudioVerdict.WRONG, full.verdict)
        assertFalse(full.differentMain)
        assertTrue(inheritedAudioDecision(intent, tracks).differentMain)
        assertEquals(listOf(unknown), inheritedAudioDecision(intent, tracks + unknown).matches)
        for (bad in listOf(other.copy(title = "Commentary"), other.copy(title = "Audio Description"),
            other.copy(fileAudio = false))) assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(intent, listOf(bad)).verdict)
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(intent.copy(allowOtherMain = false), tracks).verdict)
        for (muted in listOf(true, false)) for (evidence in listOf(
            PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val admission = PlayerMountAdmission(video, false, androidx.compose.runtime.mutableStateOf(null))
            val engine = Any()
            val frame = PlayerState(startupEvidence = evidence, audioTracks = tracks,
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 4, audioLanguage = "fr",
                    audioCodec = "audio/aac", audioChannels = 2))
            val restored = mutableListOf<Boolean>()
            assertTrue(admission.initialMute(muted))
            admission.pendingPicture = false
            admission.checkedAudio(engine, tracks)
            admission.audio = inheritedAudioDecision(intent, tracks).verdict
            assertEquals(MountedAudioVerdict.ACCEPTED, admission.audio)
            for (bad in listOf(frame.copy(metadata = PlaybackMetadata()), frame.copy(hasError = true), frame.copy(seekPending = true),
                frame.copy(metadata = frame.metadata.copy(audioTrackId = 6)), frame.copy(metadata = frame.metadata.copy(audioLanguage = "de")),
                frame.copy(audioTracks = listOf(other.copy(fileAudio = false))),
                frame.copy(audioTracks = listOf(other.copy(title = "Commentary"))))) assertFalse(admission.decoded(bad))
            assertTrue(admission.reveal(engine, frame, false, muted) { restored.add(it) })
            assertEquals(listOf(muted), restored)
            assertFalse(admission.pending.value)
            assertFalse(admission.reveal(engine, frame, false, muted) { restored.add(it) })
            val deliberate = PlaybackAudioIntent.fromTrack(other)
            admission.holdAudio(deliberate)
            assertEquals(deliberate, admission.intent)
            assertFalse(admission.intent!!.allowOtherMain)
        }
    }

    @Test fun anUnlabelledSelectionCannotRevealContraryDecoderAudioOverThePreferredMain() {
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val clip = Playable("https://video.invalid/next", "Next", watchPartyVideoId = "two", mountIdentity = Any(),
            inheritedAudioIntent = intent, bingeMeasuredHeight = 1080)
        val unknown = PlayerTrack(3, "Main", "und", selected = true, fileAudio = true, channels = 2)
        val preferred = unknown.copy(id = 4, lang = "eng", selected = false)
        val tracks = listOf(unknown, preferred)
        val engine = Any()
        for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val admission = PlayerMountAdmission(clip, false, androidx.compose.runtime.mutableStateOf(null))
            assertTrue(admission.initialMute(false))
            admission.pendingPicture = false
            val provisional = inheritedAudioDecision(intent, tracks)
            assertEquals(listOf(preferred), provisional.matches)
            admission.checkedAudio(engine, tracks)
            admission.audio = provisional.verdict
            val frame = PlayerState(startupEvidence = evidence, audioTracks = tracks,
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 3, audioLanguage = "fr",
                    audioCodec = "audio/aac", audioChannels = 2))
            assertFalse(admission.reveal(engine, frame, false, false) { throw AssertionError("unexpected audio") })
            assertFalse(admission.decoded(frame))
            assertTrue(admission.verifyingDecoder)
            assertTrue(inheritedAudioDecision(intent, listOf(unknown), frame.metadata.audioLanguage).differentMain)
            assertFalse(inheritedAudioDecision(intent, listOf(unknown), null).differentMain)
            for (ignored in listOf(preferred.copy(title = "Commentary"), preferred.copy(fileAudio = false)))
                assertTrue(admission.decoded(frame.copy(audioTracks = listOf(unknown, ignored))))
            assertTrue(admission.decoded(frame.copy(audioTracks = listOf(unknown))))
            assertTrue(admission.decoded(frame.copy(metadata = frame.metadata.copy(audioLanguage = null))))
            val confirmed = frame.copy(audioTracks = listOf(unknown.copy(selected = false), preferred.copy(selected = true)),
                metadata = frame.metadata.copy(audioTrackId = 4, audioLanguage = "en"))
            admission.checkedAudio(engine, confirmed.audioTracks)
            admission.audio = inheritedAudioDecision(intent, confirmed.audioTracks).verdict
            assertTrue(admission.reveal(engine, confirmed, false, false) { assertFalse(it) })
            assertFalse(admission.pending.value)
        }
    }

    @Test fun onlyACompleteOrRefreshedStableGroupArmsTheDecoderCoverOnBothRoutes() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val cold = vm.substringAfter("val open = EpisodePlaybackAccess(peerPlay").substringBefore("private fun preparedEpisodeResolution(")
        val prepared = vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("private fun followPreparedSources(")
        assertTrue(cold.contains("requireDecodedMain = recovered != null && selection.proof.verifiedEpisodeGroup"))
        assertTrue(cold.contains("mainAudio = selection?.inheritedAudioIntent?.takeUnless { prefs.preferredAudioOnly }"))
        assertTrue(cold.contains("allowOtherMain = recovered != null && open.mainAudio != null && selection.proof.namedEpisode(source, target)"))
        assertTrue(prepared.contains("requireDecodedMain = prepared.completePublication != null && selection.proof.stableDirectGroup"))
        assertTrue(prepared.contains("takeUnless { playbackSourcePreferences().preferredAudioOnly }"))
        assertTrue(prepared.contains("EpisodePlaybackAccess(mainAudio = mainAudio)"))
        assertTrue(prepared.contains("allowOtherMain = prepared.completePublication != null && mainAudio != null"))
        assertTrue(prepared.contains("selection.proof.namedEpisode(prepared.source, target)"))
        assertTrue(vm.contains("mount.access.carriedLanguage(access, mount.playable)"))
        val retry = vm.substringAfter("private inner class AutomaticChoice(").substringBefore("private fun automaticChoice(")
        assertTrue(retry.contains("preferredAudioOnly != playbackSourcePreferences().preferredAudioOnly"))
        assertTrue(retry.contains("!proof.permitsRetryAudio(row, mount.playable.episodeTitle, prefs, inheritedAudioIntent)"))
        val screen = source("player/PlayerScreen.kt")
        assertTrue(screen.contains("decoded && !decision.differentMain"))
        assertTrue(screen.contains("admission.settledAudio(current, inheritedAudioDecision(intent, tracks))"))
        assertTrue(screen.contains("AutomaticAudioAlternates(currentPlayable.inheritedAudioIntent)"))
        assertTrue(vm.contains("choice.mount.playable.inheritedAudioIntent?.requireDecodedMain == true && choice.deliveries == null"))
        assertTrue(screen.contains("target.setMuted(admission.initialMute(playerMuted))"))
        assertTrue(screen.contains("showStartupCover || admission.verifyingDecoder"))
        assertTrue(screen.contains("admission.reveal(engine, engine.state.value, terminal, userMuted, engine::setMuted)"))
        assertTrue(screen.contains("!admission.decoded(current) -> MountedAudioVerdict.UNVERIFIED"))
        assertTrue(screen.contains("effectiveError || admission.verifyingDecoder && !evidenceActive()"))
    }

    @Test fun aConfirmedWrongMainTriesOnlyTheRemainingVerifiedCopiesBeforeShowingAnError() {
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val installation = com.vortx.android.model.SourceInstallation()
        val sources = (1..4).map {
            StreamSource("id$it", "Addon", "2160p", url = "https://media.invalid/$it", bingeGroup = "team",
                nativePlaybackToken = "file$it", sourceInstallation = installation)
        }
        val held = com.vortx.android.engine.EpisodeDeliveries("live", sources)
        val group = com.vortx.android.model.StreamGroup("Addon", sources, "https://addon.invalid")
        for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val attempts = AutomaticAudioAlternates(intent)
            var current = sources.first()
            for (index in 0..2) {
                assertEquals(sources[index], current)
                val clip = Playable(current.url!!, "Episode", watchPartyVideoId = "next", mountIdentity = Any(),
                    inheritedAudioIntent = intent, bingeMeasuredHeight = 2160)
                val admission = PlayerMountAdmission(clip, false, androidx.compose.runtime.mutableStateOf(null))
                assertTrue(admission.initialMute(false))
                admission.pendingPicture = false
                val track = PlayerTrack(7, "Main", if (index < 2) "ja" else "en", selected = true, fileAudio = true)
                val decoder = PlaybackMetadata(audioSelected = true, audioTrackId = 7, audioLanguage = track.lang, audioCodec = "aac")
                val frame = PlayerState(startupEvidence = evidence, metadata = decoder, audioTracks = listOf(track))
                fun verdict(state: PlayerState) = admission.settledAudio(state, inheritedAudioDecision(intent, state.audioTracks))
                for (unknown in listOf(null, "und")) {
                    val missing = frame.copy(metadata = decoder.copy(audioLanguage = null),
                        audioTracks = listOf(track.copy(lang = unknown)))
                    assertEquals(MountedAudioVerdict.ACCEPTED, verdict(missing))
                }
                for (pending in listOf(frame.copy(metadata = PlaybackMetadata()), frame.copy(isBuffering = true),
                    frame.copy(hasError = true), frame.copy(seekPending = true), frame.copy(hasEnded = true),
                    frame.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
                    frame.copy(audioTracks = listOf(track.copy(fileAudio = false))),
                    frame.copy(audioTracks = listOf(track.copy(title = "Commentary"))),
                    frame.copy(metadata = decoder.copy(audioTrackId = 8)))) {
                    assertEquals(MountedAudioVerdict.UNVERIFIED, verdict(pending))
                }
                admission.audio = verdict(frame)
                val host = PlayerSourceSwitchState(1, clip, current)
                val remaining = held.next(current, "live", listOf(group)) { false }.flatMap { it.streams }
                    .filter(host::admitsAutomaticSource)
                assertTrue(held.next(current, "stale", listOf(group)) { false }.isEmpty())
                if (index < 2) {
                    for (lang in listOf("en", "und")) {
                        val switching = frame.copy(audioTracks = listOf(track, track.copy(id = 8, selected = false, lang = lang)))
                        assertEquals(MountedAudioVerdict.UNVERIFIED, verdict(switching))
                    }
                    assertEquals(MountedAudioVerdict.WRONG, admission.audio)
                    assertTrue(admission.pending.value)
                    assertFalse(admission.reveal(Any(), frame, false, false) { throw AssertionError() })
                    current = requireNotNull(attempts.next(current, remaining))
                } else {
                    assertTrue(remaining.isEmpty())
                    assertNull(attempts.next(current, sources))
                    assertEquals(MountedAudioVerdict.ACCEPTED, admission.audio)
                    val engine = Any()
                    admission.checkedAudio(engine, frame.audioTracks)
                    assertTrue(admission.reveal(engine, frame, false, false) { assertFalse(it) })
                }
            }
        }
    }

    @Test fun aSlowOpenCannotSpendTheAudioGracePeriodBeforeTheFirstFrame() {
        val entry = Playable("https://example.invalid/movie", "Film")
        val admission = PlayerMountAdmission(entry, false, androidx.compose.runtime.mutableStateOf(null))
        val first = Any()
        val phase = DefaultTrackPhase.DEFAULT_APPLIED
        val none = emptyList<PlayerTrack>()
        val languages = listOf(PlayerTrack(1, "Audio", "fr", selected = true))
        repeat(3) { assertFalse(admission.mayCheckAudio(none, started = false)) }
        assertFalse(admission.canRemember(first, none, phase))
        assertTrue(admission.mayCheckAudio(none, started = true))
        assertFalse(admission.canRemember(first, languages, phase))
        admission.checkedAudio(first, none)
        assertTrue(admission.canRemember(first, none, phase))
        assertFalse(admission.canRemember(first, languages, phase))
        assertFalse(admission.canRemember(Any(), none, phase))
        assertTrue(admission.canRemember(first, languages, DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION))
    }

    private fun rejects(width: Int, height: Int, floor: Int?, automatic: Boolean = true,
                        isLive: Boolean = false, isTrailer: Boolean = false) =
        BingeQualityAdmission.rejects(width, height, floor, automatic, isLive, isTrailer)

    @Test fun aLateResumeCannotSpendBothPreparationAttemptsBeforeTheNewEnginePresents() {
        val tick = source("player/PlayerScreen.kt").substringAfter("progressTimeline.local(")
            .substringBefore("val prepared = currentOnWarmNext(")
        assertTrue("gate the warm callback itself, not just optional video reads",
            tick.contains("if (!s.hasPlaybackReceipt()) continue"))
        val target = NextEpisodePreloadPolicy.Target("series:1:2", 1)
        val policy = NextEpisodePreloadPolicy()
        fun attempt(state: PlayerState, now: Long) = if (!state.hasPlaybackReceipt()) null else
            policy.evaluate(target, state.positionMs, state.durationMs, now)
        val resume = PlayerState(positionMs = 1_720_000, durationMs = 1_800_000,
            isBuffering = true, startupEvidence = PlaybackStartupEvidence.AWAITING)
        assertNull(attempt(resume, 5_000))
        assertNull(attempt(resume.copy(isBuffering = false), 10_000))
        val playing = resume.copy(isBuffering = false, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        assertNull(attempt(playing.copy(seekPending = true), 15_000))
        val first = requireNotNull(attempt(playing, 20_000))
        assertEquals(NextEpisodePreloadPolicy.AttemptKind.REGULAR, first.kind)
        assertEquals(NextEpisodePreloadPolicy.Completion.READY, policy.complete(first, true, 20_100))
        assertNull(attempt(playing.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK), 25_000))
        assertTrue(policy.isReady(target))
    }

    @Test fun smallCropOnSameDecoded4kTierDoesNotRejectTheNextEpisode() {
        fun rejected(height: Int, width: Int = 3840, floor: Int? = 2160) =
            BingeQualityAdmission.rejects(width, height, floor, true, false, false, measuredHeight = 1744)
        assertFalse(rejected(1740))
        assertFalse(rejected(1740, floor = 4000))
        assertFalse(rejected(1728))
        assertTrue("16 lines maximum", rejected(1727))
        assertTrue("width no longer proves 4K", rejected(1740, width = 3199))
        assertTrue("missing prior tier", rejected(1740, floor = null))
        assertTrue("unrelated floor", rejected(1740, floor = 1080))
        assertTrue("label cannot replace decoded lines",
            BingeQualityAdmission.rejects(3840, 1078, 2160, true, false, false, measuredHeight = 1080))
    }

    @Test fun decodedClassAndActualHeightSurviveEveryAutomaticReplacement() {
        for ((width, height, narrower) in listOf(Triple(1280, 534, 960), Triple(1920, 800, 1280), Triple(3840, 1600, 2560))) {
            val floor = BingeQualityAdmission.decodedResolutionClass(width, height)
            assertTrue(BingeQualityAdmission.rejects(narrower, height, floor, true, false, false, height))
            val padding = height / 100
            assertFalse(BingeQualityAdmission.rejects(width, height - padding, floor, true, false, false, height))
            assertTrue(BingeQualityAdmission.rejects(width, height - padding - 1, floor, true, false, false, height))
            assertFalse(BingeQualityAdmission.rejects(width, height, floor, true, false, false, height))
            assertFalse(BingeQualityAdmission.rejects(narrower, height, floor, false, false, false, height))
        }
    }

    @Test
    fun aDecodedClassBelowTheFloorRejectsAnAutomaticPick() {
        assertTrue("the incident file", rejects(640, 480, floor = 1080))
        assertTrue(rejects(1024, 576, floor = 1080))
        assertTrue(rejects(1280, 720, floor = 2160))
        assertTrue("a known 720p drop needs a different source", rejects(1280, 720, floor = 1080))
        assertTrue(rejects(1920, 1080, floor = 2160))
        assertTrue(rejects(1920, 1080, floor = 1440))
        assertTrue(rejects(640, 480, floor = 576))
        assertFalse(rejects(3840, 1600, floor = 4000))
        assertFalse(rejects(1920, 1080, floor = 1080))
    }

    @Test
    fun anUltrawideFileKeepsItsHeightRungAndNeverRaisesTheFloorPastIt() {
        assertEquals("2560x1080 is a 1080p release, not 1440", 1080, BingeQualityAdmission.decodedResolutionClass(2560, 1080))
        assertEquals(2160, BingeQualityAdmission.decodedResolutionClass(3840, 1600))
        assertEquals(720, BingeQualityAdmission.decodedResolutionClass(1280, 534))
        assertEquals(1440, BingeQualityAdmission.decodedResolutionClass(2560, 1440))
        assertEquals(480, BingeQualityAdmission.decodedResolutionClass(854, 480))
        val floor = requireNotNull(SeriesSourceSticky.decodedTier(BingeQualityAdmission.decodedResolutionClass(2560, 1080)))
        assertEquals(1080, floor)
        assertFalse("the next 1920x1080 episode still passes", rejects(1920, 1080, floor = floor))
        val nextEpisode = StreamSource("ultrawide-next", "Aggregator", "Show S01E02 1080p WEB UW", url = "https://debrid.invalid/2")
        assertTrue("the release's own next episode is still admitted",
            StreamRanking.admitsBingeSource(nextEpisode, SeriesSourceSticky.Preference("Aggregator", null, floor), true))
    }

    @Test
    fun theWidthRungsStartExactlyWhereTheAppleRungsStart() {
        assertEquals(2160, BingeQualityAdmission.decodedResolutionClass(3200, 1340))
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(3199, 800))
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(1800, 750))
        assertEquals(720, BingeQualityAdmission.decodedResolutionClass(1799, 700))
        assertEquals(720, BingeQualityAdmission.decodedResolutionClass(1200, 500))
        assertEquals(500, BingeQualityAdmission.decodedResolutionClass(1199, 500))
    }

    @Test
    fun scopeAndFourByThreeFilesReachTheirRung() {
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(1920, 800))
        assertEquals(1080, BingeQualityAdmission.decodedResolutionClass(1440, 1080))
        assertFalse(rejects(1916, 796, floor = 1080))
        assertFalse(rejects(1276, 534, floor = 720))
        assertEquals(listOf(4, 3, 3, 2, 1, 0), listOf(2160, 1440, 1080, 720, 480, 360).map(BingeQualityAdmission::qualityStep))
    }

    @Test
    fun viewerOwnedPlaybackStaysFreeAndAutomaticFloorNeedsAPicture() {
        assertFalse("manual pick", rejects(640, 480, floor = 1080, automatic = false))
        assertFalse("no floor", rejects(640, 480, floor = null))
        assertFalse(rejects(640, 480, floor = 0))
        assertFalse("live", rejects(640, 480, floor = 1080, isLive = true))
        assertFalse("trailer", rejects(640, 480, floor = 1080, isTrailer = true))
        assertTrue("unknown size cannot prove a floor", rejects(0, 0, floor = 1080))
        assertTrue(rejects(640, 0, floor = 1080))
        assertFalse(rejects(0, 0, floor = 1080, automatic = false))
    }

    @Test
    fun measuredLinesCannotBeReplacedByAWidthRungCropAllowanceOrAMissingSize() {
        fun rejected(h: Int, bound: Int, floor: Int? = 1080, automatic: Boolean = true) =
            BingeQualityAdmission.rejects(1920, h, floor, automatic, false, false, measuredHeight = bound)
        for (height in listOf(0, 480, 800, 1026, 1079)) {
            assertTrue("1920 x $height", rejected(height, 1080))
            assertTrue("raw only", rejected(height, 1080, floor = null))
            assertFalse("manual choice", rejected(height, 1080, automatic = false))
        }
        assertFalse(rejected(800, 800))
        assertFalse(rejected(1080, 1080))
        assertFalse(rejected(1200, 1080))
        assertTrue("class remains a separate minimum", rejected(1080, 800, floor = 2160))
        assertTrue("missing width", BingeQualityAdmission.rejects(0, 1080, null, true, false, false, 1080))
        assertFalse("live", BingeQualityAdmission.rejects(1920, 800, null, true, true, false, 1080))
        assertFalse("trailer", BingeQualityAdmission.rejects(1920, 800, null, true, false, true, 1080))
    }

    @Test
    fun onlyARenderedPictureCountsAsFirstFrameEvidence() {
        assertTrue(BingeQualityAdmission.rendersPicture(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME))
        assertTrue(BingeQualityAdmission.rendersPicture(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK))
        for (other in listOf(PlaybackStartupEvidence.UNAVAILABLE, PlaybackStartupEvidence.AWAITING,
            PlaybackStartupEvidence.SAME_MEDIA_REMOUNT, PlaybackStartupEvidence.AUDIO_ONLY)) {
            assertFalse(other.name, BingeQualityAdmission.rendersPicture(other))
        }
    }

    private fun alternate(current: StreamSource, options: List<StreamSource>, floor: Int, currentIsPeerToPeer: Boolean): StreamSource? {
        val video = Playable("mounted", "Episode", bingeQualityFloor = floor, isTorrent = currentIsPeerToPeer)
        return BingeQualityAdmission.alternate(PlayerSourceSwitchState(1, video, current), options, floor)
    }

    @Test
    fun theHopTakesTheFirstOtherRankedSourceThatKeepsTheClassAndFloorAndKeepsInstantPlaybackOffPeers() {
        val current = StreamSource("current#a", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val sameHandle = StreamSource("current#b", "Other", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val peer = StreamSource("peer", "Aggregator", "Show S01E02 1080p WEB-DL", isTorrent = true, infoHash = "a".repeat(40))
        val low = StreamSource("low", "Other", "Show S01E02 720p WEB-DL", url = "https://debrid.invalid/2")
        val foreign = StreamSource("foreign", "Other", "1080p", url = "https://foreign.invalid/file")
        val good = StreamSource("good", "Aggregator", "Show S01E02 1080p BluRay", url = "https://debrid.invalid/3")
        val options = listOf(current, sameHandle, peer, low, foreign, good)

        assertNull("a missing release cannot justify an automatic hop",
            alternate(current, options, floor = 1080, currentIsPeerToPeer = false))
        val watched = current.copy(bingeGroup = "release")
        val peerSibling = peer.copy(bingeGroup = "release")
        assertEquals("a peer series may hop to a proven peer sibling", "peer",
            alternate(watched, options + peerSibling, floor = 1080, currentIsPeerToPeer = true)?.id)
        assertNull("nothing else meets the floor: ask for a choice",
            alternate(current, listOf(current, peer, low), floor = 1080, currentIsPeerToPeer = false))
    }

    @Test
    fun theHopPrefersTheWatchedReleaseBeforeOtherRankedSources() {
        val current = StreamSource("current", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1",
            bingeGroup = "aggregator|1080p")
        val foreign = StreamSource("foreign", "Other", "Show S01E02 2160p WEB-DL", url = "https://foreign.invalid/file")
        val sibling = StreamSource("sibling", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/4",
            bingeGroup = "aggregator|1080p")
        val otherCut = sibling.copy(id = "cut", bingeGroup = "other")
        repeat(100) { i ->
            val candidates = listOf(current, foreign, otherCut, sibling.copy(bingeGroup = null))
                .shuffled(kotlin.random.Random(i))
            assertNull("never pick another release", alternate(current, candidates,
                floor = 1080, currentIsPeerToPeer = false))
            assertEquals("sibling", alternate(current, candidates + sibling,
                floor = 1080, currentIsPeerToPeer = false)?.id)
        }
    }

    @Test
    fun theAutomaticSwitchMarksItsResolutionAsTheAdmissionsChoice() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val current = StreamSource("current", "Aggregator", "Show S01E02 1080p WEB-DL", url = "https://debrid.invalid/1")
        val alternate = current.copy(id = "good", url = "https://debrid.invalid/3", bingeGroup = "release")
        for (automatic in listOf(true, false)) {
            val state = beginPlayerSourceSwitch(PlayerSourceSwitchState(outer, Playable("https://debrid.invalid/1", "Now"), current.copy(bingeGroup = "release")),
                alternate, requireNotNull(coordinator.beginRequest(outer)), automatic = automatic)
            val resolution = PlayerSourceSwitchResolution(Playable("https://debrid.invalid/3", "Next"),
                commitGate = PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {})
            completePlayerSourceSwitch(state, requireNotNull(state.pendingSwitch), Result.success(resolution), 1_000L)
            assertEquals(automatic, resolution.automaticSelection)
            resolution.discard()
        }
    }

    @Test
    fun automaticBingePicksCarryTheFloorAndThePlayerHopsOnceThroughItsAutomaticSwitch() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val cold = vm.substringAfter("val autoPickLease = autoPickIntent.consume(").substringBefore("} catch (cancelled: CancellationException)")
        assertTrue(cold.contains("bingeQualityFloor = if (hint != null) sticky?.resolution else null"))
        val play = vm.substringAfter("private fun play(\n        source: StreamSource,").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(play.contains("bingeQualityFloor = selection?.qualityFloor(bingeQualityFloor) ?: bingeQualityFloor.takeUnless { manualPick }"))
        assertTrue(vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("private fun preparedEpisodeResolution(")
            .contains("bingeQualityFloor = selection?.qualityFloor(preference?.resolution)"))
        assertTrue(vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("rollback = {")
            .contains("bingeQualityFloor = selection?.qualityFloor(preference?.resolution)"))
        val switchCommit = vm.substringAfter("suspend fun resolveSourceSwitch(").substringBefore("suspend fun resolveEpisodeSwitch(")
            .substringAfter("commitAccepted = {")
        assertTrue(switchCommit.contains("val automaticPick = automatic || resolution.automaticSelection"))
        assertTrue(switchCommit.contains("stageSourcePresentation(source, resolution.playable, stickyWrite, explicit = !automaticPick,"))

        val player = source("player/PlayerScreen.kt")
        val wiring = player.substringAfter("// Decoded-size admission of an automatic binge pick")
            .substringBefore("LaunchedEffect(playbackSessionKey, engine, trackSelectionPhases, addonSubtitles")
        assertTrue(wiring.contains("BingeQualityAdmissionEffect(playbackSessionKey, outerPlaybackSessionId, currentPlayable, engine,"))
        assertTrue(wiring.contains("playerState.startupEvidence"))
        assertTrue(wiring.contains("BingeQualityAdmission.alternate(sourceSwitchState, admitted, floor, verified)"))
        assertTrue(wiring.contains("beginPlayerSourceSwitch(sourceSwitchState, alternate, authority, automatic = true, verified = verified)"))
        val check = source("player/BingeQualityAdmission.kt").substringAfter("internal fun BingeQualityAdmissionEffect(")
        assertTrue(check.contains("playable.bingeQualityFloor"))
        assertTrue(check.contains("rememberUpdatedState(hop)"))
        assertTrue(check.indexOf("rejected.value()") in 0 until check.indexOf("if (latch.value)"))
        for (shell in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(source(shell).contains("recordBingeDimensions(video, width, height)"))
        }
        assertTrue(check.contains("BingeQualityAdmission.rendersPicture(startupEvidence)"))
        assertTrue(check.contains("BingeQualityAdmission.rejects("))
        assertTrue(check.contains("automatic = !playable.userForcedSource"))
        assertTrue("once per episode", check.contains("latch.value = true"))
        assertFalse("the decoded check never logs a release title", (wiring + check).contains(".title"))
    }

    @Test
    fun bothShellsGuardAutomaticCandidatesAndReturnToAChoiceAfterRefusal() {
        val player = source("player/PlayerScreen.kt")
        assertTrue(player.contains("val offered = currentAutomaticSwitches(sourceOptions)"))
        assertTrue(player.contains("VerifiedEpisodeCopy(sourceSwitchState, candidate)"))
        assertTrue(player.contains("sourceSwitchState.admitsAutomaticSource(it, verified)"))
        assertTrue(player.contains("automatic = true, verified = verified"))
        assertTrue(player.contains("val admitted = currentAutomaticSwitches(sourceOptions)"))
        assertTrue(player.contains("source !in currentAutomaticSwitches("))
        val automatic = source("ui/viewmodel/DetailViewModel.kt").substringAfter("fun admittedAutomaticSwitches()")
            .substringBefore("/** Open a denied")
        assertTrue(automatic.contains("choice.eligible(visiblePlayerGroups())"))
        assertFalse(automatic.contains("playerSourceOptions("))
        assertFalse(automatic.contains("in options"))
        assertFalse(player.contains("if (currentPlayable.isBingeEpisode()) sourceOptions"))
        assertTrue(player.contains("currentOnEpisodeSources(pending.episode.id)"))
        val effect = source("player/BingeQualityAdmission.kt").substringAfter("internal fun BingeQualityAdmissionEffect(")
        assertTrue(effect.contains("playable.bingeMeasuredHeight"))
        assertFalse("a movie needs measurements too", effect.contains("playable.watchPartyVideoId == null"))
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val app = source(path)
            assertTrue(path, app.contains("admittedAutomaticSwitches()"))
            assertTrue(path, app.contains("showEpisodeSources(episodeId)"))
            assertTrue(path, app.contains("ManualSourcePickOverlay("))
            assertTrue(path, app.contains("manualSourcePick = true"))
            assertTrue(path, app.contains("detailVm.acceptPlayerMount("))
            val mount = app.substringAfter("is Playback.Ready -> {").substringBefore("is Playback.Failed ->")
            val manual = mount.substringAfter("val replacement = if (manualSourcePick) {", "").substringBefore("}")
            assertTrue(path, manual.contains(".playable.atSourceSwitchPosition(retryResumePositionMs, historyIdentity.playable).copy(userForcedSource = true)"))
            assertFalse(path, mount.contains("startPositionMs = retryResumePositionMs"))
            assertTrue(path, mount.contains("replacement.episodeRetryStart(historyIdentity.playable, retryResumePositionMs, retryOpening)"))
            assertTrue(path, mount.contains("playing = if (start != null) replacement.copy(startPositionMs = start) else replacement"))
            assertTrue(path, mount.indexOf(".isAdmitted()") in 0 until mount.indexOf(".acceptPlayerMount("))
            assertTrue(path, mount.indexOf(".acceptPlayerMount(") < mount.indexOf("playing = "))
        }
    }

    @Test
    fun everyAcceptedPickReAnchorsAndOnlyContinuationsCarryTheWatchedFloor() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val anchor = vm.substringAfter("private fun rememberWatchedClass(").substringBefore("/// The opened movie or episode")
        assertTrue(anchor.contains("val source = lastPlayedSource ?: return false"))
        assertTrue(anchor.contains("SeriesSourceSticky.anchoredFloor(live, bingePreference(), source.addon, source.bingeGroup,"))
        assertTrue(anchor.contains("val reanchored = !explicit && !continuation && SeriesSourceSticky.reanchors(remembered, source.addon, source.bingeGroup)"))
        assertTrue(anchor.contains("bingeAnchor = BingeAnchor(request, token, playable.url, explicit, continuation && !explicit, choice,\n" +
            "            label = StreamRanking.knownResolution(source), reanchored = reanchored)"))
        val play = vm.substringAfter("private fun play(\n        source: StreamSource,").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(play.contains("explicit = manualPick,\n                    continuation = !manualPick && bingeQualityFloor != null)"))
        assertTrue(vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("private fun preparedEpisodeResolution(")
            .contains("explicit = false, continuation = true)"))
        assertTrue(vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("private fun ")
            .contains("explicit = false, continuation = true)"))
        assertTrue("Watch Now is a fresh start", vm.substringAfter("private fun playBest(").substringBefore("private suspend fun resolveBestViaFailover(")
            .contains("explicit = false, continuation = false)"))
        val dims = vm.substringAfter("fun recordBingeDimensions(").substringBefore("/** Capture the transport")
        assertTrue("an automatic replacement inherits the original measurement",
            vm.contains("playable.bingeMeasuredHeight ?: 0, playable.bingeQualityFloor ?: 0"))
        assertTrue("a crop allowance cannot ratchet the next episode down", dims.contains("it.height = maxOf(it.height, height)"))
        assertTrue("only the anchored picture can move the floor", dims.contains("playable.url != anchor.url"))
        assertTrue("an automatic picture never lifts the floor above the anchored label", dims.contains(
            "SeriesSourceSticky.decodedFloor(anchor.choice.resolution, tier, anchor.label, anchor.explicit, anchor.reanchored)"))
    }

    @Test
    fun everyAutomaticLaneRanksWithTheBingeRuleAndProvesTheWatchedHash() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        // Cold advance: the assembly's context and the auto-pick, with the next ranked rows behind a refused hash.
        val context = vm.substringAfter("private fun buildContext(").substringBefore("private fun bingePreference(")
        assertTrue(context.contains("automaticBinge = advanceHint != null,"))
        assertTrue(context.contains("keepInstantSource = advanceHint != null && keepsInstantSource(),"))
        val cold = vm.substringAfter("val autoPickLease = autoPickIntent.consume(").substringBefore("} catch (cancelled: CancellationException)")
        assertTrue(cold.contains("keepInstantSource = ctx.keepInstantSource,"))
        assertTrue(cold.contains("automaticBinge = ctx.automaticBinge,"))
        assertTrue(cold.contains("fallbacks = if (hint != null && ctx.keepInstantSource)"))
        assertTrue(cold.contains("bingeFallbacks(rankedGroups, hint, sticky, ctx.prefs)"))
        val budget = vm.substringAfter("private fun armAutomaticEpisodeBudget(").substringBefore("/**")
        assertTrue(budget.contains("StreamRanking.admitsBingeSource(candidate, sticky, keepsInstantSource(), allowDebridResolution = true)"))
        assertTrue(budget.contains("fallbacks = if (preserveAudioIntent && keepsInstantSource()) bingeFallbacks(current?.groups.orEmpty(), hint, sticky,"))
        val play = vm.substringAfter("private fun play(\n        source: StreamSource,").substringBefore("suspend fun resolveSourceSwitch(")
        val instant = play.substringAfter("val instantOnly = ", "").substringBefore("val candidates =")
        assertTrue(instant.contains("repair != null || continueWatching != null || (!manualPick && !freshPlayback && keepsInstantSource())"))
        assertTrue(instant.contains("manualPick && preparedAdmission != null"))
        assertTrue(play.contains("BingeCandidates.firstPlayable(candidates, instantOnly)"))
        assertTrue(play.contains("withBingeTransport(instantOnly)"))
        // In-player Next.
        val next = vm.substringAfter("suspend fun resolveEpisodeSwitch(").substringBefore("private fun preparedEpisodeResolution(")
        val discovery = next.substringAfter("val ranked = budget.collectRanked(").substringBefore("if (ranked.isEmpty())")
        assertTrue(discovery.contains("advance = selection != null"))
        assertTrue(discovery.contains("startSourceLoad(target.id, forceRefresh = true, advance = selection)"))
        assertTrue(discovery.contains("selectionLease = selectionLease.copy(request = token)"))
        assertTrue(discovery.contains("groups = selection?.eligible(groups) ?: groups"))
        assertTrue(discovery.lines().joinToString("\n") { it.trim() }
            .contains("keepInstantSource = instantOnly,\nautomaticBinge = true,"))
        assertTrue(next.contains("BingeCandidates.firstPlayable(BingeCandidates.ordered(ranked.first(), ranked), instantOnly, ::resolveCandidate)"))
        assertTrue(next.contains("BingeCandidates.firstVerified(ranked"))
        assertTrue(next.contains("freshCandidates().none { it === candidate }"))
        assertTrue(next.contains("val open = EpisodePlaybackAccess(peerPlay = playAdmission?.let"))
        assertTrue(next.contains("debridKeys.torrentServices(actionOwner)?.second?.isEmpty() == true"))
        assertTrue(next.contains("evidence.request === request && evidence.eventRevision == DebridKeys.credentialRevision.value"))
        assertTrue(next.contains("evidence.torrentServices[hash] == service && row.permitsDebrid(service)"))
        assertTrue(next.contains("held = it.playable.providerRenewal != null"))
        assertTrue(next.contains("verified.isEmpty() && selection.proof.stablePeerGroup"))
        assertTrue(next.contains("awaitEpisodeCache(cacheCheckJob, minOf(remaining(), AUTO_NEXT_ASSEMBLY_DEADLINE_MS)"))
        assertTrue(next.contains("verified = freshCandidates()"))
        assertTrue(vm.contains("if (verified.take(preparedRows.size) == preparedRows) verified.take(BingeCandidates.LIMIT)"))
        assertTrue(vm.contains("mounted(prepared.source, incoming, verified, opening)"))
        assertTrue(vm.contains("automaticChoice(targetId, retryOpening = true)"))
        assertTrue(vm.contains("it.deliveries?.carry(it.source, source, it.playable.watchPartyVideoId, playable.watchPartyVideoId,"))
        assertTrue(next.contains("receipt.owner == actionOwner && receipt.profile == request.profileId"))
        assertTrue(next.contains("receipt.revision == debridKeys.currentCredentialRevision()"))
        val resolving = next.substringAfter("suspend fun resolveCandidate(").substringBefore("if (recovered == null")
        val manual = resolving.indexOf("if (selection == null && candidate.isTorrent)")
        val pick = resolving.indexOf("return pick.resolveHash(candidate) {")
        val cloud = resolving.indexOf("Route.CLOUD -> resolveHeldFile(candidate, target, actionOwner")
        val peer = resolving.indexOf("Route.PEER -> resolveForOwner(candidate, target, actionOwner)")
        val automatic = resolving.indexOf("if (selection?.proof?.stablePeerGroup == true)")
        assertTrue(manual >= 0 && pick > manual && cloud > pick && peer > cloud && automatic > peer)
        assertTrue(resolving.contains("if (candidate.isTorrent) resolveHeldFile(candidate, target, actionOwner"))
        assertTrue(resolving.contains("ownsTarget() && !refused(candidate)"))
        assertTrue(resolving.contains("val grant = if (selection.proof.requiresHeldTorrent) null else open.peerGrant(candidate)"))
        val admission = source("ui/viewmodel/EpisodePickAdmission.kt")
        assertTrue(next.contains("peerGrant = open::peerGrant, accountCurrent = playAdmission"))
        assertTrue(admission.contains("watchedPeer && row.fileIdx != null && peerGrant(row) != null"))
        assertTrue(admission.contains("Route.PEER -> resolvePlaybackChoice(peerGrant(row) ?: return refused(), resolve)"))
        assertTrue(admission.contains("Route.CLOUD -> withBingeTransport(true) { resolvePlaybackChoice(null, resolve) }"))
        assertTrue(next.contains("selection == null && !pick.accepts(source, resolved)"))
        assertTrue(vm.contains("allowDebridResolution = proof.stablePeerGroup && open?.held?.invoke(it) == true"))
        assertTrue(next.contains("withBingeTransport(instantOnly || grant == null)"))
        assertTrue(next.contains("resolvePlaybackChoice(grant) { resolveForOwner(candidate, target, actionOwner) }"))
        assertTrue(next.contains("selection.proof.matchesResolvedEpisode(resolved, source, target, detail, selection.mount.owner, open)"))
        assertTrue(vm.substringAfter("private fun preparationChoice(").substringBefore("internal fun canPrepareNextEpisode(")
            .contains("takeUnless { it.proof.stablePeerGroup }"))
        // Preload.
        val warm = vm.substringAfter("suspend fun warmNextEpisode(").substringBefore("fun playNextEpisode(")
        assertTrue(warm.contains("keepInstantSource = instantOnly, automaticBinge = true)"))
        val admit = warm.substringAfter("admitResolved = { resolved ->").substringBefore("alternates =")
        assertTrue(admit.contains("selection.current() && selection.proof.permits(resolved) && (!instantOnly || !resolved.isTorrent)"))
        val complete = warm.substringAfter("completeChoice =").substringBefore("admitResolved =")
        assertTrue(complete.contains("resolved.matchesDirectEpisode(row, target, detail, selection.mount.owner)"))
        assertTrue(complete.contains("selection.completeCandidates(groups, displayContext, detail, target)"))
        assertTrue(warm.contains("best(selection.preparedGroups(groups, displayContext))"))
        val groups = vm.substringAfter("fun preparedGroups(").substringBefore("fun readyForAdvance(")
        assertTrue(groups.contains("val shown = SourceListModel.displayGroups(raw, ctx)"))
        assertTrue(groups.contains("eligible(SourceListModel.displayGroups(raw, ctx))"))
        assertTrue(groups.contains("if (eligible(shown).isNotEmpty()) return emptyList()"))
        assertTrue(groups.contains("if (publication == null) return !proof.observedOnly && accepts(prepared.source, raw)"))
        assertTrue(groups.contains("val heard = observedEnglish?.invoke(mount.playable) == true"))
        assertTrue(groups.contains("if (!proof.stableDirectGroup && !heard) return emptyList()"))
        assertTrue(groups.contains("prepared.source in completeCandidates(raw, ctx, detail, next)"))
        assertTrue(warm.contains(".filter(SourceWarmer::canStageLocally)"))
        assertTrue(next.contains("groups = selection?.eligible(groups) ?: groups,"))
        assertTrue(next.contains("selection?.accepts(candidate) == false"))
        assertTrue(warm.contains("alternates = { groups -> if (instantOnly) rankPreparation(groups) else emptyList() }"))
        // Failover retry.
        val retry = vm.substringAfter("fun retryNextSource(").substringBefore("fun playerSourceOptions(")
        assertTrue(retry.contains("keepInstantSource = keepsInstantSource(),"))
        assertTrue(retry.contains("automaticBinge = type == MediaType.SERIES,"))
        // Prepared consume: the transport proved the hash, so only a raw swarm is refused. The prefetch arm reads
        // the prepared value through the same rule, so it lives in one helper both call.
        val prepared = vm.substringAfter("private fun preparedEpisodeResolution(").substringBefore("val previousEpisode")
        assertTrue(prepared.contains("if (!admitsPreparedEpisode(prepared, preference) ||"))
        assertTrue(prepared.contains("selection?.acceptsPrepared(prepared) == false"))
        assertTrue(retry.contains("val groups = selection.eligible(visiblePlayerGroups())"))
        assertTrue(retry.contains("failedRows.record(targetId, failedSource"))
        assertFalse(retry.contains("ProviderHealth.noteFailure("))
        val admits = vm.substringAfter("private fun admitsPreparedEpisode(").substringBefore("\n    }\n")
        assertTrue(admits.contains("val instantOnly = preference?.keepsInstantSource == true"))
        assertTrue(admits.contains("!(instantOnly && prepared.playable.isTorrent)"))
        assertTrue(admits.contains("StreamRanking.admitsBingeSource(prepared.source, preference, instantOnly, allowDebridResolution = true)"))
        assertTrue(vm.substringAfter("fun preparedNextForPrefetch(").substringBefore("\n    }\n").contains("admitsPreparedEpisode("))
        // A synchronous player hop cannot resolve a hash, so it never takes one after an instant episode.
        assertTrue(source("player/BingeQualityAdmission.kt").contains(
            "state.admitsAutomaticSource(option, verified)\n"))
        assertTrue(source("player/PlayerSourceSwitching.kt").contains(
            "return StreamRanking.admitsBingeSource(candidate, preference, keepInstantSource = !playable.isTorrent)\n"))
    }

    @Test
    fun theClassFloorOnlyContinuesABingeAndAutomaticRetriesAlsoCheckMeasuredHeight() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        assertFalse("Watch Now and Up Next from Home are never judged", vm.substringAfter("private fun playBest(")
            .substringBefore("private suspend fun resolveBestViaFailover(").contains("bingeQualityFloor"))
        val random = vm.substringAfter("internal fun playRandomEpisode() {").substringBefore("\n    }\n")
        assertFalse("Random Episode carries no advance hint", random.contains("pendingAdvanceHint = lastPlayedSource"))
        // A retry inherits the gate only from a playback that was itself a binge continuation.
        val retries = vm.substringAfter("fun retrySameSource(").substringBefore("fun playerSourceOptions(")
        assertFalse(retries.contains("bingeQualityFloor = bingePreference()?.resolution"))
        assertEquals(2, Regex("""bingeQualityFloor = selection.retryFloor\(\)""").findAll(retries).count())
        assertTrue(vm.contains("if (deliveries != null) qualityFloor(continuationFloor()) else continuationFloor()"))
        assertTrue(vm.contains("failedRows.record(selection.target, chosen"))
        assertTrue(vm.contains("mount.deliveries?.hasAlternates == true && sourcePresentation?.progressOwner == null"))
        assertTrue(retries.contains("if (selection.deliveries?.hasAlternates == true) return false"))
        val floor = vm.substringAfter("private fun continuationFloor(").substringBefore("\n    }\n")
        assertTrue(floor.contains("it.continuation"))
        val play = vm.substringAfter("private fun play(\n        source: StreamSource,").substringBefore("suspend fun resolveSourceSwitch(")
        assertTrue(play.contains("continuation = !manualPick && bingeQualityFloor != null)"))
        assertTrue(play.contains("bingeMeasuredHeight = selection?.proof?.measuredHeight"))
        assertEquals(2, Regex("""bingeQualityFloor = selection.retryFloor\(\), automaticChoice = selection""")
            .findAll(retries).count())
        val provider = retries.substringAfter("if (selection.proof.providerEpisode) {", "").substringBefore("\n        }")
        assertTrue(provider.contains("val copy = selection.providerReplacement() ?: return false"))
        assertTrue(provider.contains("bingeQualityFloor = selection.qualityFloor(continuationFloor()), automaticChoice = selection)"))
        val switchCommit = vm.substringAfter("suspend fun resolveSourceSwitch(").substringBefore("suspend fun resolveEpisodeSwitch(")
        assertTrue("the player's own hop continues only a binge playback",
            switchCommit.contains("continuation = automaticPick && bingeAnchor?.continuation == true)"))
        assertTrue(vm.substringAfter("private class BingeAnchor(").substringBefore("private var bingeAnchor")
            .contains("val continuation: Boolean"))
    }

    @Test
    fun aRejectedPickWithNoHopLeftSaysWhyAndOpensTheSourceList() {
        val admission = source("player/BingeQualityAdmission.kt")
        assertTrue(admission.contains(
            "const val BELOW_FLOOR_MESSAGE = \"The picture did not meet the previous quality or could not be verified. Pick another source to keep watching.\""))
        val screen = source("player/PlayerScreen.kt")
        val errorDetail = screen.substringAfter("errorDetail = when {").substringBefore("sourceOptions =")
        assertTrue(errorDetail.contains("qualityMismatch -> BingeQualityAdmission.BELOW_FLOOR_MESSAGE"))
        assertTrue(errorDetail.contains("knownAudioMismatch -> \"Could not confirm the requested audio. Choose another source.\""))
        val chrome = source("player/PlayerChrome.kt")
        assertTrue(chrome.contains("detail = errorDetail,"))
        val overlay = chrome.substringAfter("private fun PlayerErrorOverlay(")
        assertTrue(overlay.contains("detail ?: \"It may be offline or unsupported. Pick another source to keep watching.\""))
        assertTrue("the action still opens the source list", chrome.contains("{ openSheet = ControlSheet.SOURCES }"))
    }

    @Test
    fun theDecodedSizePollReadsOnlyTheSizeAndMpvReadsItOffTheMainThread() {
        val effect = source("player/BingeQualityAdmission.kt").substringAfter("internal fun BingeQualityAdmissionEffect(")
        assertTrue(effect.contains("BingeQualityAdmission.readDecodedSize(engine)"))
        assertFalse("the full stats list is never built on the composition thread", effect.contains("playbackStats()"))
        val read = source("player/BingeQualityAdmission.kt").substringAfter("suspend fun readDecodedSize(")
            .substringBefore("\n    }\n")
        assertTrue(read.contains("engine.decodedSizeDispatcher"))
        assertTrue(read.contains("withContext(dispatcher)"))
        val seam = source("player/PlayerEngine.kt")
        assertTrue(seam.contains("fun decodedVideoSize(): Pair<Int, Int>?"))
        assertTrue(seam.contains("val decodedSizeDispatcher: CoroutineDispatcher?"))
        val mpv = flavorSource("full", "player/mpv/MpvPlayer.kt")
        assertTrue(mpv.contains("override val decodedSizeDispatcher: CoroutineDispatcher get() = Dispatchers.IO"))
        val size = mpv.substringAfter("override fun decodedVideoSize(): Pair<Int, Int>? {").substringBefore("\n    }\n")
        assertTrue(size.contains("video-params/w") && size.contains("video-params/h"))
        assertFalse("only the size is read", size.contains("video-codec") || size.contains("hwdec") || size.contains("frame-drop"))
    }

    @Test
    fun theSizeReadRunsWhereTheEngineSaysAndFailsOpen() = runBlocking {
        val executor = Executors.newSingleThreadExecutor { Thread(it, "decoded-size-reader") }
        try {
            val offMain = SizeEngine(executor.asCoroutineDispatcher(), 1920 to 1080)
            assertEquals(1920 to 1080, BingeQualityAdmission.readDecodedSize(offMain))
            assertEquals("decoded-size-reader", offMain.readOn?.substringBefore(" @"))
            val caller = SizeEngine(null, 1280 to 720)
            assertEquals(1280 to 720, BingeQualityAdmission.readDecodedSize(caller))
            assertEquals(Thread.currentThread().name.substringBefore(" @"), caller.readOn?.substringBefore(" @"))
            assertNull("a failed read is unknown, so the pick stays admitted",
                BingeQualityAdmission.readDecodedSize(SizeEngine(null, null, fail = true)))
            assertEquals("the default reads the stats row", 1920 to 800,
                BingeQualityAdmission.readDecodedSize(StatsEngine(listOf("Video codec" to "hevc", "Resolution" to "1920x800"))))
        } finally {
            executor.shutdownNow()
        }
    }

    @Test
    fun missingPictureEndsInAChoiceButNeverRacesPausedPlaybackOrAnEngineError() = runBlocking {
        val engine = SizeEngine(null, null)
        val waiting = PlaybackStartupEvidence.AWAITING
        val start = PlayerState(startupEvidence = waiting)
        for (evidence in listOf(waiting, PlaybackStartupEvidence.UNAVAILABLE)) {
            val initial = start.copy(startupEvidence = evidence)
            engine.state.value = initial.copy(hasEnded = true)
            assertTrue(BingeQualityAdmission.missingPicture(engine, evidence, 0L))
            engine.state.value = initial.copy(hasError = true)
            assertFalse(BingeQualityAdmission.missingPicture(engine, evidence, 0L))
            engine.state.value = initial.copy(isPaused = true)
            val resumed = async(start = CoroutineStart.UNDISPATCHED) {
                BingeQualityAdmission.missingPicture(engine, evidence, 0L)
            }
            assertFalse("do not reject a paused start", resumed.isCompleted)
            engine.state.value = initial.copy(positionMs = 2500L)
            assertTrue("clock without picture", withTimeout(2_000L) { resumed.await() })
            engine.state.value = initial.copy(isBuffering = true)
            val frame = async(start = CoroutineStart.UNDISPATCHED) {
                BingeQualityAdmission.missingPicture(engine, evidence, 0L)
            }
            assertFalse(frame.isCompleted)
            engine.state.value = start.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
            assertFalse("the new frame must be measured", withTimeout(2_000L) { frame.await() })
        }
    }

    private abstract class FakeEngine : PlayerEngine {
        override val state = MutableStateFlow(PlayerState())
        override fun load(playable: Playable) = Unit
        override fun play() = Unit
        override fun pause() = Unit
        override fun togglePause() = Unit
        override fun seekTo(positionMs: Long) = Unit
        override fun setPlaybackSpeed(speed: Float) = Unit
        override fun selectAudioTrack(id: Int) = Unit
        override fun selectSubtitleTrack(id: Int?) = Unit
        override fun addExternalSubtitle(url: String) = Unit
        override fun setSubtitleDelay(seconds: Double) = Unit
        override fun onEnterBackground() = Unit
        override fun onEnterForeground() = Unit
        override fun release() = Unit
        @androidx.compose.runtime.Composable
        override fun VideoSurface(modifier: androidx.compose.ui.Modifier, emberArgb: Int, scaleMode: VideoScaleMode) = Unit
    }

    private class SizeEngine(
        override val decodedSizeDispatcher: CoroutineDispatcher?,
        private val size: Pair<Int, Int>?,
        private val fail: Boolean = false,
    ) : FakeEngine() {
        var readOn: String? = null
        override fun decodedVideoSize(): Pair<Int, Int>? {
            readOn = Thread.currentThread().name
            if (fail) error("released")
            return size
        }
    }

    private class StatsEngine(private val stats: List<Pair<String, String>>) : FakeEngine() {
        override fun playbackStats() = stats
    }

    private fun flavorSource(flavor: String, path: String): String {
        val relative = "src/$flavor/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Missing $relative")
    }

    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Missing $relative")
    }
}
