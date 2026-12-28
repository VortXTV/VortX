package com.vortx.android.party

import android.os.Looper
import android.os.SystemClock
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.sync.WatchPartyAuthSnapshot
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.util.UUID

// Each reservation can cost two frames. Leave room for renewals and challenges in the 20/10s limit.
private const val MAX_RESERVATIONS = 6
private const val RESERVATION_WINDOW_MS = 10_200L
private const val INVITE_MS = 1_800_000L

internal interface WatchPartyAuthAuthority {
    fun capture(): WatchPartyAuthSnapshot?
    fun isCurrent(snapshot: WatchPartyAuthSnapshot): Boolean
}
internal class ManagerWatchPartyAuthAuthority(private val manager: VortXSyncManager) : WatchPartyAuthAuthority {
    override fun capture() = manager.captureWatchPartyAuth()
    override fun isCurrent(snapshot: WatchPartyAuthSnapshot) = manager.isCurrentWatchPartyAuth(snapshot)
}

/** Player callbacks are valid only while this exact mount is attached to the room. */
internal class WatchPartyPlayer(
    val owner: () -> WatchPartyOwnerStamp?,
    val snapshot: () -> WatchPartyWire.Control?,
    val apply: (WatchPartyWire.Control, WatchPartyApplyPermit, WatchPartyClientPolicy) -> Boolean,
    val phone: (WatchPartyOwnerStamp, String) -> Boolean,
    val waiting: (Boolean) -> Unit,
) {
    var tv: (WatchPartyOwnerStamp) -> WatchPartyPhone.TV? = { null }
}

internal enum class PartyStage { BROWSING, SELECTING, WATCHING }

/** Display information only. No position, command, pending seek or reusable permit. */
internal data class PartyPresence(val stage: PartyStage = PartyStage.BROWSING,
    val mediaId: String = WatchPartyWire.LOBBY, val selection: WatchPartyWire.Selection? = null) {
    override fun toString() = "PartyPresence($stage)"
}

/**
 * One ephemeral room per foreground viewer. Every state mutation is Main-serialized; auth, owner, socket,
 * and operation identity are rechecked after suspension. A failed transport requires an explicit fresh
 * join: a socket reconnect never inherits sequence, key application authority, or an old pending permit.
 */
internal class WatchPartyClientSession(
    private val authAuthority: WatchPartyAuthAuthority,
    private val currentOwner: () -> WatchPartyOwnerStamp?,
    /** Must synchronously consume under the real player-owner monitor, then mutate without suspending. */
    private val apply: (WatchPartyWire.Control, WatchPartyApplyPermit, WatchPartyClientPolicy) -> Boolean,
    private val now: () -> Long = SystemClock::elapsedRealtime,
    private val wallTime: () -> Long = System::currentTimeMillis,
    private val hosts: WatchPartyHostStore? = null,
    private val transport: WatchPartyServiceTransport = WatchPartyTransport(),
    private val assertMainThread: () -> Unit = {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Party state requires the main thread" }
    },
    private val currentLeaderControl: () -> WatchPartyWire.Control? = { null },
    private val chatAccess: (WatchPartyOwnerStamp) -> WatchPartyChat.Access? = { null },
    private val search: WatchPartySearch? = null,
    private val phoneControl: (WatchPartyOwnerStamp, String) -> Boolean = { _, _ -> false },
) {
    constructor(sync: VortXSyncManager, hosts: WatchPartyHostStore, currentOwner: () -> WatchPartyOwnerStamp?,
        apply: (WatchPartyWire.Control, WatchPartyApplyPermit, WatchPartyClientPolicy) -> Boolean,
        currentLeaderControl: () -> WatchPartyWire.Control?,
        chatAccess: (WatchPartyOwnerStamp) -> WatchPartyChat.Access?,
        phoneControl: (WatchPartyOwnerStamp, String) -> Boolean) : this(
            ManagerWatchPartyAuthAuthority(sync), currentOwner, apply, currentLeaderControl = currentLeaderControl,
            chatAccess = chatAccess, hosts = hosts, phoneControl = phoneControl)

    enum class ResumeNotice { BUSY, ENDED, RESUMED }
    enum class EndNotice { PENDING, CONFIRMED, UNCONFIRMED }
    data class UiState(val phase: Phase = Phase.IDLE, val members: Int = 0, val leader: Boolean = false,
        val canShare: Boolean = false, val refreshingInvite: Boolean = false, val inviteFailed: Boolean = false,
        val resumeNotice: ResumeNotice? = null, val canTakeBreak: Boolean = false, val endNotice: EndNotice? = null) {
        enum class Phase { IDLE, CONNECTING, CONNECTED, CLOSED, FAILED }
        val followingHost: Boolean get() = phase == Phase.CONNECTED && !leader
    }
    private data class Member(val room: String, val id: String, val capability: String, val leader: Boolean) {
        fun body() = JSONObject().put("memberId", id).put("capability", capability)
        override fun toString() = "PartyMembership(redacted)"
    }
    private data class Challenge(val nonce: String, val startedAt: Long, val bootstrap: Boolean, val completion: CompletableDeferred<WatchPartyProof>)
    private data class Reservation(val id: String, val room: String, val term: Long, val sequence: Long)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val outgoing = Mutex()
    private val mutableState = MutableStateFlow(UiState())
    val state = mutableState.asStateFlow()
    private val mutablePresence = MutableStateFlow(PartyPresence())
    val presence = mutablePresence.asStateFlow()
    private var player: WatchPartyPlayer? = null
    private var boundPlayer: WatchPartyOwnerStamp? = null
    private val mutableLocalTiming = MutableStateFlow<WatchPartyLocalTiming?>(null)
    val localTiming = mutableLocalTiming.asStateFlow()
    private var publicationEpoch = Any()
    private var hostChoice = WatchPartyWire.browse
    private val lobby get() = owner?.titleToken == WatchPartyWire.LOBBY
    private val mutableChat = MutableStateFlow<WatchPartyChat.View?>(null)
    val chat = mutableChat.asStateFlow()
    private var conversation: WatchPartyChat? = null
    private val mutablePhone = MutableStateFlow<WatchPartyPhone.View?>(null)
    val phone = mutablePhone.asStateFlow()
    private var phoneBridge: WatchPartyPhone? = null
    private var operation = UUID.randomUUID()
    private var work: Job? = null
    private var reader: Job? = null
    private var watchdog: Job? = null
    private var socket: WatchPartySocket? = null
    private var auth: WatchPartyAuthSnapshot? = null
    private var owner: WatchPartyOwnerStamp? = null
    private var member: Member? = null
    private var key: ByteArray? = null
    private var invitation: WatchPartyInvite? = null
    private var inviteDeadline = 0L
    private var roomDeadline = Long.MAX_VALUE
    private var roomExpiresAtMs = Long.MAX_VALUE
    private var hostTicket: WatchPartyHostStore.Ticket? = null
    private var invitationWork: Job? = null
    private var policy: WatchPartyClientPolicy? = null
    private var challenge: Challenge? = null
    private var reservation: CompletableDeferred<Reservation>? = null
    private var renewal: CompletableDeferred<Long>? = null
    private var renewalAfterSequence = 0L
    private var refresh = WatchPartyRefreshLedger()
    private var retiredNonces = WatchPartyRetiredNonces()
    private var connectedSeen = false
    private var memberCount = 0
    private var pendingControl: WatchPartyWire.Control? = null
    private var controlDrain: Job? = null
    private val recentReservations = ArrayDeque<Long>(MAX_RESERVATIONS)
    private var lastReadySequence = 0L
    private var lastReservationSupersessionSequence = 0L
    private var coveredReadySequence = 0L
    private data class Publication(val grant: Reservation, val ciphertext: String,
        val completion: CompletableDeferred<Boolean>, var supersededByMetadata: Boolean = false)
    private var publication: Publication? = null

    private suspend fun available(): Boolean = try {
        transport.available()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        false
    }

    /** The UI holds only an opaque, single-use reference. The parsed key never enters saved state. */
    class InviteReview

    // A panel may still be composed when the device hides parties. Erase drafts in the same turn.
    private val drafts = mutableSetOf<InviteDraft>()

    /** One editor lifetime, captured before the first paste. No room request until explicit confirmation. */
    inner class InviteDraft {
        private val originalOperation = operation
        private val originalAuth = authAuthority.capture()
        private val originalOwner = currentOwner()
        private var pending: WatchPartyInvite? = null
        private var pairing: WatchPartyHandoff? = null
        private var restore: WatchPartyHostStore.Ticket? = null
        private var review: InviteReview? = null
        private var reviewedAt = 0L
        private var closed = false

        init {
            if (scope.isActive) drafts.add(this) else closed = true
        }

        fun current(): Boolean {
            main()
            val time = now()
            val valid = !closed && scope.isActive && operation == originalOperation &&
                mutableState.value.endNotice != EndNotice.PENDING &&
                mutableState.value.phase != UiState.Phase.CONNECTING && mutableState.value.phase != UiState.Phase.CONNECTED &&
                originalAuth != null && originalOwner != null &&
                originalOwner.accountId == originalAuth.accountId && originalOwner.profileId == originalAuth.profileId &&
                originalOwner.ownerEpoch == originalAuth.ownerEpoch && authAuthority.isCurrent(originalAuth) &&
                currentOwner() == originalOwner && (review == null || time >= reviewedAt && time - reviewedAt < 120_000)
            if (!valid) close()
            return valid
        }

        // Opening this panel is the only speculative call. It carries no credentials or media.
        suspend fun available(): Boolean = current() && this@WatchPartyClientSession.available() && current()

        fun canPairByPhone(): Boolean = current() &&
            originalOwner?.let(chatAccess)?.device == WatchPartyChat.Device.TV

        /** Only an explicit TV action can start polling. No account, code or key goes into a query. */
        suspend fun pairByPhone(showCode: (String) -> Unit): InviteReview? {
            if (pairing != null || review != null || !canPairByPhone()) return null
            val original = originalAuth ?: return null
            val viewer = originalOwner ?: return null
            val grant = chatAccess(viewer)?.takeIf { it.device == WatchPartyChat.Device.TV } ?: return null
            val handoff = WatchPartyHandoff()
            pairing = handoff
            try {
                if (!available()) return null
                val started = now()
                var last = started
                fun live(): Boolean {
                    val time = now()
                    if (time < last || time - started >= 120_000) return false
                    last = time
                    return pairing === handoff && current() && chatAccess(viewer) == grant
                }
                return withTimeoutOrNull(120_000) {
                    if (!live()) return@withTimeoutOrNull null
                    val box = transport.post("/handoff", original.bearer, JSONObject())
                    if (!live() || box == null) return@withTimeoutOrNull null
                    showCode(handoff.begin(box))
                    repeat(29) {
                        delay(4_000)
                        if (!live()) return@withTimeoutOrNull null
                        val envelope = transport.post("/handoff/read", original.bearer, handoff.readBody())
                        if (!live()) return@withTimeoutOrNull null
                        if (envelope != null) return@withTimeoutOrNull reviewInvite(handoff.open(envelope))
                    }
                    null
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                return null
            } finally {
                handoff.close()
                if (pairing === handoff) pairing = null
            }
        }

        fun cancelPairing() {
            main()
            pairing?.close()
            pairing = null
        }

        fun preview(raw: String): InviteReview? {
            if (!current() || pairing != null) return null
            return reviewInvite(WatchPartyInvite.parse(raw))
        }

        private fun reviewInvite(invite: WatchPartyInvite?): InviteReview? {
            pending?.erase()
            review = null
            pending = invite
            if (pending == null) return null
            // Limit consent on this device to two minutes. The service enforces the invite's own expiry.
            reviewedAt = now()
            return InviteReview().also { review = it }
        }

        fun canResume(): Boolean {
            if (!current() || pairing != null || review != null) return false
            val current = hosts?.find(originalOwner ?: return false) ?: return false
            if (restore == null) restore = current
            return current === restore
        }

        fun resume(): Boolean {
            if (!canResume()) return false
            val promised = restore ?: return false
            close()
            start(null, originalAuth, originalOwner, promised)
            return true
        }

        fun create(): Boolean {
            if (!current() || pairing != null || review != null) return false
            close()
            start(null, originalAuth, originalOwner)
            return true
        }

        fun confirm(ticket: InviteReview): Boolean {
            if (ticket !== review || !current()) return false
            val invite = pending ?: return false
            pending = null
            close()
            start(invite, originalAuth, originalOwner)
            return true
        }

        fun close() {
            main()
            closed = true
            drafts.remove(this)
            restore = null
            cancelPairing()
            pending?.erase()
            pending = null
            review = null
        }
    }

    fun create() {
        main()
        start(null, authAuthority.capture(), currentOwner())
    }
    private fun start(invite: WatchPartyInvite?, auth: WatchPartyAuthSnapshot?, owner: WatchPartyOwnerStamp?,
        restore: WatchPartyHostStore.Ticket? = null) {
        main()
        if (!scope.isActive) { invite?.erase(); return }
        invalidate(UiState.Phase.IDLE)
        // Never recapture a replacement viewer on behalf of the person who accepted an invite.
        if (auth == null || owner == null || owner.accountId != auth.accountId || owner.profileId != auth.profileId ||
            owner.ownerEpoch != auth.ownerEpoch || !authAuthority.isCurrent(auth) || currentOwner() != owner) {
            invite?.erase(); mutableState.value = UiState(UiState.Phase.FAILED); return
        }
        this.auth = auth; this.owner = owner
        val op = operation
        mutableState.value = UiState(UiState.Phase.CONNECTING, leader = invite == null)
        // Covers setup HTTP as well as a live socket. Cancellation cancels actual OkHttp calls.
        watchdog = scope.launch {
            while (isActive && operation == op) {
                delay(250)
                if (!roomLive()) hosts?.forget(hostTicket)
                if (!owned(op)) { invalidateIfCurrent(op, UiState.Phase.CLOSED); break }
                if (invitation != null && now() >= inviteDeadline) {
                    invitation?.erase(); invitation = null
                    mutableState.value = mutableState.value.copy(canShare = false)
                }
                val p = policy
                if (p != null && (!p.observe(now()) || (p.anchored && !p.live(now())))) {
                    invalidateIfCurrent(op, UiState.Phase.CLOSED); break
                }
                conversation?.update()
                if (lobby && state.value.phase == UiState.Phase.CONNECTED) refreshPlayer()
            }
        }
        work = scope.launch {
            try {
                ensure(op)
                check(available())
                ensure(op)
                // A resume never imports a previous key, member capability, or sequence.
                if (restore != null) check(invite == null && hosts?.find(owner) === restore)
                val roomKey = invite?.copyKey() ?: WatchPartyWire.roomKey()
                key = roomKey
                val creationStarted = now()
                val receipt = when {
                    invite != null -> post("/${invite.roomId}/join", JSONObject().put("inviteCode", invite.inviteCode), op)
                    restore != null -> post("/resume", JSONObject().put("hostHandle", restore.handle), op)
                    else -> post("", JSONObject(), op)
                }
                ensure(op)
                val roomId = receipt.opaqueString("roomId")
                require(invite == null || roomId == invite.roomId)
                val leader = invite == null
                val memberId = receipt.opaqueString(if (leader) "leaderId" else "id")
                if (!leader) require(receipt.strictString("role") == "member" && receipt.strictLong("incarnation") == 1L)
                val member = Member(roomId, memberId, receipt.opaqueString("capability"), leader)
                this@WatchPartyClientSession.member = member
                val snapshot = receipt.getJSONObject("snapshot")
                roomExpiresAtMs = snapshot.strictLong("expiresAtMs")
                val remaining = roomExpiresAtMs - wallTime()
                require(remaining > 0)
                roomDeadline = minOf(Math.addExact(creationStarted, PARTY_DAY_MS),
                    Math.addExact(now(), remaining.coerceAtMost(PARTY_DAY_MS)))
                val handle = if (leader) receipt.strictString("hostHandle").also {
                    require(WatchPartyWire.opaque(it, 32, 32))
                } else null
                if (restore != null) {
                    check(hosts?.find(owner) === restore && handle == restore.handle &&
                        roomExpiresAtMs == restore.expiresAtMs)
                }
                if (leader) {
                    inviteDeadline = minOf(creationStarted + INVITE_MS, roomDeadline)
                    invitation = WatchPartyInvite.make(roomId, receipt.opaqueString("inviteCode"), roomKey)
                }
                invite?.erase()
                val p = WatchPartyClientPolicy(owner, UUID.randomUUID().toString(), snapshot.opaqueString("roomGeneration"),
                    snapshot.strictLong("leaderTerm"), snapshot.strictLong("serverSequence"), now())
                require(snapshot.strictLong("leaseRemainingMs") in 1000..30_000)
                policy = p
                memberCount = snapshot.strictLong("memberCount").also { require(it in 1..64) }.toInt()
                val ticket = post("/$roomId/ticket", member.body(), op).opaqueString("ticket")
                ensure(op)
                val connected = transport.open(roomId, ticket)
                socket = connected
                withTimeout(8_000) { connected.ready.await() }
                ensure(op, connected)
                reader = scope.launch { readFrames(op, connected) }
                // Establish a nonce-bound sequence only after this actual socket is open.
                prove(op, connected, bootstrap = true)
                ensure(op, connected)
                if (refresh.needsRefresh) refreshAndProve(op, connected)
                ensure(op, connected)
                if (restore != null) check(hosts?.find(owner) === restore)
                if (handle != null) hostTicket = restore ?: hosts?.save(owner, handle, roomExpiresAtMs)
                mutableState.value = UiState(UiState.Phase.CONNECTED, memberCount, leader, leader && now() < inviteDeadline,
                    resumeNotice = if (restore != null) ResumeNotice.RESUMED else null, canTakeBreak = hostTicket != null)
                conversation?.update()
                if (lobby) {
                    refreshPlayer()
                    if (!leader) observeGuest()
                }
                if (leader && lastReadySequence > coveredReadySequence) beginControlDrain(op, connected)
                while (isActive) {
                    delay(WatchPartyClientPolicy.refreshDelay(now(), p.deadline))
                    outgoing.withLock {
                        ensure(op, connected)
                        require(p.live(now()))
                        if (leader) {
                            check(renewal == null)
                            renewalAfterSequence = p.sequence
                            val wait = CompletableDeferred<Long>(); renewal = wait
                            connected.send(JSONObject().put("kind", "renew"))
                            withTimeout(5_000) { wait.await() }
                            ensure(op, connected)
                        }
                        refreshAndProve(op, connected)
                    }
                }
            } catch (failure: WatchPartyResumeRejected) {
                invite?.erase()
                if (owned(op) && restore != null) {
                    if (failure.status == 410) hosts?.forget(restore)
                    invalidate(UiState.Phase.FAILED)
                    mutableState.value = UiState(UiState.Phase.FAILED,
                        resumeNotice = if (failure.status == 409) ResumeNotice.BUSY else ResumeNotice.ENDED)
                } else invalidateIfCurrent(op, UiState.Phase.CLOSED)
            } catch (failure: CancellationException) {
                invite?.erase()
                if (operation == op) invalidateIfCurrent(op, UiState.Phase.CLOSED)
                throw failure
            } catch (_: Exception) {
                invite?.erase(); invalidateIfCurrent(op, UiState.Phase.FAILED)
            }
        }
    }
    private suspend fun refreshAndProve(op: UUID, connected: WatchPartySocket) {
        do {
            val obligation = refresh.beginRefresh()
            val member = member ?: error("Party ended")
            val p = policy ?: error("Party ended")
            val deadline = p.deadline
            val path = "/${member.room}/renew"
            try {
                post(path, member.body(), op)
            } catch (_: WatchPartyTransientFailure) {
                // Never refresh another viewer or use the HTTP response to extend a socket proof.
                ensure(op, connected)
                check(p.live(now()) && deadline - now() > 1_250)
                delay(250)
                ensure(op, connected)
                val remaining = deadline - now()
                check(policy === p && p.deadline == deadline && p.live(now()) && remaining > 1_000)
                withTimeout(minOf(8_000L, remaining - 1)) { post(path, member.body(), op) }
            }
            ensure(op, connected)
            check(policy === p && p.live(now()))
            refresh.completeRefresh(obligation)
            // Do not adopt the HTTP snapshot as sequence/lease authority. Only a nonce proof from
            // this actual ordered socket can extend the local deadline, anchored to request start.
            prove(op, connected, bootstrap = false)
            ensure(op, connected)
            // A lease event during member-renew/proof creates a new obligation, never cleared by
            // an older completion. Repeat before normal cadence, including for guests.
        } while (refresh.needsRefresh)
    }
    private suspend fun prove(op: UUID, connected: WatchPartySocket, bootstrap: Boolean) {
        ensure(op, connected)
        check(challenge == null)
        val started = now(); val nonce = WatchPartyWire.randomToken()
        val waitMs = if (bootstrap) 5_000L else {
            val current = checkNotNull(policy)
            check(current.live(started))
            minOf(5_000L, current.deadline - started)
        }
        val pending = Challenge(nonce, started, bootstrap, CompletableDeferred()); challenge = pending
        connected.send(JSONObject().put("kind", "lease.challenge").put("nonce", nonce))
        withTimeout(waitMs) { pending.completion.await() }
        ensure(op, connected)
    }
    private suspend fun readFrames(op: UUID, connected: WatchPartySocket) {
        try {
            for (text in connected.frames) {
                connected.consumed(text)
                if (!connected.isActive()) {
                    invalidateIfCurrent(op, UiState.Phase.CLOSED, text)
                    return
                }
                ensure(op, connected)
                val value = try { JSONObject(text) } catch (failure: Exception) {
                    if (text.startsWith("{\"kind\":\"chat.")) continue
                    throw failure
                }
                val kind = value.opt("kind") as? String
                // All optional frames are flat with colon-free scalar values. Android's
                // JSONObject can collapse duplicated consent or sequence fields.
                if (kind?.startsWith("chat.") == true && text.count { it == ':' } != value.length()) continue
                when (kind) {
                    "connected" -> {
                        require(!connectedSeen)
                        require(value.strictString("role") == if (member?.leader == true) "leader" else "member")
                        val p = policy ?: error("Party ended")
                        require(p.connectedBaseline(value.opaqueString("roomGeneration"), value.strictLong("leaderTerm"),
                            value.strictLong("serverSequence"), now()))
                        connectedSeen = true
                        val sender = value.opt("chatId") as? String
                        if (sender != null && WatchPartyWire.opaque(sender, 24, 24)) {
                            offerChat(sender, op, connected, p, value.opt("chatPhone") == true)
                        }
                    }
                    "chat.state", "chat.message" -> conversation?.receive(value)
                    "chat.phone.ticket", "chat.phone.pending", "chat.phone.on", "chat.phone.control", "chat.phone.off" ->
                        phoneBridge?.receive(value)
                    "lease.proof" -> {
                        require(connectedSeen)
                        val nonce = value.opaqueString("nonce")
                        val waiting = challenge
                        if (waiting == null || waiting.nonce != nonce) {
                            require(retiredNonces.contains(nonce))
                            continue // only a bounded, explicitly retired duplicate can be ignored
                        }
                        require(!waiting.completion.isCompleted)
                        val proof = WatchPartyProof(nonce, value.opaqueString("roomGeneration"),
                            value.strictLong("leaderTerm"), value.strictLong("serverSequence"), value.strictLong("leaseRemainingMs"))
                        val p = policy ?: error("Party ended")
                        require(p.acceptProof(proof, nonce, waiting.startedAt, now(), waiting.bootstrap))
                        retire(nonce); challenge = null
                        waiting.completion.complete(proof)
                    }
                    "reservation" -> {
                        val waiting = reservation ?: error("Unsolicited reservation")
                        require(!waiting.isCompleted)
                        waiting.complete(Reservation(value.opaqueString("reservationId"), value.opaqueString("roomGeneration"),
                            value.strictLong("leaderTerm"), value.strictLong("serverSequence")))
                    }
                    "error" -> {
                        val waiting = publication
                        val p = policy
                        require(value.strictString("code") == "stale-reservation" && waiting != null &&
                            waiting.supersededByMetadata && p != null && p.sequence >= waiting.grant.sequence &&
                            lastReservationSupersessionSequence >= waiting.grant.sequence)
                        publication = null
                        waiting.completion.complete(false)
                    }
                    null -> acceptEvent(value, op, connected)
                    else -> if (!kind.startsWith("chat.")) error("Unsupported party message")
                }
            }
            invalidateIfCurrent(op, UiState.Phase.CLOSED)
        } catch (failure: CancellationException) {
            invalidateIfCurrent(op, UiState.Phase.CLOSED)
            throw failure
        } catch (_: Exception) { invalidateIfCurrent(op, UiState.Phase.FAILED) }
    }

    private fun offerChat(sender: String, op: UUID, connected: WatchPartySocket,
                          p: WatchPartyClientPolicy, phoneOffered: Boolean) {
        val original = owner ?: return
        val roomKey = key ?: return
        fun live(): Boolean = mutableState.value.phase == UiState.Phase.CONNECTED &&
            operation == op && socket === connected && connected.isOpen() && owned(op) && policy === p &&
            p.anchored && !p.cancelled && now() in p.lastTime until p.deadline
        conversation = WatchPartyChat(sender, p.room, roomKey, original, now,
            access = { runCatching { if (live()) chatAccess(original) else null }.getOrNull() },
            send = { frame ->
                check(live())
                if (frame.opt("enabled") != false) check(conversation?.admitted() == true)
                connected.send(frame)
            },
            show = {
                mutableChat.value = it
                phoneBridge?.update()
            })
        val originalMember = member ?: return
        if (!phoneOffered) return
        fun activeChat(): Any? {
            val view = mutableChat.value ?: return null
            if (view.mode != WatchPartyChat.Mode.ON || !live() || member !== originalMember ||
                originalMember.leader != mutableState.value.leader || owner != original ||
                conversation?.visible(view) != true) return null
            return view.ticket
        }
        val tvHost = lobby && originalMember.leader &&
            runCatching { chatAccess(original)?.device == WatchPartyChat.Device.TV }.getOrDefault(false)
        fun readTV(): WatchPartyPhone.TV? {
            val stamp = boundPlayer ?: return null
            if (!tvHost || !activeRoom() || activeChat() == null || mutableChat.value?.device != WatchPartyChat.Device.TV ||
                stamp != playerOwner()) return null
            return player?.tv?.invoke(stamp)
        }
        phoneBridge = WatchPartyPhone(originalMember.room, p.room, roomKey, originalMember.leader, now,
            access = ::activeChat,
            send = { frame ->
                check(live() && member === originalMember)
                if (frame.opt("kind") != "chat.phone.cancel") check(activeChat() != null)
                connected.send(frame)
            },
            control = { command ->
                originalMember.leader && activeChat() != null && if (lobby) {
                    val stamp = boundPlayer
                    stamp != null && stamp == playerOwner() && player?.phone?.invoke(stamp, command) == true
                } else phoneControl(original, command)
            },
            show = { mutablePhone.value = it }, tv = if (tvHost) ::readTV else null)
    }

    fun openPhone(ticket: Any): Boolean { main(); return phoneBridge?.open(ticket) == true }
    fun approvePhone(ticket: Any, controls: Boolean): Boolean {
        main()
        if (controls && !canControlPhone()) return false
        return phoneBridge?.approve(ticket, controls) == true
    }
    // A host can approve playback while browsing. Only a currently bound player can act on a command.
    fun canControlPhone(): Boolean = member?.leader == true && activeRoom() && (!lobby || boundPlayer == playerOwner())
    fun disconnectPhone(ticket: Any): Boolean { main(); return phoneBridge?.disconnect(ticket) == true }
    fun dismissPhoneSetup() { main(); phoneBridge?.dismissSetup() }

    fun chatVisible(view: WatchPartyChat.View): Boolean { main(); return conversation?.visible(view) == true }
    fun setChat(ticket: Any, enabled: Boolean) { main(); conversation?.set(ticket, enabled) }
    fun sendChat(ticket: Any, text: String, nickname: String? = null): Boolean {
        main()
        return conversation?.write(ticket, text, nickname) == true
    }
    fun sendRequest(ticket: Any, text: String, nickname: String? = null): Boolean {
        main()
        return state.value.followingHost && activeRoom() && sendChat(ticket, text, nickname)
    }
    fun pauseChat() { main(); conversation?.pause() }

    private fun acceptEvent(value: JSONObject, op: UUID, connected: WatchPartySocket) {
        ensure(op, connected)
        val p = policy ?: error("Party ended")
        require(connectedSeen)
        val type = value.strictString("type")
        if (type == "room-closed") {
            require(confirmEnd(op, connected, value))
            return
        }
        require(type in setOf("sealed", "member-joined", "member-ready", "member-left", "lease-renewed"))
        val room = value.opaqueString("roomGeneration"); val term = value.strictLong("leaderTerm")
        val sequence = value.strictLong("serverSequence")
        val count = value.strictLong("memberCount"); require(count in 1..64)
        memberCount = count.toInt()
        if (!p.anchored) {
            require(p.bootstrapEvent(room, term, sequence, now()))
            if (type == "lease-renewed") refresh.leaseObserved(sequence)
            if (type == "member-ready") lastReadySequence = maxOf(lastReadySequence, sequence)
            if (type == "member-ready" || type == "member-joined" || type == "lease-renewed") lastReservationSupersessionSequence = maxOf(lastReservationSupersessionSequence, sequence)
            return // Never apply pre-proof controls or accept an event as lease authority.
        }
        require(p.admitEvent(room, term, sequence, now()))
        mutableState.value = mutableState.value.copy(members = count.toInt())
        when (type) {
            "lease-renewed" -> {
                lastReservationSupersessionSequence = maxOf(lastReservationSupersessionSequence, sequence)
                publication?.takeIf { it.grant.sequence <= sequence }?.supersededByMetadata = true
                refresh.leaseObserved(sequence)
                renewal?.let { waiting ->
                    require(sequence > renewalAfterSequence && !waiting.isCompleted)
                    renewal = null; waiting.complete(sequence)
                }
            }
            "member-joined" -> {
                lastReservationSupersessionSequence = maxOf(lastReservationSupersessionSequence, sequence)
                publication?.takeIf { it.grant.sequence <= sequence }?.supersededByMetadata = true
            }
            "member-ready" -> {
                lastReservationSupersessionSequence = maxOf(lastReservationSupersessionSequence, sequence)
                lastReadySequence = maxOf(lastReadySequence, sequence)
                publication?.takeIf { it.grant.sequence <= sequence }?.supersededByMetadata = true
                if (member?.leader == true) {
                    // Current playback is sampled only after this ordered ready event. Coalesce ready
                    // bursts; every fresh successful snapshot covers all ready events seen before it.
                    pendingControl = null
                    beginControlDrain(op, connected)
                }
            }
            "sealed" -> {
                val roomKey = key ?: error("Party ended")
                val control = WatchPartyWire.open(value.strictString("ciphertext"), roomKey, room, term, sequence)
                if (!lobby) require(control.playback && control.mediaId == owner?.titleToken)
                // A leader has already performed its own local command. Receiving its sealed echo
                // advances the sequence but cannot seek again or fight playback intent.
                if (member?.leader == true) {
                    publication?.let { waiting ->
                        require(!waiting.supersededByMetadata && waiting.grant.sequence == sequence && waiting.ciphertext == value.strictString("ciphertext"))
                        publication = null
                        waiting.completion.complete(true)
                    }
                } else if (lobby) {
                    // The sequenced state is admitted even without a mounted player. No pending
                    // command survives a source change: a fresh heartbeat is required for that load.
                    // The authenticated sequence was consumed above. A valid digest alone cannot
                    // bind a different movie/episode to a card, lookup or a mounted player.
                    if (control.selection != null && control.localTarget() == null) {
                        show(WatchPartyWire.browse)
                        player?.waiting?.invoke(true)
                        return
                    }
                    show(control)
                    refreshPlayer()
                    val target = player
                    if (target == null || !control.playback || boundPlayer?.titleToken != control.mediaId) {
                        target?.waiting?.invoke(true)
                        return
                    }
                    val permit = p.permit(control, now()) ?: return
                    ensure(op, connected)
                    if (target === player && playerOwner() == permit.owner && target.apply(control, permit, p) &&
                        target === player && playerOwner() == permit.owner) target.waiting(false)
                } else {
                    val permit = p.permit(control, now()) ?: error("Expired party control")
                    ensure(op, connected)
                    require(apply(control, permit, p))
                }
            }
        }
    }
    fun activeRoom(): Boolean = state.value.phase == UiState.Phase.CONNECTED &&
        owned(operation) && socket?.isOpen() == true && policy?.live(now()) == true

    private fun playerOwner(): WatchPartyOwnerStamp? {
        val viewer = owner ?: return null
        return player?.owner?.invoke()?.takeIf { it.sameViewer(viewer) && it.titleToken != WatchPartyWire.LOBBY }
    }

    // A UI edit never reuses a host sample or permit. Only an attended, admitted frame
    // consumes the tighter tolerance, even if it arrives while this panel is closed.
    private fun followingPlayer(owner: WatchPartyOwnerStamp) = state.value.followingHost &&
        boundPlayer == owner && playerOwner() == owner && presence.value.stage == PartyStage.WATCHING &&
        presence.value.mediaId == owner.titleToken && activeRoom()

    fun timingApplied(owner: WatchPartyOwnerStamp, sample: WatchPartyLocalTiming?) {
        main()
        if (mutableLocalTiming.value !== sample || !followingPlayer(owner)) return
        mutableLocalTiming.value = sample?.applied() ?: WatchPartyLocalTiming()
    }

    fun adjustTiming(id: Any, edit: WatchPartyLocalTiming.Edit) {
        main()
        val sample = mutableLocalTiming.value ?: return
        val owner = boundPlayer ?: return
        if (sample.id === id && followingPlayer(owner)) mutableLocalTiming.value = sample.edit(edit)
    }

    fun attach(next: WatchPartyPlayer) {
        main()
        if (player === next) return
        player?.waiting?.invoke(false)
        player = next
        refreshPlayer(replaced = true)
    }

    fun detach(retiring: WatchPartyPlayer) {
        main()
        if (player !== retiring) return
        player = null
        retiring.waiting(false)
        refreshPlayer(replaced = true)
    }

    /** Replace the player synchronously. Only a completed pairing follows the party across loads. */
    fun refreshPlayer(replaced: Boolean = false) {
        if (!lobby || state.value.phase != UiState.Phase.CONNECTED) return
        val next = playerOwner()
        if (!replaced && boundPlayer == next) return
        phoneBridge?.dismissSetup()
        phoneBridge?.forgetTV()
        publicationEpoch = Any()
        mutableLocalTiming.value = null
        boundPlayer = next
        policy?.bindPlayer(next)
        if (state.value.followingHost) player?.waiting?.invoke(true)
        if (member?.leader == true && activeRoom()) {
            if (next != null) hostChoice = WatchPartyWire.browse
            publishSnapshot()
        }
    }

    private fun show(control: WatchPartyWire.Control) {
        val stage = when (control.action) {
            "browse" -> PartyStage.BROWSING
            "select" -> PartyStage.SELECTING
            else -> PartyStage.WATCHING
        }
        if (!control.playback || boundPlayer?.titleToken != control.mediaId) mutableLocalTiming.value = null
        mutablePresence.value = PartyPresence(stage, control.mediaId, control.selection)
        if (state.value.followingHost) observeGuest()
    }

    fun observeGuest() {
        val op = operation
        search?.observe(presence.value, now) {
            op == operation && state.value.followingHost && activeRoom() && owner?.let(chatAccess) != null
        }
    }

    fun pauseGuestLookup() = search?.pause()

    /** Only an explicit host action can announce a detail page. Browsing never sends a preview. */
    fun chooseForParty(choice: WatchPartyWire.Control): Boolean {
        main()
        if (!activeRoom() || !lobby || member?.leader != true || player != null ||
            choice.action != "select" || choice.positionMs != 0L || choice.selection?.valid() != true ||
            choice.selection.match != null || choice.localTarget() == null) return false
        hostChoice = choice
        publicationEpoch = Any()
        publishSnapshot()
        return true
    }

    fun browse() {
        main()
        if (!activeRoom() || !lobby || member?.leader != true || player != null || hostChoice == WatchPartyWire.browse) return
        hostChoice = WatchPartyWire.browse
        publicationEpoch = Any()
        publishSnapshot()
    }

    private fun snapshot(): WatchPartyWire.Control? {
        if (!lobby) return currentLeaderControl()
        val current = playerOwner() ?: return hostChoice
        if (current != boundPlayer) return hostChoice
        return player?.snapshot?.invoke()?.takeIf {
            it.playback && it.mediaId == current.titleToken && (it.selection == null || it.localTarget() != null)
        } ?: hostChoice
    }

    private fun publishSnapshot() {
        val connected = socket ?: return
        val control = snapshot() ?: return
        show(control)
        pendingControl = control
        beginControlDrain(operation, connected)
    }

    /** User updates coalesce into one bounded slot; remote commands never echo through this seam. */
    fun publish(action: String, positionMs: Long, from: WatchPartyPlayer? = null) {
        main()
        val op = operation; val connected = socket ?: return
        val current = owner ?: return
        if (member?.leader != true || mutableState.value.phase != UiState.Phase.CONNECTED) return
        if (!owned(op)) { invalidateIfCurrent(op, UiState.Phase.CLOSED); return }
        require(action in setOf("play", "pause", "seek"))
        val position = positionMs.coerceIn(0, 86_400_000)
        pendingControl = if (lobby) {
            if (from == null || from !== player || boundPlayer == null || playerOwner() != boundPlayer) return
            val fresh = snapshot()?.takeIf { it.playback } ?: return
            fresh.copy(action = action, positionMs = position).also(::show)
        } else WatchPartyWire.Control(action, current.titleToken, position)
        beginControlDrain(op, connected)
    }
    private fun beginControlDrain(op: UUID, connected: WatchPartySocket) {
        if (controlDrain?.isActive == true || member?.leader != true) return
        controlDrain = scope.launch {
            try {
                while (pendingControl != null || lastReadySequence > coveredReadySequence) {
                    ensure(op, connected)
                    if (recentReservations.size == MAX_RESERVATIONS) {
                        val waitMs = RESERVATION_WINDOW_MS - (now() - recentReservations.first())
                        if (waitMs > 0) {
                            // Leave the renewal mutex free. New gestures only replace the pending value.
                            delay(waitMs)
                            continue
                        }
                        recentReservations.removeFirst()
                    }
                    outgoing.withLock {
                        ensure(op, connected)
                        val readyObligation = lastReadySequence
                        val needsReady = readyObligation > coveredReadySequence
                        val control = if (needsReady) snapshot().also { pendingControl = null }
                            else pendingControl.also { pendingControl = null }
                        require(control != null && (lobby || control.mediaId == owner?.titleToken))
                        val applied = publishOnce(control, op, connected, readyObligation)
                        if (applied) coveredReadySequence = maxOf(coveredReadySequence, readyObligation)
                        else pendingControl = snapshot()
                        // A stale grant or sent publish superseded by ordered readiness retries from a
                        // fresh reservation/current snapshot. It never reuses ciphertext or sequence.
                    }
                }
            } catch (failure: CancellationException) {
                invalidateIfCurrent(op, UiState.Phase.CLOSED)
                throw failure
            } catch (_: Exception) { invalidateIfCurrent(op, UiState.Phase.FAILED) }
            finally { if (operation == op) controlDrain = null }
        }
    }
    private suspend fun publishOnce(control: WatchPartyWire.Control, op: UUID,
        connected: WatchPartySocket, sampledReadySequence: Long): Boolean {
        ensure(op, connected)
        val p = policy ?: error("Party ended"); require(p.live(now()))
        val epoch = publicationEpoch
        check(reservation == null && publication == null)
        val wait = CompletableDeferred<Reservation>(); reservation = wait
        recentReservations.addLast(now())
        connected.send(JSONObject().put("kind", "reserve"))
        val grant = withTimeout(5_000) { wait.await() }
        ensure(op, connected)
        reservation = null
        require(p.live(now()) && grant.room == p.room && grant.term == p.term)
        if (grant.sequence <= p.sequence && lastReservationSupersessionSequence >= grant.sequence) return false
        require(p.sequence < MAX_SAFE_INTEGER && grant.sequence == p.sequence + 1)
        // One outstanding reservation covers a burst of scrubs. A play/pause transition still has
        // its own place in the drain, and ordered member readiness always samples the real player.
        val refreshed = when {
            lobby && (epoch !== publicationEpoch || playerOwner() != boundPlayer ||
                control.playback && control.mediaId != boundPlayer?.titleToken) ->
                snapshot().also { pendingControl = null }
            lastReadySequence > sampledReadySequence -> snapshot()
            control.action == "seek" && pendingControl?.action == "seek" -> pendingControl.also { pendingControl = null }
            else -> control
        }
        require(refreshed != null && (lobby || refreshed.mediaId == owner?.titleToken))
        if (lobby) show(refreshed)
        val ciphertext = WatchPartyWire.seal(refreshed, key ?: error("Party ended"), grant.room, grant.term, grant.sequence)
        ensure(op, connected)
        val pending = Publication(grant, ciphertext, CompletableDeferred()); publication = pending
        connected.send(JSONObject().put("kind", "publish").put("reservationId", grant.id)
            .put("roomGeneration", grant.room).put("leaderTerm", grant.term).put("serverSequence", grant.sequence).put("ciphertext", ciphertext))
        val applied = withTimeout(5_000) { pending.completion.await() }
        ensure(op, connected)
        return applied
    }
    /** A renewed invitation rotates the code only. Active guests keep their room key and socket. */
    fun newInvitation(): Boolean {
        main()
        val op = operation
        val connected = socket ?: return false
        val host = member?.takeIf { it.leader } ?: return false
        val state = mutableState.value
        val started = now()
        if (state.phase != UiState.Phase.CONNECTED || state.canShare || state.refreshingInvite ||
            started < inviteDeadline || !owned(op) || !connected.isOpen() || policy?.live(started) != true) return false
        mutableState.value = state.copy(refreshingInvite = true, inviteFailed = false)
        invitationWork = scope.launch {
            try {
                val result = post("/${host.room}/invite", host.body(), op)
                ensure(op, connected)
                val code = result.strictString("inviteCode")
                val seconds = result.strictLong("expiresIn")
                require(result.length() == 2 && WatchPartyWire.opaque(code, 32, 32) && seconds in 1..1800)
                val cutoff = minOf(Math.addExact(started, seconds * 1000), roomDeadline)
                check(now() < cutoff && policy?.live(now()) == true)
                invitation?.erase()
                invitation = WatchPartyInvite.make(host.room, code, checkNotNull(key))
                inviteDeadline = cutoff
                mutableState.value = mutableState.value.copy(canShare = true, refreshingInvite = false)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Even a 410 here can mean the live lease ended while the room remains resumable.
                if (!owned(op)) invalidateIfCurrent(op, UiState.Phase.CLOSED)
                else mutableState.value = mutableState.value.copy(refreshingInvite = false, inviteFailed = true)
            }
        }
        return true
    }

    fun takeBreak(): Boolean {
        main()
        val viewer = owner ?: return false
        val reservation = hostTicket ?: return false
        if (!owned(operation) || member?.leader != true || mutableState.value.phase != UiState.Phase.CONNECTED ||
            hosts?.find(viewer) !== reservation) return false
        invalidate(UiState.Phase.CLOSED)
        return true
    }

    fun inviteSecondsRemaining(): Int {
        main()
        val time = now()
        if (!mutableState.value.canShare || !owned(operation) || time >= inviteDeadline ||
            policy?.live(time) != true) return 0
        return ((inviteDeadline - time + 999) / 1000).toInt()
    }
    fun shareLink(): String? = if (inviteSecondsRemaining() > 0) invitation?.link() else null
    /** A guest receives its capability before it has proven socket membership. Cancel locally only. */
    fun cancelConnecting() {
        main()
        if (mutableState.value.phase == UiState.Phase.CONNECTING) invalidate(UiState.Phase.CLOSED)
    }
    fun retireFollowerForSleep(): Boolean {
        main()
        val current = mutableState.value
        if (!current.followingHost && (current.phase != UiState.Phase.CONNECTING || current.leader)) return false
        invalidate(UiState.Phase.CLOSED)
        return true
    }
    /** Only the confirmed End for everyone action may send a room-wide leave. */
    fun leave() {
        main()
        if (mutableState.value.phase != UiState.Phase.CONNECTED) {
            cancelConnecting()
            return
        }
        val leaving = member
        val original = auth
        val viewer = owner
        val saved = hostTicket
        val authorised = owned(operation) && policy?.live(now()) == true
        // Stop playback control immediately. A second, competing socket leave could consume
        // the membership before the authenticated request receives its closure receipt.
        invalidate(UiState.Phase.CLOSED)
        if (!authorised || leaving == null || original == null || viewer == null) {
            mutableState.value = UiState(UiState.Phase.CLOSED, endNotice = EndNotice.UNCONFIRMED)
            return
        }
        val ending = operation
        mutableState.value = UiState(UiState.Phase.CLOSED, endNotice = EndNotice.PENDING)
        work = scope.launch {
            fun current() = operation == ending && authAuthority.isCurrent(original) && currentOwner() == viewer
            val confirmed = try {
                val receipt = withTimeoutOrNull(8_000) {
                    if (current()) transport.post("/${leaving.room}/leave", original.bearer, leaving.body()) else null
                }
                receipt?.length() == 2 && receipt.opt("ok") == true && receipt.opt("closed") == true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { false }
            if (operation != ending) return@launch
            if (!current()) {
                mutableState.value = UiState(UiState.Phase.CLOSED)
                return@launch
            }
            if (confirmed) hosts?.forget(saved)
            mutableState.value = UiState(UiState.Phase.CLOSED,
                endNotice = if (confirmed) EndNotice.CONFIRMED else EndNotice.UNCONFIRMED)
        }
    }
    fun ownerChanged() { main(); invalidate(UiState.Phase.CLOSED) }
    fun close() { main(); invalidate(UiState.Phase.CLOSED); scope.cancel() }
    private suspend fun post(path: String, body: JSONObject, op: UUID): JSONObject {
        ensure(op)
        val original = auth ?: error("Signed out")
        val result = checkNotNull(transport.post(path, original.bearer, body))
        ensure(op)
        return result
    }
    private fun roomLive() = now() < roomDeadline && wallTime() < roomExpiresAtMs
    private fun sameViewer(op: UUID): Boolean {
        val original = auth ?: return false
        return op == operation && roomLive() && authAuthority.isCurrent(original) && currentOwner() == owner && owner != null
    }
    private fun owned(op: UUID) = sameViewer(op) && socket?.isActive() != false
    private fun ensure(op: UUID, expectedSocket: WatchPartySocket? = null) {
        main(); check(owned(op) && (expectedSocket == null || socket === expectedSocket && expectedSocket.isOpen())) { "Party owner changed" }
        val p = policy
        if (p != null) check(p.observe(now())) { "Party clock changed" }
    }
    private fun retire(nonce: String) { retiredNonces.retire(nonce) }
    /** This is the only event eligible for admission after the socket stops. No playback is drained. */
    private fun confirmEnd(op: UUID, source: WatchPartySocket, event: JSONObject): Boolean {
        val p = policy ?: return false
        if (!sameViewer(op) || socket !== source || !connectedSeen || !p.anchored || event.has("kind") ||
            event.opt("type") != "room-closed" || event.strictLong("memberCount") !in 0..64 ||
            !p.admitEvent(event.opaqueString("roomGeneration"), event.strictLong("leaderTerm"),
                event.strictLong("serverSequence"), now())) return false
        hosts?.forget(hostTicket)
        invalidate(UiState.Phase.CLOSED)
        mutableState.value = UiState(UiState.Phase.CLOSED, endNotice = EndNotice.CONFIRMED)
        return true
    }

    private fun invalidateIfCurrent(op: UUID, phase: UiState.Phase, delivered: String? = null) {
        if (operation != op) return
        val source = socket
        if (source != null && !source.isActive()) {
            val text = source.terminalFrame() ?: delivered
            if (text != null && runCatching { confirmEnd(op, source, JSONObject(text)) }.getOrDefault(false)) return
            invalidate(UiState.Phase.CLOSED)
        } else invalidate(phase)
    }
    private fun invalidate(phase: UiState.Phase) {
        main(); operation = UUID.randomUUID()
        drafts.toList().forEach { it.close() }
        boundPlayer = null
        mutableLocalTiming.value = null
        player?.waiting?.invoke(false)
        publicationEpoch = Any()
        hostChoice = WatchPartyWire.browse
        mutablePresence.value = PartyPresence()
        search?.clear()
        phoneBridge?.retire(); phoneBridge = null
        conversation?.retire(); conversation = null
        work?.cancel(); work = null; reader?.cancel(); reader = null; watchdog?.cancel(); watchdog = null
        socket?.close(); socket = null
        challenge?.completion?.cancel(); challenge = null
        reservation?.cancel(); reservation = null; renewal?.cancel(); renewal = null
        publication?.completion?.cancel(); publication = null; controlDrain?.cancel(); controlDrain = null
        recentReservations.clear()
        pendingControl = null; lastReadySequence = 0; coveredReadySequence = 0; lastReservationSupersessionSequence = 0
        policy?.cancel(); policy = null
        invitationWork?.cancel(); invitationWork = null
        roomDeadline = Long.MAX_VALUE; roomExpiresAtMs = Long.MAX_VALUE; hostTicket = null
        key?.fill(0); key = null; invitation?.erase(); invitation = null; inviteDeadline = 0
        auth = null; owner = null; member = null
        refresh = WatchPartyRefreshLedger(); retiredNonces = WatchPartyRetiredNonces(); connectedSeen = false; memberCount = 0
        mutableState.value = UiState(phase)
    }
    private fun main() { assertMainThread() }
}
