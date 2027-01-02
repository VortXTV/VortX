package com.vortx.android.player

import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourceQuickFilterMemory
import com.vortx.android.sync.NativeAccountSyncTest
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackDefaultsTest {
    @Test fun clockAndFrameMatchingRespectExplicitOff() {
        val context = NativeAccountSyncTest.TestContext()
        assertTrue(PlayerTimeLabelSettings.showClock(context))
        assertTrue(MatchFrameRateSetting.isEnabled(context))
        PlayerTimeLabelSettings.setShowClock(context, false)
        MatchFrameRateSetting.setEnabled(context, false)
        assertFalse(PlayerTimeLabelSettings.showClock(context))
        assertFalse(MatchFrameRateSetting.isEnabled(context))
    }

    @Test fun fullAddonRowsWithRememberedFiltersKeepExplicitChoicesAndExplanationsOff() {
        val context = NativeAccountSyncTest.TestContext()
        val sources = SourcePreferencesStore(context)
        val memory = SourceQuickFilterMemory(context)
        assertFalse(sources.compactStreamLabels)
        assertTrue(memory.enabled)
        assertFalse(sources.showSourceExplanations)
        memory.setEnabled(false)
        sources.compactStreamLabels = true
        assertTrue(SourcePreferencesStore(context).compactStreamLabels)
        sources.compactStreamLabels = false
        assertFalse(SourcePreferencesStore(context).compactStreamLabels)
        assertFalse(SourceQuickFilterMemory(context).enabled)
        assertFalse(SourcePreferencesStore(context).showSourceExplanations)
    }
}
