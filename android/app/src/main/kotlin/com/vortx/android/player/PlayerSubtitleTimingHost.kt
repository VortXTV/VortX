package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleTimingContext
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingEffect
import com.vortx.android.player.subtitles.SubtitleTimingEvent
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingRecord
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.SubtitleTimingSource
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.SubtitleTimingText
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

// The S1 host (design 6 S1, task K6): turns the timing machine's effects into player calls in order and the
// player's timing events into machine events. It never reads a selection's return value for timing; the
// verdict arrives on the player's event flow, tied to the request that mounted the subtitle. Pure: the player,
// the saved records and the owner checks are behind PlayerSubtitleTimingPort.

/** What the player of this load lets subtitle timing do, and the viewer's setting and the remote gate. */
internal data class SubtitleTimingCapabilities(
    val settingOn: Boolean,
    val communityGate: Boolean,
    val playerCanCheck: Boolean,
    /** A delay can move an embedded track (libmpv). */
    val embeddedDelay: Boolean,
    /** A delay can move an external subtitle (libmpv, the Media3 overlay). */
    val externalDelay: Boolean,
) {
    fun contextFor(kind: SubtitleKind?): SubtitleTimingContext = SubtitleTimingContext(
        settingOn = settingOn,
        communityGate = communityGate,
        playerCanCheck = playerCanCheck,
        delayAvailable = if (kind?.isExternal == true) externalDelay else embeddedDelay,
    )

    companion object {
        /** Nothing is known yet: no attempt, no community shift and no delay. */
        val UNKNOWN = SubtitleTimingCapabilities(
            settingOn = SubtitleTimingContract.AUTO_TIMING_DEFAULT,
            communityGate = false,
            playerCanCheck = false,
            embeddedDelay = false,
            externalDelay = false,
        )
    }
}

/** The player and storage calls the host makes. Every call is admitted by the screen for the current owner. */
internal interface PlayerSubtitleTimingPort {
    /** The current source, profile and account still own this playback. */
    fun admits(): Boolean = true

    /** Writes exactly zero and confirms it. */
    suspend fun resetDelay(): Boolean

    /** Writes [seconds] as the delay of the subtitle on screen. */
    fun applyDelay(seconds: Double): Boolean

    /** Mounts a prepared variant of [key] with no automatic attempt; [srt] is null when the app has none. */
    suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult

    /** Selects a variant of [key] already mounted in this load. */
    fun reselect(key: String, base: SubtitleMountBase): Boolean

    /**
     * Mounts the original file of [key] again with a new selection so the player runs a new attempt. [bind]
     * receives the new request before the player can report on it.
     */
    suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean

    /** Saves the viewer's hand timing for [key], or forgets it when [record] is null. */
    fun save(key: String, record: SubtitleTimingRecord?)
}

/** Forwards to the screen's current port, so the host can be created before the screen's player calls exist. */
internal class SubtitleTimingPortHolder : PlayerSubtitleTimingPort {
    @Volatile var current: PlayerSubtitleTimingPort? = null

    override fun admits(): Boolean = current?.admits() == true
    override suspend fun resetDelay(): Boolean = current?.resetDelay() == true
    override fun applyDelay(seconds: Double): Boolean = current?.applyDelay(seconds) == true
    override suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult =
        current?.mountPrepared(key, base, srt) ?: PlayerSubtitleMountResult.FAILED
    override fun reselect(key: String, base: SubtitleMountBase): Boolean = current?.reselect(key, base) == true
    override suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean =
        current?.remountRaw(key, bind) == true
    override fun save(key: String, record: SubtitleTimingRecord?) { current?.save(key, record) }
}

/** What the subtitle list, the Timing page and the notice draw. Immutable; the host publishes a new one. */
internal data class SubtitleTimingUi(
    val statusRows: List<SubtitleTimingText> = emptyList(),
    val rows: List<SubtitleTimingRow> = emptyList(),
    /** The viewer's own value, shown beside the step rows. */
    val handSeconds: Double = 0.0,
    val activeKey: String? = null,
    val externalActive: Boolean = false,
    /** Subtitles positively accepted in this load ("Fits this video"). */
    val fits: Set<String> = emptySet(),
    val notice: SubtitleTimingText? = null,
    /** Changes with every notice, so the same text shown twice is shown again. */
    val noticeSerial: Long = 0L,
) {
    fun isActive(key: String?): Boolean = key != null && key == activeKey

    /** The badge text for a list row, or empty: the only mark this wave shows (design S4). */
    fun fitsBadge(key: String?, badge: String): String = if (key != null && key in fits) badge else ""
}

internal class PlayerSubtitleTimingHost(
    private val session: SubtitleTimingSession,
    private val port: PlayerSubtitleTimingPort,
) {
    private val published = MutableStateFlow(SubtitleTimingUi())
    val ui: StateFlow<SubtitleTimingUi> = published.asStateFlow()

    private var capabilities = SubtitleTimingCapabilities.UNKNOWN
    private var kind: SubtitleKind? = null

    /** The live attempt and the request whose verdict answers it. */
    private var attempt: Pair<Int, PlayerSubtitleSelection>? = null

    /** The newest mount (its request, or a token for a track already on screen); an older one stops running. */
    private var mountToken: Any? = null

    /** The engine's corrected file of the subtitle on screen, kept for a step on top of it (rule 4). */
    private var corrected: Pair<String, ByteArray>? = null
    private val fits = linkedSetOf<String>()
    private var notice: SubtitleTimingText? = null
    private var noticeSerial = 0L

    /** What the player and the viewer allow now; takes effect from the next event. */
    fun updateCapabilities(next: SubtitleTimingCapabilities) {
        capabilities = next
        session.updateTimingContext(next.contextFor(kind))
        publish()
    }

    /** A new load: the community shift, the marks and any attempt of the old one are gone. */
    fun load(next: SubtitleTimingCapabilities = capabilities) {
        forgetSubtitle()
        fits.clear()
        session.timing(SubtitleTimingEvent.Load) { port.admits() }
        updateCapabilities(next)
    }

    /**
     * A subtitle was picked or chosen automatically. [raw] mounts its original file with [request]; the machine
     * decides whether it runs, what is reset first and whether an attempt follows. A null [request] means the
     * track is already on screen ([raw] does nothing): an attempt then mounts the file again to run.
     */
    suspend fun mount(
        key: String,
        kind: SubtitleKind,
        eligible: Boolean,
        record: SubtitleTimingRecord?,
        request: PlayerSubtitleSelection?,
        admit: () -> Boolean = { true },
        raw: suspend () -> Unit,
    ) {
        this.kind = kind
        session.updateTimingContext(capabilities.contextFor(kind))
        if (corrected?.first != key) corrected = null
        val effects = session.timing(SubtitleTimingEvent.Mount(key, kind, eligible, record)) { admit() && port.admits() }
        val token = request ?: Any()
        mountToken = token
        // Bound before the raw mount runs: the player may report on the request before the mount returns.
        attempt = effects.filterIsInstance<SubtitleTimingEffect.StartAttempt>().lastOrNull()
            ?.let { start -> request?.let { start.attempt to it } }
        perform(effects, raw, token, bound = attempt != null)
    }

    /**
     * The raw mount of [request] ended with [result]. When nothing of that subtitle reached the screen its
     * timing state goes with it, so the page never says "Checking timing..." for a subtitle that is not shown.
     */
    fun mountEnded(request: PlayerSubtitleSelection, result: PlayerExternalSubtitleSelectionResult?) {
        if (mountToken !== request) return
        when (result) {
            PlayerExternalSubtitleSelectionResult.ALIGNED, PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT,
            PlayerExternalSubtitleSelectionResult.SUPERSEDED, PlayerExternalSubtitleSelectionResult.NEEDS_STOP -> return
            PlayerExternalSubtitleSelectionResult.LIMIT -> show(SubtitleTimingText(SubtitleTimingNotice.N_SUB_LIMIT))
            PlayerExternalSubtitleSelectionResult.FAILED, null -> Unit
        }
        subtitleOff()
    }

    /** The player's mounted and verdict events. Only the verdict of the live attempt's own request counts. */
    suspend fun onPlayerEvent(event: PlayerSubtitleTimingEvent) {
        if (event !is PlayerSubtitleTimingEvent.Verdict) return
        val (number, request) = attempt ?: return
        if (event.request !== request) return
        attempt = null
        val key = session.timingSubtitleKey
        val verdict = event.verdict
        if (key != null && verdict is SubtitleTimingVerdict.Corrected) corrected = key to verdict.correctedSrt
        val effects = session.timing(SubtitleTimingEvent.Verdict(number, verdict.result)) { port.admits() }
        if (key != null && acceptedByReference(session.timingState)) fits += key
        perform(effects)
    }

    suspend fun step(deltaSeconds: Double) = event(SubtitleTimingEvent.Step(deltaSeconds))

    /** A Timing page row. The line, ear and frame rate tools are not on this surface yet. */
    suspend fun pick(row: SubtitleTimingRow) {
        when (row) {
            SubtitleTimingRow.R_BACK_AUTO, SubtitleTimingRow.R_REMOVE_HAND -> event(SubtitleTimingEvent.BackToAutomatic)
            SubtitleTimingRow.R_USE_ORIGINAL -> event(SubtitleTimingEvent.UseOriginal)
            SubtitleTimingRow.R_STEP_EARLIER_COARSE -> step(-SubtitleTimingContract.HAND_STEP_COARSE_S)
            SubtitleTimingRow.R_STEP_LATER_COARSE -> step(SubtitleTimingContract.HAND_STEP_COARSE_S)
            SubtitleTimingRow.R_STEP_EARLIER_FINE -> step(-SubtitleTimingContract.HAND_STEP_FINE_S)
            SubtitleTimingRow.R_STEP_LATER_FINE -> step(SubtitleTimingContract.HAND_STEP_FINE_S)
            SubtitleTimingRow.R_LINE, SubtitleTimingRow.R_TAP, SubtitleTimingRow.R_RATIO -> Unit
        }
    }

    /** The community shift for this load. The machine holds it until a state that allows it (rule 3). */
    suspend fun communityShift(ms: Long) = event(SubtitleTimingEvent.CommunityShift(ms))

    fun subtitleOff() {
        forgetSubtitle()
        session.timing(SubtitleTimingEvent.SubtitleOff) { port.admits() }
        session.updateTimingContext(capabilities.contextFor(null))
        publish()
    }

    private fun forgetSubtitle() {
        kind = null
        attempt = null
        mountToken = null
        corrected = null
    }

    private suspend fun event(event: SubtitleTimingEvent) = perform(session.timing(event) { port.admits() })

    /**
     * Runs [effects] in order. [raw] is the mount's own raw file, [token] stops an older mount that a newer one
     * replaced while it waited, and [bound] says the mount's request already carries the attempt.
     */
    private suspend fun perform(
        effects: List<SubtitleTimingEffect>,
        raw: (suspend () -> Unit)? = null,
        token: Any? = null,
        bound: Boolean = false,
    ) {
        var pending = effects
        var rawDone = false
        while (pending.isNotEmpty()) {
            if (token != null && mountToken !== token) break
            val effect = pending.first()
            pending = pending.drop(1)
            when (effect) {
                // In a mount the attempt bound above is the new one; elsewhere the live attempt is dropped.
                SubtitleTimingEffect.CancelAttempt -> if (raw == null) attempt = null
                SubtitleTimingEffect.ResetDelay -> if (!port.resetDelay()) {
                    // The attempt never runs; the machine says what is mounted instead (rule 1b).
                    val instead = session.timing(SubtitleTimingEvent.DelayResetFailed) { port.admits() }
                    if (instead.isNotEmpty()) {
                        attempt = null
                        pending = instead
                    }
                }
                is SubtitleTimingEffect.ApplyDelay -> port.applyDelay(effect.ms / MS_PER_SECOND)
                is SubtitleTimingEffect.MountRaw -> if (raw != null && !rawDone) {
                    rawDone = true
                    raw()
                }
                is SubtitleTimingEffect.MountPrepared -> if (mountPrepared(effect, if (rawDone) null else raw)) rawDone = true
                is SubtitleTimingEffect.Reselect -> reselect(effect, attemptFollows = pending.any { it is SubtitleTimingEffect.StartAttempt })
                is SubtitleTimingEffect.StartAttempt -> if (!rawDone || !bound) pending = startAttempt(effect) + pending
                is SubtitleTimingEffect.ShowNotice -> show(effect.text)
                is SubtitleTimingEffect.Save -> port.save(effect.subtitleKey, effect.record)
                is SubtitleTimingEffect.Forget -> port.save(effect.subtitleKey, null)
                // Android never posts a hand delay to the community pool (its context never asks).
                is SubtitleTimingEffect.PostCommunity -> Unit
            }
        }
        publish()
    }

    /**
     * An attempt with no mount of its own before it (back to automatic, or a track already on screen) mounts the
     * original file again with a new request. A player that cannot do that answers as one that cannot check.
     */
    private suspend fun startAttempt(effect: SubtitleTimingEffect.StartAttempt): List<SubtitleTimingEffect> {
        if (port.remountRaw(effect.subtitleKey) { request -> attempt = effect.attempt to request }) return emptyList()
        attempt = null
        val cannot = SubtitleTimingEvent.Verdict(effect.attempt, SubtitleTimingEvent.VerdictResult.PlayerCannot)
        return session.timing(cannot) { port.admits() }
    }

    /**
     * Selects a variant this load already mounted. A player that keeps no variants (the Media3 overlay) mounts
     * the original file again instead, before any delay that follows is written; an attempt that follows does
     * that itself.
     */
    private suspend fun reselect(effect: SubtitleTimingEffect.Reselect, attemptFollows: Boolean) {
        if (port.reselect(effect.subtitleKey, effect.base)) return
        if (effect.base == SubtitleMountBase.Original && !attemptFollows) port.remountRaw(effect.subtitleKey) {}
    }

    /**
     * Mounts a prepared variant; true when the raw mount ran in its place. With no file for it (a frame rate
     * base before the ratio tool exists) the original file is mounted so the subtitle is still on screen.
     */
    private suspend fun mountPrepared(effect: SubtitleTimingEffect.MountPrepared, raw: (suspend () -> Unit)?): Boolean {
        val srt = corrected?.takeIf { it.first == effect.subtitleKey && effect.base == SubtitleMountBase.EngineCorrected }?.second
        when (port.mountPrepared(effect.subtitleKey, effect.base, srt)) {
            PlayerSubtitleMountResult.MOUNTED, PlayerSubtitleMountResult.RESELECTED, PlayerSubtitleMountResult.SUPERSEDED -> Unit
            PlayerSubtitleMountResult.FULL -> show(SubtitleTimingText(SubtitleTimingNotice.N_SUB_LIMIT))
            PlayerSubtitleMountResult.FAILED -> if (raw != null) {
                raw()
                return true
            }
        }
        return false
    }

    private fun show(text: SubtitleTimingText) {
        notice = text
        noticeSerial += 1
    }

    private fun publish() {
        val externalActive = kind?.isExternal == true
        val delayAvailable = capabilities.contextFor(kind).delayAvailable
        val state = session.timingState
        published.value = SubtitleTimingUi(
            statusRows = session.timingStatusRows(delayAvailable, externalActive),
            // No subtitle, nothing to time: the page shows the status line only.
            rows = if (session.timingSubtitleKey == null) emptyList() else
                session.timingRows(capabilities.settingOn, delayAvailable, externalActive).filter { it in SURFACE_ROWS },
            handSeconds = (state as? SubtitleTimingState.Hand)?.handSeconds ?: 0.0,
            activeKey = session.timingSubtitleKey,
            externalActive = externalActive,
            fits = fits.toSet(),
            notice = notice,
            noticeSerial = noticeSerial,
        )
    }

    companion object {
        private const val MS_PER_SECOND = 1_000.0

        /** The rows this surface runs. The line, ear and frame rate tools join in task K7. */
        val SURFACE_ROWS: Set<SubtitleTimingRow> = setOf(
            SubtitleTimingRow.R_BACK_AUTO,
            SubtitleTimingRow.R_REMOVE_HAND,
            SubtitleTimingRow.R_USE_ORIGINAL,
            SubtitleTimingRow.R_STEP_EARLIER_COARSE,
            SubtitleTimingRow.R_STEP_LATER_COARSE,
            SubtitleTimingRow.R_STEP_EARLIER_FINE,
            SubtitleTimingRow.R_STEP_LATER_FINE,
        )

        /** Positively accepted by the subtitle's own attempt: the "Fits this video" mark (design S4). */
        private fun acceptedByReference(state: SubtitleTimingState): Boolean = when (state) {
            is SubtitleTimingState.Corrected -> state.source == SubtitleTimingSource.REFERENCE
            is SubtitleTimingState.CorrectedRate -> true
            is SubtitleTimingState.Original, SubtitleTimingState.Checking, is SubtitleTimingState.Hand,
            SubtitleTimingState.NoFit -> false
        }
    }
}
