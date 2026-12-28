package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingContract.LINE_LIST_MAX_CUES
import com.vortx.android.player.subtitles.SubtitleTimingFixtures.optional
import com.vortx.android.player.subtitles.SubtitleTimingFixtures.vectors
import java.util.concurrent.Executors
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The two hand tools of design S3 (task K7): the shared event vectors, and the line list they read. */
class SubtitleTimingToolsTest {
    @Test fun lineToolVectors() = each("lineTool") { vector, id ->
        val hand = vector.getDouble("initialHandSeconds")
        var tool: SubtitleLineTool? = null
        var picked: SubtitleLineTool.Pick? = null
        forEachEvent(vector) { event ->
            val position = event.optLong("positionMs")
            when (val type = event.getString("type")) {
                "open" -> tool = SubtitleLineTool.open(event.getString("playback") == "paused", position)
                "pause" -> tool = checkNotNull(tool).step(SubtitleLineTool.Event.Pause(position, pausedBy(event)))
                "play" -> tool = checkNotNull(tool).step(SubtitleLineTool.Event.Play)
                "seek" -> tool = checkNotNull(tool).step(SubtitleLineTool.Event.Seek(position))
                "pick" -> picked = checkNotNull(tool).pick(event.getLong("cueShownStartMs"), hand)
                else -> error("$id: unknown event $type")
            }
        }
        val expected = vector.getJSONObject("expected")
        when {
            expected.optBoolean("noChange") -> assertNull(id, picked)
            expected.has("refused") -> assertEquals(id, expected.getString("refused"),
                (picked as? SubtitleLineTool.Pick.Refused)?.reason?.noticeId)
            else -> {
                val accepted = picked as? SubtitleLineTool.Pick.Accepted ?: error("$id: expected a hand value, got $picked")
                assertEquals(id, SubtitleTimingMath.tenthsOf(expected.getDouble("handSeconds")), accepted.tenths)
                assertEquals(id, expected.getBoolean("resumes"), accepted.resumes)
            }
        }
    }

    @Test fun lineSearchKeyVectors() = each("lineSearchKey") { vector, id ->
        assertEquals(id, vector.getString("key"), SubtitleLineSearch.key(vector.getString("text")))
    }

    @Test fun lineSearchVectors() = each("lineSearch") { vector, id ->
        val listed = vector.getJSONArray("lines")
        val lines = (0 until listed.length()).map { position ->
            val line = listed.getJSONObject(position)
            SubtitleLineSearch.Line(line.getInt("index"), line.getString("text"))
        }
        val selected = (vector.optional("selected") as? Number)?.toInt()
        val found = SubtitleLineSearch.filter(lines, vector.getString("query"), selected)
        val expected = vector.getJSONObject("expected")
        val matches = expected.getJSONArray("matches").let { array -> (0 until array.length()).map(array::getInt) }
        assertEquals(id, matches, found.lines)
        assertEquals(id, (expected.optional("focus") as? Number)?.toInt(), found.focus)
    }

    @Test fun earToolVectors() = each("earTool") { vector, id ->
        val hand = vector.getDouble("initialHandSeconds")
        val form = if (vector.getString("form") == "remote") SubtitleEarTool.Form.REMOTE else SubtitleEarTool.Form.TOUCH
        var tool = SubtitleEarTool.open(form)
        val results = mutableListOf<SubtitleTimingMath.HandResult>()
        forEachEvent(vector) { event ->
            val next = when (val type = event.getString("type")) {
                "press" -> SubtitleEarTool.Event.Press(control(event.getString("control")), event.getLong("atMs"))
                "answer" -> SubtitleEarTool.Event.Answer(
                    if (event.getString("first") == "sound") SubtitleEarTool.First.SOUND else SubtitleEarTool.First.SUBTITLE)
                "seek" -> SubtitleEarTool.Event.Seek
                "pause" -> SubtitleEarTool.Event.Pause
                else -> error("$id: unknown event $type")
            }
            val step = tool.step(next, hand)
            tool = step.tool
            step.result?.let(results::add)
        }
        // One result, accepted or refused; presses after a refusal start the tool over and give none.
        val result = results.singleOrNull() ?: error("$id: expected one result, got $results")
        val expected = vector.getJSONObject("expected")
        if (expected.has("refused")) {
            assertEquals(id, expected.getString("refused"), (result as? SubtitleTimingMath.HandResult.Refused)?.reason?.noticeId)
        } else {
            val accepted = result as? SubtitleTimingMath.HandResult.Accepted ?: error("$id: expected a hand value, got $result")
            assertEquals(id, SubtitleTimingMath.tenthsOf(expected.getDouble("handSeconds")), accepted.tenths)
        }
    }

    @Test fun theRemoteFormAsksWhichCameFirstOnlyAfterTwoMarksAndIgnoresTouchControls() {
        var tool = SubtitleEarTool.open(SubtitleEarTool.Form.REMOTE)
        assertNull(tool.step(SubtitleEarTool.Event.Press(SubtitleEarTool.Control.HEAR, 1_000), 0.0).result)
        assertEquals(SubtitleEarTool.open(SubtitleEarTool.Form.REMOTE), tool.step(SubtitleEarTool.Event.Answer(SubtitleEarTool.First.SOUND), 0.0).tool)
        tool = tool.step(SubtitleEarTool.Event.Press(SubtitleEarTool.Control.MARK, 1_000), 0.0).tool
        assertFalse((tool as SubtitleEarTool.Remote).asking)
        tool = tool.step(SubtitleEarTool.Event.Press(SubtitleEarTool.Control.MARK, 1_300), 0.0).tool
        assertTrue((tool as SubtitleEarTool.Remote).asking)
        // Once both moments are marked a seek or a pause no longer matters; a third press is ignored.
        assertEquals(tool, tool.step(SubtitleEarTool.Event.Seek, 0.0).tool)
        assertEquals(tool, tool.step(SubtitleEarTool.Event.Press(SubtitleEarTool.Control.MARK, 1_900), 0.0).tool)
    }

    @Test fun theLineListIsBuiltOffTheMainThreadFromKeptBytesAndCapped() = runBlocking {
        val worker = Executors.newSingleThreadExecutor { Thread(it, "line-list-worker") }
        try {
            val dispatcher = worker.asCoroutineDispatcher()
            // The kept bytes of a long file: one more line than the list may ever hold.
            val kept = keptBytes(LINE_LIST_MAX_CUES + 5)
            // The calling thread stands in for the main thread: no reading or parsing may run on it.
            val caller = Thread.currentThread()
            var readOn: Thread? = null
            val list = SubtitleLineIndex.build(dispatcher, onMainThread = { Thread.currentThread() === caller }) {
                readOn = Thread.currentThread()
                decode(kept)
            }
            assertTrue("read on the worker", readOn?.name.orEmpty().startsWith("line-list-worker"))
            assertFalse(readOn === caller)
            assertEquals(LINE_LIST_MAX_CUES, list?.size)
            assertEquals(0L, list?.first()?.startMs)
            assertEquals("line ${LINE_LIST_MAX_CUES - 1}", list?.last()?.text)
        } finally {
            worker.shutdownNow()
        }
    }

    @Test fun theLineListIsRefusedWhenItWouldBeBuiltOnTheMainThread() = runBlocking {
        var read = false
        val list = SubtitleLineIndex.build(kotlinx.coroutines.Dispatchers.Unconfined, onMainThread = { true }) {
            read = true
            decode(keptBytes(3))
        }
        assertNull(list)
        assertFalse("nothing is read or parsed on the main thread", read)
        assertNull(SubtitleLineIndex.build(kotlinx.coroutines.Dispatchers.Unconfined, onMainThread = { false }) { null })
    }

    @Test fun theListShowsTheWindowAroundThePauseOrTheNearestLineAlone() {
        val cues = (0 until 40).map { TimedCue(it * 10_000L, it * 10_000L + 2_000, "line $it") }
        val around = SubtitleLineIndex.window(cues, aroundShownMs = 200_000, handSeconds = 0.0)
        assertEquals(11, around.start) // 110 s: the first start within 90 s of 200 s
        assertEquals(30, around.end) // 290 s is the last one
        assertEquals(20, around.nearest)
        // A pause long after the last line: nothing within the window, so the nearest line is listed alone.
        val lonely = SubtitleLineIndex.window(cues, aroundShownMs = 2_000_000, handSeconds = 0.0)
        assertEquals(39 until 40, lonely.start until lonely.end)
        assertEquals(39, lonely.nearest)
        val empty = SubtitleLineIndex.window(emptyList(), aroundShownMs = 0, handSeconds = 0.0)
        assertEquals(empty.start, empty.end)
        assertNull(empty.nearest)
    }

    @Test fun theListWindowEdgeCasesKeepTheirOutputs() {
        val every10s = (0 until 40).map { TimedCue(it * 10_000L, it * 10_000L + 2_000, "line $it") }
        fun window(cues: List<TimedCue>, around: Long) = SubtitleLineIndex.window(cues, around, handSeconds = 0.0)
        fun later(cues: List<TimedCue>, byMs: Long) = cues.map { it.copy(startMs = it.startMs + byMs, endMs = it.endMs + byMs) }
        // An empty list: nothing listed and nothing to focus.
        assertEquals(SubtitleTimingMath.LineWindow(0, 0, null), window(emptyList(), 0))
        // One line far from the pause: that line alone.
        assertEquals(SubtitleTimingMath.LineWindow(0, 1, 0), window(listOf(TimedCue(0, 1_000, "only")), 5_000_000))
        // No line in the window: the nearest line alone, at either end of the list.
        assertEquals(SubtitleTimingMath.LineWindow(39, 40, 39), window(every10s, 2_000_000))
        assertEquals(SubtitleTimingMath.LineWindow(0, 1, 0), window(later(every10s, 1_000_000), 0))
        // Lines before and after the window: the window itself.
        assertEquals(SubtitleTimingMath.LineWindow(11, 30, 20), window(every10s, 200_000))
        // A window holding more lines than the list may show is cut to LINE_LIST_MAX_CUES from its first line.
        val dense = (0 until LINE_LIST_MAX_CUES + 5).map { TimedCue(it.toLong(), it + 1L, "dense $it") }
        assertEquals(SubtitleTimingMath.LineWindow(0, LINE_LIST_MAX_CUES, 5_750), window(dense, 6_000))
        val afterEarlyLines = List(5) { TimedCue(0, 1, "early $it") } + later(dense, 1_000_000)
        assertEquals(SubtitleTimingMath.LineWindow(5, 5 + LINE_LIST_MAX_CUES, 5 + 5_750), window(afterEarlyLines, 1_006_000))
    }

    @Test fun aNominalFrameRateThatMissesEitherMatchedLineIsRejected() {
        val first = SubtitleTimingMath.Anchor(0, 0)
        val second = SubtitleTimingMath.Anchor(937_090, 900_000)
        assertEquals(SubtitleFrameRatio.R25_24, SubtitleTimingMath.ratio(first, second))
        assertNull(SubtitleLineTool.ratioFix(first, second, null))
        assertNull(SubtitleLineTool.ratioFix(second, first, null))
        val within = SubtitleTimingMath.Anchor(937_612, 900_000)
        assertEquals(1L, SubtitleLineTool.ratioFix(first, within, null)?.tenths)
    }

    @Test fun aSecondAnchorFarEnoughAwayMeasuresATableRatioAndTheHandThatLinesItUp() {
        // Lines authored for 25 fps played back at 23.976 fps: every video moment is cue time x 1001/960.
        val ratio = SubtitleFrameRatio.R25_23976
        val first = SubtitleTimingMath.Anchor(videoMs = 60_000 * 1001 / 960 + 400, cueMs = 60_000)
        val second = SubtitleTimingMath.Anchor(videoMs = 1_200_000L * 1001 / 960 + 400, cueMs = 1_200_000)
        val fix = SubtitleLineTool.ratioFix(first, second, current = null) ?: error("expected a frame rate fix")
        assertEquals(ratio, fix.ratio)
        assertEquals(4L, fix.tenths) // the 0.4 s left once the ratio is applied
        assertNull("the ratio in effect is not applied again", SubtitleLineTool.ratioFix(first, second, current = ratio))
        val close = SubtitleTimingMath.Anchor(videoMs = 90_000L * 1001 / 960, cueMs = 90_000)
        assertNull("anchors closer than the minimum gap measure nothing", SubtitleLineTool.ratioFix(first, close, current = null))
    }

    private fun keptBytes(count: Int): ByteArray =
        (0 until count).joinToString("\n") { "${it * 1_000L}|line $it" }.toByteArray()

    private fun decode(bytes: ByteArray): List<TimedCue> = String(bytes).lines().map { row ->
        val start = row.substringBefore('|').toLong()
        TimedCue(start, start + 500, row.substringAfter('|'))
    }

    private fun pausedBy(event: JSONObject) =
        if (event.optional("by") == "toolControl") SubtitleLineTool.PausedBy.TOOL_CONTROL else SubtitleLineTool.PausedBy.VIEWER

    private fun control(name: String) = when (name) {
        "hear" -> SubtitleEarTool.Control.HEAR
        "see" -> SubtitleEarTool.Control.SEE
        "mark" -> SubtitleEarTool.Control.MARK
        else -> error("unknown control $name")
    }

    private fun forEachEvent(vector: JSONObject, handle: (JSONObject) -> Unit) {
        val events = vector.getJSONArray("events")
        for (index in 0 until events.length()) handle(events.getJSONObject(index))
    }

    private fun each(group: String, check: (JSONObject, String) -> Unit) {
        val list = vectors.getJSONArray(group)
        assertTrue("$group has vectors", list.length() > 0)
        for (index in 0 until list.length()) {
            val vector = list.getJSONObject(index)
            check(vector, "$group ${vector.getString("id")}")
        }
    }
}
