package com.vortx.android.party

import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WatchPartyChatTest {
    private val key = SessionValues.key
    private val room = SessionValues.generation
    private val sender = "s".repeat(24)

    @Test fun nicknamesUseNormalizedUnicodeScalarsAndRejectRolesAndPrivateLabels() {
        assertEquals("Éve 7", WatchPartyNickname.canonical("  Ｅ\u0301ve ７\u00a0"))
        assertEquals("मित्र_١-2", WatchPartyNickname.canonical("मित्र_١-2"))
        assertEquals("𐐀".repeat(12), WatchPartyNickname.canonical("𐐀".repeat(12)))
        assertEquals("a".repeat(20), WatchPartyNickname.canonical("a".repeat(20)))
        for (invalid in listOf("", " ", "\uD800", "𐐀".repeat(13), "a".repeat(21), "Alex!", "_Alex",
            "\u0300Alex", "A\tB", "A·B", "S\u200Bam", "Hi\u202eSue", "Josh】 Hey", "❤", "【Sam】",
            "1234567", "abc١٢٣٤٥٦٧", "1２٣٤۵۶7", "you", "ＨＯＳＴ", "Guest", "MEMBER", "Party member",
            "System", "Admin", "Moderator", "VortX")) assertNull(WatchPartyNickname.canonical(invalid))
    }

    @Test fun onlyCanonicalNamedTextGetsALabelAndLegacyMessagesRemainLiteral() {
        val body = "  Hello  "
        assertEquals(body, WatchPartyNickname.message(null, body))
        assertEquals("【Sam】   Hello  ", WatchPartyNickname.message("Sam", body))
        assertEquals("You · \u2068Sam\u2069 — \u2068  Hello  \u2069",
            WatchPartyNickname.label("【Sam】   Hello  ", true))
        assertEquals("Member · \u2068ريم\u2069 — \u2068Hi\u2069", WatchPartyNickname.label("【ريم】 Hi", false))
        for (legacy in listOf(body, "Hi", "【Admin】 Hi", "【Sam】Hi", "【Sam】 ", "【Sａm】 Hi", "【 Sam】 Hi",
            "【Sam】\u00a0Hi", "【】 Hi", "【Sam】  ")) {
            assertEquals("Member · $legacy", WatchPartyNickname.label(legacy, false))
        }
        assertNull(WatchPartyNickname.message("Sam", "  "))
        assertNull(WatchPartyNickname.message("Sam", ""))
        assertNull(WatchPartyNickname.message("Host", "Hi"))
        val fits = "🍿".repeat(57) + "ok"
        val text = checkNotNull(WatchPartyNickname.message("Sam", fits))
        assertEquals(240, text.toByteArray().size)
        val sealed = WatchPartyChatWire.seal(text, key, room, sender, 1)
        assertEquals("【Sam】 $fits", WatchPartyChatWire.open(sealed, key, room, sender, 1))
        assertNull(WatchPartyNickname.message("Sam", fits + "x"))
        assertTrue(WatchPartyNickname.tooLong("Sam", fits + "x"))
        assertFalse(WatchPartyNickname.tooLong(null, fits + "x"))
    }

    @Test fun rememberedNicknameIsLocalSealedBoundToViewerAndActuallyDeleted() {
        val directory = java.nio.file.Files.createTempDirectory("party-name-test").toFile()
        try {
            val viewer = SessionAuth().owner()
            fun store(owner: WatchPartyOwnerStamp) = WatchPartyNicknameStore(owner, { directory }) {
                javax.crypto.spec.SecretKeySpec(key, "AES")
            }
            val first = store(viewer)
            val other = store(viewer.copy(profileId = "profile-b"))
            val different = store(viewer.copy(accountId = "other-account"))
            assertNull(first.read())
            assertNull(first.allowed("PROFILE-A"))
            assertNull(store(viewer.copy(accountId = "short-id")).allowed("short-ID"))
            assertThrows(IllegalArgumentException::class.java) { first.write("PROFILE-A") }
            first.write("Avery")
            val one = directory.listFiles()!!.single()
            assertFalse(one.name.contains(viewer.profileId) || one.name.contains(viewer.accountId))
            assertFalse(one.readBytes().toString(Charsets.ISO_8859_1).contains("Avery"))
            assertNull(other.read())
            assertNull(different.read())
            assertEquals("Avery", store(viewer.copy(ownerEpoch = 12L, titleToken = "other")).read())
            first.write("New name")
            assertEquals("New name", first.read())
            other.write("Kim")
            val two = directory.listFiles()!!.single { it != one }
            two.writeBytes(one.readBytes())
            assertThrows(Exception::class.java) { other.read() }
            first.write(null)
            assertFalse(one.exists())
            assertNull(first.read())
            assertTrue(two.exists())
            other.write(null)
            assertTrue(directory.listFiles()!!.isEmpty())
        } finally { directory.deleteRecursively() }
    }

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
