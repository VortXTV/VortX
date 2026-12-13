import SwiftUI

/// Main-actor UI adapter around the reviewed transport. Callers own playback identity and pass
/// fresh contexts; this view never reads engine/account internals or auto-joins a deep link.
@MainActor
final class WatchPartyPanelModel: ObservableObject {
    typealias Auth = VortXWatchPartyAuthSnapshot
    typealias Context = WatchPartyClientSession.ApplyContext

    @Published private(set) var status = "Disconnected"
    @Published private(set) var inviteURL: URL?
    @Published private(set) var isBusy = false
    @Published private(set) var errorText: String?

    struct Preview {
        let id = UUID()
        let title: String?
    }
    @Published private(set) var preview: Preview?
    private var approval: (invite: WatchPartyInvite, context: Context, revision: UUID, opened: TimeInterval)?
    private let inviteAllowed: @MainActor () -> Bool
    private let localTitle: @MainActor () -> String?
    private let previewTime: @MainActor () -> TimeInterval
    private let client: WatchPartyClientSession
    private let currentAuth: @MainActor () -> Auth?
    private let currentContext: @MainActor () -> Context?
    private let currentPlaybackSnapshot: @MainActor () -> WatchPartyWire.Control?
    private let ownerGeneration: @MainActor () -> UUID
    private let ownerWillReconnect: @MainActor () -> Void
    private var operationID = UUID()
    private var connected = false
    private var isHost = false
    private var sessionAuth: Auth?
    private var initialReplayTask: Task<Void, Never>?
    private var initialReplayObligation = WatchPartyReplayObligation()
    private var outboundControlInFlight = false
    private var pendingLocalEcho: WatchPartyWire.Control?
    private var queuedLocalControl: (control: WatchPartyWire.Control, auth: Auth, context: Context)?

    init(client: WatchPartyClientSession = WatchPartyClientSession(),
         performControl: @escaping @MainActor (WatchPartyWire.Control) -> Bool,
         currentAuth: @escaping @MainActor () -> Auth?,
         currentContext: @escaping @MainActor () -> Context?,
         inviteAllowed: @escaping @MainActor () -> Bool,
         localTitle: @escaping @MainActor () -> String?,
         previewTime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         currentPlaybackSnapshot: @escaping @MainActor () -> WatchPartyWire.Control? = { nil },
         ownerGeneration: @escaping @MainActor () -> UUID,
         ownerWillReconnect: @escaping @MainActor () -> Void = {}) {
        self.client = client
        self.performControl = performControl
        self.currentAuth = currentAuth
        self.currentContext = currentContext
        self.inviteAllowed = inviteAllowed
        self.localTitle = localTitle
        self.previewTime = previewTime
        self.currentPlaybackSnapshot = currentPlaybackSnapshot
        self.ownerGeneration = ownerGeneration
        self.ownerWillReconnect = ownerWillReconnect
        client.onDisconnected = { [weak self] in
            guard let self, self.connected else { return }
            self.clearReview()
            self.connected = false
            self.isHost = false
            self.sessionAuth = nil
            self.initialReplayTask?.cancel(); self.initialReplayTask = nil
            self.initialReplayObligation.cancel()
            self.queuedLocalControl = nil
            // create/join/leave already rotate before their own local teardown. Only an
            // unsolicited live-session loss needs a fresh caller generation here.
            if !self.isBusy { self.ownerWillReconnect() }
            self.status = "Disconnected"
            self.inviteURL = nil
            if !self.isBusy { self.errorText = "The room connection ended. Reconnect to continue." }
        }
        client.onControl = { [weak self] control, sequence in
            guard let self, let before = self.currentContext(),
                  let admitted = self.client.admit(control, sequence: sequence, current: before,
                                                   currentAuth: self.currentAuth),
                  let now = self.currentContext() else { return false }
            // Admission, guard recheck, one-use consume, and the synchronous player action occur
            // in this same MainActor turn. No Task/await is allowed in `perform`.
            return self.client.apply(admitted, current: now, currentAuth: self.currentAuth,
                                     perform: self.performAdmittedControl)
        }
        client.onMemberReady = { [weak self] in self?.scheduleInitialStateReplay() }
    }

    private let performControl: @MainActor (WatchPartyWire.Control) -> Bool

    func create() async {
        guard !isBusy, preview == nil else { return }
        guard let previousAuth = currentAuth(), let previousContext = currentContext(),
              previousContext.auth == previousAuth,
              previousContext.localOwnerGeneration == ownerGeneration() else {
            show("Sign in and start a title first."); return
        }
        ownerWillReconnect()
        guard let auth = currentAuth(), let context = currentContext(), context.auth == auth,
              context.localOwnerGeneration == ownerGeneration() else {
            show("Playback changed. Reopen Watch Party and retry."); return
        }
        let id = begin("Creating room…")
        do {
            let (receipt, key) = try await client.create(auth: auth, currentAuth: currentAuth)
            guard isCurrent(id), currentAuth() == auth, let context = currentContext(),
                  context.localOwnerGeneration == ownerGeneration(),
                  let url = WatchPartyInviteLink.make(roomID: receipt.roomId,
                                                     inviteCode: receipt.inviteCode, roomKey: key) else { throw WatchPartyClientSession.Failure.ownerChanged }
            // Creating a replacement tears down the old member synchronously. Bind only the accepted receipt.
            sessionAuth = auth
            inviteURL = url
            isHost = true
            try await client.connect(snapshot: receipt.snapshot, localOwnerGeneration: context.localOwnerGeneration,
                                     auth: auth, currentAuth: currentAuth)
            guard isCurrent(id), currentAuth() == auth, currentContext()?.localOwnerGeneration == context.localOwnerGeneration else {
                throw WatchPartyClientSession.Failure.ownerChanged
            }
            isBusy = false; status = "Connected · host"; errorText = nil
            connected = true
            drainInitialStateReplay()
        } catch { failIfCurrent(id) }
    }

    private func inviteContext() -> Context? {
        guard inviteAllowed(), let auth = currentAuth(), auth.profileID != nil,
              let context = currentContext(), context.auth == auth,
              context.localOwnerGeneration == ownerGeneration(),
              context.target.stillOwnsCurrentContext(core: CoreBridge.shared),
              !context.playbackSessionID.isEmpty,
              WatchPartyWire.canonicalTitleToken(context.titleToken) != nil else { return nil }
        return context
    }

    private func samePlayback(_ expected: Context, _ current: Context) -> Bool {
        expected.auth == current.auth && expected.target == current.target &&
            expected.titleToken == current.titleToken && expected.playbackSessionID == current.playbackSessionID &&
            expected.loadToken == current.loadToken
    }

    func review(_ rawLink: String) {
        present(WatchPartyInviteLink.parse(rawLink))
    }

    func reviewPending() {
        let pending = WatchPartyPendingInvite.shared
        if let approval, approval.revision != pending.revision { clearReview() }
        guard !isBusy, pending.hasInvite else { return }
        present(pending.take(for: currentAuth()))
    }

    private func present(_ invite: WatchPartyInvite?) {
        guard !isBusy else { return }
        clearReview()
        guard let invite, let context = inviteContext() else {
            show("Use a complete Watch Party invite while signed in and playing a title.")
            return
        }
        errorText = nil
        approval = (invite, context, WatchPartyPendingInvite.shared.revision, previewTime())
        preview = Preview(title: localTitle())
    }

    private func clearReview() {
        approval = nil
        preview = nil
    }

    func decline(_ id: UUID) {
        if preview?.id == id { clearReview() }
    }

    /// A tap spends only this review. Its two-minute local limit is not the room's expiry.
    func confirm(_ reviewID: UUID) async {
        guard !isBusy, let preview, preview.id == reviewID, let approval else { return }
        clearReview()
        let elapsed = previewTime() - approval.opened
        guard !Task.isCancelled, elapsed.isFinite, elapsed >= 0, elapsed < 120,
              approval.revision == WatchPartyPendingInvite.shared.revision,
              let before = inviteContext(), samePlayback(approval.context, before),
              before.localOwnerGeneration == approval.context.localOwnerGeneration,
              preview.title == localTitle() else {
            show("The review is no longer current. Review the invite again."); return
        }
        ownerWillReconnect()
        guard let context = inviteContext(), samePlayback(before, context) else {
            show("Playback changed. Reopen Watch Party and retry."); return
        }
        let id = begin("Joining room…")
        let auth = context.auth
        let invite = approval.invite
        // The transport rechecks this closure before HTTP, after waits and before opening a socket.
        let authorised: @MainActor () -> Auth? = { [weak self] in
            guard let self, self.isCurrent(id), let now = self.inviteContext(),
                  self.samePlayback(context, now), now.localOwnerGeneration == context.localOwnerGeneration else { return nil }
            return now.auth
        }
        do {
            let receipt = try await client.join(roomId: invite.roomID, inviteCode: invite.inviteCode,
                                                roomKey: invite.roomKey, auth: auth, currentAuth: authorised)
            guard authorised() == auth else { throw WatchPartyClientSession.Failure.ownerChanged }
            sessionAuth = auth
            try await client.connect(snapshot: receipt.snapshot, localOwnerGeneration: context.localOwnerGeneration,
                                     auth: auth, currentAuth: authorised)
            guard authorised() == auth else { throw WatchPartyClientSession.Failure.ownerChanged }
            inviteURL = nil; isBusy = false; status = "Connected · guest"; errorText = nil
            connected = true
            isHost = false
        } catch { failIfCurrent(id) }
    }

    func send(_ action: String, positionMs: Int64) {
        guard connected, let context = currentContext(), let auth = currentAuth(),
              let mediaID = WatchPartyWire.canonicalTitleToken(context.titleToken) else { return }
        let control = WatchPartyWire.Control(action: action, mediaId: mediaID, positionMs: positionMs)
        if outboundControlInFlight {
            queuedLocalControl = (control, auth, context) // bounded latest viewer intent
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.currentAuth() == auth, self.currentContext()?.localOwnerGeneration == context.localOwnerGeneration else { return }
            do { try await self.sendOutbound(control, auth: auth, context: context) }
            catch OutboundFailure.busy { self.queuedLocalControl = (control, auth, context) }
            catch { self.errorText = "Playback control could not be shared." }
        }
    }

    func cancelAndDisconnect() {
        clearReview()
        operationID = UUID() // invalidate UI continuations before closing the session
        initialReplayTask?.cancel(); initialReplayTask = nil; initialReplayObligation.cancel()
        queuedLocalControl = nil
        ownerWillReconnect()
        connected = false; isHost = false
        let id = operationID
        // An unclaimed or retired membership has no authority to send a leave.
        let auth = sessionAuth
        inviteURL = nil; status = "Disconnected"; errorText = nil
        guard let auth else { client.cancel(); isBusy = false; connected = false; isHost = false; return }
        // Reserve the model until leave has synchronously revoked local authority and sent best-effort
        // cleanup; create/join are blocked while this task is queued or suspended.
        isBusy = true
        Task { @MainActor [client = self.client, currentAuth = self.currentAuth, weak self] in
            await client.leave(auth: auth, currentAuth: currentAuth)
            guard let self, self.operationID == id else { return }
            self.connected = false
            self.isHost = false
            self.sessionAuth = nil
            self.isBusy = false
        }
    }

    private func begin(_ text: String) -> UUID { operationID = UUID(); isBusy = true; status = text; errorText = nil; return operationID }
    private func isCurrent(_ id: UUID) -> Bool { operationID == id }
    private func show(_ text: String) { errorText = text }
    private func failIfCurrent(_ id: UUID) {
        guard isCurrent(id) else { return }
        isBusy = false; status = "Disconnected"; inviteURL = nil
        sessionAuth = nil
        isHost = false
        initialReplayTask?.cancel(); initialReplayTask = nil; initialReplayObligation.cancel()
        queuedLocalControl = nil
        errorText = "Could not connect. Check the invite, account session, and playback, then retry."
        client.cancel()
        ownerWillReconnect()
    }

    private enum OutboundFailure: Error { case busy }

    private func sendOutbound(_ control: WatchPartyWire.Control, auth: Auth, context: Context) async throws {
        guard !outboundControlInFlight else { throw OutboundFailure.busy }
        outboundControlInFlight = true
        pendingLocalEcho = control
        defer {
            if pendingLocalEcho == control { pendingLocalEcho = nil }
            outboundControlInFlight = false
            if let queued = queuedLocalControl {
                // Keep the queued slot occupied until this task is ready to enter sendOutbound. A
                // replay drain must not slip between publication completion and the queued action.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.currentAuth() == queued.auth,
                          self.currentContext()?.localOwnerGeneration == queued.context.localOwnerGeneration else {
                        if let pending = self.queuedLocalControl,
                           pending.control == queued.control,
                           pending.context.localOwnerGeneration == queued.context.localOwnerGeneration {
                            self.queuedLocalControl = nil
                        }
                        self.drainInitialStateReplay()
                        return
                    }
                    if let pending = self.queuedLocalControl,
                       pending.control == queued.control,
                       pending.context.localOwnerGeneration == queued.context.localOwnerGeneration {
                        self.queuedLocalControl = nil
                    }
                    do { try await self.sendOutbound(queued.control, auth: queued.auth, context: queued.context) }
                    catch { self.errorText = "Playback control could not be shared." }
                    self.drainInitialStateReplay()
                }
            } else {
                drainInitialStateReplay()
            }
        }
        try await client.sendControl(control, currentOwner: currentContext, auth: auth, currentAuth: currentAuth)
        guard currentAuth() == auth, let now = currentContext(), now.localOwnerGeneration == context.localOwnerGeneration else {
            throw WatchPartyClientSession.Failure.ownerChanged
        }
    }

    /// A host's own ordered echo must advance/consume admission like any other frame, but must not
    /// seek or toggle the local player a second time.
    private func performAdmittedControl(_ control: WatchPartyWire.Control) -> Bool {
        if pendingLocalEcho == control { pendingLocalEcho = nil; return true }
        return performControl(control)
    }

    /// Coalesced leader replay after a guest proves its socket and the relay emits ordered member-ready.
    /// Uses the existing encrypted play/pause control format and reservation sequence; no media identity
    /// or playhead is sent in relay-readable event metadata.
    private func scheduleInitialStateReplay() {
        guard isHost else { return }
        initialReplayObligation.markReady()
        drainInitialStateReplay()
    }

    /// One coalesced obligation waits behind the active outbound and any queued viewer action.
    /// The outbound completion path calls this again, so a slow publication cannot consume retries.
    private func drainInitialStateReplay() {
        guard initialReplayTask == nil, isCurrent(operationID), isHost, connected,
              initialReplayObligation.begin(outboundBusy: outboundControlInFlight || queuedLocalControl != nil) else { return }
        let id = operationID
        initialReplayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.isCurrent(id) {
                    self.initialReplayTask = nil
                    if self.initialReplayObligation.needsDrain {
                        self.drainInitialStateReplay()
                    }
                }
            }
            // Capture at task entry, after queued main-actor work has had a chance to run. This
            // prevents a stale pre-seek snapshot from overtaking a newer local viewer command.
            guard !Task.isCancelled, self.isCurrent(id), self.isHost, self.connected else {
                if self.isCurrent(id) { self.initialReplayObligation.cancel() }
                return
            }
            guard !self.outboundControlInFlight, self.queuedLocalControl == nil else {
                self.initialReplayObligation.retryAfterRetirement()
                return
            }
            guard let auth = self.currentAuth(), let context = self.currentContext(),
                  context.auth == auth, context.localOwnerGeneration == self.ownerGeneration(),
                  let control = self.currentPlaybackSnapshot(),
                  (control.action == "play" || control.action == "pause"),
                  control.mediaId == context.titleToken,
                  (0...86_400_000).contains(control.positionMs) else {
                self.initialReplayObligation.cancel()
                return
            }
            do {
                try await self.sendOutbound(control, auth: auth, context: context)
                guard !Task.isCancelled, self.isCurrent(id) else { return }
                self.initialReplayObligation.complete()
            } catch OutboundFailure.busy {
                guard self.isCurrent(id) else { return }
                self.initialReplayObligation.retryAfterRetirement()
            } catch WatchPartyClientSession.Failure.reservationRetired {
                guard self.isCurrent(id) else { return }
                self.initialReplayObligation.retryAfterRetirement()
            } catch {
                guard self.isCurrent(id) else { return }
                self.initialReplayObligation.cancel()
                self.errorText = "A new viewer joined, but playback sync could not be sent."
            }
        }
    }

}

struct WatchPartyRoomPanel: View {
    @ObservedObject var model: WatchPartyPanelModel
    @ObservedObject private var pending = WatchPartyPendingInvite.shared
    @State private var inviteText = ""
    private enum Focus: Hashable { case entry, decline }
    @FocusState private var focus: Focus?

    init(model: WatchPartyPanelModel) { self.model = model }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Watch Party").font(.title2.weight(.semibold))
            Text(model.status).foregroundStyle(.secondary)
            if let error = model.errorText { Text(error).foregroundStyle(.red).font(.callout) }
            if let preview = model.preview {
                Text("Review invitation").font(.headline)
                Text("Playing on this device").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: preview.title ?? "Current video").lineLimit(3)
                Text("The link cannot verify the host, room title, edition or expiry. Check with the sender before joining.")
                Text("Joining uses your account and replaces any current room on this device. Encrypted play, pause and seek controls can change playback of the same title.")
                Button("Decline") { model.decline(preview.id) }
                    .focused($focus, equals: .decline)
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
                Button("Join room") { Task { await model.confirm(preview.id) } }
                    .disabled(model.isBusy)
            } else {
                HStack {
                    Button("Create room") { Task { await model.create() } }.disabled(model.isBusy)
                    #if !os(tvOS)
                    if let invite = model.inviteURL { ShareLink(item: invite) { Label("Share invite", systemImage: "square.and.arrow.up") } }
                    #endif
                    Button("Leave") { inviteText = ""; model.cancelAndDisconnect() }
                }
                SecureField("Paste full invite link", text: $inviteText)
                    .focused($focus, equals: .entry)
                    .disabled(model.isBusy)
                    .autocorrectionDisabled()
                    #if !os(macOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("Review invite") {
                    let text = inviteText
                    inviteText = ""
                    model.review(text)
                }
                .disabled(model.isBusy || inviteText.isEmpty)
                Text("The invite contains a private encryption key. Only share it with people you want in the room.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Paste the complete invite here. Opening the link in a browser will not join the room.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: 520)
        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                    fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill)
        .onAppear {
            model.reviewPending()
            if model.preview != nil { focus = .decline }
        }
        .onValueChange(of: pending.revision) { _ in
            inviteText = ""
            model.reviewPending()
        }
        .onValueChange(of: model.preview?.id) { id in
            focus = id != nil ? .decline : model.isBusy ? nil : .entry
        }
        .onDisappear {
            inviteText = ""
            if let preview = model.preview { model.decline(preview.id) }
        }
    }
}

extension WatchPartyPanelModel {
    /// A changed PIN, child setting, pending profile picker or withdrawn feature flag
    /// also vetoes a guest admission. Never retain the PIN in the panel.
    static func inviteAdmission() -> @MainActor () -> Bool {
        @MainActor func current() -> PreparedEpisodePickPolicy.ProfileLock? {
            let profiles = ProfileStore.shared
            guard RemoteConfig.snapshot.isFeatureOn("watchParty", default: false),
                  !profiles.needsPicker, let profile = profiles.active, profiles.activeID == profile.id,
                  !profile.isKids, !ProfileStore.activeIsKids() else { return nil }
            return .init(profileID: profile.id, pin: profile.pin, isKids: profile.isKids)
        }
        let captured = current()
        return { captured != nil && current() == captured }
    }
}

extension WatchPartyPendingInvite {
    @discardableResult
    func receive(_ url: URL) -> Bool {
        let allowed = WatchPartyPanelModel.inviteAdmission()
        return receive(url, for: allowed() ? VortXSyncManager.shared.captureWatchPartyAuth() : nil)
    }
}
