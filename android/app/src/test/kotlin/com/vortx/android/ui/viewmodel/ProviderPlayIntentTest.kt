package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.providerPlayIsCurrent
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProviderPlayIntentTest {
    @Test fun onlyOneChoiceCarriesTheCurrentGestureAndRevocationSurvivesSuspension() = runBlocking {
        var current = true
        val grant = { current }
        val calls = mutableListOf<Boolean>()
        for (index in 0..3) {
            resolvePlaybackChoice(grant.takeIf { index == 0 }) {
                calls += providerPlayIsCurrent()
            }
            assertFalse(providerPlayIsCurrent())
        }
        assertEquals(listOf(true, false, false, false), calls)
        resolvePlaybackChoice(grant) {
            assertTrue(providerPlayIsCurrent())
            current = false
            yield()
            assertFalse(providerPlayIsCurrent())
        }
        assertFalse(resolvePlaybackChoice(null) { providerPlayIsCurrent() })
        assertFalse(providerPlayIsCurrent())
    }
}
