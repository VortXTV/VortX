// Standalone regressions for the production WatchPartyPanelModel.
// Run from the repository root on macOS with Swift 6:
//   python3 scripts/test-watch-party-regressions.py
// The runner extracts the exact model from app/SourcesShared/WatchPartyRoomPanel.swift
// and compiles its real Session, auth, credential, HTTP, wire and invite helpers.
// The injected player position and transport scheduling are synthetic. No live
// player/account/network or wall-clock sleep is used; sensitive payloads are not printed.
import Foundation

@MainActor
private final class PanelModelFixture {
    let transport: ControlledTransport
    let authority: CredentialScopeRegistry
    let auth: VortXWatchPartyAuthSnapshot
    var currentAuth: VortXWatchPartyAuthSnapshot?
    let client: WatchPartyClientSession
    private(set) var model: WatchPartyPanelModel!
    var ownerGeneration = UUID()
    let target = PlaybackMutationTarget(syntheticID: UUID())
    var loadToken = PlayerLoadToken(syntheticID: UUID())
    var mayReview = true
    var now: TimeInterval = 100
    var titleToken = SyntheticParty.title
    var sessionID = "synthetic-model-playback-session"
    var localPosition: Int64 = 100
    var isPlaying = false
    private(set) var snapshotPositions: [Int64] = []
    private(set) var performedControls: [WatchPartyWire.Control] = []
    private(set) var ownerRotations = 0
    private(set) var roomKey: Data?
    private var cancellations: [@MainActor () -> Void] = []

    init(accountID: String = "01234567-89ab-cdef-0123-456789abcdef") throws {
        let transport = ControlledTransport()
        let authority = CredentialScopeRegistry()
        self.transport = transport
        self.authority = authority
        guard let scope = CredentialScope(canonicalRemoteAccountID: accountID),
              let capture = authority.tryBind(scope),
              authority.establishAuthenticatedOwner(capture) != nil,
              let auth = VortXWatchPartyAuthCapturePolicy.capture(
                isSignedIn: true, bearer: "synthetic-model-session-\(accountID)", accountID: accountID,
                profileID: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"),
                generation: 7, credential: capture, authority: authority, profileGeneration: UUID()) else {
            throw AsyncHarnessError.assertion("real isolated model auth capture")
        }
        self.auth = auth
        currentAuth = auth
        client = WatchPartyClientSession(testing: transport.dependencies,
                                         monotonicNow: { transport.scheduler.now })
        model = WatchPartyPanelModel(client: client,
            performControl: { [weak self] control in
                guard let self else { return false }
                self.performedControls.append(control)
                self.localPosition = control.positionMs
                if control.action == "play" { self.isPlaying = true }
                if control.action == "pause" { self.isPlaying = false }
                return true
            },
            currentAuth: { [weak self] in self?.currentAuth },
            currentContext: { [weak self] in self?.context },
            inviteAllowed: { [weak self] in self?.mayReview == true },
            localTitle: { WatchPartyInviteLink.localTitle(name: "Sample film", season: 2, episode: 3) },
            previewTime: { [weak self] in self?.now ?? 0 },
            currentPlaybackSnapshot: { [weak self] in
                guard let self else { return nil }
                self.snapshotPositions.append(self.localPosition)
                return .init(action: self.isPlaying ? "play" : "pause",
                             mediaId: SyntheticParty.title, positionMs: self.localPosition)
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

    func createHost() async throws -> ControlledSocket {
        transport.http.enqueue(.created(40))
        transport.http.enqueue(.ticket)
        let create = job { await self.model.create() }
        try await asyncEventually("actual model creates socket") { self.transport.sockets.count == 1 }
        guard let socket = transport.sockets.first else { throw AsyncHarnessError.missingHandle }
        try await asyncEventually("actual model waits for initial proof") {
            socket.challenges.count == 1 && socket.pending.count == 1
        }
        guard let nonce = socket.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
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
                         ownerRotations == 1 && transport.http.boundaryValid && transport.socketBoundaryValid,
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
        for bad in [raw + "&v=1", raw + " ", raw + "#", raw + String(repeating: "x", count: 1_025),
                    raw.replacingOccurrences(of: "/watch-party", with: "/%77atch-party"),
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
        for reason in ["auth", "profile", "owner", "load", "session", "title", "expired", "backwards"] {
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
        fixture.transport.http.enqueue(.joined(40, role: "guest"))
        fixture.transport.http.enqueue(.ticket)
        let join = fixture.job { await fixture.model.confirm(id) }
        try await asyncEventually("confirmed guest alone opens a socket") { fixture.transport.sockets.count == 1 }
        await fixture.model.confirm(id)
        guard let socket = fixture.transport.sockets.first else { throw AsyncHarnessError.missingHandle }
        try await asyncEventually("guest proof") { socket.challenges.count == 1 && socket.pending.count == 1 }
        guard let nonce = socket.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
        try socket.deliver(.proof(nonce, sequence: 40))
        try await join.value("guest connected following consent")
        await fixture.model.confirm(id)
        try asyncRequire(fixture.transport.http.requests.map(\.kind) == [.join, .ticket] &&
                         fixture.transport.http.boundaryValid && fixture.transport.socketBoundaryValid &&
                         fixture.model.status == "Connected · guest" && fixture.model.preview == nil,
                         "exactly one join and ticket follow the one-use choice")
    }

    @MainActor
    private static func replaceHostWithGuest(_ fixture: PanelModelFixture) async throws -> ControlledSocket {
        let host = try await fixture.createHost()
        let id = try fixture.review()
        fixture.transport.http.enqueue(.joined(40, role: "guest"))
        fixture.transport.http.enqueue(.ticket)
        let join = fixture.job { await fixture.model.confirm(id) }
        try await asyncEventually("replacement guest socket") { fixture.transport.sockets.count == 2 }
        let guest = fixture.transport.sockets[1]
        try await asyncEventually("replacement guest proof") {
            guest.challenges.count == 1 && guest.pending.count == 1
        }
        guard let nonce = guest.challenges.first?.nonce else { throw AsyncHarnessError.missingHandle }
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
            fixture.model.cancelAndDisconnect()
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
            fixture.model.cancelAndDisconnect()
            let revoked = fixture.client.testingState
            try asyncRequire(revoked.generation != before && revoked.socketID == nil &&
                             guest.closeCount == 1 && fixture.model.isBusy && fixture.transport.http.leaveAttempts == 0,
                             "guest membership is detached and socket closed before the first suspension")
            fixture.model.cancelAndDisconnect()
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
        try fixture.transport.http.complete(request.id, .joined(40, role: "guest"))
        try await join.value("retired guest request settles")
        try asyncRequire(fixture.transport.http.requests.map(\.kind) == [.join] && fixture.transport.sockets.isEmpty &&
                         fixture.model.status == "Disconnected", "replacement load blocks ticket and client publication")
    }

    @MainActor
    static func main() async {
        let groups: [(String, @MainActor () async throws -> Void)] = [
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
