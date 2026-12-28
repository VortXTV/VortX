package com.vortx.android.skip

import com.vortx.android.model.TrackPreferenceViewer
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.trackViewerKey
import com.vortx.android.sync.NativeAccountSyncTest
import org.junit.Assert.assertEquals
import org.junit.Test

class IntroPromptStoreTest {
    @Test fun offsetIsLocalToTheCurrentProfileAndNeverOverwritesKindChoices() {
        val context = NativeAccountSyncTest.TestContext()
        fun viewer(owner: String, profile: String) = TrackPreferenceViewer(trackViewerKey(owner, profile), 1, Any())
        var active: TrackPreferenceViewer? = viewer("owner", "a")
        fun mounted() = TrackPreferencesStore(context, false) { active }
        val first = mounted()
        assertEquals(0, first.introPromptSeconds)
        first.autoSkipKinds = AutoSkipKinds(intro = false)
        first.introPromptSeconds = Int.MIN_VALUE
        assertEquals(-10, mounted().introPromptSeconds)
        mounted().autoSkipKinds = AutoSkipKinds(recap = false)
        assertEquals(-10, first.introPromptSeconds)
        active = viewer("owner", "b")
        assertEquals(0, first.introPromptSeconds)
        assertEquals(0, mounted().introPromptSeconds)
        mounted().introPromptSeconds = 7
        active = viewer("other", "a")
        assertEquals(0, mounted().introPromptSeconds)
        active = viewer("owner", "a")
        first.introPromptSeconds = 9
        assertEquals(-10, mounted().introPromptSeconds)
        mounted().introPromptSeconds = Int.MAX_VALUE
        assertEquals(10, mounted().introPromptSeconds)
        mounted().introPromptSeconds = 0
        assertEquals(0, mounted().introPromptSeconds)
        assertEquals(AutoSkipKinds(recap = false), mounted().autoSkipKinds)
        mounted().introPromptSeconds = 3
        TrackPreferencesStore.forgetPriorities(context, "owner", "a")
        assertEquals(0, mounted().introPromptSeconds)
        active = viewer("owner", "b")
        assertEquals(7, mounted().introPromptSeconds)
        active = null
        mounted().introPromptSeconds = -7
        assertEquals(0, mounted().introPromptSeconds)
    }
}
