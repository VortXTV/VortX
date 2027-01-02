package com.vortx.android.player

import com.vortx.android.engine.StreamRanking
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class PlayerSourceSwitchingTest {

    @Test fun panelAndPreviousKeepOnlyTheChosenOwnersPositionIncludingManualRetry() {
        val owner = PlaybackContext.Owner("viewer", true)
        fun context(n: Int) = PlaybackContext(owner, "series", "ep-$n", "series", 1, n, "Show", null,
            PlaybackContext.Provenance(null, null, false, null, null), nativeSessionRevision = 17)
        val current = Playable("https://fixture.invalid/current", "Current", startPositionMs = 417_000,
            playbackContext = context(3), watchPartyVideoId = "ep-3")
        val row = StreamSource("row", "Fixture", "Target")
        fun accept(n: Int, automatic: Boolean = false, advance: Boolean = false, retry: Boolean = false,
                   actual: PlaybackContext = context(n), start: Long = 83_000L,
                   shown: PresentedEpisodes = PresentedEpisodes()): Long {
            val episode = Episode("ep-$n", "Target", 1, n)
            val mounted = PlayerSourceSwitchState(12L, current, null, presentedEpisodes = shown,
                failedEpisode = episode.takeIf { retry }, failedEpisodeWasPick = retry && !advance && !automatic)
            val state = beginPlayerEpisodeSwitch(mounted, episode, PlayerSourceSwitchAuthority(12L, 3L),
                automatic = automatic, advance = advance, retry = retry)
            val result = PlayerSourceSwitchResolution(Playable("https://fixture.invalid/target", "Target",
                startPositionMs = start, playbackContext = actual, watchPartyVideoId = episode.id),
                row, PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {})
            val pending = requireNotNull(state.pendingEpisodeSwitch)
            val accepted = completePlayerEpisodeSwitch(state, pending, Result.success(result)).state
            assertEquals(0L, accepted.forEngine(-1L).startPositionMs)
            assertEquals(if (accepted.episodeResume != null) 0L else 61_000L, accepted.forEngine(61_000L).startPositionMs)
            assertEquals(accepted.playable.startPositionMs > 0L, accepted.episodeResume != null)
            return accepted.playable.startPositionMs
        }
        val shown = PresentedEpisodes()
        val target = current.copy(playbackContext = context(4), watchPartyVideoId = "ep-4")
        for (evidence in listOf(PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.AUDIO_ONLY,
            PlaybackStartupEvidence.UNAVAILABLE, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT)) {
            shown.record(target, evidence)
            assertEquals(0L, accept(4, advance = true, shown = shown))
        }
        for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            shown.record(target, evidence)
            assertEquals(83_000L, accept(4, advance = true, shown = shown))
            assertEquals(83_000L, accept(4, automatic = true, shown = shown))
            assertEquals(83_000L, accept(4, automatic = true, retry = true, shown = shown))
            assertEquals(0L, accept(5, automatic = true, shown = shown))
            assertEquals(0L, accept(4, automatic = true, shown = shown, actual = context(5)))
            assertEquals(0L, accept(4, automatic = true, shown = shown, actual = context(4).copy(nativeSessionRevision = 18)))
            val next = Episode("ep-4", "Target", 1, 4)
            assertFalse(shown.contains(current.copy(playbackContext = context(3).copy(contentId = "different")), next))
            assertFalse(shown.contains(current.copy(playbackContext = context(3).copy(owner = owner.copy(profileId = "other"))), next))
            assertFalse(shown.contains(current.copy(playbackContext = context(3).copy(nativeSessionRevision = 18)), next))
            assertFalse(shown.contains(current, next.copy(season = 2)))
            shown.clear()
            assertEquals(0L, accept(4, advance = true, shown = shown))
        }
        for (retry in listOf(false, true)) {
            assertEquals(0L, accept(4, advance = true, retry = retry))
            assertEquals(0L, accept(4, automatic = true, retry = retry))
            assertEquals(0L, accept(4, automatic = true, advance = true, retry = retry))
            assertEquals(0L, accept(2, actual = context(3)))
            assertEquals(0L, accept(2, actual = context(2).copy(owner = owner.copy(profileId = "other"))))
            assertEquals(0L, accept(2, actual = context(2).copy(nativeSessionRevision = 19)))
            assertEquals(0L, accept(2, actual = context(2).copy(contentId = "other")))
            assertEquals(0L, accept(2, actual = context(2).copy(season = 3)))
            assertEquals(0L, accept(2, actual = context(2).copy(episode = 4)))
            assertEquals(0L, accept(2, start = -1L))
            assertEquals(0L, accept(2, start = 5_000L))
            assertEquals(5_001L, accept(2, start = 5_001L))
            for (n in listOf(4, 2, 7)) assertEquals("ep=$n retry=$retry", 83_000L, accept(n, retry = retry))
        }
    }

    @Test fun roleAtHandoffProtectsAGuestSpotWithoutAJumpAndRestoresASoloViewer() = runBlocking {
        val from = openingState()
        val episode = Episode("episode-3", "Next", 1, 3)
        val file = from.playable.copy(watchPartyVideoId = episode.id, startPositionMs = 1_530_000L,
            playbackContext = from.playable.playbackContext!!.copy(videoId = episode.id, episode = 3))
        for (initial in listOf(true, false)) for (onReturn in listOf(true, false)) for (cancel in listOf(true, false)) {
            val coordinator = PlayerSourceSwitchCoordinator()
            val id = coordinator.replaceOuterSession()
            var guest = initial
            val request = beginPlayerEpisodeSwitch(from.copy(outerSessionId = id), episode,
                requireNotNull(coordinator.beginRequest(id)))
            var installed: PlayerSourceSwitchState? = null
            resolveAndApplyPlayerEpisodeSwitch(coordinator, request.pendingEpisodeSwitch!!, resolver = {
                guest = onReturn
                if (cancel) coordinator.invalidateIfCurrent(id)
                Result.success(PlayerSourceSwitchResolution(file, StreamSource("a", "Fixture", "1080p"),
                    PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {}))
            }, currentState = { request }, followingHost = { guest }) { accepted, acknowledge ->
                installed = accepted
                acknowledge()
            }
            if (cancel) {
                assertNull(installed)
                continue
            }
            val mounted = requireNotNull(installed)
            val opening = requireNotNull(mounted.episodeResume)
            assertEquals(if (onReturn) 0L else 1_530_000L, mounted.playable.startPositionMs)
            assertTrue(opening.protecting)
            assertEquals(onReturn, opening.followingOnly)
            assertEquals(!onReturn, opening.pending)
            assertEquals(1_530_000L, opening.protectedPositionMs)
            assertEquals(if (onReturn) 12_000L else 1_530_000L, mounted.retryPosition(12_000L))
            assertEquals(0L, mounted.forEngine(-1L).startPositionMs)
            assertEquals(if (onReturn) 12_000L else 0L, mounted.forEngine(12_000L).startPositionMs)
        }
        val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        assertTrue("followingHost = ::partyFollower" in screen)
        val control = screen.substringAfter("val adjustment = control.adjustment(").substringBefore("when (control.action)")
        assertTrue(control.indexOf("progressTimeline.followHostClock(current)") in 0 until control.indexOf("adjustment.seekToMs"))
    }

    @Test fun guestProtectionOnlyFollowsACompatibleReplacementAndNeverBecomesAnOpeningSeek() {
        val original = openingState("A")
        val guest = original.copy(playable = original.playable.copy(startPositionMs = 0),
            episodeResume = ManualEpisodeResume.protectOnly(83_000L))
        fun replace(incoming: Playable): PlayerSourceSwitchState {
            val state = beginPlayerSourceSwitch(guest, source("retry", "Show 1080p"), PlayerSourceSwitchAuthority(12L, 4L))
            return completePlayerSourceSwitch(state, requireNotNull(state.pendingSwitch), Result.success(resolution(incoming)),
                latestPositionMs = 12_000L).state
        }
        val next = openingState("A").playable.copy(startPositionMs = 0L, mountIdentity = Any())
        val ready = replace(next)
        val guard = requireNotNull(ready.episodeResume)
        assertTrue(guard !== guest.episodeResume && guard.followingOnly && !guard.pending)
        assertEquals(83_000L, guard.protectedPositionMs)
        assertEquals(12_000L, ready.playable.startPositionMs)
        assertEquals(16_000L, ready.forEngine(16_000L).startPositionMs)
        val context = requireNotNull(next.playbackContext)
        assertNull(replace(next.copy(playbackContext = context.copy(videoId = "other"))).episodeResume)
        assertNull(replace(next.copy(playbackContext = context.copy(owner = context.owner.copy(profileId = "other")))).episodeResume)
        assertNull(replace(openingState("B").playable).episodeResume)
        requireNotNull(guest.episodeResume).retire()
        assertNull(replace(next).episodeResume)
    }

    @Test fun onlyPicksAndPresentedEpisodesRequestTheTargetClockAndDeferItToTheMountedEngine() {
        val base = File("src/main/kotlin/com/vortx/android")
        val player = base.resolve("player/PlayerScreen.kt").readText()
        assertTrue("onSwitchEpisode = { requestEpisodeSwitch(it) }" in player)
        assertTrue("advance = shortcut == PlayerKeyboardShortcut.NEXT_EPISODE" in player)
        assertTrue("requestEpisodeSwitch(episode, advance = true)" in player)
        assertTrue("providerGesture = request.providerGesture, advance = true" in player)
        val vm = base.resolve("ui/viewmodel/DetailViewModel.kt").readText().substringAfter("suspend fun resolveEpisodeSwitch(")
        assertTrue("fun resumePick() = !automatic && !advance || resumeRequested() || canResumeShownEpisode(target)" in vm)
        assertTrue("shown.record(currentPlayable, state.startupEvidence)" in player)
        assertTrue("remember(series?.owner, series?.nativeSessionRevision, series?.contentId)" in player)
        assertTrue("presentedEpisodes = presented," in player)
        assertTrue("DisposableEffect(presented) { onDispose { presented.clear() } }" in player)
        assertTrue("startPositionMs = if (resumePick()) resolved.startPositionMs else 0L" in vm)
        val claim = vm.substringAfter("preparedEpisodeSlot.claim(target.id)").substringBefore("val previousTarget")
        assertTrue(claim.indexOf("!resumePick() -> 0L") in 0 until claim.indexOf("repo.preparedEpisodePositionMs("))
        assertTrue("preparedEpisodeResolution(claimed, target, detail, selection, start)" in claim)
        assertTrue("?.let(::canResumeShownEpisode) == true" in vm)
        assertTrue("peek.playable.copy(startPositionMs = position" in vm)
        assertTrue("val playableForEngine = mountedSource.forEngine(resumeAt)" in player)
        assertTrue("it.episodeResume = mountedSource.episodeResume" in player)
        assertTrue("progressTimeline.resumeEpisode(sample, engineHolder)" in player.substringAfter("engine.state.collect { sample ->"))
    }

    private fun openingState(edition: String? = null): PlayerSourceSwitchState {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "series", "episode-2", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null), nativeSessionRevision = 17)
        val file = edition?.let(::serverFile) ?: Playable("https://fixture.invalid/opening", "Opening")
        val playable = file.copy(startPositionMs = 83_000L, playbackContext = context, watchPartyVideoId = context.videoId)
        return PlayerSourceSwitchState(12L, playable, null, episodeResume = ManualEpisodeResume(83_000L))
    }

    @Test fun firstFrameAndPendingSeekCannotReplaceTheClockUsedForRetry() {
        val state = openingState()
        val clock = AdmittedPlayerPosition(state.playable)
        val opening = requireNotNull(state.episodeResume)
        val frame = PlayerState(positionMs = 1_000, durationMs = 2_700_000,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, seekLoad = 3, seekRevision = 3)
        clock.observe(frame, pending = false, terminal = false, required = null, opening = opening)
        assertEquals(83_000L, clock.positionMs)
        clock.observe(frame.copy(positionMs = 300, seekRevision = 4, seekPending = true), false, false, null, opening)
        assertEquals(83_000L, clock.positionMs)
        val token = Any()
        opening.observe(token, frame) { frame.copy(seekRevision = 4, seekPending = true) }
        val landed = frame.copy(positionMs = 83_040, seekRevision = 4, seekLandingMs = 83_040)
        opening.observe(token, landed) { error("The original target was already reached") }
        clock.observe(landed, false, false, null, opening)
        assertEquals(83_040L, clock.positionMs)
        clock.observe(landed.copy(positionMs = 0L, seekRevision = 5, seekLandingMs = 0), false, false, null, opening)
        assertEquals(0L, clock.positionMs)
        assertEquals(0L, state.retryPosition(clock.positionMs))
        assertEquals(1_000L, state.forEngine(1_000L).startPositionMs)
        assertNull(state.playable.episodeRetryStart(state.playable, 83_000L, opening.pending))
    }

    @Test fun selectingThePendingNextEpisodeRetainsOneRequestAndRestoresOnlyItsLocalPosition() {
        val next = Episode("episode-3", "Third", 1, 3)
        for (automatic in listOf(false, true)) for (pick in listOf("same", "other season", "Next", "other viewer")) {
            val coordinator = PlayerSourceSwitchCoordinator()
            val initial = openingState().copy(outerSessionId = coordinator.replaceOuterSession(), episodeResume = null)
            val authority = requireNotNull(coordinator.beginEpisodeRequest(initial, next))
            val waiting = beginPlayerEpisodeSwitch(initial, next, authority, automatic = automatic, advance = !automatic)
            val pending = requireNotNull(waiting.pendingEpisodeSwitch)
            val gesture = pending.providerGesture
            val selected = if (pick == "other season") next.copy(season = 2) else next.copy(title = "Updated")
            assertNull(coordinator.beginEpisodeRequest(waiting, selected, fromDrawer = pick != "Next"))
            assertTrue(coordinator.isCurrent(authority))
            assertSame(gesture, pending.providerGesture)
            assertFalse(pending.manualPick)
            assertEquals(automatic, pending.automaticResolution)
            assertEquals(pick == "same" || pick == "other viewer", pending.resumeRequested)
            val previous = requireNotNull(initial.playable.playbackContext)
            val context = previous.copy(videoId = next.id, episode = next.episode,
                owner = if (pick == "other viewer") previous.owner.copy(profileId = "guest") else previous.owner)
            val incoming = initial.playable.copy(playbackContext = context, watchPartyVideoId = next.id,
                startPositionMs = 901_000L, mountIdentity = Any())
            val resolved = PlayerSourceSwitchResolution(incoming, source("row", "Target"),
                PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {})
            val result = completePlayerEpisodeSwitch(waiting, pending, Result.success(resolved))
            assertTrue(result.requestAccepted)
            assertEquals(if (pick == "same") 901_000L else 0L, result.state.playable.startPositionMs)
        }
    }

    @Test fun aRepairBeforeTheContinueWatchingSeekLandsKeepsTheFloorWithoutSeekingTwice() {
        val initial = openingState("A")
        val old = initial.copy(episodeResume = initial.playable.openingResumeProtection())
        val incoming = initial.playable.copy(startPositionMs = 0L, mountIdentity = Any())
        fun repair(file: Playable): PlayerSourceSwitchState {
            val waiting = beginPlayerSourceSwitch(old, source("retry", "Show 1080p"), PlayerSourceSwitchAuthority(12L, 9L))
            return completePlayerSourceSwitch(waiting, requireNotNull(waiting.pendingSwitch),
                Result.success(resolution(file)), latestPositionMs = 700L).state
        }
        val repaired = repair(incoming)
        val guard = requireNotNull(repaired.episodeResume)
        assertTrue(guard !== old.episodeResume && guard.passive && !guard.pending)
        assertEquals(83_000L, repaired.forEngine(700L).startPositionMs)
        guard.observe(Any(), PlayerState(positionMs = 700L, durationMs = 2_700_000L,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)) { error("Duplicate seek") }
        assertEquals(83_000L, guard.protectedPositionMs)
        val context = requireNotNull(incoming.playbackContext)
        for (other in listOf(
            openingState("B").playable,
            incoming.copy(playbackContext = context.copy(nativeSessionRevision = 18)),
            incoming.copy(playbackContext = context.copy(owner = context.owner.copy(profileId = "other"))),
            incoming.copy(playbackContext = context.copy(videoId = "wrong-episode")),
        )) {
            val rejected = repair(other)
            assertNull(rejected.episodeResume)
            assertEquals(0L, rejected.playable.startPositionMs)
        }
        requireNotNull(old.episodeResume).retire()
        assertNull(repair(incoming).episodeResume)
    }

    @Test fun inFlightManualResumeSurvivesOnlyAnExactTimelineReplacement() {
        fun replacement(initial: PlayerSourceSwitchState, incoming: Playable): PlayerSourceSwitchState {
            val row = source("retry", "Show 1080p")
            val pending = beginPlayerSourceSwitch(initial, row, PlayerSourceSwitchAuthority(12L, 4L))
            return completePlayerSourceSwitch(pending, requireNotNull(pending.pendingSwitch),
                Result.success(resolution(incoming)), latestPositionMs = 1_000L).state
        }
        for (edition in listOf(null, "A")) {
            val old = openingState(edition)
            val incoming = openingState(edition).playable.copy(startPositionMs = 0L, mountIdentity = Any())
            val resumed = replacement(old, incoming)
            assertEquals(83_000L, resumed.playable.startPositionMs)
            assertTrue(resumed.episodeResume?.protecting == true)
            assertTrue(resumed.episodeResume !== old.episodeResume)
            assertEquals(0L, resumed.forEngine(1_000L).startPositionMs)
            assertSame(incoming.mountIdentity, resumed.playable.mountIdentity)
            // The outer retry and picker fallback use the same exact proof as a switch inside the player.
            assertEquals(83_000L, incoming.episodeRetryStart(old.playable, 83_000L, true))
            assertEquals(0L, incoming.episodeRetryStart(old.playable, 0L, true))
            assertNull(incoming.episodeRetryStart(old.playable, 0L, false))
            assertNull(incoming.episodeRetryStart(old.playable, 83_000L, false))
            val fresh = requireNotNull(resumed.episodeResume)
            val frame = PlayerState(positionMs = 300L, durationMs = 2_700_000,
                startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
            var attempts = 0
            val engine = Any()
            repeat(2) { fresh.observe(engine, frame) { attempts++; frame } }
            assertEquals(1, attempts)
            val context = requireNotNull(incoming.playbackContext)
            for (other in listOf(incoming.copy(playbackContext = context.copy(videoId = "episode-3")),
                    incoming.copy(playbackContext = context.copy(owner = context.owner.copy(profileId = "other"))),
                    incoming.copy(playbackContext = context.copy(contentId = "other")),
                    incoming.copy(playbackContext = context.copy(nativeSessionRevision = 18L)),
                    incoming.copy(playbackContext = context.copy(episode = 3)),
                    incoming.copy(playbackContext = context.copy(season = 10)),
                    incoming.copy(watchPartyVideoId = "episode-3"), openingState("B").playable, openingState("").playable)) {
                assertEquals(0L, other.episodeRetryStart(old.playable, 83_000L, true))
                val refused = replacement(old, other)
                assertNull(refused.episodeResume)
                assertEquals(0L, refused.playable.startPositionMs)
            }
        }
    }

    @Test fun bothShellRetriesBindTheFlagToTheNewMountOnlyAndIntroWaits() {
        val base = File("src/main/kotlin/com/vortx/android")
        for (name in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val shell = base.resolve(name).readText()
            assertTrue("retryOpening = resumePending" in shell)
            assertTrue("openingMount != null && openingMount === playable.mountIdentity" in shell)
            assertTrue("replacement.episodeRetryStart(historyIdentity.playable, retryResumePositionMs, retryOpening)" in shell)
            assertTrue("openingMount = replacement.mountIdentity.takeIf { start != null && start > 0L }" in shell)
        }
        val screen = base.resolve("player/PlayerScreen.kt").readText()
        assertTrue("resumePendingEpisode && it > 5_000L" in screen)
        assertTrue("rememberPlayerSwitchHost(outerPlaybackSessionId, playable, currentSource, resumePendingEpisode)" in screen)
        val resume = screen.substringAfter("fun BindResumeEffects() {").substringBefore("    BindResumeEffects()")
        assertTrue("LaunchedEffect(progressTimeline, engine, castOwner, awaitingQuality)" in resume)
        assertTrue("builtEngine === engine && engineHolder.get() === engine && currentCastOwner == castOwner" in resume)
        assertTrue("remember(playbackSessionKey, forceExoPlayer, enginePreference) { AtomicReference<PlayerEngine?>(null) }" in screen)
        assertTrue("failed(mountedSource.retryPosition(positionMs), renewable, nearEnd," in screen)
        assertTrue("engineSwitchResumeMs[0] = mountedSource.retryPosition(playerState.positionMs)" in screen)
        assertTrue("engineSwitchResumeMs[0] = mountedSource.retryPosition(latestState.positionMs)" in screen)
        assertTrue("val suppressAutomaticSkip = mountedSource.episodeResume?.protecting == true" in screen)
        assertTrue("mountedSource.episodeResume?.protecting != true" in screen.substringAfter("val stillCurrent = autoSkipCountdown.mediaId")
            .substringBefore("if (stillCurrent)"))
    }

    private fun serverFile(edition: String): Playable {
        val lease = MediaServerPlayback("vortx-server://media/$edition", "", null, { true }, {},
            editionHandle = edition)
        return Playable(lease.handle, "Same title", playbackLease = lease, mountIdentity = Any())
    }

    @Test fun serverHistoryRotatesOnlyAtAnAcceptedSourceSwitchIncludingSameFileRetry() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val initial = serverFile("a")
        var state = PlayerSourceSwitchState(coordinator.replaceOuterSession(), initial, null)
        var history = PlayerEpisodeHistoryIdentity(initial)
        val mounts = mutableListOf<Playable>()
        suspend fun switch(to: Playable, accept: Boolean = true) {
            val row = StreamSource("row-${mounts.size}", "Server", "Version")
            state = requestPlayerSourceSwitch(state, row, coordinator)
            val pending = requireNotNull(state.pendingSwitch)
            resolveAndApplyPlayerSourceSwitch(coordinator, pending, resolver = {
                Result.success(PlayerSourceSwitchResolution(to, commitGate = PlayerSourceSwitchCommitGate(),
                    commitAuthorityIsCurrent = { accept }, commitAccepted = {}))
            }, currentState = { state }, latestPositionMs = { 42000L }, publishState = { replacement, acknowledge ->
                val previous = state
                state = replacement
                acknowledge()
                ServerSwitchHistory.publish(previous, replacement) { playable, revision ->
                    history = advancePlayerEpisodeHistory(history, playable, revision)
                    mounts += playable
                }
            })
        }
        switch(serverFile("stale"), accept = false)
        assertSame(initial, history.playable)
        assertTrue(mounts.isEmpty())
        switch(serverFile("b"))
        assertSame(state.playable, history.playable)
        assertEquals(0L, history.playable.startPositionMs)
        val first = history
        // Manual recovery compares to failed B, even though the outer player was initially opened with A.
        assertEquals(0L, initial.atSourceSwitchPosition(42000L, history.playable).startPositionMs)
        assertEquals(42000L, first.playable.atSourceSwitchPosition(42000L, history.playable).startPositionMs)
        switch(serverFile("b"))
        assertSame(state.playable, history.playable)
        assertEquals(42000L, history.playable.startPositionMs)
        assertSame(history, advancePlayerEpisodeHistory(history, first.playable, first.acceptedRevision))
        switch(serverFile("a"))
        assertEquals(0L, history.playable.startPositionMs)
        switch(Playable("https://fixture.invalid/one", "Other source"))
        assertSame(state.playable, history.playable)
        val ordinary = history
        assertEquals(0L, initial.atSourceSwitchPosition(42000L, ordinary.playable).startPositionMs)
        assertEquals(42000L, ordinary.playable.atSourceSwitchPosition(42000L, ordinary.playable).startPositionMs)
        switch(Playable("https://fixture.invalid/two", "Another source"))
        assertSame(ordinary, history)
        switch(serverFile("a"))
        assertSame(state.playable, history.playable)
        assertEquals(5, mounts.size)
        (mounts + initial).forEach { it.playbackLease?.close() }
    }

    @Test fun onlyAFreshServerFrameMayFeedTheReplacementClock() {
        val first = PlayerPlaybackSessionKey(7L, serverFile("a"), 1L)
        val next = PlayerPlaybackSessionKey(7L, serverFile("b"), 2L)
        val ordinary = PlayerPlaybackSessionKey(7L, Playable("https://fixture.invalid/one", "Other"), 0L)
        val frame = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME
        assertFalse(ServerSwitchHistory.admits(first, next, true, frame))
        assertFalse(ServerSwitchHistory.admits(ordinary, next, true, frame))
        assertFalse(ServerSwitchHistory.admits(next, next, false, frame))
        assertFalse(ServerSwitchHistory.admits(next, next, true, PlaybackStartupEvidence.AWAITING))
        assertFalse(ServerSwitchHistory.admits(next, next, true, PlaybackStartupEvidence.UNAVAILABLE))
        assertTrue(ServerSwitchHistory.admits(next, next, true, frame))
        assertTrue(ServerSwitchHistory.admits(next, next, true, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT))
        assertTrue(ServerSwitchHistory.admits(ordinary, ordinary, false, PlaybackStartupEvidence.UNAVAILABLE))
        first.playable.playbackLease?.close()
        next.playable.playbackLease?.close()
    }

    @Test
    fun aChildOnlyCancellationReleasesBothPendingSwitchesWithoutPublishingAnIncomingPlayer() = runBlocking {
        for (episode in listOf(false, true)) {
            val coordinator = PlayerSourceSwitchCoordinator()
            val outer = coordinator.replaceOuterSession()
            val now = Playable("https://fixture.invalid/video", "Now", startPositionMs = 15_000L)
            val current = StreamSource("first", "A", "1080p", bingeGroup = "release")
            val authority = requireNotNull(coordinator.beginRequest(outer))
            var state = PlayerSourceSwitchState(outer, now, current)
            var finished = 0
            if (episode) {
                state = beginPlayerEpisodeSwitch(state, Episode("next", "Next", 1, 2), authority)
                resolveAndApplyPlayerEpisodeSwitch(coordinator, requireNotNull(state.pendingEpisodeSwitch),
                    resolver = { throw CancellationException("private provider detail") },
                    currentState = { state }, publishState = { incoming, _ -> state = incoming; finished++ })
            } else {
                state = beginPlayerSourceSwitch(state, current.copy(id = "other"), authority)
                resolveAndApplyPlayerSourceSwitch(coordinator, requireNotNull(state.pendingSwitch),
                    resolver = { throw CancellationException("private provider detail") },
                    currentState = { state }, latestPositionMs = { 15_000L },
                    publishState = { incoming, _ -> state = incoming; finished++ })
            }
            assertSame(now, state.playable)
            assertEquals(1, finished)
            assertFalse(state.isSwitching)
            assertFalse(state.errorMessage.orEmpty().contains("private provider detail"))
            assertFalse(coordinator.isCurrent(authority))
        }
    }

    @Test
    fun automaticMovieMismatchStopsBeforeResolutionWithoutMovingThePlayhead() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val current = StreamSource("first", "A", "Movie 1080p", bingeGroup = "release")
        val now = Playable("https://fixture.invalid/movie", "Now", startPositionMs = 15_000L)
        val other = current.copy(id = "second", bingeGroup = "different")
        var state = beginPlayerSourceSwitch(PlayerSourceSwitchState(outer, now, current), other,
            requireNotNull(coordinator.beginRequest(outer)), automatic = true)
        var calls = 0
        resolveAndApplyPlayerSourceSwitch(coordinator, requireNotNull(state.pendingSwitch), resolver = {
            calls++
            Result.failure(IllegalStateException())
        }, currentState = { state }, latestPositionMs = { 0L }, publishState = { replacement, confirm ->
            state = replacement
            confirm()
        })
        assertEquals(0, calls)
        assertSame(now, state.playable)
        assertEquals(15_000L, state.playable.startPositionMs)
        assertNull(state.pendingSwitch)
        assertTrue(state.errorMessage != null)
    }

    @Test
    fun automaticBingeHopsRespectActualTransportAndCarryTheOriginalFloor() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val current = StreamSource("first", "A", "Show 1080p", bingeGroup = "release")
        val now = Playable("https://fixture.invalid/first", "Now", bingeQualityFloor = 1080, bingeMeasuredHeight = 1000)
        val other = current.copy(id = "second")
        fun switch(candidate: StreamSource, peer: Boolean, automatic: Boolean): PlayerSourceSwitchCompletion {
            val state = beginPlayerSourceSwitch(PlayerSourceSwitchState(outer, now, current), candidate,
                requireNotNull(coordinator.beginRequest(outer)), automatic)
            val resolved = PlayerSourceSwitchResolution(
                Playable("https://fixture.invalid/next", "Next", isTorrent = peer, bingeMeasuredHeight = 1080),
                commitGate = PlayerSourceSwitchCommitGate(), commitAuthorityIsCurrent = { true }, commitAccepted = {})
            return completePlayerSourceSwitch(state, requireNotNull(state.pendingSwitch), Result.success(resolved), 0L)
                .also { resolved.discard() }
        }
        assertEquals(now, switch(other, peer = true, automatic = true).state.playable)
        assertEquals("never below the floor", now,
            switch(other.copy(id = "low-720p", title = "Show 720p"), peer = false, automatic = true).state.playable)
        val admitted = switch(other, peer = false, automatic = true).state
        assertEquals(other, admitted.currentSource)
        assertEquals(1080, admitted.playable.bingeQualityFloor)
        assertEquals("newer measurement wins", 1080, admitted.playable.bingeMeasuredHeight)
        for (fallback in listOf(other.copy(addon = "B"), other.copy(bingeGroup = "other"))) {
            val state = switch(fallback, peer = false, automatic = true).state
            assertEquals("same quality does not prove the watched release", current, state.currentSource)
            assertSame(now, state.playable)
            assertEquals(1080, state.playable.bingeQualityFloor)
        }
        val manual = switch(other.copy(addon = "B"), peer = true, automatic = false).state.playable
        assertTrue(manual.userForcedSource && manual.isTorrent && manual.bingeQualityFloor == null)
        assertNull(manual.bingeMeasuredHeight)
    }

    @Test
    fun `a pending replacement leaves another source and episode choice available to supersede it`() {
        assertTrue(playerReplacementChoiceEnabled(selected = false))
        assertFalse(playerReplacementChoiceEnabled(selected = true))

        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val first = coordinator.request(outer)
        val replacement = coordinator.request(outer)

        assertFalse(coordinator.isCurrent(first))
        assertTrue(coordinator.isCurrent(replacement))
    }

    @Test
    fun `terminal from an old source stays quarantined when its replacement fails`() {
        val fence = PlayerTerminalFence()

        assertTrue(fence.suppress(revision = 4L, replacementPending = true, terminal = true))
        // The unsuccessful replacement leaves revision 4 mounted. Its EOF must remain unable to
        // advance the episode after the picker returns to the old source.
        assertTrue(fence.suppress(revision = 4L, replacementPending = false, terminal = true))
        // An accepted replacement owns revision 5 and may report its own terminal normally.
        assertFalse(fence.suppress(revision = 5L, replacementPending = false, terminal = true))
    }

    @Test
    fun `manual retry reopens a quarantined revision before the next replacement starts`() {
        val fence = PlayerTerminalFence()
        assertTrue(fence.suppress(revision = 4L, replacementPending = true, terminal = true))
        assertTrue(fence.suppress(revision = 4L, replacementPending = false, terminal = true))

        fence.reopenManualRetry(revision = 4L)

        assertFalse(fence.suppress(revision = 4L, replacementPending = false, terminal = true))
    }

    @Test
    fun `replacement playable preserves the captured position`() {
        val replacement = Playable(url = "https://cdn.example/new.mkv", title = "New")

        assertEquals(83_421L, replacement.atSourceSwitchPosition(83_421L).startPositionMs)
        assertEquals(0L, replacement.atSourceSwitchPosition(-50L).startPositionMs)
    }

    @Test fun playerLabelsRecheckDecodedTextAndKeepFileFallbacksLiteral() {
        val row = source("opaque", "A &amp; B").copy(addon = "Tom &amp; Co",
            description = "P&#73;N&#58;\n123456\n4K\ncontact&#64;example.invalid")
        val choice = playerSourceChoices(listOf(row), row).single()
        assertSame(row, choice.source)
        assertEquals("A & B", choice.label)
        assertEquals("Tom & Co", choice.addon)
        assertEquals("4K", choice.description)
        val split = row.copy(title = "token&#58;", description = "ExampleValue\nFriendly")
        assertEquals("Friendly", playerSourceChoices(listOf(split), null).single().label)
        val file = row.copy(title = "", description = null, filename = "A&amp;B.custom")
        assertEquals(file.filename, playerSourceChoices(listOf(file), null).single().label)
    }

    @Test fun playerDetailsKeepAuthoredMetadataSeparateFromRoutes() {
        val release = "Example.Series.The.Full.Long.Release.Name.S02E07.2160p.WEB-DL.HEVC.TrueHD.Multi.Group.mkv"
        val direct = source("opaque", release + "\n4K").copy(
            description = "4K\n🎧 Dolby 5.1\n2.1 GB\nhttps://example.test/private",
            filename = "ignored.mkv",
        )
        val choice = playerSourceChoices(listOf(direct), direct).single()
        assertEquals(release, choice.label)
        assertEquals("4K\n🎧 Dolby 5.1\n2.1 GB", choice.description)
        assertSame(direct, choice.source)
        val split = direct.copy(title = "PIN:", description = "\n123456\nPassword:\nsample-value\n1080p / HEVC / English")
        val safe = playerSourceChoices(listOf(split), null).single()
        assertEquals("1080p / HEVC / English", safe.label)
        assertEquals("", safe.description)
        for (heading in listOf("SessionToken:", "ClientSecret:")) {
            val splitToken = direct.copy(title = heading, description = "sample-value\n1080p / HEVC / English")
            assertEquals("1080p / HEVC / English", playerSourceChoices(listOf(splitToken), null).single().label)
        }
        assertTrue(choice.selected)
        val unnamed = direct.copy(title = " ", description = null, filename = "Movie.mkv")
        assertEquals("Movie.mkv", playerSourceChoices(listOf(unnamed), null).single().label)
        for (privateLine in listOf("Bearer sample", "Account 123456", "PIN1234", "Basic Zm9vOmJhcg",
            "example.test/private/path", "demo@example.test", "AuthToken: secret", "magnet:?xt=sample")) {
            val row = direct.copy(addon = privateLine, title = privateLine, description = privateLine)
            val filtered = playerSourceChoices(listOf(row), null).single()
            assertEquals("Source", filtered.label)
            assertEquals("", filtered.description)
            assertNull(filtered.addon)
            assertFalse(filtered.detail.contains(privateLine))
        }
    }

    @Test
    fun `current source checkmark survives cache decoration`() {
        val current = source("https://cdn.example/movie.mkv#name", "Movie 1080p WEB")
        val decorated = current.copy(id = "https://cdn.example/movie.mkv\u0000cached")
        val alternate = source("https://cdn.example/alternate.mkv", "Movie 720p WEB")

        val choices = playerSourceChoices(listOf(decorated, alternate), current)

        assertTrue(choices.first().selected)
        assertFalse(choices.last().selected)
    }

    @Test
    fun `quality choices use the ranked best source per resolution`() {
        val web1080 = source("web-1080", "Movie 1080p WEB")
        val remux1080 = source("remux-1080", "Movie 1080p REMUX 18 GB")
        val web4k = source("web-4k", "Movie 2160p WEB 9 GB")
        val options = StreamRanking.resolutionOptions(
            listOf(StreamGroup("Provider", listOf(web1080, remux1080, web4k))),
        )

        assertEquals("remux-1080", options.single { it.first == "1080p" }.second.id)
        val choices = playerQualityChoices(options, remux1080)
        assertTrue(choices.single { it.label == "1080p" }.selected)
        assertFalse(choices.single { it.label == "4K" }.selected)
    }

    @Test
    fun manualAddonsStaySeparateFromAutomaticChoicesAndAudioMovesWithinOneInstallation() {
        val first = source("first", "Movie 720p English WEB")
        val alternate = source("alternate", "Movie 2160p Japanese WEB")
        val other = source("other", "Movie 1080p Japanese WEB")
        val duplicate = alternate.copy(id = "alternate#cached")
        val a = StreamGroup("Same", listOf(first, alternate, duplicate), "A", addonSlot = 0)
        val b = StreamGroup("Same", listOf(other), "a", addonSlot = 1)
        val groups = com.vortx.android.sources.SourceSortPolicy.captureOrder(
            listOf(b, a), listOf(b, a.copy(streams = listOf(alternate, first, duplicate))))
        val ranked = listOf(other, alternate, first)
        val menu = PlayerSourceMenu(ranked, groups, com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 60)
        assertSame(ranked, menu.ranked)
        val rows = menu.manual(null)
        assertEquals(listOf(first, alternate, other), rows)
        assertSame(alternate, rows[1])
        assertEquals(listOf(alternate, first, other), menu.manual("ja"))
        assertSame(ranked, menu.ranked)
        assertEquals(emptyList<StreamSource>(), PlayerSourceMenu.Empty.manual("ja"))
        val long = List(90) { first.copy(id = "fresh-$it") }
        val mixed = PlayerSourceMenu(ranked, listOf(b, a.copy(streams = long)),
            com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 60)
        assertEquals(long.take(59) + other, mixed.manual(null))

        // One provider's clipped result must not erase another provider's only playable URL.
        val shared = other.copy(id = long.last().id)
        val providers = listOf(a.copy(streams = long), b.copy(streams = listOf(shared)))
        val collision = PlayerSourceMenu(ranked, providers, com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 60)
        assertEquals(long.take(59) + shared, collision.manual(null))
        val alsoVisible = shared.copy(id = long.first().id)
        val overlap = PlayerSourceMenu(ranked, listOf(a.copy(streams = long), b.copy(streams = listOf(alsoVisible))),
            com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 60)
        assertEquals(long.take(60), overlap.manual(null))
        val repeated = List(60) { index -> b.copy(base = "another-$index") }
        val late = PlayerSourceMenu(ranked, repeated + a.copy(streams = listOf(first), addonSlot = 61),
            com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 60)
        assertEquals(listOf(other, first), late.manual(null))
    }

    @Test
    fun `source audio hint reorders conservatively without hiding sources or inventing tracks`() {
        val french = source("fr", "Movie 1080p French WEB")
        val unknown = source("unknown", "Movie 1080p WEB")
        val english = source("en", "Movie 1080p English WEB")

        val ranked = playerSourceChoices(listOf(french, unknown, english), currentSource = null, audioLanguageHint = "en")

        assertEquals(listOf("en", "unknown", "fr"), ranked.map { it.source.id })
        assertEquals(setOf("en", "unknown", "fr"), ranked.map { it.source.id }.toSet())
        val actual = TrackSelector.select(
            audio = listOf(PlayerTrack(id = 7, lang = "fr", title = "French")),
            subtitles = emptyList(),
            preferences = com.vortx.android.model.TrackPreferences(
                audioLanguages = listOf("en"),
                subtitleLanguages = listOf("en"),
                forcedPolicy = com.vortx.android.model.TrackPreferences.ForcedPolicy.OFF,
                rejectTerms = emptyList(),
            ),
        )
        assertNull(actual.audioId)
    }

    @Test
    fun `failed switch retains the playing source and session key`() {
        val current = source("current", "Movie 1080p")
        val alternate = source("alternate", "Movie 4K")
        val playable = Playable(url = "https://cdn.example/current.mkv", title = "Current")
        val authorities = PlayerSourceSwitchCoordinator()
        val sessionId = authorities.replaceOuterSession()
        val initial = PlayerSourceSwitchState(sessionId, playable, current)
        val pendingState = beginPlayerSourceSwitch(initial, alternate, authorities.request(sessionId))
        val pending = requireNotNull(pendingState.pendingSwitch)

        val failed = completePlayerSourceSwitch(
            state = pendingState,
            pending = pending,
            result = Result.failure(IllegalStateException("resolver offline")),
            latestPositionMs = 91_000L,
        )
        val applied = applyPlayerSourceSwitchCompletion(pendingState, pending, failed) { true }

        assertSame(playable, applied.playable)
        assertSame(current, applied.currentSource)
        assertEquals(initial.sessionKey, applied.sessionKey)
        assertEquals("resolver offline", applied.errorMessage)
    }

    @Test
    fun `successful switch rekeys engine state even for the same resolved url`() {
        val current = source("current", "Movie 1080p WEB")
        val alternate = source("alternate", "Movie 1080p REMUX")
        val playable = Playable(url = "https://cdn.example/shared.mkv", title = "Current")
        val authorities = PlayerSourceSwitchCoordinator()
        val sessionId = authorities.replaceOuterSession()
        val initial = PlayerSourceSwitchState(sessionId, playable, current)
        val replacement = playable.copy(title = "Alternate")
        val pendingState = beginPlayerSourceSwitch(initial, alternate, authorities.request(sessionId))
        val pending = requireNotNull(pendingState.pendingSwitch)

        val completion = completePlayerSourceSwitch(
            state = pendingState,
            pending = pending,
            result = Result.success(resolution(replacement)),
            latestPositionMs = 42_000L,
        )
        val switched = applyPlayerSourceSwitchCompletion(pendingState, pending, completion) { true }

        assertEquals(replacement.copy(startPositionMs = 42_000L, userForcedSource = true), switched.playable)
        assertSame(alternate, switched.currentSource)
        assertEquals(1L, switched.revision)
        assertNotEquals(initial.sessionKey, switched.sessionKey)
    }

    @Test
    fun `old same-handle completion cannot enter a newer outer session or request`() {
        val authorities = PlayerSourceSwitchCoordinator()
        val sameHandle = source("same#old", "Movie 1080p")
        val firstSessionId = authorities.replaceOuterSession()
        val firstPendingState = beginPlayerSourceSwitch(
            PlayerSourceSwitchState(
                firstSessionId,
                Playable("https://cdn.example/first.mkv", "First"),
                currentSource = null,
            ),
            sameHandle,
            authorities.request(firstSessionId),
        )
        val stalePending = requireNotNull(firstPendingState.pendingSwitch)

        val secondSessionId = authorities.replaceOuterSession()
        val newerPendingState = beginPlayerSourceSwitch(
            PlayerSourceSwitchState(
                secondSessionId,
                Playable("https://cdn.example/second.mkv", "Second"),
                currentSource = null,
            ),
            sameHandle.copy(id = "same#new"),
            authorities.request(secondSessionId),
        )
        var commits = 0
        val stale = completePlayerSourceSwitch(
            state = newerPendingState,
            pending = stalePending,
            result = Result.success(
                resolution(Playable("https://cdn.example/stale.mkv", "Stale")) { commits++ },
            ),
            latestPositionMs = 73_000L,
        )

        assertFalse(stale.requestAccepted)
        assertNull(stale.resolution)
        assertEquals(newerPendingState, applyPlayerSourceSwitchCompletion(newerPendingState, stalePending, stale) { true })
        assertEquals(0, commits)
        assertEquals(1L, stalePending.authority.requestId)
        assertEquals(2L, requireNotNull(newerPendingState.pendingSwitch).authority.requestId)
        assertEquals(stalePending.sourceHandle, newerPendingState.pendingSwitch?.sourceHandle)
    }

    @Test
    fun `accepted old completion cannot commit after a newer outer session replaces it`() {
        val authorities = PlayerSourceSwitchCoordinator()
        val sameHandle = source("same#old", "Movie 1080p")
        val firstSessionId = authorities.replaceOuterSession()
        val firstPendingState = beginPlayerSourceSwitch(
            PlayerSourceSwitchState(
                firstSessionId,
                Playable("https://cdn.example/first.mkv", "First"),
                currentSource = null,
            ),
            sameHandle,
            authorities.request(firstSessionId),
        )
        val stalePending = requireNotNull(firstPendingState.pendingSwitch)
        var commits = 0
        val acceptedBeforeReplacement = completePlayerSourceSwitch(
            state = firstPendingState,
            pending = stalePending,
            result = Result.success(
                resolution(Playable("https://cdn.example/stale.mkv", "Stale")) { commits++ },
            ),
            latestPositionMs = 73_000L,
        )

        val secondSessionId = authorities.replaceOuterSession()
        val secondState = PlayerSourceSwitchState(
            outerSessionId = secondSessionId,
            playable = Playable("https://cdn.example/second.mkv", "Second"),
            currentSource = sameHandle.copy(id = "same#new"),
            revision = 7L,
        )

        assertEquals(
            secondState,
            applyPlayerSourceSwitchCompletion(secondState, stalePending, acceptedBeforeReplacement) { true },
        )
        assertEquals(0, commits)
    }

    @Test
    fun `non cooperative resolver cannot mutate replacement host with the same source handle`() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val sourceA = source("same#session-a", "Session A source")
        val sourceB = source("same#session-b", "Session B source")
        assertEquals(playerSourceHandle(sourceA), playerSourceHandle(sourceB))

        val outerA = coordinator.replaceOuterSession()
        val stateA = beginPlayerSourceSwitch(
            PlayerSourceSwitchState(
                outerSessionId = outerA,
                playable = Playable("https://cdn.example/session-a.mkv", "Session A"),
                currentSource = null,
            ),
            sourceA,
            coordinator.request(outerA),
        )
        val pendingA = requireNotNull(stateA.pendingSwitch)
        var hostState = stateA
        var resolverReturns = 0
        var commitCallbacks = 0
        var stickyWrites = 0
        var lastPlayedSource: StreamSource? = sourceB
        val resolverStarted = CompletableDeferred<Unit>()
        val releaseResolver = CompletableDeferred<Unit>()
        val staleResolution = PlayerSourceSwitchResolution(
            playable = Playable("https://cdn.example/stale-a.mkv", "Stale A"),
            commitGate = PlayerSourceSwitchCommitGate(),
            commitAuthorityIsCurrent = { true },
            commitAccepted = {
                commitCallbacks++
                lastPlayedSource = sourceA
                stickyWrites++
            },
        )
        val resolverJob = launch {
            resolveAndApplyPlayerSourceSwitch(
                coordinator = coordinator,
                pending = pendingA,
                resolver = {
                    try {
                        withContext(NonCancellable) {
                            resolverStarted.complete(Unit)
                            releaseResolver.await()
                        }
                    } catch (_: CancellationException) {
                        // Deliberately swallow host cancellation to model a hostile resolver.
                    }
                    resolverReturns++
                    Result.success(staleResolution)
                },
                currentState = { hostState },
                latestPositionMs = { 44_000L },
                publishState = { accepted, acknowledge -> hostState = accepted; acknowledge() },
            )
        }
        withTimeout(5_000L) { resolverStarted.await() }

        val outerB = coordinator.replaceOuterSession()
        val stateB = PlayerSourceSwitchState(
            outerSessionId = outerB,
            playable = Playable("https://cdn.example/session-b.mkv", "Session B"),
            currentSource = sourceB,
            revision = 7L,
        )
        hostState = stateB
        resolverJob.cancel()
        releaseResolver.complete(Unit)
        withTimeout(5_000L) { resolverJob.join() }

        assertEquals(1, resolverReturns)
        assertEquals(stateB.playable, hostState.playable)
        assertSame(stateB.currentSource, hostState.currentSource)
        assertEquals(stateB.revision, hostState.revision)
        assertEquals(0, commitCallbacks)
        assertSame(sourceB, lastPlayedSource)
        assertEquals(0, stickyWrites)

        val sourceBReplacement = source("replacement-b", "Session B replacement")
        hostState = beginPlayerSourceSwitch(hostState, sourceBReplacement, coordinator.request(outerB))
        val pendingB = requireNotNull(hostState.pendingSwitch)
        resolveAndApplyPlayerSourceSwitch(
            coordinator = coordinator,
            pending = pendingB,
            resolver = {
                Result.success(
                    resolution(Playable("https://cdn.example/replacement-b.mkv", "Replacement B")) {
                        commitCallbacks++
                        lastPlayedSource = sourceBReplacement
                        stickyWrites++
                    },
                )
            },
            currentState = { hostState },
            latestPositionMs = { 52_000L },
            publishState = { accepted, acknowledge -> hostState = accepted; acknowledge() },
        )

        assertEquals(8L, hostState.revision)
        assertSame(sourceBReplacement, hostState.currentSource)
        assertEquals(52_000L, hostState.playable.startPositionMs)
        assertTrue(hostState.playable.userForcedSource)
        assertEquals(1, commitCallbacks)
        assertSame(sourceBReplacement, lastPlayedSource)
        assertEquals(1, stickyWrites)
    }

    @Test
    fun `authority completion is one shot and stale disposal cannot invalidate its replacement`() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outerA = coordinator.replaceOuterSession()
        val requestA = coordinator.request(outerA)
        var commits = 0

        assertTrue(coordinator.finishIfCurrent(requestA) { commits++ })
        assertFalse(coordinator.finishIfCurrent(requestA) { commits++ })
        assertEquals(1, commits)

        val outerB = coordinator.replaceOuterSession()
        val requestB = coordinator.request(outerB)
        coordinator.invalidateIfCurrent(outerA)
        assertTrue(coordinator.isCurrent(requestB))

        coordinator.invalidateIfCurrent(outerB)
        assertFalse(coordinator.isCurrent(requestB))
    }

    @Test
    fun `old same-handle completion cannot enter a newer request in the same session`() {
        val authorities = PlayerSourceSwitchCoordinator()
        val sessionId = authorities.replaceOuterSession()
        val base = PlayerSourceSwitchState(
            sessionId,
            Playable("https://cdn.example/current.mkv", "Current"),
            currentSource = null,
        )
        val source = source("same#one", "Movie 4K")
        val oldPending = requireNotNull(
            beginPlayerSourceSwitch(base, source, authorities.request(sessionId)).pendingSwitch,
        )
        val currentState = beginPlayerSourceSwitch(
            base,
            source.copy(id = "same#two"),
            authorities.request(sessionId),
        )

        val stale = completePlayerSourceSwitch(
            state = currentState,
            pending = oldPending,
            result = Result.success(resolution(Playable("https://cdn.example/stale.mkv", "Stale"))),
            latestPositionMs = 1L,
        )

        assertFalse(stale.requestAccepted)
        assertEquals(currentState, applyPlayerSourceSwitchCompletion(currentState, oldPending, stale) { true })
    }

    @Test
    fun `stale view model identity cannot mutate source identity or sticky state`() {
        val authorities = PlayerSourceSwitchCoordinator()
        val sessionId = authorities.replaceOuterSession()
        val initial = PlayerSourceSwitchState(
            sessionId,
            Playable("https://cdn.example/current.mkv", "Current"),
            source("current", "Current 1080p"),
        )
        val pendingState = beginPlayerSourceSwitch(
            initial,
            source("alternate", "Alternate 4K"),
            authorities.request(sessionId),
        )
        val pending = requireNotNull(pendingState.pendingSwitch)
        val gate = PlayerSourceSwitchCommitGate()
        var vmIdentityCurrent = true
        var sourceIdentityWrites = 0
        var stickyWrites = 0
        val resolved = PlayerSourceSwitchResolution(
            playable = Playable("https://cdn.example/alternate.mkv", "Alternate"),
            commitGate = gate,
            commitAuthorityIsCurrent = { vmIdentityCurrent },
            commitAccepted = {
                sourceIdentityWrites++
                stickyWrites++
            },
        )
        val completion = completePlayerSourceSwitch(
            pendingState,
            pending,
            Result.success(resolved),
            latestPositionMs = 8_000L,
        )
        vmIdentityCurrent = false
        gate.invalidate()

        val applied = applyPlayerSourceSwitchCompletion(pendingState, pending, completion) { true }

        assertEquals(initial.playable, applied.playable)
        assertEquals(initial.currentSource, applied.currentSource)
        assertEquals(initial.sessionKey, applied.sessionKey)
        assertEquals(0, sourceIdentityWrites)
        assertEquals(0, stickyWrites)
    }

    @Test
    fun `accepted replacement uses advancing completion playhead and is user forced`() {
        val authorities = PlayerSourceSwitchCoordinator()
        val sessionId = authorities.replaceOuterSession()
        val initial = PlayerSourceSwitchState(
            sessionId,
            Playable("https://cdn.example/current.mkv", "Current"),
            source("current", "Current 1080p"),
        )
        val pendingState = beginPlayerSourceSwitch(
            initial,
            source("alternate", "Alternate 4K"),
            authorities.request(sessionId),
        )
        val pending = requireNotNull(pendingState.pendingSwitch)

        val completion = completePlayerSourceSwitch(
            pendingState,
            pending,
            Result.success(
                resolution(
                    Playable(
                        "https://cdn.example/alternate.mkv",
                        "Alternate",
                        startPositionMs = 12_000L,
                        userForcedSource = false,
                    ),
                ),
            ),
            latestPositionMs = 19_750L,
        )
        val applied = applyPlayerSourceSwitchCompletion(pendingState, pending, completion) { true }

        assertEquals(19_750L, applied.playable.startPositionMs)
        assertTrue(applied.playable.userForcedSource)
    }

    @Test
    fun `late successful source and episode resolutions discard exactly once after A B A requests`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            val fixture = LeaseFixture(episodeSwitch)
            val started = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val result = fixture.resolution()
            val job = launch {
                fixture.resolve {
                    started.complete(Unit)
                    release.await()
                    Result.success(result)
                }
            }
            withTimeout(5_000L) { started.await() }
            val a = fixture.pendingState
            fixture.coordinator.beginRequest(a.outerSessionId) // B.
            val newer = requireNotNull(fixture.coordinator.beginRequest(a.outerSessionId)) // A again.
            fixture.state = if (episodeSwitch) beginPlayerEpisodeSwitch(a, fixture.episode, newer)
                else beginPlayerSourceSwitch(a, fixture.source, newer)
            val expected = fixture.state
            release.complete(Unit)
            withTimeout(5_000L) { job.join() }
            assertSame(expected, fixture.state)
            fixture.assertRejected()
        }
    }

    @Test
    fun `cancelled noncooperative resolver cannot adopt even while host request remains current`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            val fixture = LeaseFixture(episodeSwitch)
            val started = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val result = fixture.resolution()
            val job = launch {
                fixture.resolve {
                    try {
                        withContext(NonCancellable) { started.complete(Unit); release.await() }
                    } catch (_: CancellationException) {
                        // Deliberately return a resource after the producing job was cancelled.
                    }
                    Result.success(result)
                }
            }
            withTimeout(5_000L) { started.await() }
            job.cancel()
            release.complete(Unit)
            withTimeout(5_000L) { job.join() }
            assertSame(fixture.pendingState, fixture.state)
            fixture.assertRejected()
        }
    }

    @Test
    fun `invalid producer gate authority and malformed successes close new resource and retain outgoing`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            for (rejection in listOf("gate", "owner", "blank") + if (episodeSwitch) listOf("source") else emptyList()) {
                val fixture = LeaseFixture(episodeSwitch)
                val gate = PlayerSourceSwitchCommitGate().also { if (rejection == "gate") it.invalidate() }
                fixture.resolve {
                    Result.success(fixture.resolution(gate, current = rejection != "owner",
                        blank = rejection == "blank", missingSource = rejection == "source"))
                }
                assertSame(fixture.outgoing, fixture.state.playable)
                assertEquals(0L, fixture.state.revision)
                if (episodeSwitch) assertEquals(fixture.episode, fixture.state.failedEpisode)
                fixture.assertRejected()
            }
        }
    }

    @Test
    fun `completion rejected after resolution rolls back and closes once across duplicate delivery`() {
        for (episodeSwitch in listOf(false, true)) {
            val fixture = LeaseFixture(episodeSwitch)
            val result = Result.success(fixture.resolution())
            if (episodeSwitch) {
                val pending = requireNotNull(fixture.pendingState.pendingEpisodeSwitch)
                val completion = completePlayerEpisodeSwitch(fixture.pendingState, pending, result)
                repeat(2) {
                    fixture.state = applyPlayerEpisodeSwitchCompletion(fixture.state, pending, completion) { false }
                }
            } else {
                val pending = requireNotNull(fixture.pendingState.pendingSwitch)
                val completion = completePlayerSourceSwitch(fixture.pendingState, pending, result, 100)
                repeat(2) {
                    fixture.state = applyPlayerSourceSwitchCompletion(fixture.state, pending, completion) { false }
                }
            }
            assertSame(fixture.pendingState, fixture.state)
            fixture.assertRejected()
        }
    }

    @Test
    fun `accepted resolution adopts once and late duplicate cannot close the player lease`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            val fixture = LeaseFixture(episodeSwitch)
            val result = fixture.resolution()
            fixture.resolve { Result.success(result) }
            val accepted = fixture.state
            assertEquals(1L, accepted.revision)
            assertEquals(if (episodeSwitch) 0L else 42_000L, accepted.playable.startPositionMs)
            assertSame(fixture.incomingLease, accepted.playable.playbackLease)
            assertEquals(1, fixture.commits)
            assertFalse("A resolution is one shot", result.commitIfCurrent { true })
            fixture.resolve { Result.success(result) }
            assertSame(accepted, fixture.state)
            assertEquals(1, fixture.commits)
            assertEquals(0, fixture.rollbacks)
            assertEquals(0, fixture.incomingLease.closes)
            assertEquals(0, fixture.outgoingLease.closes)
            // The mounted player, not the completed resolver task, now owns final disposal.
            accepted.playable.playbackLease?.close()
            assertEquals(1, fixture.incomingLease.closes)
        }
    }

    @Test
    fun `failed and throwing resolvers never release outgoing resource`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            for (throws in listOf(false, true)) {
                val fixture = LeaseFixture(episodeSwitch)
                fixture.resolve {
                    if (throws) throw IllegalStateException("Synthetic failure")
                    Result.failure(IllegalStateException("Synthetic failure"))
                }
                assertSame(fixture.outgoing, fixture.state.playable)
                assertEquals(0L, fixture.state.revision)
                assertEquals(0, fixture.outgoingLease.closes)
                assertEquals(0, fixture.commits)
                assertEquals(0, fixture.rollbacks)
                if (episodeSwitch) assertEquals(fixture.episode, fixture.state.failedEpisode)
            }
        }
    }

    @Test
    fun `host publication failure releases the unmounted lease and rolls back once`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            val fixture = LeaseFixture(episodeSwitch)
            fixture.beforePublish = { throw IllegalStateException("Synthetic publication failure") }
            val result = fixture.resolution()
            val failure = runCatching { fixture.resolve { Result.success(result) } }.exceptionOrNull()
            assertEquals("Synthetic publication failure", failure?.message)
            assertSame(fixture.pendingState, fixture.state)
            assertEquals(1, fixture.incomingLease.closes)
            assertEquals(1, fixture.rollbacks)
            assertEquals(0, fixture.outgoingLease.closes)
            result.discard()
            assertEquals(1, fixture.incomingLease.closes)
            assertEquals(1, fixture.rollbacks)
        }
    }

    @Test
    fun `episode history notification failure preserves the already mounted lease`() = runBlocking {
        assertPostPublicationFailure(episodeSwitch = true)
    }

    @Test
    fun `source post-publication failure preserves the already mounted lease`() = runBlocking {
        assertPostPublicationFailure(episodeSwitch = false)
    }

    @Test
    fun `reentrant replacement and disposal before notification throws cannot revoke adoption`() = runBlocking {
        for (episodeSwitch in listOf(false, true)) {
            for (replaceOuter in listOf(false, true)) {
                val fixture = LeaseFixture(episodeSwitch)
                val expectedFailure = IllegalStateException("Synthetic reentrant notification failure")
                val newerLease = CountingLease()
                lateinit var newerAuthority: PlayerSourceSwitchAuthority
                lateinit var newerState: PlayerSourceSwitchState
                var notifications = 0
                fixture.beforePublish = {
                    assertSame(fixture.outgoing, fixture.state.playable)
                    assertEquals(0, fixture.outgoingLease.closes)
                    assertEquals(0, fixture.incomingLease.closes)
                }
                fixture.afterPublish = { accepted ->
                    assertSame(accepted, fixture.state)
                    notifications++
                    // Model mounted effect retirement after publication, followed by a reentrant
                    // request/outer replacement. Exception-time state readback cannot see adoption.
                    fixture.outgoing.playbackLease?.close()
                    accepted.playable.playbackLease?.close()
                    val outer = if (replaceOuter) fixture.coordinator.replaceOuterSession() else accepted.outerSessionId
                    newerAuthority = requireNotNull(fixture.coordinator.beginRequest(outer))
                    newerState = beginPlayerSourceSwitch(
                        PlayerSourceSwitchState(outer,
                            Playable("https://fixture.invalid/newest", "Newest", playbackLease = newerLease),
                            fixture.source, revision = accepted.revision + 1),
                        fixture.source, newerAuthority,
                    )
                    fixture.state = newerState
                    throw expectedFailure
                }
                val result = fixture.resolution()
                val failure = runCatching { fixture.resolve { Result.success(result) } }.exceptionOrNull()
                assertSame(expectedFailure, failure)
                assertSame("Old completion must not overwrite reentrant publication", newerState, fixture.state)
                assertTrue("Old finish must not retire the newer request", fixture.coordinator.isCurrent(newerAuthority))
                assertEquals(1, notifications)
                assertEquals(1, fixture.commits)
                assertEquals(0, fixture.rollbacks)
                assertEquals("Mounted disposal already released the adopted resource", 1, fixture.incomingLease.closes)
                assertEquals(1, fixture.outgoingLease.closes)
                result.discard()
                fixture.resolve { Result.success(result) }
                assertSame(newerState, fixture.state)
                assertTrue(fixture.coordinator.isCurrent(newerAuthority))
                assertEquals(1, notifications)
                assertEquals(0, fixture.rollbacks)
                assertEquals(1, fixture.incomingLease.closes)
                assertEquals(0, newerLease.closes)
                newerState.playable.playbackLease?.close()
                assertEquals(1, newerLease.closes)
            }
        }
    }

    @Test
    fun `missing publication acknowledgment discards once and late acknowledgment cannot revive it`() {
        val fixture = LeaseFixture(episodeSwitch = true)
        val result = fixture.resolution()
        lateinit var lateAcknowledgment: () -> Unit
        val failure = runCatching {
            result.commitIfCurrent({ true }) { acknowledge -> lateAcknowledgment = acknowledge }
        }.exceptionOrNull()
        assertEquals("Player replacement publication was not acknowledged", failure?.message)
        assertSame(fixture.outgoing, fixture.state.playable)
        assertEquals(1, fixture.rollbacks)
        assertEquals(1, fixture.incomingLease.closes)
        assertEquals(0, fixture.outgoingLease.closes)
        lateAcknowledgment()
        result.discard()
        assertFalse(result.commitIfCurrent { true })
        assertEquals(1, fixture.commits)
        assertEquals(1, fixture.rollbacks)
        assertEquals(1, fixture.incomingLease.closes)
    }

    @Test
    fun `duplicate acknowledgment and reentrant acceptance do not duplicate producer commit`() {
        val fixture = LeaseFixture(episodeSwitch = false)
        val result = fixture.resolution()
        assertTrue(result.commitIfCurrent({ true }) { acknowledge ->
            assertFalse(result.commitIfCurrent { true })
            assertEquals(1, fixture.commits)
            acknowledge()
            acknowledge()
            result.discard()
        })
        assertEquals(1, fixture.commits)
        assertEquals(0, fixture.rollbacks)
        assertEquals(0, fixture.incomingLease.closes)
        result.playable.playbackLease?.close()
        assertEquals(1, fixture.incomingLease.closes)
    }

    @Test
    fun `actual player callbacks acknowledge directly after assignment before episode notification`() {
        val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        val sourceCallback = screen.substringAfter("publishState = { replacement, acknowledgePublished ->")
            .substringBefore("// In-player EPISODE")
        assertTrue(Regex("sourceSwitchState = replacement\\s+acknowledgePublished\\(\\)").containsMatchIn(sourceCallback))
        assertTrue(sourceCallback.indexOf("engine.pause()") < sourceCallback.indexOf("sourceSwitchState = replacement"))
        val episodeCallback = screen.substringAfter("publishState = { accepted, acknowledgePublished ->")
            .substringBefore("var chapters")
        assertTrue(Regex("sourceSwitchState = accepted\\s+acknowledgePublished\\(\\)").containsMatchIn(episodeCallback))
        assertTrue(episodeCallback.indexOf("engine.pause()") < episodeCallback.indexOf("sourceSwitchState = accepted"))
        assertTrue(episodeCallback.indexOf("acknowledgePublished()") < episodeCallback.indexOf("currentOnEpisodeSwitched("))
    }

    private suspend fun assertPostPublicationFailure(episodeSwitch: Boolean) {
        val fixture = LeaseFixture(episodeSwitch)
        val expectedFailure = IllegalStateException("Synthetic post-publication notification failure")
        var notifications = 0
        fixture.beforePublish = {
            assertSame(fixture.outgoing, fixture.state.playable)
            assertEquals(0, fixture.outgoingLease.closes)
            assertEquals(0, fixture.incomingLease.closes)
        }
        fixture.afterPublish = { accepted ->
            // Actual PlayerScreen order: state assignment precedes the episode history callback.
            assertSame(accepted, fixture.state)
            if (episodeSwitch) {
                val history = requireNotNull(acceptedEpisodeReplacement(fixture.pendingState, accepted))
                assertSame(accepted.playable, history.playable)
                assertEquals(accepted.revision, history.revision)
            }
            notifications++
            throw expectedFailure
        }
        val result = fixture.resolution()
        val failure = runCatching { fixture.resolve { Result.success(result) } }.exceptionOrNull()
        assertSame("Notification errors still propagate", expectedFailure, failure)
        val accepted = fixture.state
        assertEquals(1L, accepted.revision)
        assertSame(fixture.incomingLease, accepted.playable.playbackLease)
        assertEquals(if (episodeSwitch) 0L else 42_000L, accepted.playable.startPositionMs)
        assertNull(accepted.pendingSwitch)
        assertNull(accepted.pendingEpisodeSwitch)
        assertNull(accepted.failedEpisode)
        assertEquals(1, notifications)
        assertEquals(1, fixture.commits)
        assertEquals("Published state cannot roll back its producer", 0, fixture.rollbacks)
        assertEquals("Mounted resource remains player-owned", 0, fixture.incomingLease.closes)
        assertEquals(0, fixture.outgoingLease.closes)
        val authority = fixture.pendingState.pendingSwitch?.authority
            ?: requireNotNull(fixture.pendingState.pendingEpisodeSwitch).authority
        assertFalse("Published request must be retired despite notification failure", fixture.coordinator.isCurrent(authority))
        result.discard()
        fixture.resolve { Result.success(result) }
        assertSame(accepted, fixture.state)
        assertEquals(1, notifications)
        assertEquals(0, fixture.rollbacks)
        assertEquals(0, fixture.incomingLease.closes)
        accepted.playable.playbackLease?.close()
        assertEquals("Mounted disposal is the only incoming close", 1, fixture.incomingLease.closes)
    }

    @Test fun expiredSelectionRetriesTheLiveRequestOnceAndNeverPublishesTheOldLink() = runBlocking {
        for (episode in listOf(false, true)) for (secondExpires in listOf(false, true)) {
            val fixture = LeaseFixture(episode)
            val retired = CountingLease()
            val fresh = fixture.source.copy(nativePlaybackToken = "fresh")
            var retries = 0
            var published = 0
            fixture.beforePublish = { published++ }
            val old = PlayerSourceSwitchResolution(
                Playable("https://fixture.invalid/old", "Old", playbackLease = retired, selectionAdmission = { false }),
                fixture.source, PlayerSourceSwitchCommitGate(), { true }, { error("old selection adopted") },
                commitRejected = { fixture.rollbacks++ },
            ).onSelectionExpired {
                retries++
                assertEquals(1, retired.closes)
                assertEquals(1, fixture.rollbacks)
                assertEquals(0, published)
                Result.success(PlayerSourceSwitchResolution(
                    Playable("https://fixture.invalid/new", "New", playbackLease = fixture.incomingLease,
                        selectionAdmission = { !secondExpires }),
                    fresh, PlayerSourceSwitchCommitGate(), { true }, { fixture.commits++ },
                ).onSelectionExpired { error("unbounded selection retry") })
            }
            fixture.resolve { Result.success(old) }
            assertEquals(1, retries)
            assertEquals(1, published)
            assertEquals(0, fixture.outgoingLease.closes)
            assertFalse(fixture.state.isSwitching)
            if (secondExpires) {
                fixture.assertRejected()
                assertSame(fixture.outgoing, fixture.state.playable)
            } else {
                assertEquals(1, fixture.commits)
                assertEquals(0, fixture.incomingLease.closes)
                assertEquals("New", fixture.state.playable.title)
                assertSame(fresh, fixture.state.currentSource)
            }
        }
    }

    @Test fun onlyALiveWarmDirectRequestCanRelistAfterItsPreparationAlsoExpires() = runBlocking {
        for (case in listOf("refresh", "direct", "ticket", "host", "gate", "provider", "unchanged", "back")) {
            val fixture = LeaseFixture(true)
            val retired = CountingLease()
            var retries = 0
            val gate = PlayerSourceSwitchCommitGate()
            val old = PlayerSourceSwitchResolution(
                Playable("https://fixture.invalid/old", "Old", playbackLease = retired,
                    selectionAdmission = { case == "unchanged" || case == "direct" }, providerAdmission = { case != "provider" }),
                fixture.source, gate, { false }, { error("expired preparation published") },
                commitRejected = {
                    fixture.rollbacks++
                    if (case == "back") fixture.coordinator.invalidateIfCurrent(fixture.pendingState.outerSessionId)
                },
            ).onSelectionExpired(
                preparedRequest = { case != "ticket" && case != "direct" },
                canRelist = { case in listOf("direct", "gate", "host", "provider", "back") },
            ) {
                retries++
                assertEquals(1, retired.closes)
                assertEquals(1, fixture.rollbacks)
                Result.success(PlayerSourceSwitchResolution(
                    Playable("https://fixture.invalid/new", "New", playbackLease = fixture.incomingLease),
                    fixture.source.copy(nativePlaybackToken = "fresh"), PlayerSourceSwitchCommitGate(),
                    { true }, { fixture.commits++ },
                ))
            }
            when (case) {
                "gate" -> gate.invalidate()
                "host" -> {
                    assertFalse(old.commitIfCurrent { false })
                    assertNull(old.takeSelectionRefresh())
                }
                else -> Unit
            }
            if (case != "host") fixture.resolve { Result.success(old) }
            assertEquals(case, 1, retired.closes)
            assertEquals(case, 1, fixture.rollbacks)
            assertEquals(case, if (case == "refresh" || case == "direct") 1 else 0, retries)
            assertEquals(case, retries, fixture.commits)
            assertEquals(case, 0, fixture.outgoingLease.closes)
        }
    }

    @Test fun aFreshSourceTokenCannotSubstituteAnotherFileForAManualPick() = runBlocking {
        val fixture = LeaseFixture(false)
        val other = fixture.source.copy(nativePlaybackToken = "fresh", url = "https://fixture.invalid/other")
        fixture.resolve {
            Result.success(PlayerSourceSwitchResolution(
                Playable(other.url!!, "Different file", playbackLease = fixture.incomingLease),
                other, PlayerSourceSwitchCommitGate(), { true }, { fixture.commits++ },
                commitRejected = { fixture.rollbacks++ },
            ))
        }
        fixture.assertRejected()
        assertSame(fixture.outgoing, fixture.state.playable)
    }

    @Test fun expiredSelectionCannotReviveCancellationOrCrossAnotherRequestOrOwner() = runBlocking {
        for (episode in listOf(false, true)) for (case in listOf("owner", "provider", "back", "replace", "during")) {
            val fixture = LeaseFixture(episode)
            val retired = CountingLease()
            var retries = 0
            val old = PlayerSourceSwitchResolution(
                Playable("https://fixture.invalid/old", "Old", playbackLease = retired, selectionAdmission = { false },
                    providerAdmission = { case != "provider" }),
                fixture.source, PlayerSourceSwitchCommitGate(), { case != "owner" }, { error("retired") },
                commitRejected = {
                    when (case) {
                        "back" -> fixture.coordinator.invalidateIfCurrent(fixture.pendingState.outerSessionId)
                        "replace" -> fixture.coordinator.replaceOuterSession()
                    }
                },
            ).onSelectionExpired {
                retries++
                fixture.coordinator.invalidateIfCurrent(fixture.pendingState.outerSessionId)
                Result.success(fixture.resolution())
            }
            fixture.resolve { Result.success(old) }
            assertEquals(if (case == "during") 1 else 0, retries)
            assertEquals(1, retired.closes)
            assertEquals(retries, fixture.incomingLease.closes)
            assertEquals(0, fixture.commits)
            assertEquals(0, fixture.outgoingLease.closes)
            assertSame(fixture.outgoing, fixture.state.playable)
        }
    }

    /** Intentionally non-idempotent: production must supply one-shot disposal. */
    private class CountingLease : AutoCloseable {
        var closes = 0
        override fun close() { closes++ }
    }

    private class LeaseFixture(private val episodeSwitch: Boolean) {
        val coordinator = PlayerSourceSwitchCoordinator()
        val source = StreamSource("next", "Fixture", "Next", url = "https://fixture.invalid/next",
            sourceInstallation = com.vortx.android.model.SourceInstallation(), nativePlaybackToken = "selected")
        val episode = Episode("episode-2", "Second", 1, 2)
        val outgoingLease = CountingLease()
        val incomingLease = CountingLease()
        val outgoing = Playable("https://fixture.invalid/outgoing", "Outgoing", playbackLease = outgoingLease)
        private val outer = coordinator.replaceOuterSession()
        private val authority = requireNotNull(coordinator.beginRequest(outer))
        val pendingState = PlayerSourceSwitchState(outer, outgoing, null).let {
            if (episodeSwitch) beginPlayerEpisodeSwitch(it, episode, authority)
            else beginPlayerSourceSwitch(it, source, authority)
        }
        var state = pendingState
        var commits = 0
        var rollbacks = 0
        var beforePublish: () -> Unit = {}
        var afterPublish: (PlayerSourceSwitchState) -> Unit = {}

        fun resolution(gate: PlayerSourceSwitchCommitGate = PlayerSourceSwitchCommitGate(),
            current: Boolean = true, blank: Boolean = false, missingSource: Boolean = false) =
            PlayerSourceSwitchResolution(
                Playable(if (blank) "" else "https://fixture.invalid/incoming", "Incoming", startPositionMs = 999,
                    playbackLease = incomingLease),
                resolvedSource = source.takeUnless { missingSource },
                commitGate = gate,
                commitAuthorityIsCurrent = { current },
                commitAccepted = { commits++ },
                commitRejected = { rollbacks++ },
            )

        suspend fun resolve(resolver: suspend () -> Result<PlayerSourceSwitchResolution>) {
            val publish: (PlayerSourceSwitchState, () -> Unit) -> Unit = { accepted, acknowledge ->
                beforePublish()
                state = accepted
                acknowledge()
                afterPublish(accepted)
            }
            if (episodeSwitch) resolveAndApplyPlayerEpisodeSwitch(coordinator,
                requireNotNull(pendingState.pendingEpisodeSwitch), { resolver() }, { state }, publishState = publish)
            else resolveAndApplyPlayerSourceSwitch(coordinator,
                requireNotNull(pendingState.pendingSwitch), { resolver() }, { state }, { 42_000L }, publish)
        }

        fun assertRejected() {
            assertEquals("New resource must close once", 1, incomingLease.closes)
            assertEquals("Outgoing resource remains mounted", 0, outgoingLease.closes)
            assertEquals("Owned rollback runs once", 1, rollbacks)
            assertEquals("Rejected result cannot commit", 0, commits)
        }
    }

    private fun resolution(
        playable: Playable,
        onCommit: () -> Unit = {},
    ): PlayerSourceSwitchResolution = PlayerSourceSwitchResolution(
        playable = playable,
        commitGate = PlayerSourceSwitchCommitGate(),
        commitAuthorityIsCurrent = { true },
        commitAccepted = onCommit,
    )

    private fun PlayerSourceSwitchCoordinator.request(outerSessionId: Long): PlayerSourceSwitchAuthority =
        requireNotNull(beginRequest(outerSessionId))

    private fun audioHintRows(): List<StreamSource> = List(60) { index ->
        // Handles repeat across releases. Cache decoration must not merge different rows.
        val row = source("source-" + index % 23, "Episode $index 1080p WEB-DL")
        when (index % 10) {
            0 -> row.copy(description = "English 5.1")
            1 -> row.copy(filename = "Episode.$index.Japanese.HEVC.mkv")
            2 -> row.copy(title = "French\n1080p")
            3 -> row.copy(quality = "2160p Dual Audio")
            4 -> row.copy(description = "🇯🇵 🇺🇸")
            5 -> row.copy(description = "German French")
            6 -> row.copy(filename = "Episode.$index.日本語.mkv")
            7 -> row.copy(title = "", quality = "English Japanese")
            8 -> row.copy(description = "MULTI")
            else -> row
        }
    }.shuffled(kotlin.random.Random(80))

    /** Previous comparator, kept test-only so order and timing use the original metadata work. */
    private fun previousAudioHintOrder(rows: List<StreamSource>, hint: String?): List<StreamSource> {
        val wanted = TrackSelector.canonical(hint).takeIf(String::isNotEmpty) ?: return rows
        fun priority(source: StreamSource): Int {
            val text = listOfNotNull(source.title, source.description, source.filename, source.quality)
                .joinToString(" ").lowercase()
            val advertised = StreamRanking.languageCodesAdvertised(text).map(TrackSelector::canonical)
            return when {
                wanted in advertised -> 2
                StreamRanking.isMultiLanguage(text) || advertised.isEmpty() -> 1
                else -> 0
            }
        }
        return rows.withIndex()
            .sortedWith(compareByDescending<IndexedValue<StreamSource>> { priority(it.value) }
                .thenBy(IndexedValue<StreamSource>::index))
            .map(IndexedValue<StreamSource>::value)
    }

    @Test
    fun audioHintOrderingPreservesEveryOccurrenceAndCurrentCheckmark() {
        val rows = audioHintRows()
        val current = rows.first().copy(id = rows.first().id + "#mounted")
        val duplicates = listOf(rows.first(), rows.first().copy(), rows.last(), rows.first(),
            rows.first().copy(id = rows.first().id + "\u0000cached", description = "French"))
        for (input in listOf(emptyList(), listOf(current), duplicates, rows, rows.reversed())) {
            for (hint in listOf(null, "", "en-US", "jpn", "fre", "hi")) {
                val expected = previousAudioHintOrder(input, hint)
                val choices = playerSourceChoices(input, current, hint)
                assertEquals(expected.size, choices.size)
                for (i in expected.indices) {
                    assertSame(expected[i], choices[i].source)
                    assertEquals(playerSourceIsCurrent(expected[i], current), choices[i].selected)
                }
            }
        }
    }

    @Test
    fun benchmarkAudioHintOrdering() {
        org.junit.Assume.assumeTrue(System.getenv("VORTX_BENCH_SOURCE_HINT") == "1")
        val rows = audioHintRows()
        val previousNs = mutableListOf<Long>()
        val currentNs = mutableListOf<Long>()
        val warmups = 12
        val samples = 25
        repeat(warmups + samples) { round ->
            // Balance which implementation runs first independently of the selected language.
            val hint = if (round % 4 < 2) "en" else "ja"
            fun timed(previous: Boolean): List<StreamSource> {
                val start = System.nanoTime()
                val ordered = if (previous) previousAudioHintOrder(rows, hint) else playerSourcesRankedByAudioHint(rows, hint)
                val elapsed = System.nanoTime() - start
                if (round >= warmups) (if (previous) previousNs else currentNs).add(elapsed)
                return ordered
            }
            val first = timed(round % 2 == 0)
            val second = timed(round % 2 != 0)
            assertEquals(rows.size, first.size)
            assertEquals(rows.size, second.size)
            for (i in first.indices) assertSame(first[i], second[i])
        }
        fun summary(times: List<Long>): String {
            val sorted = times.sorted()
            val median = sorted[samples / 2]
            val p95 = sorted[(95 * samples + 99) / 100 - 1]
            return "median_ns=$median p95_ns=$p95"
        }
        println("VORTX_PERF_AUDIO_HINT rows=60 warmups=$warmups samples=$samples previous " +
            summary(previousNs) + " current " + summary(currentNs))
    }

    private fun source(id: String, title: String): StreamSource = StreamSource(
        id = id,
        addon = "Provider",
        title = title,
        url = "https://cdn.example/$id",
    )

    @Test fun aDecodedMismatchCanUseOnlyTheVerifiedSiblingDespiteDifferentLanguageFields() = runBlocking {
        val installation = com.vortx.android.model.SourceInstallation()
        val first = Episode("series:1:1", "First", 1, 1)
        val target = Episode("series:1:2", "Second", 1, 2)
        val detail = com.vortx.android.model.MetaDetail("series", com.vortx.android.model.MediaType.SERIES, "Show",
            videos = listOf(first, target))
        val strict = com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT.copy(
            preferredAudioOnly = true, audioLanguages = listOf("en"))
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val failures = mutableListOf<String>()
        for (route in listOf("api/v1/proxy/e.", "api/v1/debrid/playback/config/-/", "files/")) {
            fun row(n: Int, suffix: String, key: String): StreamSource {
                val file = "Show.S01E0$n.1080p.WEB-DL.x264-NTb.mkv"
                return StreamSource(key, "AIO", "[TB+] 1080p", filename = file, sourceInstallation = installation,
                    bingeGroup = if (route == "files/") "comet|torbox|" + when (key) {
                        "mounted" -> "a"
                        "primary" -> "b"
                        else -> "c"
                    }.repeat(40) else "aio|1080p|WEB-DL$suffix", nativePlaybackToken = key,
                    url = "https://addon.invalid/$route$key/$file")
            }
            for ((one, two) in listOf("|English" to "|Multi", "|English" to "", "|Dual Audio" to "|English",
                "|MULTI" to "|Dual Audio")) {
                if (route == "files/" && two != "|Multi") continue
                val watched = row(1, one, "mounted")
                val playing = Playable(watched.url!!, "Show", watchPartyVideoId = first.id, mountIdentity = Any())
                val proof = requireNotNull(com.vortx.android.engine.WatchedRelease.capture(watched, playing, 1080, "en", 1))
                val a = row(2, one, "primary")
                val b = row(2, two, "backup")
                val third = if (route == "files/") null else row(2, one, "third")
                val copies = listOfNotNull(a, b, third)
                val groups = listOf(StreamGroup("AIO", copies, "https://addon.invalid"))
                val manual = com.vortx.android.engine.ManualEpisodeTarget(target) { true }
                for (pick in listOf(null, manual)) {
                    val rows = proof.freshEpisode(groups, groups, detail, target, strict, true,
                        com.vortx.android.usenet.UsenetReleaseMemory.Snapshot.EMPTY, pick,
                        com.vortx.android.engine.EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                    assertEquals(copies.toSet(), rows.toSet())
                    val held = com.vortx.android.engine.EpisodeDeliveries("active", copies)
                    for (evidence in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
                        PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
                        val coordinator = PlayerSourceSwitchCoordinator()
                        val outer = coordinator.replaceOuterSession()
                        val now = playing.copy(url = a.url!!, watchPartyVideoId = target.id, mountIdentity = Any(),
                            inheritedAudioIntent = intent, bingeQualityFloor = 1080, bingeMeasuredHeight = 1080)
                        var host = PlayerSourceSwitchState(outer, now, a)
                        fun verdict(language: String): MountedAudioVerdict {
                            val admission = PlayerMountAdmission(host.playable, false, androidx.compose.runtime.mutableStateOf(null))
                            admission.pendingPicture = false
                            val main = PlayerTrack(2, "Main", language, selected = true, fileAudio = true)
                            val frame = PlayerState(startupEvidence = evidence, metadata = PlaybackMetadata(audioSelected = true,
                                audioTrackId = 2, audioLanguage = language, audioCodec = "aac"), audioTracks = listOf(main))
                            return admission.settledAudio(frame, inheritedAudioDecision(intent, frame.audioTracks))
                        }
                        assertEquals(MountedAudioVerdict.WRONG, verdict("ja"))
                        var active = true
                        fun eligible() = held.next(a, if (active) "active" else "stale", groups) { false }.flatMap { it.streams }
                        val offered = eligible()
                        assertEquals(listOf(b), offered)
                        assertFalse(host.admitsAutomaticSource(b))
                        val ticket = VerifiedEpisodeCopy(host, offered.single(), ::eligible)
                        assertFalse(ticket.permits(host.copy(revision = 42), b))
                        assertFalse(ticket.permits(host, b.copy(sourceInstallation = com.vortx.android.model.SourceInstallation())))
                        val options = offered.filter { host.admitsAutomaticSource(it, ticket) }
                        val alternates = AutomaticAudioAlternates(intent)
                        val alternate = alternates.next(a, options)
                        if (alternate != b) {
                            failures += "$one-$two $evidence"
                            continue
                        }
                        val stale = beginPlayerSourceSwitch(host, alternate, coordinator.request(outer), true, ticket)
                        active = false
                        assertFalse(host.admitsAutomaticSource(b, ticket))
                        val denied = completePlayerSourceSwitch(stale, requireNotNull(stale.pendingSwitch),
                            Result.success(resolution(now.copy(url = alternate.url!!))), 0L)
                        assertSame(now, denied.state.playable)
                        active = true
                        host = beginPlayerSourceSwitch(host, alternate, coordinator.request(outer), true, ticket)
                        resolveAndApplyPlayerSourceSwitch(coordinator, requireNotNull(host.pendingSwitch), resolver = { chosen ->
                            Result.success(resolution(now.copy(url = chosen.url!!, mountIdentity = Any())))
                        }, currentState = { host }, latestPositionMs = { 0L }, publishState = { replacement, confirm ->
                            host = replacement
                            confirm()
                        })
                        assertEquals(b, host.currentSource)
                        assertEquals(MountedAudioVerdict.ACCEPTED, verdict("en"))
                        if (third != null) {
                            // A second rejection must leave the final verified copy reachable.
                            fun remaining() = held.next(b, "active", groups) { false }.flatMap { it.streams }
                            val last = VerifiedEpisodeCopy(host, third, ::remaining)
                            assertFalse(ticket.permits(host, b))
                            assertTrue(host.admitsAutomaticSource(third, last))
                            assertEquals(third, alternates.next(b, remaining()))
                            assertNull(alternates.next(third, copies))
                        }
                        active = false
                    }
                }
            }
        }
        assertTrue("blocked " + failures.size + " " + failures.take(5), failures.isEmpty())
    }

    @Test fun onlyAnExplicitRetryOfTheFailedManualEpisodeCapturesAFreshPlayDecision() {
        val target = Episode("series:1:3", "Third", 1, 3)
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val rows = listOf(
            StreamSource("peer", "Addon", "Pack", isTorrent = true, infoHash = "a".repeat(40), fileIdx = 1),
            StreamSource("single", "Addon", "Single", isTorrent = true, infoHash = "b".repeat(40)),
            StreamSource("news", "Addon", "Usenet", nzbUrl = "https://news.invalid/file.nzb"),
            StreamSource("direct", "Addon", "No group", url = "https://video.invalid/one"),
        )
        for (row in rows) {
            val original = Playable("https://video.invalid/one", "First", watchPartyVideoId = "series:1:1",
                isTorrent = row.isTorrent, mountIdentity = Any())
            val state = PlayerSourceSwitchState(outer, original, row)
            val first = beginPlayerEpisodeSwitch(state, target, coordinator.request(outer), providerGesture = { false })
            val pending = requireNotNull(first.pendingEpisodeSwitch)
            val failure = completePlayerEpisodeSwitch(first, pending, Result.failure(IllegalStateException("offline")))
            val failed = applyPlayerEpisodeSwitchCompletion(first, pending, failure) { true }
            assertTrue(failed.failedEpisodeWasPick)
            var live = true
            var captures = 0
            fun retry(from: PlayerSourceSwitchState = failed, episode: Episode = target): PendingPlayerEpisodeSwitch? =
                beginPressedEpisodeRetry(from, episode, coordinator.request(outer)) {
                    captures++
                    { live }
                }.pendingEpisodeSwitch
            val next = requireNotNull(retry())
            assertTrue(next.manualPick)
            assertFalse(next.automaticResolution)
            assertTrue(next.providerGesture?.invoke() == true)
            assertFalse(next.providerGesture === pending.providerGesture)
            val access = com.vortx.android.engine.EpisodePlaybackAccess(peerPlay = next.providerGesture)
            assertEquals(row.isTorrent, access.peerGrant(row) != null)
            live = false
            assertNull(access.peerGrant(row))
            assertTrue(next.providerGesture?.invoke() == false)
            assertNull(retry(episode = target.copy(id = "series:1:4"))?.providerGesture)
            assertNull(retry(failed.copy(failedEpisodeWasPick = false))?.providerGesture)
            assertEquals(1, captures)
        }
    }
}
