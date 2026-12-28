package com.vortx.android.skip

import com.vortx.android.model.TrackPreferenceViewer
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.trackViewerKey
import com.vortx.android.sources.trackViewerScope
import com.vortx.android.sync.NativeAccountSyncTest
import org.junit.Assert.*
import org.junit.Test

class TitleSkipStoreTest {
    private fun key(slot: String = "binding", number: Int? = 1, title: String = "tt1234567"): TitleSkipKey {
        val mounted = if (number == null) MountedSkipIdentity.create("movie", title, title, null, null, true)
            else MountedSkipIdentity.create("series", title, "$title:1:$number", 1, number, true)
        return TitleSkipKey.forViewer(slot, requireNotNull(mounted))
    }

    private val reset = TitleSkipChoices()
    private val picked = TitleSkipChoices(SegmentChoice(SkipMode.AUTO, false), SegmentChoice(SkipMode.NEVER),
        SegmentChoice(SkipMode.ASK), requireAgreement = true)

    @Test fun anAuthenticatedRosterRetiresOnlyAbsentOrReboundTitleOverrides() {
        val context = NativeAccountSyncTest.TestContext()
        var active: TrackPreferenceViewer? = null
        fun select(profile: String, account: String = "one"): TrackPreferencesStore {
            val scope = trackViewerScope(account, profile, "local")
            active = TrackPreferenceViewer(trackViewerKey(account, profile, scope), 1, Any())
            return TrackPreferencesStore(context, false) { active }
        }
        for (id in listOf("removed", "kept", "rebound")) assertTrue(select(id).saveTitleSkips(key(), reset, picked))
        assertTrue(select("removed", "two").saveTitleSkips(key(), reset, picked))
        active = null
        TrackPreferencesStore.retainMediaChoices(context, "one", mapOf("kept" to "local", "rebound" to "different"))
        assertEquals(reset, select("removed").titleSkips(key()))
        assertEquals(reset, select("rebound").titleSkips(key()))
        assertEquals(picked, select("kept").titleSkips(key()))
        assertEquals(picked, select("removed", "two").titleSkips(key()))
    }

    @Test fun perSeriesAndFilmStorageIsOpaqueLocalAndBoundToTheCurrentViewer() {
        val context = NativeAccountSyncTest.TestContext()
        fun viewer(owner: String, profile: String) = TrackPreferenceViewer(trackViewerKey(owner, profile), 1L, Any())
        var active: TrackPreferenceViewer? = viewer("account-a", "viewer-a")
        fun mounted() = TrackPreferencesStore(context, false) { active }
        val first = mounted()
        assertEquals(reset, first.titleSkips(key()))
        assertTrue(first.saveTitleSkips(key(), reset, picked))
        assertEquals(picked, mounted().titleSkips(key(number = 9)))
        for (other in listOf(key(number = null), key(slot = "another"), key(title = "tt7654321"))) {
            assertEquals(reset, mounted().titleSkips(other))
        }
        assertFalse(first.saveTitleSkips(key(), reset, reset))
        assertEquals(picked, first.titleSkips(key()))
        val stored = first.skipKindPrefs.all.toString()
        for (raw in listOf("tt1234567", "binding", "account-a", "viewer-a", ":1:1")) assertFalse(raw in stored)
        assertTrue(context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, 0).all.isEmpty())
        active = viewer("account-a", "viewer-b")
        assertNull(first.titleSkips(key()))
        assertEquals(reset, mounted().titleSkips(key()))
        assertTrue(mounted().saveTitleSkips(key(), reset, picked))
        active = viewer("account-b", "viewer-a")
        assertEquals(reset, mounted().titleSkips(key()))
        active = viewer("account-a", "viewer-a")
        assertFalse(first.saveTitleSkips(key(), picked, reset))
        assertTrue(mounted().saveTitleSkips(key(), picked, reset))
        assertEquals(reset, mounted().titleSkips(key()))
        assertTrue(mounted().saveTitleSkips(key(number = null), reset, picked))
        TrackPreferencesStore.forgetPriorities(context, "account-a", "viewer-a")
        assertEquals(reset, mounted().titleSkips(key(number = null)))
        active = viewer("account-a", "viewer-b")
        assertEquals(picked, mounted().titleSkips(key()))
        active = null
        assertNull(mounted().titleSkips(key()))
        assertFalse(mounted().saveTitleSkips(key(), reset, picked))
    }

    @Test fun malformedOrUnknownStoredOptionsCanNeverEnableAnAutomaticOverride() {
        for (bad in listOf("", "AUTO", "2.123", picked.encode() + "1", picked.encode().dropLast(1),
            picked.encode().replaceFirst("1", "9"))) assertNull(TitleSkipChoices.decode(bad))
        for (mode in SkipMode.entries) for (visible in listOf(true, false)) {
            val one = picked.copy(recap = SegmentChoice(mode, visible))
            assertEquals(one, TitleSkipChoices.decode(one.encode()))
        }
    }

    @Test fun malformedOrWrongTypeRecordsStayManualUntilExplicitlyReplacedOrForgotten() {
        val context = NativeAccountSyncTest.TestContext()
        val viewer = TrackPreferenceViewer(trackViewerKey("account-a", "viewer-a"), 1L, Any())
        val store = TrackPreferencesStore(context, false) { viewer }
        val title = key()
        val path = "title.${viewer.keys.bound}.${title.digest}"
        val file = listOf(
            SegmentCandidate(SkipSegment.Kind.RECAP, 0.0, 25.0, SegmentCandidate.Source.CHAPTER, .8),
            SegmentCandidate(SkipSegment.Kind.INTRO, 30.0, 90.0, SegmentCandidate.Source.CHAPTER, .8),
            SegmentCandidate(SkipSegment.Kind.CREDITS, 250.0, 300.0, SegmentCandidate.Source.CHAPTER, .8),
        )
        fun delays(choices: TitleSkipChoices) = choices.plan(file, 300.0).timeline.segments.map {
            it.automaticDelaySeconds(5, AutoSkipKinds())
        }
        assertEquals(List(3) { 5.0 }, delays(requireNotNull(store.titleSkips(title))))
        for (bad in listOf<Any>("", "broken", "2a1a1a11", 15, true)) {
            val edit = store.skipKindPrefs.edit()
            when (bad) {
                is String -> edit.putString(path, bad)
                is Boolean -> edit.putBoolean(path, bad)
                is Int -> edit.putInt(path, bad)
            }
            edit.apply()
            val manual = requireNotNull(store.titleSkips(title))
            assertEquals(List(3) { 0.0 }, delays(manual))
            assertTrue(manual.recovering)
            assertTrue(manual.plan(file, 300.0).timeline.segments.all { it.promptVisible })
            assertTrue(store.skipKindPrefs.contains(path))
            assertFalse(store.saveTitleSkips(title, reset, picked))
            assertTrue(store.saveTitleSkips(title, manual, reset))
            assertFalse(store.skipKindPrefs.contains(path))
            assertEquals(List(3) { 5.0 }, delays(requireNotNull(store.titleSkips(title))))
        }
        store.skipKindPrefs.edit().putString(path, "damaged").apply()
        assertTrue(store.saveTitleSkips(title, requireNotNull(store.titleSkips(title)), picked))
        assertEquals(picked, store.titleSkips(title))
    }
}
