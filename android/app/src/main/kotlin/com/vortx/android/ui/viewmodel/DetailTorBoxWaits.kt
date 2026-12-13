package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.TorBoxUsenetWaitBoard
import com.vortx.android.debrid.TorBoxUsenetWaitElement
import com.vortx.android.debrid.TorBoxUsenetWaitPage
import com.vortx.android.debrid.TorBoxUsenetWaitPresentation
import com.vortx.android.debrid.TorBoxUsenetWaitTicket
import com.vortx.android.debrid.TorBoxWaitShownOnRow
import com.vortx.android.debrid.usenetRouteTimeoutMs
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf

/**
 * The TorBox usenet waits one detail page holds. A wait begins only for the NZB row the viewer tapped, only while the
 * page is on screen, and only when the account has TorBox: automatic picks, the next episode and the player's own
 * source picker keep the short check. Leaving the page stops every wait it began and TorBox keeps the jobs, so
 * selecting the source again picks the download up. Mirrors the Apple `TorBoxUsenetWaitPage` wiring.
 *
 * One deliberate difference from Apple: an Android detail page has one play in flight at a time
 * (`Playback.Resolving`), and every play path on the page gates on it, so the other source rows stay disabled while a
 * wait runs. The viewer chooses Stop waiting, or Back, to pick another source; the wait's own row stays live
 * throughout. Releasing that state mid wait would let a second play cancel or race the waiting one.
 */
internal class DetailTorBoxWaits(private val board: TorBoxUsenetWaitBoard = TorBoxUsenetWaitBoard.shared) {
    private val page = TorBoxUsenetWaitPage()
    @Volatile private var shown = false

    /** The releases whose tapped play is still starting: TalkBack holds their Ready until the play returns. */
    val starting: StateFlow<Set<String>> get() = page.starting

    /** The detail page is on screen: a tapped NZB row may wait for TorBox. */
    fun show() {
        shown = true
    }

    /** Back, the player taking over, or another page: stop every wait this page began. TorBox keeps the jobs. */
    fun leave() {
        shown = false
        page.leave()
    }

    /** A tapped NZB row's wait, or null when this play keeps the short check. */
    suspend fun begin(source: StreamSource, owner: String?, torBoxConfigured: suspend () -> Boolean): TorBoxUsenetWaitTicket? {
        if (!shown || !source.isUsenet || owner == null) return null
        val key = TorBoxUsenetWaitPresentation.key(source.usenetUrls, source.usenetKnownHash) ?: return null
        if (!torBoxConfigured()) return null
        val play = currentCoroutineContext()[Job]
        return page.begin(key, owner, torBoxConfigured = true, board = board) { shown && play?.isCancelled != true }
    }

    /** Room for the whole usenet route plus the viewer's wait, so the page never cuts a wait short of its limit. */
    fun budget(ticket: TorBoxUsenetWaitTicket): EpisodeResolutionBudget {
        val ms = usenetRouteTimeoutMs(ticket.wait) + ROUTE_SLACK_MS
        return EpisodeResolutionBudget(outerMs = ms, candidateMs = ms)
    }

    /**
     * Runs one play's resolve with its wait in reach of the usenet route. Stop waiting ends the resolve at once, even
     * while the viewer's own usenet providers are still trying, so nothing plays after the viewer stopped. A stopped or
     * timed out wait comes back as [TorBoxWaitShownOnRow]: the row already says so, the screen shows no error.
     * [discard] releases an answer that came back after the viewer stopped, which never plays.
     */
    suspend fun <T> run(
        ticket: TorBoxUsenetWaitTicket?,
        discard: (Result<T>) -> Unit = {},
        resolve: suspend () -> Result<T>?,
    ): Result<T>? {
        if (ticket == null) return resolve()
        try {
            var stopped = false
            val outcome = coroutineScope {
                val job = async(TorBoxUsenetWaitElement(ticket.wait)) {
                    // A cancelled resolve that still finished would drop its answer: release it here.
                    resolve().also { if (it != null && !isActive) discard(it) }
                }
                val handler = ticket.wait.token.onStop { job.cancel() }
                try {
                    job.await()
                } catch (cancelled: CancellationException) {
                    // The page's own cancellation (Back, a new target) goes on up; only Stop waiting is caught here.
                    currentCoroutineContext().ensureActive()
                    stopped = true
                    null
                } finally {
                    ticket.wait.token.removeHandler(handler)
                }
            }
            if (stopped || ticket.wait.token.isStopped) {
                // The viewer stopped waiting, or a newer wait took this release over: nothing plays from here.
                outcome?.let(discard)
                return Result.failure(TorBoxWaitShownOnRow(TorBoxUsenetWaitPresentation.STOPPED_MESSAGE))
            }
            val failure = outcome?.exceptionOrNull()
            if (TorBoxUsenetWaitPresentation.rowCarries(failure?.message, waited = true)) {
                return Result.failure(TorBoxWaitShownOnRow(requireNotNull(failure?.message)))
            }
            if (outcome?.isSuccess == true) ticket.played()
            return outcome
        } finally {
            page.finished(ticket)
        }
    }

    /** This account's waits by release key, following an account change. */
    @OptIn(ExperimentalCoroutinesApi::class)
    fun statuses(revisions: Flow<Long>, owner: () -> String?): Flow<Map<String, TorBoxUsenetWaitBoard.Status>> =
        revisions.flatMapLatest { owner()?.let(board::statuses) ?: flowOf(emptyMap()) }

    /** Stop waiting for one row. TorBox keeps the job. */
    fun stop(key: String, owner: String?) {
        if (owner != null) board.stop(key, owner)
    }

    /** Hide a row's final word. */
    fun dismiss(key: String, owner: String?) {
        if (owner != null) board.clear(key, owner)
    }

    private companion object {
        /** The page's own steps around the route: admission, the owner check, the first frame. */
        const val ROUTE_SLACK_MS = 15_000L
    }
}
