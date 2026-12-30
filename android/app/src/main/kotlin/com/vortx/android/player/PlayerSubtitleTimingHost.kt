package com.vortx.android.player

import com.vortx.android.player.subtitles.ReferenceOutcome
import com.vortx.android.player.subtitles.SubtitleCandidateFallback
import com.vortx.android.player.subtitles.SubtitleEarTool
import com.vortx.android.player.subtitles.SubtitleFrameRatio
import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleLineIndex
import com.vortx.android.player.subtitles.SubtitleLineSearch
import com.vortx.android.player.subtitles.SubtitleLineTool
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleTimingBaseKind
import com.vortx.android.player.subtitles.SubtitleTimingContext
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingEffect
import com.vortx.android.player.subtitles.SubtitleTimingEvent
import com.vortx.android.player.subtitles.SubtitleTimingMachine
import com.vortx.android.player.subtitles.SubtitleTimingMath
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingOriginalReason
import com.vortx.android.player.subtitles.SubtitleTimingRecord
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.SubtitleTimingSource
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.SubtitleTimingText
import com.vortx.android.player.subtitles.TimedCue
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext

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
    /** A community shift needs the viewer's setting and the remote gate (design 5.9); either off stops it. */
    val communityShiftAllowed: Boolean get() = settingOn && communityGate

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

    /**
     * The lines of [key]'s original file with their text, from the bytes the app already holds (the line tool
     * and the frame rate fix, design S2 and S3). Called off the main thread only; null when the app has none.
     */
    suspend fun originalCues(key: String): List<TimedCue>? = null

    /** The lines of a prepared SRT file (the engine's corrected file). Called off the main thread only. */
    suspend fun parsedCues(srt: ByteArray): List<TimedCue>? = null

    // The candidate check (design S4) only reads: none of these mounts, selects, delays, saves or posts.

    /** The language [key]'s source names for it, or null when unknown. */
    fun subtitleLanguage(key: String): String? = null

    /** The reference timings this load kept from its last read, or null (a player that reads none). */
    fun candidateReference(): SubtitleReferenceSnapshot? = null

    /** The other subtitles of this load and how to fetch each one's bytes without mounting it. */
    fun candidateSources(failedKey: String): SubtitleCandidateFallback.Sources? = null

    /** Scores [srt] against [reference] on the engine's serial lane. */
    suspend fun alignCandidate(srt: ByteArray, reference: SubtitleReferenceSnapshot): ReferenceOutcome =
        ReferenceOutcome.EngineUnavailable

    /** One line for the local diagnostic log; never carries a subtitle's name, address or text. */
    fun diagnostic(line: String) = Unit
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
    override suspend fun originalCues(key: String): List<TimedCue>? = current?.originalCues(key)
    override suspend fun parsedCues(srt: ByteArray): List<TimedCue>? = current?.parsedCues(srt)
    override fun subtitleLanguage(key: String): String? = current?.subtitleLanguage(key)
    override fun candidateReference(): SubtitleReferenceSnapshot? = current?.candidateReference()
    override fun candidateSources(failedKey: String): SubtitleCandidateFallback.Sources? = current?.candidateSources(failedKey)
    override suspend fun alignCandidate(srt: ByteArray, reference: SubtitleReferenceSnapshot): ReferenceOutcome =
        current?.alignCandidate(srt, reference) ?: ReferenceOutcome.EngineUnavailable
    override fun diagnostic(line: String) { current?.diagnostic(line) }
}

/** The line picker as the sheet draws it: waiting for a pause, or the lines around the paused position. */
internal data class SubtitleLinePickerUi(
    val waiting: Boolean,
    val lines: List<Line> = emptyList(),
    /** The line to focus: the one nearest to the pause less the reaction allowance. */
    val focusIndex: Int? = null,
) {
    data class Line(val index: Int, val shownStartMs: Long, val text: String)

    /**
     * The rows the sheet draws for [query]: the lines that hold its words (SubtitleLineSearch), and the one to mark
     * and focus, [selected] (the viewer's own line) while it is listed, else the match nearest to it.
     */
    fun rows(query: String, selected: Int?): SubtitleLinePickerRows {
        val listing = SubtitleLineSearch.filter(lines.map { SubtitleLineSearch.Line(it.index, it.text) }, query, selected)
        val kept = listing.lines.toHashSet()
        val shown = lines.filter { it.index in kept }
        return SubtitleLinePickerRows(
            shown = shown,
            focus = listing.focus,
            focusPosition = shown.indexOfFirst { it.index == listing.focus }.coerceAtLeast(0),
            findsNothing = !waiting && SubtitleLineSearch.searches(query) && shown.isEmpty(),
        )
    }
}

/** What the line picker sheet draws: the listed rows, the line it marks, that row's place, and a no match line. */
internal data class SubtitleLinePickerRows(
    val shown: List<SubtitleLinePickerUi.Line>,
    /** The marked line's index in the file, or null when nothing is listed. */
    val focus: Int?,
    /** The marked row's place in [shown]; the first row when no row holds it. */
    val focusPosition: Int,
    /** A search that lists nothing: the sheet says "No lines match your search". */
    val findsNothing: Boolean,
)

/** The ear bar: its form, what is marked so far, and whether it asks which came first. */
internal data class SubtitleEarBarUi(
    val form: SubtitleEarTool.Form,
    val heard: Boolean = false,
    val seen: Boolean = false,
    val marks: Int = 0,
) {
    val asking: Boolean get() = marks == 2
}

/** What the subtitle list, the Timing page and the notice draw. Immutable; the host publishes a new one. */
internal data class SubtitleTimingUi(
    val statusRows: List<SubtitleTimingText> = emptyList(),
    val rows: List<SubtitleTimingRow> = emptyList(),
    /** The viewer's own value, shown beside the step rows. */
    val handSeconds: Double = 0.0,
    val activeKey: String? = null,
    val externalActive: Boolean = false,
    val localDownload: Boolean = false,
    /** Subtitles positively accepted in this load ("Fits this video"). */
    val fits: Set<String> = emptySet(),
    val notice: SubtitleTimingText? = null,
    /** Changes with every notice, so the same text shown twice is shown again. */
    val noticeSerial: Long = 0L,
    /** The frame rate fix in effect, for the ratio list's mark. */
    val ratio: SubtitleFrameRatio? = null,
    /** The open line picker, or null. */
    val line: SubtitleLinePickerUi? = null,
    /** The open ear bar, or null. */
    val ear: SubtitleEarBarUi? = null,
    val driftPerHourMs: Long? = null,
    val lineMarked: Boolean = false,
    /** A local companion can follow an original or ratio clock. Engine-rewritten lines have no shared offset. */
    val companionOffsetMs: Long? = null,
) {
    // Off, a viewer file on a download and a reopened local copy share one pool-effect key.
    val communityExternalActive: Boolean get() = externalActive && !localDownload
    fun isActive(key: String?): Boolean = key != null && key == activeKey

    /** The badge text for a list row, or empty: the only mark this wave shows (design S4). */
    fun fitsBadge(key: String?, badge: String): String = if (key != null && key in fits) badge else ""
}

internal class PlayerSubtitleTimingHost(
    private val session: SubtitleTimingSession,
    private val port: PlayerSubtitleTimingPort,
    /** Where the kept lines are read, parsed and retimed: never the main thread. */
    private val lineDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val onMainThread: () -> Boolean = SubtitleLineIndex::onMainThread,
    /** Where a candidate check runs (the screen's scope); none runs without one. */
    private val candidateScope: CoroutineScope? = null,
) {
    private val published = MutableStateFlow(SubtitleTimingUi())
    val ui: StateFlow<SubtitleTimingUi> = published.asStateFlow()

    private var capabilities = SubtitleTimingCapabilities.UNKNOWN
    private var kind: SubtitleKind? = null
    private var localDownload = false

    // Even a shift held before this mount must not be applied to a downloaded caption.
    private fun timingContext() = capabilities.contextFor(kind).let {
        if (localDownload) it.copy(communityGate = false) else it
    }

    /** The live attempt and the request whose verdict answers it. */
    private var attempt: Pair<Int, PlayerSubtitleSelection>? = null

    /** The newest mount (its request, or a token for a track already on screen); an older one stops running. */
    private var mountToken: Any? = null

    /** The engine's corrected file of the subtitle on screen, kept for a step on top of it (rule 4). */
    private var corrected: Pair<String, ByteArray>? = null
    private val fits = linkedSetOf<String>()
    private var notice: SubtitleTimingText? = null
    private var noticeSerial = 0L
    /** N_SUB_LIMIT is said once per load (design 5.7). */
    private var limitShown = false

    // The hand tools (design S3). Playback is reported by the screen; the open line picker and ear bar belong
    // to the subtitle on screen and close with no change when it changes.
    private var paused = false
    private var pausedAtMs: Long? = null
    private var seekedSincePause = false
    /** The line tool's own Pause control asked for the pause that is pending. */
    private var pausingForLine = false
    private var line: LineSession? = null
    private var ear: Pair<String, SubtitleEarTool>? = null
    /** The last line the viewer matched in this subtitle: a second one far enough away measures a frame rate. */
    private var lastAnchor: Pair<String, SubtitleTimingMath.Anchor>? = null
    private var measuredDrift: Long? = null
    // A title and subtitle label do not identify the release. Adjustments made on a line match
    // inherit its scope, even after the viewer turns the measured frame rate back off.
    private var matchedTiming = false
    /** The kept lines of the subtitle on screen only. */
    private var keptLines: Pair<String, List<TimedCue>>? = null
    /** The retimed file of a frame rate choice, made before the machine mounts it. */
    private var ratioFile: RatioFile? = null

    /** The candidate check of this playback (design S4); any rule 6 event or viewer timing change ends it. */
    private val candidates = PlayerSubtitleCandidateCheck(candidateScope, port)

    /** What the player and the viewer allow now; takes effect from the next event. */
    fun updateCapabilities(next: SubtitleTimingCapabilities) {
        capabilities = next
        session.updateTimingContext(timingContext())
        publish()
    }

    /** A new load: the community shift, the marks and any attempt of the old one are gone. */
    fun load(next: SubtitleTimingCapabilities = capabilities) {
        forgetSubtitle()
        fits.clear()
        limitShown = false
        session.timing(SubtitleTimingEvent.Load) { port.admits() }
        updateCapabilities(next)
    }

    /**
     * A subtitle was picked or chosen automatically. [raw] mounts its original file with [request]; the machine
     * decides whether it runs, what is reset first and whether an attempt follows. A null [request] means the
     * track is already on screen ([raw] does nothing): an attempt then mounts the file again to run. For a track
     * of the video itself [raw] is the viewer's pick: it runs where an external subtitle's raw mount would, after
     * the zero write (H6), so the track is never drawn with the delay of the subtitle before it.
     */
    suspend fun mount(
        key: String,
        kind: SubtitleKind,
        eligible: Boolean,
        record: SubtitleTimingRecord?,
        request: PlayerSubtitleSelection?,
        admit: () -> Boolean = { true },
        localDownload: Boolean = false,
        raw: suspend () -> Unit,
    ) {
        this.kind = kind
        this.localDownload = localDownload || key == DOWNLOAD_CAPTION_KEY
        candidates.cancel()
        session.updateTimingContext(timingContext())
        // A new file can reuse the same add-on label. Keep anchors, cues and corrections on one mount.
        corrected = null
        measuredDrift = null
        matchedTiming = false
        lastAnchor = null
        keptLines = null
        ratioFile = null
        closeTools()
        val event = SubtitleTimingEvent.Mount(key, kind, eligible, record)
        val effects = session.timing(event) { admit() && port.admits() }
        val token = request ?: Any()
        mountToken = token
        // Bound before the raw mount runs: the player may report on the request before the mount returns.
        attempt = effects.filterIsInstance<SubtitleTimingEffect.StartAttempt>().lastOrNull()
            ?.let { start -> request?.let { start.attempt to it } }
        // H3: a saved frame rate fix whose prepared file the player cannot show is mounted again without prepared
        // files, so it ends in original (restore failed) on the original file, as on Apple.
        val withoutPrepared: () -> List<SubtitleTimingEffect> = {
            session.timing(event.copy(preparesFiles = false)) { admit() && port.admits() }
        }
        if (kind.isExternal) {
            perform(effects, raw, token, bound = attempt != null, withoutPrepared = withoutPrepared)
        } else {
            perform(effects, token = token, pick = raw)
        }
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
            PlayerExternalSubtitleSelectionResult.LIMIT -> showLimit()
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
        if (key != null && verdict is SubtitleTimingVerdict.Corrected) {
            corrected = key to verdict.correctedSrt
            measuredDrift = verdict.summary.takeIf { it.measured &&
                kotlin.math.abs(it.ratePpm.toLong()) >= SubtitleTimingContract.RATE_NEGLIGIBLE_PPM }
                ?.let { Math.round(it.ratePpm * 3.6) }
        }
        val effects = session.timing(SubtitleTimingEvent.Verdict(number, verdict.result)) { port.admits() }
        if (key != null && acceptedByReference(session.timingState)) fits += key
        val language = key?.let(port::subtitleLanguage)
        port.diagnostic(SubtitleCandidateFallback.verdictLine(verdict, language))
        perform(effects)
        if (key != null && session.timingState == SubtitleTimingState.NoFit) {
            candidates.start(key, language, verdict, capabilities.settingOn) { fit ->
                fits += fit
                publish()
            }
        }
    }

    suspend fun step(deltaSeconds: Double) = event(SubtitleTimingEvent.Step(deltaSeconds))

    /** A Timing page row. The line, ear and frame rate tools open their own surfaces through the calls below. */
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
    suspend fun communityShift(ms: Long) {
        if (!localDownload) event(SubtitleTimingEvent.CommunityShift(ms))
    }

    /** A notice the screen raises itself: the own-file notices of design S6 (added, unreadable, too big). */
    fun notify(notice: SubtitleTimingNotice) {
        show(SubtitleTimingText(notice))
        publish()
    }

    /** This playback is over (player teardown, or a new source or episode): a candidate check ends with it. */
    fun close() = candidates.cancel()

    fun subtitleOff() {
        forgetSubtitle()
        session.timing(SubtitleTimingEvent.SubtitleOff) { port.admits() }
        session.updateTimingContext(capabilities.contextFor(null))
        publish()
    }

    private fun forgetSubtitle() {
        candidates.cancel()
        kind = null
        localDownload = false
        attempt = null
        mountToken = null
        measuredDrift = null
        matchedTiming = false
        corrected = null
        closeTools()
        keptLines = null
        ratioFile = null
        lastAnchor = null
    }

    private fun closeTools() {
        line = null
        ear = null
        pausingForLine = false
    }

    // ---- Playback, as the screen reports it ----

    /** Playback paused or resumed at [positionMs]. Only a change counts. */
    suspend fun playback(paused: Boolean, positionMs: Long) {
        if (paused == this.paused) return
        this.paused = paused
        val byTool = pausingForLine
        pausingForLine = false
        if (paused) {
            pausedAtMs = positionMs.coerceAtLeast(0L)
            seekedSincePause = false
            val by = if (byTool) SubtitleLineTool.PausedBy.TOOL_CONTROL else SubtitleLineTool.PausedBy.VIEWER
            lineStep(SubtitleLineTool.Event.Pause(positionMs, by))
            earStep(SubtitleEarTool.Event.Pause)
        } else {
            pausedAtMs = null
            lineStep(SubtitleLineTool.Event.Play)
        }
        publish()
    }

    /** The viewer moved the playhead. An open line tool drops its anchor; a half-marked ear tool cancels. */
    suspend fun seeked(positionMs: Long) {
        seekedSincePause = true
        lineStep(SubtitleLineTool.Event.Seek(positionMs))
        earStep(SubtitleEarTool.Event.Seek)
        publish()
    }

    // ---- Frame rate fix (design S2) ----

    /**
     * The viewer's frame rate choice, or "Off". The retimed file is made from the kept lines before the machine
     * moves; a ratio that would push a line past the timeline, or no kept lines, changes nothing.
     */
    suspend fun chooseRatio(ratio: SubtitleFrameRatio?) {
        val key = session.timingSubtitleKey ?: return
        if (kind?.isExternal != true) return
        if (ratio != null && !prepareRatio(key, ratio)) return
        event(SubtitleTimingEvent.ChooseRatio(ratio))
    }

    private suspend fun prepareRatio(key: String, ratio: SubtitleFrameRatio): Boolean {
        val mount = mountToken ?: return false
        ratioFile?.takeIf { it.key == key && it.ratio == ratio }?.let { return true }
        val original = originalLines(key) ?: return false
        val srt = withContext(lineDispatcher) {
            SubtitleTimingMath.retimed(original, ratio)?.let(SubtitleTimingMath::srt)
        } ?: return false
        if (mount !== mountToken || session.timingSubtitleKey != key || !port.admits()) return false
        ratioFile = RatioFile(key, ratio, srt)
        return true
    }

    /** The original lines of [key], read once off the main thread and kept for the subtitle on screen only. */
    private suspend fun originalLines(key: String): List<TimedCue>? {
        val mount = mountToken ?: return null
        keptLines?.takeIf { it.first == key }?.let { return it.second }
        val cues = SubtitleLineIndex.build(lineDispatcher, onMainThread) { port.originalCues(key) } ?: return null
        if (mount !== mountToken || session.timingSubtitleKey != key || !port.admits()) return null
        keptLines = key to cues
        return cues
    }

    // ---- "Match a line I heard" (design S3) ----

    /**
     * Opens the line picker. Opened while paused with no seek since the pause, the paused position is the
     * anchor; otherwise the picker waits for a pause and never pauses on its own. The list is built off the
     * main thread from the kept lines of the subtitle on screen.
     */
    suspend fun openLine() {
        val key = session.timingSubtitleKey ?: return
        if (kind?.isExternal != true || !capabilities.contextFor(kind).delayAvailable) return
        ear = null
        val opened = LineSession(key, SubtitleLineTool.open(paused && !seekedSincePause, pausedAtMs ?: -1L), null)
        line = opened
        publish()
        val lines = shownLines(key)
        val current = line
        if (current == null || current.token !== opened.token) return
        line = if (lines == null) null else current.copy(lines = lines)
        publish()
    }

    /**
     * The picker's Pause control, or the play and pause key while the picker waits: true when the screen
     * should pause now. The pause that follows is the tool's own, so the pick resumes playback.
     */
    fun requestLinePause(): Boolean {
        val open = line ?: return false
        if (!open.tool.waiting || paused) return false
        pausingForLine = true
        return true
    }

    fun closeLine() {
        line = null
        pausingForLine = false
        publish()
    }

    /**
     * The viewer picked the line at [index] of the kept list. True when playback should resume (the tool's own
     * control made the pause). Two matched lines far enough apart may apply a frame rate fix instead (S2).
     */
    suspend fun pickLine(index: Int): Boolean {
        val open = line ?: return false
        val lines = open.lines ?: return false
        val anchor = open.tool.anchorMs ?: return false
        if (session.timingSubtitleKey != open.key || !port.admits()) return false
        val mount = mountToken ?: return false
        val window = SubtitleLineIndex.window(lines.shown, anchor, lines.tenths / TENTHS_PER_SECOND)
        if (index !in window.start until window.end) return false
        val cue = lines.shown[index]
        when (val pick = open.tool.pick(cue.startMs + lines.tenths * MS_PER_TENTH, lines.tenths / TENTHS_PER_SECOND)) {
            null -> return false
            is SubtitleLineTool.Pick.Refused -> {
                event(SubtitleTimingEvent.ToolRefused(pick.reason))
                return false
            }
            is SubtitleLineTool.Pick.Accepted -> {
                line = null
                pausingForLine = false
                matchedTiming = true
                val here = lines.original?.getOrNull(index)?.let { SubtitleTimingMath.Anchor(anchor - SubtitleTimingContract.LINE_REACTION_MS, it.startMs) }
                val previous = lastAnchor?.takeIf { it.first == open.key }?.second
                if (here != null) lastAnchor = open.key to here
                val fixed = here != null && previous != null && applyMeasuredRatio(open.key, previous, here)
                if (mount !== mountToken || !port.admits()) return false
                if (!fixed) {
                    val delta = (pick.tenths - lines.tenths) / TENTHS_PER_SECOND
                    event(SubtitleTimingEvent.ToolDelta(SubtitleTimingEvent.Tool.LINE, delta))
                }
                return pick.resumes
            }
        }
    }

    /**
     * Two matched lines measure a table ratio other than the one in effect: that ratio is applied with the hand
     * value that lines this line up under it, and the viewer is told. Otherwise only the delay changes.
     */
    private suspend fun applyMeasuredRatio(key: String, previous: SubtitleTimingMath.Anchor, here: SubtitleTimingMath.Anchor): Boolean {
        val mount = mountToken ?: return false
        val current = (session.timingState as? SubtitleTimingState.Hand)?.ratio
        val fix = SubtitleLineTool.ratioFix(previous, here, current) ?: return false
        if (!prepareRatio(key, fix.ratio)) return false
        event(SubtitleTimingEvent.ChooseRatio(fix.ratio))
        val hand = session.timingState as? SubtitleTimingState.Hand
        if (hand?.ratio != fix.ratio || mount !== mountToken || !port.admits()) return false
        event(SubtitleTimingEvent.Step((fix.tenths - hand.tenths) / TENTHS_PER_SECOND))
        if (mount !== mountToken || !port.admits()) return false
        show(SubtitleTimingText(SubtitleTimingNotice.N_RATIO, ratio = fix.ratio))
        publish()
        return true
    }

    private fun lineStep(event: SubtitleLineTool.Event) {
        val open = line ?: return
        line = open.copy(tool = open.tool.step(event))
    }

    class VoiceTimeline(val cues: List<TimedCue>, val offsetMs: Long, val current: () -> Boolean)

    /** Pin the displayed timing to this document. Never enter an add-on or pool reader to prepare speech. */
    suspend fun voiceTimeline(key: String, document: List<TimedCue>): VoiceTimeline? {
        val mount = mountToken ?: return null
        val shown = shownBase(session.timingState)
        fun current() = mountToken === mount && kind == SubtitleKind.FILE && session.timingSubtitleKey == key &&
            line == null && ear == null && shownBase(session.timingState) == shown && port.admits()
        if (!current()) return null
        val cues = shownLines(key, document)?.shown ?: return null
        if (shown.base == ShownBase.Engine && (cues.size != document.size ||
                cues.indices.any { cues[it].text != document[it].text })) return null
        return if (current()) VoiceTimeline(cues, shown.tenths * MS_PER_TENTH, ::current) else null
    }

    /** The lines as shown now: the original lines, retimed by a frame rate fix, or the engine's corrected file. */
    private suspend fun shownLines(key: String, document: List<TimedCue>? = null): ShownLines? {
        val shown = shownBase(session.timingState)
        return when (val base = shown.base) {
            ShownBase.Original -> (document ?: originalLines(key))?.let { ShownLines(base, shown.tenths, it, it) }
            is ShownBase.Ratio -> (document ?: originalLines(key))?.let { original ->
                withContext(lineDispatcher) { SubtitleTimingMath.retimed(original, base.ratio) }
                    ?.let { ShownLines(base, shown.tenths, it, original) }
            }
            ShownBase.Engine -> corrected?.takeIf { it.first == key }?.second?.let { srt ->
                SubtitleLineIndex.build(lineDispatcher, onMainThread) { port.parsedCues(srt) }
            }?.let { ShownLines(base, shown.tenths, it, null) }
        }
    }

    // ---- Sync a spoken line ----

    /** Opens the ear bar for the subtitle on screen; the line picker closes. */
    fun openEar(form: SubtitleEarTool.Form) {
        val key = session.timingSubtitleKey ?: return
        if (!capabilities.contextFor(kind).delayAvailable) return
        line = null
        pausingForLine = false
        ear = key to SubtitleEarTool.open(form)
        publish()
    }

    /** A press of the bar at the video position [atMs]. */
    suspend fun earPress(control: SubtitleEarTool.Control, atMs: Long) {
        if (!paused) earStep(SubtitleEarTool.Event.Press(control, atMs))
    }

    suspend fun earAnswer(first: SubtitleEarTool.First) = earStep(SubtitleEarTool.Event.Answer(first))

    fun closeEar() {
        ear = null
        publish()
    }

    /** An accepted result closes the bar; a refused one starts it over with the reason shown. */
    private suspend fun earStep(event: SubtitleEarTool.Event) {
        val (key, tool) = ear ?: return
        if (session.timingSubtitleKey != key) {
            closeEar()
            return
        }
        val hand = shownBase(session.timingState).tenths
        val step = tool.step(event, hand / TENTHS_PER_SECOND)
        ear = key to step.tool
        when (val result = step.result) {
            null -> publish()
            is SubtitleTimingMath.HandResult.Accepted -> {
                ear = null
                event(SubtitleTimingEvent.ToolDelta(SubtitleTimingEvent.Tool.EAR, (result.tenths - hand) / TENTHS_PER_SECOND))
            }
            is SubtitleTimingMath.HandResult.Refused -> event(SubtitleTimingEvent.ToolRefused(result.reason))
        }
    }

    private suspend fun event(event: SubtitleTimingEvent) {
        // A viewer timing change ends a candidate check in flight (design 5.8); a community shift is not one.
        if (event !is SubtitleTimingEvent.CommunityShift) candidates.cancel()
        if (event == SubtitleTimingEvent.UseOriginal || event == SubtitleTimingEvent.BackToAutomatic) lastAnchor = null
        // A viewer change that mounts a prepared file happens only when the player can show that file (design 5.7).
        val viewerChange = event is SubtitleTimingEvent.Step || event is SubtitleTimingEvent.ToolDelta ||
            event is SubtitleTimingEvent.ChooseRatio
        val undo = if (viewerChange) Undo(session.timingSnapshot(), attempt) else null
        perform(session.timing(event) { port.admits() }, undo = undo)
    }

    /**
     * Runs [effects] in order. [raw] is the mount's own raw file, [token] stops an older mount that a newer one
     * replaced while it waited, and [bound] says the mount's request already carries the attempt. [pick] selects
     * a track of the video itself: once, right after the zero write was tried, or right after the cancel when the
     * mount restores a hand value and resets nothing (the same place as an external subtitle's raw mount).
     * [undo] puts a viewer change back when the player cannot show the prepared file it mounts, and
     * [withoutPrepared] mounts a restoring pick again without prepared files in that case.
     */
    private suspend fun perform(
        effects: List<SubtitleTimingEffect>,
        raw: (suspend () -> Unit)? = null,
        token: Any? = null,
        bound: Boolean = false,
        pick: (suspend () -> Unit)? = null,
        undo: Undo? = null,
        withoutPrepared: (() -> List<SubtitleTimingEffect>)? = null,
    ) {
        // A viewer adjustment may suspend while mounting the retimed file. A later mount also
        // owns the delay, notice and save, even when it reused the same subtitle label.
        val originalMount = mountToken
        var pending = effects
        var rawDone = false
        var pickLeft = pick
        val pickAfter = if (SubtitleTimingEffect.ResetDelay in effects) SubtitleTimingEffect.ResetDelay else SubtitleTimingEffect.CancelAttempt
        while (pending.isNotEmpty()) {
            if (originalMount !== mountToken || token != null && mountToken !== token) break
            val effect = pending.first()
            pending = pending.drop(1)
            when (effect) {
                // In a mount the attempt bound above is the new one; elsewhere the live attempt is dropped.
                SubtitleTimingEffect.CancelAttempt -> if (token == null) attempt = null
                SubtitleTimingEffect.ResetDelay -> if (!port.resetDelay()) {
                    if (originalMount !== mountToken) break
                    // Rule 1b: no attempt runs, and the machine's answer replaces everything queued behind the
                    // reset, so a delay, a save or an attempt never runs on an unknown delay. Empty means stop.
                    attempt = null
                    pending = session.timing(SubtitleTimingEvent.DelayResetFailed) { port.admits() }
                }
                is SubtitleTimingEffect.ApplyDelay -> port.applyDelay(effect.ms / MS_PER_SECOND)
                is SubtitleTimingEffect.MountRaw -> if (raw != null && !rawDone) {
                    rawDone = true
                    raw()
                }
                is SubtitleTimingEffect.MountPrepared -> if (!mountPrepared(effect)) {
                    if (originalMount !== mountToken) break
                    // Nothing queued behind the file runs: no delay, save or post. A restoring pick is mounted
                    // again without prepared files (H3); a viewer change does not happen, and the timing (with the
                    // attempt it would have cancelled) is put back unless a newer event moved on.
                    pending = withoutPrepared?.invoke() ?: emptyList()
                    if (undo != null && session.restoreTiming(undo.timing)) attempt = undo.attempt
                }
                is SubtitleTimingEffect.Reselect -> reselect(effect, attemptFollows = pending.any { it is SubtitleTimingEffect.StartAttempt })
                is SubtitleTimingEffect.StartAttempt -> if (!rawDone || !bound) pending = startAttempt(effect) + pending
                is SubtitleTimingEffect.ShowNotice -> show(effect.text)
                is SubtitleTimingEffect.Save -> if (!matchedTiming) port.save(effect.subtitleKey, effect.record)
                is SubtitleTimingEffect.Forget -> {
                    matchedTiming = false
                    port.save(effect.subtitleKey, null)
                }
                // Android never posts a hand delay to the community pool (its context never asks).
                is SubtitleTimingEffect.PostCommunity -> Unit
            }
            val picking = pickLeft
            if (picking != null && effect == pickAfter) {
                // A newer mount that replaced this one while the zero write waited owns the selection now.
                if (token != null && mountToken !== token) break
                pickLeft = null
                picking()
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
     * Mounts a prepared variant; false when the player cannot show it (no file for it, such as no kept lines for
     * a frame rate fix, a failed mount, or a spent subtitle budget, which says so once per load).
     */
    private suspend fun mountPrepared(effect: SubtitleTimingEffect.MountPrepared): Boolean {
        val key = effect.subtitleKey
        val originalMount = mountToken
        val srt = when (val base = effect.base) {
            SubtitleMountBase.EngineCorrected -> corrected?.takeIf { it.first == key }?.second
            // A saved frame rate fix coming back is made from the kept lines like a new choice.
            is SubtitleMountBase.Ratio -> if (prepareRatio(key, base.ratio)) ratioFile?.takeIf { it.key == key && it.ratio == base.ratio }?.srt else null
            SubtitleMountBase.Original -> null
        }
        if (originalMount !== mountToken || !port.admits()) return false
        val result = port.mountPrepared(effect.subtitleKey, effect.base, srt)
        if (originalMount !== mountToken || !port.admits()) return false
        return when (result) {
            PlayerSubtitleMountResult.MOUNTED, PlayerSubtitleMountResult.RESELECTED -> true
            PlayerSubtitleMountResult.SUPERSEDED -> {
                // A selection can retire without an engine replacement or another mount callback.
                // Invalidate this mount before perform or the line picker can write a fallback delay.
                subtitleOff()
                false
            }
            PlayerSubtitleMountResult.FULL -> {
                showLimit()
                false
            }
            PlayerSubtitleMountResult.FAILED -> false
        }
    }

    private fun showLimit() {
        if (limitShown) return
        limitShown = true
        show(SubtitleTimingText(SubtitleTimingNotice.N_SUB_LIMIT))
    }

    private fun show(text: SubtitleTimingText) {
        notice = text
        noticeSerial += 1
    }

    private fun publish() {
        val externalActive = kind?.isExternal == true
        val delayAvailable = capabilities.contextFor(kind).delayAvailable
        val state = session.timingState
        val shown = shownBase(state)
        val rows = if (session.timingSubtitleKey == null) emptyList() else
            session.timingRows(capabilities.settingOn, delayAvailable, externalActive).filter { it in SURFACE_ROWS }
        // If the automatic check could not run, lead with the available manual action.
        val manualFirst = when ((state as? SubtitleTimingState.Original)?.reason) {
            SubtitleTimingOriginalReason.NO_REFERENCE, SubtitleTimingOriginalReason.NOT_ELIGIBLE,
            SubtitleTimingOriginalReason.PLAYER_CANNOT, SubtitleTimingOriginalReason.ENGINE_UNAVAILABLE -> true
            else -> false
        }
        published.value = SubtitleTimingUi(
            statusRows = session.timingStatusRows(delayAvailable, externalActive),
            rows = if (manualFirst) rows.sortedByDescending { it == SubtitleTimingRow.R_TAP } else rows,
            handSeconds = (state as? SubtitleTimingState.Hand)?.handSeconds ?: 0.0,
            activeKey = session.timingSubtitleKey,
            externalActive = externalActive,
            localDownload = localDownload,
            fits = fits.toSet(),
            notice = notice,
            noticeSerial = noticeSerial,
            ratio = (state as? SubtitleTimingState.Hand)?.ratio,
            line = line?.let(::linePickerUi),
            ear = ear?.second?.let(::earBarUi),
            driftPerHourMs = measuredDrift.takeIf { shown.base == ShownBase.Engine },
            lineMarked = lastAnchor != null && shown.base == ShownBase.Original,
            companionOffsetMs = if (kind == SubtitleKind.FILE && shown.base != ShownBase.Engine)
                shown.tenths * MS_PER_TENTH else null,
        )
    }

    private fun linePickerUi(open: LineSession): SubtitleLinePickerUi {
        val anchor = open.tool.anchorMs ?: return SubtitleLinePickerUi(waiting = true)
        val lines = open.lines ?: return SubtitleLinePickerUi(waiting = false)
        val window = SubtitleLineIndex.window(lines.shown, anchor, lines.tenths / TENTHS_PER_SECOND)
        val shiftMs = lines.tenths * MS_PER_TENTH
        val listed = (window.start until window.end).map { index ->
            val cue = lines.shown[index]
            SubtitleLinePickerUi.Line(index, cue.startMs + shiftMs, cue.text)
        }
        val focus = window.nearest?.takeIf { it in window.start until window.end } ?: listed.firstOrNull()?.index
        return SubtitleLinePickerUi(waiting = false, lines = listed, focusIndex = focus)
    }

    private fun earBarUi(tool: SubtitleEarTool): SubtitleEarBarUi = when (tool) {
        is SubtitleEarTool.Touch -> SubtitleEarBarUi(tool.form, heard = tool.heardAtMs != null, seen = tool.seenAtMs != null)
        is SubtitleEarTool.Remote -> SubtitleEarBarUi(tool.form, marks = tool.marksMs.size)
    }

    /** The open line picker. [token] tells an older opening from a newer one while the list is built. */
    private data class LineSession(val key: String, val tool: SubtitleLineTool, val lines: ShownLines?, val token: Any = Any())

    /** The lines as shown, the hand value on top of them, and the original lines in the same order when known. */
    private class ShownLines(val base: ShownBase, val tenths: Long, val shown: List<TimedCue>, val original: List<TimedCue>?)

    private class RatioFile(val key: String, val ratio: SubtitleFrameRatio, val srt: ByteArray)

    /** A viewer change's way back: the timing before it and the attempt it may cancel. */
    private class Undo(val timing: SubtitleTimingMachine.Snapshot, val attempt: Pair<Int, PlayerSubtitleSelection>?)

    private sealed interface ShownBase {
        data object Original : ShownBase
        data class Ratio(val ratio: SubtitleFrameRatio) : ShownBase
        data object Engine : ShownBase
    }

    private data class Shown(val base: ShownBase, val tenths: Long)

    /**
     * Which lines are on screen and the hand value on top of them, as the machine counts a hand change from
     * each state (rule 4): a plain shift is folded into the hand value on the original lines; a step on the
     * engine's corrected file is relative to its lines.
     */
    private fun shownBase(state: SubtitleTimingState): Shown = when (state) {
        is SubtitleTimingState.Hand -> when (state.baseKind) {
            SubtitleTimingBaseKind.NONE -> Shown(ShownBase.Original, state.tenths)
            SubtitleTimingBaseKind.RATIO -> Shown(state.ratio?.let(ShownBase::Ratio) ?: ShownBase.Original, state.tenths)
            SubtitleTimingBaseKind.AUTOMATIC -> Shown(ShownBase.Engine, state.tenths)
        }
        is SubtitleTimingState.Corrected -> if (state.source == SubtitleTimingSource.COMMUNITY || state.foldable) {
            Shown(ShownBase.Original, SubtitleTimingMath.toTenths(state.shiftMs))
        } else {
            Shown(ShownBase.Engine, 0)
        }
        is SubtitleTimingState.CorrectedRate -> Shown(ShownBase.Engine, 0)
        is SubtitleTimingState.Original, SubtitleTimingState.Checking, SubtitleTimingState.NoFit -> Shown(ShownBase.Original, 0)
    }

    companion object {
        private const val MS_PER_SECOND = 1_000.0
        private const val MS_PER_TENTH = 100L
        private const val TENTHS_PER_SECOND = 10.0

        /** The rows this surface runs. */
        val SURFACE_ROWS: Set<SubtitleTimingRow> = setOf(
            SubtitleTimingRow.R_BACK_AUTO,
            SubtitleTimingRow.R_REMOVE_HAND,
            SubtitleTimingRow.R_USE_ORIGINAL,
            SubtitleTimingRow.R_LINE,
            SubtitleTimingRow.R_TAP,
            SubtitleTimingRow.R_RATIO,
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
