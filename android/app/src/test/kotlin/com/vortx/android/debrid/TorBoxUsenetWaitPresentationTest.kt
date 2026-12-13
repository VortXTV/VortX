package com.vortx.android.debrid

import com.vortx.android.R
import com.vortx.android.engine.usenetPlaybackFailure
import com.vortx.android.ui.components.TorBoxWaitWords
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

/**
 * Replays the shared TorBox wait row vectors (scripts/tests/fixtures/torbox-wait-row-vectors.json) against the Android
 * presentation, then checks the strings file the screens read, the wait a page holds for one tapped NZB play, and the
 * screen wiring. The Apple twin replays the same file, so every app shows and says the same words.
 */
class TorBoxUsenetWaitPresentationTest {
    private val vectors = JSONObject(sharedFixture("torbox-wait-row-vectors.json").readText())
    private val copy: Map<String, String> = vectors.getJSONObject("copy").let { c ->
        c.keys().asSequence().associateWith { c.getString(it) }
    }
    private val words: (String) -> String = { id -> copy.getValue(id) }
    private val owner = "owner-a"

    @Test fun theVectorsFileIsTheOneThisTwinReads() {
        assertEquals("vortx.torbox-wait-row.vectors", vectors.getString("schema"))
        assertEquals(copy.keys, TorBoxUsenetWaitPresentation.COPY_IDS.toSet())
        assertEquals(copy.size, TorBoxUsenetWaitPresentation.COPY_IDS.size)
    }

    @Test fun theStringsFileCarriesTheSharedCopyWordForWord() {
        val file = File(requireNotNull(System.getProperty("user.dir")), "src/main/res/values/strings_torbox_wait.xml")
            .takeIf(File::isFile) ?: File("app/src/main/res/values/strings_torbox_wait.xml")
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).getElementsByTagName("string")
        val strings = (0 until nodes.length).map { nodes.item(it) as Element }
            .associate { it.getAttribute("name") to it.textContent }
        assertEquals(TorBoxUsenetWaitPresentation.COPY_IDS.map(TorBoxWaitWords::resourceName).toSet(), strings.keys)
        TorBoxUsenetWaitPresentation.COPY_IDS.forEach { id ->
            assertEquals(id, copy.getValue(id), strings.getValue(TorBoxWaitWords.resourceName(id)))
        }
        // Each copy id reads its own resource.
        assertEquals(TorBoxUsenetWaitPresentation.COPY_IDS.toSet(), TorBoxWaitWords.RESOURCES.keys)
        TorBoxWaitWords.RESOURCES.forEach { (id, res) ->
            assertEquals(id, R.string::class.java.getField(TorBoxWaitWords.resourceName(id)).getInt(null), res)
        }
        val all = strings.values.joinToString(" ")
        assertFalse("no em or en dashes", all.contains('\u2014') || all.contains('\u2013'))
    }

    @Test fun rowsMatchTheSharedVectors() {
        each("rows") { vector, id ->
            val row = TorBoxUsenetWaitPresentation.row(requireNotNull(status(vector.getJSONObject("status"))), words)
            val expect = vector.getJSONObject("expect")
            assertEquals(id, expect.getString("phase"), row.phase.id)
            assertEquals(id, expect.getString("tone"), row.tone.id)
            assertEquals(id, expect.getString("headline"), row.headline)
            assertEquals(id, expect.optString("detail").takeUnless { expect.isNull("detail") }, row.detail)
            assertEquals(id, expect.getString("spoken"), row.spoken)
            assertEquals(id, if (expect.isNull("percent")) null else expect.getInt("percent"), row.percent)
            assertEquals(id, strings(expect.getJSONArray("actions")), row.actions.map { it.id })
            row.percent?.let { assertEquals(id, it, (requireNotNull(row.fraction) * 100).toInt()) }
        }
    }

    @Test fun announcementsMatchTheSharedVectors() {
        each("announcements") { vector, id ->
            val said = TorBoxUsenetWaitPresentation.announcement(status(vector.opt("from")), status(vector.opt("to")), words)
            assertEquals(id, vector.optString("expect").takeUnless { vector.isNull("expect") }, said)
        }
    }

    @Test fun newsMatchesTheSharedVectors() {
        each("news") { vector, id ->
            var said: Map<String, TorBoxWaitPhase>? = null
            val steps = vector.getJSONArray("steps")
            for (i in 0 until steps.length()) {
                val step = steps.getJSONObject(i)
                val raw = step.getJSONObject("statuses")
                val statuses = raw.keys().asSequence().associateWith { requireNotNull(status(raw.getJSONObject(it))) }
                val news = TorBoxUsenetWaitPresentation.news(said, statuses, strings(step.getJSONArray("starting")).toSet())
                said = news.said
                assertEquals("$id, step ${i + 1}", strings(step.getJSONArray("expect")),
                    news.phases.map { words("announce.${it.id}") })
            }
        }
    }

    @Test fun keysMatchTheSharedVectors() {
        each("keys") { vector, id ->
            val key = TorBoxUsenetWaitPresentation.key(strings(vector.getJSONArray("urls")),
                vector.optString("knownHash").takeUnless { vector.isNull("knownHash") })
            assertEquals(id, vector.optString("expect").takeUnless { vector.isNull("expect") }, key)
        }
    }

    @Test fun aFailedPlayShowsItsMessageOnlyWhenTheRowDoesNot() {
        // The words the resolver uses for a stopped or a timed out wait are the ones the row stands in for.
        assertEquals(TorBoxUsenetWaitPresentation.STOPPED_MESSAGE,
            usenetPlaybackFailure(DebridResolver.DebridException.WaitStopped).message)
        assertEquals(TorBoxUsenetWaitPresentation.STOPPED_BEFORE_JOB_MESSAGE,
            usenetPlaybackFailure(DebridResolver.DebridException.WaitStoppedBeforeJob).message)
        assertEquals(TorBoxUsenetWaitPresentation.STILL_PREPARING_MESSAGE,
            usenetPlaybackFailure(DebridResolver.DebridException.NotReady).message)
        assertTrue(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWaitPresentation.STOPPED_MESSAGE, waited = true))
        assertTrue(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWaitPresentation.STOPPED_BEFORE_JOB_MESSAGE, waited = true))
        assertTrue(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWaitPresentation.STILL_PREPARING_MESSAGE, waited = true))
        assertFalse("a play that never waited has no row",
            TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWaitPresentation.STILL_PREPARING_MESSAGE, waited = false))
        assertFalse(TorBoxUsenetWaitPresentation.rowCarries("No playable video matched this Usenet source.", waited = true))
    }

    @Test fun aTicketBeginsOnlyWithTorBoxAndLeavingStopsItWithoutTouchingANewerWait() {
        val board = TorBoxUsenetWaitBoard()
        assertNull("without TorBox nothing can reach TorBox through a wait",
            TorBoxUsenetWaitTicket.begin("release", owner, torBoxConfigured = false, board = board))
        assertNull(TorBoxUsenetWaitTicket.begin(null, owner, torBoxConfigured = true, board = board))
        val ticket = requireNotNull(TorBoxUsenetWaitTicket.begin("release", owner, torBoxConfigured = true, board = board))
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status("release", owner))
        ticket.leavePage()
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status("release", owner))
        assertTrue(ticket.wait.token.isStopped)
        assertTrue(ticket.stoppedByViewer)

        val ready = requireNotNull(TorBoxUsenetWaitTicket.begin("ready", owner, torBoxConfigured = true, board = board))
        ready.wait.onUpdate(TorBoxUsenetWait.Update.Ready)
        ready.leavePage()
        assertEquals("leaving keeps a ready offer", TorBoxUsenetWaitBoard.Status.Ready, board.status("ready", owner))
        ready.played()
        assertNull("playing clears the row", board.status("ready", owner))

        val older = requireNotNull(TorBoxUsenetWaitTicket.begin("same", owner, torBoxConfigured = true, board = board))
        val newer = requireNotNull(TorBoxUsenetWaitTicket.begin("same", owner, torBoxConfigured = true, board = board))
        older.played()
        older.leavePage()
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status("same", owner))
        assertFalse(newer.wait.token.isStopped)
    }

    @Test fun aPageThatWentAwaySaysStoppedInsteadOfDroppingTheRow() {
        val board = TorBoxUsenetWaitBoard()
        var open = true
        val ticket = requireNotNull(TorBoxUsenetWaitTicket.begin("release", owner, true, board) { open })
        ticket.wait.onUpdate(TorBoxUsenetWait.Update.Ended)
        assertNull("a wait that ends while the page is open is forgotten", board.status("release", owner))
        val again = requireNotNull(TorBoxUsenetWaitTicket.begin("release", owner, true, board) { open })
        open = false
        again.wait.onUpdate(TorBoxUsenetWait.Update.Ended)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status("release", owner))
        assertTrue(again.wait.token.isStopped)
    }

    @Test fun aPageStopsOnlyItsOwnWaits() {
        val board = TorBoxUsenetWaitBoard()
        val first = TorBoxUsenetWaitPage()
        val second = TorBoxUsenetWaitPage()
        assertNull(first.begin("a", owner, torBoxConfigured = false, board = board))
        val a = first.begin("a", owner, true, board)
        first.begin("b", owner, true, board)
        second.begin("c", owner, true, board)
        assertTrue(first.isWaiting("a") && !second.isWaiting("a") && !first.isWaiting(null))
        assertEquals("a tapped play is starting until it returns", setOf("a", "b"), first.starting.value)
        first.finished(a)
        assertEquals(setOf("b"), first.keys())
        assertEquals(setOf("b"), first.starting.value)
        requireNotNull(a).wait.onUpdate(TorBoxUsenetWait.Update.Ready)
        first.leave()
        assertEquals(TorBoxUsenetWaitBoard.Status.Ready, board.status("a", owner))
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status("b", owner))
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status("c", owner))
        assertTrue(first.keys().isEmpty())
        assertTrue("leaving settles every play the page began", first.starting.value.isEmpty())
        val older = second.begin("c", owner, true, board)
        val newer = second.begin("c", owner, true, board)
        second.finished(older)
        assertTrue("an older resolve returning keeps the newer wait", second.isWaiting("c"))
        assertEquals("and the newer play is still starting", setOf("c"), second.starting.value)
        second.finished(newer)
        assertFalse(second.isWaiting("c"))
        assertTrue(second.starting.value.isEmpty())
    }

    @Test fun theScreensAndTheRouteAreWired() {
        fun flat(path: String) = source(path).replace(Regex("\\s+"), " ")
        val viewModel = flat("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        assertTrue("a tapped NZB row begins its wait", viewModel.contains("if (explicitPick) beginTorBoxWait(source, owner) else null"))
        assertTrue("the wait gets its own budget", viewModel.contains("torBoxWait?.let(torBoxWaits::budget)"))
        assertTrue("the row stands in for a stopped play", viewModel.contains("if (it is TorBoxWaitShownOnRow) Playback.Idle"))
        val resolver = flat("src/main/kotlin/com/vortx/android/engine/NativePlaybackResolver.kt")
        assertTrue("only a tapped source reads the wait", resolver.contains(
            "if (permitsUsenetFallbackCreate) currentCoroutineContext()[TorBoxUsenetWaitElement]?.wait else null"))
        assertTrue(resolver.contains("usenetWait = tappedWait,"))
        for (path in listOf("src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt",
                "src/main/kotlin/com/vortx/android/ui/tv/TvDetailScreen.kt")) {
            val screen = flat(path)
            assertTrue("$path uses a single wait status collection for both the rows and TalkBack",
                screen.split("viewModel.torBoxWaitStatuses()").size == 2)
            assertTrue("$path passes the waits to its rows", screen.contains("torBoxWaits = torBoxWaits,"))
            assertTrue("$path: TalkBack hears each new stage, and Ready once the play has returned",
                screen.contains("TorBoxWaitAnnouncer(torBoxStatuses, torBoxStarting)") &&
                    screen.contains("viewModel.torBoxWaitStarting.collectAsStateWithLifecycle()"))
            assertTrue("$path: leaving the page stops waiting",
                screen.contains("viewModel.showTorBoxWaits() onDispose { viewModel.leaveTorBoxWaits() }"))
        }
        assertTrue("the phone row shows the wait",
            flat("src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt").contains("SourceTorBoxWait(source, torBoxWaits) { onPlay(source) }"))
        val tv = flat("src/main/kotlin/com/vortx/android/ui/tv/TvSourceList.kt")
        assertTrue("the TV best row and depth rows show the wait",
            tv.contains("TvSourceRowWait(top, TvTorBoxWaitPlacement.BEST_ROW, listedAnchor, waitFocus, fallback = { true }, " +
                "onPlay = { onPlay(top) }, onFocused = onFocused)") &&
                tv.contains("TvSourceRowWait(entry.source, menuKey, listedAnchor, waitFocus, " +
                    "fallback = { best == null || !sameTorBoxRelease(best, entry.source) }, " +
                    "onPlay = { onPlay(entry.source) }, onFocused = onFocused)"))
        assertTrue("each TV row remembers it was the one pressed, so its wait shows under it",
            tv.contains("onPlay = { pressed(TvTorBoxWaitPlacement.BEST_ROW, top); onPlay(top) }") &&
                tv.contains("onPlay = { pressed(menuKey, it); onPlay(it) },") &&
                tv.contains("pressed(menuKey, source); onPlayWithEngine(source, engine)"))
        assertTrue("the remote lands on Stop waiting once per wait",
            tv.contains("if (!focus.claim(key, row.isWaiting)) return@LaunchedEffect") &&
                tv.contains("runCatching { first.requestFocus() }") &&
                tv.contains("LaunchedEffect(waits.rows) { waitFocus.settle(waits.rows) }"))
    }

    private fun each(section: String, check: (JSONObject, String) -> Unit) {
        val list = vectors.getJSONArray(section)
        for (i in 0 until list.length()) {
            val vector = list.getJSONObject(i)
            check(vector, vector.getString("id"))
        }
    }

    private fun status(raw: Any?): TorBoxUsenetWaitBoard.Status? {
        val json = raw as? JSONObject ?: return null
        val progress = json.optString("stage").takeIf { it.isNotEmpty() }?.let { stage ->
            TorBoxUsenetProgress.of(
                TorBoxUsenetProgress.Stage.valueOf(stage.uppercase()),
                if (json.has("fraction")) json.getDouble("fraction") else null,
                if (json.has("seconds")) json.getInt("seconds") else null,
            )
        }
        return when (json.getString("kind")) {
            "waiting" -> TorBoxUsenetWaitBoard.Status.Waiting(progress)
            "ready" -> TorBoxUsenetWaitBoard.Status.Ready
            "stillPreparing" -> TorBoxUsenetWaitBoard.Status.StillPreparing(progress)
            "stopped" -> TorBoxUsenetWaitBoard.Status.Stopped
            "failed" -> TorBoxUsenetWaitBoard.Status.Failed
            else -> error("unknown status ${json.getString("kind")}")
        }
    }

    private fun strings(array: JSONArray) = (0 until array.length()).map { array.getString(it) }

    private fun source(path: String): String {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }
            .flatMap { sequenceOf(File(it, path), File(it, "app/$path"), File(it, "android/app/$path")) }
            .first(File::isFile).readText()
    }

    private companion object {
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared TorBox wait fixture $name is unavailable")
        }
    }
}
