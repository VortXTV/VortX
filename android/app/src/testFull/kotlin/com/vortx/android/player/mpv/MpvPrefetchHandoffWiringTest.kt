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
        assertTrue(arm.contains("prefetchHandoff.arm(owner, target, prefetchRequestIdentityMatches(playing, next),\n" +
            "                diskCacheArmed = diskCacheArmed, sink = prefetchCommands)"))
        assertTrue("the record keeps when its final URL was captured",
            arm.contains("BingePrefetchArmRecord(next.watchPartyVideoId, next.url, target,\n" +
                "                        resolvedAtMs = if (target != next.url) next.transportResolvedAtMs else null)"))
        assertTrue("the arm waits for the playing file's first frame and never appends the playing file",
            arm.contains("if (!BingePrefetchArmGate.engineAdmits(released.get(), playbackStarted, playing?.url, next.url)) return false"))
    }

    @Test fun `the disk cache flag is the option set this core was built with`() {
        val init = player.substringAfter("    init {").substringBefore("for ((name, value) in SubtitleStyle.current(appContext)")
        assertTrue(init.contains("val diskCache = MpvConfig.diskCacheOptions(appContext)"))
        assertTrue(init.contains("for ((name, value) in diskCache)"))
        assertTrue(init.contains("diskCacheArmed = BingePrefetchConfig.diskCacheArmed(diskCache)"))
    }

    @Test fun `the carry asks the frozen record whether mpv can still adopt its fresh open`() {
        val adopts = player.substringAfter("override fun adoptsNextEpisodePrefetch(next: Playable): Boolean {")
            .substringBefore("\n    }\n")
        assertTrue(adopts.contains("record.adopts(next.watchPartyVideoId, next.url, reusable, transportNowMs())"))
        assertTrue(adopts.contains("val reusable = prefetchHandoff.armed?.url ?: prefetchHandoff.prefetchedUrl"))
        assertTrue(player.contains("private fun transportNowMs(): Long = System.nanoTime() / 1_000_000L"))
    }

    @Test fun `the advance opens the frozen armed URL, then completes the replace before restoring its cap`() {
        assertTrue(load.contains("val target = prefetchTarget(playable)"))
        val replace = load.substringAfter("val metadataEntryID = mpv.loadFileWithEntryID(target)")
        assertTrue(replace.contains("prefetchHandoff.completeReplace(target, prefetchCommands)"))
        assertTrue(replace.indexOf("completeReplace") < replace.indexOf("reapplyDemuxerMaxBytes()"))
        val targetFn = player.substringAfter("private fun prefetchTarget(playable: Playable): String")
            .substringBefore("\n    }\n")
        assertTrue(targetFn.contains("prefetchRecord?.target(playable.watchPartyVideoId, playable.url, reusable, transportNowMs()) {\n" +
            "                loadTarget(playable)\n            }"))
        assertTrue(targetFn.contains("val reusable = prefetchHandoff.armed?.url ?: prefetchHandoff.prefetchedUrl"))
        assertTrue(player.contains("override fun opensFinalTransport(playable: Playable): Boolean = prefetchTarget(playable) != playable.url"))
    }

    @Test fun `a carried engine starts the next file from a fresh state`() {
        assertTrue(load.contains("freshPlayerStateForLoad().copy(isPaused = it.isPaused"))
    }

    @Test fun `every demuxer-max-bytes write passes through the clamp`() {
        val cap = player.substringAfter("private fun applyReadAheadCap(bytes: Long) {").substringBefore("\n    }\n")
        assertTrue(cap.contains("requestedDemuxerMaxBytes = bytes\n            prefetchHandoff.clamp(bytes)\n        }.toString()"))
        assertTrue(cap.contains("runCatching { mpv.setPropertyString(OPT_DEMUXER_MAX_BYTES, value) }"))
        assertEquals(2, Regex("setPropertyString\\(OPT_DEMUXER_MAX_BYTES").findAll(player).count())
    }

    @Test fun `the cache end lowers the cap and a seek before the cache restores it`() {
        val sample = player.substringAfter("private fun observePrefetchCache() {").substringBefore("\n    }\n")
        assertTrue(sample.contains("MpvDemuxerCacheState.atEof(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))"))
        assertTrue(sample.contains("PREFETCH_CACHE_SAMPLE_MS"))
        assertTrue(player.contains("PROP_TIME_POS -> {") && player.contains("observePrefetchCache()"))
        val seek = player.substringAfter("private fun seekLeavesPrefetchCache(targetSeconds: Double) {")
            .substringBefore("\n    }\n")
        assertTrue("the handoff decides from the target and the parsed cached start",
            seek.contains("prefetchHandoff.observeSeek(targetSeconds,\n" +
                "                MpvDemuxerCacheState.seekableStart(mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))) != null"))
        assertTrue(player.substringAfter("override fun seekTo(positionMs: Long) {").substringBefore("\n    }\n")
            .contains("seekLeavesPrefetchCache("))
        assertTrue(player.substringAfter("override fun seekBy(deltaMs: Long) {").substringBefore("\n    }\n")
            .contains("seekLeavesPrefetchCache("))
    }

    @Test fun `the kept-open file's end is synthesized once from eof-reached`() {
        assertTrue(player.contains("mpv.observeProperty(PROP_EOF_REACHED, MPVLib.Format.FLAG)"))
        assertTrue("the flag's value reaches the pure decision",
            player.contains("PROP_EOF_REACHED -> synthesizeKeptOpenEof(eofReached = value)"))
        val synth = player.substringAfter("private fun synthesizeKeptOpenEof(eofReached: Boolean) {").substringBefore("\n    }\n")
        assertTrue(synth.contains("eofDedupe.keptOpenEnd(eofReached, keptOpenOwner = prefetchHandoff.armed?.owner, owner = owner)"))
        assertTrue(synth.contains("terminalGate.onTerminal(MpvTerminalEvent(MpvTerminalReason.EOF))"))
        val terminal = player.substringAfter("override fun eventTerminal(event: MpvTerminalEvent) {")
            .substringBefore("val applied = terminalGate.onTerminal(event)")
        assertTrue("a real end after the synthesized one counts once", terminal.contains(
            "if (synchronized(prefetchLock) { eofDedupe.swallowsTerminal(event.reason == MpvTerminalReason.EOF, subtitleLoadGeneration.get()) }) return"))
        assertTrue("the final URL fallback runs only for this load's own error end", terminal.contains(
            "finalTransportFallback.takeFallback(subtitleLoadGeneration.get(), playbackStarted,\n" +
                "                    errorEnd = event.reason == MpvTerminalReason.ERROR, opensFinal = origin != null,\n" +
                "                    fileStarted = finalTransportStarted)"))
    }

    @Test fun `the kept-open end reaches the player's end-of-file guard through the same terminal gate as END_FILE eof`() {
        val synth = player.substringAfter("private fun synthesizeKeptOpenEof(eofReached: Boolean) {").substringBefore("\n    }\n")
        assertEquals("the synthesized end publishes once, through the terminal gate", 1,
            Regex("terminalGate\\.onTerminal\\(").findAll(synth).count())
        listOf("hasEnded", "_state", "onEnded", "positionMs").forEach {
            assertFalse("the synthesized end never writes $it around the gate", synth.contains(it))
        }
        val terminal = player.substringAfter("override fun eventTerminal(event: MpvTerminalEvent) {").substringBefore("\n    }\n")
        assertTrue("mpv's own END_FILE goes through the same gate", terminal.contains("val applied = terminalGate.onTerminal(event)"))
    }

    @Test fun `while every time-pos reaches the state unfiltered, the switch is Android's own and stays baked off`() {
        // With the next episode prefetched, keep-open holds the file at its end. A skip past what a truncated
        // source can still serve leaves no frame, mpv seeks to the end by itself and time-pos reads the duration,
        // so the end-of-file guard would take that early end for a finished episode. Apple drops that sample
        // (MPVKeptOpenPositionPolicy); this player does not yet, so nothing may turn it on by accident.
        val timePos = player.substringAfter("PROP_TIME_POS -> {").substringBefore("PROP_DURATION ->")
        val unfiltered = timePos.contains("_state.update { it.copy(positionMs = (value * 1000).toLong().coerceAtLeast(0L)) }") &&
            !player.contains("KeptOpenPosition")
        assertTrue("the time-pos branch was found", timePos.contains("_state.update"))
        if (unfiltered) {
            assertFalse("no kept-open position rule: the switch stays baked off",
                com.vortx.android.config.RemoteConfigDefaults.FEATURE_BINGE_PREFETCH_HANDOFF)
            assertTrue("no kept-open position rule: Apple's remote key (Apple TV's switch) is not Android's",
                com.vortx.android.player.BingePrefetchConfig.REMOTE_CONFIG_KEY != "bingePrefetchHandoff")
        }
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
