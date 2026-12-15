package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.TorBoxUsenetWait
import com.vortx.android.debrid.TorBoxUsenetWaitBoard
import com.vortx.android.debrid.TorBoxUsenetWaitElement
import com.vortx.android.debrid.TorBoxUsenetWaitPresentation
import com.vortx.android.debrid.TorBoxWaitShownOnRow
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** The waits a detail page holds: when one begins, what a play's outcome becomes, and what leaving does. */
class DetailTorBoxWaitsTest {
    private val owner = "account#1"
    private val nzb = StreamSource(id = "nzb", addon = "Indexer", title = "Release", nzbUrl = "https://indexer.invalid/getnzb?id=42")
    private val key = requireNotNull(TorBoxUsenetWaitPresentation.key(nzb.usenetUrls, null))
    private val board = TorBoxUsenetWaitBoard()
    private val waits = DetailTorBoxWaits(board)

    @Test fun aWaitBeginsOnlyForAShownPageAnNzbRowAnAccountAndTorBox() = runBlocking {
        var asked = 0
        val torBox: suspend () -> Boolean = { asked++; true }
        assertNull("the page is not on screen", waits.begin(nzb, owner, torBox))
        waits.show()
        assertNull("a direct row never waits", waits.begin(StreamSource(id = "d", addon = "a", title = "t", url = "https://x.invalid/v.mkv"), owner, torBox))
        assertNull("no account, no wait", waits.begin(nzb, null, torBox))
        assertEquals("TorBox is only checked for an NZB row on a shown page", 0, asked)
        assertNull("without TorBox the play keeps the short check", waits.begin(nzb, owner) { false })
        val ticket = requireNotNull(waits.begin(nzb, owner, torBox))
        assertEquals(1, asked)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key, owner))
        assertTrue(waits.budget(ticket).remainingMs() > TorBoxUsenetWait.STANDARD_LIMIT_MS)
    }

    @Test fun theUsenetRouteSeesTheWaitAndAPlayThatStartsClearsTheRow() = runBlocking {
        waits.show()
        val ticket = requireNotNull(waits.begin(nzb, owner) { true })
        val result = waits.run(ticket) {
            assertSame(ticket.wait, currentCoroutineContext()[TorBoxUsenetWaitElement]?.wait)
            assertEquals("the play is starting, so its Ready is held", setOf(key), waits.starting.value)
            ticket.wait.onUpdate(TorBoxUsenetWait.Update.Ready)
            Result.success("https://cdn.invalid/video.mkv")
        }
        assertEquals("https://cdn.invalid/video.mkv", result?.getOrNull())
        assertNull("the row goes back to a plain source row", board.status(key, owner))
        assertTrue("a play that returned is no longer starting", waits.starting.value.isEmpty())
        assertNull("a play without a wait is passed straight through", waits.run<String>(null) { null })
    }

    @Test fun stopWaitingEndsThePlayAtOnceAndTheRowSaysSo() = runBlocking {
        waits.show()
        val ticket = requireNotNull(waits.begin(nzb, owner) { true })
        val started = CompletableDeferred<Unit>()
        val play = async(start = CoroutineStart.UNDISPATCHED) {
            waits.run<String>(ticket) {
                started.complete(Unit)
                // The viewer's own usenet providers are still trying: nothing here checks the wait.
                awaitCancellation()
            }
        }
        started.await()
        waits.stop(key, owner)
        val result = requireNotNull(play.await())
        val failure = result.exceptionOrNull()
        assertTrue(failure is TorBoxWaitShownOnRow)
        assertEquals(TorBoxUsenetWaitPresentation.STOPPED_MESSAGE, requireNotNull(failure).message)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
    }

    @Test fun anAnswerThatArrivesAfterStopWaitingIsReleasedAndNeverPlays() = runBlocking {
        waits.show()
        val ticket = requireNotNull(waits.begin(nzb, owner) { true })
        val started = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        val released = mutableListOf<String>()
        val play = async(start = CoroutineStart.UNDISPATCHED) {
            waits.run<String>(ticket, discard = { released += it.getOrThrow() }) {
                // A provider that does not notice the stop and still answers.
                withContext(NonCancellable) {
                    started.complete(Unit)
                    gate.await()
                }
                Result.success("https://cdn.invalid/late.mkv")
            }
        }
        started.await()
        waits.stop(key, owner)
        gate.complete(Unit)
        val result = requireNotNull(play.await())
        assertTrue(result.exceptionOrNull() is TorBoxWaitShownOnRow)
        assertEquals(listOf("https://cdn.invalid/late.mkv"), released)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
    }

    @Test fun anAnswerThatLandsJustAsTheViewerStopsIsReleasedAndNeverPlays() = runBlocking {
        waits.show()
        val ticket = requireNotNull(waits.begin(nzb, owner) { true })
        val released = mutableListOf<String>()
        val play = async(start = CoroutineStart.UNDISPATCHED) {
            waits.run<String>(ticket, discard = { released += it.getOrThrow() }) {
                Result.success("https://cdn.invalid/edge.mkv")
            }
        }
        // The resolve runs and answers in full; Stop waiting lands before the page reads that answer.
        yield()
        waits.stop(key, owner)
        val result = requireNotNull(play.await())
        assertTrue(result.exceptionOrNull() is TorBoxWaitShownOnRow)
        assertEquals("the answer's usenet lease is released, not left open", listOf("https://cdn.invalid/edge.mkv"), released)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
    }

    @Test fun anAnswerThatLandsAsANewerWaitTakesOverIsReleasedAndLeavesTheNewerWait() = runBlocking {
        waits.show()
        val older = requireNotNull(waits.begin(nzb, owner) { true })
        val released = mutableListOf<String>()
        val play = async(start = CoroutineStart.UNDISPATCHED) {
            waits.run<String>(older, discard = { released += it.getOrThrow() }) {
                Result.success("https://cdn.invalid/older.mkv")
            }
        }
        // The older resolve answers; a newer tap on the same release begins its own wait before the page reads it.
        yield()
        val newer = requireNotNull(waits.begin(nzb, owner) { true })
        val result = requireNotNull(play.await())
        assertTrue(result.exceptionOrNull() is TorBoxWaitShownOnRow)
        assertEquals(listOf("https://cdn.invalid/older.mkv"), released)
        assertEquals("the newer wait keeps its row", TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key, owner))
        assertFalse(newer.wait.token.isStopped)
    }

    @Test fun theLimitShowsOnTheRowAndARealFailureStillShowsItsMessage() = runBlocking {
        waits.show()
        val limit = requireNotNull(waits.begin(nzb, owner) { true })
        val timedOut = waits.run(limit) {
            limit.wait.onUpdate(TorBoxUsenetWait.Update.StillPreparing(null))
            Result.failure<String>(IllegalStateException(TorBoxUsenetWaitPresentation.STILL_PREPARING_MESSAGE))
        }
        assertTrue(timedOut?.exceptionOrNull() is TorBoxWaitShownOnRow)
        assertEquals(TorBoxUsenetWaitBoard.Status.StillPreparing(null), board.status(key, owner))

        val broken = requireNotNull(waits.begin(nzb, owner) { true })
        val failed = waits.run(broken) {
            broken.wait.onUpdate(TorBoxUsenetWait.Update.Ended)
            Result.failure<String>(IllegalStateException("No playable video matched this Usenet source."))
        }
        assertFalse(failed?.exceptionOrNull() is TorBoxWaitShownOnRow)
        assertTrue(waits.starting.value.isEmpty())
        assertEquals("No playable video matched this Usenet source.", failed?.exceptionOrNull()?.message)
        assertNull("a wait that ends with no word on an open page is forgotten", board.status(key, owner))
    }

    @Test fun leavingThePageStopsItsWaitsAndAWithdrawnPlaySaysStopped() = runBlocking {
        waits.show()
        val ticket = requireNotNull(waits.begin(nzb, owner) { true })
        waits.leave()
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
        assertTrue(ticket.wait.token.isStopped)
        assertNull("a page off screen begins nothing", waits.begin(nzb, owner) { true })

        waits.show()
        val started = CompletableDeferred<Unit>()
        val play = launch(start = CoroutineStart.UNDISPATCHED) {
            val inner = requireNotNull(waits.begin(nzb, owner) { true })
            waits.run<String>(inner) {
                started.complete(Unit)
                try { awaitCancellation() } finally { inner.wait.onUpdate(TorBoxUsenetWait.Update.Ended) }
            }
        }
        started.await()
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key, owner))
        play.cancel()
        play.join()
        yield()
        assertEquals("a play withdrawn mid wait keeps a Stopped word, not a vanished row",
            TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
    }

    @Test fun theRowsFollowTheAccount() = runBlocking {
        waits.show()
        requireNotNull(waits.begin(nzb, owner) { true })
        assertEquals(mapOf(key to TorBoxUsenetWaitBoard.Status.Waiting(null)), waits.statuses(flowOf(0L)) { owner }.first())
        assertEquals(emptyMap<String, TorBoxUsenetWaitBoard.Status>(), waits.statuses(flowOf(0L)) { "account#2" }.first())
        assertEquals(emptyMap<String, TorBoxUsenetWaitBoard.Status>(), waits.statuses(flowOf(0L)) { null }.first())
        waits.dismiss(key, owner)
        assertNull(board.status(key, owner))
    }
}
