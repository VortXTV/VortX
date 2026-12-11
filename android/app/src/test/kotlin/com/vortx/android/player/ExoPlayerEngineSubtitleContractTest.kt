package com.vortx.android.player

import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import com.vortx.android.player.subtitles.Media3ReferenceWait
import com.vortx.android.player.subtitles.SubtitleCuePresentation
import com.vortx.android.player.subtitles.SubtitleReferencePresentation
import com.vortx.android.player.subtitles.SubtitleTimingBaseKind
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingOriginalReason
import com.vortx.android.player.subtitles.SubtitleTimingSource
import com.vortx.android.player.subtitles.SubtitleTimingState
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class ExoPlayerEngineSubtitleContractTest {

    @Test
    fun `load remembers playable before either media source branch`() {
        val source = exoSource()
        val loadStart = source.indexOf("override fun load(playable: Playable)")
        val rememberPlayable = source.indexOf("lastPlayable = playable", startIndex = loadStart)
        val adaptiveBranch = source.indexOf("if (playable.audioUrl != null)", startIndex = loadStart)

        assertTrue("load function must exist", loadStart >= 0)
        assertTrue("load must remember the playable", rememberPlayable >= 0)
        assertTrue(
            "the playable must be remembered before the adaptive branch can return",
            rememberPlayable in loadStart until adaptiveBranch,
        )
    }

    // Design K5: the Media3 overlay gets a real delay. Beginning a selection retires the overlay, so the delay
    // path writes with a captured receipt only, and the host asks the engine which receipt a delay uses.
    @Test
    fun `overlay delay moves the clock with a captured receipt and never begins a selection`() {
        val exo = exoSource()
        assertTrue(exo.contains("override val subtitleDelayAvailable: Boolean get() = ownedSubtitle != null"))
        val withRequest = exo.between(
            "override fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection): Boolean",
            "\n    override ",
        )
        val plain = exo.between("override fun setSubtitleDelay(seconds: Double) {", "\n    override ")
        val reset = exo.between("override suspend fun resetSubtitleDelay(): Boolean", "\n    override ")
        val receipt = exo.between("override fun subtitleDelayReceipt(): PlayerSubtitleSelection?", "\n")
        for (path in listOf(withRequest, plain, reset, receipt)) {
            assertFalse(path, path.contains("beginSubtitleSelection"))
            assertFalse(path, path.contains("retireOwnedSubtitle"))
            assertFalse(path, path.contains("beginChoice"))
        }
        assertTrue(receipt.contains("captureSubtitleSelection()"))
        assertTrue(plain.contains("captureSubtitleSelection()"))
        assertTrue(withRequest.contains("isSubtitleSelectionCurrent(request)"))
        assertTrue(withRequest.contains("SubtitleReferencePresentationCore.overlayDelayMs(seconds)"))
        val ticker = exo.between("private val ownedSubtitleTicker", "override fun bindPlaybackOwner")
        assertTrue(ticker.contains("ownedSubtitleClock.sample(owned.presentation, player.currentPosition.coerceAtLeast(0L), overlayDelayMs)"))

        val engine = playerSource("PlayerEngine.kt")
        assertTrue(engine.contains("fun subtitleDelayReceipt(): PlayerSubtitleSelection? = beginSubtitleSelection()"))
        val manual = playerSource("PlayerScreen.kt")
            .between("override fun applyDelay(seconds: Double): Boolean", "override suspend fun mountPrepared(")
        assertTrue(manual.contains("val receipt = engine.subtitleDelayReceipt() ?: return@admitCurrentSubtitleEngine false"))
        assertFalse(manual.contains("engine.beginSubtitleSelection()"))
    }

    @UnstableApi
    @Test
    fun `the overlay clock draws each cue at its start plus the delay`() {
        val asked = mutableListOf<Long>()
        val presentation = object : SubtitleCuePresentation {
            override fun lookup(mediaMs: Long): List<Cue> { asked += mediaMs; return emptyList() }
            override fun boundaryIdentity(mediaMs: Long): Int { asked += mediaMs; return mediaMs.toInt() }
        }
        val clock = SubtitleReferencePresentation.Clock()
        clock.sample(presentation, 2_500L, 1_500L)
        clock.sample(presentation, 2_500L, -500L)
        assertEquals(listOf(1_000L, 1_000L, 3_000L, 3_000L), asked)
    }

    // Community and own files go to the overlay through the add-on parser. The path that re-issues the media item
    // (addExternalSubtitle with a URL, then load) stalls playback and is never reached from them.
    @Test
    fun `community and own files mount on the overlay and never re-issue the media item`() {
        val exo = exoSource()
        val automatic = exo.between(
            "override suspend fun selectExternalSubtitleAutomatically(",
            "override suspend fun selectAddonSubtitle(",
        )
        val addon = exo.between("override suspend fun selectAddonSubtitle(", "private fun mountOverlay(")
        val mount = exo.between("private fun mountOverlay(", "private fun startOverlayAttempt(")
        for (path in listOf(automatic, addon, mount)) {
            assertFalse(path, path.contains("addExternalSubtitle("))
            assertFalse(path, path.contains("ordinarySubtitle("))
            assertFalse(path, path.contains("setMediaSource"))
            assertFalse(path, Regex("(?<![A-Za-z])load\\(").containsMatchIn(path))
            assertFalse(path, path.contains("beginSubtitleSelection"))
        }
        assertFalse(exo.contains("private fun ordinarySubtitle("))
        assertTrue(automatic.contains("Media3AddonSubtitleParser.parse("))
        assertTrue(automatic.contains("mountOverlay("))
        assertTrue(addon.contains("mountOverlay("))
        assertTrue(playerSource("subtitles/Media3AddonSubtitleParser.kt").contains("val cues: List<TimedCue>"))
        assertTrue(exo.contains("override val activeSubtitleCues: List<TimedCue>?"))
    }

    @Test
    fun `a community or own file mounts on the overlay with no embedded reference`() {
        val exo = exoSource()
        val automatic = exo.between(
            "override suspend fun selectExternalSubtitleAutomatically(",
            "override suspend fun selectAddonSubtitle(",
        )
        val addon = exo.between("override suspend fun selectAddonSubtitle(", "private fun mountOverlay(")
        val mount = exo.between("private fun mountOverlay(", "private fun startOverlayAttempt(")
        for (path in listOf(automatic, addon, mount)) {
            assertFalse(path, path.contains("embeddedReference ?: return"))
            assertFalse(path, path.contains("embeddedReferenceLoad ?: return"))
        }
        assertTrue(mount.contains("val capture = embeddedReference"))
        val owned = exo.between("private class OwnedSubtitle(", "private var ownedSubtitle")
        assertTrue(owned.contains("val capture: Media3EmbeddedReferenceCapture?"))
        val owns = exo.between("private fun ownsSubtitle(owned: OwnedSubtitle)", "private fun retireOwnedSubtitle()")
        assertTrue(owns.contains("owned.capture == null ||"))
    }

    // The capture can certify only at end of input, so the wait is bounded by the attempt budget.
    @Test
    fun `the reference wait gives up at the attempt budget on a fake clock`() = runBlocking {
        assertEquals(SubtitleTimingContract.ATTEMPT_BUDGET_S * 1000, Media3ReferenceWait.BUDGET_MS)
        var now = 1_000L
        val pauses = mutableListOf<Long>()
        val expired = Media3ReferenceWait.await(
            isOwned = { true }, isComplete = { false }, isUnavailable = { false },
            startedAtMs = 1_000L, nowMs = { now }, pause = { pauses += it; now += it },
        )
        assertEquals(Media3ReferenceWait.End.EXPIRED, expired)
        assertEquals(1_000L + Media3ReferenceWait.BUDGET_MS, now)
        assertTrue(pauses.all { it in 1..Media3ReferenceWait.POLL_MS })

        now = 0L
        var complete = false
        val completed = Media3ReferenceWait.await(
            isOwned = { true }, isComplete = { complete }, isUnavailable = { false },
            startedAtMs = 0L, nowMs = { now }, pause = { now += it; if (now >= 1_000L) complete = true },
        )
        assertEquals(Media3ReferenceWait.End.COMPLETE, completed)
        assertEquals(1_000L, now)

        val neverPauses: suspend (Long) -> Unit = { fail("no wait after an end") }
        assertEquals(Media3ReferenceWait.End.RETIRED, Media3ReferenceWait.await(
            isOwned = { false }, isComplete = { true }, isUnavailable = { false },
            startedAtMs = 0L, nowMs = { 0L }, pause = neverPauses))
        assertEquals(Media3ReferenceWait.End.UNAVAILABLE, Media3ReferenceWait.await(
            isOwned = { true }, isComplete = { false }, isUnavailable = { true },
            startedAtMs = 0L, nowMs = { 0L }, pause = neverPauses))
        // A clock that has already passed the budget at the mount waits not at all.
        assertEquals(Media3ReferenceWait.End.EXPIRED, Media3ReferenceWait.await(
            isOwned = { true }, isComplete = { false }, isUnavailable = { false },
            startedAtMs = 0L, nowMs = { Media3ReferenceWait.BUDGET_MS }, pause = neverPauses))

        val attempt = exoSource().between("private fun startOverlayAttempt(", "private fun redrawOwnedSubtitle()")
        assertTrue(attempt.contains("Media3ReferenceWait.await("))
        assertFalse(attempt.contains("delay(250L)"))
        assertFalse(exoSource().contains("while (ownsSubtitle(owned) && !capture.isComplete"))
    }

    @Test
    fun `the overlay reports a mount then player cannot when no capture can complete`() {
        val exo = exoSource()
        assertTrue(exo.contains("override val subtitleTimingEvents: SharedFlow<PlayerSubtitleTimingEvent>"))
        val mount = exo.between("private fun mountOverlay(", "private fun startOverlayAttempt(")
        assertTrue(mount.indexOf("timingGate.mounted(request)") in 0 until mount.indexOf("startOverlayAttempt("))
        val attempt = exo.between("private fun startOverlayAttempt(", "private fun redrawOwnedSubtitle()")
        assertTrue(attempt.contains("timingGate.verdict(owned.original, SubtitleTimingVerdict.PlayerCannot)"))
        assertTrue(attempt.contains("Media3ReferenceWait.End.EXPIRED"))
        assertTrue(attempt.contains("SubtitleTimingVerdict.reported(recorded, end)"))
        assertTrue(attempt.contains("end = SubtitleAttemptEnd.SUPERSEDED"))
        assertTrue(exo.between("private fun load(playable: Playable, playWhenReady: Boolean", "// yt-direct")
            .contains("timingGate.reset()"))
    }

    // A correction found after the mount replaces what is drawn only while the timing machine is checking this
    // mount (K6): never in hand (H1), never with the setting off or the original chosen, never after a verdict,
    // and never once a delay was written for this mount (a hand step or a community shift).
    @Test
    fun `a late correction replaces the overlay only while the timing machine is checking`() {
        val untimed = SubtitleTimingState.Original(SubtitleTimingOriginalReason.PLAYER_CANNOT)
        val off = SubtitleTimingState.Original(SubtitleTimingOriginalReason.SETTING_OFF)
        val chosen = SubtitleTimingState.Original(SubtitleTimingOriginalReason.NONE)
        val hand = SubtitleTimingState.Hand(20L, SubtitleTimingBaseKind.NONE, null, 0L, folded = false)
        val handZero = SubtitleTimingState.Hand(0L, SubtitleTimingBaseKind.NONE, null, 0L, folded = false)
        assertTrue(permitsLateSubtitleSwap(null, delayWrittenSinceMount = false))
        assertTrue(permitsLateSubtitleSwap(SubtitleTimingState.Checking, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(untimed, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(off, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(chosen, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(
            SubtitleTimingState.Corrected(SubtitleTimingSource.REFERENCE, 1_500L, true), delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(SubtitleTimingState.CorrectedRate(0L), delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(SubtitleTimingState.Checking, delayWrittenSinceMount = true))
        assertFalse(permitsLateSubtitleSwap(hand, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(handZero, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(SubtitleTimingState.NoFit, delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(
            SubtitleTimingState.Corrected(SubtitleTimingSource.COMMUNITY, 900L, true), delayWrittenSinceMount = false))
        assertFalse(permitsLateSubtitleSwap(null, delayWrittenSinceMount = true))
        assertFalse(permitsLateSubtitleSwap(untimed, delayWrittenSinceMount = true))

        val attempt = exoSource().between("private fun startOverlayAttempt(", "private fun redrawOwnedSubtitle()")
        val swap = attempt.indexOf("owned.presentation = corrected")
        val guard = attempt.indexOf("permitsLateSubtitleSwap(subtitleTimingStateReader?.invoke(), owned.delayWritten)")
        assertTrue(guard in 0 until swap)
        assertTrue(attempt.indexOf("if (!ownsSubtitle(owned))") in 0 until guard)
        val withRequest = exoSource().between(
            "override fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection): Boolean",
            "\n    override ",
        )
        assertTrue(exoSource().between("private fun writeOverlayDelay(", "\n    }").contains("owned.delayWritten = true"))
        assertTrue(withRequest.contains("writeOverlayDelay("))
    }

    // Review focus 4: a verdict for a selection that is no longer current changes nothing.
    @Test
    fun `a late verdict after the selection changed is dropped`() {
        val events = mutableListOf<PlayerSubtitleTimingEvent>()
        val gate = SubtitleTimingEventGate { events += it }
        val first = PlayerSubtitleSelection(Any(), Any(), null)
        val second = PlayerSubtitleSelection(Any(), Any(), null)
        gate.mounted(first)
        gate.mounted(second)
        assertFalse(gate.verdict(first, SubtitleTimingVerdict.PlayerCannot))
        assertEquals(
            listOf(PlayerSubtitleTimingEvent.Mounted(first), PlayerSubtitleTimingEvent.Mounted(second)),
            events,
        )
        assertNull(SubtitleTimingVerdict.reported(SubtitleTimingVerdict.PlayerCannot, SubtitleAttemptEnd.SUPERSEDED))
    }

    @Test
    fun `a prepared timing file is parsed off the main thread and drawn on the overlay with no attempt`() {
        val exo = exoSource()
        val prepared = exo.between("override suspend fun mountPreparedSubtitle(", "\n    }\n")
        val parse = prepared.indexOf("withContext(Dispatchers.Default)")
        assertTrue("parsed off the main thread", parse >= 0)
        assertTrue(prepared.indexOf("Media3AddonSubtitleParser.parse(srt, Media3AddonSubtitleParser.Format.SRT") > parse)
        assertTrue("checked current again after the parse", prepared.lastIndexOf("isSubtitleSelectionCurrent(request)") > parse)
        assertTrue("drawn with no attempt: it is the result of one", prepared.contains("attempt = false"))
        assertFalse(prepared.contains("startOverlayAttempt("))
        val mount = exo.between("private fun mountOverlay(", "private fun startOverlayAttempt(")
        assertTrue(mount.contains("if (attempt) startOverlayAttempt(owned, alignmentBytes, language)"))
        // The ear tool reads the live position: the published one is polled once a second.
        assertTrue(exo.contains("override val currentPositionMs: Long"))
    }

    // Review focus 1: a step after a correction swaps one overlay file for another. The old one is retired only
    // once the new file is parsed and admitted, and the new one is installed in the same step, so a failed or
    // replaced swap leaves the old subtitle drawn and no frame goes without one.
    @Test
    fun `a prepared overlay swap retires the old subtitle only once the new one is ready`() {
        val exo = exoSource()
        val prepared = exo.between("override suspend fun mountPreparedSubtitle(", "private fun mountOverlay(")
        val parse = prepared.indexOf("Media3AddonSubtitleParser.parse(srt")
        val failed = prepared.indexOf("if (parsed == null) return PlayerSubtitleMountResult.FAILED")
        val mount = prepared.indexOf("mountOverlay(request, parsed.presentation")
        assertTrue("parsed and checked before the swap", parse in 0 until failed && failed < mount)
        assertFalse(prepared.contains("retireOwnedSubtitle()"))
        assertFalse("the swap is one step, never suspended", exo.contains("private suspend fun mountOverlay("))
        val overlay = exo.between("private fun mountOverlay(", "private fun startOverlayAttempt(")
        val retire = overlay.indexOf("retireOwnedSubtitle()")
        val install = overlay.indexOf("ownedSubtitle = owned")
        assertTrue(retire in 0 until install)
        val refusals = Regex("""return PlayerExternalSubtitleSelectionResult\.(SUPERSEDED|FAILED)""")
            .findAll(overlay.substring(0, retire)).map { it.groupValues[1] }.toSet()
        assertEquals("every refusal comes before the old subtitle is retired", setOf("SUPERSEDED", "FAILED"), refusals)
        val step = overlay.substring(retire, install)
        listOf("return", "withContext", "delay(", "await", "runInterruptible", "launch").forEach {
            assertFalse("nothing between retiring the old subtitle and installing the new one may $it", step.contains(it))
        }
    }

    private fun exoSource(): String = playerSource("ExoPlayerEngine.kt")

    private fun playerSource(name: String): String {
        val sourcePath = sequenceOf(
            Path.of("src/main/kotlin/com/vortx/android/player/$name"),
            Path.of("app/src/main/kotlin/com/vortx/android/player/$name"),
        ).first(Files::exists)
        return String(Files.readAllBytes(sourcePath), StandardCharsets.UTF_8)
    }

    private fun String.between(start: String, end: String): String {
        val from = indexOf(start)
        assertTrue("missing: $start", from >= 0)
        val to = indexOf(end, from + start.length)
        assertTrue("missing after $start: $end", to > from)
        return substring(from, to)
    }
}
