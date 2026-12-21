package com.vortx.android.skip

import com.vortx.android.model.TrackPreferenceViewer
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.trackViewerKey
import com.vortx.android.skip.SkipSegment.Kind
import com.vortx.android.sync.NativeAccountSyncTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class AutoSkipKindsTest {
    @Test fun disablingOneCountdownKeepsTheEpisodeMarkerAndAllOtherDelays() {
        for (kind in listOf(Kind.INTRO, Kind.RECAP)) {
            val choices = AutoSkipKinds(intro = kind != Kind.INTRO, recap = kind != Kind.RECAP)
            val segment = SkipSegment(kind, 11.0, 48.0)
            val state = AutoSkipCountdownState()
            for (position in 11_000L..31_000L step 1_000L) {
                assertEquals(AutoSkipCountdownDecision.Idle, AutoSkipCountdownPolicy.advance(
                    state, "episode", segment, position, 900_000L, playbackActive = true,
                    delaySeconds = segment.automaticDelaySeconds(17, choices)))
            }
            assertEquals(AutoSkipSegmentKey(segment), state.activeSegment)
            assertFalse(state.isSuppressed(segment))
            assertEquals(17.0, segment.automaticDelaySeconds(17), 0.0)
            for (other in Kind.entries.filterNot { it == kind }) {
                val current = segment.copy(kind = other)
                assertEquals(17.0, current.automaticDelaySeconds(17, choices), 0.0)
                assertEquals(0.0, current.automaticDelaySeconds(0, choices), 0.0)
                assertEquals(0.0, current.copy(manualOnly = true).automaticDelaySeconds(17, choices), 0.0)
                assertEquals(0.0, current.copy(serverPrompt = true).automaticDelaySeconds(17, choices), 0.0)
            }
        }
    }

    @Test fun optOutsStayWithTheirProfileAndRetiredScreensCannotWrite() {
        val context = NativeAccountSyncTest.TestContext()
        fun viewer(owner: String, profile: String) = TrackPreferenceViewer(trackViewerKey(owner, profile), 1, Any())
        var active: TrackPreferenceViewer? = viewer("owner", "a")
        fun mounted() = TrackPreferencesStore(context, false) { active }
        val first = mounted()
        assertEquals(AutoSkipKinds(), first.autoSkipKinds)
        first.autoSkipKinds = AutoSkipKinds(intro = false)
        active = viewer("owner", "b")
        assertEquals(AutoSkipKinds(), mounted().autoSkipKinds)
        mounted().autoSkipKinds = AutoSkipKinds(recap = false)
        active = viewer("other", "a")
        assertEquals(AutoSkipKinds(), mounted().autoSkipKinds)
        active = viewer("owner", "a")
        first.autoSkipKinds = AutoSkipKinds()
        assertEquals(AutoSkipKinds(intro = false), mounted().autoSkipKinds)
        TrackPreferencesStore.forgetPriorities(context, "owner", "a")
        assertEquals(AutoSkipKinds(), mounted().autoSkipKinds)
        active = viewer("owner", "b")
        assertEquals(AutoSkipKinds(recap = false), mounted().autoSkipKinds)
        active = null
        mounted().autoSkipKinds = AutoSkipKinds(false, false)
        assertEquals(AutoSkipKinds(), mounted().autoSkipKinds)
    }
}
