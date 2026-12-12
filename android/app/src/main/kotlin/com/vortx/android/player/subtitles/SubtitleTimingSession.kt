package com.vortx.android.player.subtitles

/**
 * One source-session's constant subtitle offset, not speech/FPS/drift alignment. The host owns current
 * source/profile/account admission and live engine support. This policy has no Android classes or IO.
 *
 * The session is the one arbiter and attempt fence for subtitle timing. [timing] delegates the subtitle-aware
 * state to [SubtitleTimingMachine] (design 5.2 to 5.4) under the same lock and retirement as the one-offset
 * calls below, which stay for the current host until it moves to [timing].
 */
internal class SubtitleTimingSession(
    savedManualSeconds: Double?,
    timingContext: SubtitleTimingContext = SubtitleTimingContext.UNKNOWN_PLAYER,
) {
    private val machine = SubtitleTimingMachine(context = timingContext)
    private val initial = SubtitleAutoResync.resolve(savedManualSeconds, null, false)
    private var seeded = initial.seeded
    private var offsetSource = initial.source
    private var retired = false
    private var alignment: Any? = null

    /** A pending cue correction fences late community-only writes, including a same-value write. */
    @Synchronized fun beginAlignment(): Any? {
        if (retired) return null
        return Any().also { alignment = it }
    }

    /** Reset ONLY an applied community offset, before capturing the native reference capability. */
    fun prepareAlignment(attempt: Any, admit: ((() -> Boolean) -> Boolean), applyZero: () -> Boolean): Boolean = admit {
        synchronized(this) {
            if (retired || alignment !== attempt) return@synchronized false
            if (offsetSource != SubtitleAutoResync.OffsetSource.COMMUNITY) return@synchronized true
            if (!applyZero()) return@synchronized false
            offsetSource = SubtitleAutoResync.OffsetSource.NONE
            seeded = false
            true
        }
    }

    /** A stale completion cannot release a newer pending choice or seed its timing state. */
    @Synchronized fun finishAlignment(attempt: Any, aligned: Boolean): Boolean {
        if (retired || alignment !== attempt) return false
        alignment = null
        if (aligned) seeded = true
        return true
    }

    @Synchronized fun retire() { retired = true }

    /** The subtitle timing state of this playback, read under the session lock. */
    val timingState: SubtitleTimingState @Synchronized get() = machine.state

    /** Status line text for the Timing page, filled from [template] (the contract text by default). */
    @Synchronized fun timingStatusText(template: (SubtitleTimingCopy) -> String = { it.template }): String =
        machine.statusText(template)

    /** The subtitle the timing state belongs to, or null when none is selected. */
    val timingSubtitleKey: String? @Synchronized get() = machine.subtitleKey

    /** The status rows of the Timing page (ST_FIXED and its hint for a track that cannot be delayed). */
    @Synchronized fun timingStatusRows(delayAvailable: Boolean, externalActive: Boolean): List<SubtitleTimingText> =
        machine.statusRows(delayAvailable, externalActive)

    /** The Timing page rows after the status line, in order. */
    @Synchronized fun timingRows(settingOn: Boolean, delayAvailable: Boolean, externalActive: Boolean): List<SubtitleTimingRow> =
        machine.rows(settingOn, delayAvailable, externalActive)

    /** True only for the attempt whose verdict may still change the state; a retired session has none. */
    @Synchronized fun isLiveTimingAttempt(attempt: Int): Boolean = !retired && machine.liveAttempt == attempt

    /** What the player and settings allow now; takes effect from the next event. */
    @Synchronized fun updateTimingContext(context: SubtitleTimingContext) { machine.context = context }

    /**
     * Applies one timing event and returns the effects the host runs in order. A retired session, or one the
     * host no longer admits for the current source, profile and account, changes nothing and runs nothing.
     */
    @Synchronized fun timing(event: SubtitleTimingEvent, admit: () -> Boolean = { true }): List<SubtitleTimingEffect> {
        if (retired || !admit()) return emptyList()
        return machine.apply(event)
    }

    /** The timing state before a viewer change, so a change the player cannot show is undone whole. */
    @Synchronized fun timingSnapshot(): SubtitleTimingMachine.Snapshot = machine.snapshot()

    /** Undoes the one timing event applied since [snapshot]; false when a later event or retirement moved on. */
    @Synchronized fun restoreTiming(snapshot: SubtitleTimingMachine.Snapshot): Boolean = !retired && machine.restore(snapshot)

    /** At most one community application per source scope; a saved/manual decision always wins. */
    fun applyCommunity(
        poolOffsetMs: Int?,
        delaySupported: Boolean,
        admit: ((() -> Boolean) -> Boolean),
        apply: (Double) -> Unit,
    ): Boolean = applyCommunityAccepted(poolOffsetMs, delaySupported, admit) { seconds ->
        apply(seconds)
        true
    }

    /** Seed only when the actual original-source native operation was admitted. */
    fun applyCommunityAccepted(
        poolOffsetMs: Int?,
        delaySupported: Boolean,
        admit: ((() -> Boolean) -> Boolean),
        apply: (Double) -> Boolean,
    ): Boolean {
        if (!delaySupported) return false // Nothing the player draws can be delayed now (Media3 with no overlay).
        return admit {
            synchronized(this) {
                if (retired || seeded || alignment != null) return@synchronized false
                val resolved = SubtitleAutoResync.resolve(null, poolOffsetMs, alreadySeeded = false)
                if (resolved.source != SubtitleAutoResync.OffsetSource.COMMUNITY) return@synchronized false
                if (!apply(resolved.seconds)) return@synchronized false
                seeded = true
                offsetSource = resolved.source
                true
            }
        }
    }

    /** Zero reset seeds immediately, even though the existing durable memory deliberately forgets zero. */
    fun applyManual(
        seconds: Double,
        delaySupported: Boolean,
        admit: ((() -> Boolean) -> Boolean),
        apply: (Double) -> Unit,
    ): Boolean = applyManualAccepted(seconds, delaySupported, admit) { resolved ->
        apply(resolved)
        true
    }

    /** A rejected final native write must not consume a manual/community seeding opportunity. */
    fun applyManualAccepted(
        seconds: Double,
        delaySupported: Boolean,
        admit: ((() -> Boolean) -> Boolean),
        apply: (Double) -> Boolean,
    ): Boolean {
        if (!delaySupported || !SubtitleAutoResync.captureIsValid(seconds)) return false
        return admit {
            synchronized(this) {
                if (retired) return@synchronized false
                val resolved = SubtitleAutoResync.resolve(seconds, null, alreadySeeded = false)
                if (!apply(resolved.seconds)) return@synchronized false
                alignment = null
                seeded = true
                offsetSource = resolved.source
                true
            }
        }
    }
}

/** Immutable identity used by both the actual pool request and the completion applying its offset. */
internal data class SubtitlePoolPlaybackQuery(val contentKey: String, val fingerprint: String)

internal fun subtitlePoolPlaybackQuery(
    contentKey: String?,
    durationMs: Long,
    releaseName: String?,
): SubtitlePoolPlaybackQuery? {
    if (contentKey.isNullOrBlank() || durationMs <= 0L) return null
    return SubtitlePoolPlaybackQuery(contentKey, SubtitleReleaseFingerprint.releaseFingerprint(
        durationSecs = durationMs / 1000.0, releaseName = releaseName))
}
