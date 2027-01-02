// Standalone regressions for the production WatchPartyPanelModel.
// Run from the repository root on macOS with Swift 6:
//   python3 scripts/test-watch-party-regressions.py
// The runner extracts the exact model from app/SourcesShared/WatchPartyRoomPanel.swift
// and compiles its real Session, auth, credential, HTTP, wire and invite helpers.
// The injected player position and transport scheduling are synthetic. No live
// player/account/network or wall-clock sleep is used; sensitive payloads are not printed.
import Foundation
import CryptoKit

@MainActor
private final class PanelModelFixture {
    let transport: ControlledTransport
    let authority: CredentialScopeRegistry
    let auth: VortXWatchPartyAuthSnapshot
    var currentAuth: VortXWatchPartyAuthSnapshot?
    let client: WatchPartyClientSession
    let reservations: WatchPartyHostReservations
    private(set) var model: WatchPartyPanelModel!
    var ownerGeneration = UUID()
    let target = PlaybackMutationTarget(syntheticID: UUID())
    var loadToken = PlayerLoadToken(syntheticID: UUID())
    var mayReview = true
    var chatId: String?
    var chatPhone: Bool?
    var malformedPhoneFlag = false
    private(set) var phoneActions: [WatchPartyPhone.Command] = []
    var now: TimeInterval = 100
    var reviewDate = Date(timeIntervalSince1970: 1_800_000_000)
    var hasPlayer = true
    var titleToken = SyntheticParty.title
    var sessionID = "synthetic-model-playback-session"
    var localPosition: Int64 = 100
    var isPlaying = false
    private(set) var snapshotPositions: [Int64] = []
    private(set) var performedTiming: [WatchPartyLocalTiming] = []
    private(set) var performedControls: [WatchPartyWire.Control] = []
    private(set) var ownerRotations = 0
    private(set) var roomKey: Data?
    private var cancellations: [@MainActor () -> Void] = []

    init(accountID: String = "01234567-89ab-cdef-0123-456789abcdef",
         profileID: UUID? = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"),
         reservations: WatchPartyHostReservations = WatchPartyHostReservations(), chatWritable: Bool = true) throws {
        self.reservations = reservations
        let transport = ControlledTransport()
        let authority = CredentialScopeRegistry()
        self.transport = transport
        self.authority = authority
        guard let scope = CredentialScope(canonicalRemoteAccountID: accountID),
              let capture = authority.tryBind(scope),
              authority.establishAuthenticatedOwner(capture) != nil,
              let auth = VortXWatchPartyAuthCapturePolicy.capture(
                isSignedIn: true, bearer: "synthetic-model-session-\(accountID)", accountID: accountID,
                profileID: profileID,
                generation: 7, credential: capture, authority: authority, profileGeneration: UUID()) else {
            throw AsyncHarnessError.assertion("real isolated model auth capture")
        }
        self.auth = auth
        currentAuth = auth
        client = WatchPartyClientSession(testing: transport.dependencies,
                                         monotonicNow: { transport.scheduler.now })
        model = WatchPartyPanelModel(client: client, reservations: reservations, chatWritable: chatWritable,
            performPhoneControl: { [weak self] command in
                guard let self else { return false }
                self.phoneActions.append(command)
                return true
            },
            performControl: { [weak self] control, timing in
                guard let self else { return false }
                self.performedControls.append(control)
                self.performedTiming.append(timing)
                self.localPosition = control.positionMs
                if control.action == "play" { self.isPlaying = true }
                if control.action == "pause" { self.isPlaying = false }
                return true
            },
            currentAuth: { [weak self] in self?.currentAuth },
            currentContext: { [weak self] in self?.hasPlayer == true ? self?.context : nil },
            inviteAllowed: { [weak self] in self?.mayReview == true },
            localTitle: { WatchPartyInviteLink.localTitle(name: "Sample film", season: 2, episode: 3) },
            previewTime: { [weak self] in self?.now ?? 0 },
            reviewDate: { [weak self] in self?.reviewDate ?? .distantPast },
            currentPlaybackSnapshot: { [weak self] in
                guard let self else { return nil }
                self.snapshotPositions.append(self.localPosition)
                return .init(action: self.isPlaying ? "play" : "pause",
                             mediaId: self.titleToken, positionMs: self.localPosition)
            },
            ownerGeneration: { [weak self] in self?.ownerGeneration ?? UUID() },
            ownerWillReconnect: { [weak self] in
                self?.ownerGeneration = UUID()
                self?.ownerRotations += 1
            })
    }

    var context: WatchPartyClientSession.ApplyContext {
        .init(target: target, auth: auth, titleToken: titleToken,
              playbackSessionID: sessionID, loadToken: loadToken,
              localOwnerGeneration: ownerGeneration)
    }

    func job<Value>(_ operation: @MainActor @escaping () async throws -> Value) -> AsyncHarnessJob<Value> {
        let job = AsyncHarnessJob(operation)
        cancellations.append { job.cancel() }
        return job
    }

    func link() throws -> URL {
        guard let link = WatchPartyInviteLink.make(roomID: SyntheticParty.room, inviteCode: SyntheticParty.invite,
                                                    roomKey: Data(repeating: 5, count: 32)) else {
            throw AsyncHarnessError.missingHandle
        }
        return link
    }

    func review() throws -> UUID {
        model.review(try link().absoluteString)
        guard let preview = model.preview else { throw AsyncHarnessError.missingHandle }
        try asyncRequire(preview.title == "Sample film · S2 E3", "only local playback details reach the preview")
        return preview.id
    }

    func createHost(resuming: Bool = false, expiry: Int64 = SyntheticParty.roomEnd) async throws -> ControlledSocket {
        let socketCount = transport.sockets.count
        let rotations = ownerRotations
        transport.http.enqueue(resuming ? .resumed(40, expiry: expiry) : .created(40, expiry: expiry))
        transport.http.enqueue(.ticket)
        let create = job {
            if resuming { await self.model.resumeParty() } else { await self.model.create() }
        }
        try await asyncEventually("actual model creates socket") { self.transport.sockets.count == socketCount + 1 }
        guard let socket = transport.sockets.last else { throw AsyncHarnessError.missingHandle }
        try await asyncEventually("actual model waits for initial proof") {
            socket.challenges.count == 1 && socket.pending.count == 1
        }
        guard let nonce = socket.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
        var connected = SyntheticServerFrame.connected("leader", sequence: 40)
        connected.chatId = chatId
        connected.chatPhone = chatPhone
        if malformedPhoneFlag {
            var data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(connected)) as? [String: Any]
            data?["chatPhone"] = 1
            guard let data else { throw AsyncHarnessError.missingHandle }
            try socket.deliverRawJSON(String(decoding: JSONSerialization.data(withJSONObject: data), as: UTF8.self))
        } else {
            try socket.deliver(connected)
        }
        if chatId != nil {
            try socket.deliverRawJSON(#"{"kind":"chat.state","enabled":true}"#)
            try asyncRequire(model.visibleChat == nil, "an unsolicited pre-proof grant cannot expose chat")
        }
        try socket.deliver(.proof(nonce, sequence: 40))
        try await create.value("public model create finishes")
        try await asyncEventually("actual model host connected") {
            self.model.status == "Connected · host" && !self.model.isBusy && !socket.pending.isEmpty
        }
        guard let url = model.inviteURL, let invite = WatchPartyInviteLink.parse(url) else {
            throw AsyncHarnessError.assertion("actual model invite yields real room key")
        }
        roomKey = invite.roomKey
        try asyncRequire(invite.roomID == SyntheticParty.room && invite.roomKey.count == 32 &&
                         ownerRotations == rotations + 1 && transport.http.boundaryValid && transport.socketBoundaryValid,
                         "actual model create preserves owner and hardened Session boundaries")
        try asyncRequire(snapshotPositions.isEmpty && socket.publishes.isEmpty,
                         "host startup alone creates no readiness replay")
    
        return socket
    }

    func localSeek(_ position: Int64, share: Bool) {
        localPosition = position // synthetic player's synchronous local seek
        if share { model.send("seek", positionMs: position) }
    }

    func emit(_ frame: SyntheticServerFrame, on socket: ControlledSocket) async throws {
        try await asyncEventually("model socket receive ready") { !socket.pending.isEmpty }
        let calls = socket.receiveCalls
        try socket.deliver(frame)
        try await asyncEventually("model frame processed") { socket.receiveCalls > calls || socket.closeCount > 0 }
    }

    func emitChat(_ json: String, on socket: ControlledSocket) async throws {
        try await asyncEventually("chat receive ready") { !socket.pending.isEmpty }
        let calls = socket.receiveCalls
        try socket.deliverRawJSON(json)
        try await asyncEventually("chat skipped or delivered independently") {
            socket.receiveCalls > calls && socket.closeCount == 0
        }
    }

    func grant(_ sequence: Int64, reserveCount: Int, on socket: ControlledSocket) async throws {
        try await asyncEventually("actual model reserve queued") {
            socket.sent.filter { $0.kind == "reserve" }.count == reserveCount && self.client.testingState.hasReservation
        }
        try await emit(.reservation(sequence: sequence), on: socket)
    }

    func publication(_ index: Int, on socket: ControlledSocket) async throws -> WatchPartyWire.Control {
        try await asyncEventually("actual model encrypted publication") { socket.publishes.count > index }
        let publish = socket.publishes[index]
        guard let sequence = publish.serverSequence, let ciphertext = publish.ciphertext,
              let roomKey,
              let control = WatchPartyWire.open(ciphertext, roomKey: roomKey,
                roomGeneration: SyntheticParty.generation, leaderTerm: 1, serverSequence: sequence) else {
            throw AsyncHarnessError.assertion("real model publication decrypts with actual invite key")
        }
        return control
    }

    func echo(_ index: Int, on socket: ControlledSocket) async throws {
        _ = try await publication(index, on: socket)
        let publish = socket.publishes[index]
        guard let sequence = publish.serverSequence, let ciphertext = publish.ciphertext else {
            throw AsyncHarnessError.missingHandle
        }
        var frame = SyntheticServerFrame.event("sealed", sequence: sequence)
        frame.ciphertext = ciphertext
        try await emit(frame, on: socket)
    }

    func stalePublicationOutcome(on socket: ControlledSocket) async throws {
        try await asyncEventually("model socket receive ready") { !socket.pending.isEmpty }
        let calls = socket.receiveCalls
        try socket.deliverRawJSON(#"{"kind":"error","code":"stale-reservation"}"#)
        try await asyncEventually("model frame processed") {
            socket.receiveCalls > calls || socket.closeCount > 0
        }
    }

    func cleanup() {
        model.cancelAndDisconnect()
        for cancel in cancellations { cancel() }
        cancellations.removeAll()
        client.onControl = nil
        client.onMemberReady = nil
        client.onMemberJoined = nil
        client.onDisconnected = nil
        client.cancel()
        transport.cleanup()
    }
}

@main
struct WatchPartyPanelModelAsyncTestRunner {
    @MainActor
    static func slowOutboundCoalescesReadiness() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let socket = try await fixture.createHost()
        fixture.model.send("pause", positionMs: 100)
        try await fixture.grant(41, reserveCount: 1, on: socket)
        let original = try await fixture.publication(0, on: socket)
        try asyncRequire(original.action == "pause" && original.positionMs == 100,
                         "actual model first outbound is the original viewer action")
        let publicationStarted = fixture.transport.scheduler.now
        fixture.transport.scheduler.now += 1_500 // controlled time; no sleep, timeout remains pending
        fixture.localSeek(999, share: false)
        try await fixture.emit(.event("member-ready", sequence: 41), on: socket)
        try await fixture.emit(.event("member-ready", sequence: 42), on: socket)
        await asyncDrain(128)
        try asyncRequire(fixture.transport.scheduler.now - publicationStarted > 1_000 &&
                         socket.sent.filter { $0.kind == "reserve" }.count == 1 &&
                         socket.publishes.count == 1 && fixture.snapshotPositions.isEmpty && socket.closeCount == 0,
                         "busy longer than one second preserves coalesced readiness without retry or stale snapshot")
        try await fixture.stalePublicationOutcome(on: socket)
        try await fixture.grant(43, reserveCount: 2, on: socket)
        let replay = try await fixture.publication(1, on: socket)
        try asyncRequire(replay.action == "pause" && replay.positionMs == 999 &&
                         fixture.snapshotPositions == [999],
                         "old correlated outcome drains exactly one fresh latest-state replay")
        try await fixture.echo(1, on: socket)
        await asyncDrain(256)
        try asyncRequire(socket.sent.filter { $0.kind == "reserve" }.count == 2 && socket.publishes.count == 2 &&
                         fixture.client.testingState.serverSequence == 43 && fixture.localPosition == 999 &&
                         fixture.performedControls.isEmpty && fixture.model.status == "Connected · host" && socket.closeCount == 0,
                         "coalesced replay settles once through actual model own-echo admission")
    }

    @MainActor
    static func snapshotSampledAtGuardedTaskEntry() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let socket = try await fixture.createHost()
        let actualReady = fixture.client.onMemberReady
        var hookObservedNoSample = false
        fixture.client.onMemberReady = {
            actualReady?() // schedules the ACTUAL model's replay task
            hookObservedNoSample = fixture.snapshotPositions.isEmpty
            fixture.localSeek(2_345, share: false) // same actor turn, before that task can start
        }
        try await fixture.emit(.event("member-ready", sequence: 41), on: socket)
        try await fixture.grant(42, reserveCount: 1, on: socket)
        let replay = try await fixture.publication(0, on: socket)
        try asyncRequire(hookObservedNoSample && fixture.snapshotPositions == [2_345] &&
                         replay.action == "pause" && replay.positionMs == 2_345,
                         "actual guarded task samples after newer synchronous local seek, not in ready callback")
        try await fixture.echo(0, on: socket)
        await asyncDrain(128)
        try asyncRequire(socket.publishes.count == 1 && fixture.localPosition == 2_345 &&
                         fixture.performedControls.isEmpty && fixture.client.testingState.serverSequence == 42 && socket.closeCount == 0,
                         "fresh snapshot is admitted without replaying a local player mutation")
    }

    @MainActor
    static func cancelBeforeReplayTaskEntry() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let socket = try await fixture.createHost()
        let actualReady = fixture.client.onMemberReady
        var hookCalled = false
        fixture.client.onMemberReady = {
            actualReady?() // creates replay task while still in this MainActor turn
            hookCalled = true
            fixture.model.cancelAndDisconnect() // revokes/cancels it before actor task entry
        }
        try await fixture.emit(.event("member-ready", sequence: 41), on: socket)
        await asyncDrain(256)
        try asyncRequire(hookCalled && fixture.snapshotPositions.isEmpty && socket.publishes.isEmpty &&
                         socket.sent.filter { $0.kind == "reserve" }.isEmpty &&
                         fixture.model.status == "Disconnected" && fixture.client.testingState.socketID == nil,
                         "actual queued model replay cannot sample, reserve or publish after same-turn cancellation")
    }

    @MainActor
    static func queuedLatestSeekSurvivesOldOwnEcho() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let socket = try await fixture.createHost()
        fixture.localSeek(456, share: true)
        try await fixture.grant(41, reserveCount: 1, on: socket)
        let first = try await fixture.publication(0, on: socket)
        try asyncRequire(first.action == "seek" && first.positionMs == 456,
                         "actual model publishes host seek one")
        fixture.localSeek(654, share: true) // public model.send queues latest while outbound is held
        await asyncDrain(128)
        try asyncRequire(socket.sent.filter { $0.kind == "reserve" }.count == 1 && socket.publishes.count == 1 &&
                         fixture.localPosition == 654,
                         "actual model coalesces seek two behind unsettled seek one")
        try await fixture.echo(0, on: socket)
        try asyncRequire(fixture.client.testingState.serverSequence == 41 &&
                         fixture.localPosition == 654 && fixture.performedControls.isEmpty,
                         "actual model admits old exact own echo with no-op performer, preserving local seek two")
        try await fixture.grant(42, reserveCount: 2, on: socket)
        let latest = try await fixture.publication(1, on: socket)
        try asyncRequire(latest.action == "seek" && latest.positionMs == 654,
                         "old settlement drains actual queued latest local seek")
        try await fixture.echo(1, on: socket)
        await asyncDrain(256)
        try asyncRequire(socket.sent.filter { $0.kind == "reserve" }.count == 2 && socket.publishes.count == 2 &&
                         fixture.client.testingState.serverSequence == 42 && fixture.localPosition == 654 &&
                         fixture.performedControls.isEmpty && fixture.snapshotPositions.isEmpty && socket.closeCount == 0,
                         "actual model completes ordered latest seek without extra replay or local rewind")
    }

    @MainActor
    static func reviewRequiresConsent() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let first = try fixture.review()
        let second = try fixture.review()
        await fixture.model.confirm(first)
        try asyncRequire(fixture.model.preview?.id == second, "a replaced invitation cannot spend the new review")
        fixture.model.decline(second)
        await fixture.model.confirm(second)
        let raw = try fixture.link().absoluteString
        try asyncRequire(WatchPartyInviteLink.parse(raw.replacingOccurrences(of: "vortx.tv", with: "VORTX.TV")) != nil,
                         "the canonical route still accepts case-insensitive DNS names")
        let legacy = raw.replacingOccurrences(of: "party.vortx.tv/invite", with: "vortx.tv/watch-party")
        try asyncRequire(raw != legacy && WatchPartyInviteLink.parse(legacy) != nil, "both exact invite origins work")
        for bad in [raw + "&v=1", raw + " ", raw + "#", raw + String(repeating: "x", count: 1_025),
                    raw.replacingOccurrences(of: "/invite", with: "/%69nvite"),
                    raw.replacingOccurrences(of: "/invite", with: "/join"),
                    raw.replacingOccurrences(of: "/invite", with: "/watch-party"),
                    legacy.replacingOccurrences(of: "/watch-party", with: "/invite"),
                    raw.replacingOccurrences(of: "#v=1", with: "?other=1#v=1"),
                    raw.replacingOccurrences(of: "#v=1", with: "#v=2")] {
            let previous = try fixture.review()
            fixture.model.review(bad)
            await fixture.model.confirm(previous)
            try asyncRequire(fixture.model.preview == nil && fixture.model.errorText?.contains(SyntheticParty.invite) == false,
                             "invalid input retires the previous invite and returns a fixed message")
        }
        try asyncRequire(WatchPartyInviteLink.localTitle(name: raw, season: nil, episode: nil) == nil,
                         "a link is never the displayed title")
        try asyncRequire(fixture.transport.http.requests.isEmpty && fixture.transport.sockets.isEmpty &&
                         fixture.ownerRotations == 0 && fixture.performedControls.isEmpty,
                         "preview, invalid input and decline are local only")
    }

    @MainActor
    static func changedPreviewIsInert() async throws {
        for reason in ["auth", "profile", "owner", "load", "session", "title", "expired", "asleep", "dateRewound", "backwards"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let id = try fixture.review()
            switch reason {
            case "auth": fixture.currentAuth = nil
            case "profile": fixture.mayReview = false
            case "owner": fixture.ownerGeneration = UUID()
            case "load": fixture.loadToken = PlayerLoadToken(syntheticID: UUID())
            case "session": fixture.sessionID = "other-playback"
            case "title": fixture.titleToken = "another-title"
            case "expired": fixture.now += 121
            case "asleep", "dateRewound":
                fixture.reviewDate.addTimeInterval(reason == "asleep" ? 120 : -1)
                fixture.transport.http.enqueue(.joined(40, role: "invalid"))
            default: fixture.now -= 1
            }
            await fixture.model.confirm(id)
            try asyncRequire(fixture.model.preview == nil && fixture.transport.http.requests.isEmpty &&
                             fixture.transport.sockets.isEmpty && fixture.ownerRotations == 0,
                             "an old preview cannot start a guest session")
        }
    }

    @MainActor
    static func pendingRequiresSameViewer() async throws {
        let fixture = try PanelModelFixture()
        let other = try PanelModelFixture()
        defer { fixture.cleanup(); other.cleanup() }
        let pending = WatchPartyPendingInvite.shared
        let link = try fixture.link()
        try asyncRequire(pending.receive(link, for: fixture.auth), "pending link accepted locally")
        other.model.reviewPending()
        try asyncRequire(other.model.preview == nil && !pending.hasInvite, "pending invite cannot follow a different profile generation")
        let old = try fixture.review()
        try asyncRequire(pending.receive(link, for: fixture.auth), "incoming link replaces earlier consent")
        await fixture.model.confirm(old)
        fixture.model.reviewPending()
        guard let preview = fixture.model.preview else { throw AsyncHarnessError.missingHandle }
        fixture.model.decline(preview.id)
        fixture.model.reviewPending()
        try asyncRequire(fixture.model.preview == nil && !pending.hasInvite && fixture.transport.http.requests.isEmpty &&
                         other.transport.http.requests.isEmpty, "declining a pending invite cannot reopen or join it")
    }

    @MainActor
    static func confirmedGuestJoinsOnce() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let id = try fixture.review()
        fixture.reviewDate.addTimeInterval(119.5)
        fixture.transport.http.enqueue(.joined(40, role: "member"))
        fixture.transport.http.enqueue(.ticket)
        let join = fixture.job { await fixture.model.confirm(id) }
        try await asyncEventually("confirmed guest alone opens a socket") { fixture.transport.sockets.count == 1 }
        await fixture.model.confirm(id)
        guard let socket = fixture.transport.sockets.first else { throw AsyncHarnessError.missingHandle }
        try await asyncEventually("guest proof") { socket.challenges.count == 1 && socket.pending.count == 1 }
        guard let nonce = socket.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
        try socket.deliver(.connected("member", sequence: 40))
        try socket.deliver(.proof(nonce, sequence: 40))
        try await join.value("guest connected following consent")
        await fixture.model.confirm(id)
        try asyncRequire(fixture.transport.http.requests.map(\.kind) == [.join, .ticket] &&
                         fixture.transport.http.boundaryValid && fixture.transport.socketBoundaryValid &&
                         fixture.model.status == "Connected · guest" && fixture.model.preview == nil,
                         "exactly one join and ticket follow the one-use choice")
        fixture.model.send("pause", positionMs: 10)
        await asyncDrain()
        try asyncRequire(fixture.model.connected && !fixture.model.isHost && fixture.model.errorText == nil &&
                         socket.sent.allSatisfy { $0.kind != "reserve" }, "guest actions cannot publish to the party")
        try asyncRequire(!fixture.model.isFollowing, "join alone cannot suppress local controls before a matching host frame")
        fixture.model.cancelAndDisconnect()
        await asyncDrain()
        try asyncRequire(!fixture.model.isFollowing && socket.closeCount == 1 &&
                         fixture.transport.http.leaveAttempts == 0, "local guest expiry detaches without ending the room")
    }

    @MainActor
    private static func replaceHostWithGuest(_ fixture: PanelModelFixture) async throws -> ControlledSocket {
        let host = try await fixture.createHost()
        let id = try fixture.review()
        fixture.transport.http.enqueue(.joined(40, role: "member"))
        fixture.transport.http.enqueue(.ticket)
        let join = fixture.job { await fixture.model.confirm(id) }
        try await asyncEventually("replacement guest socket") { fixture.transport.sockets.count == 2 }
        let guest = fixture.transport.sockets[1]
        try await asyncEventually("replacement guest proof") {
            guest.challenges.count == 1 && guest.pending.count == 1
        }
        guard let nonce = guest.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
        var connected = SyntheticServerFrame.connected("member", sequence: 40)
        connected.chatId = fixture.chatId
        connected.chatPhone = fixture.chatPhone
        try guest.deliver(connected)
        try guest.deliver(.proof(nonce, sequence: 40))
        try await join.value("host replaced by confirmed guest")
        try asyncRequire(host.closeCount > 0 && fixture.model.status == "Connected · guest" &&
                         fixture.transport.http.leaveAttempts == 0, "the guest owns the replacement session")
        return guest
    }

    @MainActor
    static func replacementGuestLeavesOnlyAsItsOwner() async throws {
        let other = try PanelModelFixture(accountID: "11234567-89ab-cdef-0123-456789abcdef")
        defer { other.cleanup() }
        for switchAccount in [true, false] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let guest = try await replaceHostWithGuest(fixture)
            if switchAccount { fixture.currentAuth = other.auth }
            fixture.model.endPartyForEveryone()
            try await asyncEventually("guest disconnect settles") { !fixture.model.isBusy && guest.closeCount > 0 }
            try asyncRequire(fixture.transport.http.leaveAttempts == (switchAccount ? 0 : 1),
                             "only the account which accepted the guest receipt may send a leave")
        }
    }

    @MainActor
    static func guestLeaveReservesBeforePendingReceive() async throws {
        for rotateProfile in [false, true] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let guest = try await replaceHostWithGuest(fixture)
            try await asyncEventually("confirmed guest has a pending receive") { guest.pending.count == 1 }
            let before = fixture.client.testingState.generation
            // Resume a real suspended read, then leave without yielding. Its deferred teardown
            // cannot run until the actor turns over, regardless of executor scheduling order.
            try guest.deliver(.event("member-ready", sequence: 41))
            fixture.model.endPartyForEveryone()
            let revoked = fixture.client.testingState
            try asyncRequire(revoked.generation != before && revoked.socketID == nil &&
                             guest.closeCount == 1 && fixture.model.isBusy && fixture.transport.http.leaveAttempts == 0,
                             "guest membership is detached and socket closed before the first suspension")
            fixture.model.endPartyForEveryone()
            try asyncRequire(fixture.client.testingState.generation == revoked.generation && fixture.model.isBusy,
                             "a repeated leave cannot replace or replay its pending cleanup")
            if rotateProfile {
                // Same account, bearer, credential and profile id, but a different profile epoch.
                let auth = fixture.auth
                guard let retired = VortXWatchPartyAuthCapturePolicy.capture(
                    isSignedIn: true, bearer: auth.bearer, accountID: auth.accountID, profileID: auth.profileID,
                    generation: auth.generation, credential: auth.credential, authority: fixture.authority,
                    profileGeneration: UUID()) else { throw AsyncHarnessError.missingHandle }
                fixture.currentAuth = retired
            }
            try await asyncEventually("reserved guest leave settles") { !fixture.model.isBusy }
            try asyncRequire(fixture.transport.http.leaveAttempts == (rotateProfile ? 0 : 1) &&
                             guest.closeCount == 1 && fixture.transport.http.boundaryValid &&
                             fixture.performedControls.isEmpty && fixture.model.status == "Disconnected",
                             "only the original profile epoch can spend the reserved leave once")
        }
    }

    @MainActor
    static func lateJoinDoesNotConnect() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let id = try fixture.review()
        let join = fixture.job { await fixture.model.confirm(id) }
        try await asyncEventually("join held") { !fixture.transport.http.pending(.join).isEmpty }
        guard let request = fixture.transport.http.pending(.join).first else { throw AsyncHarnessError.missingHandle }
        fixture.loadToken = PlayerLoadToken(syntheticID: UUID())
        try fixture.transport.http.complete(request.id, .joined(40, role: "member"))
        try await join.value("retired guest request settles")
        try asyncRequire(fixture.transport.http.requests.map(\.kind) == [.join] && fixture.transport.sockets.isEmpty &&
                         fixture.model.status == "Disconnected", "replacement load blocks ticket and client publication")
    }

    @MainActor
    static func betaAvailabilityIsExact() async throws {
        let project = ProcessInfo.processInfo.environment
        try asyncRequire(WatchPartyClientSession.supportsBeta(version: project["PARTY_TEST_APP_VERSION"],
                                                              build: project["PARTY_TEST_APP_BUILD"], enabled: true),
                         "the packaged app would hide Watch Party")
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let http = fixture.transport.http
        for (version, build, enabled, expected) in [
            ("0.5.8", "307", true, true), ("0.5.8", "307", false, false),
            ("0.5.8", "310", true, true), ("0.5.8", "311", true, true),
            ("0.5.8", "311", false, false), ("0.5.8", "310", false, false),
            ("0.5.8", "313", true, true), ("0.5.8", "313", false, false),
            ("0.5.8", "312", true, true), ("0.5.8", "314", true, true),
            ("0.5.9", "314", true, true), ("0.5.9", "314", false, false),
            ("0.5.8", "304", true, false), ("0.5.8", "305", true, false),
            ("0.5.8", "306", true, false), ("0.5.8", "308", true, true),
            ("0.5.9", "307", true, true), ("0.5.8", "309", true, true),
            ("1.0", "999", true, true), ("1.0", "999999", true, true),
            ("1.0", "1000000", true, false), ("0.5.8", "0314", true, false),
            ("0.5.8", "314x", true, false), ("0.5.8", "+314", true, false),
            ("0.5.8", "", true, false), ("0.5.8", " 314", true, false)
        ] {
            try asyncRequire(WatchPartyClientSession.supportsBeta(version: version, build: build, enabled: enabled) == expected,
                             "only supported client builds with the switch enabled may consult readiness")
        }
        try asyncRequire(!fixture.model.isAvailable && http.availabilityRequests == 0,
                         "constructing the model does not read the network")
        await fixture.model.checkAvailability()
        try asyncRequire(fixture.model.isAvailable && http.availabilityRequests == 1 &&
                         http.boundaryValid && http.requests.isEmpty,
                         "the panel asks for fresh anonymous readiness before showing actions")
        fixture.hasPlayer = false
        try asyncRequire(fixture.model.panelReady && !fixture.model.isAvailable,
                         "a render without the live player keeps the checked panel, but cannot authorise a stale action")
        fixture.hasPlayer = true
        http.onAvailability = { fixture.hasPlayer = false }
        let acceptedPanel = await fixture.model.checkAvailability(forPanel: true)
        http.onAvailability = nil
        try asyncRequire(acceptedPanel && fixture.model.panelReady && http.requests.isEmpty,
                         "a read-only panel check can follow a load change for the same viewer")
        fixture.hasPlayer = true
        for (status, response) in [
            (302, http.availabilityResponse), (503, http.availabilityResponse), (200, "{}"),
            (200, #"{"enabled":false,"build":307,"protocol":1}"#),
            (200, project["PARTY_TEST_APP_BUILD"] == "311"
                ? #"{"enabled":true,"build":310,"protocol":1}"#
                : #"{"enabled":true,"build":311,"protocol":1}"#),
            (200, #"{"enabled":true,"build":304,"protocol":1}"#),
            (200, #"{"enabled":true,"build":305,"protocol":1}"#),
            (200, #"{"enabled":true,"build":306,"protocol":1}"#),
            (200, #"{"enabled":true,"build":308,"protocol":1}"#),
            (200, #"{"enabled":true,"build":307,"protocol":2}"#),
            (200, #"{"enabled":1,"build":307,"protocol":1}"#),
            (200, #"{"enabled":true,"build":"307","protocol":1}"#),
            (200, http.availabilityResponse + String(repeating: " ", count: 1_024))
        ] {
            http.availabilityStatus = status
            http.availabilityResponse = response
            await fixture.model.checkAvailability()
            try asyncRequire(!fixture.model.isAvailable && !fixture.model.isBusy && !fixture.model.isChecking,
                             "negative, mismatched, malformed and oversized probes clear earlier approval")
        }
    }

    @MainActor
    static func readinessMustSurviveConsent() async throws {
        for mode in ["panel", "create", "confirm", "signOut", "PIN", "load", "expired", "asleep", "cancel"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let http = fixture.transport.http
            await fixture.model.checkAvailability()
            let review = ["create", "panel"].contains(mode) ? nil : try fixture.review()
            http.onAvailability = {
                switch mode {
                case "panel": fixture.ownerGeneration = UUID()
                case "signOut": fixture.currentAuth = nil
                case "PIN": fixture.mayReview = false
                case "load": fixture.loadToken = PlayerLoadToken(syntheticID: UUID())
                case "expired": fixture.now += 121
                case "asleep":
                    fixture.reviewDate.addTimeInterval(120)
                    http.enqueue(.joined(40, role: "invalid"))
                case "cancel": fixture.model.closePanel()
                default: http.availabilityStatus = 503
                }
            }
            if let review { await fixture.model.confirm(review) }
            else if mode == "panel" { await fixture.model.checkAvailability() }
            else { await fixture.model.create() }
            http.onAvailability = nil
            try asyncRequire(http.availabilityRequests == 2 && http.requests.isEmpty &&
                             fixture.transport.sockets.isEmpty && !fixture.model.connected &&
                             fixture.model.preview == nil && !fixture.model.isBusy,
                             "a changed owner, cancelled panel, expired consent or withdrawn service cannot proceed")
            if mode == "panel" {
                try asyncRequire(!fixture.model.isAvailable, "a readiness reply cannot follow another owner")
            }
        }
    }

    @MainActor
    static func panelDismissalAndPrivateInviteExpiry() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let host = try await fixture.createHost()
        fixture.model.closePanel()
        try asyncRequire(fixture.model.connected && fixture.model.isHost && host.closeCount == 0 &&
                         fixture.model.memberCount == 2 && fixture.model.inviteSecondsRemaining == 1_800,
                         "closing the panel keeps the room alive and the invite starts at thirty minutes")
        var joined = SyntheticServerFrame.event("member-joined", sequence: 41)
        joined.memberCount = 4
        try await fixture.emit(joined, on: host)
        try asyncRequire(fixture.model.memberCount == 4, "the relay reports joined slots, not open sockets")
        var left = SyntheticServerFrame.event("member-left", sequence: 42)
        left.memberCount = 2
        try await fixture.emit(left, on: host)
        try asyncRequire(fixture.model.memberCount == 2, "an ordered departure updates the count")
        fixture.now += 1_799.5
        try asyncRequire(fixture.model.inviteSecondsRemaining == 1, "the last partial second stays visible")
        fixture.now += 0.5
        try asyncRequire(fixture.model.inviteURL == nil && fixture.model.inviteSecondsRemaining == 0 &&
                         fixture.model.connected, "invite expiry does not end the room")
        let reopened = await fixture.model.checkAvailability()
        try asyncRequire(reopened, "the same host can reopen the panel")
        for bad in [ControlledHTTP.Reply.invitation(seconds: 1_801), .invitation(seconds: 0),
                    .invitation(seconds: 20, code: "invalid")] {
            fixture.transport.http.enqueue(bad)
            await fixture.model.newInvitation()
            try asyncRequire(fixture.model.inviteURL == nil && fixture.model.connected &&
                             host.closeCount == 0, "a bad response never exposes a link or ends the room")
        }
        fixture.transport.http.enqueue(.invitation(seconds: 75))
        await fixture.model.newInvitation()
        guard let renewed = fixture.model.inviteURL.flatMap({ WatchPartyInviteLink.parse($0) }) else {
            throw AsyncHarnessError.assertion("an expired link can be replaced without starting over")
        }
        try asyncRequire(renewed.roomID == SyntheticParty.room && renewed.roomKey == fixture.roomKey &&
                         renewed.inviteCode == SyntheticParty.replacement && fixture.model.inviteSecondsRemaining == 75 &&
                         fixture.transport.http.boundaryValid && fixture.transport.sockets.count == 1,
                         "active invitation renewal reuses the protected key, socket and remaining time")
        await fixture.model.newInvitation()
        try asyncRequire(fixture.transport.http.requests.filter { $0.kind == .invite }.count == 4,
                         "a live link cannot be rotated by an accidental repeat tap")
        fixture.now += 75
        try asyncRequire(fixture.model.inviteURL == nil && fixture.model.connected, "server invitation cap takes priority")
        fixture.model.endPartyForEveryone()
        try await asyncEventually("explicit leave settles") { !fixture.model.isBusy }
        try asyncRequire(host.closeCount == 1 && fixture.model.memberCount == nil &&
                         fixture.transport.http.leaveAttempts == 1 && fixture.model.endedForEveryone,
                         "a confirmed End closes the socket and dismisses the panel once")
    }

    @MainActor
    static func hostSnapshotsArePeriodicAndScoped() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let socket = try await fixture.createHost()
        let scheduler = fixture.transport.scheduler
        try await asyncEventually("host schedules a five-second correction") {
            scheduler.pending.contains { $0.nanoseconds == 5_000_000_000 }
        }
        guard let first = scheduler.pending.first(where: { $0.nanoseconds == 5_000_000_000 }) else {
            throw AsyncHarnessError.missingHandle
        }
        fixture.localPosition = 18_500
        scheduler.now += 5_000
        try scheduler.complete(first.id)
        try await fixture.grant(41, reserveCount: 1, on: socket)
        let published = try await fixture.publication(0, on: socket)
        try asyncRequire(published.action == "pause" && published.positionMs == 18_500,
                         "periodic correction samples the current local player")
        try await fixture.echo(0, on: socket)
        await asyncDrain()
        try asyncRequire(fixture.performedControls.isEmpty, "periodic echo cannot rewind the host")
        guard let retired = scheduler.pending.first(where: { !$0.cancelled && $0.nanoseconds == 5_000_000_000 }) else {
            throw AsyncHarnessError.missingHandle
        }
        retired.retainAfterCancellation = true
        fixture.model.cancelAndDisconnect()
        try scheduler.complete(retired.id)
        await asyncDrain()
        try asyncRequire(socket.publishes.count == 1 && socket.closeCount == 1,
                         "an expired timer cannot publish after leave")
    }

    @MainActor
    static func phonePairingIsPrivateAndOneUse() async throws {
        func encode(_ bytes: Data) -> String {
            bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        }
        for mode in ["valid", "tamper", "bad-aad", "expired", "profile", "cancel"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let transport = fixture.transport
            let http = transport.http
            fixture.model.startPhonePairing()
            try await asyncEventually("pairing request and first local delay") {
                fixture.model.phoneCodeURL != nil && !transport.scheduler.pending.isEmpty
            }
            guard let url = fixture.model.phoneCodeURL, let fragment = url.fragment,
                  let keyText = fragment.components(separatedBy: "&key=").last,
                  let key = Data(base64Encoded: keyText.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/") + "="),
                  let wait = transport.scheduler.pending.first else { throw AsyncHarnessError.missingHandle }
            try asyncRequire(url.scheme == "https" && url.host == "party.vortx.tv" && url.path == "/join" &&
                             url.query == nil && key.count == 32 && fragment == "v=1&box=\(http.box)&key=\(keyText)" &&
                             !fragment.contains(http.reader) && wait.nanoseconds == 4_000_000_000,
                             "the QR contains only the mailbox and a fresh local key in the fragment")
            let aad = Data(("vortx/watch-party/handoff/v1\n" + (mode == "bad-aad" ? "other" : http.box)).utf8)
            let invite = try fixture.link().absoluteString
            let sealed = try AES.GCM.seal(Data(invite.utf8), using: SymmetricKey(data: key), authenticating: aad)
            let nonce = encode(sealed.nonce.withUnsafeBytes { Data($0) })
            var payload = sealed.ciphertext + sealed.tag
            if mode == "tamper" { payload[payload.startIndex] ^= 1 }
            http.handoffResponse = try JSONEncoder().encode(["nonce": nonce, "data": encode(payload)])
            if mode == "cancel" { wait.retainAfterCancellation = true; fixture.model.closePanel() }
            if mode == "expired" { fixture.now += 120 }
            if mode == "profile" { fixture.mayReview = false }
            try transport.scheduler.complete(wait.id)
            try await asyncEventually("phone QR is retired") { fixture.model.phoneCodeURL == nil }
            try asyncRequire((fixture.model.preview != nil) == (mode == "valid") &&
                             http.boundaryValid && http.requests.isEmpty && transport.sockets.isEmpty &&
                             http.handoffReads == (["expired", "profile", "cancel"].contains(mode) ? 0 : 1),
                             "only an authenticated invite can reach local review and no handoff can auto-join")
        }
    }

    @MainActor
    static func burstSeeksWaitForTheLatestControl() async throws {
        for mode in ["deliver", "cancel", "owner"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let socket = try await fixture.createHost()
            let scheduler = fixture.transport.scheduler
            for i in 0..<6 {
                fixture.localSeek(Int64(1_000 + i), share: true)
                try await fixture.grant(Int64(41 + i), reserveCount: i + 1, on: socket)
                try await fixture.echo(i, on: socket)
                await asyncDrain()
            }
            for i in 0..<50 { fixture.localSeek(Int64(2_000 + i), share: true) }
            await asyncDrain()
            try asyncRequire(socket.sent.filter { $0.kind == "reserve" }.count == 6,
                             "rapid acknowledgements cannot exhaust the relay allowance")
            fixture.model.send("pause", positionMs: fixture.localPosition)
            try await fixture.grant(47, reserveCount: 7, on: socket)
            let pause = try await fixture.publication(6, on: socket)
            try asyncRequire(pause.action == "pause" && pause.positionMs == 2_049,
                             "a deliberate pause has an immediate reserved slot after a seek burst")
            try await fixture.echo(6, on: socket)
            for i in 0..<50 { fixture.localSeek(Int64(3_000 + i), share: true) }
            try await fixture.emit(.event("member-ready", sequence: 48), on: socket)
            await asyncDrain()
            let waits = scheduler.pending.filter { !$0.cancelled && $0.nanoseconds == 10_200_000_000 }
            try asyncRequire(waits.count == 1 && socket.publishes.count == 7 &&
                             fixture.snapshotPositions.isEmpty && socket.closeCount == 0,
                             "one rolling-window wake covers all queued seeks and snapshots")
            guard let deferred = waits.first else { throw AsyncHarnessError.missingHandle }
            deferred.retainAfterCancellation = true
            if mode == "cancel" { fixture.model.cancelAndDisconnect() }
            if mode == "owner" { fixture.ownerGeneration = UUID() }
            scheduler.now += 10_200
            try scheduler.complete(deferred.id)
            if mode != "deliver" {
                await asyncDrain(128)
                try asyncRequire(socket.sent.filter { $0.kind == "reserve" }.count == 7 &&
                                 fixture.snapshotPositions.isEmpty && fixture.transport.http.leaveAttempts == 0,
                                 "a retired owner cannot publish delayed controls or end the room")
                continue
            }
            try await fixture.grant(49, reserveCount: 8, on: socket)
            let latest = try await fixture.publication(7, on: socket)
            try asyncRequire(latest.action == "seek" && latest.positionMs == 3_049,
                             "only the newest seek survives the admission window")
            fixture.localSeek(5_001, share: false)
            try await fixture.echo(7, on: socket)
            try await fixture.grant(50, reserveCount: 9, on: socket)
            let snapshot = try await fixture.publication(8, on: socket)
            try asyncRequire(snapshot.action == "pause" && snapshot.positionMs == 5_001 &&
                             fixture.snapshotPositions == [5_001], "the deferred snapshot samples after the latest seek")
            try await fixture.echo(8, on: socket)
            await asyncDrain()
            try asyncRequire(socket.publishes.count == 9 && fixture.model.errorText == nil &&
                             fixture.performedControls.isEmpty, "budget recovery produces neither an error nor a rewind")
        }
    }

    @MainActor
    static func cancelledBootstrapNeverEndsTheRoom() async throws {
        for host in [true, false] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let id = host ? nil : try fixture.review()
            fixture.transport.http.enqueue(host ? .created(40) : .joined(40, role: "member"))
            fixture.transport.http.enqueue(.ticket)
            let join = fixture.job {
                if let id { await fixture.model.confirm(id) }
                else { await fixture.model.create() }
            }
            try await asyncEventually("bootstrap awaiting proof") {
                fixture.transport.sockets.first?.challenges.count == 1
            }
            guard let socket = fixture.transport.sockets.first, let nonce = socket.challenges.first?.nonce else {
                throw AsyncHarnessError.missingHandle
            }
            // The final proof can already be queued when Close is tapped. No actor turn may
            // elapse between the tap and revoking this pending socket.
            try socket.deliver(.connected(host ? "leader" : "member", sequence: 40))
            try socket.deliver(.proof(nonce, sequence: 40))
            fixture.model.closePanel()
            try asyncRequire(!fixture.model.isBusy && !fixture.model.connected && socket.closeCount == 1 &&
                             fixture.client.testingState.socketID == nil && fixture.model.inviteURL == nil,
                             "Close revokes a pending join synchronously")
            try await join.value("cancelled bootstrap retires")
            await asyncDrain()
            try asyncRequire(fixture.transport.http.leaveAttempts == 0 && !fixture.model.connected &&
                             fixture.transport.sockets.first?.closeCount == 1 && fixture.model.inviteURL == nil,
                             "closing a pending host or guest bootstrap only detaches this device")
        }
    }

    @MainActor
    static func localTimingAndChatRequestsStayWithTheGuest() async throws {
        func adjust(_ timing: WatchPartyLocalTiming, position: Int64 = 20_000,
                    at time: Double = 20, duration: Double = 100, action: String = "play") -> WatchPartyPlaybackAdjustment? {
            WatchPartyPlaybackAdjustment(.init(action: action, mediaId: SyntheticParty.title, positionMs: position),
                                         currentTime: time, duration: duration, timing: timing)
        }
        var ahead = WatchPartyLocalTiming().edit(.ahead)
        try asyncRequire(adjust(ahead) == .seek(20.25) && adjust(ahead.applied()) == .aligned &&
                         adjust(ahead.applied(), at: 16) == .seek(20.25), "small correction once, then ordinary drift")
        let room = ahead.applied().edit(.room)
        try asyncRequire(adjust(room, at: 20.25) == .seek(20) && adjust(room) == .aligned, "reset returns to host")
        try asyncRequire(adjust(room, at: .greatestFiniteMagnitude) == .seek(20) && adjust(room, at: .nan) == nil,
                         "outlying playhead samples cannot trap a pending adjustment")
        for sample in [room, ahead, room.edit(.behind)] {
            let target = Double(10_000 + sample.offsetMs) / 1_000
            for delta in [-51, -50, -49, 49, 50, 51] {
                let current = Double(10_000 + sample.offsetMs + delta) / 1_000
                let expected: WatchPartyPlaybackAdjustment = abs(delta) > 50 ? .seek(target) : .aligned
                try asyncRequire(adjust(sample, position: 10_000, at: current) == expected &&
                                 adjust(sample, position: 10_000, at: current, action: "pause") == expected,
                                 "manual timing honours both 50 ms ties and adjacent milliseconds")
            }
        }
        var behind = WatchPartyLocalTiming()
        for _ in 0..<50 { ahead = ahead.edit(.ahead); behind = behind.edit(.behind) }
        try asyncRequire(ahead.offsetMs == 2_000 && behind.offsetMs == -2_000 &&
                         adjust(behind, position: 100) == .seek(0) && adjust(behind, position: 100_000) == nil &&
                         adjust(ahead, position: 99_000) == .seek(95) &&
                         adjust(ahead, position: 99_000, at: 99) == .aligned &&
                         adjust(behind, position: 96_000, at: 96) == .seek(94) &&
                         adjust(ahead, position: 29_987, duration: 30) == .seek(29.987),
                         "two-second limit, shorter cut rejection and end margin")

        let guest = try PanelModelFixture()
        defer { guest.cleanup() }
        let review = try guest.review()
        guest.transport.http.enqueue(.joined(40, role: "member"))
        guest.transport.http.enqueue(.ticket)
        let join = guest.job { await guest.model.confirm(review) }
        try await asyncEventually("guest waits for proof") { guest.transport.sockets.first?.challenges.count == 1 }
        guard let socket = guest.transport.sockets.first, let nonce = socket.challenges.first?.nonce else {
            throw AsyncHarnessError.missingHandle
        }
        let sender = String(repeating: "g", count: 24)
        var connected = SyntheticServerFrame.connected("member", sequence: 40)
        connected.chatId = sender
        try socket.deliver(connected)
        try socket.deliver(.proof(nonce, sequence: 40))
        try await join.value("guest proves socket")
        guest.model.setChatForeground(true)
        let key = Data(repeating: 5, count: 32)
        guard let chat = guest.model.visibleChat, let wire = WatchPartyChatWire(roomKey: key, roomGeneration: SyntheticParty.generation) else {
            throw AsyncHarnessError.missingHandle
        }
        try asyncRequire(guest.model.localTiming == nil && !guest.model.sendRequest(.pause, ticket: chat.ticket),
                         "joining grants neither timing nor chat consent")
        guest.model.setChat(ticket: chat.ticket, enabled: true)
        try await guest.emitChat(#"{"kind":"chat.state","enabled":true}"#, on: socket)
        guard let ticket = guest.model.visibleChat?.ticket else { throw AsyncHarnessError.missingHandle }
        try asyncRequire(guest.model.sendRequest(.resume, ticket: ticket) && !guest.model.sendRequest(.ready, ticket: ticket),
                         "manual request uses the existing chat cooldown")
        try await asyncEventually("chat carries guest request") { socket.sent.contains { $0.kind == "chat.send" } }
        guard let sent = socket.sent.last(where: { $0.kind == "chat.send" }), let box = sent.ciphertext, let seq = sent.seq else {
            throw AsyncHarnessError.missingHandle
        }
        try asyncRequire(wire.open(box, sender: sender, sequence: seq) == "Resume please" && guest.performedControls.isEmpty &&
                         socket.publishes.isEmpty, "messages never control playback")
        let control = WatchPartyWire.Control(action: "play", mediaId: guest.titleToken, positionMs: 40_000)
        func deliver(_ sequence: Int64) async throws {
            var event = SyntheticServerFrame.event("sealed", sequence: sequence)
            event.ciphertext = WatchPartyWire.seal(control, roomKey: key, roomGeneration: SyntheticParty.generation,
                                                   leaderTerm: 1, serverSequence: sequence)
            try await guest.emit(event, on: socket)
        }
        try await deliver(41)
        guard let initial = guest.model.localTiming else { throw AsyncHarnessError.missingHandle }
        guest.model.adjustTiming(.behind, id: initial.id)
        try asyncRequire(guest.performedControls == [control] && guest.model.localTiming?.pending == true,
                         "no stored host control is replayed")
        try await deliver(42)
        try await deliver(43)
        try asyncRequire(guest.performedTiming.map { $0.offsetMs } == [0, -250, -250] &&
                         guest.performedTiming.map { $0.pending } == [false, true, false] &&
                         guest.performedControls == [control, control, control] && socket.publishes.isEmpty,
                         "offset never changes wire controls and only forces one correction")
        guest.loadToken = PlayerLoadToken(syntheticID: UUID())
        try await deliver(44)
        guest.model.adjustTiming(.ahead, id: initial.id)
        try asyncRequire(guest.model.localTiming?.offsetMs == 0 && guest.performedTiming.last?.offsetMs == 0,
                         "a replacement load clears correction and rejects stale buttons")
        guest.model.cancelAndDisconnect()
        try asyncRequire(guest.model.localTiming == nil && !guest.model.sendRequest(.ready, ticket: ticket), "leave clears both")
    }

    @MainActor
    static func remotePlaybackStaysInsideLocalTitle() async throws {
        func adjustment(_ action: String, _ ms: Int64, _ current: Double, _ duration: Double = 100)
            -> WatchPartyPlaybackAdjustment? {
            WatchPartyPlaybackAdjustment(.init(action: action, mediaId: SyntheticParty.title, positionMs: ms),
                                         currentTime: current, duration: duration)
        }
        for invalid in [0.0, -1, .infinity, .nan] {
            try asyncRequire(adjustment("seek", 0, 1, invalid) == nil, "duration must be known and positive")
        }
        for action in ["play", "pause", "seek"] {
            try asyncRequire(adjustment(action, -1, 0) == nil && adjustment(action, 100_000, 0) == nil &&
                             adjustment(action, 101_000, 0) == nil && adjustment(action, 86_400_001, 0, 90_000) == nil,
                             "reject positions outside the wire range or local title")
        }
        try asyncRequire(adjustment("unknown", 1, 0) == nil && adjustment("play", 1, .nan) == nil,
                         "invalid controls or clocks cannot drive the player")
        try asyncRequire(adjustment("seek", 99_000, 99) == .seek(95) &&
                         adjustment("seek", 29_987, 0, 30) == .seek(29.987),
                         "explicit seeks preserve the local end margin except on short clips")
        try asyncRequire(adjustment("play", 99_000, 99) == .aligned && adjustment("pause", 99_000, 95) == .aligned &&
                         adjustment("play", 99_000, 60) == .seek(95),
                         "late snapshots never rewind an aligned player or exceed the end margin")
        try asyncRequire(adjustment("pause", 10_000, 10.25) == .aligned && adjustment("pause", 10_000, 10.251) == .seek(10) &&
                         adjustment("play", 10_000, 11.5) == .aligned && adjustment("play", 10_000, 11.501) == .seek(10),
                         "pause and play use their own drift thresholds")
    }

    @MainActor
    static func guestEndAndExpiredResumeGiveFeedback() async throws {
        let guest = try PanelModelFixture()
        defer { guest.cleanup() }
        _ = try await replaceHostWithGuest(guest)
        guest.transport.http.leaveConfirmed = false
        guest.model.endPartyForEveryone()
        try await asyncEventually("unconfirmed guest End settles") { !guest.model.isBusy }
        try asyncRequire(!guest.model.connected && !guest.model.endedForEveryone &&
                         guest.model.errorText?.contains("couldn’t confirm") == true,
                         "an unconfirmed End stays visible even to a guest without a host reservation")
        var local = Date()
        let store = WatchPartyHostReservations(now: { local })
        let host = try PanelModelFixture(reservations: store)
        defer { host.cleanup() }
        _ = try await host.createHost()
        host.model.cancelAndDisconnect()
        try asyncRequire(host.model.canResumeParty, "resume was offered before the deadline")
        local = local.addingTimeInterval(86_400)
        await host.model.resumeParty()
        try asyncRequire(!host.model.canResumeParty && host.model.errorText?.contains("expired") == true &&
                         !host.transport.http.requests.contains { $0.kind == .resume },
                         "a stale resume tap explains expiry without using an expired handle")
    }

    @MainActor
    static func leaseFailurePreservesHostReservation() async throws {
        for action in ["invite", "leave"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            let socket = try await fixture.createHost()
            if action == "invite" {
                fixture.now += 1_801
                fixture.transport.http.enqueue(.inviteFailure(410))
                await fixture.model.newInvitation()
            } else {
                fixture.transport.http.leaveConfirmed = false
                fixture.model.endPartyForEveryone()
                try await asyncEventually("unconfirmed End resolves locally") { !fixture.model.isBusy }
            }
            try asyncRequire(!fixture.model.connected && socket.closeCount == 1 && fixture.model.canResumeParty &&
                             fixture.model.inviteURL == nil,
                             "an expired lease or unconfirmed End cannot erase the host’s return option")
        }
    }

    @MainActor
    static func hostInviteCannotOutliveItsOwner() async throws {
        let fixture = try PanelModelFixture()
        defer { fixture.cleanup() }
        let nearEnd = Int64(Date().timeIntervalSince1970 * 1_000) + 60_000
        let socket = try await fixture.createHost(expiry: nearEnd)
        try asyncRequire((1...60).contains(fixture.model.inviteSecondsRemaining),
                         "the original room deadline caps a fresh invite")
        fixture.now += 61
        let renewal = fixture.job { await fixture.model.newInvitation() }
        try await asyncEventually("the host requests a new link") { !fixture.transport.http.pending(.invite).isEmpty }
        guard let request = fixture.transport.http.pending(.invite).first else { throw AsyncHarnessError.missingHandle }
        fixture.model.cancelAndDisconnect()
        try fixture.transport.http.complete(request.id, .invitation(seconds: 1_800))
        try await renewal.value("retired invite response ignored")
        try asyncRequire(fixture.model.inviteURL == nil && !fixture.model.connected && !fixture.model.requestingInvitation &&
                         socket.closeCount == 1 && fixture.transport.http.leaveAttempts == 0 && fixture.model.canResumeParty,
                         "a late invite cannot restore a link after a break, and the host may still return")
    }

    @MainActor
    static func lateGuestFollowsFreshHostState() async throws {
        for playing in [true, false] {
            let host = try PanelModelFixture()
            let guest = try PanelModelFixture(accountID: "11234567-89ab-cdef-0123-456789abcdef")
            defer { host.cleanup(); guest.cleanup() }
            let leader = try await host.createHost()
            host.localPosition = 3_451_000
            host.isPlaying = playing
            guest.isPlaying = !playing
            guard let link = host.model.inviteURL else { throw AsyncHarnessError.missingHandle }
            guest.model.review(link.absoluteString)
            guard let preview = guest.model.preview else { throw AsyncHarnessError.missingHandle }
            try asyncRequire(guest.transport.http.requests.isEmpty && guest.performedControls.isEmpty,
                             "pasting a mid-playback invite still requires local confirmation")
            guest.transport.http.enqueue(.joined(41, role: "member"))
            guest.transport.http.enqueue(.ticket)
            let joining = guest.job { await guest.model.confirm(preview.id) }
            try await asyncEventually("guest waits for proof") { guest.transport.sockets.first?.challenges.count == 1 }
            guard let follower = guest.transport.sockets.first, let nonce = follower.challenges.first?.nonce else {
                throw AsyncHarnessError.missingHandle
            }
            try await host.emit(.event("member-joined", sequence: 41), on: leader)
            try follower.deliver(.connected("member", sequence: 41))
            try follower.deliver(.proof(nonce, sequence: 41))
            try await joining.value("late guest proves the connection")
            try asyncRequire(guest.performedControls.isEmpty && leader.publishes.isEmpty, "no unproven replay")
            host.localPosition += 4_000
            try await guest.emit(.event("member-ready", sequence: 42), on: follower)
            try await host.emit(.event("member-ready", sequence: 42), on: leader)
            try await host.grant(43, reserveCount: 1, on: leader)
            let snapshot = try await host.publication(0, on: leader)
            var event = SyntheticServerFrame.event("sealed", sequence: 43)
            event.ciphertext = leader.publishes[0].ciphertext
            try await guest.emit(event, on: follower)
            try await host.echo(0, on: leader)
            try asyncRequire(guest.performedControls == [snapshot] && guest.localPosition == host.localPosition &&
                             guest.isPlaying == playing && guest.model.isFollowing && host.performedControls.isEmpty &&
                             follower.publishes.isEmpty, "the same fresh host state reaches a late guest even when paused")
        }
    }

    @MainActor
    static func modestClockSkewKeepsTheFixedDeadline() async throws {
        let host = try PanelModelFixture()
        defer { host.cleanup() }
        let server = Date(timeIntervalSince1970: 2_000_000_000)
        let fixed = Int64(server.timeIntervalSince1970 + 86_400) * 1_000
        for lag in [5.0, 300.0] {
            let local = server.addingTimeInterval(-lag)
            var bytes: Data?
            let store = WatchPartyHostReservations(write: { bytes = $0 }, now: { local })
            let saved = store.save(hostHandle: SyntheticParty.hostHandle, expiresAtMs: fixed, for: host.auth)
            let reloaded = WatchPartyHostReservations(read: { bytes }, now: { local })
            try asyncRequire(saved?.expiresAtMs == fixed && reloaded.matching(host.auth) == saved &&
                             WatchPartyClientSession.hostLifetime(expiresAtMs: fixed, now: local) == 86_400,
                             "a slow clock keeps the server timestamp but cannot schedule more than one day")
        }
        let early = server.addingTimeInterval(-301)
        try asyncRequire(WatchPartyClientSession.hostLifetime(expiresAtMs: fixed, now: early) == nil &&
                         WatchPartyClientSession.hostLifetime(expiresAtMs: fixed, now: server.addingTimeInterval(86_400)) == nil,
                         "excessive skew and expired rooms are rejected")
    }

    @MainActor
    static func hostReturnIsPrivateAndScoped() async throws {
        var saved: Data?
        let store = WatchPartyHostReservations(write: { saved = $0 })
        let host = try PanelModelFixture(reservations: store)
        defer { host.cleanup() }
        let first = try await host.createHost()
        let oldKey = host.roomKey
        let original = store.matching(host.auth)
        host.model.cancelAndDisconnect()
        guard let data = saved, let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scope = fields["scope"] as? String, let digest = Data(base64Encoded: scope) else {
            throw AsyncHarnessError.assertion("a scoped host reservation was saved")
        }
        try asyncRequire(Set(fields.keys) == ["hostHandle", "expiresAtMs", "scope"] && digest.count == 64 &&
                         fields["hostHandle"] as? String == SyntheticParty.hostHandle &&
                         first.closeCount == 1 && host.transport.http.leaveAttempts == 0,
                         "only an opaque handle, expiry and digests persist after a local break")
        let restored = WatchPartyHostReservations(read: { data }, write: { saved = $0 })
        let different = try PanelModelFixture(profileID: UUID(), reservations: restored)
        defer { different.cleanup() }
        await different.model.resumeParty()
        try asyncRequire(!different.model.canResumeParty && different.transport.http.requests.isEmpty && saved != nil,
                         "a different adult profile cannot see, spend or clear the host reservation")
        let second = try PanelModelFixture(reservations: restored)
        defer { second.cleanup() }
        second.titleToken = "different_title"
        try asyncRequire(second.model.canResumeParty && second.transport.http.requests.isEmpty,
                         "a lobby return is scoped to this viewer even after changing films")
        second.titleToken = SyntheticParty.title
        second.mayReview = false
        await second.model.resumeParty()
        try asyncRequire(!second.model.canResumeParty && second.transport.http.requests.isEmpty,
                         "a child or locked profile cannot redeem the reservation")
        second.mayReview = true
        second.currentAuth = nil
        await second.model.resumeParty()
        try asyncRequire(!second.model.canResumeParty && second.transport.http.requests.isEmpty,
                         "the handle cannot substitute for a signed-in account")
        second.currentAuth = second.auth
        second.transport.http.enqueue(.resumeFailure(409))
        await second.model.resumeParty()
        try asyncRequire(second.model.canResumeParty && second.model.errorText?.contains("30 seconds") == true &&
                         second.transport.sockets.isEmpty, "an active host stays in charge until its old proof expires")
        for invalid in [ControlledHTTP.Reply.resumed(40, handle: String(repeating: "a", count: 32)),
                        .resumed(40, expiry: SyntheticParty.roomEnd + 1)] {
            second.transport.http.enqueue(invalid)
            await second.model.resumeParty()
            try asyncRequire(restored.matching(second.auth) == original && second.transport.sockets.isEmpty,
                             "a changed host handle or extended deadline cannot open a new socket")
        }
        let replacement = try await second.createHost(resuming: true)
        try asyncRequire(second.roomKey != oldKey && restored.matching(second.auth) == original &&
                         second.transport.http.requests.map(\.kind) == [.resume, .resume, .resume, .resume, .ticket] &&
                         second.transport.http.boundaryValid && second.model.connected && second.model.isHost,
                         "resuming keeps the fixed room deadline and generates a new local key")
        var closure = SyntheticServerFrame.event("room-closed", sequence: 41)
        closure.memberCount = 0
        try await second.emit(closure, on: replacement)
        try asyncRequire(saved == nil && !second.model.canResumeParty && !second.model.connected,
                         "an ordered room closure permanently retires the local return handle")
        for mode in ["expiry", "account", "ended", "explicit"] {
            var retained: Data? = data
            let isolated = WatchPartyHostReservations(read: { data }, write: { retained = $0 })
            let fresh = try PanelModelFixture(reservations: isolated)
            defer { fresh.cleanup() }
            if mode == "expiry" {
                let stale = WatchPartyHostReservations(read: { data }, write: { retained = $0 },
                    now: { Date(timeIntervalSince1970: Double(SyntheticParty.roomEnd) / 1_000) })
                try asyncRequire(stale.matching(fresh.auth) == nil, "the hard deadline applies across relaunch")
            } else if mode == "account" {
                let other = try PanelModelFixture(accountID: "11234567-89ab-cdef-0123-456789abcdef", reservations: isolated)
                defer { other.cleanup() }
                await other.model.resumeParty()
                try asyncRequire(!other.model.canResumeParty && other.transport.http.requests.isEmpty,
                                 "a different account cannot access or send the handle")
            } else if mode == "ended" {
                fresh.transport.http.enqueue(.resumeFailure(410))
                await fresh.model.resumeParty()
                try asyncRequire(!fresh.model.canResumeParty && fresh.transport.sockets.isEmpty, "a gone room stays gone")
            } else {
                _ = try await fresh.createHost(resuming: true)
                fresh.model.endPartyForEveryone()
                try await asyncEventually("end request completes") { !fresh.model.isBusy }
                try asyncRequire(fresh.transport.http.leaveAttempts == 1, "explicit end closes the room")
            }
            try asyncRequire(retained == nil, "retired reservations must be deleted")
        }
    }

    @MainActor
    static func chatNeedsConsentAndNeverOwnsPlayback() async throws {
        for id in [nil, "short", String(repeating: "!", count: 24), String(repeating: "a", count: 25)] as [String?] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            fixture.chatId = id
            fixture.model.setChatForeground(true)
            let socket = try await fixture.createHost()
            try await fixture.emitChat(#"{"kind":"chat.state","enabled":true}"#, on: socket)
            try asyncRequire(fixture.model.visibleChat == nil && socket.sent.allSatisfy { !$0.kind.hasPrefix("chat.") },
                             "missing or malformed optional advertisement leaves a playback-only socket")
        }
        for writable in [false, true] {
            let fixture = try PanelModelFixture(chatWritable: writable)
            defer { fixture.cleanup() }
            let sender = String(repeating: "z", count: 24)
            fixture.chatId = sender
            let socket = try await fixture.createHost()
            let prior = fixture.client.testingState
            try asyncRequire(fixture.model.visibleChat == nil, "background viewers cannot see or opt into chat")
            fixture.model.setChatForeground(true)
            guard let off = fixture.model.visibleChat, off.mode == .off, off.canWrite == writable else {
                throw AsyncHarnessError.assertion("valid optional chat always starts off")
            }
            fixture.model.setChat(ticket: off.ticket, enabled: true)
            try await asyncEventually("chat opt-in reaches the current socket") {
                socket.sent.contains { $0.kind == "chat.set" && $0.enabled == true }
            }
            try asyncRequire(!fixture.model.sendChat(ticket: off.ticket, text: "Wait for consent"),
                             "no message is sent before acknowledgement")
            try await fixture.emitChat(#"{"kind":"chat.state","enabled":true}"#, on: socket)
            guard let enabled = fixture.model.visibleChat, enabled.mode == .on, let key = fixture.roomKey,
                  let wire = WatchPartyChatWire(roomKey: key, roomGeneration: SyntheticParty.generation) else {
                throw AsyncHarnessError.missingHandle
            }
            fixture.model.closePanel()
            let peer = String(repeating: "p", count: 24)
            guard let message = wire.seal("Hello", sender: peer, sequence: 1) else { throw AsyncHarnessError.missingHandle }
            let chat = #"{"kind":"chat.message","sender":"\#(peer)","seq":1,"ciphertext":"\#(message)"}"#
            try await fixture.emitChat(chat, on: socket)
            try await fixture.emitChat(chat, on: socket)
            try await fixture.emitChat(#"{"kind":"chat.unknown","serverSequence":99999}"#, on: socket)
            try await fixture.emitChat(#"{"kind":"chat.message","seq":-1,"ciphertext":[]}"#, on: socket)
            guard let line = fixture.model.visibleChat?.lines.first else { throw AsyncHarnessError.missingHandle }
            try asyncRequire(line.text == "Hello" && fixture.model.visibleChat?.lines.count == 1 &&
                             fixture.client.testingState.serverSequence == prior.serverSequence &&
                             fixture.client.testingState.leaseDeadline == prior.leaseDeadline &&
                             fixture.performedControls.isEmpty && fixture.model.connected,
                             "foreground playback keeps opted-in chat while arbitrary chat frames never advance playback")
            try asyncRequire(fixture.model.sendChat(ticket: enabled.ticket, text: "Nice") == writable,
                             "TV can read but only phone, tablet and Mac may compose")
            await asyncDrain()
            let messages = socket.sent.filter { $0.kind == "chat.send" }
            try asyncRequire(messages.count == (writable ? 1 : 0), "write capability is checked before the socket")
            if let frame = messages.first, let box = frame.ciphertext, let sequence = frame.seq {
                try asyncRequire(wire.open(box, sender: sender, sequence: sequence) == "Nice",
                                 "chat uses a separate encrypted envelope")
            }
            fixture.model.setChatForeground(false)
            try asyncRequire(fixture.model.visibleChat == nil && line.text.isEmpty &&
                             !fixture.model.sendChat(ticket: enabled.ticket, text: "No"),
                             "backgrounding immediately clears even previously displayed text")
            try await asyncEventually("opt-out reaches the socket") {
                socket.sent.contains { $0.kind == "chat.set" && $0.enabled == false }
            }
            try await fixture.emitChat(#"{"kind":"chat.state","enabled":false}"#, on: socket)
            fixture.model.setChatForeground(true)
            try asyncRequire(fixture.model.visibleChat?.mode == .off && fixture.model.connected,
                             "returning never grants consent automatically")
            try await fixture.emit(.event("member-joined", sequence: 41), on: socket)
            try asyncRequire(fixture.client.testingState.serverSequence == 41 && socket.closeCount == 0,
                             "ordinary playback sequence remains usable after chat traffic")
        }
    }

    @MainActor
    static func chatFailuresAndOwnerLossStayLocal() async throws {
        for mode in ["failure", "account", "profile", "picture", "ended"] {
            let fixture = try PanelModelFixture()
            defer { fixture.cleanup() }
            fixture.chatId = String(repeating: "c", count: 24)
            fixture.model.setChatForeground(true)
            let socket = try await fixture.createHost()
            guard let off = fixture.model.visibleChat else { throw AsyncHarnessError.missingHandle }
            socket.failChatWrites = mode == "failure"
            fixture.model.setChat(ticket: off.ticket, enabled: true)
            if mode == "account" { fixture.currentAuth = nil }
            if mode == "profile" { fixture.mayReview = false }
            if mode == "picture" { fixture.model.setChatPictureInPicture(true) }
            if mode == "ended" { fixture.model.cancelAndDisconnect() }
            await asyncDrain()
            try asyncRequire(fixture.model.visibleChat == nil && !socket.sent.contains { $0.enabled == true },
                             "a queued enable cannot survive revoked authority, PiP, failure or teardown")
            if mode == "failure" || mode == "picture" {
                try await fixture.emit(.event("member-joined", sequence: 41), on: socket)
                try asyncRequire(fixture.model.connected && socket.closeCount == 0 && fixture.client.testingState.serverSequence == 41,
                                 "chat failures and PiP do not stop playback")
            }
        }
    }

    @MainActor
    static func phoneRequiresRoleAndConsent() async throws {
        for mode in ["absent", "disabled", "number", "missingID", "host", "guest", "muted", "owner", "writeFailure", "browse", "changed", "noPlayer"] {
            let fixture = try PanelModelFixture(chatWritable: false)
            defer { fixture.cleanup() }
            fixture.chatId = mode == "missingID" ? nil : String(repeating: "z", count: 24)
            fixture.chatPhone = mode == "absent" ? nil : mode != "disabled"
            fixture.malformedPhoneFlag = mode == "number"
            fixture.model.setChatForeground(true)
            fixture.hasPlayer = mode != "browse" && mode != "noPlayer"
            let host = mode != "guest"
            let socket = try await host ? fixture.createHost() : replaceHostWithGuest(fixture)
            let prior = fixture.client.testingState
            if mode == "missingID" {
                try asyncRequire(fixture.client.phone == nil && fixture.model.connected,
                                 "a phone flag without a chat identity has no authority")
                continue
            }
            guard let off = fixture.model.visibleChat else { throw AsyncHarnessError.missingHandle }
            fixture.model.startChatPhone(ticket: off.ticket)
            try asyncRequire(fixture.model.chatPhone == nil, "a phone never opts into chat")
            fixture.model.setChat(ticket: off.ticket, enabled: true)
            try await asyncEventually("chat opt-in before phone") {
                socket.sent.contains { $0.kind == "chat.set" && $0.enabled == true }
            }
            try await fixture.emitChat(#"{"kind":"chat.state","enabled":true}"#, on: socket)
            guard let chat = fixture.model.visibleChat, chat.mode == .on else { throw AsyncHarnessError.missingHandle }
            if ["absent", "disabled", "number"].contains(mode) {
                fixture.model.startChatPhone(ticket: chat.ticket)
                try asyncRequire(!fixture.model.canPairChatPhone && fixture.client.phone == nil &&
                                 fixture.model.chatPhone == nil && fixture.model.connected,
                                 "only an exact true phone advertisement enables pairing")
                continue
            }
            try asyncRequire(!chat.canWrite && fixture.model.canPairChatPhone, "TV readers can pair explicitly")
            socket.failChatWrites = mode == "writeFailure"
            fixture.model.startChatPhone(ticket: chat.ticket)
            if mode == "writeFailure" {
                try await asyncEventually("a failed open withdraws the local grant") { fixture.model.chatPhone == nil }
                try asyncRequire(fixture.model.connected && fixture.model.visibleChat?.mode == .on && socket.closeCount == 0,
                                 "phone failure leaves chat and playback available")
                continue
            }
            try await asyncEventually("phone request on proved socket") { socket.sent.last?.kind == "chat.phone.open" }
            guard let pair = socket.sent.last?.pair else { throw AsyncHarnessError.missingHandle }
            let ticket = String(repeating: "t", count: 32)
            let browser = String(repeating: "b", count: 24)
            let issued = #"{"kind":"chat.phone.ticket","pair":"\#(pair)","ticket":"\#(ticket)","expiresIn":120}"#
            try await fixture.emitChat(issued, on: socket)
            guard let code = fixture.model.chatPhone, let link = code.url, let key = link.fragment?.split(separator: "=").last
            else { throw AsyncHarnessError.assertion("phone code requires the correct receipt") }
            if mode == "owner" {
                fixture.titleToken = "another-title"
                fixture.client.phone?.update()
                try asyncRequire(fixture.model.chatPhone == nil && code.url == nil, "title replacement erases a pending code")
                continue
            }
            let pending = #"{"kind":"chat.phone.pending","pair":"\#(pair)","phone":"\#(browser)","code":"001234","expiresIn":100}"#
            try await fixture.emitChat(pending, on: socket)
            guard let approval = fixture.model.chatPhone, approval.code == "001234", approval.host == host else {
                throw AsyncHarnessError.assertion("approval bound to proved role")
            }
            try asyncRequire(code.url == nil && fixture.model.isPairingChatPhone, "the scanned QR is discarded")
            if mode == "muted" {
                fixture.model.closePanel()
                fixture.model.approveChatPhone(ticket: approval.ticket, remote: true)
                try await asyncEventually("back revokes pending pairing") { socket.sent.last?.kind == "chat.phone.cancel" }
                try asyncRequire(approval.code == nil && fixture.model.chatPhone == nil && fixture.model.connected,
                                 "closing a pending code cannot later share chat or end playback")
                continue
            }
            let attached = fixture.hasPlayer
            fixture.hasPlayer = false
            try asyncRequire(fixture.model.canControlFromPhone == host,
                             "the host controls option survives a missing player during rendering")
            fixture.hasPlayer = attached
            if !host {
                fixture.model.approveChatPhone(ticket: approval.ticket, remote: true)
                try asyncRequire(fixture.model.chatPhone?.state == .confirming, "guest cannot offer remote controls")
            }
            fixture.model.approveChatPhone(ticket: approval.ticket, remote: host)
            try await asyncEventually("scoped approval") {
                socket.sent.last?.kind == "chat.phone.approve" && socket.sent.last?.phone == browser && socket.sent.last?.remote == host
            }
            let receipt = #"{"kind":"chat.phone.on","pair":"\#(pair)","phone":"\#(browser)","remote":\#(host)}"#
            try await fixture.emitChat(receipt, on: socket)
            fixture.model.closePanel()
            try asyncRequire(fixture.model.chatPhone?.state == .linked && !fixture.model.isPairingChatPhone,
                             "watching with the panel closed retains approved access")
            if mode == "browse" || mode == "changed" {
                fixture.hasPlayer = false
                fixture.model.playbackChanged()
                fixture.client.phone?.update()
                try asyncRequire(fixture.model.chatPhone?.remote == true, "browsing keeps the approved phone")
                fixture.hasPlayer = true
                fixture.loadToken = PlayerLoadToken(syntheticID: UUID())
                fixture.model.playbackChanged()
                fixture.client.phone?.update()
                try asyncRequire(fixture.model.chatPhone?.remote == true, "an accepted load binds the approved phone")
            }
            let raw = String(key).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            guard let bytes = Data(base64Encoded: raw + "="), bytes.count == 32 else { throw AsyncHarnessError.missingHandle }
            let aad = Data("vortx/watch-party/phone/control/v1\n\(SyntheticParty.generation)\n\(browser)\n1".utf8)
            guard let cipher = try AES.GCM.seal(Data("pause".utf8), using: SymmetricKey(data: bytes), authenticating: aad).combined
            else { throw AsyncHarnessError.missingHandle }
            let box = cipher.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let instruction = #"{"kind":"chat.phone.control","pair":"\#(pair)","phone":"\#(browser)","seq":1,"box":"\#(box)"}"#
            try await fixture.emitChat(instruction, on: socket)
            if mode == "noPlayer" {
                try await asyncEventually("no player rejects rather than queues a phone command") {
                    socket.sent.last?.kind == "chat.phone.result" && socket.sent.last?.ok == false
                }
                try asyncRequire(fixture.phoneActions.isEmpty && fixture.model.chatPhone?.remote == true,
                                 "a denied command does not remove a phone while browsing")
            } else if host {
                try await asyncEventually("the approved host accepted an encrypted button (\(mode))") {
                    socket.sent.contains { $0.kind == "chat.phone.result" && $0.seq == 1 && $0.ok == true }
                }
                try asyncRequire(fixture.phoneActions == [.pause], "only a host applies the encrypted input once")
                fixture.model.setChatPictureInPicture(true)
                try await asyncEventually("PiP revokes the phone") { socket.sent.contains { $0.kind == "chat.phone.cancel" } }
                try await fixture.emitChat(instruction, on: socket)
                try asyncRequire(fixture.model.chatPhone == nil && fixture.phoneActions == [.pause],
                                 "PiP retires the phone before another input")
            } else {
                try asyncRequire(fixture.model.chatPhone == nil && fixture.phoneActions.isEmpty,
                                 "even a valid encrypted command cannot control a guest")
            }
            try asyncRequire(fixture.model.connected && fixture.client.testingState.serverSequence == prior.serverSequence &&
                             fixture.client.testingState.leaseDeadline == prior.leaseDeadline && socket.closeCount == 0 &&
                             fixture.performedControls.isEmpty && fixture.transport.http.leaveAttempts == 0,
                             "phone traffic never impersonates an ordered host frame or extends a proof")
            try await fixture.emit(.event("member-joined", sequence: 41), on: socket)
            try asyncRequire(fixture.client.testingState.serverSequence == 41, "playback ordering still works")
        }
    }

    @MainActor
    static func guestLaunchSurvivesOnlyItsOwnSelection() async throws {
        let intent = WatchPartyGuestIntent()
        let a = "movie-a", b = "episode-b"
        try asyncRequire(intent.begin(a, automatic: nil, current: { true }) == nil, "a guest cannot launch with no selection")
        try asyncRequire(!intent.select(a) && intent.route == nil, "normal browsing cannot start playback")
        intent.open(a, current: { false })
        guard let hidden = intent.route else { throw AsyncHarnessError.missingHandle }
        try asyncRequire(intent.begin(a, automatic: hidden, current: { true }) == nil, "wrong parked page rejected")
        intent.open(a, current: { true })
        guard let route = intent.route,
              let launch = intent.begin(a, automatic: route, current: { true }) else { throw AsyncHarnessError.missingHandle }
        try asyncRequire(launch.automatic && launch.isCurrent && !intent.allows(route), "one-use countdown")
        _ = intent.select(b)
        _ = intent.select(a)
        await Task.yield()
        try asyncRequire(!launch.isCurrent, "late media after A to B to A must not launch")
        guard let tapped = intent.begin(a, automatic: nil, current: { true }) else { throw AsyncHarnessError.missingHandle }
        intent.decline(a)
        await Task.yield()
        try asyncRequire(!tapped.isCurrent && !intent.select(nil) && intent.select(a), "manual pick cancels a pending resolver and survives browse")
        intent.open(a, current: { true })
        try asyncRequire(intent.route == nil, "no second countdown without a different title")
        try asyncRequire(!intent.select(b), "new episode permits a local choice")
        try asyncRequire(intent.begin(a, automatic: nil, current: { true }) == nil, "a retired title cannot reacquire permission")
        guard let guest = intent.begin(b, automatic: nil, current: { true }) else { throw AsyncHarnessError.missingHandle }
        intent.suspend()
        await Task.yield()
        try asyncRequire(!guest.isCurrent && intent.route == nil, "inactive viewers cannot launch from a pending receipt")
        guard let last = intent.begin(b, automatic: nil, current: { true }) else { throw AsyncHarnessError.missingHandle }
        intent.reset()
        try asyncRequire(!last.isCurrent && intent.route == nil, "leaving revokes outstanding manual admission")
    }

    @MainActor
    static func roomWriterOutlivesPlayer() async throws {
        let host = try PanelModelFixture()
        defer { host.cleanup() }
        let socket = try await host.createHost()
        let room = host.model!
        let original = host.ownerGeneration
        host.model.send("seek", positionMs: 9_000)
        try await asyncEventually("transport reserves old A") {
            socket.sent.filter { $0.kind == "reserve" }.count == 1
        }
        host.hasPlayer = false
        room.playbackChanged()
        var counter = 0
        func attach(_ id: UUID, title: String, offset: Int64) {
            let context = WatchPartyClientSession.ApplyContext(target: host.target, auth: host.auth, titleToken: title,
                playbackSessionID: "live", loadToken: PlayerLoadToken(syntheticID: UUID()), localOwnerGeneration: id)
            room.attach(id, current: { context }, snapshot: { .init(action: "pause", mediaId: title, positionMs: offset) },
                title: { nil }, selection: { nil }, performControl: { _, _ in counter += 1; return true },
                performPhoneControl: { _ in counter += 1; return true })
        }
        let b = UUID(), a2 = UUID()
        attach(b, title: "another-title", offset: 7)
        attach(a2, title: SyntheticParty.title, offset: 8)
        room.detach(b)
        try await host.grant(41, reserveCount: 1, on: socket)
        let first = try await host.publication(0, on: socket)
        try asyncRequire(first == .browse, "a reserved seek for A cannot be sent to replacement A")
        try await host.echo(0, on: socket)
        try await host.grant(42, reserveCount: 2, on: socket)
        let second = try await host.publication(1, on: socket)
        try asyncRequire(second.positionMs == 8 && second.action == "pause", "the current attachment is sampled next")
        room.detach(a2)
        try await host.echo(1, on: socket)
        try await host.grant(43, reserveCount: 3, on: socket)
        let last = try await host.publication(2, on: socket)
        try await host.echo(2, on: socket)
        try asyncRequire(host.ownerGeneration == original && room.connected && last == .browse && counter == 0 &&
                         socket.closeCount == 0 && host.transport.http.leaveAttempts == 0,
                         "freshly detached sent echo leaves room live in the lobby")
        host.mayReview = false
        try await host.emit(.event("member-ready", sequence: 44), on: socket)
        try asyncRequire(!room.connected && room.roomState == nil, "profile or PIN retirement ends local access")
    }

    @MainActor
    static func lobbyWireIsStrict() async throws {
        let key = Data(repeating: 5, count: 32)
        func open(_ raw: String) throws -> WatchPartyWire.Control? {
            let aad = WatchPartyWire.associatedData(roomGeneration: SyntheticParty.generation, leaderTerm: 1, serverSequence: 41)!
            let box = try AES.GCM.seal(Data(raw.utf8), using: SymmetricKey(data: key), authenticating: aad)
            return WatchPartyWire.open(box.combined!.base64EncodedString(), roomKey: key,
                roomGeneration: SyntheticParty.generation, leaderTerm: 1, serverSequence: 41)
        }
        let id = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: "tt1234567:2:3")!
        let valid = #"{"action":"select","mediaId":"\#(id)","positionMs":0,"selection":{"type":"series","id":"tt1234567","title":"Sample film","overview":"A mystery.","poster":"/sample.jpg","season":2,"episode":3}}"#
        let vector = WatchPartyWire.open("AAECAwQFBgcICQoLPCC3eLGMrXWve7X41IUdDvf0qxadHjsVWS6BpydLLcFrX5y414d+yxvMEN/xs39/nx8Cwz2k8r9L9nVfYYKqm5sRlzeR/GQ3RXaGTJ/gfYFM46YMOxBxUs3RvL8dnNzuv5E2iIZ7szjqZU7Xak8DDN8VC86Q5wm4JJt196CSGj+JYTTzguDpfyqVIdVRv274FKCLUBVF9jn4fcRVlaSMnOX++2LLxe4/hwSon6z0ptHyp6RRq8Ya2BK+uelT6ZWDfD/+n3//7OsYN7GFl3Drt88UiBEfLJiCFPDpqC9qtchvAbHfj1NsQTdlgjvIbMXHhD6i0Hu2jFz9aJeecB4=",
            roomKey: Data(0...31), roomGeneration: String(repeating: "G", count: 24), leaderTerm: 1, serverSequence: 7)
        try asyncRequire(vector?.selection?.episode == 3 && vector?.selection?.title == "The Test",
                         "the deterministic cross-platform lobby vector opens")
        let forgedHint = valid.replacingOccurrences(of: "\"episode\":3", with: "\"episode\":3,\"match\":\"\(id)\"")
        let hintedSelection = try open(forgedHint)
        let acceptedPlayback = try open(forgedHint.replacingOccurrences(of: "\"select\"", with: "\"play\""))
        try asyncRequire(hintedSelection == nil && acceptedPlayback?.selection?.match == id,
                         "only an accepted host playback stream can carry the comparison hint")
        try asyncRequire(WatchPartyWire.Selection.publicTitle("Fate/stay night") == "Fate stay night" &&
                         WatchPartyWire.Selection.publicTitle("https://sample.invalid/show") == nil &&
                         WatchPartyWire.Selection.publicTitle("token=private/name") == nil &&
                         WatchPartyWire.Selection.publicTitle("media/some/file") == nil,
                         "only isolated slash punctuation in a public title may be normalized")
        let result = try open(valid)
        try asyncRequire(result?.selection?.title == "Sample film" && result?.isPlayback == false,
                         "selection is a bounded poster card, never a playback command")
        let browse = #"{"action":"browse","mediaId":"vortx_lobby_v1","positionMs":0}"#
        let lobby = try open(browse)
        try asyncRequire(lobby == .browse, "exact browse state accepted")
        for (field, change) in [
            ("select", "browse"), ("\"positionMs\":0", "\"positionMs\":true"),
            ("\"positionMs\":0", "\"positionMs\":1"), ("\"season\":2", "\"season\":2.0"),
            ("\"episode\":3", "\"episode\":3,\"other\":0"), ("\"episode\":3", "\"episode\":3,\"match\":\"bad\""),
            ("Sample film", "www.example.invalid"), ("Sample film", "[poster](link)"),
            ("Sample film", "clientSecret: hidden"), ("Sample film", "signature: hidden"),
            ("Sample film", "sessionKey: hidden"), ("Sample film", "authKey: hidden"),
            ("Sample film", "passwd: hidden"), ("Sample film", "mailto: person"),
            ("Sample film", "id_token: hidden"), ("Sample film", "eyJwk.xp4yf.b12"),
            ("Sample film", "a\\u202Eb"), ("Sample film", "token=secret"),
            ("Sample film", String(repeating: "é", count: 121)), ("Sample film", "line\\nbreak"),
            ("tt1234567", "file:/local"), ("/sample.jpg", "/sample.jpg?token=abc"),
            ("A mystery.", "contact@example.invalid"), ("A mystery.", String(repeating: "a", count: 1401))
        ] {
            let invalid = try open(valid.replacingOccurrences(of: field, with: change))
            try asyncRequire(invalid == nil, "forged card or malformed action rejected")
        }
        for action in ["select", "play", "pause", "seek"] {
            let other = valid.replacingOccurrences(of: "select\"", with: "\(action)\"")
                .replacingOccurrences(of: "\"episode\":3", with: "\"episode\":4")
            let forged = try open(other)
            try asyncRequire(forged == nil, "valid digest for another episode never reaches display or playback")
        }
        let malformed = try open(browse.replacingOccurrences(of: "vortx_lobby_v1", with: "video"))
        try asyncRequire(malformed == nil, "browse sentinel must match")
    }

    @MainActor
    static func lobbySurvivesPlayerChanges() async throws {
        let host = try PanelModelFixture(), guest = try PanelModelFixture()
        defer { host.cleanup(); guest.cleanup() }
        host.hasPlayer = false
        guest.hasPlayer = false
        host.chatId = String(repeating: "a", count: 24)
        host.model.setChatForeground(true)
        let leader = try await host.createHost()
        guard let off = host.model.visibleChat, let link = host.model.inviteURL else { throw AsyncHarnessError.missingHandle }
        host.model.setChat(ticket: off.ticket, enabled: true)
        try await asyncEventually("lobby chat opts in") { leader.sent.last?.kind == "chat.set" }
        try await host.emitChat(#"{"kind":"chat.state","enabled":true}"#, on: leader)
        guard let ticket = host.model.visibleChat?.ticket else { throw AsyncHarnessError.missingHandle }
        guest.model.review(link.absoluteString)
        guard let review = guest.model.preview else { throw AsyncHarnessError.missingHandle }
        guest.transport.http.enqueue(.joined(40, role: "member"))
        guest.transport.http.enqueue(.ticket)
        let joining = guest.job { await guest.model.confirm(review.id) }
        try await asyncEventually("join without any player") { guest.transport.sockets.first?.challenges.count == 1 }
        guard let follower = guest.transport.sockets.first, let nonce = follower.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
        try follower.deliver(.connected("member", sequence: 40))
        try follower.deliver(.proof(nonce, sequence: 40))
        try await joining.value("lobby join proves socket")
        try await host.emit(.event("member-ready", sequence: 41), on: leader)
        try await guest.emit(.event("member-ready", sequence: 41), on: follower)
        func transfer(_ index: Int, action: String) async throws {
            let sequence = Int64(index + 42)
            try await host.grant(sequence, reserveCount: index + 1, on: leader)
            let notice = try await host.publication(index, on: leader)
            try asyncRequire(notice.action == action, "lobby sends fresh host state")
            var event = SyntheticServerFrame.event("sealed", sequence: sequence)
            event.ciphertext = leader.publishes[index].ciphertext
            try await guest.emit(event, on: follower)
            try await host.echo(index, on: leader)
            try asyncRequire(guest.client.testingState.serverSequence == sequence && host.model.connected &&
                             guest.model.connected && host.model.visibleChat?.ticket == ticket &&
                             host.model.inviteURL == link, "one socket, key, invitation and opted-in chat survive")
        }
        try await transfer(0, action: "browse")
        let card = WatchPartyWire.Selection(type: "movie", id: "tt1234567", title: "Sample film", overview: "A film.",
                                             poster: "/sample.jpg", season: 0, episode: 0)
        let token = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: card.id)!
        host.model.choose(card, mediaID: token)
        try await transfer(1, action: "select")
        try asyncRequire(guest.model.roomState?.selection == card && guest.performedControls.isEmpty, "notice is not authority")
        host.titleToken = token
        host.hasPlayer = true
        host.isPlaying = true
        host.model.playbackChanged()
        try await transfer(2, action: "play")
        guest.hasPlayer = true
        host.model.send("seek", positionMs: 2_000)
        try await transfer(3, action: "seek")
        try asyncRequire(!guest.model.isFollowing && guest.performedControls.isEmpty, "mismatched player never moves")
        guest.titleToken = token
        guest.model.playbackChanged()
        host.model.send("pause", positionMs: 2_100)
        try await transfer(4, action: "pause")
        try asyncRequire(guest.model.isFollowing && guest.performedControls.count == 1, "fresh match resumes sync")
        host.hasPlayer = false
        host.model.playbackChanged()
        try await transfer(5, action: "browse")
        try asyncRequire(!guest.model.isFollowing && guest.performedControls.count == 1 &&
                         guest.model.roomState?.action == "browse" && guest.transport.sockets.count == 1 &&
                         host.transport.sockets.count == 1, "leaving playback never leaves the party")
        guest.model.cancelAndDisconnect()
        try asyncRequire(!guest.model.connected && host.model.connected && guest.transport.http.leaveAttempts == 0 &&
                         guest.model.roomState == nil, "guest leaves locally without terminating the host")
    }

    @MainActor
    static func main() async {
        let groups: [(String, @MainActor () async throws -> Void)] = [
            ("local timing, reset, fresh admission and chat requests", localTimingAndChatRequestsStayWithTheGuest),
            ("guest countdown, manual picks and asynchronous launch retirement", guestLaunchSurvivesOnlyItsOwnSelection),
            ("late reservation, A-B-A and sent echo stay in one verified room", roomWriterOutlivesPlayer),
            ("lobby wire rejects active content and malformed notices", lobbyWireIsStrict),
            ("lobby survives browsing, late join, matching playback and exit", lobbySurvivesPlayerChanges),
            ("phone consent, QR, host controls and guest isolation", phoneRequiresRoleAndConsent),
            ("explicit optional chat and independent playback ordering", chatNeedsConsentAndNeverOwnsPlayback),
            ("chat failure, PiP and owner fencing", chatFailuresAndOwnerLossStayLocal),
            ("guest End and stale host return show explicit feedback", guestEndAndExpiredResumeGiveFeedback),
            ("lease lapse and unconfirmed End keep the host return option", leaseFailurePreservesHostReservation),
            ("an invitation cannot outlive its room or local owner", hostInviteCannotOutliveItsOwner),
            ("late guests follow the live or paused host", lateGuestFollowsFreshHostState),
            ("bounded clock skew keeps the exact server deadline", modestClockSkewKeepsTheFixedDeadline),
            ("private host return preserves day cutoff and rotates keys", hostReturnIsPrivateAndScoped),
            ("remote playback respects the local title and drift margins", remotePlaybackStaysInsideLocalTitle),
            ("rapid host actions coalesce behind a bounded rolling admission window", burstSeeksWaitForTheLatestControl),
            ("cancelled bootstrap never ends another device’s party", cancelledBootstrapNeverEndsTheRoom),
            ("periodic host sync and timer retirement", hostSnapshotsArePeriodicAndScoped),
            ("private one-use TV pairing and consent", phonePairingIsPrivateAndOneUse),
            ("exact beta gate and private readiness", betaAvailabilityIsExact),
            ("readiness rechecks viewer and consent", readinessMustSurviveConsent),
            ("panel dismissal, member status and invite expiry", panelDismissalAndPrivateInviteExpiry),
            ("invite review and decline are local", reviewRequiresConsent),
            ("stale viewer or media cannot confirm", changedPreviewIsInert),
            ("pending invite is viewer scoped and one use", pendingRequiresSameViewer),
            ("confirmed guest joins only once", confirmedGuestJoinsOnce),
            ("replacement guest leaves only as its owner", replacementGuestLeavesOnlyAsItsOwner),
            ("guest leave precedes pending receive and rechecks profile", guestLeaveReservesBeforePendingReceive),
            ("late join response cannot authorise a socket", lateJoinDoesNotConnect),
            ("slow outbound retains and coalesces ready replay", slowOutboundCoalescesReadiness),
            ("actual replay samples snapshot after same-turn local seek", snapshotSampledAtGuardedTaskEntry),
            ("actual replay task canceled before actor entry emits no reserve", cancelBeforeReplayTaskEntry),
            ("actual model queues latest seek and suppresses old own-echo mutation", queuedLatestSeekSurvivesOldOwnEcho),
        ]
        var failures = 0
        for (label, group) in groups {
            do {
                try await group()
                await asyncDrain()
                print("PASS actual PanelModel async regression: " + label)
            } catch AsyncHarnessError.assertion(let assertion) {
                failures += 1
                print("FAIL actual PanelModel async regression: " + label + " [" + assertion + "]")
            } catch {
                failures += 1
                print("FAIL actual PanelModel async regression: " + label + " [unexpected failure category]")
            }
        }
        print("Actual PanelModel async regressions: \(groups.count - failures)/\(groups.count) passed")
        if failures != 0 { Foundation.exit(1) }
    }
}
