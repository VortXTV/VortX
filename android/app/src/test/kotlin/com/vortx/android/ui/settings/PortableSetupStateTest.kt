package com.vortx.android.ui.settings

import org.junit.Assert.*
import org.junit.Test

class PortableSetupStateTest {
    @Test fun failedOrRestrictedTransfersDoNotClaimSuccessAndRetiredVisitsCannotUndo() {
        val stock = ViewerLayout()
        val next = stock.copy(simple = true)
        var raw: String? = null
        var writes = 0
        var failure = 1
        val session = ViewerLayoutSession({ true }, { raw }) {
            writes++
            when (failure) {
                1 -> throw IllegalStateException("unavailable")
                2 -> Unit
                else -> raw = it
            }
        }
        val restricted = ViewerLayoutState(session)
        assertFalse(restricted.saveSetup(stock, next))
        assertEquals(0, writes)
        val viewer = ViewerLayoutState(session, true)
        assertFalse(viewer.saveSetup(stock, next))
        failure = 2
        assertFalse(viewer.saveSetup(stock, next))
        assertNull(raw)
        failure = 0
        assertTrue(viewer.saveSetup(stock, next))
        session.retire()
        assertFalse(viewer.saveSetup(next, stock))
        assertEquals(next.encode(), raw)
    }
}
