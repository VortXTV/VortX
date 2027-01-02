package com.vortx.android.ui.prefs

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class NetworkUseTest {
    @Test fun preservingDefaultsAndReversingTheSetting() {
        assertEquals(NetworkUse.Mode.USUAL, NetworkUse.Mode.from(null))
        assertEquals(NetworkUse.Mode.USUAL, NetworkUse.Mode.from("invalid"))
        for (cost in NetworkUse.Cost.entries) {
            assertFalse(NetworkUse(NetworkUse.Mode.USUAL, cost).saving)
            assertTrue(NetworkUse(NetworkUse.Mode.ALWAYS, cost).saving)
        }
    }

    @Test fun meteringAndDataSaverFollowTheActiveNetwork() {
        fun path(validated: Boolean = true, metered: Boolean = false, cellular: Boolean = false, limited: Boolean = false) =
            NetworkUse.Cost.from(validated, metered, cellular, limited)
        val route = listOf(NetworkUse.Cost.UNKNOWN, path(), path(cellular = true), path(metered = true),
            path(validated = false, metered = true), path(limited = true), path())
        assertEquals(listOf("UNKNOWN", "UNMETERED", "METERED", "METERED", "OFFLINE", "LIMITED", "UNMETERED"),
            route.map { it.name })
        assertEquals(listOf(true, false, true, true, true, true, false),
            route.map { NetworkUse(NetworkUse.Mode.METERED, it).saving })
    }

    @Test fun aDeviceWithoutAnOptInAllowsAutomaticTrailersOnEveryValidatedPath() {
        for (cost in NetworkUse.Cost.entries) {
            val online = cost in listOf(NetworkUse.Cost.LIMITED, NetworkUse.Cost.METERED, NetworkUse.Cost.UNMETERED)
            for (raw in listOf(null, "", "invalid", "USUAL", "METERED", "ALWAYS")) {
                val policy = NetworkUse(NetworkUse.Mode.from(raw), cost)
                assertEquals(online, policy.online)
                val paused = raw == "ALWAYS" || (raw == "METERED" && cost != NetworkUse.Cost.UNMETERED)
                assertEquals(online && !paused, policy.allowsAutomaticTrailers)
            }
        }
    }

    @Test fun deviceSavingOnlyGatesAutoTrailersAndDoesNotChangeMovieFocusOrManualPlayback() {
        val root = File("src/main/kotlin/com/vortx/android/ui")
        val focus = root.resolve("components/MovieFocus.kt").readText()
        assertFalse(focus.contains("networkUse"))
        assertFalse(focus.contains("preferences.maxFileSizeGB"))
        assertTrue(focus.contains("setting.enabled") && focus.contains("NET_CAPABILITY_VALIDATED"))
        val hero = root.resolve("tv/TvAmbientHero.kt").readText()
        assertTrue("gate before dwell and during resolution", hero.split("allowsAutomaticTrailers").size >= 3)
        assertFalse(root.resolve("components/CardTrailerMenu.kt").readText().contains("networkUse"))
        val strings = File("src/main/res/values/network_use.xml").readText()
        assertTrue(strings.contains("automatic trailers", ignoreCase = true))
        assertFalse(strings.contains("preload", ignoreCase = true))
    }
}
