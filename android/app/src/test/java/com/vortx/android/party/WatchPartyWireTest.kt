package com.vortx.android.party

import org.junit.Assert.*
import org.junit.Test

class WatchPartyWireTest {
    private val room = "r".repeat(32)
    @Test fun encryptedRoundTripIsBoundToRoomTermAndReservedSequence() {
        val key = WatchPartyWire.roomKey()
        val control = WatchPartyWire.Control("seek", requireNotNull(WatchPartyWire.titleToken("tt12345:3:23")), 123_456)
        val sealed = WatchPartyWire.seal(control, key, room, 1, 7)
        assertEquals(control, WatchPartyWire.open(sealed, key, room, 1, 7))
        assertThrows(Exception::class.java) { WatchPartyWire.open(sealed, key, "x".repeat(32), 1, 7) }
        assertThrows(Exception::class.java) { WatchPartyWire.open(sealed, key, room, 2, 7) }
        assertThrows(Exception::class.java) { WatchPartyWire.open(sealed, key, room, 1, 8) }
        assertThrows(Exception::class.java) { WatchPartyWire.open(sealed, ByteArray(32), room, 1, 7) }
        assertFalse(sealed.contains("tt12345"))
    }
    @Test fun explicitFragmentInviteRoundTripsWithoutQueryCredential() {
        val invite = WatchPartyInvite.make(room, "i".repeat(32), ByteArray(32) { it.toByte() })
        val url = invite.link()
        assertTrue(url.startsWith("https://party.vortx.tv/invite#"))
        val old = url.replace("party.vortx.tv/invite", "vortx.tv/watch-party")
        assertEquals(url, WatchPartyInvite.parse(old)?.link())
        assertNull(WatchPartyInvite.parse(url.replace("/invite", "/watch-party")))
        assertNull(WatchPartyInvite.parse(old.replace("/watch-party", "/invite")))
        assertNull(WatchPartyInvite.parse(url.replace("party.vortx.tv", "party.vortx.tv:443")))
        assertNull(WatchPartyInvite.parse(url.replace("party.vortx.tv", "name@party.vortx.tv")))
        assertFalse(url.substringBefore('#').contains('?'))
        assertNull(WatchPartyInvite.parse(url.replace("https://party.vortx.tv/invite", "vortx://watch-party")))
        assertNull(WatchPartyInvite.parse(url.replace("https://", "http://")))
        assertNull(WatchPartyInvite.parse(url.replace("vortx.tv", "untrusted.example")))
        val parsed = requireNotNull(WatchPartyInvite.parse(url))
        assertEquals(room, parsed.roomId)
        assertArrayEquals(invite.copyKey(), parsed.copyKey())
        assertEquals("WatchPartyInvite(redacted)", parsed.toString())
    }
    @Test fun inviteRejectsDuplicateReorderedEncodedOrExternalFields() {
        val link = WatchPartyInvite.make(room, "i".repeat(32), ByteArray(32)).link()
        for (bad in listOf(link.replace("https:", "vortx:"), link.replace("#", "?"),
            "$link&key=other", link.replace("v=1&room=", "room="),
            link.replace("room=$room", "room=%72${room.drop(1)}"),
            link.replace("/invite#", "/invite/path#"),
            link.replace("/invite#", "/invite?x=1#"))) assertNull(bad, WatchPartyInvite.parse(bad))
    }
    @Test fun previewRejectsAnEmptyPortOversizePasteOrNoncanonicalKey() {
        val link = WatchPartyInvite.make(room, "i".repeat(32), ByteArray(32)).link()
        assertNull(WatchPartyInvite.parse(link.replace("vortx.tv/", "vortx.tv:/")))
        assertNull(WatchPartyInvite.parse(link + "x".repeat(1025)))
        assertNull(WatchPartyInvite.parse(link.dropLast(1) + "B"))
    }
    @Test fun previewUsesOnlyLocalDisplayMetadataWithAnExplicitUnknownFallback() {
        assertEquals("A show · S2 E3", partyPlaybackLabel("A show", 2, 3))
        assertEquals("A film", partyPlaybackLabel("A film", null, null))
        assertEquals("Current video · S0 E1", partyPlaybackLabel(null, 0, 1))
        for (unsafe in listOf("https://media.invalid/movie", "Title\nHost", "Title\u202E", "x".repeat(200))) {
            assertEquals("Current video", partyPlaybackLabel(unsafe, -1, 2))
        }
    }
    @Test fun pausedGuestsUseTighterPositionAlignmentAndASeekAlwaysApplies() {
        val paused = WatchPartyWire.Control("pause", "title", 1234)
        assertFalse(paused.needsSeek(1_233, 1_234))
        assertTrue(paused.needsSeek(800, 1_234))
        assertFalse(paused.copy(action = "play").needsSeek(800, 1_234))
        assertTrue(paused.copy(action = "play").needsSeek(8_000, 1_234))
        assertTrue(paused.copy(action = "seek").needsSeek(1_234, 1_234))
    }

    @Test fun exactVideoIdAndEpisodeAreNeverCollapsedOrTruncated() {
        assertNotEquals(WatchPartyWire.titleToken("tt123:3:22"), WatchPartyWire.titleToken("tt123:3:23"))
        assertNotEquals(WatchPartyWire.titleToken("tt123"), WatchPartyWire.titleToken("TT123"))
        assertNull(WatchPartyWire.titleToken(""))
        assertNull(WatchPartyWire.titleToken("x".repeat(513)))
        assertNull(WatchPartyWire.titleToken("\uD800"))
        assertEquals(43, requireNotNull(WatchPartyWire.titleToken("tt123:3:23")).length)
    }
}
