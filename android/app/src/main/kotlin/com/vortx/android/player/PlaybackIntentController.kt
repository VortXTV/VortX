package com.vortx.android.player

/** Reasons playback must remain paused independently of the viewer's PLAY/PAUSE choice. */
internal enum class PlaybackBlocker {
    BACKGROUND,
    CAST,
    AUDIO_FOCUS,
    STILL_WATCHING,
    WATCH_PARTY,
    SYSTEM,
}

/** Session-owned audio-focus authority. Stale callbacks cannot mutate a successor request. */
internal class AudioFocusIntentAuthority(
    private val playbackIntent: PlaybackIntentController,
) {
    private var generation = 0L

    @Synchronized
    fun beginRequest(): Long {
        generation += 1L
        playbackIntent.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
        return generation
    }

    @Synchronized
    fun onGrantedOrGained(requestGeneration: Long) {
        if (requestGeneration == generation) {
            playbackIntent.setBlocked(PlaybackBlocker.AUDIO_FOCUS, false)
        }
    }

    @Synchronized
    fun onDeniedDelayedOrLost(requestGeneration: Long) {
        if (requestGeneration == generation) {
            playbackIntent.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
        }
    }

    @Synchronized
    fun abandon(requestGeneration: Long) {
        if (requestGeneration == generation) {
            playbackIntent.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
            generation += 1L
        }
    }
}

internal data class PlaybackIntentState(
    val userWantsPlay: Boolean = true,
    val blockers: Set<PlaybackBlocker> = emptySet(),
    val sourceTerminal: Boolean = false,
) {
    val shouldPlay: Boolean get() = userWantsPlay && blockers.isEmpty() && !sourceTerminal
}

/**
 * Single owner of transport intent for one player session. Resource lifecycle remains on
 * [PlayerEngine.onEnterBackground]/[PlayerEngine.onEnterForeground]; this class decides only whether
 * the currently bound engine is allowed to play.
 */
internal class PlaybackIntentController(
    initialState: PlaybackIntentState = PlaybackIntentState(),
) {
    private var state = initialState
    private var engine: PlayerEngine? = null

    @Synchronized
    fun bind(replacement: PlayerEngine) {
        engine = replacement
        apply()
    }

    @Synchronized
    fun userPlay() = update(state.copy(userWantsPlay = true))

    @Synchronized
    fun userPause() = update(state.copy(userWantsPlay = false))

    @Synchronized
    fun userToggle(currentlyPaused: Boolean) = update(state.copy(userWantsPlay = currentlyPaused))

    @Synchronized
    fun setBlocked(blocker: PlaybackBlocker, blocked: Boolean) {
        val next = if (blocked) state.blockers + blocker else state.blockers - blocker
        update(state.copy(blockers = next))
    }

    @Synchronized
    fun setSourceTerminal(terminal: Boolean) = update(state.copy(sourceTerminal = terminal))

    /**
     * Admit an already-accepted replacement source without changing the viewer's play/pause decision.
     *
     * A source failure makes the outgoing source terminal, but a successful retry or manual source pick
     * is a new transport opportunity. Clearing only that terminal verdict here deliberately preserves a
     * manual pause (and every independent lifecycle/focus blocker), so replacing a paused source cannot
     * unexpectedly start it.
     */
    @Synchronized
    fun beginReplacementSource(followingHost: Boolean = false) =
        update(state.copy(sourceTerminal = false, userWantsPlay = !followingHost && state.userWantsPlay))

    @Synchronized
    fun snapshot(): PlaybackIntentState = state

    private fun update(next: PlaybackIntentState) {
        if (next == state) return
        state = next
        apply()
    }

    private fun apply() {
        engine?.let { if (state.shouldPlay) it.play() else it.pause() }
    }
}

/** Orders lifecycle and route reconciliation around a newly constructed async engine. */
internal fun prepareAndLoadEngine(
    engine: PlayerEngine,
    playable: com.vortx.android.model.Playable,
    lifecycleStarted: () -> Boolean,
    pausePlaybackInBackground: () -> Boolean,
    playbackIntent: PlaybackIntentController,
    mayStart: () -> Boolean = { true },
    refreshAudioRoute: () -> Unit = {},
): Boolean {
    if (!mayStart()) return false
    reconcileEngineLifecycle(
        engine,
        lifecycleStarted(),
        pausePlaybackInBackground(),
        playbackIntent,
        refreshAudioRoute,
    )
    if (!mayStart()) return false
    engine.load(playable)
    // Async/non-cancellable construction can cross START/STOP. The post-load sample is authoritative.
    if (!mayStart()) return false
    reconcileEngineLifecycle(
        engine,
        lifecycleStarted(),
        pausePlaybackInBackground(),
        playbackIntent,
        refreshAudioRoute,
    )
    return true
}

internal fun reconcileEngineLifecycle(
    engine: PlayerEngine,
    lifecycleStarted: Boolean,
    pausePlaybackInBackground: Boolean,
    playbackIntent: PlaybackIntentController,
    refreshAudioRoute: () -> Unit = {},
) {
    val blockForBackground = !lifecycleStarted && pausePlaybackInBackground
    playbackIntent.setBlocked(PlaybackBlocker.BACKGROUND, blockForBackground)
    playbackIntent.bind(engine)
    if (lifecycleStarted) {
        refreshAudioRoute()
        engine.onEnterForeground()
    } else {
        engine.onEnterBackground()
    }
    playbackIntent.bind(engine)
}

/**
 * Final publication gate for an asynchronously prepared engine. The caller invokes this on main;
 * lifecycle is sampled only after [beforePublication] returns, so a STOP during construction wins.
 */
internal suspend fun reconcileAndPublishEngine(
    engine: PlayerEngine,
    lifecycleStarted: () -> Boolean,
    pausePlaybackInBackground: () -> Boolean,
    playbackIntent: PlaybackIntentController,
    refreshAudioRoute: () -> Unit = {},
    beforePublication: suspend () -> Unit = {},
    mayStart: () -> Boolean = { true },
    publish: (PlayerEngine) -> Unit,
) {
    beforePublication()
    if (!mayStart()) return
    reconcileEngineLifecycle(
        engine = engine,
        lifecycleStarted = lifecycleStarted(),
        pausePlaybackInBackground = pausePlaybackInBackground(),
        playbackIntent = playbackIntent,
        refreshAudioRoute = refreshAudioRoute,
    )
    if (mayStart()) publish(engine)
}
