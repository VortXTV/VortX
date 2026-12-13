package com.vortx.android.party

import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WatchPartyChatTest {
    private val key = SessionValues.key
    private val room = SessionValues.generation
    private val sender = "s".repeat(24)

    @Test fun freshNoncesCanonicalTextAndSeparateAuthenticatedContext() {
        val message = "🍿".repeat(60)
        val first = WatchPartyChatWire.seal(message, key, room, sender, 1)
        val second = WatchPartyChatWire.seal(message, key, room, sender, 1)
        assertNotEquals(first, second)
        assertEquals(268, Base64.getUrlDecoder().decode(first).size)
        assertEquals(message, WatchPartyChatWire.open(first, key, room, sender, 1))
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(first + "=", key, room, sender, 1) }
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(first, key, sender, sender, 1) }
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(first, key, room, room, 1) }
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(first, key, room, sender, 2) }
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(first, ByteArray(32), room, sender, 1) }
        val control = WatchPartyWire.seal(WatchPartyWire.Control("pause", "a", 0), key, room, 1, 1)
        val asChat = WatchPartyWire.encodeUrl(Base64.getDecoder().decode(control))
        assertThrows(Exception::class.java) { WatchPartyChatWire.open(asChat, key, room, sender, 1) }
        val asControl = Base64.getEncoder().encodeToString(Base64.getUrlDecoder().decode(first))
        assertThrows(Exception::class.java) { WatchPartyWire.open(asControl, key, room, 1, 1) }
    }

    @Test fun malformedOversizedAndPrivateTextIsRejectedBeforeEncryption() {
        for (bad in listOf("", "  ", "🍿".repeat(60) + "x", "\uD800", "test\u202evalue", "test\nmessage",
            "https://example.invalid/path", "www.example.invalid", "vortx.tv/watch-party", "example．invalid",
            "person@example.invalid", "paste key=abc", SessionValues.invite, SessionValues.roomId,
            WatchPartyWire.encodeUrl(key), "12345678-1234-1234-1234-123456789abc")) {
            assertThrows(Exception::class.java) { WatchPartyChatWire.seal(bad, key, room, sender, 1) }
        }
    }

    @Test fun chatBackpressureNeverUsesControlOrConsentSlots() {
        val socket = WatchPartyTransport.Socket()
        val chat = """{"kind":"chat.message","sender":"$sender","seq":1,"ciphertext":"text"}"""
        repeat(100) { socket.receive(chat) }
        val ack = """{"kind":"chat.state","enabled":false}"""
        socket.receive(ack)
        repeat(24) { socket.receive("""{"kind":"lease.proof"}""") }
        assertTrue(socket.isActive())
        repeat(8) {
            val text = socket.frames.tryReceive().getOrThrow()
            assertEquals(chat, text)
            socket.consumed(text)
        }
        assertEquals(ack, socket.frames.tryReceive().getOrThrow())
        repeat(24) { assertEquals("lease.proof", JSONObject(socket.frames.tryReceive().getOrThrow()).getString("kind")) }
        assertTrue(socket.frames.tryReceive().isFailure)
        socket.receive(chat)
        assertEquals(chat, socket.frames.tryReceive().getOrThrow())
        socket.close()
    }

    @Test fun expiryErasesOldLinesButDoesNotResetTheSocketReplayLedger() {
        var time = 100L
        var view: WatchPartyChat.View? = null
        val chat = WatchPartyChat(sender, room, key, SessionAuth().owner(), { time },
            { WatchPartyChat.Access(WatchPartyChat.Device.TV, this) }, {}, { view = it })
        chat.update()
        chat.set(checkNotNull(view).ticket, true)
        chat.receive(JSONObject().put("kind", "chat.state").put("enabled", true))
        val peer = "p".repeat(24)
        val relay = JSONObject().put("kind", "chat.message").put("seq", 1).put("sender", peer)
            .put("ciphertext", WatchPartyChatWire.seal("Popcorn?", key, room, peer, 1))
        chat.receive(relay)
        val held = checkNotNull(view).lines.single()
        time += 59_999
        chat.update()
        assertEquals("Popcorn?", held.text)
        time++
        chat.update()
        assertEquals("", held.text)
        chat.receive(relay)
        assertTrue(checkNotNull(view).lines.isEmpty())
    }

    @Test fun optOutWinsOverAnInFlightActivationAndMissingAckRetiresOnlyChat() {
        var time = 100L
        var view: WatchPartyChat.View? = null
        val frames = mutableListOf<JSONObject>()
        val chat = WatchPartyChat(sender, room, key, SessionAuth().owner(), { time },
            { WatchPartyChat.Access(WatchPartyChat.Device.PHONE, this) }, { frames.add(it) }, { view = it })
        chat.update()
        val enable = JSONObject().put("kind", "chat.state").put("enabled", true)
        chat.receive(enable)
        assertEquals(WatchPartyChat.Mode.OFF, checkNotNull(view).mode)
        chat.set(checkNotNull(view).ticket, true)
        chat.set(checkNotNull(view).ticket, false)
        chat.receive(enable)
        assertEquals(WatchPartyChat.Mode.MUTING, checkNotNull(view).mode)
        assertFalse(chat.write(checkNotNull(view).ticket, "Late"))
        assertEquals(listOf(true, false), frames.map { it.getBoolean("enabled") })
        time += 5_000
        chat.update()
        assertNull(view)
        chat.receive(enable)
        assertNull(view)
    }
}
