package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Source contracts for the production Compose glue around [AutoSkipCountdownPolicy]. */
class PlayerScreenAutoSkipContractTest {
    @Test
    fun `player advances only through the shared countdown and fences stale ownership`() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")

        assertTrue(screen.contains("AutoSkipCountdownPolicy.advance("))
        assertTrue(screen.contains("activeSegment?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds)"))
        assertTrue(screen.contains("skipKindPrefs.registerOnSharedPreferenceChangeListener(listener)"))
        assertTrue(screen.contains("skipKindPrefs.unregisterOnSharedPreferenceChangeListener(listener)"))
        for (path in listOf("screens/PlaybackSettingsScreen", "tv/TvSettingsScreen")) {
            val settings = source("src/main/kotlin/com/vortx/android/ui/$path.kt")
            assertTrue(settings.contains("autoSkipKinds.copy(intro ="))
            assertTrue(settings.contains("autoSkipKinds.copy(recap ="))
        }
        assertTrue(screen.contains("AutoSkipCountdownPolicy.isCurrent("))
        assertTrue(screen.contains("AutoSkipCountdownPolicy.completeIfCurrent("))
        assertTrue(screen.contains("val nextCountdown = autoSkipCountdown.detachedCopy()"))
        assertTrue(screen.contains("val engineMounted = builtEngine === engine && engineHolder.get() === engine"))
        assertTrue(screen.contains("builtEngine === expectedEngine"))
        assertTrue(screen.contains("playbackSessionKey == expectedSession"))
        assertTrue(screen.contains("!latestState.isPaused"))
        assertTrue(screen.contains("!latestState.isBuffering"))
        assertTrue(screen.contains("!latestState.hasEnded"))
        assertTrue(screen.contains("!effectiveError"))
        assertTrue(screen.contains("!sourceSwitchState.isSwitching"))
        assertTrue(screen.contains("val castOwned = castState.isConnected && castState.owner == castOwner"))
        assertTrue(screen.substringAfter("val stillCurrent = autoSkipCountdown.mediaId").substringBefore("if (stillCurrent)").contains("!castOwned"))
        assertTrue(screen.contains("!pip.isInPip"))
        assertTrue(screen.contains("!controlsLocked"))
        assertTrue(screen.contains("!playerExitRequested"))
        assertFalse(screen.contains("AutoSkipPolicy.target("))
    }

    @Test
    fun `all local viewer seek entry points use the countdown invalidation choke point`() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")

        assertTrue(screen.contains("fun seekLocalTo(positionMs: Long)"))
        assertTrue(screen.contains("fun userSeekLocalBy(deltaMs: Long)"))
        assertTrue(screen.contains("fun invalidateAutoSkipPending"))
        assertTrue(screen.contains("AutoSkipActionOwner"))
        assertTrue(screen.contains("isCurrentAutoSkipAction(owner, segment)"))
        val scrub = screen.substringAfter("PlayerChrome(").substringAfter("onSeek = {").substringBefore("onSeekBy = seekByFromChrome")
        val commit = scrub.indexOf("userSeekLocalTo(position)")
        assertTrue(commit > 0)
        for (guard in listOf("!playerExitRequested", "!sourceSwitchState.isSwitching",
            "sourceSwitchState.sessionKey == playbackSessionKey", "sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)",
            "engineHolder.get() === engine", "withCurrentSubtitleOwner")) {
            assertTrue(guard, scrub.indexOf(guard) in 0 until commit)
        }
        assertTrue(screen.contains("val seekByFromChrome: (Long) -> Unit = { showControls(); userSeekLocalBy(it) }"))
        assertTrue(screen.contains("onSeekBy = seekByFromChrome,"))
        assertTrue("the mouse wheel seeks through the same choke point", screen.contains("onWheelSeekBy = seekByFromChrome,"))
        assertTrue(screen.contains("onSeekCommit = { target ->"))
        assertTrue(screen.contains("userSeekLocalTo(target)"))
        assertTrue(screen.substringAfter("fun userSeekLocalTo(positionMs: Long)").substringBefore("fun userSetPlaying").contains("seekLocalTo(positionMs)"))
        assertTrue(screen.substringAfter("fun seekLocalTo(positionMs: Long)").substringBefore("engine.seekTo(positionMs)").contains("invalidateAutoSkipPending("))
        assertTrue(screen.substringAfter("fun userSeekLocalBy(deltaMs: Long)").substringBefore("engine.seekBy(deltaMs)").contains("invalidateAutoSkipPending("))
        val bridge = screen.substringAfter("timeline = { point, active, resume ->", "").substringBefore("})")
        assertTrue(bridge.substringAfter("progressTimeline.remote(point, active, resume)", "")
            .contains("handleCastTransport(active)"))
        val handback = screen.substringAfter("fun handleCastTransport(active: Boolean)", "")
            .substringBefore("playbackIntent.finishCast(")
        assertTrue(handback.contains("preparePlayerExit.get() == null || currentCastOwner != castOwner"))
        assertTrue(handback.contains("!playbackIntent.isBound(engine)"))
        val beforeReceipt = handback.substringBefore("castManager.takeHandback(castOwner)")
        assertTrue(beforeReceipt.contains("sourceSwitchState.sessionKey != playbackSessionKey"))
        assertTrue(beforeReceipt.contains("castReturnPending = !active && sourceSwitchState.isSwitching"))
        assertTrue(beforeReceipt.contains("if (castReturnPending ||"))
        val settled = screen.substringAfter("LaunchedEffect(castReturnPending, sourceSwitchState.isSwitching,", "")
            .substringBefore("val latestFailure")
        assertTrue(settled.contains("if (castReturnPending && !sourceSwitchState.isSwitching)"))
        assertTrue(settled.contains("handleCastTransport(current.isConnected && current.owner == castOwner)"))
        assertTrue(screen.contains("if (preparePlayerExit.compareAndSet(beforeExit, null))"))
        assertTrue(handback.contains("withCurrentSubtitleOwnerState { true }"))
        assertTrue(handback.substringAfter("progressTimeline.beginLocalResume(engine, engine.state.value)", "")
            .contains("seekLocalTo(handback.positionMs)"))
        assertTrue(screen.contains("SharedPreferences.OnSharedPreferenceChangeListener"))
        assertTrue(screen.contains("DisposableEffect(autoSkipPreferences, autoSkipIdentity, playbackSessionKey, engine)"))
        assertTrue(screen.contains("PlaybackBehaviorSettings.AUTO_SKIP_DELAY_SECONDS_KEY"))
    }

    @Test
    fun `skip pill exposes manual action and separate cancel semantics`() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")

        assertTrue(screen.contains("AutoSkipCountdownPolicy.complete(next, segment)"))
        assertTrue(screen.contains("AutoSkipCountdownPolicy.cancel(next, segment)"))
        assertTrue(screen.contains("onCancel = { segment -> cancelAutomaticSkip(segment, skipActionOwner) }"))
        assertTrue(screen.contains("countdownState.isSuppressed(active)"))
        assertTrue(screen.contains(".size(48.dp)"))
        val pill = screen.substringAfter("BoxScope.SkipButton(").substringBefore("\n}\n")
        assertTrue(pill.contains("val words = playerSkipWords(active.kind)"))
        assertTrue(pill.contains("playerCount(words.spoken, remainingSeconds)"))
        assertTrue(pill.contains("contentDescription = spokenLabel"))
        val cancel = pill.substringAfter("if (remainingSeconds != null) {")
        assertTrue(cancel.contains("val cancelLabel = stringResource(words.cancel)"))
        assertTrue(cancel.contains("onCancel(active)"))
        assertTrue(cancel.contains("contentDescription = cancelLabel"))
        assertTrue(cancel.contains(".size(48.dp)"))
        assertFalse(pill.contains("active.label"))
        assertTrue(screen.contains("selected = cancelActionSelected"))
        assertTrue(screen.contains("cancelFocused = skipPillFocusedCancel"))
        assertTrue(screen.contains("Key.DirectionLeft, Key.DirectionRight -> if (countdownPromptVisible)"))
        assertTrue(screen.contains("skipPillFocusedCancel = event.key == Key.DirectionRight"))
    }

    @Test fun correctionsCanUpdateAButtonButInterveningSeeksInvalidateTheHeldAction() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        val owner = screen.substringAfter("fun ownsSkipAction(").substringBefore("fun isCurrentAutoSkipAction(")
        assertTrue(owner.contains("skipSeekRevision == owner.seekRevision"))
        assertTrue(owner.contains("sourceSwitchState.sessionKey == owner.sessionKey"))
        assertTrue(owner.contains("originalPlaybackOwner?.isActive == true"))
        assertTrue(owner.contains("sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)"))
        for ((start, seek) in listOf(
            "fun seekLocalTo(" to "engine.seekTo(positionMs)",
            "fun userSeekLocalBy(" to "engine.seekBy(deltaMs)",
            "fun manualSkip(" to "engine.seekTo(target)",
            "if (stillCurrent)" to "expectedEngine.seekTo(decision.targetPositionMs)",
        )) {
            val startIndex = screen.indexOf(start)
            val revisionIndex = screen.indexOf("skipSeekRevision++", startIndex)
            assertTrue(start, startIndex >= 0 && revisionIndex in startIndex until screen.indexOf(seek, startIndex))
        }
        assertTrue(screen.contains("SkipSegments.manualTarget(latestSkipSegments"))
    }

    @Test fun onlyChangesToTheCurrentMarkersDelayRestartTheCountdown() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        val change = screen.substringAfter("DisposableEffect(autoSkipPreferences,")
            .substringBefore("autoSkipPreferences.registerOnSharedPreferenceChangeListener")
        assertTrue(change.contains("activeSkipSegment(latestSkipSegments, positionMs)"))
        assertTrue(change.contains("fun currentDelay(): Double = active?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds) ?: 0.0"))
        val previous = change.indexOf("val previousDelay = currentDelay()")
        assertTrue(previous in 0 until change.indexOf("autoSkipKinds = updated"))
        assertTrue(previous < change.indexOf("autoSkipDelaySeconds = PlaybackBehaviorSettings.autoSkipDelaySeconds"))
        val compare = change.indexOf("if (currentDelay() != previousDelay)")
        assertTrue(compare > change.indexOf("autoSkipKinds = updated"))
        assertTrue(compare > change.indexOf("autoSkipDelaySeconds = PlaybackBehaviorSettings.autoSkipDelaySeconds"))
        assertTrue(compare in 0 until change.indexOf("invalidateAutoSkipPending(positionMs)"))
    }

    @Test fun tvDismissalAndCountdownUseTheSameFullMarker() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        assertFalse(screen.contains("dismissedSkipStart"))
        assertTrue(screen.contains("key(playbackSessionKey, engine, skipSeekRevision, visibleSkip.kind)"))
        assertTrue(screen.contains("val visibleSkipDelay = visibleSkip?.automaticDelaySeconds(autoSkipDelaySeconds, autoSkipKinds)"))
        assertTrue(screen.contains("remember(playbackSessionKey, visibleSkip?.kind, skipSeekRevision, visibleSkipDelay)"))
        assertTrue(screen.contains("countdownState.isSuppressed(active)"))
        assertTrue(screen.contains("!autoSkipCountdown.isSuppressed(activeSkip)"))
    }

    private fun source(relativePath: String): String {
        val candidates = listOf(
            File(relativePath),
            File("app/$relativePath"),
            File("android/app/$relativePath"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}
