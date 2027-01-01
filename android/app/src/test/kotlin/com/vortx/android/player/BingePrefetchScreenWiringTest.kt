package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Where the Android player screen arms the next episode's prefetch and keeps the engine that holds it across the
 * advance (Apple `BingePrefetchHandoffWiringTests`, the screen half). Android builds a new engine for every
 * accepted episode, so without the carry the prefetched open would be destroyed with the old engine.
 *
 * PlayerScreen's composable body sits within a few hundred bytes of the JVM's 64 KiB method limit, so the
 * wiring lives inside effects that already exist (their lambdas compile to their own classes) and in the
 * mount's release gate, never in new composable-level state.
 */
class BingePrefetchScreenWiringTest {
    private val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
    private val phone = File("src/main/kotlin/com/vortx/android/ui/VortXApp.kt").readText()
    private val tv = File("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt").readText()
    private val config = File("src/main/kotlin/com/vortx/android/config/RemoteConfig.kt").readText()

    @Test fun `both shells and manual Next check authority before disturbing an open advance`() {
        val returned = screen.substringAfter("val request = episodeHandoffRequest ?:").substringBefore("val pendingEpisodeSwitch =")
        val manual = screen.substringAfter("fun requestEpisodeSwitch(").substringBefore("fun userEdgeSeek(")
        for (entry in listOf(returned, manual)) {
            val guard = entry.indexOf("sourceSwitchCoordinator.beginEpisodeRequest(")
            assertTrue(guard >= 0 && guard < entry.indexOf("cancelAddonSubtitlePreparation()"))
            assertFalse(entry.contains("sourceSwitchCoordinator.beginRequest("))
        }
        assertTrue(returned.contains("fromEnd = true"))
        assertTrue(returned.contains("currentOnEpisodeHandoffQueued(request.sequence)"))
        assertTrue(screen.contains("!sourceSwitchCoordinator.offerEpisodeHandoff(outerPlaybackSessionId)"))
        for (host in listOf(phone, tv)) {
            assertTrue(host.contains("episodeHandoffRequest = episodeHandoffRequest"))
            assertTrue(host.contains("episodeHandoffRequest?.sequence == sequence"))
        }
    }

    @Test fun `the progress tick arms the value the warm hook returns through the shared gate`() {
        val loop = screen.substringAfter("// Periodic progress writeback while playing")
            .substringBefore("// Save-on-exit")
        assertTrue(loop.contains("val prepared = currentOnWarmNext(s.positionMs, s.durationMs, playingVideo)"))
        val tick = loop.substringAfter("// NEXT EPISODE PREFETCH (BingePrefetchHandoff.kt)")
        assertTrue(tick.contains("BingePrefetchArmTick.nextToArm("))
        assertTrue(tick.contains("BingePrefetchConfig.isEnabled(RemoteConfig::isFeatureOn)"))
        assertTrue(tick.contains("engine.supportsNextEpisodePrefetch"))
        assertTrue(tick.contains("currentPlayable.isLive"))
        assertTrue(tick.contains("sourceSwitchState.isSwitching || playerExitRequested"))
        assertTrue(tick.contains("prepared = prepared"))
        assertTrue(tick.contains("?.let(engine::armNextEpisodePrefetch)"))
    }

    @Test fun `the advance input mirrors the end-of-episode branch, the host owning the queue and the resolver`() {
        val tick = screen.substringAfter("// NEXT EPISODE PREFETCH (BingePrefetchHandoff.kt)").substringBefore("\n            }\n")
        assertTrue(tick.contains("autoplayAdvances = BingePrefetchArmTick.autoplayAdvances("))
        listOf("sleepAtEpisodeEnd = sleepAtEpisodeEnd", "localSession = isLocalSession",
            "trailer = currentPlayable.isTrailer", "castOwned = castOwned", "runtimeMismatch = runtimeMismatch",
            "knownAudioMismatch = knownAudioMismatch", "qualityMismatch = qualityMismatch", "hasError = s.hasError",
        ).forEach { assertTrue(it, tick.contains(it)) }
        // Android's binge boundary prompt pauses the next episode after it opened, so it never stops the advance.
        val gate = File("src/main/kotlin/com/vortx/android/player/BingePrefetchHandoff.kt").readText()
            .substringAfter("object BingePrefetchArmTick")
        assertTrue(gate.contains("stillWatchingDue = false"))
        // A queue that would take this end, or no in-player episode resolver, means no value from the host; a tick
        // that launches a warm attempt returns none either, since that value may still change.
        for ((name, host) in listOf("phone" to phone, "tv" to tv)) {
            val warm = host.substringAfter("onWarmNext = onWarmNext@").substringBefore("onBack =")
            assertTrue(name, warm.contains("BingePrefetchConfig.holdMs(") && warm.contains("RemoteConfig::isFeatureOn"))
            assertTrue(name, warm.contains("visibleQueueState?.entries.isNullOrEmpty()"))
            assertTrue(name, warm.contains("vm.preparedNextForPrefetch(next.id, it)"))
            assertTrue(name, warm.contains(") ?: return@onWarmNext prefetch"))
            assertTrue("$name: a tick that launches a warm arms nothing",
                Regex("""preloadTaskOwner\.launch\([\s\S]*\)\s*\n(\s*//[^\n]*\n)*\s*null\s*\n\s*},\s*$""").containsMatchIn(warm))
        }
    }

    @Test fun `both players retain the current file duration if the decoder clears it at the end`() {
        val exo = File("src/main/kotlin/com/vortx/android/player/ExoPlayerEngine.kt").readText()
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue(exo.contains("durationMs = current.observedDurationMs(player.duration)"))
        assertTrue(exo.contains("_state.value = freshPlayerStateForLoad()"))
        val onDuration = mpv.substringAfter("PROP_DURATION ->").substringBefore("PROP_DEMUXER_CACHE_TIME ->")
        assertTrue(onDuration.contains("it.observedDurationMs(sample)"))
        assertTrue(onDuration.contains("durationMs = maxOf(length, endCheck?.statedMs ?: 0L)"))
        assertTrue(mpv.contains("if (newFile) freshPlayerStateForLoad()"))
    }

    @Test fun `rejected local ends cannot escape through manual exit disposal or scrobble stop`() {
        val beforeExit = screen.substringAfter("val beforeExit: (Boolean) -> Unit = { viewerExit ->")
            .substringBefore("progressTimeline.close()")
        val disposal = screen.substringAfter("// Save-on-exit").substringBefore("PlaybackScrobbleEffect(")
        assertTrue(beforeExit.contains("progressTimeline.exit(engine.state.value, currentPlayable, viewerExit && !latestFailure)"))
        assertTrue(disposal.contains("progressTimeline.exit(engine.state.value, currentPlayable)"))
        val viewer = screen.substringAfter("fun exitPlayer()").substringBefore("fun retirePlayer()")
        val retirement = screen.substringAfter("fun retirePlayer()").substringBefore("BackHandler(")
        assertTrue(viewer.contains("preparePlayerExit.getAndSet(null)?.invoke(true)"))
        assertTrue(retirement.contains("preparePlayerExit.getAndSet(null)?.invoke(false)"))
        val automatic = screen.substringAfter("// When playback reaches its natural end")
            .substringBefore("// Periodic progress writeback while playing")
        assertFalse(automatic.contains("exitPlayer()"))
        assertTrue(automatic.contains("episodeStopAction(recoveryNext() != null, true, currentPlayable.userForcedSource)"))
        assertTrue(automatic.contains("EpisodeStopAction.RETIRE) retirePlayer()"))
        assertTrue(automatic.contains("if (!lateCredits && !requestedEnd) progressTimeline.finish("))
        val tick = screen.substringAfter("// Periodic progress writeback while playing").substringBefore("progressTimeline.local(")
        assertTrue("a periodic tick must never overwrite the accepted or rejected end", tick.contains("!s.hasEnded"))
        val handback = screen.substringAfter("val ticket = progressTimeline.localResumeTicket")
            .substringBefore("progressTimeline.acknowledgeLocalResume(")
        assertTrue(handback.contains("sample.isRejectedPlayerEnd(currentPlayable)"))
        assertTrue(screen.contains("PlayerProgressTimeline(castOwner, originalPlaybackOwner,"))
        assertTrue(screen.contains("if (tracker.isInitialized()) tracker.value?.stop(progressTimeline.scrobbleStopPoint(latestRejected))"))
    }

    @Test fun `a first receipt alone wakes the tracker and reads the currently mounted engine`() {
        val effect = screen.substringAfter("private fun PlaybackScrobbleEffect(").substringBefore("\n}")
        val trigger = effect.substringAfter("LaunchedEffect(").substringBefore(") {")
        assertTrue(trigger.contains("playerState.hasPlaybackReceipt()"))
        assertTrue(effect.contains("if (!rejected) progressTimeline.updateTracker()"))
        assertTrue(effect.contains("progressTimeline.tracker = tracker"))
        assertTrue(effect.contains("progressTimeline.observePresentation(playerState, rejected)"))
        val mounted = screen.substringAfter("PlayerProgressTimeline(castOwner,").substringBefore("var castChooserOpen")
        assertTrue(mounted.contains("playbackSessionKey.ownsPlaybackReceipt(sourceSwitchState.sessionKey, engineHolder.get() === engine)"))
        assertTrue(mounted.contains("engine.state.value else null"))
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue(mpv.substringAfter("override fun load(playable: Playable)").contains("startupSampleBudget = StartupSampleBudget()"))
        assertTrue(mpv.contains("playing = !state.isPaused && !state.isBuffering"))
    }

    @Test fun `a rejected end cannot send its discarded position to the phone or TV retry ladder`() {
        val retry = screen.substringAfter("val dispatch = currentOnSourceFailed?.let", "")
            .substringBefore("// The auto-hide countdown")
        assertTrue(retry.contains("ownsFailure && !runtimeMismatch && (stallError || latestState.hasError)"))
        assertTrue(retry.contains("failed(mountedSource.retryPosition(positionMs), renewable, nearEnd,"))
        assertTrue(retry.contains("mountedSource.episodeResume?.pending == true)"))
        assertTrue("retry still forwards the discarded terminal sample",
            retry.contains("dispatch(progressTimeline.retryPositionMs(latestState, currentPlayable, admission.position.positionMs))"))
        assertFalse(retry.contains("dispatch(latestState.positionMs"))
    }

    @Test fun `the timeline and the mounted admission guard the same retry tick and scrobble`() {
        val compact = screen.replace(Regex("""\s+"""), " ")
        val retry = compact.substringAfter("sourceFailureDispatched = true ").substringBefore("// The auto-hide countdown")
        assertTrue("a verified cut retries from its timeline, other faults keep the admitted playhead", retry.contains(
            "if (!awaitingQuality && latestState.isRejectedPlayerEnd(currentPlayable)) { " +
                "dispatch(progressTimeline.retryPositionMs(latestState, currentPlayable, admission.position.positionMs)) } else { " +
                "dispatch(admission.position.positionMs) }"))
        val tick = compact.substringAfter("// Periodic progress writeback while playing").substringBefore("progressTimeline.local(")
        assertTrue("a pending or ended sample must not drive history or the next warm", tick.contains(
            "if (!s.isPaused && !awaitingQuality && !runtimeMismatch && !knownAudioMismatch && !qualityMismatch && " +
                "!s.hasEnded && canReportPlayerProgress(currentPlayable, s.positionMs, s.durationMs))"))
        assertTrue("the current timeline must also suppress pending audio or picture scrobbles", compact.contains(
            "PlaybackScrobbleEffect(playbackSessionKey, currentPlayable, playerState, progressTimeline, trackViewer, " +
                "awaitingQuality || runtimeMismatch || knownAudioMismatch || qualityMismatch)"))
    }

    @Test fun `every non-advance natural end disarms before it leaves`() {
        val ended = screen.substringAfter("var queueCompletionAttempted by remember(playbackSessionKey)")
            .substringBefore("// Periodic progress writeback while playing")
        assertTrue(ended.contains("engine.disarmNextEpisodePrefetch(\"sleep\")"))
        assertTrue(ended.contains("engine.disarmNextEpisodePrefetch(\"queue\")"))
        assertTrue(ended.contains("engine.disarmNextEpisodePrefetch(\"junk\")"))
        assertTrue(ended.contains("engine.disarmNextEpisodePrefetch(\"postPlay\")"))
        val handoff = ended.indexOf("sourceSwitchCoordinator.offerEpisodeHandoff(")
        assertTrue(ended.indexOf("if (offerPostPlay(s))") in 0 until handoff)
        assertTrue(handoff in 0 until ended.indexOf("currentOnEnded()"))
    }

    @Test fun `every natural end, the kept-open one included, meets the end-of-file guard before it can advance`() {
        // libmpv's kept-open end and its own END_FILE eof both arrive here as playerState.hasEnded
        // (MpvPrefetchHandoffWiringTest), so this one effect guards both.
        val ended = screen.substringAfter("var queueCompletionAttempted by remember(playbackSessionKey)")
            .substringBefore("// Periodic progress writeback while playing")
        val guardLine = "if (isJunkDuration(s.durationMs, currentPlayable) || isJunkEof(s.positionMs, s.durationMs, currentPlayable) ||"
        val guard = ended.indexOf(guardLine)
        assertTrue("the end effect checks the end against the expected runtime", guard >= 0)
        assertTrue("the end effect reads the hasEnded state the engine publishes", ended.indexOf("!playerState.hasEnded") in 0 until guard)
        val rejected = ended.substring(guard).substringBefore("\n            }\n")
        assertTrue("the current file's protected story tightens the same terminal guard",
            screen.contains("(mayReadTitle || playerState.hasEnded) && skipTitle != null && !skipLookupComplete") &&
                rejected.substringBefore("{").contains("skipTimeline.endsBeforeStory(s.positionMs, s.durationMs, pending = waitingForMarkers))"))
        assertTrue("a rejected end disarms and leaves without advancing",
            rejected.contains("engine.disarmNextEpisodePrefetch(\"junk\")") && rejected.contains("return@LaunchedEffect"))
        val accepted = ended.indexOf("progressTimeline.finish(s.positionMs, s.durationMs)")
        assertTrue("only a genuine finish may promote the last local tick", accepted > guard + rejected.length)
        for (effect in listOf("currentOnDownloadedNaturalEnd", "currentOnQueueNaturalEnd?.invoke()",
            "BingeHandoffTrace.recorder.armAtEof()", "currentOnEnded()")) {
            val at = ended.indexOf(effect)
            assertTrue("$effect can retire the mount only after the finish", at > accepted)
        }
        assertTrue("the advance is the last step of the guarded effect",
            ended.trimEnd().endsWith("BingeHandoffTrace.recorder.armAtEof()\n            currentOnEnded()\n        }"))
    }

    @Test fun `an accepted episode the engine already opens parks the engine before the new session key`() {
        val accept = screen.substringAfter("publishState = { accepted, acknowledgePublished ->")
            .substringBefore("acknowledgePublished()")
        val carry = accept.indexOf("if (BingePrefetchCarry.parks(engine.adoptsNextEpisodePrefetch(it.playable)) {\n" +
            "                        engineHolder.compareAndSet(engine, null)\n                    }) {")
        assertTrue(carry >= 0)
        assertTrue(accept.contains("resourceReleaseGate.park(accepted.sessionKey, engine) { engine.release() }"))
        assertTrue("the holder is emptied before the old key's release runs",
            carry < accept.indexOf("sourceSwitchState = accepted"))
    }

    @Test fun `the next build claims the parked engine for exactly its key and this playable, without a new decoder`() {
        val build = screen.substringAfter("LaunchedEffect(playbackSessionKey, forceExoPlayer, enginePreference) {")
            .substringBefore("DisposableEffect(playbackSessionKey, forceExoPlayer, enginePreference)")
        assertTrue("the claim sits inside the construction reservation",
            build.indexOf("resourceReleaseGate.beginConstruction()") < build.indexOf("resourceReleaseGate.claimParked(playbackSessionKey)"))
        val claim = build.substringAfter("resourceReleaseGate.claimParked(playbackSessionKey)").substringBefore("} else if (wantsMpv)")
        assertTrue(claim.contains("if (BingePrefetchCarry.takes(routeMatches = (it !is ExoPlayerEngine) == wantsMpv, " +
            "resumeAtMs = resumeAt,\n                    admitted = downloadAdmissionCurrent()) { it.adoptsNextEpisodePrefetch(currentPlayable) }"))
        assertTrue("a carried engine starts from this mount's 1.0x, 0 s and Hardware before its load",
            claim.indexOf("BingePrefetchCarry.resetPlaybackState(carried)") in 0 until claim.indexOf("prepareAndLoadEngine("))
        assertTrue("a stale carry is released and accounted", claim.contains("resourceReleaseGate.decoderReleased()"))
        assertFalse("the carried decoder is already bound", claim.contains("decoderBound()"))
        assertFalse("the carried engine keeps its mount's owner", claim.contains("bindPlaybackOwner"))
        assertTrue(claim.contains("engineHolder.set(carried)"))
        assertTrue(claim.contains("prepareAndLoadEngine("))
        assertTrue(claim.contains("withContext(Dispatchers.Default + NonCancellable)"))
    }

    @Test fun `the warm hook returns the settled prepared next episode, with no new composable parameter`() {
        assertTrue(screen.contains("onWarmNext: (positionMs: Long, durationMs: Long, playingVideo: Playable?) -> Playable? = { _, _, _ -> null },"))
        assertFalse(screen.contains("preparedNextForPrefetch:"))
    }

    @Test fun `the switch stays baked off on Android until a device check`() {
        val pinned = config.substringAfter("// The libmpv prefetch handoff").substringBefore("const val FEATURE_BINGE_PREFETCH_HANDOFF")
        assertFalse(pinned.contains("nothing reads this key"))
        assertTrue(pinned.contains("device check"))
        assertTrue(config.contains("const val FEATURE_BINGE_PREFETCH_HANDOFF = false"))
    }
}
