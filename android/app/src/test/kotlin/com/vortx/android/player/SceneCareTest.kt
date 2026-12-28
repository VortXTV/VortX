package com.vortx.android.player

import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.skip.MountedSkipIdentity
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SkipSegment
import org.junit.Assert.*
import org.junit.Test

class SceneCareTest {
    private val duration = 90_000L
    private val warn = SceneRange(1_000, 4_000, SceneAction.WARN)
    private val mute = SceneRange(10_000, 15_000, SceneAction.MUTE)
    private val skip = SceneRange(30_000, 40_000, SceneAction.SKIP)
    private val plan = ScenePlan(enabled = true, ranges = listOf(warn, mute, skip))
    private fun title(episode: Int = 1) = requireNotNull(MountedSkipIdentity.create(
        "series", "tt1234567", "tt1234567:2:$episode", 2, episode, saved = true))
    private fun key(account: String = "sample", profile: String = "adult", slot: String = "A",
                    episode: Int = 1, runtime: Long = duration) =
        requireNotNull(sceneKey(account, profile, slot, title(episode), runtime))

    @Test fun offByDefaultAndOnlyAdmissibleIntervalsCanBeSaved() {
        assertFalse(ScenePlan().enabled)
        assertTrue(ScenePlan().mask.isEmpty())
        assertTrue(plan.valid(duration))
        for (bad in listOf(warn.copy(startMs = -1), warn.copy(endMs = 0), warn.copy(endMs = 1_001),
            skip.copy(endMs = duration), mute.copy(endMs = duration + 1), mute.copy(endMs = Long.MAX_VALUE))) {
            assertFalse(plan.copy(ranges = listOf(bad)).valid(duration))
        }
        assertFalse(plan.copy(ranges = listOf(mute, warn)).valid(duration))
        assertFalse(plan.copy(ranges = listOf(mute, mute)).valid(duration))
        assertFalse(plan.copy(ranges = listOf(warn, mute.copy(startMs = 3_999))).valid(duration))
        assertTrue(plan.copy(ranges = listOf(warn, mute.copy(startMs = 4_000))).valid(duration))
        assertFalse(plan.copy(ranges = List(33) { SceneRange(it*1000L, it*1000L + 1000, SceneAction.MUTE) }).valid(duration))
    }

    @Test fun editorTimesAreUnambiguousAndNeverWrap() {
        assertEquals(3_723_045L, sceneTime("1:02:03.045"))
        assertEquals(123_400L, sceneTime("02:03.4"))
        assertEquals(2_000L, sceneTime("2"))
        for (bad in listOf("", "1.0011", "-1", "2:99", "1:60:20", "1:2:3:4", "00:11.", "9".repeat(40)))
            assertNull(bad, sceneTime(bad))
        for (ms in listOf(0L, 50L, 999L, 3_600_000L, 86_399_999L)) assertEquals(ms, sceneTime(sceneStamp(ms)))
    }

    @Test fun deletionCanBeUndoneAndAnInvalidEditCannotOverwriteAnotherRange() {
        val deleted = SceneEdits(plan)
        assertTrue(deleted.remove(mute))
        assertEquals(listOf(warn, skip), deleted.plan.ranges)
        assertFalse(deleted.remove(mute))
        assertTrue(deleted.undo())
        assertEquals(plan, deleted.plan)
        assertFalse(deleted.undo())
        assertFalse(deleted.put(warn, mute.copy(startMs = 9_999), duration))
        assertEquals(plan, deleted.plan)
        assertTrue(deleted.put(warn, warn.copy(startMs = 0), duration))
        assertFalse(deleted.put(warn, warn.copy(endMs = 5000), duration))
        assertTrue(deleted.put(null, SceneRange(15_000, 20_000, SceneAction.WARN), duration))
        assertEquals(15_000L, deleted.plan.ranges[2].startMs)
    }

    @Test fun onlyExplicitWholeWordsAreHiddenAndNoPatternsAreInterpreted() {
        val chosen = requireNotNull(sceneWords("Red, café, EARTH, l’été, RED"))
        assertEquals(4, chosen.size)
        val words = SceneWords(chosen)
        assertEquals("•••, reddish!\n••••• ••••• •••••", words.mask("Red, reddish!\nCAFE\u0301 Earth l’été"))
        assertEquals("reddish red2 _red red-blue", words.mask("reddish red2 _red red-blue"))
        assertEquals("red", SceneWords(emptySet()).mask("red"))
        assertEquals(emptySet<String>(), sceneWords(""))
        for (bad in listOf(".*", "red|blue", "red,,blue", "ice cream", "a".repeat(49), (0..32).joinToString(",")))
            assertNull(bad, sceneWords(bad))
    }

    @Test fun savedChoicesCannotActivateAfterDamageOrWhenWordMaskingIsOff() {
        val edited = plan.copy(words = setOf("test"))
        assertTrue(edited.mask.isEmpty())
        assertEquals(setOf("test"), edited.copy(maskWords = true).mask)
        assertEquals(edited, decodeScenes(edited.encode(), duration))
        assertNull(decodeScenes(edited.encode(), 35_000))
        for (bad in listOf("{}", "1,true,2", edited.encode()+"!", "x".repeat(8193),
            edited.encode().replace("WARN", "UNKNOWN"), edited.encode().replace("1000", "1000.1"))) {
            assertNull(decodeScenes(bad, duration))
        }
    }

    @Test fun readingDoesNotCreateAHistoryRecordAndWritesAreExactAndRevocable() {
        val file = LayoutMemoryPreferences()
        var current = true
        fun open(k: String = key()) = SceneFile(file, k, duration) { current }
        val one = open()
        val stale = open()
        assertEquals(ScenePlan(), one.read())
        assertTrue(file.all.isEmpty())
        assertTrue(one.save(ScenePlan(), plan))
        assertFalse(stale.save(ScenePlan(), plan.copy(enabled = false)))
        assertEquals(plan, open().read())
        for (different in listOf(key(account = "other"), key(profile = "different"), key(slot = "B"),
            key(episode = 2), key(runtime = duration+1))) assertEquals(ScenePlan(), open(different).read())
        assertFalse(listOf("sample","adult","tt1234567").any { file.all.toString().contains(it) })
        current = false
        assertNull(one.read())
        assertFalse(one.save(plan, ScenePlan()))
        current = true
        assertTrue(one.save(plan, ScenePlan()))
        assertTrue(file.all.isEmpty())
    }

    @Test fun cleanupRespectsAccountAndOtherLocalSettingsEvenAfterRemoteRemoval() {
        val file = LayoutMemoryPreferences(mapOf("Other" to "keep"))
        listOf(key(), key(profile = "sibling"), key(account = "second")).forEach { file.edit().putString(it, plan.encode()).apply() }
        retainSceneCare(file, "sample", setOf("sibling"))
        assertEquals(setOf("Other", key(profile = "sibling"), key(account = "second")), file.all.keys)
        assertNull(sceneKey("", "p", "slot", title(), duration))
        assertNull(sceneKey("sample", "", "slot", title(), duration))
        assertNull(sceneKey("sample", "p", "slot", title(), 0))
    }

    @Test fun anAccountRelinkRetiresAllOldTitleChoicesEvenIfTheOldLinkReturns() {
        val file = LayoutMemoryPreferences()
        listOf(key(), key(episode = 2), key(slot = "new"), key(profile = "other")).forEach {
            file.edit().putString(it, plan.encode()).apply()
        }
        retainSceneBinding(file, "sample", "adult", "new")
        assertEquals(setOf(key(slot = "new"), key(profile = "other")), file.all.keys)
        retainSceneBinding(file, "sample", "adult", "A")
        assertEquals(setOf(key(profile = "other")), file.all.keys)
    }

    @Test fun confirmedSignOutClearsOnlyPersonalSceneRecords() {
        val file = LayoutMemoryPreferences(mapOf("caption" to "keep", "scene.other" to "keep"))
        file.edit().putString(key(), plan.encode()).putString(key(account = "second"), plan.encode()).apply()
        clearSceneCare(file)
        assertEquals(setOf("caption", "scene.other"), file.all.keys)
        clearSceneCare(file)
        assertEquals(2, file.all.size)
    }

    @Test fun rosterRetirementSkipsCosmeticsAndFollowsSharedParentChanges() {
        val parent = com.vortx.android.profile.UserProfile("parent", "Main", "1", isOwner = true)
        val shared = parent.copy(id = "shared", isOwner = false)
        val separate = shared.copy(id = "separate", usesOwnAccount = true)
        val before = listOf(parent, shared, separate)
        assertTrue(retiredPlayerProfiles(before, before.reversed().map { it.copy(name = "New", avatar = "2") }).isEmpty())
        for (change in listOf(shared.copy(isKids = true), shared.copy(pin = "pin"), shared.copy(usesOwnAccount = true))) {
            assertEquals(setOf("shared"), retiredPlayerProfiles(before, listOf(parent, change, separate)))
        }
        assertEquals(setOf("shared"), retiredPlayerProfiles(before, listOf(parent, separate)))
        assertEquals(setOf("parent", "shared"),
            retiredPlayerProfiles(before, listOf(parent.copy(usesOwnAccount = true), shared, separate)))
        assertEquals(setOf("parent", "shared"),
            retiredPlayerProfiles(before, listOf(parent.copy(id = "replacement"), shared, separate)))
    }

    @Test fun aProfileBecomingRestrictedNeverKeepsItsChoices() {
        val profile = com.vortx.android.profile.UserProfile(id = "adult", name = "Adult", avatar = "")
        val sibling = profile.copy(id = "sibling")
        for (restricted in listOf(profile.copy(isKids = true), profile.copy(pin = "test"))) {
            assertEquals(setOf("sibling"), sceneAdultIds(listOf(restricted, sibling), emptySet()))
        }
        assertEquals(setOf("sibling"), sceneAdultIds(listOf(profile, sibling), setOf("adult")))
    }

    @Test fun warnPrecedesTheRangeAndSkipOnlyRunsOnceUntilNaturalReentry() {
        val guard = SceneGuard()
        val seeks = mutableListOf<Long>()
        fun sample(at: Long, revision: Long = 0, pending: Boolean = false, active: Boolean = true) = guard.advance(
            plan, at, revision, pending, active, maySkip = { true }, mute = { null }, seek = { seeks.add(it) })
        assertEquals(SceneNotice.WARN, sample(0))
        assertEquals(SceneNotice.WARN, sample(3_999))
        assertNull(sample(4_000))
        assertNull(sample(30_001, active = false))
        assertEquals(SceneNotice.SKIPPED, sample(30_001))
        sample(30_002)
        sample(30_010, 1, pending = true)
        sample(30_010, 1)
        sample(35_000, 1)
        assertEquals(listOf(40_000L), seeks)
        sample(20_000, 2)
        sample(31_000, 2)
        assertEquals(listOf(40_000L, 40_000L), seeks)
    }

    @Test fun skipsCannotCompeteWithOtherMarkersOrCrossProtectedStory() {
        fun safe(markers: List<SegmentCandidate> = emptyList(), waiting: Boolean = false) =
            allowSceneSkip(skip, duration, markers, waiting)
        assertTrue(safe())
        assertFalse(safe(waiting = true))
        val chapter = SegmentCandidate.Source.CHAPTER
        assertFalse(safe(listOf(SegmentCandidate.story(32.0, 37.0, chapter))))
        assertFalse(safe(listOf(SegmentCandidate.story(20.0, null, chapter))))
        assertTrue(safe(listOf(SegmentCandidate.story(60.0, 70.0, chapter))))
        assertFalse(safe(listOf(SegmentCandidate.incompleteCache)))
        for (kind in SkipSegment.Kind.entries)
            assertFalse(safe(listOf(SegmentCandidate(kind, 39.0, 50.0, chapter, 1.0))))
        assertFalse(allowSceneSkip(skip.copy(endMs = duration), duration, emptyList(), false))
    }

    @Test fun aDeniedOrFailedSeekDegradesToWarningWithoutLateRetry() {
        val guard = SceneGuard()
        var attempts = 0
        fun tick(at: Long, consent: Boolean) = guard.advance(plan, at, 0, false, true,
            maySkip = { consent }, mute = { null }, seek = { attempts++; false })
        assertEquals(SceneNotice.WARN, tick(30_001, false))
        assertEquals(SceneNotice.WARN, tick(30_500, true))
        assertEquals(0, attempts)
        tick(41_000, true)
        assertEquals(SceneNotice.WARN, tick(30_001, true))
        tick(30_500, true)
        assertEquals(1, attempts)
    }

    @Test fun muteReleaseIsIdempotentAndManualOverrideLastsUntilLeavingTheRange() {
        val guard = SceneGuard()
        var acquired = 0
        var restored = 0
        fun tick(at: Long, active: Boolean = true, revision: Long = 0, pending: Boolean = false) = guard.advance(
            plan, at, revision, pending, active, maySkip = { false },
            mute = { acquired++; { restored++ } }, seek = { false })
        assertEquals(SceneNotice.MUTED, tick(10_000))
        tick(10_100)
        assertEquals(1, acquired)
        guard.manualSound()
        tick(10_200)
        assertEquals(1, acquired)
        assertEquals(1, restored)
        tick(15_000)
        tick(10_000)
        tick(11_000, pending = true, revision = 1)
        tick(12_000, revision = 1)
        assertEquals(2, acquired)
        assertEquals(2, restored)
        tick(1_000, revision = 2)
        tick(10_100, revision = 2)
        tick(10_110, active = false, revision = 2)
        assertEquals(3, restored)
        tick(10_120, revision = 2)
        guard.close()
        guard.close()
        tick(10_130, revision = 2)
        assertEquals(4, acquired)
        assertEquals(4, restored)
    }

    @Test fun aSeekWhileTheOwnerIsLoadingAndAnOpenMenuCannotTriggerALateSkip() {
        val guard = SceneGuard(initialRevision = 2)
        var attempts = 0
        fun tick(at: Long, menu: Boolean) = guard.advance(plan, at, 3, false, true,
            maySkip = { true }, mute = { null }, seek = { attempts++; true }, menuOpen = menu)
        tick(31_000, false)
        tick(42_000, false)
        tick(31_000, true)
        tick(31_100, false)
        assertEquals(0, attempts)
    }

    @Test fun openingAControlWhileAudioPlaysDoesNotUnmuteTheScene() {
        val guard = SceneGuard()
        var count = 0
        fun tick(at: Long, menu: Boolean) = guard.advance(plan, at, 0, false, true,
            maySkip = { true }, mute = { { count++ } }, seek = { false }, menuOpen = menu)
        tick(10_000, false)
        tick(11_000, true)
        assertEquals(0, count)
        tick(15_000, true)
        assertEquals(1, count)
    }

    @Test fun existingMuteAndDisabledPlansAreNeverClaimed() {
        val guard = SceneGuard()
        fun tick(plan: ScenePlan) = guard.advance(plan, 11_000, 0, false, true,
            maySkip = { false }, mute = { null }, seek = { false })
        assertNull(tick(ScenePlan()))
        assertEquals(SceneNotice.WARN, tick(plan))
        guard.close()
    }

    @Test fun aReusedRestoreFunctionStillGetsDistinctLeases() {
        val output = SceneSound()
        var count = 0
        val restore: () -> Unit = { count++ }
        val first = requireNotNull(output.take({ true }, restore))
        first()
        val next = requireNotNull(output.take({ true }, restore))
        first()
        assertEquals(1, count)
        next()
        assertEquals(2, count)
    }

    @Test fun soundLeaseIsExclusiveAndOnlyItsOwnStillMutedValueIsRestored() {
        val output = SceneSound()
        var level = 0.7f
        var restores = 0
        fun take() = output.take(
            start = { if (level <= 0f) false else { level = 0f; true } },
            restore = { if (level == 0f) { level = 0.7f; restores++ } })
        val old = requireNotNull(take())
        assertNull(take())
        level = 0.3f
        old()
        assertEquals(0.3f, level)
        val latest = requireNotNull(take())
        old()
        assertEquals(0f, level)
        latest()
        latest()
        assertEquals(1, restores)
        level = 0f
        assertNull(take())
        assertEquals(1, restores)
    }
}
