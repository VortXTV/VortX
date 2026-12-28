package com.vortx.android.player

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Isolated overlay tests can pass even when ART rejects a large compiled Compose route. */
@RunWith(AndroidJUnit4::class)
class PlaybackEntryPointsDeviceTest {
    @Test fun phoneRouteLoadsOnDevice() = loadRoute("ui", "VortXApp")

    @Test fun playerRouteLoadsOnDevice() = loadRoute("player", "PlayerScreen")

    private fun loadRoute(area: String, entry: String) {
        val loader = InstrumentationRegistry.getInstrumentation().targetContext.classLoader
        val owner = Class.forName("com.vortx.android.$area.${entry}Kt", true, loader)
        assertTrue("Missing $entry entry point", owner.declaredMethods.any { it.name.substringBefore('-') == entry })
    }
}
