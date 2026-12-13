package com.vortx.android.debrid

import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What a waiting NZB row is doing, by the shared vectors' phase names. */
enum class TorBoxWaitPhase(val id: String) {
    STARTING("starting"), QUEUED("queued"), DOWNLOADING("downloading"), FINISHING("finishing"),
    READY("ready"), STILL_PREPARING("stillPreparing"), STOPPED("stopped"), FAILED("failed"),
}

/** How the row is coloured: working, a ready offer, a calm note, or a problem. */
enum class TorBoxWaitTone(val id: String) { WORKING("working"), READY("ready"), INFO("info"), PROBLEM("problem") }

enum class TorBoxWaitAction(val id: String) {
    /** Back for this row: stop waiting here. TorBox keeps the job. */
    STOP_WAITING("stopWaiting"),
    PLAY_NOW("playNow"),
    /** Hide a final word. */
    DISMISS("dismiss"),
}

/**
 * What a source row shows and says while a viewer waits for an uncached NZB on TorBox: a headline, one detail line
 * in plain words (stage, percent, time left), a sentence for TalkBack, and the actions that make sense now.
 */
data class TorBoxWaitRow(
    val phase: TorBoxWaitPhase,
    val tone: TorBoxWaitTone,
    val headline: String,
    /** Stage, percent and time left while waiting; the final word's explanation afterwards. */
    val detail: String?,
    /** The whole row as one sentence for TalkBack, with "percent" spelled out. */
    val spoken: String,
    val percent: Int?,
    /** The progress bar, only when TorBox reports a download percent. */
    val fraction: Float?,
    val actions: List<TorBoxWaitAction>,
) {
    val isWaiting: Boolean get() = TorBoxWaitAction.STOP_WAITING in actions
}

/** What a page watching its waits says as they change, and the stage it has now said for each release. */
data class TorBoxWaitNews(val said: Map<String, TorBoxWaitPhase>, val phases: List<TorBoxWaitPhase>)

/**
 * The words for a waiting NZB row. Every word comes from [words] by its copy id, the shared vectors' copy keys in
 * scripts/tests/fixtures/torbox-wait-row-vectors.json, which the screens read from strings_torbox_wait.xml and the
 * Apple twin replays too, so every app shows and says the same thing. A new stage is announced once; a new percent
 * or time is not. Mirrors the Apple `TorBoxUsenetWaitPresentation`.
 */
internal object TorBoxUsenetWaitPresentation {
    val COPY_IDS: List<String> = listOf(
        "headline.starting", "headline.preparing", "headline.ready", "headline.stillPreparing", "headline.stopped",
        "headline.failed", "stage.queued", "stage.downloading", "stage.finishing", "percent.visual", "percent.spoken",
        "eta.lessThanMinute", "eta.minutes.one", "eta.minutes.other", "eta.anHour", "eta.hours", "detail.ready",
        "detail.stillPreparing", "detail.stopped", "detail.failed", "announce.starting", "announce.queued",
        "announce.downloading", "announce.finishing", "announce.ready", "announce.stillPreparing", "announce.stopped",
        "announce.failed", "action.stopWaiting", "action.playNow", "action.dismiss", "hint.stopWaiting",
        "hint.playNow", "hint.dismiss",
    )

    /** What a play says when the viewer stopped waiting once TorBox held the job (usenetPlaybackFailure). */
    const val STOPPED_MESSAGE =
        "Stopped waiting. TorBox carries on preparing this NZB in your account, so select this source again later to play it."
    /** What a play says when the viewer stopped waiting before TorBox held a job. */
    const val STOPPED_BEFORE_JOB_MESSAGE = "Stopped waiting."
    /** What a play says when the wait limit passed. */
    const val STILL_PREPARING_MESSAGE =
        "TorBox is still preparing this NZB. It carries on in your account, so select this source again later to play it without starting over."

    fun row(status: TorBoxUsenetWaitBoard.Status, words: (String) -> String): TorBoxWaitRow = when (status) {
        is TorBoxUsenetWaitBoard.Status.Waiting -> {
            val progress = status.progress
            when {
                progress == null -> {
                    val headline = words("headline.starting")
                    TorBoxWaitRow(TorBoxWaitPhase.STARTING, TorBoxWaitTone.WORKING, headline, null, "$headline.",
                        null, null, listOf(TorBoxWaitAction.STOP_WAITING))
                }
                progress.stage == TorBoxUsenetProgress.Stage.FAILED -> final(TorBoxWaitPhase.FAILED, words)
                else -> waiting(progress, words)
            }
        }
        TorBoxUsenetWaitBoard.Status.Ready -> final(TorBoxWaitPhase.READY, words)
        is TorBoxUsenetWaitBoard.Status.StillPreparing -> final(TorBoxWaitPhase.STILL_PREPARING, words)
        TorBoxUsenetWaitBoard.Status.Stopped -> final(TorBoxWaitPhase.STOPPED, words)
        TorBoxUsenetWaitBoard.Status.Failed -> final(TorBoxWaitPhase.FAILED, words)
    }

    fun phase(status: TorBoxUsenetWaitBoard.Status): TorBoxWaitPhase = when (status) {
        is TorBoxUsenetWaitBoard.Status.Waiting -> status.progress?.let { phase(it.stage) } ?: TorBoxWaitPhase.STARTING
        TorBoxUsenetWaitBoard.Status.Ready -> TorBoxWaitPhase.READY
        is TorBoxUsenetWaitBoard.Status.StillPreparing -> TorBoxWaitPhase.STILL_PREPARING
        TorBoxUsenetWaitBoard.Status.Stopped -> TorBoxWaitPhase.STOPPED
        TorBoxUsenetWaitBoard.Status.Failed -> TorBoxWaitPhase.FAILED
    }

    /**
     * What TalkBack says when a row moves from [from] to [to]: only a new stage or a final word, never a new percent
     * or time, and nothing when a row goes away.
     */
    fun announcement(from: TorBoxUsenetWaitBoard.Status?, to: TorBoxUsenetWaitBoard.Status?,
                     words: (String) -> String): String? {
        if (to == null) return null
        val next = phase(to)
        if (from != null && phase(from) == next) return null
        return words("announce.${next.id}")
    }

    /**
     * What TalkBack says when a page watching [statuses] sees them change. [said] is the stage last said for each
     * release, null when the page has just opened, which says nothing about rows already showing. [starting] are the
     * releases whose tapped play is still starting: their Ready is held back, because that play nearly always starts
     * by itself and clears the row, so the offer is said only when it outlives the play.
     */
    fun news(
        said: Map<String, TorBoxWaitPhase>?,
        statuses: Map<String, TorBoxUsenetWaitBoard.Status>,
        starting: Set<String>,
    ): TorBoxWaitNews {
        val phases = mutableListOf<TorBoxWaitPhase>()
        val next = buildMap {
            for (key in statuses.keys.sorted()) {
                val now = phase(statuses.getValue(key))
                if (now == TorBoxWaitPhase.READY && key in starting) {
                    // Held: keep the stage said before, so the offer is said once the play returns without playing.
                    said?.get(key)?.let { put(key, it) }
                    continue
                }
                put(key, now)
                if (said != null && said[key] != now) phases += now
            }
        }
        return TorBoxWaitNews(next, phases)
    }

    /**
     * The release a row's wait belongs to: the NZB's own hash when the source carried one, else the md5 of its first
     * link. Null for a row with no NZB link, which never waits.
     */
    fun key(usenetUrls: List<String>, knownHash: String?): String? {
        val first = usenetUrls.firstOrNull()?.takeIf { it.isNotEmpty() } ?: return null
        return TorBoxUsenetWait.key(first, knownHash?.takeIf { it.isNotEmpty() })
    }

    /**
     * True when a failed tapped play's message is one its waiting row already says (stopped, or still preparing at the
     * limit), so the screen shows the row instead of an error. A play that never waited has no row.
     */
    fun rowCarries(message: String?, waited: Boolean): Boolean =
        waited && message in setOf(STOPPED_MESSAGE, STOPPED_BEFORE_JOB_MESSAGE, STILL_PREPARING_MESSAGE)

    fun fill(template: String, number: Int): String = template.replace("{n}", number.toString())

    /** Rounded to the nearest minute, half up. Ninety minutes and more reads in hours. */
    fun timeLeft(seconds: Int, words: (String) -> String): String {
        if (seconds < 60) return words("eta.lessThanMinute")
        val minutes = (seconds + 30) / 60
        if (minutes < 60) return fill(words(if (minutes == 1) "eta.minutes.one" else "eta.minutes.other"), minutes)
        if (minutes < 90) return words("eta.anHour")
        return fill(words("eta.hours"), (minutes + 30) / 60)
    }

    private fun phase(stage: TorBoxUsenetProgress.Stage): TorBoxWaitPhase = when (stage) {
        TorBoxUsenetProgress.Stage.QUEUED -> TorBoxWaitPhase.QUEUED
        TorBoxUsenetProgress.Stage.DOWNLOADING -> TorBoxWaitPhase.DOWNLOADING
        // A ready look can land just before the ready word: it still reads as finishing until then.
        TorBoxUsenetProgress.Stage.FINISHING, TorBoxUsenetProgress.Stage.READY -> TorBoxWaitPhase.FINISHING
        TorBoxUsenetProgress.Stage.FAILED -> TorBoxWaitPhase.FAILED
    }

    private fun waiting(progress: TorBoxUsenetProgress, words: (String) -> String): TorBoxWaitRow {
        val phase = phase(progress.stage)
        val stage = words("stage.${phase.id}")
        // Finishing reports the finished download as 100 percent, which is no help while TorBox unpacks.
        val percent = if (phase == TorBoxWaitPhase.FINISHING) null else progress.percent
        val time = progress.secondsRemaining?.let { timeLeft(it, words) }
        val shown = listOfNotNull(stage, percent?.let { fill(words("percent.visual"), it) }, time)
        val said = listOfNotNull(stage, percent?.let { fill(words("percent.spoken"), it) }, time)
        val headline = words("headline.preparing")
        return TorBoxWaitRow(phase, TorBoxWaitTone.WORKING, headline, shown.joinToString(", "),
            "$headline. ${said.joinToString(", ")}.", percent,
            if (percent == null) null else progress.fraction?.toFloat(), listOf(TorBoxWaitAction.STOP_WAITING))
    }

    private fun final(phase: TorBoxWaitPhase, words: (String) -> String): TorBoxWaitRow {
        val headline = words("headline.${phase.id}")
        val detail = words("detail.${phase.id}")
        val (tone, actions) = when (phase) {
            TorBoxWaitPhase.READY ->
                TorBoxWaitTone.READY to listOf(TorBoxWaitAction.PLAY_NOW, TorBoxWaitAction.DISMISS)
            TorBoxWaitPhase.FAILED -> TorBoxWaitTone.PROBLEM to listOf(TorBoxWaitAction.DISMISS)
            else -> TorBoxWaitTone.INFO to listOf(TorBoxWaitAction.DISMISS)
        }
        return TorBoxWaitRow(phase, tone, headline, detail, "$headline. $detail", null, null, actions)
    }
}

/**
 * The wait a detail page holds for one tapped NZB play. It begins only when the account has TorBox, so a wait can
 * never send anything to TorBox on its own: the resolver still needs the viewer's tap to create a job. Every call
 * checks the board still holds this wait, so an older play never clears or stops a newer wait for the same release.
 */
internal class TorBoxUsenetWaitTicket private constructor(
    val key: String,
    val owner: String,
    val wait: TorBoxUsenetWait,
    private val board: TorBoxUsenetWaitBoard,
) {
    /** The viewer stopped this wait (Stop waiting, or leaving the page): the row already says so. */
    val stoppedByViewer: Boolean
        get() = board.holds(key, wait.token) && board.status(key, owner) == TorBoxUsenetWaitBoard.Status.Stopped

    /** Back, or any other way off the page: stop waiting. TorBox keeps the job, and a ready offer stays. */
    fun leavePage() {
        if (board.holds(key, wait.token)) board.stop(key, owner)
    }

    /** The play started: the row goes back to a plain source row. */
    fun played() {
        if (board.holds(key, wait.token)) board.clear(key, owner)
    }

    fun isSame(other: TorBoxUsenetWaitTicket?): Boolean = other?.wait?.token === wait.token

    companion object {
        /**
         * [playIsWanted] turns false once the page that began the wait went away or withdrew the play. A wait that
         * then ends without a final word says Stopped on the row instead of vanishing, and TorBox keeps the job,
         * exactly like Back on the Apple apps.
         */
        fun begin(
            key: String?,
            owner: String?,
            torBoxConfigured: Boolean,
            board: TorBoxUsenetWaitBoard = TorBoxUsenetWaitBoard.shared,
            playIsWanted: () -> Boolean = { true },
        ): TorBoxUsenetWaitTicket? {
            if (!torBoxConfigured || key == null || owner == null) return null
            val held = board.begin(key, owner)
            val wait = TorBoxUsenetWait(held.token, held.limitMs, held.schedule) { update ->
                if (update == TorBoxUsenetWait.Update.Ended && !playIsWanted() && board.holds(key, held.token)) {
                    board.stop(key, owner)
                }
                held.onUpdate(update)
            }
            return TorBoxUsenetWaitTicket(key, owner, wait, board)
        }
    }
}

/** The TorBox waits one detail page began, so leaving that page stops exactly those and no other page's. */
internal class TorBoxUsenetWaitPage {
    private val lock = Any()
    private val tickets = HashMap<String, TorBoxUsenetWaitTicket>()
    private val startingKeys = MutableStateFlow<Set<String>>(emptySet())

    /** The releases whose tapped play on this page is still resolving or starting, so their Ready is not said early. */
    val starting: StateFlow<Set<String>> = startingKeys.asStateFlow()

    /** A tapped NZB play: begins its wait when the account has TorBox, else null and the play keeps the short check. */
    fun begin(
        key: String?,
        owner: String?,
        torBoxConfigured: Boolean,
        board: TorBoxUsenetWaitBoard = TorBoxUsenetWaitBoard.shared,
        playIsWanted: () -> Boolean = { true },
    ): TorBoxUsenetWaitTicket? {
        val ticket = TorBoxUsenetWaitTicket.begin(key, owner, torBoxConfigured, board, playIsWanted) ?: return null
        synchronized(lock) {
            tickets[ticket.key] = ticket
            startingKeys.value = tickets.keys.toSet()
        }
        return ticket
    }

    /** True while this page's play for the release is still resolving: a second tap on the row adds nothing. */
    fun isWaiting(key: String?): Boolean = key != null && synchronized(lock) { key in tickets }

    fun keys(): Set<String> = synchronized(lock) { tickets.keys.toSet() }

    /**
     * The play returned, having started or not: this page no longer needs to stop it, and a Ready offer still on the
     * row is said now. A final word stays on the row.
     */
    fun finished(ticket: TorBoxUsenetWaitTicket?) {
        if (ticket == null) return
        synchronized(lock) {
            if (ticket.isSame(tickets[ticket.key])) tickets.remove(ticket.key)
            startingKeys.value = tickets.keys.toSet()
        }
    }

    /** Back, or any other way off the page: stop every wait this page began. TorBox keeps the jobs. */
    fun leave() {
        val leaving = synchronized(lock) {
            tickets.values.toList().also {
                tickets.clear()
                startingKeys.value = emptySet()
            }
        }
        leaving.forEach { it.leavePage() }
    }
}

/**
 * Hands a viewer's TorBox wait from the detail page down to the usenet route, without widening every resolve
 * signature in between. The platform resolver reads it only for a tapped source.
 */
internal class TorBoxUsenetWaitElement(val wait: TorBoxUsenetWait) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<TorBoxUsenetWaitElement>
}

/** A tapped NZB play whose outcome its waiting row already shows (stopped, or still preparing at the limit). */
internal class TorBoxWaitShownOnRow(message: String) : IllegalStateException(message)
