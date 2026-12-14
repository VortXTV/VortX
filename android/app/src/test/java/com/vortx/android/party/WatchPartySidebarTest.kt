package com.vortx.android.party

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WatchPartySidebarTest {
    @Test fun onlyLiveConsentingMembersOutsidePhoneSetupCanHaveAPlayerToggle() {
        val view = WatchPartyChat.View(Any(), WatchPartyChat.Device.PHONE, WatchPartyChat.Mode.ON, emptyList())
        fun allowed(
            candidate: WatchPartyChat.View? = view,
            connected: Boolean = true,
            owner: Boolean = true,
            current: Boolean = true,
            phone: WatchPartyPhone.Phase? = null,
        ) = partySidebarAllowed(candidate, connected, owner, current, phone)
        assertTrue(allowed())
        assertFalse(allowed(null))
        assertFalse(allowed(connected = false))
        assertFalse(allowed(owner = false))
        assertFalse(allowed(current = false))
        for (mode in WatchPartyChat.Mode.entries) {
            assertEquals(mode == WatchPartyChat.Mode.ON, allowed(view.copy(mode = mode)))
        }
        for (phase in WatchPartyPhone.Phase.entries) {
            val safe = phase == WatchPartyPhone.Phase.AVAILABLE || phase == WatchPartyPhone.Phase.LINKED
            assertEquals(safe, allowed(view.copy(device = WatchPartyChat.Device.TV), phone = phase))
        }
    }

    @Test fun hidingLastsForOneChatTicketOnlyAndNewMessagesDoNotReopenIt() {
        val view = WatchPartyChat.View(Any(), WatchPartyChat.Device.PHONE, WatchPartyChat.Mode.ON, emptyList())
        val next = view.copy(lines = listOf(WatchPartyChat.Line("Hello", false, 0L)))
        assertTrue(view.sidebarExpanded(null))
        assertFalse(view.sidebarExpanded(view.ticket))
        assertFalse(next.sidebarExpanded(view.ticket))
        assertTrue(next.copy(ticket = Any()).sidebarExpanded(view.ticket))
    }
}
