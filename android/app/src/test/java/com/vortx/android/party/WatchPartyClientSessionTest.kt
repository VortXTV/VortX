package com.vortx.android.party

import com.vortx.android.party.WatchPartyClientSession.EndNotice
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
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
        var leaderAction = "play"
        var localTitle = "T".repeat(43)
        var revision = 1L
        var phoneOffer: Any? = null
        val phoneCommands = mutableListOf<String>()
        var chatDevice: WatchPartyChat.Device? = WatchPartyChat.Device.PHONE
        var profileAccess = Any()
        var clockShift = 0L
        val hosts = WatchPartyHostStore(test.backgroundScope,
            wallTime = { SessionValues.epoch + test.testScheduler.currentTime + clockShift })
        val session = WatchPartyClientSession(
            authAuthority = auth, currentOwner = { auth.owner().copy(sourceRevision = revision, titleToken = localTitle) },
            hosts = hosts, wallTime = { SessionValues.epoch + test.testScheduler.currentTime + clockShift },
            apply = { control, permit, policy ->
                val first = policy.consume(permit, auth.owner(), test.testScheduler.currentTime + 100)
                duplicatePermitAccepted = policy.consume(permit, auth.owner(), test.testScheduler.currentTime + 100)
                if (first) applied += control
                first
            }, now = { test.testScheduler.currentTime + 100 + clockShift }, transport = transport,
            chatAccess = { chatDevice?.let { WatchPartyChat.Access(it, profileAccess) } },
            phoneControl = { owner, action ->
                check(owner == auth.owner().copy(sourceRevision = revision, titleToken = localTitle))
                phoneCommands += action
                true
            },
            assertMainThread = {}, currentLeaderControl = {
                WatchPartyWire.Control(leaderAction, localTitle, leaderPosition)
            },
        )
        fun pump() = test.runCurrent()
        fun link() = WatchPartyInvite.make(SessionValues.roomId, SessionValues.invite, SessionValues.key)
            .let { try { it.link() } finally { it.erase() } }
        fun connect(leader: Boolean, chatId: String? = null, invitation: String? = null, setupMs: Long = 0): SessionSocket {
            if (leader) session.create() else {
                val draft = session.InviteDraft()
                check(draft.confirm(requireNotNull(draft.preview(invitation ?: link()))))
            }
            pump()
            clockShift += setupMs
            return finish(leader, if (leader) SessionValues.created() else SessionValues.joined(), chatId)
        }
        fun finish(leader: Boolean, receipt: JSONObject, chatId: String? = null): SessionSocket {
            transport.requests.last().result.complete(receipt)
            pump()
            transport.requests.last().result.complete(SessionValues.ticket())
            pump()
            val socket = transport.sockets.last(); socket.open(); pump()
            socket.frame(SessionValues.connected(leader).also {
                if (chatId != null) it.put("chatId", chatId)
                if (phoneOffer != null) it.put("chatPhone", phoneOffer)
            }); pump()
            val challenge = socket.sent.last { it.optString("kind") == "lease.challenge" }
            socket.frame(SessionValues.proof(challenge.getString("nonce"), 0)); pump()
            assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTED, session.state.value.phase)
            // Backend broadcasts member-ready after the guest's first valid proof.
            if (!leader) { socket.frame(SessionValues.event("member-ready", 1)); pump() }
            return socket
        }
        fun grant(socket: SessionSocket, sequence: Long) {
            assertEquals("reserve", socket.sent.last().getString("kind"))
            socket.frame(JSONObject().put("kind", "reservation").put("reservationId", sequence.toString().padStart(24, 'R'))
                .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", sequence))
            pump()
        }
        fun acknowledge(socket: SessionSocket, sequence: Long): WatchPartyWire.Control {
            grant(socket, sequence)
            val frame = socket.sent.last()
            assertEquals("publish", frame.getString("kind"))
            val sealed = frame.getString("ciphertext")
            val invite = checkNotNull(WatchPartyInvite.parse(session.shareLink()))
            val key = invite.copyKey()
            val control = try { WatchPartyWire.open(sealed, key, SessionValues.generation, 1, sequence) }
                finally { key.fill(0); invite.erase() }
            socket.frame(SessionValues.event("sealed", sequence, sealed)); pump()
            return control
        }
        fun renew(socket: SessionSocket, sequence: Long) {
            assertEquals("renew", socket.sent.last().getString("kind"))
            socket.frame(SessionValues.event("lease-renewed", sequence)); pump()
            val request = transport.requests.last()
            assertTrue(request.path.endsWith("/renew"))
            request.result.complete(JSONObject()); pump()
            val challenge = socket.sent.last()
            assertEquals("lease.challenge", challenge.getString("kind"))
            socket.frame(SessionValues.proof(challenge.getString("nonce"), sequence)); pump()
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

    private fun runCase(body: suspend TestScope.(Harness) -> Unit) = runTest {
        Dispatchers.setMain(UnconfinedTestDispatcher(testScheduler))
        val h = Harness(this)
        try { body(h) } finally { h.close(); Dispatchers.resetMain() }
    }

    @Test fun lobbyDoesNotGrantPlaybackUntilAnotherFreshPacketMatchesTheCurrentPlayer() = runCase { h ->
        h.localTitle = WatchPartyWire.LOBBY
        val socket = h.connect(false, "a".repeat(24))
        h.enable(socket)
        val ticket = h.chat().ticket
        val movie = WatchPartyWire.Selection("movie", "tt1234567", "A movie", "", "", 0, 0)
        val title = requireNotNull(WatchPartyWire.titleToken(movie.id))
        fun deliver(seq: Long, control: WatchPartyWire.Control) {
            val box = WatchPartyWire.seal(control, SessionValues.key, SessionValues.generation, 1, seq)
            socket.frame(SessionValues.event("sealed", seq, box)); h.pump()
        }
        deliver(2, WatchPartyWire.browse)
        deliver(3, WatchPartyWire.Control("select", title, 0, movie))
        assertEquals(PartyStage.SELECTING, h.session.presence.value.stage)
        val play = WatchPartyWire.Control("play", title, 400, movie)
        deliver(4, play)
        val positions = mutableListOf<Long>()
        var waiting = false
        fun player(video: String): WatchPartyPlayer {
            val stamp = h.auth.owner().copy(titleToken = video)
            return WatchPartyPlayer({ stamp }, { null }, { control, permit, policy ->
                check(policy.consume(permit, stamp, testScheduler.currentTime + 100))
                positions += control.positionMs
                true
            }, { _, _ -> false }, { waiting = it })
        }
        val a = player(title)
        h.session.attach(a)
        assertTrue(waiting)
        assertTrue(positions.isEmpty())
        deliver(5, play.copy(positionMs = 500))
        assertFalse(waiting)
        h.session.detach(a)
        val b = player("A".repeat(43))
        h.session.attach(b)
        deliver(6, play)
        assertTrue(waiting)
        h.session.attach(a)
        h.session.detach(b)
        assertEquals(listOf(500L), positions)
        deliver(7, play.copy(positionMs = 701))
        deliver(8, WatchPartyWire.browse)
        assertTrue(waiting)
        assertEquals(listOf(500L, 701L), positions)
        assertEquals(PartyStage.BROWSING, h.session.presence.value.stage)
        assertSame(ticket, h.chat().ticket)
        assertEquals(WatchPartyChat.Mode.ON, h.chat().mode)
        h.auth.profileLifetime = Any()
        advanceTimeBy(251); h.pump()
        assertTrue(socket.closed)
        assertNull(h.session.chat.value)
    }

    @Test fun guestTimingIsBoundToTheExactPlayerAndRequestsAreOnlyChat() = runCase { h ->
        h.localTitle = WatchPartyWire.LOBBY
        val socket = h.connect(false, "a".repeat(24))
        assertFalse(h.session.sendRequest(h.chat().ticket, "Pause please"))
        h.enable(socket)
        val ticket = h.chat().ticket
        assertTrue(h.session.sendRequest(ticket, "Resume please"))
        assertFalse(h.session.sendRequest(ticket, "Ready!"))
        assertEquals("chat.send", socket.sent.last().getString("kind"))
        val title = requireNotNull(WatchPartyWire.titleToken("tt1234567"))
        val owner = h.auth.owner().copy(titleToken = title)
        val raw = WatchPartyWire.Control("pause", title, 12_000L)
        val positions = mutableListOf<Long?>()
        val player = WatchPartyPlayer({ owner }, { null }, { control, permit, policy ->
            assertTrue(policy.consume(permit, owner, testScheduler.currentTime + 100))
            assertEquals(raw, control)
            val local = h.session.localTiming.value
            positions += control.adjustment(12_000, 100_000, local)?.seekToMs
            h.session.timingApplied(permit.owner, local)
            true
        }, { _, _ -> false }, {})
        fun deliver(seq: Long, control: WatchPartyWire.Control = raw) {
            val box = WatchPartyWire.seal(control, SessionValues.key, SessionValues.generation, 1, seq)
            socket.frame(SessionValues.event("sealed", seq, box)); h.pump()
        }
        h.session.attach(player)
        assertNull(h.session.localTiming.value)
        deliver(2)
        val original = checkNotNull(h.session.localTiming.value)
        h.session.adjustTiming(original.id, WatchPartyLocalTiming.Edit.AHEAD)
        assertEquals(listOf<Long?>(null), positions)
        deliver(3); deliver(4)
        assertEquals(listOf(null, 12_250L, null), positions)
        assertFalse(socket.sent.any { it.getString("kind") in listOf("publish", "reserve") })
        h.session.detach(player)
        assertNull(h.session.localTiming.value)
        h.session.attach(player)
        deliver(5)
        h.session.adjustTiming(original.id, WatchPartyLocalTiming.Edit.BEHIND)
        assertEquals(0L, h.session.localTiming.value?.offsetMs)
        deliver(6, WatchPartyWire.browse)
        assertNull(h.session.localTiming.value)
        deliver(7)
        h.session.ownerChanged()
        assertNull(h.session.localTiming.value)
        assertFalse(h.session.sendRequest(ticket, "Ready!"))
    }

    @Test fun unboundEpisodeAndMovieCardsAdvanceSequenceButCannotRenderOrControlThePlayer() = runCase { h ->
        h.localTitle = WatchPartyWire.LOBBY
        val socket = h.connect(false, "a".repeat(24))
        val title = requireNotNull(WatchPartyWire.titleToken("tt1234567:1:2"))
        var actions = 0
        var waiting = false
        h.session.attach(WatchPartyPlayer({ h.auth.owner().copy(titleToken = title) },
            { null }, { _, _, _ -> actions++; true }, { _, _ -> false }, { waiting = it }))
        val right = WatchPartyWire.Selection("series", "tt1234567", "A series", "", "/poster.jpg", 1, 2)
        fun deliver(sequence: Long, action: String, card: WatchPartyWire.Selection) {
            val box = WatchPartyWire.seal(WatchPartyWire.Control(action, title, 0, card),
                SessionValues.key, SessionValues.generation, 1, sequence)
            socket.frame(SessionValues.event("sealed", sequence, box))
            h.pump()
        }
        deliver(2, "select", right.copy(type = "movie", id = "tt1234999", season = 0, episode = 0))
        assertNull(h.session.presence.value.selection)
        deliver(3, "play", right.copy(episode = 3))
        assertNull(h.session.presence.value.selection)
        assertTrue(waiting)
        assertEquals(0, actions)
        deliver(4, "play", right)
        assertEquals(right, h.session.presence.value.selection)
        assertEquals(1, actions)
        assertFalse(waiting)
        assertFalse(socket.closed)
    }

    @Test fun hostBrowseLateJoinAndAttachmentChangesResampleASingleOrderedDrain() = runCase { h ->
        h.localTitle = WatchPartyWire.LOBBY
        val socket = h.connect(true)
        socket.frame(SessionValues.event("member-ready", 1)); h.pump()
        assertEquals(WatchPartyWire.browse, h.acknowledge(socket, 2))
        val movie = WatchPartyWire.Selection("movie", "tt1234567", "A movie", "", "", 0, 0)
        val title = requireNotNull(WatchPartyWire.titleToken(movie.id))
        val select = WatchPartyWire.Control("select", title, 0, movie)
        assertTrue(h.session.chooseForParty(select))
        assertEquals(select, h.acknowledge(socket, 3))
        val stamp = h.auth.owner().copy(titleToken = title)
        val player = WatchPartyPlayer({ stamp }, { WatchPartyWire.Control("pause", title, 123, movie) },
            { _, _, _ -> error("A host cannot echo a command") }, { _, _ -> false }, {})
        h.session.attach(player)
        h.session.detach(player)
        assertEquals(WatchPartyWire.browse, h.acknowledge(socket, 4))
        h.session.attach(player)
        assertEquals("pause", h.acknowledge(socket, 5).action)
        socket.frame(SessionValues.event("member-ready", 6)); h.pump()
        assertEquals(123L, h.acknowledge(socket, 7).positionMs)
        h.session.detach(player)
        assertEquals(WatchPartyWire.browse, h.acknowledge(socket, 8))
        assertFalse(socket.closed)
        assertEquals(1, h.transport.sockets.size)
    }

    @Test fun hidingIsImmediateAcrossRoomsAndDoesNotReuseAccessAfterAQuickToggle() {
        val writes = mutableListOf<Boolean>()
        val visibility = WatchPartyVisibility(true) { writes += it }
        val first = requireNotNull(visibility.access)
        val closed = mutableListOf<String>()
        val dispose = visibility.bind(first) { closed += "phone" }
        visibility.bind(first) { closed += "tv" }
        val beforeHide = visibility.bind(first) { closed += "disposed" }
        beforeHide()
        visibility.setShown(false)
        assertNull(visibility.access)
        assertEquals(listOf("disposed", "phone", "tv"), closed)
        assertNull(WatchPartyVisibility(writes.single()) { error("No write on load") }.access)
        visibility.setShown(false)
        visibility.setShown(true)
        visibility.setShown(true)
        assertNotSame(first, requireNotNull(visibility.access))
        visibility.bind(first) { closed += "stale" }
        dispose()
        assertEquals(listOf("disposed", "phone", "tv", "stale"), closed)
        assertEquals(listOf(false, true), writes)
    }

    @Test fun hidingClearsAReviewAndAnOutstandingTvHandoffBeforeEitherCanJoin() = runCase { h ->
        val visibility = WatchPartyVisibility(true) {}
        visibility.bind(requireNotNull(visibility.access), h.session::close)
        h.chatDevice = WatchPartyChat.Device.TV
        val draft = h.session.InviteDraft()
        val review = requireNotNull(draft.preview(h.link()))
        val pairing = h.session.InviteDraft()
        val handoff = async(start = CoroutineStart.UNDISPATCHED) { pairing.pairByPhone { error("Stale QR") } }
        val opening = h.transport.requests.single()
        assertEquals("/handoff", opening.path)
        visibility.setShown(false)
        visibility.setShown(true)
        opening.result.complete(PhoneFixture.box())
        assertNull(handoff.await())
        assertFalse(draft.confirm(review))
        assertFalse(h.session.InviteDraft().current())
        h.session.create()
        h.pump()
        assertEquals(WatchPartyClientSession.UiState.Phase.CLOSED, h.session.state.value.phase)
        assertEquals(1, h.transport.requests.size)
        assertTrue(h.transport.sockets.isEmpty())
    }

    @Test fun hidingTheHostDropsChatPhoneAndSharingWithoutEndingOrAutomaticallyResuming() = runCase { h ->
        val visibility = WatchPartyVisibility(true) {}
        visibility.bind(requireNotNull(visibility.access), h.session::close)
        h.phoneOffer = true
        h.chatDevice = WatchPartyChat.Device.TV
        val socket = h.connect(true, self)
        h.enable(socket)
        val chat = h.chat()
        val ticket = requireNotNull(h.session.phone.value).ticket
        assertTrue(h.session.openPhone(ticket))
        val reservation = requireNotNull(h.hosts.find(h.auth.owner()))
        val requests = h.transport.requests.size
        assertNotNull(h.session.shareLink())
        visibility.setShown(false)
        assertTrue(socket.closed)
        assertNull(h.session.chat.value)
        assertNull(h.session.phone.value)
        assertNull(h.session.shareLink())
        assertFalse(h.session.sendChat(chat.ticket, "Hi"))
        assertFalse(h.session.openPhone(ticket))
        visibility.setShown(true)
        advanceTimeBy(20_001)
        h.pump()
        assertEquals(1, h.transport.sockets.size)
        assertFalse(socket.sent.any { it.optString("kind") == "leave" })
        assertEquals(requests, h.transport.requests.size)
        assertSame(reservation, h.hosts.find(h.auth.owner()))
    }

    @Test fun hidingAConnectingGuestRetiresProofWithoutEndingTheRoom() = runCase { h ->
        val visibility = WatchPartyVisibility(true) {}
        visibility.bind(requireNotNull(visibility.access), h.session::close)
        val draft = h.session.InviteDraft()
        assertTrue(draft.confirm(requireNotNull(draft.preview(h.link()))))
        h.transport.requests.last().result.complete(SessionValues.joined()); h.pump()
        h.transport.requests.last().result.complete(SessionValues.ticket()); h.pump()
        val socket = h.transport.sockets.last()
        socket.open(); h.pump()
        socket.frame(SessionValues.connected(false)); h.pump()
        val nonce = socket.sent.last().getString("nonce")
        visibility.setShown(false)
        assertTrue(socket.closed)
        assertFalse(socket.tryFrame(SessionValues.proof(nonce, 0)))
        assertFalse(h.session.state.value.followingHost)
        assertFalse(h.transport.requests.any { it.path.endsWith("/leave") })
        assertFalse(socket.sent.any { it.optString("kind") == "leave" })
        assertTrue(h.applied.isEmpty())
    }

    @Test fun failedOrRevokedReadinessNeverSendsAccountOrRoomData() = runCase { h ->
        val draft = h.session.InviteDraft()
        assertTrue(draft.available())
        val review = requireNotNull(draft.preview(h.link()))
        assertEquals(1, h.transport.checks)
        h.transport.readiness = { false }
        assertTrue(draft.confirm(review))
        h.pump()
        assertEquals(2, h.transport.checks)
        assertEquals(WatchPartyClientSession.UiState.Phase.FAILED, h.session.state.value.phase)
        h.transport.readiness = { throw java.io.IOException() }
        assertFalse(h.session.InviteDraft().available())
        h.session.create()
        h.pump()
        assertEquals(4, h.transport.checks)
        assertTrue(h.transport.requests.isEmpty())
        assertTrue(h.transport.sockets.isEmpty())
    }

    @Test fun aLateAvailabilityResponseCannotBeSharedWithTheNextViewerOrPlayer() = runCase { h ->
        val gate = CompletableDeferred<Boolean>()
        h.transport.readiness = { gate.await() }
        val draft = h.session.InviteDraft()
        val check = async(start = CoroutineStart.UNDISPATCHED) { draft.available() }
        h.auth.rotate("profile-b")
        h.auth.rotate("profile-a")
        gate.complete(true)
        assertFalse(check.await())
        val opening = CompletableDeferred<Boolean>()
        h.transport.readiness = { opening.await() }
        h.session.create()
        h.revision++
        opening.complete(true)
        h.pump()
        assertTrue(h.transport.requests.isEmpty())
        assertTrue(h.transport.sockets.isEmpty())
    }

    @Test fun closingAnEditorOrLeavingDuringAvailabilityCannotCreateARoom() = runCase { h ->
        val gate = CompletableDeferred<Boolean>()
        h.transport.readiness = { gate.await() }
        val draft = h.session.InviteDraft()
        val check = async(start = CoroutineStart.UNDISPATCHED) { draft.available() }
        draft.close()
        h.session.create()
        h.session.leave()
        gate.complete(true)
        assertFalse(check.await())
        h.pump()
        assertTrue(h.transport.requests.isEmpty())
    }

    @Test fun hostOnlyInviteExpiresThirtyMinutesFromCreationEvenAfterSlowSetup() = runCase { h ->
        h.connect(leader = true, setupMs = 1_799_000)
        assertEquals(1, h.session.inviteSecondsRemaining())
        assertNotNull(h.session.shareLink())
        advanceTimeBy(1_000)
        h.pump()
        assertEquals(0, h.session.inviteSecondsRemaining())
        assertNull(h.session.shareLink())
        assertFalse(h.session.state.value.canShare)
        assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTED, h.session.state.value.phase)
        h.session.ownerChanged()
        h.connect(leader = false)
        assertNull(h.session.shareLink())
        assertEquals(0, h.session.inviteSecondsRemaining())
    }

    @Test fun renewExpiredLinkOnlyAsTheLiveHostWithTheSameRoomKeyAndNoRestart() = runCase { h ->
        val live = h.connect(true, setupMs = 1_799_000)
        val original = checkNotNull(WatchPartyInvite.parse(h.session.shareLink()))
        assertFalse(h.session.newInvitation())
        advanceTimeBy(1_000); h.pump()
        assertTrue(h.session.newInvitation())
        assertFalse(h.session.newInvitation())
        val refresh = h.transport.requests.last()
        assertEquals("/" + SessionValues.roomId + "/invite", refresh.path)
        assertEquals(setOf("memberId", "capability"), refresh.body.keys().asSequence().toSet())
        assertEquals(SessionValues.member, refresh.body.getString("memberId"))
        assertEquals(SessionValues.capability, refresh.body.getString("capability"))
        refresh.result.complete(JSONObject().put("inviteCode", "N".repeat(32)).put("expiresIn", 1800))
        h.pump()
        val fresh = checkNotNull(WatchPartyInvite.parse(h.session.shareLink()))
        assertEquals(original.roomId, fresh.roomId)
        assertNotEquals(original.inviteCode, fresh.inviteCode)
        assertArrayEquals(original.copyKey(), fresh.copyKey())
        original.erase(); fresh.erase()
        assertEquals(1800, h.session.inviteSecondsRemaining())
        assertSame(live, h.transport.sockets.single())
        h.session.ownerChanged()
        h.connect(false)
        assertFalse(h.session.newInvitation())
        assertNull(h.session.shareLink())
    }

    @Test fun refreshedLinksRejectBadTtlAndLateOwnerChangesWithoutLeakingOrRestarting() = runCase { h ->
        val live = h.connect(true, setupMs = 1_800_001)
        for (ttl in listOf(0, 1801, "1800")) {
            assertTrue(h.session.newInvitation())
            h.transport.requests.last().result.complete(JSONObject().put("inviteCode", "N".repeat(32)).put("expiresIn", ttl))
            h.pump()
            assertNull(h.session.shareLink())
            assertTrue(h.session.state.value.inviteFailed)
            assertFalse(live.closed)
        }
        assertTrue(h.session.newInvitation())
        h.auth.rotate("another")
        h.transport.requests.last().result.complete(JSONObject().put("inviteCode", "N".repeat(32)).put("expiresIn", 1800))
        h.pump()
        assertNull(h.session.shareLink())
    }

    @Test fun hostAndRefreshedInvitationStopAtTheOriginalRoomCutoff() = runCase { h ->
        h.session.create()
        val receipt = SessionValues.created()
        receipt.getJSONObject("snapshot").put("expiresAtMs", SessionValues.epoch + 1_801_000)
        h.clockShift = 1_800_100
        val live = h.finish(true, receipt)
        assertTrue(h.session.newInvitation())
        h.transport.requests.last().result.complete(JSONObject().put("inviteCode", "N".repeat(32)).put("expiresIn", 1800)); h.pump()
        assertEquals(1, h.session.inviteSecondsRemaining())
        advanceTimeBy(1_001); h.pump()
        assertTrue(live.closed)
        assertNull(h.session.shareLink())
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun aHostCanTakeABreakAndResumeWithFreshAuthKeyAndLinkOnlyForTheSameTitle() = runCase { h ->
        val old = h.connect(true)
        val former = checkNotNull(WatchPartyInvite.parse(h.session.shareLink()))
        assertTrue(h.session.takeBreak())
        assertTrue(old.closed)
        assertFalse(old.sent.any { it.optString("kind") == "leave" })
        assertFalse(h.transport.requests.any { it.path.endsWith("/leave") })
        h.localTitle = "U".repeat(43)
        assertFalse(h.session.InviteDraft().canResume())
        h.localTitle = h.auth.owner().titleToken
        val draft = h.session.InviteDraft()
        assertTrue(draft.canResume())
        assertTrue(draft.resume())
        assertFalse(draft.resume())
        val request = h.transport.requests.last()
        assertEquals("/resume", request.path)
        assertEquals(setOf("hostHandle"), request.body.keys().asSequence().toSet())
        assertEquals(SessionValues.handle, request.body.getString("hostHandle"))
        val fresh = h.finish(true, SessionValues.created().put("inviteCode", "N".repeat(32)))
        assertNotSame(old, fresh)
        val current = checkNotNull(WatchPartyInvite.parse(h.session.shareLink()))
        assertFalse(former.copyKey().contentEquals(current.copyKey()))
        assertNotEquals(former.inviteCode, current.inviteCode)
        former.erase(); current.erase()
        assertEquals(1800, h.session.inviteSecondsRemaining())
        h.session.leave()
        assertEquals(EndNotice.PENDING, h.session.state.value.endNotice)
        assertFalse(h.session.InviteDraft().canResume())
        h.transport.requests.last().result.complete(JSONObject().put("ok", true).put("closed", true)); h.pump()
        assertEquals(EndNotice.CONFIRMED, h.session.state.value.endNotice)
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun droppedHostKeepsResumeOnBusyButNotGoneOrIdentityChange() = runCase { h ->
        val socket = h.connect(true)
        socket.close(); h.pump()
        val draft = h.session.InviteDraft()
        assertTrue(draft.canResume())
        assertTrue(draft.resume())
        h.transport.requests.last().result.completeExceptionally(WatchPartyResumeRejected(409)); h.pump()
        assertEquals(WatchPartyClientSession.ResumeNotice.BUSY, h.session.state.value.resumeNotice)
        val retry = h.session.InviteDraft()
        assertTrue(retry.canResume())
        assertTrue(retry.resume())
        h.transport.requests.last().result.completeExceptionally(WatchPartyResumeRejected(410)); h.pump()
        assertEquals(WatchPartyClientSession.ResumeNotice.ENDED, h.session.state.value.resumeNotice)
        assertFalse(h.session.InviteDraft().canResume())
        h.connect(true)
        h.session.takeBreak()
        val old = h.session.InviteDraft()
        assertTrue(old.canResume())
        h.auth.rotate("profile-b")
        h.auth.rotate("profile-a")
        assertFalse(old.resume())
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun cannotRenewAnotherHandleOrMoveTheOriginalDayDeadline() = runCase { h ->
        h.connect(true)
        h.session.takeBreak()
        for (mode in listOf("handle", "time")) {
            val draft = h.session.InviteDraft()
            assertTrue(draft.canResume() && draft.resume())
            val response = SessionValues.created()
            if (mode == "handle") response.put("hostHandle", "X".repeat(32))
            else response.getJSONObject("snapshot").put("expiresAtMs", SessionValues.expiresAt + 1)
            h.transport.requests.last().result.complete(response); h.pump()
            assertEquals(WatchPartyClientSession.UiState.Phase.FAILED, h.session.state.value.phase)
            assertNull(h.session.shareLink())
            assertEquals(1, h.transport.sockets.size)
        }
        val draft = h.session.InviteDraft()
        assertTrue(draft.canResume())
        h.clockShift = 86_400_000
        assertFalse(draft.resume())
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun terminalImmediatelyFollowedBySocketCloseIsConfirmedForHostAndGuest() = runCase { h ->
        for (leader in listOf(true, false)) {
            val socket = h.connect(leader)
            socket.closeOnConsume = true
            socket.frame(SessionValues.event("room-closed", if (leader) 1 else 2).put("memberCount", 0))
            h.pump()
            assertTrue(socket.closed)
            assertEquals(WatchPartyClientSession.UiState.Phase.CLOSED, h.session.state.value.phase)
            assertEquals(EndNotice.CONFIRMED, h.session.state.value.endNotice)
            assertFalse(h.session.InviteDraft().canResume())
        }
    }

    @Test fun disconnectDoesNotDrainOldControlsOrPretendToConfirmAnUnprovenEnd() = runCase { h ->
        val guest = h.connect(false)
        val encrypted = WatchPartyWire.seal(WatchPartyWire.Control("play", h.auth.owner().titleToken, 456),
            SessionValues.key, SessionValues.generation, 1, 2)
        guest.closeOnConsume = true
        guest.frame(SessionValues.event("sealed", 2, encrypted)); h.pump()
        assertTrue(h.applied.isEmpty())
        assertEquals(WatchPartyClientSession.UiState.Phase.CLOSED, h.session.state.value.phase)
        assertNull(h.session.state.value.endNotice)
        for (type in listOf("gap", "wrong-generation", "expired", "other-owner")) {
            val host = h.connect(true)
            val frame = SessionValues.event("room-closed", if (type == "gap") 2 else 1)
            if (type == "wrong-generation") frame.put("roomGeneration", "Z".repeat(24))
            if (type == "expired") h.clockShift += 20_000
            if (type == "other-owner") h.revision++
            host.closeOnConsume = true
            host.frame(frame); h.pump()
            assertNull(h.session.state.value.endNotice)
            assertNotNull(h.hosts.find(h.auth.owner()))
        }
    }

    @Test fun liveInviteFailureKeepsTheHostCardUntilAProvenRoomClosure() = runCase { h ->
        val socket = h.connect(true, setupMs = 1_800_001)
        assertTrue(h.session.newInvitation())
        h.transport.requests.last().result.completeExceptionally(WatchPartyResumeRejected(410))
        h.pump()
        assertTrue(h.session.state.value.inviteFailed)
        assertNotNull(h.hosts.find(h.auth.owner()))
        socket.frame(SessionValues.event("room-closed", 1)); h.pump()
        assertTrue(socket.closed)
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun reviewingOrJoiningAsAGuestNeverRedeemsOrDeletesAnEarlierHostReservation() = runCase { h ->
        h.connect(true)
        assertTrue(h.session.takeBreak())
        val draft = h.session.InviteDraft()
        assertTrue(draft.canResume())
        val review = requireNotNull(draft.preview(h.link()))
        assertFalse(draft.canResume())
        assertFalse(draft.resume())
        assertTrue(draft.confirm(review))
        assertTrue(h.transport.requests.last().path.endsWith("/join"))
        assertFalse(h.transport.requests.any { it.path == "/resume" || it.body.has("hostHandle") })
        val guest = h.finish(false, SessionValues.joined())
        assertFalse(h.session.InviteDraft().resume())
        guest.frame(SessionValues.event("room-closed", 2)); h.pump()
        assertTrue(h.session.InviteDraft().canResume())
    }

    @Test fun lateGuestReceivesTheHostsCurrentPausedPositionWithoutEchoing() = runCase { host ->
        val guest = Harness(this)
        try {
            host.leaderAction = "pause"
            host.leaderPosition = 3_432_100
            val leader = host.connect(true)
            val viewer = guest.connect(false, invitation = requireNotNull(host.session.shareLink()))
            leader.frame(SessionValues.event("member-ready", 1)); host.pump()
            host.grant(leader, 2)
            val sealed = leader.sent.last().getString("ciphertext")
            viewer.frame(SessionValues.event("sealed", 2, sealed)); guest.pump()
            assertEquals("pause", guest.applied.single().action)
            assertEquals(host.leaderPosition, guest.applied.single().positionMs)
            assertFalse(viewer.sent.any { it.optString("kind") == "publish" })
            assertFalse(guest.session.takeBreak())
        } finally { guest.close() }
    }

    @Test fun pinReentryForTheSameIdentityRetiresBothGuestAndHostAuthority() = runCase { h ->
        val draft = h.session.InviteDraft()
        assertTrue(draft.available())
        val review = requireNotNull(draft.preview(h.link()))
        assertFalse(draft.create())
        h.auth.profileLifetime = Any()
        assertFalse(draft.confirm(review))
        assertFalse(draft.create())
        assertTrue(h.transport.requests.isEmpty())
        val host = h.connect(true)
        assertNotNull(h.session.shareLink())
        h.auth.profileLifetime = Any()
        assertNull(h.session.shareLink())
        advanceTimeBy(251)
        h.pump()
        assertTrue(host.closed)
    }

    @Test fun startUsesTheViewerWhoActuallyOpenedTheLobby() = runCase { h ->
        val draft = h.session.InviteDraft()
        assertTrue(draft.available())
        assertTrue(draft.create())
        assertFalse(draft.create())
        assertEquals(2, h.transport.checks)
        assertEquals("", h.transport.requests.single().path)
    }

    @Test fun aSuccessfulRetryStillNeedsAFreshProofOnTheOriginalSocket() = runCase { h ->
        val socket = h.connect(false)
        advanceTimeBy(5_000); h.pump()
        val first = h.transport.requests.last()
        first.result.completeExceptionally(WatchPartyTransientFailure())
        advanceTimeBy(251); h.pump()
        val second = h.transport.requests.last()
        assertNotSame(first, second)
        assertEquals(first.path, second.path)
        second.result.complete(JSONObject())
        h.pump()
        val proof = socket.sent.last()
        assertEquals("lease.challenge", proof.getString("kind"))
        socket.frame(SessionValues.proof(proof.getString("nonce"), 1)); h.pump()
        assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTED, h.session.state.value.phase)
        assertFalse(socket.closed)
    }

    @Test fun phoneCannotRequestPairingAndTvInvalidationStopsBeforeRead() = runCase { h ->
        val phone = h.session.InviteDraft()
        assertFalse(phone.canPairByPhone())
        assertNull(phone.pairByPhone { error("No phone QR") })
        assertEquals(0, h.transport.checks)
        assertTrue(h.transport.requests.isEmpty())
        h.chatDevice = WatchPartyChat.Device.TV
        val tv = h.session.InviteDraft()
        val job = async(start = CoroutineStart.UNDISPATCHED) { tv.pairByPhone { } }
        val opening = h.transport.requests.single()
        assertEquals("/handoff", opening.path)
        assertEquals(0, opening.body.length())
        opening.result.complete(PhoneFixture.box()); h.pump()
        h.auth.rotate("profile-b")
        h.auth.rotate("profile-a")
        advanceTimeBy(4_001)
        h.pump()
        assertNull(job.await())
        assertEquals(1, h.transport.requests.size)
    }

    @Test fun tvReceivesOnlyAnEncryptedInviteAndStillRequiresApproval() = runCase { h ->
        h.chatDevice = WatchPartyChat.Device.TV
        val draft = h.session.InviteDraft()
        var qr = ""
        val job = async(start = CoroutineStart.UNDISPATCHED) { draft.pairByPhone { qr = it } }
        h.transport.requests.single().result.complete(PhoneFixture.box()); h.pump()
        assertTrue(qr.startsWith("https://party.vortx.tv/join#v=1&box=" + PhoneFixture.boxId + "&key="))
        assertFalse(qr.contains(PhoneFixture.readToken))
        assertFalse(qr.contains(SessionValues.invite))
        advanceTimeBy(3_999); h.pump()
        assertEquals(1, h.transport.requests.size)
        advanceTimeBy(1); h.pump()
        val first = h.transport.requests.last()
        assertEquals("/handoff/read", first.path)
        assertEquals(setOf("box", "read"), first.body.keys().asSequence().toSet())
        assertEquals(PhoneFixture.readToken, first.body.getString("read"))
        first.result.complete(null); h.pump()
        advanceTimeBy(4_000); h.pump()
        val second = h.transport.requests.last()
        assertNotSame(first, second)
        second.result.complete(PhoneFixture.frame(qr, h.link())); h.pump()
        val review = checkNotNull(job.await())
        assertTrue(h.transport.requests.all { it.path.startsWith("/handoff") })
        assertTrue(draft.confirm(review))
        assertFalse(draft.confirm(review))
        h.pump()
        assertEquals("/" + SessionValues.roomId + "/join", h.transport.requests.last().path)
    }

    @Test fun pairingCannotOutliveTheDialogTheProfileOrTwoMinutes() = runCase { h ->
        h.chatDevice = WatchPartyChat.Device.TV
        for (reason in listOf("close", "role", "time")) {
            val draft = h.session.InviteDraft()
            var qr = ""
            val job = async(start = CoroutineStart.UNDISPATCHED) { draft.pairByPhone { qr = it } }
            h.transport.requests.last().result.complete(PhoneFixture.box()); h.pump()
            advanceTimeBy(4_000); h.pump()
            val read = h.transport.requests.last()
            when (reason) {
                "close" -> draft.close()
                "role" -> h.chatDevice = null
                "time" -> advanceTimeBy(116_001)
            }
            read.result.complete(PhoneFixture.frame(qr, h.link())); h.pump()
            assertNull(job.await())
            h.chatDevice = WatchPartyChat.Device.TV
        }
        assertTrue(h.transport.requests.all { it.path.startsWith("/handoff") })
    }

    @Test fun transientRenewalCanRetryOnceButNeverBeyondTheOriginalLeaseOrOwner() = runCase { h ->
        for (reason in listOf("twice", "terminal", "owner", "lease")) {
            val socket = h.connect(false)
            advanceTimeBy(5_000); h.pump()
            val request = h.transport.requests.last()
            assertTrue(request.path.endsWith("/renew"))
            val count = h.transport.requests.size
            request.result.completeExceptionally(if (reason == "terminal") java.io.IOException("rejected")
                else WatchPartyTransientFailure()); h.pump()
            if (reason == "owner") h.revision++
            if (reason == "lease") h.clockShift += 15_001
            advanceTimeBy(501); h.pump()
            if (reason == "twice") {
                val retry = h.transport.requests.last()
                assertNotSame(request, retry)
                assertEquals(request.path, retry.path)
                retry.result.completeExceptionally(WatchPartyTransientFailure())
                advanceTimeBy(501); h.pump()
                assertEquals(count + 1, h.transport.requests.size)
            } else assertEquals(count, h.transport.requests.size)
            assertTrue(socket.closed)
        }
    }

    @Test fun fastAcknowledgementsStayWithinARollingBudgetAndKeepOnlyTheLatestState() = runCase { h ->
        val socket = h.connect(true)
        fun attempts() = socket.sent.count { it.optString("kind") == "reserve" }
        for (step in 1L..6L) {
            val action = when (step) { 1L -> "pause"; 2L -> "play"; else -> "seek" }
            h.session.publish(action, step * 1000); h.pump()
            assertEquals(action, h.acknowledge(socket, step).action)
            advanceTimeBy(50)
        }
        for (step in 7..70) { h.session.publish("seek", step * 1000L); h.pump() }
        assertEquals(6, attempts())
        // A sleeping publisher must never hold up the two lease renewals in this window.
        advanceTimeBy(4_700); h.pump(); h.renew(socket, 7)
        advanceTimeBy(5_000); h.pump(); h.renew(socket, 8)
        h.session.publish("pause", 71_000)
        advanceTimeBy(199); h.pump()
        assertEquals(6, attempts())
        assertTrue(socket.sent.size <= 20)
        advanceTimeBy(1); h.pump()
        val delivered = h.acknowledge(socket, 9)
        assertEquals("pause", delivered.action)
        assertEquals(71_000L, delivered.positionMs)
        h.session.publish("seek", 72_000)
        advanceTimeBy(49); h.pump()
        assertEquals(7, attempts())
        advanceTimeBy(1); h.pump()
        assertEquals(72_000L, h.acknowledge(socket, 10).positionMs)
        assertEquals(8, attempts())
    }

    @Test fun staleGrantsConsumeSlotsAndDeferredControlsCannotCrossOwnersOrSockets() = runCase { h ->
        val old = h.connect(true)
        h.session.publish("seek", 900)
        for (step in 1L..6L) {
            old.frame(SessionValues.event("member-joined", step)); h.pump()
            h.grant(old, step)
        }
        assertEquals(6, old.sent.count { it.optString("kind") == "reserve" })
        h.auth.profileLifetime = Any()
        advanceTimeBy(251); h.pump()
        assertTrue(old.closed)
        assertFalse(old.sent.any { it.optString("kind") == "publish" })
        val fresh = h.connect(true)
        h.session.publish("pause", 300)
        assertEquals(300L, h.acknowledge(fresh, 1).positionMs)
        advanceTimeBy(5_000); h.pump(); h.renew(fresh, 2)
        advanceTimeBy(5_000); h.pump(); h.renew(fresh, 3)
        assertEquals(1, fresh.sent.count { it.optString("kind") == "reserve" })
        assertEquals(6, old.sent.count { it.optString("kind") == "reserve" })
    }

    @Test fun cancellingAnAssignedGuestBeforeProofNeverEndsTheRoomForOthers() = runCase { h ->
        for (action in listOf("cancel", "sleep", "leave-during-setup")) {
            val draft = h.session.InviteDraft()
            assertTrue(draft.confirm(requireNotNull(draft.preview(h.link()))))
            h.transport.requests.last().result.complete(SessionValues.joined()); h.pump()
            h.transport.requests.last().result.complete(SessionValues.ticket()); h.pump()
            val socket = h.transport.sockets.last()
            socket.open(); h.pump()
            socket.frame(SessionValues.connected(false)); h.pump()
            val nonce = socket.sent.last().getString("nonce")
            assertEquals(WatchPartyClientSession.UiState.Phase.CONNECTING, h.session.state.value.phase)
            when (action) {
                "cancel" -> h.session.cancelConnecting()
                "sleep" -> assertTrue(h.session.retireFollowerForSleep())
                else -> h.session.leave()
            }
            assertTrue(socket.closed)
            assertFalse(socket.tryFrame(SessionValues.proof(nonce, 0)))
            assertFalse(socket.sent.any { it.optString("kind") == "leave" })
            assertFalse(h.transport.requests.any { it.path.endsWith("/leave") })
        }
    }

    @Test fun sleepingFollowerRetiresLocallyBeforeAHeartbeatCanRestartPlayback() = runCase { h ->
        val socket = h.connect(false)
        assertTrue(h.session.state.value.followingHost)
        val control = WatchPartyWire.Control("play", h.auth.owner().titleToken, 123)
        val sealed = WatchPartyWire.seal(control, SessionValues.key, SessionValues.generation, 1, 2)
        assertTrue(h.session.retireFollowerForSleep())
        assertFalse(h.session.state.value.followingHost)
        assertFalse(h.session.retireFollowerForSleep())
        assertFalse(socket.tryFrame(SessionValues.event("sealed", 2, sealed)))
        assertFalse(socket.sent.any { it.optString("kind") == "leave" })
        assertFalse(h.transport.requests.any { it.path.endsWith("/leave") })
        assertTrue(h.applied.isEmpty())
        val host = h.connect(true)
        assertFalse(h.session.state.value.followingHost)
        assertFalse(h.session.retireFollowerForSleep())
        h.session.cancelConnecting()
        assertFalse(host.closed)
        h.session.leave()
        assertTrue(host.closed)
        assertFalse(host.sent.any { it.optString("kind") == "leave" })
        assertEquals(1, h.transport.requests.count { it.path.endsWith("/leave") })
    }

    @Test fun endingLocallyRequiresAnExplicitReceiptBeforeForgettingHostAccess() = runCase { h ->
        val replies = listOf(JSONObject(), JSONObject().put("ok", true).put("closed", false),
            JSONObject().put("ok", "true").put("closed", true), null)
        for (reply in replies) {
            val socket = h.connect(true)
            h.session.leave()
            assertTrue(socket.closed)
            assertNull(h.session.shareLink())
            assertEquals(EndNotice.PENDING, h.session.state.value.endNotice)
            assertFalse(h.session.InviteDraft().create())
            val request = h.transport.requests.last()
            assertTrue(request.path.endsWith("/leave"))
            if (reply == null) request.result.completeExceptionally(java.io.IOException())
            else request.result.complete(reply)
            h.pump()
            assertEquals(EndNotice.UNCONFIRMED, h.session.state.value.endNotice)
            assertTrue(h.session.InviteDraft().canResume())
        }
    }

    @Test fun guestEndTimeoutStopsFollowingAndDoesNotClaimTheWholeRoomClosed() = runCase { h ->
        val live = h.connect(false)
        h.session.leave()
        assertFalse(h.session.state.value.followingHost)
        assertTrue(live.closed)
        val request = h.transport.requests.last()
        advanceTimeBy(8_001); h.pump()
        assertEquals(EndNotice.UNCONFIRMED, h.session.state.value.endNotice)
        assertFalse(h.session.InviteDraft().canResume())
        h.connect(false)
        request.result.complete(JSONObject().put("ok", true).put("closed", true)); h.pump()
        assertTrue(h.session.state.value.followingHost)
        assertNull(h.session.state.value.endNotice)
    }

    @Test fun oldOwnerCannotConfirmEndForTheNextViewer() = runCase { h ->
        h.connect(true)
        h.session.leave()
        val request = h.transport.requests.last()
        h.auth.rotate("profile-b")
        h.session.ownerChanged()
        request.result.complete(JSONObject().put("ok", true).put("closed", true)); h.pump()
        assertNull(h.session.state.value.endNotice)
        assertFalse(h.session.InviteDraft().canResume())
    }

    @Test fun playerRetiresASleepingFollowerAndFencesAutomaticSkipsAcrossRoleChanges() {
        fun source(relative: String): String {
            val path = "src/main/kotlin/com/vortx/android/$relative.kt"
            return listOf(path, "app/$path", "android/app/$path").map { java.io.File(it) }.first { it.isFile }.readText()
        }
        val screen = source("player/PlayerScreen")
        // The idle prompt has its own pause blocker. Remote progress must not advance an unattended title.
        val remote = screen.substringAfter("val applyPartyControl by").substringBefore("val captureCurrentPartyLeaderControl by")
        assertTrue(remote.contains("control.adjustment(current.positionMs, current.durationMs, timing)"))
        val attended = remote.substringAfter("if (!stillWatchingPrompt) {", "").substringBefore("}")
        assertTrue(attended.contains("progressTimeline.followHostClock(current)"))
        assertTrue(attended.contains("adjustment.seekToMs?.let(::seekLocalTo)"))
        assertTrue(attended.contains("partySession?.timingApplied(permit.owner, timing)"))
        assertEquals(1, remote.split("::seekLocalTo").size - 1)
        // A valid control for a longer edition is consumed with no player action or room teardown.
        val noAction = remote.indexOf("?: return@withCurrentSubtitleOwner true")
        assertTrue(noAction in (remote.indexOf("policy.consume(") + 1) until remote.indexOf("::seekLocalTo"))
        assertTrue(noAction < remote.indexOf("playbackIntent.userPlay()"))
        val intent = com.vortx.android.player.PlaybackIntentController()
        intent.setBlocked(com.vortx.android.player.PlaybackBlocker.STILL_WATCHING, true)
        intent.userPause(); intent.userPlay()
        assertFalse(intent.snapshot().shouldPlay)
        intent.setBlocked(com.vortx.android.player.PlaybackBlocker.STILL_WATCHING, false)
        assertTrue(intent.snapshot().shouldPlay)
        val timer = screen.substringAfter("LaunchedEffect(sleepMinutes, playbackSessionKey)").substringBefore("sleepMinutes = null")
        assertTrue(timer.indexOf("retireFollowerForSleep()") in 0 until timer.indexOf("playbackIntent.userPause()"))
        val skip = screen.substringAfter("val followingPartyHost =").substringBefore("expectedEngine.seekTo(decision.targetPositionMs)")
        assertTrue(skip.contains("followingPartyHost,"))
        assertTrue(skip.contains("invalidateAutoSkipPending(positionMs)"))
        assertTrue(skip.contains("val playbackActive = engineMounted && !suppressAutomaticSkip &&"))
        assertTrue(skip.contains("delaySeconds = if (suppressAutomaticSkip || awaitingSceneBoundary) 0.0"))
        assertTrue(skip.substringAfter("val stillCurrent = autoSkipCountdown.mediaId").contains("partySession?.state?.value?.followingHost != true"))
        val panel = source("party/WatchPartyPanel")
        assertTrue(panel.contains("if (connecting) session.cancelConnecting()"))
        assertEquals(1, panel.split("session.leave()").size - 1)
        assertTrue(panel.contains("if (leaving) session.leave()"))
    }

    @Test fun proofArrivingOnTheOldDeadlineCannotReviveBeforeTheWatchdogRuns() = runCase { h ->
        val socket = h.connect(false)
        advanceTimeBy(5_000); h.pump()
        h.transport.requests.last().result.complete(JSONObject()); h.pump()
        val challenge = socket.sent.last()
        h.clockShift += 15_000
        socket.frame(SessionValues.proof(challenge.getString("nonce"), 1)); h.pump()
        assertTrue(socket.closed)
        assertTrue(h.applied.isEmpty())
    }

    @Test fun slowMemberRenewalGetsOnlyTheTimeRemainingOnTheOriginalSocketProof() = runCase { h ->
        val socket = h.connect(false)
        advanceTimeBy(5_000); h.pump()
        h.clockShift += 14_100
        h.transport.requests.last().result.complete(JSONObject()); h.pump()
        assertEquals("lease.challenge", socket.sent.last().getString("kind"))
        advanceTimeBy(899); h.pump()
        assertFalse(socket.closed)
        advanceTimeBy(1); h.pump()
        assertTrue(socket.closed)
    }

    @Test fun rapidScrubsBeforeTheGrantUseOnlyTheMostRecentTarget() = runCase { h ->
        val socket = h.connect(true)
        for (step in 1..50) h.session.publish("seek", 1_000L * step)
        socket.frame(JSONObject().put("kind", "reservation").put("reservationId", "Q".repeat(24))
            .put("roomGeneration", SessionValues.generation).put("leaderTerm", 1).put("serverSequence", 1)); h.pump()
        val sealed = socket.sent.single { it.optString("kind") == "publish" }.getString("ciphertext")
        val invite = requireNotNull(WatchPartyInvite.parse(h.session.shareLink()))
        val key = invite.copyKey()
        try { assertEquals(50_000L, WatchPartyWire.open(sealed, key, SessionValues.generation, 1, 1).positionMs) }
        finally { key.fill(0); invite.erase() }
        socket.frame(SessionValues.event("sealed", 1, sealed)); h.pump()
        assertEquals(1, socket.sent.count { it.optString("kind") == "reserve" })
    }

    private val self = "s".repeat(24)
    private val peer = "p".repeat(24)
    private fun message(seq: Long, body: String = "Hello") = JSONObject().put("kind", "chat.message")
        .put("sender", peer).put("seq", seq).put("ciphertext", WatchPartyChatWire.seal(
            body, SessionValues.key, SessionValues.generation, peer, seq))

    @Test fun phoneChatRequiresABooleanOfferAndAnOptedInProvedMember() = runCase { h ->
        for (offer in listOf(null, false, 1, "true", true)) {
            h.phoneOffer = offer
            h.chatDevice = WatchPartyChat.Device.TV
            val socket = h.connect(true, self)
            assertNull(h.session.phone.value)
            h.enable(socket)
            if (offer == true) {
                val view = requireNotNull(h.session.phone.value)
                assertTrue(h.session.openPhone(view.ticket))
                assertFalse(h.session.openPhone(view.ticket))
                assertEquals("chat.phone.open", socket.sent.last().getString("kind"))
                h.session.dismissPhoneSetup()
                assertEquals("chat.phone.cancel", socket.sent.last().getString("kind"))
                assertEquals(WatchPartyPhone.Phase.AVAILABLE, h.session.phone.value?.phase)
            } else assertNull(h.session.phone.value)
            h.session.ownerChanged()
            assertNull(h.session.phone.value)
        }
        val old = h.connect(false, "malformed")
        assertNull(h.session.chat.value)
        assertNull(h.session.phone.value)
        assertFalse(old.closed)
    }

    @Test fun phoneApprovalFollowsThePartyButCommandsRequireTheCurrentHostsPlayer() = runCase { h ->
        h.phoneOffer = true
        h.chatDevice = WatchPartyChat.Device.TV
        h.localTitle = WatchPartyWire.LOBBY
        for (leader in listOf(false, true)) {
            val socket = h.connect(leader, self)
            h.enable(socket)
            assertTrue(h.session.openPhone(requireNotNull(h.session.phone.value).ticket))
            val pair = socket.sent.last().getString("pair")
            fun frame(name: String) = JSONObject().put("kind", "chat.phone.$name").put("pair", pair)
            socket.frame(frame("ticket").put("ticket", "z".repeat(32)).put("expiresIn", 120)); h.pump()
            val secret = requireNotNull(WatchPartyWire.decodeUrl(checkNotNull(h.session.phone.value?.qr).substringAfter("&key=")))
            try {
                socket.frame(frame("pending").put("phone", peer).put("code", "456789").put("expiresIn", 85)); h.pump()
                val ticket = checkNotNull(h.session.phone.value).ticket
                assertEquals(leader, h.session.canControlPhone())
                assertEquals(leader, h.session.approvePhone(ticket, true))
                if (!leader) {
                    assertFalse(socket.sent.any { it.optBoolean("remote") })
                    assertTrue(h.session.approvePhone(ticket, false))
                    h.session.ownerChanged()
                    continue
                }
                socket.frame(frame("on").put("remote", true).put("phone", peer)); h.pump()
                assertEquals("chat.phone.tv", socket.sent.last().getString("kind"))
                fun send(seq: Int, accepted: Boolean, action: String = "pause"): JSONObject {
                    val aad = "vortx/watch-party/phone/control/v1\n${SessionValues.generation}\n$peer\n$seq".toByteArray()
                    val encrypted = checkNotNull(com.vortx.android.sync.VortXCrypto.aesGcmSealCombined(
                        secret, action.toByteArray(), aad))
                    socket.frame(frame("control").put("phone", peer).put("seq", seq)
                        .put("box", WatchPartyWire.encodeUrl(encrypted)))
                    h.pump()
                    val ack = socket.sent.last { it.optString("kind") == "chat.phone.result" }
                    assertEquals(seq, ack.getInt("seq"))
                    assertEquals(accepted, ack.getBoolean("ok"))
                    assertEquals(WatchPartyPhone.Phase.LINKED, h.session.phone.value?.phase)
                    return ack
                }
                val delivered = mutableListOf<String>()
                fun player(video: String): WatchPartyPlayer {
                    val stamp = h.auth.owner().copy(titleToken = video)
                    return WatchPartyPlayer({ stamp }, { null }, { _, _, _ -> false }, { current, command ->
                        assertEquals(stamp, current)
                        assertEquals("pause", command)
                        delivered += video
                        true
                    }, {})
                }
                send(1, false)
                val first = player("A".repeat(43))
                h.session.attach(first)
                assertEquals(WatchPartyWire.browse, h.acknowledge(socket, 1))
                advanceTimeBy(800); send(2, true)
                h.session.detach(first)
                advanceTimeBy(800); send(3, false)
                val next = player("B".repeat(43))
                h.session.attach(next)
                h.session.detach(first)
                advanceTimeBy(800); send(4, true)
                assertEquals(listOf("A".repeat(43), "B".repeat(43)), delivered)
                val picks = mutableListOf<WatchPartyPhone.Choice>()
                next.tv = { stamp ->
                    WatchPartyPhone.TV(stamp.generation, WatchPartyPhone.TV.State.PAUSED, 1200, 60000,
                        listOf(WatchPartyPhone.Track(47, "fr", "", false)), emptyList(), true) { choice, admitted ->
                        if (admitted()) { picks += choice; true } else false
                    }
                }
                fun read(seq: Int): String {
                    val ack = send(seq, true, "tvStatus")
                    val sealed = java.util.Base64.getUrlDecoder().decode(ack.getString("box"))
                    val aad = "vortx/watch-party/phone/status/v1\n${SessionValues.generation}\n$peer\n$seq".toByteArray()
                    val clear = checkNotNull(com.vortx.android.sync.VortXCrypto.aesGcmOpenCombined(secret, sealed, aad))
                    return JSONObject(clear.decodeToString()).getString("menu")
                }
                advanceTimeBy(800)
                val old = read(5)
                h.session.detach(next)
                h.session.attach(next)
                advanceTimeBy(800); send(6, false, "pick:$old:a00")
                advanceTimeBy(800)
                val menu = read(7)
                advanceTimeBy(800); send(8, true, "pick:$menu:a00")
                assertEquals(listOf(WatchPartyPhone.Choice.Audio(47)), picks)
                assertEquals(2, delivered.size)
                h.session.ownerChanged()
                assertNull(h.session.phone.value)
            } finally { secret.fill(0) }
        }
    }

    @Test fun linkedTvPhoneRequiresFreshOptInOwnershipAndProofToMoveThePlayer() = runCase { h ->
        h.phoneOffer = true
        h.chatDevice = WatchPartyChat.Device.TV
        for (loss in listOf("mute", "pause", "owner", "lifetime", "timeout", "off", "none")) {
            val socket = h.connect(true, self)
            h.enable(socket)
            assertTrue(h.session.openPhone(requireNotNull(h.session.phone.value).ticket))
            val pair = socket.sent.last().getString("pair")
            fun frame(name: String) = JSONObject().put("kind", "chat.phone.$name").put("pair", pair)
            socket.frame(frame("ticket").put("ticket", "z".repeat(32)).put("expiresIn", 120)); h.pump()
            val secret = requireNotNull(WatchPartyWire.decodeUrl(checkNotNull(h.session.phone.value?.qr).substringAfter("&key=")))
            socket.frame(frame("pending").put("phone", peer).put("code", "456789").put("expiresIn", 85)); h.pump()
            assertTrue(h.session.approvePhone(requireNotNull(h.session.phone.value).ticket, true))
            if (loss == "none") {
                socket.rawFrame("""{"kind":"chat.phone.on","pair":"$pair","phone":"$peer","remote":false,"remote":true}""")
                h.pump()
                assertEquals(WatchPartyPhone.Phase.APPROVING, h.session.phone.value?.phase)
            }
            socket.frame(frame("on").put("remote", true).put("phone", peer)); h.pump()
            h.session.dismissPhoneSetup()
            assertEquals(WatchPartyPhone.Phase.LINKED, h.session.phone.value?.phase)
            when (loss) {
                "pause" -> h.session.pauseChat()
                "mute" -> h.session.setChat(h.chat().ticket, false)
                "owner" -> h.revision++
                "lifetime" -> h.profileAccess = Any()
                "timeout" -> h.clockShift += 20_001
                "off" -> socket.frame(frame("off"))
            }
            val aad = "vortx/watch-party/phone/control/v1\n${SessionValues.generation}\n$peer\n1".toByteArray()
            val encrypted = checkNotNull(com.vortx.android.sync.VortXCrypto.aesGcmSealCombined(secret, "back10".toByteArray(), aad))
            secret.fill(0)
            val box = WatchPartyWire.encodeUrl(encrypted)
            if (loss == "none") {
                socket.rawFrame("""{"kind":"chat.phone.control","pair":"$pair","phone":"$peer","seq":2,"seq":1,"box":"$box"}""")
                h.pump()
                assertTrue(h.phoneCommands.isEmpty())
                assertEquals(WatchPartyPhone.Phase.LINKED, h.session.phone.value?.phase)
            }
            socket.tryFrame(frame("control").put("phone", peer).put("seq", 1).put("box", box)); h.pump()
            if (loss == "none") {
                assertEquals(listOf("back10"), h.phoneCommands)
                assertEquals("chat.phone.result", socket.sent.last().getString("kind"))
                assertEquals(1, h.session.state.value.members)
            } else {
                assertTrue(h.phoneCommands.isEmpty())
                assertNotEquals(WatchPartyPhone.Phase.LINKED, h.session.phone.value?.phase)
            }
            if (loss == "mute" || loss == "pause") assertTrue(socket.sent.any { it.optString("kind") == "chat.phone.cancel" })
            h.session.ownerChanged()
            assertNull(h.session.phone.value)
        }
    }

    @Test fun phoneQueueIsOptionalAndOnlyTerminalCanOutliveNetworkClosure() {
        val socket = WatchPartyTransport.Socket()
        val optional = """{"kind":"chat.phone.control","pair":"garbage"}"""
        repeat(100) { socket.receive(optional) }
        repeat(24) { socket.receive("""{"kind":"lease.proof"}""") }
        assertTrue(socket.isActive())
        assertNull(socket.terminalFrame())
        socket.close()
        assertTrue(socket.frames.tryReceive().isFailure)
        val closed = WatchPartyTransport.Socket()
        val terminal = SessionValues.event("room-closed", 2).toString()
        closed.receive(SessionValues.event("sealed", 1, "old").toString())
        closed.receive(terminal)
        closed.close()
        assertEquals(terminal, closed.terminalFrame())
        assertTrue(closed.frames.tryReceive().isFailure)
    }

    @Test fun namedMessagesStillNeedConsentOwnerPrivacyEchoThrottleAndTheActivePhone() = runCase { h ->
        val socket = h.connect(false, self)
        val before = h.chat().ticket
        assertFalse(h.session.sendChat(before, "Hello", "Sam"))
        h.enable(socket)
        val on = h.chat().ticket
        assertFalse(h.session.sendChat(before, "Hello", "Sam"))
        assertFalse(h.session.sendChat(on, "Hello", "Host"))
        assertFalse(h.session.sendChat(on, "Hello", h.auth.profile))
        assertFalse(h.session.sendChat(on, h.auth.profile, "Sam"))
        assertFalse(h.session.sendChat(on, h.link(), "Sam"))
        assertFalse(h.session.sendChat(on, "  ", "Sam"))
        assertFalse(h.session.sendChat(on, "🍿".repeat(60), "Sam"))
        assertTrue(h.session.sendChat(on, " Ready! ", "Sam"))
        val frame = socket.sent.last()
        assertEquals(setOf("kind", "seq", "ciphertext"), frame.keys().asSequence().toSet())
        assertEquals(1L, frame.getLong("seq"))
        assertTrue(h.chat().lines.isEmpty())
        assertFalse(h.session.sendChat(on, "Another", "Lee"))
        socket.frame(JSONObject(frame.toString()).put("kind", "chat.message").put("sender", self))
        h.pump()
        val held = h.chat().lines.single()
        assertEquals("【Sam】  Ready! ", held.text)
        assertTrue(held.mine)
        h.session.pauseChat()
        assertEquals("", held.text)
        assertFalse(h.session.sendChat(on, "Late", "Sam"))
    }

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
            assertFalse(tv.session.sendChat(tv.chat().ticket, "Read only", "Sam"))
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
