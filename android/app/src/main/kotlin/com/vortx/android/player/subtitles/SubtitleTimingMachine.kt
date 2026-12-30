package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingContract.AUTO_LARGE_SHIFT_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.HAND_MAX_ABS_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.NOTICE_MIN_SHIFT_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES
import com.vortx.android.player.subtitles.SubtitleTimingContract.RATE_NEGLIGIBLE_PPM
import com.vortx.android.player.subtitles.SubtitleTimingContract.SUBTITLE_KEY_FILE
import com.vortx.android.player.subtitles.SubtitleTimingEffect.ApplyDelay
import com.vortx.android.player.subtitles.SubtitleTimingEffect.CancelAttempt
import com.vortx.android.player.subtitles.SubtitleTimingEffect.Forget
import com.vortx.android.player.subtitles.SubtitleTimingEffect.MountPrepared
import com.vortx.android.player.subtitles.SubtitleTimingEffect.MountRaw
import com.vortx.android.player.subtitles.SubtitleTimingEffect.PostCommunity
import com.vortx.android.player.subtitles.SubtitleTimingEffect.Reselect
import com.vortx.android.player.subtitles.SubtitleTimingEffect.ResetDelay
import com.vortx.android.player.subtitles.SubtitleTimingEffect.Save
import com.vortx.android.player.subtitles.SubtitleTimingEffect.ShowNotice
import com.vortx.android.player.subtitles.SubtitleTimingEffect.StartAttempt
import com.vortx.android.player.subtitles.SubtitleTimingState.Checking
import com.vortx.android.player.subtitles.SubtitleTimingState.Corrected
import com.vortx.android.player.subtitles.SubtitleTimingState.CorrectedRate
import com.vortx.android.player.subtitles.SubtitleTimingState.Hand
import com.vortx.android.player.subtitles.SubtitleTimingState.NoFit
import com.vortx.android.player.subtitles.SubtitleTimingState.Original
import kotlin.math.abs

/** What the player and the viewer's settings allow for the current load (vectors "contexts"). */
data class SubtitleTimingContext(
    val settingOn: Boolean,
    val communityGate: Boolean,
    val playerCanCheck: Boolean,
    val delayAvailable: Boolean,
    /** Android never posts a hand delay to the community pool; only Apple's context sets this. */
    val postsCommunity: Boolean = false,
) {
    companion object {
        /** A player that has not said what it can do: no attempt, no community shift, no delay. */
        val UNKNOWN_PLAYER = SubtitleTimingContext(
            settingOn = SubtitleTimingContract.AUTO_TIMING_DEFAULT,
            communityGate = false,
            playerCanCheck = false,
            delayAvailable = false,
        )
    }
}

/** Where a mounted subtitle came from; only external files can be checked, retimed or listed by line. */
enum class SubtitleKind(val id: String, val isExternal: Boolean) {
    ADDON("addon", true),
    POOL("pool", true),
    FILE("file", true),
    EMBEDDED("embedded", false),
}

enum class SubtitleTimingOriginalReason(val id: String) {
    NONE("none"),
    SETTING_OFF("settingOff"),
    NO_REFERENCE("noReference"),
    PLAYER_CANNOT("playerCannot"),
    ENGINE_UNAVAILABLE("engineUnavailable"),
    NOT_ELIGIBLE("notEligible"),
    RESTORE_FAILED("restoreFailed");

    companion object {
        fun fromId(id: String): SubtitleTimingOriginalReason? = entries.firstOrNull { it.id == id }
    }
}

enum class SubtitleTimingSource(val id: String) {
    REFERENCE("reference"),
    COMMUNITY("community");

    companion object {
        fun fromId(id: String): SubtitleTimingSource? = entries.firstOrNull { it.id == id }
    }
}

/** What a hand value sits on: the original file, a frame rate ratio of it, or the engine's corrected file. */
enum class SubtitleTimingBaseKind(val id: String) {
    NONE("none"),
    RATIO("ratio"),
    AUTOMATIC("automatic");

    companion object {
        fun fromId(id: String): SubtitleTimingBaseKind? = entries.firstOrNull { it.id == id }
    }
}

/**
 * A saved hand timing for one subtitle (design 5.9) without its clock field, which the memory adds. Hand
 * values are whole tenths of a second. [ratioId] stays a string so a record naming a ratio this build does
 * not know is refused (restoreFailed) rather than misread.
 */
data class SubtitleTimingRecord(
    val handTenths: Long,
    val baseKind: SubtitleTimingBaseKind,
    val ratioId: String?,
    val baseShiftMs: Long,
    val folded: Boolean,
) {
    val handSeconds: Double get() = handTenths / 10.0
}

/** The timing of the one mounted subtitle (design 5.2). */
sealed interface SubtitleTimingState {
    data class Original(val reason: SubtitleTimingOriginalReason) : SubtitleTimingState

    data object Checking : SubtitleTimingState

    /** A community shift is always a plain shift, so it is always foldable. */
    data class Corrected(val source: SubtitleTimingSource, val shiftMs: Long, val foldable: Boolean) : SubtitleTimingState

    data class CorrectedRate(val shiftMs: Long) : SubtitleTimingState

    data class Hand(
        val tenths: Long,
        val baseKind: SubtitleTimingBaseKind,
        val ratio: SubtitleFrameRatio?,
        val baseShiftMs: Long,
        val folded: Boolean,
    ) : SubtitleTimingState {
        init {
            require((baseKind == SubtitleTimingBaseKind.RATIO) == (ratio != null)) { "A ratio base needs exactly one ratio" }
        }

        val handSeconds: Double get() = tenths / 10.0

        fun toRecord() = SubtitleTimingRecord(tenths, baseKind, ratio?.id, baseShiftMs, folded)
    }

    /** Internal: a typed rejection against a full reference. The viewer sees a neutral untimed line. */
    data object NoFit : SubtitleTimingState
}

/** The existing one-offset vocabulary, read from the machine state. */
val SubtitleTimingState.offsetSource: SubtitleAutoResync.OffsetSource
    get() = when (this) {
        is Hand -> SubtitleAutoResync.OffsetSource.MANUAL
        is Corrected -> if (source == SubtitleTimingSource.COMMUNITY) {
            SubtitleAutoResync.OffsetSource.COMMUNITY
        } else {
            SubtitleAutoResync.OffsetSource.NONE
        }
        is Original, Checking, is CorrectedRate, NoFit -> SubtitleAutoResync.OffsetSource.NONE
    }

/** One contract string by id (design 5.10). */
interface SubtitleTimingCopy {
    val id: String
    val template: String
}

enum class SubtitleTimingNotice(override val template: String) : SubtitleTimingCopy {
    N_CORRECTED(SubtitleTimingContract.N_CORRECTED),
    N_CORRECTED_RATE(SubtitleTimingContract.N_CORRECTED_RATE),
    N_COMMUNITY(SubtitleTimingContract.N_COMMUNITY),
    N_HAND(SubtitleTimingContract.N_HAND),
    N_RATIO(SubtitleTimingContract.N_RATIO),
    N_TOO_FAR(SubtitleTimingContract.N_TOO_FAR),
    N_TAPS_APART(SubtitleTimingContract.N_TAPS_APART),
    N_NO_AUTO(SubtitleTimingContract.N_NO_AUTO),
    N_RESTORE_FAILED(SubtitleTimingContract.N_RESTORE_FAILED),
    N_SUB_LIMIT(SubtitleTimingContract.N_SUB_LIMIT),
    N_FILE_ADDED(SubtitleTimingContract.N_FILE_ADDED),
    N_FILE_UNREADABLE(SubtitleTimingContract.N_FILE_UNREADABLE),
    N_FILE_TOO_BIG(SubtitleTimingContract.N_FILE_TOO_BIG);

    override val id: String get() = name
}

enum class SubtitleTimingStatus(override val template: String) : SubtitleTimingCopy {
    ST_ORIGINAL(SubtitleTimingContract.ST_ORIGINAL),
    ST_ORIGINAL_NOREF(SubtitleTimingContract.ST_ORIGINAL_NOREF),
    ST_ORIGINAL_INELIGIBLE(SubtitleTimingContract.ST_ORIGINAL_INELIGIBLE),
    ST_ORIGINAL_UNCHECKED(SubtitleTimingContract.ST_ORIGINAL_UNCHECKED),
    ST_ORIGINAL_PLAYER(SubtitleTimingContract.ST_ORIGINAL_PLAYER),
    ST_ORIGINAL_NOMATCH(SubtitleTimingContract.ST_ORIGINAL_NOMATCH),
    ST_ORIGINAL_OFF(SubtitleTimingContract.ST_ORIGINAL_OFF),
    ST_RESTORE_FAILED(SubtitleTimingContract.ST_RESTORE_FAILED),
    ST_CHECKING(SubtitleTimingContract.ST_CHECKING),
    ST_IN_TIME(SubtitleTimingContract.ST_IN_TIME),
    ST_CORRECTED(SubtitleTimingContract.ST_CORRECTED),
    ST_CORRECTED_RATE(SubtitleTimingContract.ST_CORRECTED_RATE),
    ST_COMMUNITY(SubtitleTimingContract.ST_COMMUNITY),
    ST_HAND(SubtitleTimingContract.ST_HAND),
    ST_HAND_ORIGINAL(SubtitleTimingContract.ST_HAND_ORIGINAL),
    ST_HAND_RATIO(SubtitleTimingContract.ST_HAND_RATIO),
    ST_HAND_ON_AUTO(SubtitleTimingContract.ST_HAND_ON_AUTO),
    ST_FIXED(SubtitleTimingContract.ST_FIXED),
    ST_FIXED_HINT(SubtitleTimingContract.ST_FIXED_HINT);

    override val id: String get() = name
}

/** The Timing page rows after the status line, by contract id. Step rows show the hand value as detail. */
enum class SubtitleTimingRow(val label: String, val detail: String? = null) {
    R_BACK_AUTO(SubtitleTimingContract.R_BACK_AUTO),
    R_REMOVE_HAND(SubtitleTimingContract.R_REMOVE_HAND),
    R_USE_ORIGINAL(SubtitleTimingContract.R_USE_ORIGINAL),
    R_STEP_EARLIER_COARSE(SubtitleTimingContract.R_STEP_EARLIER_COARSE),
    R_STEP_LATER_COARSE(SubtitleTimingContract.R_STEP_LATER_COARSE),
    R_STEP_EARLIER_FINE(SubtitleTimingContract.R_STEP_EARLIER_FINE),
    R_STEP_LATER_FINE(SubtitleTimingContract.R_STEP_LATER_FINE),
    R_LINE(SubtitleTimingContract.R_LINE, SubtitleTimingContract.R_LINE_DETAIL),
    R_TAP(SubtitleTimingContract.R_TAP, SubtitleTimingContract.R_TAP_DETAIL),
    R_RATIO(SubtitleTimingContract.R_RATIO, SubtitleTimingContract.R_RATIO_DETAIL),
}

/** A contract string with the values for its {d} (tenths) and {label} (frame ratio) placeholders. */
data class SubtitleTimingText(val entry: SubtitleTimingCopy, val tenths: Long? = null, val ratio: SubtitleFrameRatio? = null) {
    /** The {d} text, or null when the string has no delay. */
    val d: String? get() = tenths?.let(SubtitleTimingMath::formatTenths)

    /** Fills [template], the contract text by default; a surface passes its string resource for the same id. */
    fun render(template: String = entry.template): String {
        val withDelay = d?.let { template.replace("{d}", it) } ?: template
        return ratio?.let { withDelay.replace("{label}", it.label) } ?: withDelay
    }
}

/** Everything that can move subtitle timing (vectors "vocabulary.events"). */
sealed interface SubtitleTimingEvent {
    /** A new load (source, episode, profile or account change, or teardown). */
    data object Load : SubtitleTimingEvent

    /**
     * A subtitle was picked; [record] is its saved hand timing, [eligible] whether the engine may check it.
     * [preparesFiles] is false when the player cannot show a prepared file for it, so a saved frame rate fix
     * cannot be shown (H3).
     */
    data class Mount(
        val subtitleKey: String,
        val kind: SubtitleKind,
        val eligible: Boolean,
        val record: SubtitleTimingRecord?,
        val preparesFiles: Boolean = true,
    ) : SubtitleTimingEvent

    data class Verdict(val attempt: Int, val result: VerdictResult) : SubtitleTimingEvent

    /** The zero write before a mount or an attempt was not confirmed. */
    data object DelayResetFailed : SubtitleTimingEvent

    data class CommunityShift(val ms: Long) : SubtitleTimingEvent

    data class Step(val deltaSeconds: Double) : SubtitleTimingEvent

    data class ToolDelta(val tool: Tool, val deltaSeconds: Double) : SubtitleTimingEvent

    data class ToolRefused(val reason: SubtitleTimingMath.HandRefusal) : SubtitleTimingEvent

    /** A frame rate fix, or "Off" when [ratio] is null. */
    data class ChooseRatio(val ratio: SubtitleFrameRatio?) : SubtitleTimingEvent

    data object UseOriginal : SubtitleTimingEvent

    /** "Back to automatic timing", or "Remove my timing" when the setting is off. */
    data object BackToAutomatic : SubtitleTimingEvent

    data object SubtitleOff : SubtitleTimingEvent

    enum class Tool(val id: String) { LINE("line"), EAR("ear") }

    /** What an attempt ended with, mapped from the adapter outcome (vectors "adapterOutcomeToVerdict"). */
    sealed interface VerdictResult {
        data class Corrected(val summary: SubtitleCorrectionSummary, val referenceCues: Int) : VerdictResult
        data class Rejected(val referenceCues: Int) : VerdictResult
        data object NoReference : VerdictResult
        data object PlayerCannot : VerdictResult
        data object EngineUnavailable : VerdictResult
        data object NotEligible : VerdictResult
    }
}

/** What the host runs, in order; each effect starts only after the one before it completed (design 5.3). */
sealed interface SubtitleTimingEffect {
    data object CancelAttempt : SubtitleTimingEffect

    /** Write the player delay to exactly 0 and wait until the player confirms it. */
    data object ResetDelay : SubtitleTimingEffect

    data class ApplyDelay(val ms: Long) : SubtitleTimingEffect {
        val seconds: Double get() = ms / 1000.0
    }

    data class MountRaw(val subtitleKey: String) : SubtitleTimingEffect

    data class MountPrepared(val subtitleKey: String, val base: SubtitleMountBase) : SubtitleTimingEffect

    data class Reselect(val subtitleKey: String, val base: SubtitleMountBase) : SubtitleTimingEffect

    data class StartAttempt(val subtitleKey: String, val attempt: Int) : SubtitleTimingEffect

    data class ShowNotice(val text: SubtitleTimingText) : SubtitleTimingEffect

    data class Save(val subtitleKey: String, val record: SubtitleTimingRecord) : SubtitleTimingEffect

    data class Forget(val subtitleKey: String) : SubtitleTimingEffect

    data class PostCommunity(val tenths: Long) : SubtitleTimingEffect {
        val seconds: Double get() = tenths / 10.0
    }
}

/**
 * The subtitle timing state machine (design 5.2 to 5.4), pure and player-free, replayed against the shared
 * transition vectors. [apply] turns one event into the ordered effects the host must run. Automatic results
 * never reach the hand value or the saved record, a hand timing is never changed by anything automatic, and
 * the player delay is reset before every mount and attempt that does not restore a hand value.
 *
 * Not thread safe: SubtitleTimingSession owns the one instance per playback and serialises every call.
 */
class SubtitleTimingMachine(
    initial: SubtitleTimingState = Original(SubtitleTimingOriginalReason.NONE),
    var context: SubtitleTimingContext = SubtitleTimingContext.UNKNOWN_PLAYER,
) {
    var state: SubtitleTimingState = initial
        private set

    /** The subtitle the state belongs to, or null when none is selected. */
    var subtitleKey: String? = null
        private set

    /** The attempt whose verdict may still change the state, or null. */
    var liveAttempt: Int? = null
        private set

    private var subtitleKind: SubtitleKind? = null
    private var subtitleEligible = false
    private var attemptCount = 0
    private var attemptFromBackToAutomatic = false

    /**
     * The list whose zero write a reset failure answers (rule 1b): what followed its resetDelay, the state before
     * it when it was Use original timing, and whether it was Back to automatic timing.
     */
    private class OpenReset(val rest: List<SubtitleTimingEffect>, val undo: SubtitleTimingState?, val fromBack: Boolean)

    private var openReset: OpenReset? = null

    /** The community shift for this load, applied at most once (rule 3). */
    private var communityShiftMs: Long? = null
    private var communityShown = false

    /** Counts the events applied, so a snapshot only ever undoes the one change it was taken for. */
    private var revision = 0L

    /** The machine before one event, everything but the player context. Opaque outside the machine. */
    class Snapshot internal constructor(internal val revision: Long, internal val put: () -> Unit)

    fun snapshot(): Snapshot {
        val state = state
        val key = subtitleKey
        val live = liveAttempt
        val kind = subtitleKind
        val eligible = subtitleEligible
        val count = attemptCount
        val fromBack = attemptFromBackToAutomatic
        val open = openReset
        val shift = communityShiftMs
        val shown = communityShown
        return Snapshot(revision) {
            this.state = state
            subtitleKey = key
            liveAttempt = live
            subtitleKind = kind
            subtitleEligible = eligible
            attemptCount = count
            attemptFromBackToAutomatic = fromBack
            openReset = open
            communityShiftMs = shift
            communityShown = shown
        }
    }

    /**
     * Puts back the machine [snapshot] was taken from, when exactly one event was applied since: a viewer change
     * whose prepared file the player cannot show does not happen (design 5.7). False, and nothing changes, when
     * another event followed it.
     */
    fun restore(snapshot: Snapshot): Boolean {
        if (revision != snapshot.revision + 1) return false
        snapshot.put()
        revision += 1
        return true
    }

    val status: SubtitleTimingText get() = statusOf(state)

    fun statusText(template: (SubtitleTimingCopy) -> String = { it.template }): String = status.render(template(status.entry))

    /** The status rows of the Timing page: ST_FIXED and its hint for an embedded track with no delay. */
    fun statusRows(delayAvailable: Boolean, externalActive: Boolean): List<SubtitleTimingText> =
        if (!delayAvailable && !externalActive) {
            listOf(SubtitleTimingText(SubtitleTimingStatus.ST_FIXED), SubtitleTimingText(SubtitleTimingStatus.ST_FIXED_HINT))
        } else {
            listOf(status)
        }

    fun rows(settingOn: Boolean, delayAvailable: Boolean, externalActive: Boolean): List<SubtitleTimingRow> {
        if (!delayAvailable && !externalActive) return emptyList()
        return buildList {
            when (val current = state) {
                is Hand -> add(backRow(settingOn))
                is Original -> if (current.reason == SubtitleTimingOriginalReason.RESTORE_FAILED) add(backRow(settingOn))
                is Corrected, is CorrectedRate -> add(SubtitleTimingRow.R_USE_ORIGINAL)
                Checking, NoFit -> Unit
            }
            if (delayAvailable) addAll(STEP_ROWS)
            if (delayAvailable && externalActive) add(SubtitleTimingRow.R_LINE)
            if (delayAvailable) add(SubtitleTimingRow.R_TAP)
            if (externalActive) add(SubtitleTimingRow.R_RATIO)
        }
    }

    fun apply(event: SubtitleTimingEvent): List<SubtitleTimingEffect> {
        revision += 1
        if (event == SubtitleTimingEvent.DelayResetFailed) return delayResetFailed()
        // A community shift, or a verdict that is not accepted, may arrive while the zero write waits; anything
        // else starts a new list, and a later reset failure no longer belongs to the old one.
        val keepsOpen = event is SubtitleTimingEvent.CommunityShift ||
            (event is SubtitleTimingEvent.Verdict && (state != Checking || event.attempt != liveAttempt))
        if (!keepsOpen) openReset = null
        val before = state
        val effects = dispatch(event)
        val reset = effects.indexOf(ResetDelay)
        if (reset >= 0) {
            openReset = OpenReset(effects.drop(reset + 1), undo = before.takeIf { event == SubtitleTimingEvent.UseOriginal },
                fromBack = event == SubtitleTimingEvent.BackToAutomatic)
        }
        return effects
    }

    private fun dispatch(event: SubtitleTimingEvent): List<SubtitleTimingEffect> = when (event) {
        SubtitleTimingEvent.Load -> endLoad()
        is SubtitleTimingEvent.Mount -> mount(event)
        is SubtitleTimingEvent.Verdict -> verdict(event)
        SubtitleTimingEvent.DelayResetFailed -> delayResetFailed()
        is SubtitleTimingEvent.CommunityShift -> communityShift(event.ms)
        is SubtitleTimingEvent.Step -> change(event.deltaSeconds, tool = null)
        is SubtitleTimingEvent.ToolDelta -> change(event.deltaSeconds, event.tool)
        is SubtitleTimingEvent.ToolRefused -> toolRefused(event.reason)
        is SubtitleTimingEvent.ChooseRatio -> chooseRatio(event.ratio)
        SubtitleTimingEvent.UseOriginal -> useOriginal()
        SubtitleTimingEvent.BackToAutomatic -> backToAutomatic()
        SubtitleTimingEvent.SubtitleOff -> subtitleOff()
    }

    // Rule 6: a new load forgets the community shift too; turning the subtitle off keeps it for this load.

    private fun endLoad(): List<SubtitleTimingEffect> {
        communityShiftMs = null
        communityShown = false
        return subtitleOff()
    }

    private fun subtitleOff(): List<SubtitleTimingEffect> {
        clearAttempt()
        subtitleKey = null
        subtitleKind = null
        subtitleEligible = false
        state = Original(SubtitleTimingOriginalReason.NONE)
        return listOf(CancelAttempt)
    }

    // Rule 1: mount.

    private fun mount(event: SubtitleTimingEvent.Mount): List<SubtitleTimingEffect> {
        clearAttempt()
        subtitleKey = event.subtitleKey
        subtitleKind = event.kind
        subtitleEligible = event.eligible && event.kind.isExternal
        val raw = if (event.kind.isExternal) MountRaw(event.subtitleKey) else null
        val record = event.record ?: return listOf(CancelAttempt, ResetDelay) + listOfNotNull(raw) +
            startOrOriginal(fromBackToAutomatic = false)
        val restored = restorable(record, event.kind, event.preparesFiles)
        if (restored == null) {
            state = Original(SubtitleTimingOriginalReason.RESTORE_FAILED)
            return listOf(CancelAttempt, ResetDelay) + listOfNotNull(raw) +
                notice(SubtitleTimingNotice.N_RESTORE_FAILED)
        }
        state = restored
        val base = restored.ratio?.let { MountPrepared(event.subtitleKey, SubtitleMountBase.Ratio(it)) } ?: raw
        // Written even when it equals the current value: the player delay is one player-wide value.
        return listOf(CancelAttempt) + listOfNotNull(base) + delayWrite(restored)
    }

    /**
     * The hand state a saved record rebuilds, or null when this wave cannot rebuild it (rule 1a, H3). A player
     * with no delay can rebuild only a zero hand value, such as a frame rate choice made on that player, and a
     * frame rate fix needs a player that can show its prepared file.
     */
    private fun restorable(record: SubtitleTimingRecord, kind: SubtitleKind, preparesFiles: Boolean): Hand? {
        val delayFits = context.delayAvailable || record.handTenths == 0L
        if (!delayFits || abs(record.handTenths) > HAND_BOUND_TENTHS) return null
        return when (record.baseKind) {
            SubtitleTimingBaseKind.NONE -> Hand(record.handTenths, record.baseKind, null, record.baseShiftMs, record.folded)
            SubtitleTimingBaseKind.RATIO -> record.ratioId?.let(SubtitleFrameRatio::fromId)
                ?.takeIf { kind.isExternal && preparesFiles }
                ?.let { Hand(record.handTenths, record.baseKind, it, record.baseShiftMs, record.folded) }
            SubtitleTimingBaseKind.AUTOMATIC -> null
        }
    }

    /** Starts an attempt where one may run, else enters original with the first reason that applies. */
    private fun startOrOriginal(fromBackToAutomatic: Boolean): List<SubtitleTimingEffect> {
        val reason = when {
            !context.settingOn -> SubtitleTimingOriginalReason.SETTING_OFF
            !context.playerCanCheck -> SubtitleTimingOriginalReason.PLAYER_CANNOT
            !subtitleEligible -> SubtitleTimingOriginalReason.NOT_ELIGIBLE
            else -> null
        }
        val key = subtitleKey
        if (reason != null || key == null) {
            return enterOriginal(reason ?: SubtitleTimingOriginalReason.NOT_ELIGIBLE, fromBackToAutomatic)
        }
        attemptCount += 1
        liveAttempt = attemptCount
        attemptFromBackToAutomatic = fromBackToAutomatic
        state = Checking
        return listOf(StartAttempt(key, attemptCount))
    }

    /**
     * Enters original, then applies a waiting community shift when the reason allows it. An attempt the
     * viewer asked for with the back row says that automatic timing is not available here, unless the
     * community shift answered instead or the setting is off.
     */
    private fun enterOriginal(reason: SubtitleTimingOriginalReason, fromBackToAutomatic: Boolean): List<SubtitleTimingEffect> {
        state = Original(reason)
        val community = communityEffects()
        if (community.isNotEmpty()) return community
        val noAuto = fromBackToAutomatic && reason != SubtitleTimingOriginalReason.SETTING_OFF
        return if (noAuto) listOf(notice(SubtitleTimingNotice.N_NO_AUTO)) else emptyList()
    }

    // Rule 2: verdict.

    private fun verdict(event: SubtitleTimingEvent.Verdict): List<SubtitleTimingEffect> {
        if (state != Checking || event.attempt != liveAttempt) return emptyList()
        val fromBack = attemptFromBackToAutomatic
        clearAttempt()
        return when (val result = event.result) {
            is SubtitleTimingEvent.VerdictResult.Corrected -> corrected(result, fromBack)
            is SubtitleTimingEvent.VerdictResult.Rejected -> if (result.referenceCues >= NO_FIT_MIN_REFERENCE_CUES) {
                state = NoFit
                emptyList()
            } else {
                enterOriginal(SubtitleTimingOriginalReason.NO_REFERENCE, fromBack)
            }
            SubtitleTimingEvent.VerdictResult.NoReference -> enterOriginal(SubtitleTimingOriginalReason.NO_REFERENCE, fromBack)
            SubtitleTimingEvent.VerdictResult.PlayerCannot -> enterOriginal(SubtitleTimingOriginalReason.PLAYER_CANNOT, fromBack)
            SubtitleTimingEvent.VerdictResult.EngineUnavailable ->
                enterOriginal(SubtitleTimingOriginalReason.ENGINE_UNAVAILABLE, fromBack)
            SubtitleTimingEvent.VerdictResult.NotEligible -> enterOriginal(SubtitleTimingOriginalReason.NOT_ELIGIBLE, fromBack)
        }
    }

    private fun corrected(result: SubtitleTimingEvent.VerdictResult.Corrected, fromBack: Boolean): List<SubtitleTimingEffect> {
        val summary = result.summary
        val key = subtitleKey ?: return emptyList()
        // Thin-reference bar: a large shift needs a full reference, otherwise the result is dropped. A correction
        // the app could not measure is never known to be small, so a thin reference cannot vouch for it either.
        val large = !summary.measured || abs(summary.shiftMs) > AUTO_LARGE_SHIFT_MS
        if (large && result.referenceCues < NO_FIT_MIN_REFERENCE_CUES) {
            return listOf(Reselect(key, SubtitleMountBase.Original)) +
                enterOriginal(SubtitleTimingOriginalReason.NO_REFERENCE, fromBack)
        }
        // Unmeasured against a full reference: the engine file stays, shown with the copy that names no number,
        // never as in time, and a later step keeps the file rather than folding a shift nobody measured.
        if (!summary.measured || abs(summary.ratePpm) >= RATE_NEGLIGIBLE_PPM) {
            state = CorrectedRate(summary.shiftMs)
            return listOf(notice(SubtitleTimingNotice.N_CORRECTED_RATE))
        }
        state = Corrected(SubtitleTimingSource.REFERENCE, summary.shiftMs, summary.foldable)
        if (abs(summary.shiftMs) < NOTICE_MIN_SHIFT_MS) return emptyList()
        return listOf(notice(SubtitleTimingNotice.N_CORRECTED, SubtitleTimingMath.toTenths(summary.shiftMs)))
    }

    /**
     * The zero write of the open list was not confirmed (rule 1b). The answer replaces what followed the reset:
     * no attempt runs and nothing queued behind the reset writes or saves a timing. The subtitle is still mounted.
     * Use original timing is undone (nothing ran, the corrected file stays). A failed restore keeps its rows (H1),
     * and a state that already says this player cannot check, or a community shift that wrote a known value over
     * the unknown one, runs the rest as listed. Anything else ends in original(playerCannot).
     */
    private fun delayResetFailed(): List<SubtitleTimingEffect> {
        val open = openReset ?: return emptyList()
        openReset = null
        open.undo?.let { before ->
            state = before
            return emptyList()
        }
        val current = state
        val listed = current == Original(SubtitleTimingOriginalReason.PLAYER_CANNOT) ||
            current == Original(SubtitleTimingOriginalReason.RESTORE_FAILED) ||
            (current is Corrected && current.source == SubtitleTimingSource.COMMUNITY)
        if (listed) return open.rest
        clearAttempt()
        val mounts = open.rest.filter { it is MountRaw || it is Reselect }
        return mounts + enterOriginal(SubtitleTimingOriginalReason.PLAYER_CANNOT, open.fromBack && context.settingOn)
    }

    // Rule 3: community shift.

    private fun communityShift(ms: Long): List<SubtitleTimingEffect> {
        if (abs(ms) > HAND_BOUND_TENTHS * MS_PER_TENTH) return emptyList()
        if (!communityShown) communityShiftMs = ms
        return communityEffects()
    }

    private fun communityEffects(): List<SubtitleTimingEffect> {
        val ms = communityShiftMs ?: return emptyList()
        val reason = (state as? Original)?.reason ?: return emptyList()
        val allowed = reason in COMMUNITY_REASONS && !communityShown && subtitleKey != null &&
            context.settingOn && context.communityGate && context.delayAvailable
        if (!allowed) return emptyList()
        communityShown = true
        state = Corrected(SubtitleTimingSource.COMMUNITY, ms, foldable = true)
        return listOf(ApplyDelay(ms), notice(SubtitleTimingNotice.N_COMMUNITY, SubtitleTimingMath.toTenths(ms)))
    }

    // Rule 4: the viewer changes timing.

    private fun change(deltaSeconds: Double, tool: SubtitleTimingEvent.Tool?): List<SubtitleTimingEffect> {
        val key = subtitleKey ?: return emptyList()
        if (!context.delayAvailable) return emptyList()
        val tooFar = tool?.let { listOf(notice(SubtitleTimingNotice.N_TOO_FAR)) }.orEmpty()
        if (!deltaSeconds.isFinite() || abs(deltaSeconds) > 2.0 * HAND_MAX_ABS_S) return tooFar
        val delta = SubtitleTimingMath.tenthsOf(deltaSeconds)
        val engineFile = listOf(MountPrepared(key, SubtitleMountBase.EngineCorrected))
        val (next, before) = when (val current = state) {
            is Hand -> current.copy(tenths = current.tenths + delta) to emptyList()
            is Corrected -> when {
                current.source == SubtitleTimingSource.COMMUNITY -> folded(current.shiftMs, delta) to emptyList()
                current.foldable -> folded(current.shiftMs, delta) to listOf(Reselect(key, SubtitleMountBase.Original))
                else -> onEngineFile(current.shiftMs, delta) to engineFile
            }
            is CorrectedRate -> onEngineFile(current.shiftMs, delta) to engineFile
            Checking -> plainHand(delta) to listOf(CancelAttempt)
            is Original, NoFit -> plainHand(delta) to emptyList()
        }
        if (abs(next.tenths) > HAND_BOUND_TENTHS) return tooFar
        clearAttempt()
        state = next
        val confirmation = tool?.let { notice(SubtitleTimingNotice.N_HAND, next.tenths) }
        return before + ApplyDelay(next.tenths * MS_PER_TENTH) + Save(key, next.toRecord()) +
            listOfNotNull(postFor(next, key), confirmation)
    }

    private fun plainHand(tenths: Long) = Hand(tenths, SubtitleTimingBaseKind.NONE, null, 0, folded = false)

    /** A plain automatic shift folded into the hand value on the original file (rule 4). */
    private fun folded(shiftMs: Long, delta: Long) =
        Hand(SubtitleTimingMath.toTenths(shiftMs) + delta, SubtitleTimingBaseKind.NONE, null, shiftMs, folded = true)

    /** A step on top of the engine's corrected file, kept for this load only (rule 4, H3). */
    private fun onEngineFile(shiftMs: Long, delta: Long) =
        Hand(delta, SubtitleTimingBaseKind.AUTOMATIC, null, shiftMs, folded = false)

    /** H2: only a plain value the viewer set against the original file is ever posted, and never an own file. */
    private fun postFor(hand: Hand, key: String): PostCommunity? {
        val ownFile = subtitleKind == SubtitleKind.FILE || key.startsWith(SUBTITLE_KEY_FILE)
        val plain = hand.baseKind == SubtitleTimingBaseKind.NONE && !hand.folded
        return if (context.postsCommunity && plain && !ownFile) PostCommunity(hand.tenths) else null
    }

    private fun toolRefused(reason: SubtitleTimingMath.HandRefusal): List<SubtitleTimingEffect> {
        if (subtitleKey == null) return emptyList()
        val copy = when (reason) {
            SubtitleTimingMath.HandRefusal.TOO_FAR -> SubtitleTimingNotice.N_TOO_FAR
            SubtitleTimingMath.HandRefusal.TAPS_APART -> SubtitleTimingNotice.N_TAPS_APART
        }
        return listOf(notice(copy))
    }

    /**
     * A frame rate choice keeps the hand value and moves it onto the retimed file, folding a plain automatic
     * shift first; after a rate correction the ratio replaces the engine's file. "Off" keeps the value on
     * the original file. A ratio choice is saved and never posted.
     */
    private fun chooseRatio(ratio: SubtitleFrameRatio?): List<SubtitleTimingEffect> {
        val key = subtitleKey ?: return emptyList()
        if (subtitleKind?.isExternal != true) return emptyList()
        val current = state
        if (ratio == null) {
            val hand = current as? Hand ?: return emptyList()
            if (hand.baseKind != SubtitleTimingBaseKind.RATIO) return emptyList()
            val next = hand.copy(baseKind = SubtitleTimingBaseKind.NONE, ratio = null)
            state = next
            return listOf(Reselect(key, SubtitleMountBase.Original)) + delayWrite(next) + Save(key, next.toRecord())
        }
        val next = when (current) {
            is Hand -> when {
                current.ratio == ratio -> return emptyList()
                // A step on the engine's file is relative to its corrected cues; the ratio replaces that file.
                current.baseKind == SubtitleTimingBaseKind.AUTOMATIC -> ratioHand(ratio)
                else -> current.copy(baseKind = SubtitleTimingBaseKind.RATIO, ratio = ratio)
            }
            is Corrected -> if (current.foldable) {
                folded(current.shiftMs, 0).copy(baseKind = SubtitleTimingBaseKind.RATIO, ratio = ratio)
            } else {
                ratioHand(ratio)
            }
            is CorrectedRate, Checking, is Original, NoFit -> ratioHand(ratio)
        }
        if (abs(next.tenths) > HAND_BOUND_TENTHS) return emptyList()
        val cancel = if (current == Checking) listOf(CancelAttempt) else emptyList()
        clearAttempt()
        state = next
        return cancel + MountPrepared(key, SubtitleMountBase.Ratio(ratio)) + delayWrite(next) + Save(key, next.toRecord())
    }

    private fun ratioHand(ratio: SubtitleFrameRatio) = Hand(0, SubtitleTimingBaseKind.RATIO, ratio, 0, folded = false)

    /** A ratio works on a player with no delay too; there the delay is never written. */
    private fun delayWrite(hand: Hand): List<SubtitleTimingEffect> =
        if (context.delayAvailable) listOf(ApplyDelay(hand.tenths * MS_PER_TENTH)) else emptyList()

    /** "Use original timing": an explicit zero on the original file, protected and saved like any hand value. */
    private fun useOriginal(): List<SubtitleTimingEffect> {
        val key = subtitleKey ?: return emptyList()
        if (state !is Corrected && state !is CorrectedRate) return emptyList()
        val next = plainHand(0)
        state = next
        return listOf(ResetDelay, Reselect(key, SubtitleMountBase.Original), Save(key, next.toRecord())) +
            listOfNotNull(postFor(next, key))
    }

    // Rule 5: back to automatic timing (or remove my timing with the setting off).

    private fun backToAutomatic(): List<SubtitleTimingEffect> {
        val key = subtitleKey ?: return emptyList()
        val current = state
        val protectedState = current is Hand || current == Original(SubtitleTimingOriginalReason.RESTORE_FAILED)
        if (!protectedState) return emptyList()
        clearAttempt()
        val raw = if (subtitleKind?.isExternal == true) Reselect(key, SubtitleMountBase.Original) else null
        return listOf(Forget(key), ResetDelay) + listOfNotNull(raw) + startOrOriginal(fromBackToAutomatic = true)
    }

    private fun notice(copy: SubtitleTimingNotice, tenths: Long? = null) = ShowNotice(SubtitleTimingText(copy, tenths))

    private fun clearAttempt() {
        liveAttempt = null
        attemptFromBackToAutomatic = false
    }

    private fun backRow(settingOn: Boolean) = if (settingOn) SubtitleTimingRow.R_BACK_AUTO else SubtitleTimingRow.R_REMOVE_HAND

    private fun statusOf(state: SubtitleTimingState): SubtitleTimingText = when (state) {
        is Original -> SubtitleTimingText(originalStatus(state.reason))
        Checking -> SubtitleTimingText(SubtitleTimingStatus.ST_CHECKING)
        NoFit -> SubtitleTimingText(SubtitleTimingStatus.ST_ORIGINAL_NOMATCH)
        is CorrectedRate -> SubtitleTimingText(SubtitleTimingStatus.ST_CORRECTED_RATE)
        is Corrected -> when {
            state.source == SubtitleTimingSource.COMMUNITY ->
                SubtitleTimingText(SubtitleTimingStatus.ST_COMMUNITY, SubtitleTimingMath.toTenths(state.shiftMs))
            abs(state.shiftMs) < NOTICE_MIN_SHIFT_MS -> SubtitleTimingText(SubtitleTimingStatus.ST_IN_TIME)
            else -> SubtitleTimingText(SubtitleTimingStatus.ST_CORRECTED, SubtitleTimingMath.toTenths(state.shiftMs))
        }
        is Hand -> when (state.baseKind) {
            SubtitleTimingBaseKind.NONE -> if (state.tenths == 0L) {
                SubtitleTimingText(SubtitleTimingStatus.ST_HAND_ORIGINAL)
            } else {
                SubtitleTimingText(SubtitleTimingStatus.ST_HAND, state.tenths)
            }
            SubtitleTimingBaseKind.RATIO -> SubtitleTimingText(SubtitleTimingStatus.ST_HAND_RATIO, state.tenths, state.ratio)
            SubtitleTimingBaseKind.AUTOMATIC -> SubtitleTimingText(SubtitleTimingStatus.ST_HAND_ON_AUTO, state.tenths)
        }
    }

    private fun originalStatus(reason: SubtitleTimingOriginalReason): SubtitleTimingStatus = when (reason) {
        SubtitleTimingOriginalReason.NONE -> SubtitleTimingStatus.ST_ORIGINAL
        SubtitleTimingOriginalReason.SETTING_OFF -> SubtitleTimingStatus.ST_ORIGINAL_OFF
        SubtitleTimingOriginalReason.NO_REFERENCE -> SubtitleTimingStatus.ST_ORIGINAL_NOREF
        SubtitleTimingOriginalReason.NOT_ELIGIBLE -> SubtitleTimingStatus.ST_ORIGINAL_INELIGIBLE
        SubtitleTimingOriginalReason.PLAYER_CANNOT -> SubtitleTimingStatus.ST_ORIGINAL_PLAYER
        SubtitleTimingOriginalReason.ENGINE_UNAVAILABLE -> SubtitleTimingStatus.ST_ORIGINAL_UNCHECKED
        SubtitleTimingOriginalReason.RESTORE_FAILED -> SubtitleTimingStatus.ST_RESTORE_FAILED
    }

    private companion object {
        const val MS_PER_TENTH = 100L
        const val HAND_BOUND_TENTHS = HAND_MAX_ABS_S * 10

        /** Rule 3: the only states a community shift may change. */
        val COMMUNITY_REASONS = setOf(
            SubtitleTimingOriginalReason.NO_REFERENCE,
            SubtitleTimingOriginalReason.PLAYER_CANNOT,
            SubtitleTimingOriginalReason.ENGINE_UNAVAILABLE,
        )

        val STEP_ROWS = listOf(
            SubtitleTimingRow.R_STEP_EARLIER_COARSE,
            SubtitleTimingRow.R_STEP_LATER_COARSE,
            SubtitleTimingRow.R_STEP_EARLIER_FINE,
            SubtitleTimingRow.R_STEP_LATER_FINE,
        )
    }
}
