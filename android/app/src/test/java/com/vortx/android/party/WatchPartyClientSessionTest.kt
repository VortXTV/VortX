package com.vortx.android.party

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.Dispatchers
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Exercises the production session through controlled authority, HTTP, socket, time and player seams. */
@OptIn(ExperimentalCoroutinesApi::class)
class WatchPartyClientSessionTest {
    private class Harness(val test: TestScope) {
        val auth = SessionAuth()
        val transport = SessionTransport()
        val applied = mutableListOf<WatchPartyWire.Control>()
        var duplicatePermitAccepted = false
        var leaderPosition = 12_345L
        var revision = 1L
        var chatDevice: WatchPartyChat.Device? = WatchPartyChat.Device.PHONE
        var profileAccess = Any()
        var clockShift = 0L
        val session = WatchPartyClientSession(
            authAuthority = auth, currentOwner = { auth.owner().copy(sourceRevision = revision) },
            apply = { control, permit, policy ->
                val first = policy.consume(permit, auth.owner(), test.testScheduler.currentTime + 100)
                duplicatePermitAccepted = policy.consume(permit, auth.owner(), test.testScheduler.currentTime + 100)
                if (first) applied += control
                first
            }, now = { test.testScheduler.currentTime + 100 + clockShift }, transport = transport,
            chatAccess = { chatDevice?.let { WatchPartyChat.Access(it, profileAccess) } },
            assertMainThread = {}, currentLeaderControl = {
                WatchPartyWire.Control("play", auth.owner().titleToken, leaderPosition)
            },
        )
        fun pump() = test.runCurrent()
        fun link() = WatchPartyInvite.make(SessionValues.roomId, SessionValues.invite, SessionValues.key)
            .let { try { it.link() } finally { it.erase() } }
        fun connect(leader: Boolean, chatId: String? = null, invitation: String? = null): SessionSocket {
            if (leader) session.create() else {
                val draft = session.InviteDraft()
                check(draft.confirm(requireNotNull(draft.preview(invitation ?: link()))))
            }
            pump()
            transport.requests.last().result.complete(if (leader) SessionValues.created() else SessionValues.joined())
            pump()
            transport.requests.last().result.complete(SessionValues.ticket())
            pump()
            val socket = transport.sockets.last(); socket.open(); pump()
            socket.frame(SessionValues.connected(leader).also { if (chatId != null) it.put("chatId", chatId) }); pump()
            val challenge = socket.sent.last { it.optString("kind") == "lease.challenge" }
            socket.frame(SessionValues.proof(challenge.getString("nonce"), 0)); pump()
            assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTED, session.state.value.phase)
            // Backend broadcasts member-ready after the guest's first valid proof.
            if (!leader) { socket.frame(SessionValues.event("member-ready", 1)); pump() }
            return socket
        }
        fun close() { session.close(); pump() }
        fun chat() = checkNotNull(session.chat.value)
        fun enable(socket: SessionSocket) {
            session.setChat(chat().ticket, true)
            assertEquals("chat.set", socket.sent.last().getString("kind"))
            assertEquals(true, socket.sent.last().get("enabled"))
            socket.frame(JSONObject().put("kind", "chat.state").put("enabled", true)); pump()
            assertEquals(WatchPartyChat.Mode.ON, chat().mode)
        }
    }

    private fun runCase(body: TestScope.(Harness) -> Unit) = runTest {
        Dispatchers.setMain(UnconfinedTestDispatcher(testScheduler))
        val h = Harness(this)
        try { body(h) } finally { h.close(); Dispatchers.resetMain() }
    }

    private val self = "s".repeat(24)
    private val peer = "p".repeat(24)
    private fun message(seq: Long, body: String = "Hello") = JSONObject().put("kind", "chat.message")
        .put("sender", peer).put("seq", seq).put("ciphertext", WatchPartyChatWire.seal(
            body, SessionValues.key, SessionValues.generation, peer, seq))

    @Test fun phoneUsingTvLeadersRealInviteCanSendWhileTvRetainsPlaybackControl() = runCase { tv ->
        tv.chatDevice = WatchPartyChat.Device.TV
        val host = tv.connect(true, peer)
        val phone = Harness(this)
        try {
            phone.auth.rotate("guest")
            val guest = phone.connect(false, self, checkNotNull(tv.session.shareLink()))
            phone.enable(guest)
            tv.enable(host)
            assertTrue(phone.session.sendChat(phone.chat().ticket, "Popcorn?"))
            val envelope = JSONObject(guest.sent.last().toString()).put("kind", "chat.message").put("sender", self)
            host.frame(envelope)
            guest.frame(envelope)
            tv.pump()
            assertEquals("Popcorn?", tv.chat().lines.single().text)
            assertFalse(tv.chat().lines.single().mine)
            assertTrue(phone.chat().lines.single().mine)
            assertFalse(tv.session.sendChat(tv.chat().ticket, "Read only"))
            tv.session.publish("pause", 500)
            tv.pump()
            assertEquals("reserve", host.sent.last().getString("kind"))
            assertTrue(phone.applied.isEmpty() && tv.applied.isEmpty())
        } finally { phone.close() }
    }

    @Test fun legacyMalformedAndRestrictedOffersDoNotChangeMembershipOrControls() = runCase { h ->
        for (offer in listOf(null, "x".repeat(23), "!".repeat(24), self)) {
            if (offer == self) h.chatDevice = null
            val socket = h.connect(false, offer)
            socket.frame(JSONObject().put("kind", "chat.state").put("enabled", true))
            socket.frame(message(1)); h.pump()
            assertNull(h.session.chat.value)
            assertFalse(socket.sent.any { it.getString("kind").startsWith("chat.") })
            val control = WatchPartyWire.seal(WatchPartyWire.Control("pause", h.auth.owner().titleToken, 3),
                SessionValues.key, SessionValues.generation, 1, 2)
            socket.frame(SessionValues.event("sealed", 2, control)); h.pump()
            assertFalse(socket.closed)
            h.session.ownerChanged()
        }
        assertEquals(4, h.applied.size)
    }

    @Test fun phoneOptInRequiresEchoAndOwnMessagesAppearOnlyOnAuthenticatedRelay() = runCase { h ->
        val socket = h.connect(false, self)
        val off = h.chat()
        assertEquals(WatchPartyChat.Mode.OFF, off.mode)
        assertFalse(h.session.sendChat(off.ticket, "Too soon"))
        socket.frame(message(1)); h.pump()
        h.session.setChat(off.ticket, true)
        assertFalse(h.session.sendChat(h.chat().ticket, "Too soon"))
        socket.frame(JSONObject().put("kind", "chat.state").put("enabled", "true")); h.pump()
        assertTrue(h.chat().lines.isEmpty())
        socket.frame(JSONObject().put("kind", "chat.state").put("enabled", true)); h.pump()
        val on = h.chat()
        assertFalse(h.session.sendChat(off.ticket, "Wrong consent"))
        assertFalse(h.session.sendChat(on.ticket, h.link()))
        assertFalse(h.session.sendChat(on.ticket, h.auth.profile))
        assertTrue(h.session.sendChat(on.ticket, "Look there!"))
        assertFalse(h.session.sendChat(on.ticket, "Burst"))
        val frame = socket.sent.last()
        assertEquals(setOf("kind", "seq", "ciphertext"), frame.keys().asSequence().toSet())
        assertEquals("chat.send", frame.getString("kind"))
        assertFalse(frame.toString().contains("Look there!"))
        assertEquals(1L, frame.getLong("seq"))
        assertTrue(h.chat().lines.isEmpty())
        val echo = JSONObject(frame.toString()).put("kind", "chat.message").put("sender", self)
        socket.frame(echo); socket.frame(echo); h.pump()
        assertEquals("Look there!", h.chat().lines.single().text)
        assertTrue(h.chat().lines.single().mine)
        assertFalse(h.chat().toString().contains("Look there!"))
        h.session.setChat(on.ticket, false)
        assertTrue(h.chat().lines.isEmpty())
        assertEquals(false, socket.sent.last().get("enabled"))
        socket.frame(message(1)); socket.frame(JSONObject().put("kind", "chat.state").put("enabled", false)); h.pump()
        h.enable(socket)
        socket.frame(echo); h.pump()
        assertTrue(h.chat().lines.isEmpty())
        advanceTimeBy(2_001)
        assertFalse(h.session.sendChat(on.ticket, "Expired editor"))
        assertTrue(h.session.sendChat(h.chat().ticket, "Still watching"))
        assertEquals(2L, socket.sent.last().getLong("seq"))
        assertTrue(h.applied.isEmpty())
    }

    @Test fun tvOnlyReadsOptedInAuthenticatedTextAndPlaybackSequenceIsIndependent() = runCase { h ->
        h.chatDevice = WatchPartyChat.Device.TV
        val socket = h.connect(false, self)
        h.enable(socket)
        assertFalse(h.session.sendChat(h.chat().ticket, "No TV input"))
        for (bad in listOf(message(2).put("sender", self), message(2).put("seq", "2"),
            message(2).put("seq", 3), message(2).put("ciphertext", "x".repeat(1025)),
            message(2).put("serverSequence", 2), message(2).put("sender", "bad"),
            JSONObject().put("kind", "chat.message"))) socket.frame(bad)
        socket.frame(message(2)); socket.frame(message(1)); socket.frame(message(2)); h.pump()
        assertEquals("Hello", h.chat().lines.single().text)
        assertFalse(h.chat().lines.single().mine)
        val sealed = WatchPartyWire.seal(WatchPartyWire.Control("seek", h.auth.owner().titleToken, 5_678),
            SessionValues.key, SessionValues.generation, 1, 2)
        socket.frame(SessionValues.event("sealed", 2, sealed)); h.pump()
        assertEquals(5_678L, h.applied.single().positionMs)
        for (seq in 3L..15L) socket.frame(message(seq, "Note $seq"))
        h.pump()
        assertEquals(8, h.chat().lines.size)
        assertEquals("Note 15", h.chat().lines.last().text)
        h.chatDevice = null
        advanceTimeBy(251); h.pump()
        assertNull(h.session.chat.value)
        assertEquals(false, socket.sent.last().get("enabled"))
        assertFalse(socket.closed)
    }

    @Test fun pauseOptOutOwnerAndLeaseLossDiscardDraftAuthorityAndHistory() = runCase { h ->
        val socket = h.connect(false, self)
        h.enable(socket)
        val ticket = h.chat().ticket
        socket.frame(message(1)); h.pump()
        h.session.pauseChat()
        assertNull(h.session.chat.value)
        assertFalse(h.session.sendChat(ticket, "Too late"))
        socket.frame(JSONObject().put("kind", "chat.state").put("enabled", false)); h.pump()
        h.enable(socket)
        assertTrue(h.chat().lines.isEmpty())
        h.auth.rotate("other"); h.auth.rotate("profile-a")
        assertFalse(h.session.sendChat(h.chat().ticket, "Former owner"))
        assertNull(h.session.chat.value)
        advanceTimeBy(251); h.pump()
        val fresh = h.connect(false, "z".repeat(24))
        h.enable(fresh)
        assertFalse(h.session.sendChat(ticket, "Old socket"))
        val current = h.chat().ticket
        h.clockShift = 20_000
        assertFalse(h.session.sendChat(current, "At deadline"))
        assertNull(h.session.chat.value)
        assertFalse(fresh.sent.any { it.getString("kind") == "chat.send" })
    }

    @Test fun temporaryKidsOrPickerTransitionCannotReviveConsentForTheSameAdult() = runCase { h ->
        val socket = h.connect(false, self)
        h.enable(socket)
        socket.frame(message(1)); h.pump()
        val old = h.chat()
        assertTrue(h.session.chatVisible(old))
        h.profileAccess = Any()
        assertFalse(h.session.chatVisible(old))
        assertFalse(h.session.sendChat(old.ticket, "Stale"))
        assertEquals("", old.lines.single().text)
        assertEquals(WatchPartyChat.Mode.MUTING, h.chat().mode)
        assertEquals(false, socket.sent.last().get("enabled"))
        socket.frame(JSONObject().put("kind", "chat.state").put("enabled", false)); h.pump()
        assertEquals(WatchPartyChat.Mode.OFF, h.chat().mode)
        assertFalse(socket.closed)
    }

    @Test fun previewAndDeclineAreLocalAndOnlyTheLastReviewedLinkCanJoinOnce() = runCase { h ->
        val declined = h.session.InviteDraft()
        val first = requireNotNull(declined.preview(h.link()))
        declined.close()
        assertFalse(declined.confirm(first))
        val draft = h.session.InviteDraft()
        val old = requireNotNull(draft.preview(h.link()))
        assertNull(draft.preview(h.link() + "&extra=1"))
        assertFalse(draft.confirm(old))
        val earlier = requireNotNull(draft.preview(h.link()))
        val replacement = "Z".repeat(24)
        val review = requireNotNull(draft.preview(h.link().replace(SessionValues.roomId, replacement)))
        assertFalse(draft.confirm(earlier))
        h.pump()
        assertEquals(WatchPartyClientSession.UiState.Phase.IDLE, h.session.state.value.phase)
        assertTrue(h.transport.requests.isEmpty() && h.transport.sockets.isEmpty() && h.applied.isEmpty())
        assertTrue(draft.confirm(review))
        assertFalse(draft.confirm(review))
        h.pump()
        val request = h.transport.requests.single()
        assertEquals("/$replacement/join", request.path)
        assertEquals(1, request.body.length())
        assertEquals(SessionValues.invite, request.body.getString("inviteCode"))
    }

    @Test fun reviewCannotMoveToAnotherViewerPlayerOperationOrExpiredWindow() = runCase { h ->
        val pasted = h.session.InviteDraft()
        h.auth.rotate("another")
        assertNull(pasted.preview(h.link()))
        val viewer = h.session.InviteDraft()
        val review = requireNotNull(viewer.preview(h.link()))
        h.auth.rotate("original")
        h.auth.rotate("another")
        assertFalse(viewer.confirm(review))
        val player = h.session.InviteDraft()
        val title = requireNotNull(player.preview(h.link()))
        h.revision++
        assertFalse(player.confirm(title))
        val old = h.session.InviteDraft()
        val previous = requireNotNull(old.preview(h.link()))
        h.session.ownerChanged()
        assertFalse(old.confirm(previous))
        val held = h.session.InviteDraft()
        val late = requireNotNull(held.preview(h.link()))
        advanceTimeBy(120_000)
        assertFalse(held.confirm(late))
        h.pump()
        assertTrue(h.transport.requests.isEmpty() && h.transport.sockets.isEmpty())
    }

    @Test fun outstandingPreviewCannotReplaceAStartedParty() = runCase { h ->
        val draft = h.session.InviteDraft()
        val review = requireNotNull(draft.preview(h.link()))
        h.session.create()
        assertFalse(draft.confirm(review))
        h.pump()
        assertEquals("", h.transport.requests.single().path)
        assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTING, h.session.state.value.phase)
    }

    @Test fun guestReceivesAuthenticatedInitialStateAndCannotApplyTwice() = runCase { h ->
        val socket = h.connect(false)
        val encrypted = WatchPartyWire.seal(WatchPartyWire.Control("pause", h.auth.owner().titleToken, 12_345),
            SessionValues.key, SessionValues.generation, 1, 2)
        socket.frame(SessionValues.event("sealed", 2, encrypted)); h.pump()
        assertEquals(1, h.applied.size)
        assertEquals(12_345L, h.applied.single().positionMs)
        assertFalse(h.duplicatePermitAccepted)
        assertFalse(socket.sent.any { it.optString("kind") == "publish" })
        socket.frame(SessionValues.event("sealed", 2, encrypted)); h.pump()
        assertEquals(1, h.applied.size); assertTrue(socket.closed)
    }

    @Test fun secondLeaseDuringSuspendedRenewRequiresAnotherHttpRefresh() = runCase { h ->
        val socket = h.connect(false)
        socket.frame(SessionValues.event("lease-renewed", 2)); h.pump()
        advanceTimeBy(5_000); h.pump()
        val first = h.transport.requests.last(); assertTrue(first.path.endsWith("/renew"))
        socket.frame(SessionValues.event("lease-renewed", 3)); h.pump()
        first.result.complete(JSONObject()); h.pump()
        val challenge = socket.sent.last { it.optString("kind") == "lease.challenge" }
        socket.frame(SessionValues.proof(challenge.getString("nonce"), 3)); h.pump()
        val second = h.transport.requests.last()
        assertNotSame(first, second); assertTrue(second.path.endsWith("/renew"))
        assertFalse(second.result.isCompleted)
    }

    @Test fun memberReadyWinningOldGrantUsesNewReservationAndCurrentState() = runCase { h ->
        val socket = h.connect(true)
        h.session.publish("seek", 1_000); h.pump()
        assertEquals("reserve", socket.sent.last().getString("kind"))
        h.leaderPosition = 9_876
        socket.frame(SessionValues.event("member-ready", 1)); h.pump()
        socket.frame(JSONObject().put("kind", "reservation").put("reservationId", "Q".repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", 1)); h.pump()
        assertEquals(2, socket.sent.count { it.optString("kind") == "reserve" })
        assertFalse(socket.sent.any { it.optString("kind") == "publish" })
        socket.frame(JSONObject().put("kind", "reservation").put("reservationId", "V".repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", 2)); h.pump()
        val publish = socket.sent.last(); assertEquals("publish", publish.getString("kind"))
        val invite = WatchPartyInvite.parse(h.session.shareLink())!!
        val key = invite.copyKey()
        try { assertEquals(9_876L, WatchPartyWire.open(publish.getString("ciphertext"), key, SessionValues.generation, 1, 2).positionMs) }
        finally { key.fill(0); invite.erase() }
    }

    @Test fun readySupersedingSentPublishWaitsForItsStaleErrorBeforeRetry() = runCase { h ->
        val socket = h.connect(true)
        h.session.publish("seek", 1_000); h.pump()
        socket.frame(JSONObject().put("kind", "reservation").put("reservationId", "Q".repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", 1)); h.pump()
        val first = socket.sent.last(); assertEquals("publish", first.getString("kind"))
        h.leaderPosition = 8_765
        socket.frame(SessionValues.event("member-ready", 1)); h.pump()
        assertEquals(1, socket.sent.count { it.optString("kind") == "reserve" })
        socket.frame(JSONObject().put("kind", "error").put("code", "stale-reservation")); h.pump()
        assertEquals(2, socket.sent.count { it.optString("kind") == "reserve" })
        socket.frame(JSONObject().put("kind", "reservation").put("reservationId", "V".repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", 2)); h.pump()
        val second = socket.sent.last(); assertEquals("publish", second.getString("kind"))
        assertNotEquals(first.getString("ciphertext"), second.getString("ciphertext"))
        val invite = WatchPartyInvite.parse(h.session.shareLink())!!; val key = invite.copyKey()
        try { assertEquals(8_765L, WatchPartyWire.open(second.getString("ciphertext"), key, SessionValues.generation, 1, 2).positionMs) }
        finally { key.fill(0); invite.erase() }
    }

    @Test fun ordinaryJoinSupersedesBothUnsentGrantAndSentPublication() = runCase { first ->
        fun grant(sequence: Int, id: String) = JSONObject().put("kind", "reservation").put("reservationId", id.repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", sequence)
        val socket = first.connect(true)
        first.session.publish("seek", 1_000); first.pump()
        first.leaderPosition = 7_000
        socket.frame(SessionValues.event("member-joined", 1)); first.pump()
        socket.frame(grant(1, "Q")); first.pump()
        assertEquals(2, socket.sent.count { it.optString("kind") == "reserve" })
        assertFalse(socket.sent.any { it.optString("kind") == "publish" })
        socket.frame(grant(2, "V")); first.pump()
        val refreshed = socket.sent.last(); assertEquals("publish", refreshed.getString("kind"))
        val firstInvite = WatchPartyInvite.parse(first.session.shareLink())!!; val firstKey = firstInvite.copyKey()
        try { assertEquals(7_000L, WatchPartyWire.open(refreshed.getString("ciphertext"), firstKey, SessionValues.generation, 1, 2).positionMs) }
        finally { firstKey.fill(0); firstInvite.erase() }

        val second = Harness(this)
        try {
            val other = second.connect(true)
            second.session.publish("seek", 2_000); second.pump()
            other.frame(grant(1, "Q")); second.pump()
            val stale = other.sent.last(); assertEquals("publish", stale.getString("kind"))
            second.leaderPosition = 6_000
            other.frame(SessionValues.event("member-joined", 1)); second.pump()
            assertEquals(1, other.sent.count { it.optString("kind") == "reserve" })
            other.frame(JSONObject().put("kind", "error").put("code", "stale-reservation")); second.pump()
            assertEquals(2, other.sent.count { it.optString("kind") == "reserve" })
            other.frame(grant(2, "V")); second.pump()
            val fresh = other.sent.last(); assertEquals("publish", fresh.getString("kind"))
            assertNotEquals(stale.getString("ciphertext"), fresh.getString("ciphertext"))
            val invite = WatchPartyInvite.parse(second.session.shareLink())!!; val key = invite.copyKey()
            try { assertEquals(6_000L, WatchPartyWire.open(fresh.getString("ciphertext"), key, SessionValues.generation, 1, 2).positionMs) }
            finally { key.fill(0); invite.erase() }
        } finally { second.close() }
    }

    @Test fun profileAtoBtoACannotReviveOldRoomOrLateSocket() = runCase { h ->
        val old = h.connect(false)
        h.auth.rotate("profile-b"); h.auth.rotate("profile-a")
        advanceTimeBy(251); h.pump()
        assertTrue(old.closed)
        assertEquals(WatchPartyClientSession.UiState.Phase.CLOSED, h.session.state.value.phase)
        val replacement = h.connect(false)
        assertNotSame(old, replacement)
        assertFalse(old.isActive())
        assertFalse(old.tryFrame(SessionValues.event("member-left", 1)))
        h.pump()
        assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTED, h.session.state.value.phase)
        assertTrue(h.applied.isEmpty())
    }

    @Test fun timedOutReservationCannotPublishOrReviveOnFreshSocket() = runCase { h ->
        val old = h.connect(true)
        h.session.publish("seek", 2_000); h.pump()
        assertEquals("reserve", old.sent.last().getString("kind"))
        advanceTimeBy(5_001); h.pump()
        assertTrue(old.closed)
        assertFalse(old.sent.any { it.optString("kind") == "publish" })
        val replacement = h.connect(true)
        assertNotSame(old, replacement)
        assertFalse(replacement.sent.any { it.optString("kind") == "publish" })
    }

    @Test fun cancelledOldHttpCompletionCannotStartOrOverwriteReplacement() = runCase { h ->
        h.session.create(); h.pump()
        val old = h.transport.requests.last()
        h.session.ownerChanged(); h.session.create(); h.pump()
        val replacement = h.transport.requests.last(); assertNotSame(old, replacement)
        old.result.complete(SessionValues.created()); h.pump()
        assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTING, h.session.state.value.phase)
        assertTrue(h.transport.sockets.isEmpty())
        replacement.result.complete(SessionValues.created()); h.pump()
        assertTrue(h.transport.requests.last().path.endsWith("/ticket"))
    }
}
