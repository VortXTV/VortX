package com.vortx.android.player.subtitles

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
import com.vortx.android.player.subtitles.SubtitleTimingEvent.VerdictResult
import com.vortx.android.player.subtitles.SubtitleTimingFixtures.keyNames
import com.vortx.android.player.subtitles.SubtitleTimingFixtures.optional
import kotlin.math.abs
import kotlin.random.Random
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The subtitle timing state machine (design 5.2 to 5.4) against the shared transition and timing page
 * vectors, which the Apple and web apps replay too, plus the protection rules H1, H2, H5 and H6 checked on
 * every step of every event sequence up to three events long and on long seeded random walks.
 */
class SubtitleTimingMachineTest {
    private val vectors = SubtitleTimingFixtures.vectors

    @Test fun transitionVectors() = eachTransition { id, vector ->
        replay(id, vector, context(vector.getJSONObject("context")), dropPosts = false)
    }

    @Test fun androidNeverPostsAndPostingIsTheOnlyDifference() = eachTransition { id, vector ->
        val android = context(vector.getJSONObject("context")).copy(postsCommunity = false)
        replay("$id (android)", vector, android, dropPosts = true)
    }

    @Test fun everyRequiredVectorIsReplayed() {
        val covered = mutableSetOf<String>()
        eachTransition { _, vector ->
            val covers = vector.getJSONArray("covers")
            for (index in 0 until covers.length()) covered.add(covers.getString(index))
        }
        val required = vectors.getJSONArray("requiredCoverage")
        val missing = (0 until required.length()).map(required::getString).filterNot(covered::contains)
        assertEquals(emptyList<String>(), missing)
    }

    @Test fun timingPageVectors() {
        val list = vectors.getJSONArray("timingPage")
        assertTrue(list.length() > 0)
        for (index in 0 until list.length()) {
            val vector = list.getJSONObject(index)
            val id = vector.getString("id")
            val machine = SubtitleTimingMachine(state(vector.getJSONObject("state")))
            val settingOn = vector.getBoolean("settingOn")
            val delay = vector.getBoolean("delayAvailable")
            val external = vector.getBoolean("externalActive")
            val expected = vector.getJSONObject("expected")
            assertEquals(id, strings(expected.getJSONArray("statusRows")), machine.statusRows(delay, external).map { it.entry.id })
            assertEquals(id, strings(expected.getJSONArray("rows")), machine.rows(settingOn, delay, external).map { it.name })
            machine.statusRows(delay, external).forEach { assertFilled(id, it.render(), SubtitleTimingContract.STATUS_MAX_CHARS) }
        }
    }

    @Test fun protectionRulesHoldForEverySequenceOfThreeEvents() {
        for (context in CONTEXTS) {
            val indices = ALPHABET.indices
            for (a in indices) for (b in indices) for (c in indices) walk(context, listOf(a, b, c))
        }
    }

    @Test fun protectionRulesHoldOnLongRandomWalks() {
        val random = Random(20261211)
        for (context in CONTEXTS) repeat(1_500) { walk(context, List(30) { random.nextInt(ALPHABET.size) }) }
    }

    @Test fun missingReferenceAndAnIneligibleTrackExplainDifferentWaysToContinue() {
        for ((result, status) in listOf(VerdictResult.NoReference to "ST_ORIGINAL_NOREF",
            VerdictResult.NotEligible to "ST_ORIGINAL_INELIGIBLE")) {
            val machine = SubtitleTimingMachine(context = LIBMPV)
            machine.apply(mount("addon:A"))
            assertTrue(machine.apply(SubtitleTimingEvent.Verdict(1, result)).isEmpty())
            assertEquals(status, machine.statusRows(true, true).single().entry.id)
            assertTrue(SubtitleTimingRow.R_TAP in machine.rows(true, true, true))
            assertFalse(machine.state is SubtitleTimingState.Corrected)
        }
    }

    @Test fun onlyARejectionAgainstAFullReferenceIsNoFit() {
        val outcomes = listOf(
            VerdictResult.Rejected(40) to true, VerdictResult.Rejected(39) to false, VerdictResult.Rejected(1_024) to true,
            VerdictResult.EngineUnavailable to false, VerdictResult.NotEligible to false, VerdictResult.NoReference to false,
            VerdictResult.PlayerCannot to false, VerdictResult.Corrected(summary(9_000), 20) to false,
        )
        for ((outcome, noFit) in outcomes) {
            val machine = SubtitleTimingMachine(context = LIBMPV)
            machine.apply(mount("addon:A"))
            machine.apply(SubtitleTimingEvent.Verdict(1, outcome))
            assertEquals(outcome.toString(), noFit, machine.state == SubtitleTimingState.NoFit)
        }
    }

    /**
     * Task K4: every adapter outcome, through the player seam's verdict, reaches no fit only as a rejection
     * against a full reference, and no verdict mounts or checks anything else.
     */
    @Test fun adapterOutcomesReachNoFitOnlyThroughAFullRejection() {
        val job = "7C7456B1-7B5A-45C9-8630-66CF5D708E20"
        fun aligned(offsetMs: Long, cues: Int) = ReferenceOutcome.Aligned(SubtitleReferenceQuery.Aligned(job, byteArrayOf(1),
            listOf(SubtitleReferenceQuery.RetimedCue(1000 + offsetMs, 2000 + offsetMs, "x")),
            SubtitleReferenceQuery.Correction(offsetMs, 0, 900, 9, 10)), SubtitleReferenceFacts(cues))
        val sent = listOf(TimedCue(1000, 2000, ""))
        val verdicts = listOf(
            aligned(800, 40), aligned(9_000, 20), aligned(9_000, 40),
            ReferenceOutcome.Rejected(SubtitleReferenceFacts(40)), ReferenceOutcome.Rejected(SubtitleReferenceFacts(20)),
            ReferenceOutcome.Rejected(SubtitleReferenceFacts(39)), ReferenceOutcome.Rejected(SubtitleReferenceFacts(1_024)),
            ReferenceOutcome.InvalidInput, ReferenceOutcome.EngineUnavailable,
        ).map { com.vortx.android.player.SubtitleTimingVerdict.of(it, sent) } + listOf(
            com.vortx.android.player.SubtitleTimingVerdict.NoReference, com.vortx.android.player.SubtitleTimingVerdict.PlayerCannot,
        )
        val noFit = verdicts.filter { verdict ->
            val machine = SubtitleTimingMachine(context = LIBMPV)
            machine.apply(mount("addon:A"))
            val effects = machine.apply(SubtitleTimingEvent.Verdict(1, verdict.result))
            assertTrue("$verdict: ${effects}", effects.none { it is StartAttempt || it is MountRaw || it is MountPrepared })
            machine.state == SubtitleTimingState.NoFit
        }
        assertEquals(listOf(40, 1_024), noFit.map { (it as com.vortx.android.player.SubtitleTimingVerdict.Rejected).facts.cueCount })
    }

    @Test fun savedRecordsTheMachineCannotRebuildFailClosed() {
        val unknownRatio = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, "r30_25", 0, false)
        val missingRatio = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, null, 0, false)
        val pastBound = SubtitleTimingRecord(1_201, SubtitleTimingBaseKind.NONE, null, 0, false)
        val plain = SubtitleTimingRecord(5, SubtitleTimingBaseKind.NONE, null, 0, false)
        val cases = listOf(unknownRatio to LIBMPV, missingRatio to LIBMPV, pastBound to LIBMPV, plain to LIBMPV.copy(delayAvailable = false))
        for ((record, context) in cases) {
            val machine = SubtitleTimingMachine(context = context)
            val effects = machine.apply(mount("addon:A", record))
            assertEquals(record.toString(), listOf(CancelAttempt, ResetDelay, MountRaw("addon:A"),
                ShowNotice(SubtitleTimingText(SubtitleTimingNotice.N_RESTORE_FAILED))), effects)
            assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.RESTORE_FAILED), machine.state)
        }
        // A known ratio on a mount whose player cannot show prepared files for it cannot be rebuilt either (H3).
        val known = SubtitleTimingRecord(3, SubtitleTimingBaseKind.RATIO, SubtitleFrameRatio.R24_25.id, 0, false)
        val withoutFiles = SubtitleTimingMachine(context = LIBMPV)
        assertEquals(listOf(CancelAttempt, ResetDelay, MountRaw("addon:A"), ShowNotice(SubtitleTimingText(SubtitleTimingNotice.N_RESTORE_FAILED))),
            withoutFiles.apply(SubtitleTimingEvent.Mount("addon:A", SubtitleKind.ADDON, true, known, preparesFiles = false)))
        assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.RESTORE_FAILED), withoutFiles.state)
        // A frame rate choice made on a player with no delay is saved at zero and comes back on that player.
        val noDelay = SubtitleTimingMachine(context = LIBMPV.copy(delayAvailable = false))
        noDelay.apply(mount("addon:A"))
        val saved = noDelay.apply(SubtitleTimingEvent.ChooseRatio(SubtitleFrameRatio.R25_24)).filterIsInstance<Save>().single()
        val again = SubtitleTimingMachine(context = LIBMPV.copy(delayAvailable = false))
        assertEquals(listOf(CancelAttempt, MountPrepared("addon:A", SubtitleMountBase.Ratio(SubtitleFrameRatio.R25_24))),
            again.apply(mount("addon:A", saved.record)))
        assertEquals(SubtitleTimingStatus.ST_HAND_RATIO, again.status.entry)
    }

    @Test fun viewerTimingWithNoSubtitleChangesNothing() {
        val machine = SubtitleTimingMachine(context = LIBMPV)
        val viewer = listOf(SubtitleTimingEvent.Step(0.5), SubtitleTimingEvent.ToolDelta(SubtitleTimingEvent.Tool.EAR, 1.0),
            SubtitleTimingEvent.ChooseRatio(SubtitleFrameRatio.R25_24), SubtitleTimingEvent.UseOriginal,
            SubtitleTimingEvent.BackToAutomatic, SubtitleTimingEvent.CommunityShift(1_200), SubtitleTimingEvent.DelayResetFailed)
        viewer.forEach { assertEquals(it.toString(), emptyList<SubtitleTimingEffect>(), machine.apply(it)) }
        assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.NONE), machine.state)
        machine.apply(SubtitleTimingEvent.SubtitleOff)
        assertNull(machine.subtitleKey)
    }

    @Test fun aCommunityShiftPastTheHandBoundIsIgnored() {
        val machine = SubtitleTimingMachine(context = MEDIA3)
        machine.apply(mount("addon:A"))
        assertEquals(emptyList<SubtitleTimingEffect>(), machine.apply(SubtitleTimingEvent.CommunityShift(120_001)))
        assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.PLAYER_CANNOT), machine.state)
        assertEquals(2, machine.apply(SubtitleTimingEvent.CommunityShift(-120_000)).size)
    }

    @Test fun offsetSourceMapsOntoTheState() {
        val hand = SubtitleTimingState.Hand(5, SubtitleTimingBaseKind.NONE, null, 0, false)
        assertEquals(SubtitleAutoResync.OffsetSource.MANUAL, hand.offsetSource)
        assertEquals(SubtitleAutoResync.OffsetSource.COMMUNITY,
            SubtitleTimingState.Corrected(SubtitleTimingSource.COMMUNITY, 900, true).offsetSource)
        listOf(SubtitleTimingState.Checking, SubtitleTimingState.NoFit, SubtitleTimingState.CorrectedRate(430),
            SubtitleTimingState.Corrected(SubtitleTimingSource.REFERENCE, 900, true),
            SubtitleTimingState.Original(SubtitleTimingOriginalReason.RESTORE_FAILED)).forEach {
            assertEquals(it.toString(), SubtitleAutoResync.OffsetSource.NONE, it.offsetSource)
        }
    }

    @Test fun androidContextsNeverPostAndUnknownPlayersFailClosed() {
        assertFalse(SubtitleTimingContext(settingOn = true, communityGate = true, playerCanCheck = true, delayAvailable = true).postsCommunity)
        val unknown = SubtitleTimingContext.UNKNOWN_PLAYER
        assertEquals(SubtitleTimingContract.AUTO_TIMING_DEFAULT, unknown.settingOn)
        assertFalse(unknown.communityGate || unknown.playerCanCheck || unknown.delayAvailable || unknown.postsCommunity)
    }

    /**
     * The setting and the remote `subtitleSync` gate (design 5.9, task K10), row by row from the contract: the
     * setting off stops everything automatic whatever the gate says; the gate off stops only the community shift,
     * and attempts still run. Hand tools and a saved hand timing work in every row. Media3 cannot check, so there
     * the setting governs only the community shift. The candidate check starts only from noFit (S4), so it is
     * pinned through whether noFit can be reached at all.
     */
    @Test fun settingAndRemoteGatePrecedenceFollowTheContract() {
        val contract = JSONObject(SubtitleTimingFixtures.file("subtitle-timing-contract.json").readText())
        val table = contract.getJSONObject("remoteGate").getJSONArray("precedence")
        assertEquals(4, table.length())
        for (index in 0 until table.length()) {
            val row = table.getJSONObject(index)
            val allows = row.getJSONObject("allows")
            for (canCheck in listOf(true, false)) {
                val capabilities = com.vortx.android.player.SubtitleTimingCapabilities(
                    settingOn = row.getBoolean("settingOn"), communityGate = row.getBoolean("gateOn"),
                    playerCanCheck = canCheck, embeddedDelay = canCheck, externalDelay = true,
                )
                val where = "$row, player can check: $canCheck"
                assertEquals(where, allows.getBoolean("communityShift"), capabilities.communityShiftAllowed)
                val context = capabilities.contextFor(SubtitleKind.ADDON)

                val machine = SubtitleTimingMachine(context = context)
                val attempt = machine.apply(mount("addon:A")).any { it is StartAttempt }
                assertEquals(where, allows.getBoolean("referenceAttempt") && canCheck, attempt)
                if (!allows.getBoolean("referenceAttempt")) {
                    assertEquals(where, SubtitleTimingState.Original(SubtitleTimingOriginalReason.SETTING_OFF), machine.state)
                }
                machine.liveAttempt?.let { machine.apply(SubtitleTimingEvent.Verdict(it, VerdictResult.NoReference)) }
                val shift = machine.apply(SubtitleTimingEvent.CommunityShift(1_500))
                assertEquals(where, allows.getBoolean("communityShift"), shift.contains(ApplyDelay(1_500)))
                assertEquals(where, allows.getBoolean("communityShift"),
                    machine.state == SubtitleTimingState.Corrected(SubtitleTimingSource.COMMUNITY, 1_500, foldable = true))

                assertTrue(where, allows.getBoolean("handTools"))
                val step = machine.apply(SubtitleTimingEvent.Step(0.5))
                assertTrue(where, machine.state is SubtitleTimingState.Hand && step.any { it is Save })

                assertTrue(where, allows.getBoolean("savedHandRestore"))
                val restore = SubtitleTimingMachine(context = context)
                val restored = restore.apply(mount("addon:B", SubtitleTimingRecord(14, SubtitleTimingBaseKind.NONE, null, 0, false)))
                assertEquals(where, SubtitleTimingState.Hand(14, SubtitleTimingBaseKind.NONE, null, 0, false), restore.state)
                assertTrue(where, ApplyDelay(1_400) in restored && restored.none { it is StartAttempt || it == ResetDelay })

                val judged = SubtitleTimingMachine(context = context)
                judged.apply(mount("addon:C"))
                judged.apply(SubtitleTimingEvent.Verdict(judged.liveAttempt ?: 1, VerdictResult.Rejected(SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES)))
                assertEquals(where, allows.getBoolean("candidateCheck") && canCheck, judged.state == SubtitleTimingState.NoFit)
            }
        }
    }

    // Replay of one transition vector.

    private fun replay(id: String, vector: JSONObject, context: SubtitleTimingContext, dropPosts: Boolean) {
        val machine = SubtitleTimingMachine(context = context)
        val steps = vector.getJSONArray("steps")
        for (index in 0 until steps.length()) {
            val step = steps.getJSONObject(index)
            val where = "$id step $index"
            val effects = machine.apply(event(step.getJSONObject("event")))
            val expected = rows(step.getJSONArray("effects")).filterNot { dropPosts && it["effect"] == "postCommunity" }
            assertEquals(where, expected, effects.map { it.asRow() })
            assertEquals(where, plain(step.getJSONObject("state")), machine.state.asRow())
            assertEquals(where, step.getString("status"), machine.status.entry.id)
            assertEquals(where, step.getString("statusText"), machine.statusText())
        }
    }

    private fun eachTransition(check: (String, JSONObject) -> Unit) {
        val list = vectors.getJSONArray("transitions")
        assertTrue(list.length() > 0)
        for (index in 0 until list.length()) {
            val vector = list.getJSONObject(index)
            check(vector.getString("id"), vector)
        }
    }

    // Exhaustive and random walks: every step must keep the protection rules.

    private fun walk(context: SubtitleTimingContext, path: List<Int>) {
        val machine = SubtitleTimingMachine(context = context)
        var communityShownThisLoad = false
        // The list whose zero write a reset failure answers (vectors conventions.stateMachine): opened by a list
        // with resetDelay, kept across a community shift and a verdict that is not accepted, closed by the rest.
        var open: ResetOpener? = null
        val trace = StringBuilder("$context:")
        for (pick in path) {
            val before = machine.state
            val event = ALPHABET[pick](machine)
            trace.append(' ').append(event)
            val accepted = event is SubtitleTimingEvent.Verdict && before == SubtitleTimingState.Checking &&
                event.attempt == machine.liveAttempt
            val effects = machine.apply(event)
            // A reset failure's answer replaces the rest of its own list, so a community shift that list already
            // carried is the same showing, not a second one.
            val replayed = event == SubtitleTimingEvent.DelayResetFailed && open?.rest.orEmpty().any(::isCommunityNotice)
            assertProtections(trace.toString(), context, before, event, effects, machine, communityShownThisLoad && !replayed)
            if (event == SubtitleTimingEvent.DelayResetFailed) assertResetFailure(trace.toString(), open, before, effects, machine)
            val keepsOpen = event is SubtitleTimingEvent.CommunityShift || (event is SubtitleTimingEvent.Verdict && !accepted)
            if (!keepsOpen) open = null
            if (ResetDelay in effects) open = ResetOpener(event, before, effects.drop(effects.indexOf(ResetDelay) + 1))
            if (event is SubtitleTimingEvent.Load) communityShownThisLoad = false
            if (effects.any(::isCommunityNotice)) communityShownThisLoad = true
        }
    }

    private fun isCommunityNotice(effect: SubtitleTimingEffect) =
        effect is ShowNotice && effect.text.entry == SubtitleTimingNotice.N_COMMUNITY

    private data class ResetOpener(val event: SubtitleTimingEvent, val before: SubtitleTimingState, val rest: List<SubtitleTimingEffect>)

    /**
     * Rule 1b for every list that resets the delay: an unconfirmed zero write never leaves an attempt running and
     * never writes or saves a timing of its own. Use original timing is undone; a failed restore keeps its rows
     * (H1); otherwise the subtitle ends in original(playerCannot), or in a community shift that replaced the
     * unknown delay. With no such list open it changes nothing.
     */
    private fun assertResetFailure(
        trace: String,
        open: ResetOpener?,
        before: SubtitleTimingState,
        effects: List<SubtitleTimingEffect>,
        machine: SubtitleTimingMachine,
    ) {
        val after = machine.state
        if (open == null) {
            assertEquals(trace, emptyList<SubtitleTimingEffect>(), effects)
            assertEquals(trace, before, after)
            return
        }
        assertTrue(trace, effects.none { it is StartAttempt || it is Save || it is Forget || it is ResetDelay })
        assertNull(trace, machine.liveAttempt)
        // Whatever it mounts is what the list was about to mount.
        assertTrue(trace, open.rest.containsAll(effects.filter { it is MountRaw || it is Reselect || it is MountPrepared }))
        when {
            open.event == SubtitleTimingEvent.UseOriginal -> {
                assertEquals(trace, emptyList<SubtitleTimingEffect>(), effects)
                assertEquals(trace, open.before, after)
            }
            before == RESTORE_FAILED -> {
                assertEquals(trace, RESTORE_FAILED, after)
                assertTrue(trace, effects.none { it is ApplyDelay })
            }
            else -> assertTrue(trace, after == SubtitleTimingState.Original(SubtitleTimingOriginalReason.PLAYER_CANNOT) ||
                (after is SubtitleTimingState.Corrected && after.source == SubtitleTimingSource.COMMUNITY))
        }
    }

    @Suppress("CyclomaticComplexMethod")
    private fun assertProtections(
        trace: String,
        context: SubtitleTimingContext,
        before: SubtitleTimingState,
        event: SubtitleTimingEvent,
        effects: List<SubtitleTimingEffect>,
        machine: SubtitleTimingMachine,
        communityShownEarlier: Boolean,
    ) {
        val after = machine.state
        // A reset failure answers the viewer's or the mount's own list (checked in assertResetFailure).
        val automatic = event is SubtitleTimingEvent.Verdict || event is SubtitleTimingEvent.CommunityShift
        // H1: an automatic step never changes a hand timing or a failed restore.
        if (automatic && (before is SubtitleTimingState.Hand || before == RESTORE_FAILED)) {
            assertEquals(trace, emptyList<SubtitleTimingEffect>(), effects)
            assertEquals(trace, before, after)
        }
        // H2: saving and posting follow only a viewer action; forgetting only the back row.
        val viewer = event is SubtitleTimingEvent.Step || event is SubtitleTimingEvent.ToolDelta ||
            event is SubtitleTimingEvent.ChooseRatio || event is SubtitleTimingEvent.UseOriginal
        if (!viewer) assertTrue(trace, effects.none { it is Save || it is PostCommunity })
        if (event !is SubtitleTimingEvent.BackToAutomatic) assertTrue(trace, effects.none { it is Forget })
        effects.filterIsInstance<PostCommunity>().forEach { post ->
            val hand = after as? SubtitleTimingState.Hand ?: error("$trace posted outside hand")
            assertTrue(trace, context.postsCommunity && event !is SubtitleTimingEvent.ChooseRatio)
            assertTrue(trace, hand.baseKind == SubtitleTimingBaseKind.NONE && !hand.folded && hand.tenths == post.tenths)
            assertFalse(trace, machine.subtitleKey.orEmpty().startsWith(SubtitleTimingContract.SUBTITLE_KEY_FILE))
        }
        // H5 and H6: an attempt starts only after the delay was reset, and only where it may run.
        val reset = effects.indexOf(ResetDelay)
        val start = effects.indexOfFirst { it is StartAttempt }
        if (start >= 0) {
            assertTrue(trace, context.settingOn && context.playerCanCheck)
            assertTrue(trace, reset in 0 until start)
            assertEquals(trace, SubtitleTimingState.Checking, after)
        }
        if (event is SubtitleTimingEvent.Mount) assertMount(trace, context, event, effects, after)
        assertTrue(trace, effects.count { it == ResetDelay } <= 1)
        val firstWrite = effects.indexOfFirst { it is ApplyDelay }
        if (reset >= 0 && firstWrite >= 0) assertTrue(trace, reset < firstWrite)
        assertTrue(trace, effects.count { it is ShowNotice } <= 1)
        // No delay is written while an engine correction is on screen: another file is selected first. A mount
        // is itself the viewer picking another subtitle (an embedded track has no mount effect of its own).
        if (before.showsEngineCorrection && firstWrite >= 0 && event !is SubtitleTimingEvent.Mount) {
            assertTrue(trace, effects.take(firstWrite).any { it is Reselect || it is MountPrepared || it is MountRaw })
        }
        if (after.showsEngineCorrection) assertTrue(trace, effects.none { it is ApplyDelay })
        // Community: setting and gate on, once per load, and never stacked on another state.
        if (effects.any { it is ShowNotice && it.text.entry == SubtitleTimingNotice.N_COMMUNITY }) {
            assertTrue(trace, context.settingOn && context.communityGate && context.delayAvailable && !communityShownEarlier)
            assertTrue(trace, after is SubtitleTimingState.Corrected && after.source == SubtitleTimingSource.COMMUNITY)
        }
        if (after == SubtitleTimingState.NoFit && before != SubtitleTimingState.NoFit) {
            val result = (event as? SubtitleTimingEvent.Verdict)?.result
            assertTrue(trace, result is VerdictResult.Rejected && result.referenceCues >= SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES)
        }
        if (after is SubtitleTimingState.Hand) assertTrue(trace, abs(after.tenths) <= SubtitleTimingContract.HAND_MAX_ABS_S * 10)
        // Decision 2: an accepted correction the app could not measure names no number and is never shown as a
        // plain shift. (A stale verdict changes nothing and is checked above.)
        val unmeasured = ((event as? SubtitleTimingEvent.Verdict)?.result as? VerdictResult.Corrected)?.summary?.measured == false
        if (unmeasured && before == SubtitleTimingState.Checking && after != SubtitleTimingState.Checking) {
            assertTrue(trace, effects.filterIsInstance<ShowNotice>()
                .none { it.text.d != null && it.text.entry != SubtitleTimingNotice.N_COMMUNITY })
            assertFalse(trace, after is SubtitleTimingState.Corrected && after.source == SubtitleTimingSource.REFERENCE)
        }
        if (event is SubtitleTimingEvent.Load || event is SubtitleTimingEvent.SubtitleOff) {
            assertEquals(trace, listOf(CancelAttempt), effects)
            assertEquals(trace, SubtitleTimingState.Original(SubtitleTimingOriginalReason.NONE), after)
        }
        assertFilled(trace, machine.statusText(), SubtitleTimingContract.STATUS_MAX_CHARS)
        effects.filterIsInstance<ShowNotice>().forEach { assertFilled(trace, it.text.render(), SubtitleTimingContract.NOTICE_MAX_CHARS) }
    }

    /** Rule 1: every mount cancels first; a restored hand value is never reset; everything else resets first. */
    private fun assertMount(
        trace: String,
        context: SubtitleTimingContext,
        event: SubtitleTimingEvent.Mount,
        effects: List<SubtitleTimingEffect>,
        after: SubtitleTimingState,
    ) {
        assertEquals(trace, CancelAttempt, effects.first())
        if (after is SubtitleTimingState.Hand) {
            assertTrue(trace, effects.none { it == ResetDelay || it is StartAttempt })
            if (context.delayAvailable) assertEquals(trace, ApplyDelay(after.tenths * 100), effects.last())
            if (!context.delayAvailable) assertTrue(trace, after.tenths == 0L && effects.none { it is ApplyDelay })
            return
        }
        assertEquals(trace, ResetDelay, effects[1])
        val raw = effects.indexOf(MountRaw(event.subtitleKey))
        if (event.kind.isExternal) assertEquals(trace, 2, raw) else assertEquals(trace, -1, raw)
    }

    private fun assertFilled(where: String, text: String, cap: Int) {
        assertFalse("$where: $text", text.contains('{') || text.contains('}'))
        assertTrue("$where: $text", text.codePointCount(0, text.length) <= cap)
    }

    // Vector parsing. Effects and states compare as JSON-shaped rows so the vector stays the single truth.

    private fun event(json: JSONObject): SubtitleTimingEvent = when (val type = json.getString("type")) {
        "load" -> SubtitleTimingEvent.Load
        "mount" -> SubtitleTimingEvent.Mount(json.getString("subtitleKey"), kind(json.getString("kind")),
            json.getBoolean("eligible"), (json.optional("record") as JSONObject?)?.let(::record))
        "verdict" -> SubtitleTimingEvent.Verdict(json.getInt("attempt"), verdict(json))
        "delayResetFailed" -> SubtitleTimingEvent.DelayResetFailed
        "communityShift" -> SubtitleTimingEvent.CommunityShift(json.getLong("ms"))
        "step" -> SubtitleTimingEvent.Step(json.getDouble("deltaSeconds"))
        "toolDelta" -> SubtitleTimingEvent.ToolDelta(
            SubtitleTimingEvent.Tool.entries.first { it.id == json.getString("tool") }, json.getDouble("deltaSeconds"))
        "toolRefused" -> SubtitleTimingEvent.ToolRefused(
            SubtitleTimingMath.HandRefusal.entries.first { it.noticeId == json.getString("reason") })
        "chooseRatio" -> SubtitleTimingEvent.ChooseRatio(
            (json.optional("ratioId") as String?)?.let { requireNotNull(SubtitleFrameRatio.fromId(it)) { "ratio $it" } })
        "useOriginal" -> SubtitleTimingEvent.UseOriginal
        "backToAutomatic" -> SubtitleTimingEvent.BackToAutomatic
        "subtitleOff" -> SubtitleTimingEvent.SubtitleOff
        else -> error("Unknown event $type")
    }

    private fun verdict(json: JSONObject): VerdictResult = when (val verdict = json.getString("verdict")) {
        "corrected" -> json.getJSONObject("summary").let {
            VerdictResult.Corrected(SubtitleCorrectionSummary(it.getLong("shiftMs"), it.getInt("ratePpm"), it.getLong("spreadMs"),
                it.getBoolean("foldable"), it.getInt("confidence"), it.optBoolean("measured", true)), json.getInt("referenceCues"))
        }
        "rejected" -> VerdictResult.Rejected(json.getInt("referenceCues"))
        "noReference" -> VerdictResult.NoReference
        "playerCannot" -> VerdictResult.PlayerCannot
        "engineUnavailable" -> VerdictResult.EngineUnavailable
        "notEligible" -> VerdictResult.NotEligible
        else -> error("Unknown verdict $verdict")
    }

    private fun record(json: JSONObject) = SubtitleTimingRecord(
        handTenths = SubtitleTimingMath.tenthsOf(json.getDouble("handSeconds")),
        baseKind = requireNotNull(SubtitleTimingBaseKind.fromId(json.getString("baseKind"))),
        ratioId = json.optional("ratioId") as String?,
        baseShiftMs = json.getLong("baseShiftMs"),
        folded = json.getBoolean("folded"),
    )

    private fun state(json: JSONObject): SubtitleTimingState = when (val kind = json.getString("kind")) {
        "original" -> SubtitleTimingState.Original(requireNotNull(SubtitleTimingOriginalReason.fromId(json.getString("reason"))))
        "checking" -> SubtitleTimingState.Checking
        "noFit" -> SubtitleTimingState.NoFit
        "correctedRate" -> SubtitleTimingState.CorrectedRate(json.getLong("shiftMs"))
        "corrected" -> SubtitleTimingState.Corrected(requireNotNull(SubtitleTimingSource.fromId(json.getString("source"))),
            json.getLong("shiftMs"), json.optBoolean("foldable", true))
        "hand" -> record(json).let {
            SubtitleTimingState.Hand(it.handTenths, it.baseKind, it.ratioId?.let(SubtitleFrameRatio::fromId), it.baseShiftMs, it.folded)
        }
        else -> error("Unknown state $kind")
    }

    private fun kind(id: String) = requireNotNull(SubtitleKind.entries.firstOrNull { it.id == id }) { "kind $id" }

    private fun context(json: JSONObject) = SubtitleTimingContext(
        settingOn = json.getBoolean("settingOn"),
        communityGate = json.getBoolean("communityGate"),
        playerCanCheck = json.getBoolean("playerCanCheck"),
        delayAvailable = json.getBoolean("delayAvailable"),
        postsCommunity = json.getBoolean("postsCommunity"),
    )

    private fun strings(array: JSONArray) = (0 until array.length()).map(array::getString)

    private fun rows(array: JSONArray) = (0 until array.length()).map { plain(array.getJSONObject(it)) }

    /** A vector object as a map with every number as a Double, so 2 and 2.0 compare equal. */
    private fun plain(json: JSONObject): Map<String, Any?> = json.keyNames().associateWith { key ->
        val value = json.opt(key)
        when {
            value == null || value == JSONObject.NULL -> null
            value is JSONObject -> plain(value)
            value is Number -> value.toDouble()
            else -> value
        }
    }

    private fun SubtitleTimingEffect.asRow(): Map<String, Any?> = when (this) {
        CancelAttempt -> mapOf("effect" to "cancelAttempt")
        ResetDelay -> mapOf("effect" to "resetDelay")
        is ApplyDelay -> mapOf("effect" to "applyDelay", "seconds" to seconds)
        is MountRaw -> mapOf("effect" to "mountRaw", "subtitleKey" to subtitleKey)
        is MountPrepared -> mapOf("effect" to "mountPrepared", "subtitleKey" to subtitleKey, "base" to base.id)
        is Reselect -> mapOf("effect" to "reselect", "subtitleKey" to subtitleKey, "base" to base.id)
        is StartAttempt -> mapOf("effect" to "startAttempt", "subtitleKey" to subtitleKey, "attempt" to attempt.toDouble())
        is ShowNotice -> buildMap {
            put("effect", "showNotice")
            put("id", text.entry.id)
            text.d?.let { put("d", it) }
            text.ratio?.let { put("label", it.label) }
            put("text", text.render())
        }
        is Save -> mapOf("effect" to "save", "subtitleKey" to subtitleKey, "record" to record.asRow())
        is Forget -> mapOf("effect" to "forget", "subtitleKey" to subtitleKey)
        is PostCommunity -> mapOf("effect" to "postCommunity", "seconds" to seconds)
    }

    private fun SubtitleTimingRecord.asRow(): Map<String, Any?> = mapOf("handSeconds" to handSeconds,
        "baseKind" to baseKind.id, "ratioId" to ratioId, "baseShiftMs" to baseShiftMs.toDouble(), "folded" to folded)

    private fun SubtitleTimingState.asRow(): Map<String, Any?> = when (this) {
        is SubtitleTimingState.Original -> mapOf("kind" to "original", "reason" to reason.id)
        SubtitleTimingState.Checking -> mapOf("kind" to "checking")
        SubtitleTimingState.NoFit -> mapOf("kind" to "noFit")
        is SubtitleTimingState.CorrectedRate -> mapOf("kind" to "correctedRate", "shiftMs" to shiftMs.toDouble())
        is SubtitleTimingState.Corrected -> if (source == SubtitleTimingSource.COMMUNITY) {
            mapOf("kind" to "corrected", "source" to source.id, "shiftMs" to shiftMs.toDouble())
        } else {
            mapOf("kind" to "corrected", "source" to source.id, "shiftMs" to shiftMs.toDouble(), "foldable" to foldable)
        }
        is SubtitleTimingState.Hand -> mapOf("kind" to "hand") + toRecord().asRow()
    }

    private val SubtitleTimingState.showsEngineCorrection: Boolean
        get() = this is SubtitleTimingState.CorrectedRate ||
            (this is SubtitleTimingState.Corrected && source == SubtitleTimingSource.REFERENCE)

    private companion object {
        val RESTORE_FAILED = SubtitleTimingState.Original(SubtitleTimingOriginalReason.RESTORE_FAILED)
        val LIBMPV = SubtitleTimingContext(settingOn = true, communityGate = true, playerCanCheck = true, delayAvailable = true)
        val MEDIA3 = LIBMPV.copy(playerCanCheck = false)
        val CONTEXTS = listOf(
            LIBMPV, MEDIA3, LIBMPV.copy(postsCommunity = true), LIBMPV.copy(settingOn = false),
            LIBMPV.copy(communityGate = false), MEDIA3.copy(delayAvailable = false),
        )

        fun summary(shiftMs: Long, ratePpm: Int = 0, spreadMs: Long = 0, foldable: Boolean = true) =
            SubtitleCorrectionSummary(shiftMs, ratePpm, spreadMs, foldable, 920)

        fun mount(key: String, record: SubtitleTimingRecord? = null, kind: SubtitleKind = SubtitleKind.ADDON, eligible: Boolean = true) =
            SubtitleTimingEvent.Mount(key, kind, eligible, record)

        fun live(result: VerdictResult): (SubtitleTimingMachine) -> SubtitleTimingEvent =
            { SubtitleTimingEvent.Verdict(it.liveAttempt ?: 1, result) }

        fun fixed(event: SubtitleTimingEvent): (SubtitleTimingMachine) -> SubtitleTimingEvent = { event }

        /** Every kind of event, with verdicts aimed at the live attempt so the walks reach every state. */
        val ALPHABET: List<(SubtitleTimingMachine) -> SubtitleTimingEvent> = listOf(
            fixed(mount("addon:A")),
            fixed(mount("addon:A", SubtitleTimingRecord(14, SubtitleTimingBaseKind.NONE, null, 0, false))),
            fixed(mount("addon:B")),
            fixed(mount("addon:A", SubtitleTimingRecord(4, SubtitleTimingBaseKind.AUTOMATIC, null, 1_500, false))),
            fixed(mount("pool:p1", SubtitleTimingRecord(-3, SubtitleTimingBaseKind.RATIO, "r23976_25", 0, false), SubtitleKind.POOL)),
            fixed(mount("addon:A", SubtitleTimingRecord(5, SubtitleTimingBaseKind.RATIO, "r30_25", 0, false))),
            fixed(mount("file:f2", SubtitleTimingRecord(0, SubtitleTimingBaseKind.RATIO, "r25_24", 0, false), SubtitleKind.FILE)),
            fixed(mount("embedded:eng.t1", kind = SubtitleKind.EMBEDDED, eligible = false)),
            fixed(mount("embedded:eng.t1", SubtitleTimingRecord(-15, SubtitleTimingBaseKind.NONE, null, 0, false),
                SubtitleKind.EMBEDDED, eligible = false)),
            fixed(mount("file:f1", kind = SubtitleKind.FILE)),
            fixed(mount("addon:big", eligible = false)),
            live(VerdictResult.Corrected(summary(1_500), 200)),
            live(VerdictResult.Corrected(summary(120), 200)),
            live(VerdictResult.Corrected(summary(9_000), 20)),
            live(VerdictResult.Corrected(summary(430, 42_708, 400, false), 200)),
            live(VerdictResult.Corrected(summary(700, 40, 400, false), 200)),
            live(VerdictResult.Corrected(SubtitleCorrectionSummary.unmeasured(900), 200)),
            live(VerdictResult.Corrected(SubtitleCorrectionSummary.unmeasured(900), 20)),
            live(VerdictResult.Rejected(40)),
            live(VerdictResult.Rejected(39)),
            live(VerdictResult.NoReference),
            live(VerdictResult.PlayerCannot),
            live(VerdictResult.EngineUnavailable),
            live(VerdictResult.NotEligible),
            { SubtitleTimingEvent.Verdict((it.liveAttempt ?: 1) - 1, VerdictResult.Corrected(summary(1_500), 200)) },
            fixed(SubtitleTimingEvent.DelayResetFailed),
            fixed(SubtitleTimingEvent.CommunityShift(1_234)),
            fixed(SubtitleTimingEvent.CommunityShift(130_000)),
            fixed(SubtitleTimingEvent.Step(0.5)),
            fixed(SubtitleTimingEvent.Step(-0.1)),
            fixed(SubtitleTimingEvent.ToolDelta(SubtitleTimingEvent.Tool.LINE, -1.2)),
            fixed(SubtitleTimingEvent.ToolDelta(SubtitleTimingEvent.Tool.EAR, 200.0)),
            fixed(SubtitleTimingEvent.ToolRefused(SubtitleTimingMath.HandRefusal.TAPS_APART)),
            fixed(SubtitleTimingEvent.ChooseRatio(SubtitleFrameRatio.R25_24)),
            fixed(SubtitleTimingEvent.ChooseRatio(null)),
            fixed(SubtitleTimingEvent.UseOriginal),
            fixed(SubtitleTimingEvent.BackToAutomatic),
            fixed(SubtitleTimingEvent.SubtitleOff),
            fixed(SubtitleTimingEvent.Load),
        )
    }
}
