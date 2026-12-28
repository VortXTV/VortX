package com.vortx.android.player

import com.vortx.android.skip.*
import com.vortx.android.skip.SkipSegment.Kind
import org.junit.Assert.*
import org.junit.Test

class TitleSkipMenuTest {
    @Test fun remoteBackRestoresEachKindAndRetiresOldPages() {
        val sheets = PlayerSheetState()
        sheets.value = ControlSheet.PLAYER_SETTINGS
        sheets.openChild(sheets.page, ControlSheet.TITLE_SKIPS)
        for (kind in listOf(Kind.INTRO, Kind.RECAP, Kind.CREDITS)) {
            val page = titleSkipPage(kind)
            sheets.openChild(sheets.page, page)
            assertTrue(sheets.value.editingTitleSkips)
            val old = sheets.page
            assertEquals(kind, old.sheet.titleSkipKind)
            sheets.back(old)
            assertEquals(ControlSheet.TITLE_SKIPS, sheets.value)
            assertEquals(page, sheets.page.restore)
            sheets.back(old)
            assertEquals(ControlSheet.TITLE_SKIPS, sheets.value)
        }
        sheets.back(sheets.page)
        assertEquals(ControlSheet.TITLE_SKIPS, sheets.page.restore)
        assertFalse(sheets.value.editingTitleSkips)
    }

    @Test fun actualMenuOptionsEditJustOneKindThenResetOrForget() {
        val file = listOf(SegmentCandidate(Kind.INTRO, 10.0, 40.0, SegmentCandidate.Source.CHAPTER, .8))
        val original = TitleSkipChoices(recap = SegmentChoice(SkipMode.NEVER))
        var saved = original
        var skipped = false
        fun options(sheet: ControlSheet) = TitleSkipMenu(true, saved, saved.plan(file, 300.0), 0, AutoSkipKinds(),
            Kind.INTRO, save = { saved = it }, skip = { skipped = true }).options(sheet) { id, args ->
            "$id " + args.joinToString()
        }
        val page = titleSkipPage(Kind.INTRO)
        val intro = options(page)
        assertEquals(4, intro.count { it.isChoice })
        assertEquals(1, intro.count { it.isChoice && it.selected })
        assertTrue(intro.any { "0:10" in it.label && "0:40" in it.label })
        intro.filter { it.isChoice }[1].onPick!!()
        assertEquals(original.copy(intro = SegmentChoice(SkipMode.AUTO)), saved)
        options(page).last { it.enabled && !it.isChoice && it.selected }.onPick!!()
        assertFalse(saved.intro.prompt)
        options(ControlSheet.TITLE_SKIPS).single { it.dismissOnPick && it.onPick != null }.onPick!!()
        assertTrue(skipped)
        options(page).last().onPick!!()
        assertEquals(original, saved)
        val overview = options(ControlSheet.TITLE_SKIPS)
        assertEquals(3, overview.count { it.opens != null })
        overview.last().onPick!!()
        assertEquals(TitleSkipChoices(), saved)
    }

    @Test fun previewShowsBothObservedClocksAndStillProtectsAScene() {
        val chapter = SegmentCandidate(Kind.CREDITS, 250.0, 280.0, SegmentCandidate.Source.CHAPTER, .8)
        val exact = SegmentCandidate(Kind.CREDITS, 250.0, 298.0, SegmentCandidate.Source.CROWD_API, .9, true, true)
        val scene = SegmentCandidate.story(270.0, 275.0, SegmentCandidate.Source.CHAPTER)
        val choices = TitleSkipChoices(requireAgreement = true)
        val plan = choices.plan(listOf(chapter, exact, scene), 300.0)
        val menu = TitleSkipMenu(false, choices, plan, 5, AutoSkipKinds(), null, save = {}, skip = {})
        val preview = menu.options(titleSkipPage(Kind.CREDITS)) { id, args -> "$id " + args.joinToString() }
            .filter { it.isStatus }.joinToString { it.label + " " + it.detail }
        assertTrue("4:30" in preview)
        assertTrue("4:40" in preview)
        assertTrue("4:58" in preview)
        assertTrue(plan.timeline.holdsAdvance(271_000))
        assertEquals(CueEvidence.CONFLICT, plan.evidence.values.single())
    }

    @Test fun unreadableChoicesShowAnExplanationAndLeaveForgetAvailable() {
        val unreadable = TitleSkipChoices.Unreadable
        var saved: TitleSkipChoices? = null
        val options = TitleSkipMenu(true, unreadable, unreadable.plan(emptyList(), 300.0), 5, AutoSkipKinds(), null,
            save = { saved = it }, skip = {}).options(ControlSheet.TITLE_SKIPS) { id, _ -> id.toString() }
        assertTrue(options.any { it.isFailure && it.isStatus && !it.enabled })
        assertTrue(options.last().enabled)
        options.last().onPick!!()
        assertEquals(TitleSkipChoices(), saved)
    }

    @Test fun signedOutDeviceOwnerCanRetainALocalProfileSelectionButCannotAdoptAnAccount() {
        val profile = com.vortx.android.profile.UserProfile.OWNER_ID
        val local = CaptionViewer(requireNotNull(CaptionViewer.key("signed-out", profile)), 1L, null, Any())
        assertTrue(local.isLocalSkipViewer())
        assertTrue(local.copy(selection = null).isLocalSkipViewer())
        assertFalse(local.copy(mount = Any()).isLocalSkipViewer())
        assertFalse(local.copy(key = requireNotNull(CaptionViewer.key("account", profile))).isLocalSkipViewer())
    }

    @Test fun pendingSourceAndPartyChangesRejectThePreviouslyMountedMenu() {
        val sample = PlayerState(durationMs = 100_000, seekLoad = 4, seekRevision = 9)
        assertTrue(sample.acceptsTitleSkipEdit(sample, true))
        assertFalse(sample.acceptsTitleSkipEdit(sample, false))
        for (stale in listOf(sample.copy(seekLoad = 5), sample.copy(durationMs = 101_000),
            sample.copy(seekRevision = 10), sample.copy(seekPending = true),
            sample.copy(hasEnded = true), sample.copy(hasError = true))) {
            assertFalse(sample.acceptsTitleSkipEdit(stale, true))
        }
    }
}
