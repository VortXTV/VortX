package com.vortx.android.player.subtitles

import com.vortx.android.player.AddonSubtitle
import com.vortx.android.player.PlayerSubtitleMountResult
import com.vortx.android.player.PlayerSubtitleSelection
import com.vortx.android.player.PlayerSubtitleTimingEvent
import com.vortx.android.player.PlayerSubtitleTimingHost
import com.vortx.android.player.PlayerSubtitleTimingPort
import com.vortx.android.player.SubtitleReferenceSnapshot
import com.vortx.android.player.SubtitleTimingCapabilities
import com.vortx.android.player.SubtitleTimingVerdict
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The quiet candidate check (design S4, task K8). After the engine rejected the chosen subtitle against a fair
 * reference, a few other same-language files are scored from their bytes. The only results are "Fits this
 * video" marks and local diagnostics: nothing is mounted, switched, saved, posted or announced.
 */
class SubtitleCandidateFallbackTest {
    private val fair = SubtitleReferenceFacts(200, "eng", false)
    private val timings = (0 until 60).map { SubtitleReferenceQuery.Timing(it * 10_000L, it * 10_000L + 2_000L) }
    private val reference = SubtitleReferenceSnapshot(SubtitleReferenceSnapshot.Kind.EMBEDDED, 1_080_000L, timings, fair)
    private val srt = "1\n00:00:01,000 --> 00:00:02,000\nx\n\n".toByteArray()

    private fun aligned(confidence: Int): ReferenceOutcome {
        val cues = listOf(SubtitleReferenceQuery.RetimedCue(1_000, 2_000, "x"))
        val correction = SubtitleReferenceQuery.Correction(0, 0, confidence, confidence / 10, 100)
        return ReferenceOutcome.Aligned(SubtitleReferenceQuery.Aligned("00000000-0000-0000-0000-000000000000", srt, cues,
            correction), fair)
    }

    private fun candidate(key: String, bytes: ByteArray? = srt, loads: MutableList<String>? = null) =
        SubtitleCandidateFallback.Candidate(key, "eng", SubtitleCandidateFallback.Source.ADDON) {
            loads?.add(key)
            bytes
        }

    // ---- Who may judge ----

    @Test fun onlyAKnownSameLanguageUnforcedFullReferenceIsAFairJudge() {
        assertTrue(SubtitleCandidateFallback.isFairJudge(fair, "en"))
        assertTrue(SubtitleCandidateFallback.isFairJudge(fair, "eng"))
        // Unknown language, a different language, forced, forced unknown, or a thin reference: no check.
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(language = null), "en"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(language = "und"), "und"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(language = ""), ""))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(language = "fre"), "en"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair, null))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair, "unknown"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(forced = true), "en"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(fair.copy(forced = null), "en"))
        assertFalse(SubtitleCandidateFallback.isFairJudge(
            fair.copy(cueCount = SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES - 1), "en"))
        assertTrue(SubtitleCandidateFallback.isFairJudge(
            fair.copy(cueCount = SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES), "en"))
    }

    // ---- Order ----

    @Test fun orderIsAddOnFilesInListOrderThenCommunityFilesSameLanguageOnly() {
        fun addon(url: String, lang: String, installed: Boolean = true) =
            AddonSubtitle(url, url, lang, "Subs", originalInstalledBase = if (installed) "https://addon.example/" else null)
        fun pool(id: Int, lang: String) = SubtitlePoolClient.PooledSubtitle(id, "imdb:tt1", lang, "srt", "addon", 1, "https://p/$id")
        val failed = checkNotNull(SubtitleTimingMemory.addonSubtitleKey("https://a/1"))
        val sources = SubtitleCandidateFallback.Sources(
            addon = listOf(
                addon("https://a/1", "eng"),
                addon("https://a/2", "fre"),
                addon("https://a/3", "en"),
                addon("https://a/4", "eng", installed = false),
                addon("https://a/5", ""),
                addon("https://a/6", "eng"),
                addon("https://a/3", "eng"),
            ),
            pooled = listOf(pool(9, "eng"), pool(8, "spa"), pool(7, "en")),
            loadAddon = { null },
            loadPooled = { null },
        )
        val order = SubtitleCandidateFallback.order(failed, "eng", sources)
        assertEquals(listOf(
            SubtitleTimingMemory.addonSubtitleKey("https://a/3"),
            SubtitleTimingMemory.addonSubtitleKey("https://a/6"),
            "pool:9",
            "pool:7",
        ), order.map { it.key })
        assertEquals(listOf(SubtitleCandidateFallback.Source.ADDON, SubtitleCandidateFallback.Source.ADDON,
            SubtitleCandidateFallback.Source.COMMUNITY, SubtitleCandidateFallback.Source.COMMUNITY), order.map { it.source })
        assertTrue(SubtitleCandidateFallback.order(failed, null, sources).isEmpty())
        assertTrue(SubtitleCandidateFallback.order(failed, "und", sources).isEmpty())
    }

    // ---- Evaluate ----

    @Test fun atMostThreeOtherFilesAreChecked() = runTest {
        val loads = mutableListOf<String>()
        var asked = 0
        val fit = SubtitleCandidateFallback.evaluate((1..5).map { candidate("addon:$it", loads = loads) }, reference) { _, _ ->
            asked += 1
            ReferenceOutcome.Rejected(fair)
        }
        assertTrue(fit.isEmpty())
        assertEquals(listOf("addon:1", "addon:2", "addon:3"), loads)
        assertEquals(SubtitleTimingContract.FALLBACK_MAX_CANDIDATES, asked)
    }

    @Test fun aFileOverTheAlignmentBoundOrOneThatFailedToDownloadIsSkippedAndCounts() = runTest {
        val loads = mutableListOf<String>()
        val asked = mutableListOf<Int>()
        val results = mutableListOf<SubtitleCandidateFallback.Result>()
        val big = ByteArray(SubtitleTimingContract.ALIGN_MAX_INPUT_BYTES + 1) { 'a'.code.toByte() }
        val fit = SubtitleCandidateFallback.evaluate(
            listOf(candidate("addon:big", big, loads), candidate("addon:gone", null, loads),
                candidate("addon:ok", loads = loads), candidate("addon:late", loads = loads)),
            reference, report = { results += it }) { bytes, _ ->
            asked += bytes.size
            aligned(800)
        }
        assertEquals(listOf("addon:ok"), fit)
        assertEquals(listOf(srt.size), asked)
        assertEquals(listOf("addon:big", "addon:gone", "addon:ok"), loads)
        assertEquals(listOf(SubtitleCandidateFallback.Outcome.TOO_BIG, SubtitleCandidateFallback.Outcome.NO_FILE,
            SubtitleCandidateFallback.Outcome.ALIGNED), results.map { it.outcome })
    }

    @Test fun theCheckStopsAtTheFirstFileAtOrAboveTheEarlyStopConfidence() = runTest {
        val loads = mutableListOf<String>()
        val confidences = ArrayDeque(listOf(700, SubtitleTimingContract.FALLBACK_EARLY_STOP_CONFIDENCE, 990))
        val fit = SubtitleCandidateFallback.evaluate((1..3).map { candidate("addon:$it", loads = loads) }, reference) { _, _ ->
            aligned(confidences.removeFirst())
        }
        // A fit below the stop line is still marked and the check goes on; the stop line ends it.
        assertEquals(listOf("addon:1", "addon:2"), fit)
        assertEquals(listOf("addon:1", "addon:2"), loads)
    }

    @Test fun onlyAlignedOutcomesAreMarked() = runTest {
        val outcomes = ArrayDeque(listOf(ReferenceOutcome.Rejected(fair), ReferenceOutcome.InvalidInput,
            ReferenceOutcome.EngineUnavailable))
        val none = SubtitleCandidateFallback.evaluate((1..3).map { candidate("addon:$it") }, reference) { _, _ ->
            outcomes.removeFirst()
        }
        assertTrue(none.isEmpty())
        val thrown = SubtitleCandidateFallback.evaluate(listOf(candidate("addon:x")), reference) { _, _ ->
            error("engine fault")
        }
        assertTrue(thrown.isEmpty())
        val one = SubtitleCandidateFallback.evaluate(listOf(candidate("addon:1"), candidate("addon:2")), reference) { _, _ ->
            if (outcomes.isEmpty()) aligned(720).also { outcomes.addLast(ReferenceOutcome.Rejected(fair)) }
            else outcomes.removeFirst()
        }
        assertEquals(listOf("addon:1"), one)
    }

    @Test fun budgetExpiryReturnsWhatFitSoFar() = runTest {
        var calls = 0
        val results = mutableListOf<SubtitleCandidateFallback.Result>()
        val fit = SubtitleCandidateFallback.evaluate((1..3).map { candidate("addon:$it") }, reference,
            budgetMs = SubtitleTimingContract.FALLBACK_BUDGET_S * 1000, report = { results += it }) { _, _ ->
            calls += 1
            if (calls == 1) {
                delay(1_000)
                aligned(760)
            } else {
                delay(SubtitleTimingContract.FALLBACK_BUDGET_S * 1000)
                aligned(990)
            }
        }
        assertEquals(listOf("addon:1"), fit)
        assertEquals(2, calls)
        assertEquals(SubtitleCandidateFallback.Outcome.BUDGET, results.last().outcome)
        assertEquals(SubtitleCandidateFallback.BUDGET_MS, SubtitleTimingContract.FALLBACK_BUDGET_S * 1000)
    }

    @Test fun aCancelledCheckReturnsNothing() = runTest {
        var cancelled = false
        val fit = SubtitleCandidateFallback.evaluate((1..3).map { candidate("addon:$it") }, reference,
            isCancelled = { cancelled }) { _, _ ->
            aligned(760).also { cancelled = true }
        }
        assertTrue(fit.isEmpty())
        assertTrue(SubtitleCandidateFallback.evaluate(listOf(candidate("addon:1")), reference, isCancelled = { true }) { _, _ ->
            aligned(990)
        }.isEmpty())
    }

    // ---- The host: marks and diagnostics only ----

    private class FakePort(private val ledger: SubtitleMountLedger) : PlayerSubtitleTimingPort {
        val calls = mutableListOf<String>()
        val lines = mutableListOf<String>()
        var reference: SubtitleReferenceSnapshot? = null
        var language: String? = "eng"
        val loads = mutableListOf<String>()
        var align: suspend (ByteArray) -> ReferenceOutcome = { ReferenceOutcome.Rejected(SubtitleReferenceFacts(200, "eng", false)) }
        var addon: List<AddonSubtitle> = emptyList()
        var pooled: List<SubtitlePoolClient.PooledSubtitle> = emptyList()
        var sourcesAsked = 0

        override suspend fun resetDelay(): Boolean = true.also { calls += "reset" }
        override fun applyDelay(seconds: Double): Boolean { calls += "delay $seconds"; return true }
        override suspend fun mountPrepared(key: String, base: SubtitleMountBase, srt: ByteArray?): PlayerSubtitleMountResult {
            calls += "prepared $key"
            ledger.record(key, base, ledger.count + 1, srt?.size?.toLong() ?: 0)
            return PlayerSubtitleMountResult.MOUNTED
        }
        override fun reselect(key: String, base: SubtitleMountBase): Boolean = true.also { calls += "reselect $key" }
        override suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean {
            calls += "remount $key"
            return false
        }
        override fun save(key: String, record: SubtitleTimingRecord?) { calls += "save $key" }
        override fun subtitleLanguage(key: String): String? = language
        override fun candidateReference(): SubtitleReferenceSnapshot? = reference
        override fun candidateSources(failedKey: String): SubtitleCandidateFallback.Sources {
            sourcesAsked += 1
            return SubtitleCandidateFallback.Sources(addon, pooled,
                loadAddon = { sub -> loads += sub.url; "1\n00:00:01,000 --> 00:00:02,000\n${sub.url}\n\n".toByteArray() },
                loadPooled = { sub -> loads += sub.url; "1\n00:00:01,000 --> 00:00:02,000\np\n\n".toByteArray() })
        }
        override suspend fun alignCandidate(srt: ByteArray, reference: SubtitleReferenceSnapshot): ReferenceOutcome = align(srt)
        override fun diagnostic(line: String) { lines += line }
    }

    private val everything = SubtitleTimingCapabilities(
        settingOn = true, communityGate = true, playerCanCheck = true, embeddedDelay = true, externalDelay = true)

    private fun installed(url: String, lang: String = "eng") =
        AddonSubtitle(url, url, lang, "Subs", originalInstalledBase = "https://addon.example/")

    private val chosenUrl = "https://a/chosen"
    private val chosen = checkNotNull(SubtitleTimingMemory.addonSubtitleKey(chosenUrl))

    private class Mounted(val host: PlayerSubtitleTimingHost, val session: SubtitleTimingSession, val request: PlayerSubtitleSelection)

    /** Mounts the chosen add-on file through the ledger, the way the player does, and leaves it checking. */
    private suspend fun mounted(
        port: FakePort,
        ledger: SubtitleMountLedger,
        scope: CoroutineScope,
        capabilities: SubtitleTimingCapabilities = everything,
    ): Mounted {
        val session = SubtitleTimingSession(null)
        val host = PlayerSubtitleTimingHost(session, port, candidateScope = scope).also { it.updateCapabilities(capabilities) }
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount(chosen, SubtitleKind.ADDON, eligible = true, record = null, request = request) {
            port.calls += "raw"
            ledger.request(chosen, SubtitleMountBase.Original, srt.size.toLong())
            ledger.record(chosen, SubtitleMountBase.Original, 1, srt.size.toLong())
        }
        host.onPlayerEvent(PlayerSubtitleTimingEvent.Mounted(request))
        return Mounted(host, session, request)
    }

    /** The check runs in the background scope, which runCurrent drives (advanceUntilIdle stops at foreground idle). */
    private suspend fun TestScope.reject(mounted: Mounted, facts: SubtitleReferenceFacts = fair) {
        mounted.host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(mounted.request, SubtitleTimingVerdict.Rejected(facts)))
        runCurrent()
    }

    @Test fun aCheckOnlyMarksFitsAndMountsNothingForAnyCandidate() = runTest {
        val ledger = SubtitleMountLedger()
        val port = FakePort(ledger).apply {
            reference = this@SubtitleCandidateFallbackTest.reference
            addon = listOf(installed(chosenUrl), installed("https://a/fits"), installed("https://a/fails"), installed("https://a/fre", "fre"))
            pooled = listOf(SubtitlePoolClient.PooledSubtitle(4, "imdb:tt1", "en", "srt", "addon", 1, "https://p/4"))
            align = { bytes ->
                if (String(bytes).contains("fits")) aligned(820) else ReferenceOutcome.Rejected(fair)
            }
        }
        val mounted = mounted(port, ledger, backgroundScope)
        val countBefore = ledger.count
        val activeBefore = ledger.active
        port.calls.clear()
        reject(mounted)

        val fitsKey = SubtitleTimingMemory.addonSubtitleKey("https://a/fits")
        assertEquals(port.lines.toString(), setOf(fitsKey), mounted.host.ui.value.fits)
        assertEquals(listOf("https://a/fits", "https://a/fails", "https://p/4"), port.loads)
        // Nothing was mounted, reselected, delayed, saved or announced, and the chosen subtitle stays on screen.
        assertTrue(port.calls.toString(), port.calls.isEmpty())
        assertEquals(countBefore, ledger.count)
        assertEquals(activeBefore, ledger.active)
        assertEquals(SubtitleTimingState.NoFit, mounted.session.timingState)
        assertEquals(chosen, mounted.host.ui.value.activeKey)
        assertEquals(SubtitleTimingStatus.ST_ORIGINAL_NOMATCH, mounted.host.ui.value.statusRows.single().entry)
        assertNull(mounted.host.ui.value.notice)
        // Diagnostics: the verdict and every candidate, with no subtitle identity in them.
        assertEquals(4, port.lines.size)
        assertTrue(port.lines.first(), port.lines.first().contains("outcome=rejected"))
        assertTrue(port.lines.first(), port.lines.first().contains("refCues=200 refLang=en refForced=false subLang=en"))
        assertTrue(port.lines[1], port.lines[1].contains("n=1 source=addon outcome=aligned"))
        assertTrue(port.lines[1], port.lines[1].contains("confidence=820"))
        assertTrue(port.lines[3], port.lines[3].contains("source=community outcome=rejected"))
        port.lines.forEach { line ->
            assertFalse(line, line.contains("addon:") || line.contains("pool:") || line.contains("https://"))
        }
    }

    @Test fun aForcedOrOtherLanguageOrUnknownReferenceStartsNoCheckNoMarkAndNoNotice() = runTest {
        for (facts in listOf(fair.copy(forced = true), fair.copy(language = "fre"), fair.copy(language = null),
            fair.copy(forced = null))) {
            val ledger = SubtitleMountLedger()
            val port = FakePort(ledger).apply {
                reference = this@SubtitleCandidateFallbackTest.reference.copy(facts = facts)
                addon = listOf(installed("https://a/fits"))
                align = { aligned(990) }
            }
            val mounted = mounted(port, ledger, backgroundScope)
            reject(mounted, facts)
            assertEquals(SubtitleTimingState.NoFit, mounted.session.timingState)
            assertTrue(port.loads.isEmpty())
            assertTrue(mounted.host.ui.value.fits.isEmpty())
            assertNull(mounted.host.ui.value.notice)
            assertTrue(port.lines.last(), port.lines.last().contains("skipped reason=unfairReference"))
        }
    }

    @Test fun onlyNoFitStartsACheckAndTheReferenceMustBeTheOneThatRejected() = runTest {
        val ledger = SubtitleMountLedger()
        val port = FakePort(ledger).apply {
            reference = this@SubtitleCandidateFallbackTest.reference
            addon = listOf(installed("https://a/fits"))
            align = { aligned(990) }
        }
        // A thin rejection is original(noReference), never noFit: no check.
        val thin = mounted(port, ledger, backgroundScope)
        reject(thin, fair.copy(cueCount = 20))
        assertEquals(0, port.sourcesAsked)
        // Engine unavailable is never a verdict about the subtitle.
        val unavailable = mounted(port, ledger, backgroundScope)
        unavailable.host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(unavailable.request, SubtitleTimingVerdict.EngineUnavailable))
        runCurrent()
        assertEquals(0, port.sourcesAsked)
        // A kept reference that is not the one the verdict names fails closed.
        port.reference = reference.copy(facts = fair.copy(cueCount = 199))
        val other = mounted(port, ledger, backgroundScope)
        reject(other)
        assertTrue(port.loads.isEmpty())
        assertTrue(other.host.ui.value.fits.isEmpty())
        // No reference kept at all (Media3): no check.
        port.reference = null
        val none = mounted(port, ledger, backgroundScope)
        reject(none)
        assertTrue(port.loads.isEmpty())
    }

    @Test fun theSettingOffStopsTheCheckButTheRemoteGateNeverDoes() = runTest {
        val ledger = SubtitleMountLedger()
        val port = FakePort(ledger).apply {
            reference = this@SubtitleCandidateFallbackTest.reference
            addon = listOf(installed("https://a/fits"))
            align = { aligned(990) }
        }
        val gateOff = mounted(port, ledger, backgroundScope, everything.copy(communityGate = false))
        reject(gateOff)
        assertEquals(setOf(SubtitleTimingMemory.addonSubtitleKey("https://a/fits")), gateOff.host.ui.value.fits)

        port.loads.clear()
        val settingOff = mounted(port, ledger, backgroundScope)
        settingOff.host.updateCapabilities(everything.copy(settingOn = false))
        reject(settingOff)
        assertEquals(SubtitleTimingState.NoFit, settingOff.session.timingState)
        assertTrue(port.loads.isEmpty())
        assertTrue(settingOff.host.ui.value.fits.isEmpty())
    }

    @Test fun anotherPickOrAViewerTimingChangeOrTeardownCancelsTheCheckAndDropsItsMarks() = runTest {
        for (interrupt in listOf("pick", "off", "load", "step", "close")) {
            val ledger = SubtitleMountLedger()
            val gate = CompletableDeferred<Unit>()
            val port = FakePort(ledger).apply {
                reference = this@SubtitleCandidateFallbackTest.reference
                addon = listOf(installed("https://a/fits"))
                align = { gate.await(); aligned(990) }
            }
            val mounted = mounted(port, ledger, backgroundScope)
            mounted.host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(mounted.request, SubtitleTimingVerdict.Rejected(fair)))
            runCurrent()
            assertEquals(interrupt, listOf("https://a/fits"), port.loads)
            when (interrupt) {
                "pick" -> mounted.host.mount("pool:2", SubtitleKind.POOL, eligible = true, record = null,
                    request = PlayerSubtitleSelection(Any(), Any(), null)) {}
                "off" -> mounted.host.subtitleOff()
                "load" -> mounted.host.load()
                "step" -> mounted.host.step(0.1)
                "close" -> mounted.host.close()
            }
            gate.complete(Unit)
            runCurrent()
            assertTrue(interrupt, mounted.host.ui.value.fits.isEmpty())
        }
    }

    @Test fun aVerdictIsLoggedWithTheThinReferenceDrop() = runTest {
        val ledger = SubtitleMountLedger()
        val port = FakePort(ledger)
        val mounted = mounted(port, ledger, backgroundScope)
        val thin = SubtitleReferenceFacts(12, "eng", true)
        mounted.host.onPlayerEvent(PlayerSubtitleTimingEvent.Verdict(mounted.request, SubtitleTimingVerdict.Corrected(
            SubtitleCorrectionSummary(60_000, 0, 0, foldable = true, confidence = 910), srt, thin)))
        val line = port.lines.single()
        assertTrue(line, line.contains("outcome=corrected refCues=12 refLang=en refForced=true subLang=en confidence=910 thinBarDropped=true"))
        assertTrue(mounted.host.ui.value.fits.isEmpty())
        // A correction the app could not measure is dropped against a thin reference too, and logged so.
        val unmeasured = SubtitleTimingVerdict.Corrected(SubtitleCorrectionSummary.unmeasured(910), srt, thin)
        assertTrue(SubtitleCandidateFallback.verdictLine(unmeasured, "en").endsWith("thinBarDropped=true"))
        val full = SubtitleTimingVerdict.Corrected(SubtitleCorrectionSummary.unmeasured(910), srt, SubtitleReferenceFacts(200, "eng", false))
        assertTrue(SubtitleCandidateFallback.verdictLine(full, "en").endsWith("thinBarDropped=false"))
    }

    @Test fun theScreenFeedsTheCheckFromTheKeptReferenceAndGatedSourcesOnly() {
        val screen = source("PlayerScreen.kt")
        val required = listOf(
            "PlayerSubtitleTimingHost(subtitleTiming, subtitleTimingPorts, candidateScope = subtitleCandidateScope)",
            "DisposableEffect(subtitleTimingHost) { onDispose { subtitleTimingHost.close() } }",
            "if (admits()) engine.retainedSubtitleReference else null",
            "pooledPublicationEpoch?.takeIf { epoch -> admitCurrentPoolEngine(epoch) { true } }",
            "AddonSubtitleFileClient.fetch(sub, permitsUse = { owner.isActive && admits() }",
            "SubtitlePoolClient.download(context, sub, isSignedIn = true, expectedEpoch = epoch)",
            "?.takeIf { admitCurrentPoolEngine(epoch) { true } }",
            "budgetMs = SubtitleCandidateFallback.BUDGET_MS",
            "DiagnosticsLog.probe(\"subs\") { line }",
        )
        required.forEach { assertTrue(it, screen.contains(it)) }
        // The check reads; it never calls the player's mount, select or delay calls itself.
        val check = source("PlayerSubtitleCandidateCheck.kt")
        for (forbidden in listOf("mountPrepared", "reselect", "remountRaw", "applyDelay", "resetDelay", "save(")) {
            assertFalse(forbidden, check.contains(forbidden))
        }
    }

    private fun source(name: String): String {
        val relative = "src/main/kotlin/com/vortx/android/player/$name"
        return listOf(java.io.File(relative), java.io.File("app/$relative"), java.io.File("android/app/$relative"))
            .firstOrNull(java.io.File::isFile)?.readText() ?: error("Could not find actual $relative")
    }

    @Test fun noNegativeVerdictStringExistsInTheContract() {
        val strings = SubtitleTimingContract::class.java.fields
            .filter { it.type == String::class.java }
            .map { (it.get(null) as String).lowercase() }
        assertTrue(strings.contains(SubtitleTimingContract.B_FITS.lowercase()))
        for (negative in listOf("not fit", "doesn't fit", "does not fit", "switched", "wrong subtitle", "mismatch")) {
            assertFalse(negative, strings.any { it.contains(negative) })
        }
    }
}
