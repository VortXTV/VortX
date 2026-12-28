package com.vortx.android.ui.prefs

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
}
