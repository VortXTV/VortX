package com.vortx.android.player

/** Reasons playback must remain paused independently of the viewer's PLAY/PAUSE choice. */
internal enum class PlaybackBlocker {
    BACKGROUND,
    CAST,
    AUDIO_FOCUS,
    STILL_WATCHING,
    WATCH_PARTY,
    SYSTEM,
    DISPLAY_CHANGE,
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
    val viewerIntentRevision: Long = 0L,
) {
    val shouldPlay: Boolean get() = userWantsPlay && blockers.isEmpty() && !sourceTerminal

    // The screen can still be black when Pause arrives. The panel hold is not a viewer pause.
    fun playOnToggle(currentlyPaused: Boolean): Boolean =
        if (PlaybackBlocker.DISPLAY_CHANGE in blockers) !userWantsPlay else currentlyPaused || !shouldPlay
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
    private var localIntent = Any()
    private var engine: PlayerEngine? = null
    private var displayChange: TvDisplaySwitch? = null

    @Synchronized
    fun bind(replacement: PlayerEngine) {
        if (engine !== replacement) clearDisplayChange()
        engine = replacement
        apply()
    }

    @Synchronized
    fun unbind(retired: PlayerEngine) {
        if (engine !== retired) return
        engine = null
        clearDisplayChange()
    }

    @Synchronized
    fun beginDisplayChange(owner: TvDisplaySwitch, candidate: PlayerEngine) {
        if (engine !== candidate || displayChange != null || state.sourceTerminal) return
        if (state.shouldPlay && candidate.state.value.isPaused) return
        displayChange = owner
        setBlocked(PlaybackBlocker.DISPLAY_CHANGE, true)
    }

    @Synchronized
    fun endDisplayChange(owner: TvDisplaySwitch, resume: Boolean) {
        if (displayChange !== owner) return
        clearDisplayChange()
        if (resume && state.shouldPlay) apply()
    }

    // Detach without issuing a PLAY while retiring an engine or cancelling a mode change.
    private fun clearDisplayChange() {
        if (displayChange == null) return
        displayChange = null
        state = blocking(PlaybackBlocker.DISPLAY_CHANGE, false)
    }

    @Synchronized
    fun isBound(candidate: PlayerEngine): Boolean = engine === candidate

    /** Only the initial load may attach an empty slot. A late route or load callback cannot reclaim it. */
    @Synchronized
    fun applyLifecycle(candidate: PlayerEngine, background: Boolean, initial: Boolean): Boolean {
        if (engine !== candidate && (engine != null || !initial)) return false
        state = blocking(PlaybackBlocker.BACKGROUND, background)
        bind(candidate)
        return engine === candidate
    }

    @Synchronized
    fun reapplyIfBound(candidate: PlayerEngine, pauseOnly: Boolean = false): Boolean {
        if (engine !== candidate) return false
        if (!pauseOnly || !state.shouldPlay) apply()
        return engine === candidate
    }

    @Synchronized
    fun userPlay() = requestPlayback(true)

    @Synchronized
    fun userPause() = requestPlayback(false)

    @Synchronized
    fun userToggle(currentlyPaused: Boolean) = requestPlayback(state.playOnToggle(currentlyPaused))

    private fun requestPlayback(play: Boolean) {
        // Even a repeated PAUSE may supersede a receiver PLAY while the local engine is blocked.
        localIntent = Any()
        update(state.copy(userWantsPlay = play))
    }

    @Synchronized
    fun localIntentToken(): Any = localIntent

    /** Adopt the receiver decision and remove CAST in one step, without briefly playing on a pause. */
    @Synchronized
    fun finishCast(candidate: PlayerEngine, localIntentAtLoad: Any?, receiverWantsPlay: Boolean) {
        if (engine !== candidate || PlaybackBlocker.CAST !in state.blockers) return
        val local = blocking(PlaybackBlocker.CAST, false)
        update(if (localIntentAtLoad === localIntent) local.copy(userWantsPlay = receiverWantsPlay) else local)
    }

    @Synchronized
    fun setBlocked(blocker: PlaybackBlocker, blocked: Boolean) = update(blocking(blocker, blocked))

    private fun blocking(blocker: PlaybackBlocker, blocked: Boolean): PlaybackIntentState =
        state.copy(blockers = if (blocked) state.blockers + blocker else state.blockers - blocker)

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

    /** A local play followed by another pause retires an external seek. Focus and background changes do not. */
    @Synchronized
    fun ownsPause(candidate: PlayerEngine, paused: PlaybackIntentState): Boolean =
        engine === candidate && !paused.userWantsPlay && !state.sourceTerminal &&
            !state.userWantsPlay && paused.viewerIntentRevision == state.viewerIntentRevision

    private fun update(next: PlaybackIntentState) {
        if (next == state) return
        state = if (next.userWantsPlay == state.userWantsPlay) next
            else next.copy(viewerIntentRevision = state.viewerIntentRevision + 1L)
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
    fun reconcile(initial: Boolean) = reconcileEngineLifecycle(
        engine, lifecycleStarted(), pausePlaybackInBackground(), playbackIntent, refreshAudioRoute, initial,
    )
    if (!mayStart() || !reconcile(initial = true)) return false
    if (!mayStart() || !playbackIntent.isBound(engine)) return false
    engine.load(playable)
    // Async/non-cancellable construction can cross START/STOP. The post-load sample is authoritative.
    return mayStart() && reconcile(initial = false)
}

private fun reconcileEngineLifecycle(
    engine: PlayerEngine,
    lifecycleStarted: Boolean,
    pausePlaybackInBackground: Boolean,
    playbackIntent: PlaybackIntentController,
    refreshAudioRoute: () -> Unit,
    initial: Boolean,
): Boolean {
    val blockForBackground = !lifecycleStarted && pausePlaybackInBackground
    if (!playbackIntent.applyLifecycle(engine, blockForBackground, initial)) return false
    if (lifecycleStarted) {
        refreshAudioRoute()
        if (!playbackIntent.isBound(engine)) return false
        engine.onEnterForeground()
    } else {
        engine.onEnterBackground()
    }
    return playbackIntent.reapplyIfBound(engine)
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
    val reconciled = reconcileEngineLifecycle(
        engine = engine,
        lifecycleStarted = lifecycleStarted(),
        pausePlaybackInBackground = pausePlaybackInBackground(),
        playbackIntent = playbackIntent,
        refreshAudioRoute = refreshAudioRoute,
        initial = false,
    )
    if (reconciled && mayStart() && playbackIntent.isBound(engine)) publish(engine)
}
