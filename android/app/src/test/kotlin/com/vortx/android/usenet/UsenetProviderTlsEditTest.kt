package com.vortx.android.usenet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UsenetProviderTlsEditTest {
    private val old = UsenetProviderServer("one", "Primary", "one.example", 119, "viewer", "fixture", 4, false)
    private val secure = old.copy(id = "two", host = "two.example", port = 563, useSSL = true)

    private fun UsenetProviderServer.edit(host: String = this.host, port: Int = this.port,
                                          user: String = "", password: String = "") =
        editedForTls(name, host, port, user, password, maxConnections)

    @Test fun explicitTlsUpgradeRetainsOnlyTheSameServerAndLogin() {
        val repaired = old.edit(port = 563)
        assertEquals(old.copy(port = 563, useSSL = true), repaired)
        assertTrue(repaired.isValid)
        assertEquals(repaired, old.edit(port = 563, user = "viewer"))
        assertEquals(secure, secure.edit())
        assertEquals(old.copy(useSSL = true), old.edit())
        assertFalse(old.useSSL)
        assertEquals(119, old.port)
        assertFalse(old.copy(enabled = false).edit(port = 563).enabled)
    }

    @Test fun changingEndpointOrLoginRequiresFreshCredentials() {
        for (edited in listOf(old.edit(host = "another.example", port = 563), old.edit(user = "Viewer", port = 563),
            old.edit(port = 443), old.copy(port = 443).edit(port = 563), old.copy(useSSL = true).edit(port = 563),
            secure.edit(port = 119), secure.edit(host = "another.example", user = "viewer"), secure.edit(user = "other"))) {
            assertTrue(edited.password.isEmpty())
            assertFalse(edited.isValid)
        }
        assertTrue(old.edit(host = "another.example", password = "replacement").username.isEmpty())
        assertTrue(old.edit(host = "another.example", user = "other", password = "replacement").isValid)
        assertTrue(secure.edit(user = "other", password = "replacement").isValid)
        val newEntry = null.editedForTls("New", "one.example", 119, "", "", 4)
        assertTrue(newEntry.useSSL)
        assertFalse(newEntry.isValid)
    }

    @Test fun noNewCleartextEntriesOrReactivationEvenWhenOtherServersChange() {
        fun accepted(previous: List<UsenetProviderServer>, vararg next: UsenetProviderServer) =
            UsenetProviderServerList(servers = next.toList()).canSaveOver(previous)
        val off = old.copy(enabled = false)
        val previous = listOf(old, secure)
        assertFalse(accepted(emptyList(), old))
        assertFalse(accepted(emptyList(), off))
        assertFalse(accepted(listOf(off), old))
        assertFalse(accepted(previous, old.copy(name = "Changed"), secure))
        assertFalse(accepted(previous, old.copy(username = "other"), secure))
        assertFalse(accepted(previous, old.copy(id = "new"), secure))
        assertFalse(accepted(previous, old, secure.copy(useSSL = false)))
        assertTrue(accepted(previous, off, secure))
        assertTrue(accepted(previous, old, secure.copy(name = "Changed")))
        assertTrue(accepted(previous, secure, old))
        assertTrue(accepted(previous, old.edit(port = 563), secure))
        assertTrue(accepted(previous, secure))
        assertTrue(accepted(previous))
        assertFalse(accepted(previous, old, secure, secure))
        assertFalse(accepted(previous, old, secure.copy(host = "not/a/host")))
        assertFalse(UsenetProviderServerList(99, listOf(old)).canSaveOver(previous))
        val overflow = List(UsenetProviderServerList.MAX_SERVERS + 1) { secure.copy(id = it.toString()) }
        assertFalse(UsenetProviderServerList(servers = overflow).canSaveOver(previous))
    }
}
