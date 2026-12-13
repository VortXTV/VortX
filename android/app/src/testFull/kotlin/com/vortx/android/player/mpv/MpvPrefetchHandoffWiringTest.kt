package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Where libmpv runs the next episode's prefetch handoff on Android (Apple `BingePrefetchHandoffWiringTests`, the
 * controller half). The policy itself is pinned by `BingePrefetchHandoffTest`.
 */
class MpvPrefetchHandoffWiringTest {
    private val player = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
    private val load = player.substringAfter("override fun load(playable: Playable) {")
        .substringBefore("\n    /// Apply the deferred resume seek")

    private val current = Playable(url = "https://addon.example/resolve/e1", title = "E1")
    private val next = Playable(url = "https://addon.example/resolve/e2", title = "E2",
        transportUrl = "https://cdn.example/media/e2.mkv?token=secret")

    @Test fun `the prefetch opens with the playing file's request identity only`() {
        assertTrue(MpvPlayer.prefetchRequestIdentityMatches(current, next))
        assertFalse(MpvPlayer.prefetchRequestIdentityMatches(current, next.copy(headers = mapOf("Referer" to "https://x.example"))))
        assertFalse(MpvPlayer.prefetchRequestIdentityMatches(current, next.copy(userAgent = "Bound-UA")))
        assertTrue(MpvPlayer.prefetchRequestIdentityMatches(current.copy(headers = mapOf("A" to "1")),
            next.copy(headers = mapOf("A" to "1"), transportUrl = null)))
    }

    @Test fun `libmpv is the engine that prefetches and it arms through the command sink`() {
        assertTrue(player.contains("override val supportsNextEpisodePrefetch: Boolean = true"))
        assertTrue(player.contains("arrayOf(\"loadfile\", url, \"append\")"))
        assertTrue(player.contains("arrayOf(\"playlist-remove\", index.toString())"))
        val arm = player.substringAfter("override fun armNextEpisodePrefetch(next: Playable): Boolean {")
            .substringBefore("\n    }\n")
        assertTrue(arm.contains("prefetchHandoff.arm(owner, target, prefetchRequestIdentityMatches(playing, next), prefetchCommands)"))
        assertTrue(arm.contains("BingePrefetchArmRecord(next.watchPartyVideoId, next.url, target)"))
        assertTrue("the arm waits for the playing file's first frame", arm.contains("!playbackStarted"))
    }

    @Test fun `the advance opens the frozen armed URL, then completes the replace before restoring its cap`() {
        assertTrue(load.contains("val target = prefetchTarget(playable)"))
        val replace = load.substringAfter("val metadataEntryID = mpv.loadFileWithEntryID(target)")
        assertTrue(replace.contains("prefetchHandoff.completeReplace(target, prefetchCommands)"))
        assertTrue(replace.indexOf("completeReplace") < replace.indexOf("reapplyDemuxerMaxBytes()"))
        val targetFn = player.substringAfter("private fun prefetchTarget(playable: Playable): String")
            .substringBefore("\n    }\n")
        assertTrue(targetFn.contains("prefetchRecord?.target(playable.watchPartyVideoId, playable.url) { loadTarget(playable) }"))
        assertTrue(player.contains("override fun opensFinalTransport(playable: Playable): Boolean = prefetchTarget(playable) != playable.url"))
    }

    @Test fun `a carried engine starts the next file from a fresh state`() {
        assertTrue(load.contains("freshPlayerStateForLoad().copy(isPaused = it.isPaused"))
    }

    @Test fun `every demuxer-max-bytes write passes through the clamp`() {
        val cap = player.substringAfter("private fun applyReadAheadCap(bytes: Long) {").substringBefore("\n    }\n")
        assertTrue(cap.contains("prefetchHandoff.clamp(bytes)"))
        assertEquals(2, Regex("setPropertyString\\(OPT_DEMUXER_MAX_BYTES").findAll(player).count())
    }

    @Test fun `the cache end lowers the cap and a seek before the cache restores it`() {
        val sample = player.substringAfter("private fun observePrefetchCache() {").substringBefore("\n    }\n")
        assertTrue(sample.contains("MpvDemuxerCacheState.atEof(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))"))
        assertTrue(sample.contains("PREFETCH_CACHE_SAMPLE_MS"))
        assertTrue(player.contains("PROP_TIME_POS -> {") && player.contains("observePrefetchCache()"))
        val seek = player.substringAfter("private fun seekLeavesPrefetchCache(targetSeconds: Double) {")
            .substringBefore("\n    }\n")
        assertTrue(seek.contains("MpvDemuxerCacheState.seekableStart("))
        assertTrue(seek.contains("prefetchHandoff.observeSeekOutOfCache()"))
        assertTrue(player.substringAfter("override fun seekTo(positionMs: Long) {").substringBefore("\n    }\n")
            .contains("seekLeavesPrefetchCache("))
        assertTrue(player.substringAfter("override fun seekBy(deltaMs: Long) {").substringBefore("\n    }\n")
            .contains("seekLeavesPrefetchCache("))
    }

    @Test fun `the kept-open file's end is synthesized once from eof-reached`() {
        assertTrue(player.contains("mpv.observeProperty(PROP_EOF_REACHED, MPVLib.Format.FLAG)"))
        val synth = player.substringAfter("private fun synthesizeKeptOpenEof() {").substringBefore("\n    }\n")
        assertTrue(synth.contains("MpvEofDedupe.synthesizes(eofReached = true, keptOpenOwner = prefetchHandoff.armed?.owner"))
        assertTrue(synth.contains("eofDedupe.claim(owner)"))
        assertTrue(synth.contains("terminalGate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF))"))
        val terminal = player.substringAfter("override fun eventTerminal(event: MpvTerminalEvent) {")
            .substringBefore("val applied = terminalGate.onTerminal(event)")
        assertTrue("a real end after the synthesized one counts once", terminal.contains("eofDedupe.claimed == "))
    }

    @Test fun `mpv starting the appended entry by itself is removed, release forgets the handoff`() {
        val start = player.substringAfter("override fun eventStartFile(entryID: Long) {").substringBefore("\n        }\n")
        assertTrue(start.contains("removeUnexpectedPrefetchAdvance(entryID)"))
        val release = player.substringAfter("override fun release() {").substringBefore("mpv.destroy()")
        assertTrue(release.contains("prefetchHandoff.reset()"))
    }

    @Test fun `the open of the advanced file records its prefetch verdict on the handoff line`() {
        val loaded = player.substringAfter("MPVLib.Event.FILE_LOADED -> {").substringBefore("MPVLib.Event.VIDEO_RECONFIG")
        assertTrue(loaded.contains("notePrefetchVerdict()"))
        val verdict = player.substringAfter("private fun notePrefetchVerdict() {").substringBefore("\n    }\n")
        assertTrue(verdict.contains("val openMs = loadTimingLedger.sinceIssueMs()"))
        assertTrue(verdict.contains("BingePrefetchLabel.label(outcome, openMs)"))
        assertTrue(verdict.contains("BingeHandoffTrace.recorder.notePrefetch(label, owner)"))
    }

    @Test fun `prefetch lines name the host and a short hash, never the URL`() {
        val lines = Regex("DiagnosticsLog\\.log\\(\"binge\", \"prefetch[^\\n]*").findAll(player).map { it.value }.toList()
        assertTrue(lines.size >= 4)
        lines.forEach { line ->
            assertFalse(line, line.contains("\$target") || line.contains("\$url") || line.contains("\${target}"))
        }
        assertTrue(player.contains("DiagnosticRedaction.token(\"url\", target)"))
    }
}
