package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.model.*
import com.vortx.android.ui.components.episodeRailPageIndex
import com.vortx.android.ui.components.episodeRailTargetIndex
import org.junit.Assert.*
import org.junit.Test

class PlayerRecoveryParityTest {
    private val outgoing = Playable("https://fixture.invalid/old.mkv", "Old")
    private val target = Episode("opaque-next", "Next", 2, 4)
    private val source = StreamSource("source-a", "Fixture", "Fixture")
    private val prefs = TrackPreferences(listOf("en"), listOf("en"), TrackPreferences.ForcedPolicy.OFF, emptyList())
    private fun resolved(gate: PlayerSourceSwitchCommitGate = PlayerSourceSwitchCommitGate(), rejected: () -> Unit = {}) =
        PlayerSourceSwitchResolution(Playable("https://fixture.invalid/new.mkv", "New"), source, gate, { true }, {}, rejected)

    @Test fun `failed episode and rejected commit retain exact target through retry without changing healthy mount`() {
        val initial = PlayerSourceSwitchState(1, outgoing, source)
        val requested = beginPlayerEpisodeSwitch(initial, target, PlayerSourceSwitchAuthority(1, 1))
        val pending = requireNotNull(requested.pendingEpisodeSwitch)
        val failure = completePlayerEpisodeSwitch(requested, pending, Result.failure(IllegalStateException("offline")))
        val failed = applyPlayerEpisodeSwitchCompletion(requested, pending, failure) { true }
        assertEquals(target, failed.failedEpisode); assertSame(outgoing, failed.playable); assertEquals(0L, failed.revision)
        val retry = beginPlayerEpisodeSwitch(failed, requireNotNull(failed.failedEpisode), PlayerSourceSwitchAuthority(1, 2))
        assertEquals(target.id, retry.pendingEpisodeSwitch?.episode?.id); assertEquals(target, retry.failedEpisode)
        val retryPending = requireNotNull(retry.pendingEpisodeSwitch)
        val gate = PlayerSourceSwitchCommitGate().also { it.invalidate() }; var rolledBack = false
        val success = completePlayerEpisodeSwitch(retry, retryPending, Result.success(resolved(gate) { rolledBack = true }))
        val rejected = applyPlayerEpisodeSwitchCompletion(retry, retryPending, success) { true }
        assertTrue(rolledBack); assertEquals(target, rejected.failedEpisode); assertSame(outgoing, rejected.playable)
        val acceptedRequest = beginPlayerEpisodeSwitch(rejected, target, PlayerSourceSwitchAuthority(1, 3))
        val acceptedPending = requireNotNull(acceptedRequest.pendingEpisodeSwitch)
        val accepted = applyPlayerEpisodeSwitchCompletion(acceptedRequest, acceptedPending,
            completePlayerEpisodeSwitch(acceptedRequest, acceptedPending, Result.success(resolved()))) { true }
        assertNull(accepted.failedEpisode); assertEquals(1L, accepted.revision)
    }

    @Test fun onlyAStillOpeningMeasuredEpisodeCanUseTheLongerStartupLimit() {
        val context = PlaybackContext(PlaybackContext.Owner("p", true), "show", target.id, "series", 2, 4,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val episode = outgoing.copy(watchPartyVideoId = target.id, mountIdentity = Any(), playbackContext = context,
            bingeMeasuredHeight = 1080, bingeQualityFloor = 1080)
        val opening = PlayerState(startupEvidence = PlaybackStartupEvidence.AWAITING, isBuffering = true,
            bufferedPositionMs = 500)
        assertEquals(45_000L, opening.watchdogLimitMs(episode, everAdvanced = false))
        assertEquals(20_000L, opening.watchdogLimitMs(episode, everAdvanced = true))
        val waiting = opening.copy(bufferedPositionMs = 0)
        assertEquals(45_000L, waiting.copy(metadata = PlaybackMetadata(width = 1920, height = 1080))
            .watchdogLimitMs(episode, false))
        assertEquals(45_000L, waiting.copy(durationMs = 1_800_000,
            audioTracks = listOf(PlayerTrack(1, "Main", null, fileAudio = true))).watchdogLimitMs(episode, false))
        for (other in listOf(outgoing, episode.copy(isTrailer = true), episode.copy(isLive = true),
            episode.copy(mountIdentity = null), episode.copy(userForcedSource = true), episode.copy(playbackContext = null),
            episode.copy(watchPartyVideoId = "elsewhere"), episode.copy(bingeMeasuredHeight = null),
            episode.copy(playbackContext = context.copy(type = "movie"))))
            assertEquals(30_000L, opening.watchdogLimitMs(other, false))
        for (state in listOf(waiting, opening.copy(isBuffering = false), opening.copy(hasError = true),
            opening.copy(hasEnded = true), opening.copy(isPaused = true), opening.copy(seekPending = true),
            opening.copy(engineFallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED),
            opening.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME),
            opening.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK),
            opening.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE)))
            assertEquals(30_000L, state.watchdogLimitMs(episode, false))
    }

    @Test fun remoteRetryRetainsOnlyTheFailedEpisodeDecisionAndNeverThePlayGrant() {
        for (destination in listOf(Episode("show:1:5", "Five", 1, 5), Episode("show:1:1", "One", 1, 1))) {
            for (action in listOf("pick", "automatic", "advance")) {
                val coordinator = PlayerSourceSwitchCoordinator()
                val original = PlayerSourceSwitchState(coordinator.replaceOuterSession(), outgoing, source)
                var state = original
                val pick = action == "pick"
                repeat(3) { attempt ->
                    val request = requireNotNull(coordinator.beginEpisodeRequest(state, destination))
                    val resolving = if (attempt == 0)
                        beginPlayerEpisodeSwitch(state, destination, request, automatic = action == "automatic",
                            advance = action == "advance", providerGesture = { true })
                    else beginPlayerEpisodeSwitch(state, requireNotNull(state.failedEpisode), request, retry = true)
                    val pending = requireNotNull(resolving.pendingEpisodeSwitch)
                    assertNull(coordinator.beginEpisodeRequest(resolving, destination))
                    assertEquals(destination, pending.episode)
                    if (attempt > 0 || action == "automatic") assertNull(pending.providerGesture)
                    assertEquals(pick, pending.manualPick)
                    if (attempt > 0) assertEquals(!pick, pending.automaticResolution)
                    val result = when (attempt) {
                        0 -> Result.failure(IllegalStateException("offline"))
                        1 -> Result.success(resolved(PlayerSourceSwitchCommitGate().also { it.invalidate() }))
                        else -> Result.success(resolved())
                    }
                    val ready = completePlayerEpisodeSwitch(resolving, pending, result)
                    state = applyPlayerEpisodeSwitchCompletion(resolving, pending, ready) { coordinator.isCurrent(request) }
                    if (attempt < 2) {
                        assertEquals("$action $attempt", !pick, pending.deniedAdvance(resolving, state))
                        assertEquals(destination, state.failedEpisode)
                        assertSame(original.playable, state.playable)
                        assertEquals(original.revision, state.revision)
                        val another = beginPlayerEpisodeSwitch(state, destination.copy(id = "stale"), request,
                            retry = true, providerGesture = { true })
                        assertNull(another.pendingEpisodeSwitch?.providerGesture)
                        assertTrue(requireNotNull(another.pendingEpisodeSwitch).automaticResolution)
                    } else {
                        assertNull(state.failedEpisode)
                        assertFalse(pending.deniedAdvance(resolving, state))
                        assertEquals(1L, state.revision)
                    }
                }
            }
        }
    }

    @Test fun `A B A failed completion cannot restore old target or publish into newer request`() {
        val original = PlayerSourceSwitchState(1, outgoing, source)
        val first = beginPlayerEpisodeSwitch(original, target, PlayerSourceSwitchAuthority(1, 1))
        val oldPending = requireNotNull(first.pendingEpisodeSwitch)
        val b = beginPlayerEpisodeSwitch(first, target.copy(id = "opaque-other"), PlayerSourceSwitchAuthority(1, 2))
        val aAgain = beginPlayerEpisodeSwitch(b, target, PlayerSourceSwitchAuthority(1, 3))
        val late = completePlayerEpisodeSwitch(first, oldPending, Result.failure(IllegalStateException("late")))
        assertSame(aAgain, applyPlayerEpisodeSwitchCompletion(aAgain, oldPending, late) { true })
        assertSame(aAgain, applyPlayerEpisodeSwitchCompletion(aAgain, requireNotNull(aAgain.pendingEpisodeSwitch),
            completePlayerEpisodeSwitch(aAgain, requireNotNull(aAgain.pendingEpisodeSwitch), Result.success(resolved()))) { false })
    }

    @Test fun `labelled French only file rejects automatic English but unknown and manual choices are preserved`() {
        val french = listOf(PlayerTrack(1, lang = "fr", title = "French"))
        assertTrue(knownWrongAutomaticAudio(french, prefs, false))
        assertFalse(knownWrongAutomaticAudio(french, prefs, false, manualAudio = true))
        assertFalse(knownWrongAutomaticAudio(french, prefs, false, manualSource = true))
        assertFalse(knownWrongAutomaticAudio(emptyList(), prefs, false))
        assertFalse(knownWrongAutomaticAudio(french + PlayerTrack(2, title = "Unknown", lang = null), prefs, false))
        assertFalse(knownWrongAutomaticAudio(french + PlayerTrack(2, title = "English", lang = "eng"), prefs, false))
        assertFalse(knownWrongAutomaticAudio(listOf(PlayerTrack(1, title = "Unknown", lang = "und")), prefs, false))
        assertFalse(knownWrongAutomaticAudio(listOf(PlayerTrack(1, title = "Unknown", lang = "zzz")), prefs, false))
    }

    @Test fun media3RestoresTheOriginalPreferencesAndLeavesSubsequentChoicesAlone() {
        val hint = Media3EpisodeAudio()
        val original = listOf("ja", "fr")
        assertNull(hint.onLoad(original, null))
        assertEquals(listOf("en"), hint.onLoad(original, "en"))
        assertNull(hint.onLoad(listOf("en"), "en"))
        assertEquals(listOf("hi"), hint.onLoad(listOf("en"), "hi"))
        assertEquals(original, hint.onLoad(listOf("hi"), null))
        assertNull(hint.onLoad(original, null))
        assertEquals(listOf("en"), hint.onLoad(emptyList(), "en"))
        assertEquals(emptyList<String>(), hint.onLoad(listOf("en"), null))
        assertEquals(listOf("en"), hint.onLoad(original, "en"))
        assertNull(hint.onLoad(listOf("de"), null))
    }

    @Test fun openOnTheProvenLanguageWithoutTreatingTheHintAsASelectedTrack() {
        val inherited = PlaybackAudioIntent("eng", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val episode = outgoing.copy(bingeMeasuredHeight = 2160, inheritedAudioIntent = inherited,
            mediaRef = MediaRef(isSeries = true, season = 1, episode = 2))
        assertEquals("en", episode.episodeOpeningLanguage())
        assertEquals("hi", episode.copy(inheritedAudioIntent = inherited.copy(language = "hin")).episodeOpeningLanguage())
        assertEquals(MountedAudioVerdict.UNVERIFIED, inheritedAudioDecision(inherited, emptyList()).verdict)
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(inherited,
            listOf(PlayerTrack(2, "Main", "jpn", selected = true))).verdict)
        assertNull(episode.copy(bingeMeasuredHeight = null).episodeOpeningLanguage())
        assertNull(episode.copy(mediaRef = MediaRef(isSeries = false)).episodeOpeningLanguage())
        assertNull(episode.copy(inheritedAudioIntent = null).episodeOpeningLanguage())
        assertNull(episode.copy(audioUrl = "https://fixture.invalid/audio").episodeOpeningLanguage())
        assertNull(episode.copy(url = "file:///fixture.mkv").episodeOpeningLanguage())
        assertNull(episode.copy(isTrailer = true).episodeOpeningLanguage())
        assertNull(episode.copy(isLive = true).episodeOpeningLanguage())
        assertNull(episode.copy(userForcedSource = true).episodeOpeningLanguage())
        assertNull(episode.copy(inheritedAudioIntent = inherited.copy(variant = "en-GB")).episodeOpeningLanguage())
        assertNull(episode.copy(inheritedAudioIntent = inherited.copy(role = PlaybackAudioIntent.Role.COMMENTARY))
            .episodeOpeningLanguage())
        assertNull(episode.copy(inheritedAudioIntent = inherited.copy(language = "en,sid=2")).episodeOpeningLanguage())
    }

    @Test fun inheritedHindiMainRejectsWrongLanguageAndRoleDespiteEnglishPreference() {
        val wanted = PlaybackAudioIntent.fromTrack(PlayerTrack(9, "Hindi Main", "hin"))
        val english = PlayerTrack(9, "English", "eng", selected = true)
        assertEquals(9, TrackSelector.select(listOf(english), emptyList(), prefs).audioId)
        for (wrong in listOf(english, PlayerTrack(10, "Hindi Commentary", "hi"), PlayerTrack(11, "Audio Description", "hin"))) {
            val result = inheritedAudioDecision(wanted, listOf(wrong))
            assertTrue(result.matches.isEmpty())
            assertEquals(MountedAudioVerdict.WRONG, result.verdict)
        }
        val commentary = PlaybackAudioIntent.fromTrack(PlayerTrack(22, "Hindi Commentary", "hi"))
        val main = PlayerTrack(8, "Main", "hin", selected = true)
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(commentary, listOf(main)).verdict)
    }

    @Test fun lateHindiMustActuallyReplaceTheSelectedEnglishDefault() {
        val wanted = PlaybackAudioIntent.fromTrack(PlayerTrack(9, "Hindi", "hi"))
        val english = PlayerTrack(9, "English", "eng", selected = true)
        val hindi = PlayerTrack(34, "Hindi", "hin")
        val tracks = listOf(english, PlayerTrack(2, "Hindi Commentary", "hi"), hindi)
        val pending = inheritedAudioDecision(wanted, tracks)
        assertEquals(listOf(34), pending.matches.map { it.id })
        assertEquals(MountedAudioVerdict.WRONG, pending.verdict)
        val applied = tracks.map { it.copy(selected = it.id == 34) }
        assertEquals(MountedAudioVerdict.ACCEPTED, inheritedAudioDecision(wanted, applied).verdict)
        assertEquals(MountedAudioVerdict.UNVERIFIED, inheritedAudioDecision(wanted, listOf(hindi)).verdict)
        assertEquals(MountedAudioVerdict.UNVERIFIED, inheritedAudioDecision(wanted, listOf(english, hindi.copy(selected = true))).verdict)
    }

    @Test fun unconfirmedAudioRequiresAChoiceAndManualSourcesRemainExempt() {
        val wanted = PlaybackAudioIntent.fromTrack(PlayerTrack(9, "Hindi", "hin"))
        assertEquals(MountedAudioVerdict.UNVERIFIED, inheritedAudioDecision(wanted, emptyList()).verdict)
        for (lang in listOf(null, "und", "unknown", "zzz", "hix", "Hindi")) {
            val result = inheritedAudioDecision(wanted, listOf(PlayerTrack(9, "Hindi", lang, selected = true)))
            assertTrue(result.matches.isEmpty())
            assertEquals(MountedAudioVerdict.UNVERIFIED, result.verdict)
        }
        val auto = outgoing.copy(inheritedAudioIntent = wanted)
        assertEquals(wanted, auto.requiredPlaybackAudio(localSession = false))
        assertNull(auto.requiredPlaybackAudio(localSession = true))
        assertNull(auto.copy(userForcedSource = true).requiredPlaybackAudio(localSession = false))
        assertNull(auto.copy(isLive = true).requiredPlaybackAudio(localSession = false))
        assertNull(auto.copy(isTrailer = true).requiredPlaybackAudio(localSession = false))
        assertNull(outgoing.requiredPlaybackAudio(localSession = false))
        val b = source.copy(id = "source-b")
        val c = source.copy(id = "source-c")
        val ledger = AutomaticAudioAlternates(maxAlternates = 1)
        assertEquals(b, ledger.next(source, listOf(b)))
        assertNull(ledger.next(b, listOf(c)))
    }

    @Test fun regionSeparatorsCannotTurnEstonianIntoSpanishOrRomanianIntoRussian() {
        for ((locale, correct, wrong) in listOf(Triple(" est_EE ", "et", "es"), Triple("rum_RO", "ro", "ru"),
            Triple("est-EE", "et", "es"), Triple("ron-RO", "ro", "ru"))) {
            val track = PlayerTrack(1, "Main", locale, selected = true)
            assertEquals(correct, PlaybackAudioIntent.fromTrack(track).language)
            val right = PlaybackAudioIntent(correct, PlaybackAudioIntent.Role.MAIN)
            val other = PlaybackAudioIntent(wrong, PlaybackAudioIntent.Role.MAIN)
            assertEquals(MountedAudioVerdict.ACCEPTED, inheritedAudioDecision(right, listOf(track)).verdict)
            assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(other, listOf(track)).verdict)
            assertTrue(other.matchingTracks(listOf(track)).isEmpty())
        }
    }

    @Test fun knownIsoThreeLetterTracksCannotCollapseToAnUnrelatedLanguagePrefix() {
        for ((raw, intended, unrelated) in listOf(Triple("jav_ID", "jv", "ja"), Triple("gla-GB", "gd", "gl"))) {
            val track = PlayerTrack(5, "Main", raw, selected = true)
            assertEquals(intended, PlaybackAudioIntent.fromTrack(track).language)
            fun verdict(code: String) = inheritedAudioDecision(PlaybackAudioIntent(code, PlaybackAudioIntent.Role.MAIN),
                listOf(track)).verdict
            assertEquals(MountedAudioVerdict.ACCEPTED, verdict(intended))
            assertEquals(MountedAudioVerdict.WRONG, verdict(unrelated))
        }
    }

    @Test fun everyAvailableIsoLanguageAgreesWithItsThreeLetterCode() {
        val current = mapOf("iw" to "he", "in" to "id", "ji" to "yi")
        val mismatches = java.util.Locale.getISOLanguages().mapNotNull { two ->
            val three = java.util.Locale.forLanguageTag(two).isO3Language
            val expected = current[two] ?: two
            val actual = playbackAudioLanguage(three)
            if (expected == actual && playbackAudioLanguage(two) == expected) null else "$three ($two) -> $actual"
        }
        assertTrue(mismatches.toString(), mismatches.isEmpty())
    }

    @Test fun manualAudioIsBestEffortAndLateRejectionUsesTheLastAdmittedPosition() {
        val screen = java.io.File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        assertTrue(screen.contains("remember(key.outerSessionId)"))
        assertTrue(screen.contains("sessionAudio.value = selected"))
        assertTrue(screen.contains("admission.intent ?: admission.preferred"))
        assertTrue(screen.contains("admission.preferredTracks(audioTracks).isEmpty()"))
        assertTrue(screen.contains("latestPositionMs = { admission.position.positionMs }"))
        assertTrue(screen.contains("dispatch(admission.position.positionMs)"))
        assertTrue(screen.contains("admission.position.observe(playerState"))
        assertFalse(screen.contains("if (awaitingQuality) currentPlayable.startPositionMs"))
    }

    @Test fun manualEpisodeAndSourceChangesPreferTheChosenHindiRoleWithoutRequiringIt() {
        val hindi = PlaybackAudioIntent.fromTrack(PlayerTrack(9, "Hindi Commentary", "hin"))
        val english = PlayerTrack(9, "English", "eng", selected = true)
        val main = PlayerTrack(21, "Hindi", "hi")
        val commentary = PlayerTrack(42, "Hindi Commentary", "hin_IN")
        for (manual in listOf(outgoing, outgoing.copy(userForcedSource = true))) {
            assertNull(manual.requiredPlaybackAudio(false))
            assertEquals(hindi, manual.preferredPlaybackAudio(hindi, false))
            assertEquals(9, TrackSelector.select(listOf(english, main, commentary), emptyList(), prefs).audioId)
            assertEquals(listOf(commentary), manual.preferredPlaybackAudio(hindi, false)
                ?.matchingTracks(listOf(english, main, commentary)))
            assertTrue(manual.preferredPlaybackAudio(hindi, false)?.matchingTracks(listOf(english, main)).isNullOrEmpty())
        }
        val automatic = outgoing.copy(inheritedAudioIntent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        assertNull(automatic.preferredPlaybackAudio(hindi, false))
        assertNull(outgoing.preferredPlaybackAudio(hindi, true))
        assertNull(outgoing.preferredPlaybackAudio(null, false))
    }

    @Test fun aLateAudioChangeCannotRewindOrAdvanceRecoveryAndBackwardSeeksStayValid() {
        val wanted = PlaybackAudioIntent("hi", PlaybackAudioIntent.Role.MAIN)
        val good = PlayerState(positionMs = 1_320_000, durationMs = 3_600_000,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            audioTracks = listOf(PlayerTrack(1, "Hindi", "hin", selected = true)))
        val wrong = good.copy(positionMs = 1_360_000, audioTracks = listOf(PlayerTrack(7, "English", "eng", selected = true)))
        val point = AdmittedPlayerPosition(outgoing.copy(startPositionMs = 15_000L))
        point.observe(good, pending = true, terminal = false, required = wanted)
        assertEquals(15_000L, point.positionMs)
        point.observe(good, false, false, wanted)
        // A newly reported selected track can arrive one composition before the delayed verdict.
        point.observe(wrong, false, false, wanted)
        point.observe(wrong.copy(positionMs = 0), true, false, wanted)
        assertEquals(1_320_000L, point.positionMs)
        point.observe(good.copy(positionMs = 600_000L, isPaused = true), false, false, wanted)
        point.observe(good.copy(positionMs = 0, hasError = true), false, false, wanted)
        point.observe(good, false, true, wanted)
        assertEquals(600_000L, point.positionMs)
        point.observe(good.copy(positionMs = 0), false, false, wanted)
        assertEquals(0L, point.positionMs)
        assertEquals(0L, AdmittedPlayerPosition(outgoing).positionMs)
    }

    @Test fun mountedPlayerVerifiesActualAudioAndGuardsWritesAcrossBothShellRetries() {
        fun read(relative: String) = java.io.File("src/main/kotlin/com/vortx/android/$relative.kt").readText()
        val screen = read("player/PlayerScreen")
        assertFalse(screen.contains("intentTracks.ifEmpty { audioTracks }"))
        assertFalse(screen.contains("playbackAudioIntent != null || trackSelectionPhases.audio"))
        assertTrue(screen.contains("remember(key) { PlayerMountAdmission(playable, localSession, sessionAudio) }"))
        assertTrue(screen.contains("pendingPicture || audio != MountedAudioVerdict.ACCEPTED"))
        assertTrue(screen.contains("val awaitingQuality by admission.pending"))
        assertTrue(screen.contains("valid = { pos, dur -> !awaitingQuality"))
        assertTrue(screen.contains("!playerState.hasEnded || awaitingQuality"))
        assertTrue(screen.contains("if (!s.isPaused && !awaitingQuality"))
        assertTrue(screen.contains("inheritedAudioDecision(intent, tracks)"))
        assertTrue(screen.contains("trackSelectionPhases = trackSelectionPhases.holdAudio()"))
        assertTrue(screen.contains("admission.holdAudio("))
        assertTrue(screen.contains("audioVerdict != MountedAudioVerdict.WRONG"))
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val host = read(path)
            assertTrue(host.contains("notePlaybackAudioIntent(intent)"))
            assertTrue(host.contains("?.admittedAutomaticSwitches().orEmpty()"))
        }
        val phone = read("ui/VortXApp")
        assertTrue(phone.substringAfter("onEnded = {").substringBefore("onSourceFailed =").contains("ownsReplacement()"))
        assertTrue(phone.substringAfter("val nextEp = upNext").substringBefore("UpNextOverlay(")
            .contains("nextEp != null && advanceVm != null && ownsReplacement()"))
        assertTrue(phone.substringAfter("fun requestNext(automatic: Boolean)").substringBefore("UpNextOverlay(")
            .contains("!ownsReplacement()"))
    }

    @Test fun `automatic audio alternates are three total sources and cannot revisit ABA source`() {
        val source = this.source.copy(title = "Fixture 1080p", bingeGroup = "release")
        val b = source.copy(id = "source-b"); val c = source.copy(id = "source-c"); val d = source.copy(id = "source-d")
        val ledger = AutomaticAudioAlternates()
        assertEquals(b, ledger.next(source, listOf(source, b, c)))
        assertEquals(c, ledger.next(b, listOf(source, b, c)))
        assertNull(ledger.next(c, listOf(source, b, c, d)))
        val initial = PlayerSourceSwitchState(1, outgoing, source)
        val auto = beginPlayerSourceSwitch(initial, b, PlayerSourceSwitchAuthority(1, 1), automatic = true)
        val manual = beginPlayerSourceSwitch(initial, b, PlayerSourceSwitchAuthority(1, 2))
        fun accepted(state: PlayerSourceSwitchState): Playable {
            val pick = PlayerSourceSwitchResolution(Playable("https://fixture.invalid/new.mkv", "New"),
                b, PlayerSourceSwitchCommitGate(), { true }, {})
            val next = completePlayerSourceSwitch(state, state.pendingSwitch!!, Result.success(pick), 0).state
            assertSame(b, next.currentSource)
            return next.playable
        }
        assertFalse(accepted(auto).userForcedSource)
        assertTrue(accepted(manual).userForcedSource)
        // A reply for A no longer represents a successful switch to B.
        assertSame(outgoing, completePlayerSourceSwitch(manual, manual.pendingSwitch!!,
            Result.success(resolved()), 0).state.playable)
    }

    @Test fun `tiny cast duration cannot report a near end ratio including short metadata and manual file`() {
        assertFalse(canReportPlayerProgress(outgoing, 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(expectedDurationMs = 300_000), 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(userForcedSource = true), 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(isTrailer = true), 60_000, 120_000))
        assertTrue(canReportPlayerProgress(outgoing, 1_000, 2_700_000))
        assertTrue(canReportPlayerProgress(outgoing.copy(expectedDurationMs = 300_000), 1_000, 300_000))
    }

    @Test fun `thirty second error clip cannot report or complete around ten minute runtime`() {
        val clip = 30_016L
        for (expected in listOf(0L, 600_000L, 601_000L, 605_000L, 660_000L, 7_200_000L)) {
            val playable = outgoing.copy(expectedDurationMs = expected, userForcedSource = true)
            assertTrue(isJunkPlayerDuration(clip, playable))
            assertTrue(isJunkPlayerEof(clip, clip, playable))
            assertFalse(canReportPlayerProgress(playable, clip, clip))
        }
    }

    @Test fun `a late cut still rejects the end with or without catalogue runtime or manual selection`() {
        for (expected in listOf(0L, 2_700_000L, 2_400_000L)) {
            for (forced in listOf(false, true)) {
                val playable = outgoing.copy(expectedDurationMs = expected, userForcedSource = forced)
                assertTrue(isJunkPlayerEof(2_610_000L, 2_700_000L, playable))
                assertFalse(isJunkPlayerEof(2_699_000L, 2_700_000L, playable))
            }
        }
    }

    @Test fun `a forced or automatic early end cannot publish a watched ratio but Back and a real finish still can`() {
        val cut = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        for (forced in listOf(false, true)) {
            val playable = outgoing.copy(userForcedSource = forced)
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("local", PlaybackOwnerToken(), { true },
                { pos, dur -> canReportPlayerProgress(playable, pos, dur) }, { writes.add(it) })
            timeline.exit(cut, playable, viewerExit = true)
            assertTrue(writes.isEmpty())
            assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0)
            val back = cut.copy(hasEnded = false, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
            timeline.exit(back, playable, viewerExit = true)
            assertEquals(back.positionMs, writes.single().positionMs)
            assertEquals(96.6667, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0001)
            val end = cut.copy(positionMs = cut.durationMs)
            timeline.finish(end.positionMs, end.durationMs)
            assertEquals(end.positionMs, writes.last().positionMs)
            assertEquals(100.0, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0)
            assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(rejected = true)), 0.0)
        }
    }

    @Test fun `a rejected local end still flushes the protected Cast position`() {
        val playable = outgoing.copy(userForcedSource = true)
        val writes = mutableListOf<PlayerProgressSnapshot>()
        val timeline = PlayerProgressTimeline("owner", PlaybackOwnerToken(), { true },
            { pos, dur -> canReportPlayerProgress(playable, pos, dur) }, { writes.add(it) })
        val remote = CastConfirmedProgress("owner", 1_200_000L, 2_700_000L)
        timeline.remote(remote, active = true, resumePositionMs = null)
        timeline.remote(remote, active = false, resumePositionMs = remote.positionMs)
        val s = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        timeline.exit(s, playable)
        assertEquals(PlayerProgressSnapshot("owner", remote.positionMs, remote.durationMs), writes.single())
    }

    @Test fun `decoder tail matches Apple at both clamps and the millisecond boundary`() {
        for ((duration, tail) in listOf(
            10_000L to 2_000L, 100_000L to 2_000L, 1_320_000L to 13_200L,
            1_320_099L to 13_200L, 10_000_000L to 30_000L,
        )) {
            val playable = outgoing.copy(expectedDurationMs = duration)
            assertFalse("within tail at $duration", isJunkPlayerEof(duration - tail, duration, playable))
            assertTrue("before tail at $duration", isJunkPlayerEof(duration - tail - 1L, duration, playable))
        }
    }

    @Test fun `a plausible shorter cut uses its own end rather than the catalogue runtime`() {
        val playable = outgoing.copy(expectedDurationMs = 2_700_000L)
        assertFalse(isJunkPlayerEof(2_376_000L, 2_400_000L, playable))
        assertTrue(isJunkPlayerEof(2_375_999L, 2_400_000L, playable))
    }

    @Test fun `live and trailers bypass the tail while an unknown duration keeps the junk check`() {
        for (special in listOf(outgoing.copy(isLive = true), outgoing.copy(isTrailer = true))) {
            assertFalse(isJunkPlayerDuration(30_000L, special))
            assertFalse(isJunkPlayerEof(1_000L, 30_000L, special))
            assertFalse(isJunkPlayerEof(1_000L, 1_320_000L, special))
            assertFalse(canReportPlayerProgress(special, 29_000L, 30_000L))
        }
        val playable = outgoing.copy(expectedDurationMs = 2_700_000L)
        assertTrue(isJunkPlayerEof(10_000L, 0L, playable))
        assertFalse(isJunkPlayerEof(2_610_000L, 0L, playable))
        assertFalse(isJunkPlayerEof(2_610_000L, 0L, outgoing))
    }

    @Test fun `duration clears cannot hide a cut and a new file inherits no evidence`() {
        val playing = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L)
        for (clear in listOf(0L, -1L, Long.MIN_VALUE + 1L)) {
            val end = playing.observedDurationMs(clear)
            assertEquals(2_700_000L, end)
            assertTrue(isJunkPlayerEof(playing.positionMs, end, outgoing))
            assertEquals(0L, freshPlayerStateForLoad().observedDurationMs(clear))
        }
        assertEquals(2_620_000L, playing.observedDurationMs(2_620_000L))
    }

    @Test fun `matching short film and shorter legitimate cut can still complete`() {
        val shortFilm = outgoing.copy(expectedDurationMs = 30_000L)
        val cut = outgoing.copy(expectedDurationMs = 605_000L)
        for ((playable, duration) in listOf(shortFilm to 30_016L, cut to 480_000L)) {
            assertFalse(isJunkPlayerDuration(duration, playable))
            assertFalse(isJunkPlayerEof(duration, duration, playable))
            assertTrue(canReportPlayerProgress(playable, duration, duration))
        }
    }

    @Test fun `episode rails restore opaque current target and clamp page boundaries`() {
        val ids = List(100) { "opaque-$it" }
        assertEquals(87, episodeRailTargetIndex(ids, "opaque-87")); assertNull(episodeRailTargetIndex(ids, "missing"))
        assertEquals(92, episodeRailPageIndex(87, 5, 100, true)); assertEquals(82, episodeRailPageIndex(87, 5, 100, false))
        assertEquals(0, episodeRailPageIndex(0, 0, 100, false)); assertEquals(99, episodeRailPageIndex(99, 5, 100, true))
        assertEquals(0, episodeRailPageIndex(5, 5, 0, true))
    }
}
