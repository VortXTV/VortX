package com.vortx.android.ui.tv

import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException

class TvPinPromptTest {
    private val locked = UserProfile("viewer", "Viewer", "sun", pin = "locked")
    private val other = UserProfile("other", "Other", "moon")
    private val marker = TvPinPrompt.digest("account", "viewer")
    private fun roster(account: String = "account", active: String = "viewer",
                       profiles: List<UserProfile> = listOf(locked, other), picked: Boolean = false, pending: Boolean = false) =
        AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account(account, 1), profiles, active, pending, picked)

    @Test fun explicitOptInOnlyTargetsTheMatchingLockedViewer() {
        assertNull(TvPinPrompt.target("", roster()))
        assertNull(TvPinPrompt.target("unreadable", roster()))
        assertNull(TvPinPrompt.target(marker, roster(account = "elsewhere")))
        assertNull(TvPinPrompt.target(marker, roster(active = "other")))
        assertNull(TvPinPrompt.target(marker, roster(profiles = listOf(other))))
        assertNull(TvPinPrompt.target(marker, roster(profiles = listOf(locked, locked))))
        assertNull(TvPinPrompt.target(marker, roster(profiles = listOf(locked.copy(pin = null)))))
        assertNull(TvPinPrompt.target(marker, roster(pending = true)))
        assertNull(TvPinPrompt.target(marker, roster(picked = true)))
        assertSame(locked, TvPinPrompt.target(marker, roster()))
        assertSame(locked, TvPinPrompt.target(marker, roster(profiles = listOf(locked))))
    }

    @Test fun optInOrUnreadableDeviceStateKeepsTheSignedOutShellClosed() {
        assertFalse(TvPinPrompt.protectSignedOut(emptyArray()))
        assertFalse(TvPinPrompt.protectSignedOut(arrayOf("other")))
        assertTrue(TvPinPrompt.protectSignedOut(arrayOf("tv-pin-prompt-" + marker)))
        assertTrue(TvPinPrompt.protectSignedOut(arrayOf("tv-pin-prompt-aborted.new")))
        assertTrue(TvPinPrompt.protectSignedOut(null))
    }

    @Test fun onlyConfirmedAbsenceCanSkipThePickerAndAtomicRecoveryRunsFirst() {
        val base = File("tv-pin-prompt-fixture")
        fun absent(suffix: String?) = TvPinPrompt.readMarker(base, { throw FileNotFoundException() }) {
            it.path != base.path + suffix
        }
        assertEquals("", absent(null))
        for (suffix in listOf("", ".bak", ".new")) assertTrue(absent(suffix).isNotBlank())
        assertNotEquals("", TvPinPrompt.readMarker(base, { throw IOException() }) { true })
        assertEquals(marker, TvPinPrompt.readMarker(base, { marker.byteInputStream() }) { error("Already recovered") })
        assertNotEquals("", TvPinPrompt.readMarker(base, { "".byteInputStream() }) { true })
    }

    @Test fun staleMarkerKeepsEvenOneRemainingViewerOnThePicker() {
        val stale = roster(active = other.id, profiles = listOf(other))
        assertTrue(TvPinPrompt.requiresChoice(marker, stale))
        assertTrue(TvPinPrompt.requiresChoice("unreadable", stale))
        assertFalse(TvPinPrompt.requiresChoice("", stale))
        assertFalse(TvPinPrompt.requiresChoice(marker, roster(picked = true)))
        assertFalse(TvPinPrompt.requiresChoice(marker, null))
        assertNotEquals(TvPinPrompt.digest("ab", "c"), TvPinPrompt.digest("a", "bc"))
        assertTrue(marker.matches(Regex("[a-f0-9]{64}")))
    }
}
