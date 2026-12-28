import SwiftUI
import Combine
import CryptoKit
import Security

/// One device-local host reservation. This cannot establish a party without fresh account
/// authority. No title, account identifier, room key, room ID or invite is retained here.
@MainActor
final class WatchPartyHostReservations {
    typealias Context = VortXWatchPartyAuthSnapshot
    struct Record: Codable, Equatable, CustomStringConvertible {
        let hostHandle: String
        let expiresAtMs: Int64
        let scope: Data
        var deadline: Date { Date(timeIntervalSince1970: Double(expiresAtMs) / 1_000) }
        var description: String { "WatchPartyHostReservation(<private>)" }
    }

    static let shared: WatchPartyHostReservations = {
        #if WATCH_PARTY_ASYNC_TESTS
        return WatchPartyHostReservations()
        #else
        let store = WatchPartyHostReservations(read: Keychain.read, write: Keychain.write)
        VortXSyncManager.shared.$account.map { $0?.id }.removeDuplicates().dropFirst()
            .sink { [weak store] _ in store?.clear() }.store(in: &store.observers)
        VortXSyncManager.shared.$isSignedIn.removeDuplicates().dropFirst()
            .sink { [weak store] active in if !active { store?.clear() } }.store(in: &store.observers)
        return store
        #endif
    }()

    private var observers = Set<AnyCancellable>()
    private var record: Record?
    private var expires: Task<Void, Never>?
    private let write: (Data?) -> Void
    private let now: () -> Date

    init(read: () -> Data? = { nil }, write: @escaping (Data?) -> Void = { _ in },
         now: @escaping () -> Date = Date.init) {
        self.write = write
        self.now = now
        guard let bytes = read() else { return }
        guard bytes.count <= 512, let saved = try? JSONDecoder().decode(Record.self, from: bytes),
              saved.scope.count == 64, WatchPartyClientSession.validPartyToken(saved.hostHandle),
              let lifetime = WatchPartyClientSession.hostLifetime(expiresAtMs: saved.expiresAtMs, now: now()) else {
            write(nil)
            return
        }
        record = saved
        scheduleExpiry(saved, after: lifetime)
    }

    /// A lobby can return to a different title. Keep the reservation scoped to the same
    /// account and adult profile, and isolate it from legacy, title-bound reservations.
    private func scope(_ context: Context, handle: String) -> Data? {
        guard let profile = context.profileID else { return nil }
        let owner = "vortx/party/0.5.8/305/lobby\n\(handle)\n\(context.accountID.lowercased())"
        let viewer = "\(owner)\n\(profile.uuidString)"
        return Data(SHA256.hash(data: Data(owner.utf8))) + Data(SHA256.hash(data: Data(viewer.utf8)))
    }

    func matching(_ context: Context) -> Record? {
        guard let record, let scope = scope(context, handle: record.hostHandle) else { return nil }
        guard record.deadline > now(), record.scope.prefix(32) == scope.prefix(32) else {
            clear()
            return nil
        }
        return record.scope == scope ? record : nil
    }

    func save(hostHandle: String, expiresAtMs: Int64, for context: Context) -> Record? {
        guard WatchPartyClientSession.validPartyToken(hostHandle),
              let scope = scope(context, handle: hostHandle) else { return nil }
        let value = Record(hostHandle: hostHandle, expiresAtMs: expiresAtMs, scope: scope)
        guard let lifetime = WatchPartyClientSession.hostLifetime(expiresAtMs: expiresAtMs, now: now()) else { return nil }
        record = value
        write(try? JSONEncoder().encode(value))
        scheduleExpiry(value, after: lifetime)
        return value
    }

    private func scheduleExpiry(_ value: Record, after delay: TimeInterval) {
        expires?.cancel()
        expires = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.clear(ifMatching: value)
        }
    }

    func clear(ifMatching expected: Record? = nil) {
        guard expected == nil || expected == record else { return }
        expires?.cancel()
        expires = nil
        record = nil
        write(nil)
    }

    /// Use the protected system store even on Mac. A locked or unavailable Keychain leaves
    /// the reservation in memory only. There is no file or preferences fallback.
    private enum Keychain {
        static var query: [String: Any] {
            var item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "tv.vortx.party.host.305",
                kSecAttrAccount as String: "latest",
                kSecAttrSynchronizable as String: false
            ]
            #if os(macOS)
            item[kSecUseDataProtectionKeychain as String] = true
            #endif
            return item
        }

        static func read() -> Data? {
            var request = query
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? Data
        }

        static func write(_ bytes: Data?) {
            var item = query
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound, let bytes else { return }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecValueData as String] = bytes
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }
}

/// Main-actor UI adapter around the reviewed transport. Callers own playback identity and pass
/// fresh contexts; this view never reads engine/account internals or auto-joins a deep link.
@MainActor
final class WatchPartyPanelModel: ObservableObject {
    typealias Auth = VortXWatchPartyAuthSnapshot
    typealias Playback = WatchPartyClientSession.ApplyContext
    struct Context {
        let auth: Auth
        let localOwnerGeneration: UUID
        let playback: Playback?
    }

    /// A display state contains no queued player command or playhead.
    struct RoomState: Equatable {
        let action: String
        let mediaID: String
        let selection: WatchPartyWire.Selection?
    }
    @Published private(set) var roomState: RoomState?
    @Published private var following: (player: Playback, timing: WatchPartyLocalTiming)?
    var onRoomState: (@MainActor (RoomState?) -> Void)?
    enum Event: String {
        case panelReady, serviceUnavailable, contextChanged, panelCancelled, connectionLost
        case pairingHost, pairingGuest, phoneChat, phoneControls, phoneRemoved, phonePlayerChanged
    }
    var onEvent: ((Event) -> Void)?
    var onChatTicket: (@MainActor (UUID?) -> Void)?
    private var attachment: UUID?
    private var phonePlayer: Playback?
    private var selectedNotice: WatchPartyWire.Control = .browse
    private var selectionForPlayer: @MainActor () -> WatchPartyWire.Selection? = { nil }
    private var phoneTV: @MainActor () -> WatchPartyPhone.TV? = { nil }
    private var performPhoneControl: @MainActor (WatchPartyPhone.Command) -> Bool
    private var performControl: @MainActor (WatchPartyWire.Control, WatchPartyLocalTiming) -> Bool

    @Published private(set) var status = "Disconnected"
    @Published private(set) var connected = false
    @Published private(set) var isHost = false
    @Published private(set) var endedForEveryone = false
    @Published private(set) var memberCount: Int?
    @Published private(set) var isChecking = false
    @Published private var availableFor: Context?
    private struct Invitation {
        let url: URL
        let owner: Context
        let started: TimeInterval
        let lifetime: TimeInterval
        let deadline: Date

        init(url: URL, owner: Context, started: TimeInterval, requested: Date, roomEnd: Date, seconds: Int) {
            self.url = url
            self.owner = owner
            self.started = started
            lifetime = min(TimeInterval(seconds), roomEnd.timeIntervalSince(requested))
            deadline = requested.addingTimeInterval(lifetime)
        }
    }
    @Published private var invitation: Invitation?
    @Published private var invitationRequest: UUID?
    private let reservations: WatchPartyHostReservations
    private var activeHost: WatchPartyHostReservations.Record?
    private var availabilityID = UUID()
    @Published private(set) var phoneCodeURL: URL?
    private(set) var phoneCodeDeadline = Date.distantPast
    private var phoneTask: Task<Void, Never>?
    private var phoneAttempt: UUID?
    private var hostSnapshotTask: Task<Void, Never>?
    @Published private var chatSnapshot: WatchPartyChat.View?
    @Published private(set) var chatPhone: WatchPartyPhone.View?
    private var chatExpiryTask: Task<Void, Never>?
    private var chatForeground = false
    private var chatPictureInPicture = false
    private var chatPrivacyObserver: AnyCancellable?
    @Published private(set) var isBusy = false
    @Published private(set) var errorText: String?

    struct Preview {
        let id = UUID()
        let title: String?
    }
    @Published private(set) var preview: Preview?
    private var approval: (invite: WatchPartyInvite, context: Context, revision: UUID, opened: TimeInterval, openedAt: Date)?
    private let inviteAllowed: @MainActor () -> Bool
    private var localTitle: @MainActor () -> String?
    private let previewTime: @MainActor () -> TimeInterval
    private let reviewDate: @MainActor () -> Date
    private let client: WatchPartyClientSession
    private let currentAuth: @MainActor () -> Auth?
    private var currentContext: @MainActor () -> Playback?
    private var currentPlaybackSnapshot: @MainActor () -> WatchPartyWire.Control?
    private let ownerGeneration: @MainActor () -> UUID
    private let ownerWillReconnect: @MainActor () -> Void
    private var operationID = UUID()
    private var sessionAuth: Auth?
    private var leaving = false
    private var initialReplayTask: Task<Void, Never>?
    private var initialReplayObligation = WatchPartyReplayObligation()
    private var outboundControlInFlight = false
    private var localControlTask: Task<Void, Never>?
    private var budgetTask: Task<Void, Never>?
    private var budgetForButton = false
    private var queuedLocalControl: (control: WatchPartyWire.Control, auth: Auth, context: Context)?

    init(client: WatchPartyClientSession = WatchPartyClientSession(),
         reservations: WatchPartyHostReservations = .shared,
         chatWritable: Bool = false,
         performPhoneControl: @escaping @MainActor (WatchPartyPhone.Command) -> Bool = { _ in false },
         performControl: @escaping @MainActor (WatchPartyWire.Control, WatchPartyLocalTiming) -> Bool = { _, _ in false },
         currentAuth: @escaping @MainActor () -> Auth?,
         currentContext: @escaping @MainActor () -> Playback? = { nil },
         inviteAllowed: @escaping @MainActor () -> Bool,
         localTitle: @escaping @MainActor () -> String? = { nil },
         previewTime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         reviewDate: @escaping @MainActor () -> Date = { Date() },
         currentPlaybackSnapshot: @escaping @MainActor () -> WatchPartyWire.Control? = { nil },
         ownerGeneration: @escaping @MainActor () -> UUID,
         ownerWillReconnect: @escaping @MainActor () -> Void = {}) {
        self.client = client
        self.reservations = reservations
        self.performControl = performControl
        self.performPhoneControl = performPhoneControl
        self.currentAuth = currentAuth
        self.currentContext = currentContext
        self.inviteAllowed = inviteAllowed
        self.localTitle = localTitle
        self.previewTime = previewTime
        self.reviewDate = reviewDate
        self.currentPlaybackSnapshot = currentPlaybackSnapshot
        self.ownerGeneration = ownerGeneration
        self.ownerWillReconnect = ownerWillReconnect
        client.currentChatAccess = { [weak self] in
            guard let self, self.connected, self.chatForeground, !self.chatPictureInPicture,
                  let context = self.inviteContext(), context.auth == self.sessionAuth else { return nil }
            #if os(tvOS)
            return .init(profileGeneration: context.auth.profileGeneration, canWrite: false)
            #else
            return .init(profileGeneration: context.auth.profileGeneration, canWrite: chatWritable)
            #endif
        }
        client.onChatView = { [weak self] view in self?.displayChat(view) }
        client.onPhoneView = { [weak self] view in
            guard let self else { return }
            if let view, view.state == .confirming { self.onEvent?(view.host ? .pairingHost : .pairingGuest) }
            if let view, view.state == .linked { self.onEvent?(view.remote ? .phoneControls : .phoneChat) }
            if view == nil, self.chatPhone != nil { self.onEvent?(.phoneRemoved) }
            self.chatPhone = view
        }
        client.phoneAuthorityCurrent = { [weak self] in
            guard let self else { return false }
            if let phone = self.chatPhone, phone.state == .linked {
                if !phone.remote { return true }
                // A temporary gap in the player does not revoke the party. Commands still
                // require an exact, live attachment in performPhoneControl below.
                guard let live = self.playback() else { return true }
                return live == self.phonePlayer
            }
            return self.phonePlayer == self.playback()
        }
        client.performPhoneControl = { [weak self] command in
            guard let self, self.hasPhonePlayer else { return false }
            return self.performPhoneControl(command)
        }
        #if os(tvOS)
        client.readPhoneTV = { [weak self] in
            guard let self, self.hasPhonePlayer else { return nil }
            return self.phoneTV()
        }
        #endif
        client.onRoomEnded = { [weak self] in
            guard let self, let active = self.activeHost else { return }
            self.reservations.clear(ifMatching: active)
        }
        client.onDisconnected = { [weak self] in
            guard let self, self.connected else { return }
            self.clearReview()
            self.connected = false
            self.isHost = false
            self.sessionAuth = nil
            self.retireHostControls()
            // create/join/leave already rotate before their own local teardown. Only an
            // unsolicited live-session loss needs a fresh caller generation here.
            if !self.isBusy { self.ownerWillReconnect() }
            self.status = "Disconnected"
            self.invitation = nil
            self.memberCount = nil
            if !self.isBusy {
                self.onEvent?(.connectionLost)
                self.errorText = self.canResumeParty
                    ? "Your party disconnected. Resume to share a new invitation."
                    : "The party ended or the connection dropped. Ask the host for a fresh invitation."
            }
        }
        client.onControl = { [weak self] control, sequence in
            guard let self, let context = self.inviteContext(), context.auth == self.sessionAuth else { return false }
            guard !self.isHost, control.isPlayback, let before = context.playback,
                  before.titleToken == control.mediaId else {
                guard self.client.acknowledge(sequence, owner: context.localOwnerGeneration) else { return false }
                if !self.isHost {
                    self.following = nil
                    self.display(control)
                }
                return true
            }
            guard let admitted = self.client.admit(control, sequence: sequence, current: before,
                                                   currentAuth: self.currentAuth) else { return false }
            // Admission and one-use mutation are synchronous. An unavailable player can wait
            // for the next fresh state. Never retain a command for a future load.
            let timing = self.following.flatMap { $0.player == before ? $0.timing : nil } ?? WatchPartyLocalTiming()
            let applied = self.client.apply(admitted, current: self.playback(), currentAuth: self.currentAuth) {
                self.performControl($0, timing)
            }
            if !applied || self.playback() != before {
                self.following = nil
            } else if self.following?.player != before || timing.pending {
                self.following = (before, timing.applied())
            }
            self.display(control)
            return true
        }
        // Joined slots are authoritative relay metadata, not a count of online sockets.
        client.onMemberCount = { [weak self] in self?.memberCount = $0 }
        client.onMemberReady = { [weak self] in self?.scheduleInitialStateReplay() }
        client.onLeaseProof = { [weak self] in self?.drainInitialStateReplay() }
    }

    private var hasPhonePlayer: Bool {
        guard canControlFromPhone, !isBusy, preview == nil, chatForeground, !chatPictureInPicture,
              visibleChat?.mode == .on, let context = inviteContext(), context.auth == sessionAuth,
              let player = playback(), player == phonePlayer else { return false }
        return true
    }

    /// Attach the currently accepted load. A disappearing old window may only remove its
    /// own binding. Neither a load nor its callbacks own the socket, chat or room proof.
    func attach(_ id: UUID, current: @escaping @MainActor () -> Playback?,
                snapshot: @escaping @MainActor () -> WatchPartyWire.Control?,
                title: @escaping @MainActor () -> String?,
                selection: @escaping @MainActor () -> WatchPartyWire.Selection?,
                performControl: @escaping @MainActor (WatchPartyWire.Control, WatchPartyLocalTiming) -> Bool,
                performPhoneControl: @escaping @MainActor (WatchPartyPhone.Command) -> Bool,
                phoneTV: @escaping @MainActor () -> WatchPartyPhone.TV? = { nil }) {
        guard let live = current(), live.auth == currentAuth(), live.localOwnerGeneration == id,
              live.target.stillOwnsCurrentContext(core: .shared), attachment != id else { return }
        if let old = attachment { detach(old) }
        attachment = id
        self.currentContext = current
        self.currentPlaybackSnapshot = snapshot
        self.localTitle = title
        self.selectionForPlayer = selection
        self.performControl = performControl
        self.performPhoneControl = performPhoneControl
        self.phoneTV = phoneTV
        playbackChanged()
    }

    func owns(_ id: UUID) -> Bool { attachment == id }

    func detach(_ id: UUID) {
        guard attachment == id else { return }
        attachment = nil
        currentContext = { nil }
        currentPlaybackSnapshot = { nil }
        localTitle = { nil }
        selectionForPlayer = { nil }
        performControl = { _, _ in false }
        performPhoneControl = { _ in false }
        phoneTV = { nil }
        // A live PiP session may outlast the player view. Keep its privacy observer through
        // the final transition so chat can be offered again after PiP actually closes.
        if !chatPictureInPicture { chatPrivacyObserver = nil }
        playbackChanged()
    }

    func playbackChanged() {
        client.phone?.forgetTV()
        following = nil
        // Only an explicitly approved phone follows accepted player changes. Discard an
        // unconfirmed QR or approval rather than granting it against another load.
        if let phone = chatPhone {
            if phone.state != .linked { cancelChatPhone() }
            else if phone.remote {
                phonePlayer = playback()
                onEvent?(.phonePlayerChanged)
            }
        }
        queuedLocalControl = nil
        budgetTask?.cancel(); budgetTask = nil
        guard connected, isHost else { return }
        if playback() == nil {
            selectedNotice = .browse
            display(.browse)
        }
        scheduleInitialStateReplay()
    }

    func choose(_ selection: WatchPartyWire.Selection, mediaID: String) {
        let notice = WatchPartyWire.Control(action: "select", mediaId: mediaID, positionMs: 0, selection: selection)
        guard canUseRoom, isHost, let context = inviteContext(), context.auth == sessionAuth,
              context.playback == nil, WatchPartyWire.valid(notice) else { return }
        guard notice != selectedNotice else { return }
        selectedNotice = notice
        display(notice)
        scheduleInitialStateReplay()
    }

    func browse() {
        guard canUseRoom, isHost, playback() == nil, selectedNotice != .browse else { return }
        selectedNotice = .browse
        display(.browse)
        scheduleInitialStateReplay()
    }

    private func display(_ control: WatchPartyWire.Control) {
        let state = RoomState(action: control.isPlayback ? "watching" : control.action,
                              mediaID: control.mediaId, selection: control.selection)
        guard state != roomState else { return }
        roomState = state
        onRoomState?(state)
    }

    private func decorated(_ raw: WatchPartyWire.Control) -> WatchPartyWire.Control {
        guard raw.isPlayback else { return raw }
        var card = selectionForPlayer()
        if raw.mediaId == selectedNotice.mediaId, let chosen = selectedNotice.selection {
            if card == nil { card = chosen }
            else if card?.overview.isEmpty == true {
                card = .init(type: chosen.type, id: chosen.id, title: chosen.title, overview: chosen.overview,
                             poster: chosen.poster, season: chosen.season, episode: chosen.episode, match: card?.match)
            }
        }
        let next = WatchPartyWire.Control(action: raw.action, mediaId: raw.mediaId, positionMs: raw.positionMs,
                                           selection: card)
        return WatchPartyWire.valid(next) ? next : raw
    }

    /// The player owns these gates even after the panel closes. Returning to the
    /// foreground makes the choice available again, without restoring consent.
    func setChatForeground(_ active: Bool) {
        chatForeground = active
        if active { client.chat?.update() } else { client.chat?.pause() }
    }

    func observeChatPictureInPicture<P: Publisher>(_ changes: P) where P.Output == Bool, P.Failure == Never {
        chatPrivacyObserver = changes.removeDuplicates().sink { [weak self] active in
            self?.setChatPictureInPicture(active)
        }
    }

    func setChatPictureInPicture(_ active: Bool) {
        chatPictureInPicture = active
        if active { client.chat?.pause() } else { client.chat?.update() }
    }

    var visibleChat: WatchPartyChat.View? {
        guard let chatSnapshot, client.chat?.visible(chatSnapshot) == true else { return nil }
        return chatSnapshot
    }

    var canPairChatPhone: Bool {
        connected && isAvailable && preview == nil && !isBusy && client.phone != nil && visibleChat?.mode == .on
    }

    var isPairingChatPhone: Bool {
        if let chatPhone { return chatPhone.state != .linked }
        return false
    }

    func startChatPhone(ticket: UUID) {
        guard canPairChatPhone, visibleChat?.ticket == ticket else { return }
        phonePlayer = playback()
        client.phone?.start()
    }

    func approveChatPhone(ticket: UUID, remote: Bool) {
        guard canPairChatPhone, let phone = chatPhone, phone.ticket == ticket, phone.state == .confirming,
              !remote || (phone.host && canControlFromPhone) else { return }
        guard phonePlayer == playback() else {
            cancelChatPhone()
            show("The player changed. Scan a new code to approve your phone.")
            return
        }
        client.phone?.approve(ticket: ticket, remote: remote)
    }

    // Approval is for the host's current party. A command still requires the current player.
    var canControlFromPhone: Bool {
        isHost && canUseRoom && (activeHost?.deadline ?? .distantPast) > Date()
    }

    func cancelChatPhone() { phonePlayer = nil; client.phone?.cancel() }

    func setChat(ticket: UUID, enabled: Bool) {
        client.chat?.set(ticket: ticket, enabled: enabled)
    }

    func sendChat(ticket: UUID, text: String, nickname: String? = nil) -> Bool {
        client.chat?.write(ticket: ticket, text: text, nickname: nickname) == true
    }

    func nicknameKey(ticket: UUID) -> String? { client.chat?.nicknameKey(ticket: ticket) }
    func acceptedNickname(_ value: String, ticket: UUID) -> String? {
        client.chat?.acceptedNickname(value, ticket: ticket)
    }

    private func displayChat(_ view: WatchPartyChat.View?) {
        chatSnapshot = view
        onChatTicket?(view?.mode == .on ? view?.ticket : nil)
        guard let view, view.mode != .off else {
            chatExpiryTask?.cancel()
            chatExpiryTask = nil
            return
        }
        guard chatExpiryTask == nil else { return }
        chatExpiryTask = Task { @MainActor [weak self, client] in
            while !Task.isCancelled {
                do { try await client.waitForChatUpdate() } catch { return }
                guard !Task.isCancelled, let self, self.connected else { return }
                self.client.chat?.update()
                self.client.phone?.update()
            }
        }
    }

    var profileIsCurrent: Bool { inviteAllowed() }
    var isFollowing: Bool {
        guard connected, !isHost, let following else { return false }
        return playback() == following.player
    }
    var localTiming: WatchPartyLocalTiming? { isFollowing && canUseRoom ? following?.timing : nil }

    func adjustTiming(_ edit: WatchPartyLocalTiming.Edit, id: UUID) {
        guard let timing = localTiming, timing.id == id else { return }
        following?.timing = timing.edit(edit)
    }

    enum Request {
        case ready, pause, resume
        var message: String {
            switch self {
            case .ready: String(localized: "Ready!")
            case .pause: String(localized: "Pause please")
            case .resume: String(localized: "Resume please")
            }
        }
    }

    func sendRequest(_ request: Request, ticket: UUID, nickname: String? = nil) -> Bool {
        guard !isHost, canUseRoom else { return false }
        return sendChat(ticket: ticket, text: request.message, nickname: nickname)
    }

    var hasPlayer: Bool { playback() != nil }
    var canUseRoom: Bool {
        guard connected, inviteAllowed(), let auth = sessionAuth else { return false }
        return client.hasCurrentProof && auth == currentAuth()
    }

    // SwiftUI can render an escaped player callback with an earlier State snapshot.
    // Display only depends on the checked viewer. Actions revalidate the live load.
    var panelReady: Bool {
        guard let checked = availableFor, inviteAllowed(), checked.auth == currentAuth() else { return false }
        return checked.localOwnerGeneration == ownerGeneration()
    }

    var isAvailable: Bool {
        guard panelReady, let checked = availableFor else { return false }
        if connected { return checked.auth == sessionAuth }
        guard let current = inviteContext() else { return false }
        return samePlayback(checked, current)
    }

    /// Use the earlier of elapsed time and wall time so a suspended phone cannot extend an invite.
    var inviteSecondsRemaining: Int {
        guard connected, isHost, let invitation, let context = inviteContext(), context.auth == sessionAuth,
              invitation.owner.auth == context.auth,
              invitation.owner.localOwnerGeneration == context.localOwnerGeneration else { return 0 }
        let elapsed = previewTime() - invitation.started
        guard elapsed.isFinite, elapsed >= 0, elapsed < invitation.lifetime else { return 0 }
        return Int(max(0, min(invitation.lifetime - elapsed, invitation.deadline.timeIntervalSinceNow)).rounded(.up))
    }

    var inviteURL: URL? { inviteSecondsRemaining > 0 ? invitation?.url : nil }

    @discardableResult
    func checkAvailability(forPanel: Bool = false) async -> Bool {
        guard !isBusy, !isChecking else { return false }
        availableFor = nil
        guard let before = inviteContext() else {
            show("Sign in and choose an adult profile to start or join a party.")
            return false
        }
        let id = UUID()
        availabilityID = id
        isChecking = true
        errorText = nil
        let ready = await client.isServiceReady(retryTransient: forPanel)
        guard id == availabilityID else { return false }
        isChecking = false
        guard !Task.isCancelled else { onEvent?(.panelCancelled); return false }
        guard let after = inviteContext(), before.auth == after.auth,
              before.localOwnerGeneration == after.localOwnerGeneration,
              forPanel || samePlayback(before, after) else {
            onEvent?(.contextChanged)
            show("Your profile or playback changed. Check Watch Party again.")
            return false
        }
        guard ready else {
            onEvent?(.serviceUnavailable)
            show(canUseRoom ? "Your party is still connected. Check again to use invitations and phone pairing."
                            : "Couldn’t reach Watch Party. Check your connection and try again.")
            return false
        }
        if forPanel { onEvent?(.panelReady) }
        availableFor = after
        return true
    }

    /// Closing the controls must leave the player in the party. An unconfirmed invite or
    /// pending connection must never make the viewer a member after dismissal.
    func closePanel() {
        client.phone?.dismiss()
        invitationRequest = nil
        stopPhonePairing()
        clearReview()
        invalidateAvailability()
        if isBusy && !leaving { cancelAndDisconnect() }
    }

    private func invalidateAvailability() {
        availabilityID = UUID()
        availableFor = nil
        isChecking = false
    }

    private func authorization(_ id: UUID, for context: Context) -> @MainActor () -> Auth? {
        { [weak self] in
            guard let self, self.isCurrent(id), let now = self.inviteContext(),
                  context.auth == now.auth, self.connected || self.samePlayback(context, now),
                  now.localOwnerGeneration == context.localOwnerGeneration else { return nil }
            return now.auth
        }
    }

    var canResumeParty: Bool {
        guard !connected, let context = inviteContext() else { return false }
        return reservations.matching(context.auth) != nil
    }

    func create() async { await startHost(resuming: nil) }

    func resumeParty() async {
        guard !connected, let context = inviteContext() else { return }
        guard let saved = reservations.matching(context.auth) else {
            show("This party expired or was replaced. Start a new party.")
            return
        }
        await startHost(resuming: saved)
    }

    private func startHost(resuming saved: WatchPartyHostReservations.Record?) async {
        guard !connected, !isBusy, !isChecking, preview == nil, await checkAvailability(),
              let previous = inviteContext(), isAvailable, preview == nil else { return }
        guard saved == nil || saved == reservations.matching(previous.auth) else {
            show("This party expired or was replaced. Start a new party.")
            return
        }
        ownerWillReconnect()
        guard let context = inviteContext(), samePlayback(previous, context) else {
            show("Playback changed. Reopen Watch Party and retry."); return
        }
        let auth = context.auth
        let id = begin(saved == nil ? "Starting party…" : "Resuming party…")
        let authorised = authorization(id, for: context)
        let started = previewTime()
        let requested = Date()
        do {
            let (receipt, key) = try await client.create(resuming: saved?.hostHandle, auth: auth, currentAuth: authorised)
            guard authorised() == auth, let expires = receipt.snapshot.expiresAtMs,
                  saved == nil || (saved?.expiresAtMs == expires && saved == reservations.matching(context.auth)),
                  let url = WatchPartyInviteLink.make(roomID: receipt.roomId,
                                                     inviteCode: receipt.inviteCode, roomKey: key) else {
                throw WatchPartyClientSession.Failure.ownerChanged
            }
            sessionAuth = auth
            isHost = true
            memberCount = receipt.snapshot.memberCount.flatMap { $0 > 0 ? $0 : nil }
            try await client.connect(snapshot: receipt.snapshot, localOwnerGeneration: context.localOwnerGeneration,
                                     auth: auth, currentAuth: authorised)
            guard authorised() == auth, saved == nil || saved == reservations.matching(context.auth),
                  let host = reservations.save(hostHandle: receipt.hostHandle, expiresAtMs: expires, for: context.auth)
            else { throw WatchPartyClientSession.Failure.ownerChanged }
            activeHost = host
            isBusy = false; status = "Connected · host"; errorText = nil
            connected = true
            availableFor = context
            invitation = Invitation(url: url, owner: context, started: started, requested: requested,
                                    roomEnd: host.deadline, seconds: 1_800)
            client.chat?.update()
            startHostSnapshots(id)
            drainInitialStateReplay()
        } catch WatchPartyClientSession.Failure.hostActive {
            failIfCurrent(id, message: "The previous host connection is still active. Wait up to 30 seconds, then try Resume party again.")
        } catch WatchPartyClientSession.Failure.roomEnded {
            guard isCurrent(id), let saved else { return }
            reservations.clear(ifMatching: saved)
            failIfCurrent(id, message: "This party ended or reached its 24-hour limit. Start a new party.")
        } catch { failIfCurrent(id) }
    }

    var requestingInvitation: Bool { invitationRequest != nil }

    func newInvitation() async {
        guard !requestingInvitation, connected, isHost, isAvailable, inviteURL == nil,
              let activeHost, activeHost.deadline > Date(), let owner = inviteContext(),
              sessionAuth == owner.auth else { return }
        let request = UUID()
        invitationRequest = request
        defer { if invitationRequest == request { invitationRequest = nil } }
        let authority = authorization(operationID, for: owner)
        guard await checkAvailability(), invitationRequest == request, authority() == owner.auth,
              self.activeHost == activeHost, connected, isHost, isAvailable else { return }
        let started = previewTime()
        let requested = Date()
        do {
            let renewed = try await client.newInvitation(auth: owner.auth, currentAuth: authority)
            guard invitationRequest == request, connected, isHost, self.activeHost == activeHost,
                  authority() == owner.auth, activeHost.deadline > Date(),
                  let link = WatchPartyInviteLink.make(roomID: renewed.roomId, inviteCode: renewed.inviteCode,
                                                       roomKey: renewed.key) else { return }
            invitation = Invitation(url: link, owner: owner, started: started, requested: requested,
                                    roomEnd: activeHost.deadline, seconds: renewed.expiresIn)
            errorText = nil
        } catch WatchPartyClientSession.Failure.expired {
            guard self.activeHost == activeHost, authority() == owner.auth else { return }
            // An expired lease does not end the host’s day-long reservation.
            cancelAndDisconnect()
            show("Your connection expired. Resume the party to share a new invitation.")
        } catch {
            if invitationRequest == request, authority() == owner.auth {
                show("Couldn’t make an invitation. Your party is still active. Try again.")
            }
        }
    }

    private func playback() -> Playback? {
        guard inviteAllowed(), let auth = currentAuth(), auth.profileID != nil,
              let context = currentContext(), context.auth == auth,
              attachment == nil || context.localOwnerGeneration == attachment,
              context.target.stillOwnsCurrentContext(core: CoreBridge.shared),
              !context.playbackSessionID.isEmpty,
              WatchPartyWire.canonicalTitleToken(context.titleToken) != nil else { return nil }
        return .init(target: context.target, auth: auth, titleToken: context.titleToken,
                     playbackSessionID: context.playbackSessionID, loadToken: context.loadToken,
                     localOwnerGeneration: ownerGeneration(), attachment: context.localOwnerGeneration)
    }

    private func inviteContext() -> Context? {
        guard inviteAllowed(), let auth = currentAuth(), auth.profileID != nil else { return nil }
        return .init(auth: auth, localOwnerGeneration: ownerGeneration(), playback: playback())
    }

    private func samePlayback(_ expected: Context, _ current: Context) -> Bool {
        guard expected.auth == current.auth else { return false }
        switch (expected.playback, current.playback) {
        case (nil, nil): return true
        case let (lhs?, rhs?):
            return lhs.target == rhs.target && lhs.titleToken == rhs.titleToken &&
                lhs.playbackSessionID == rhs.playbackSessionID && lhs.loadToken == rhs.loadToken &&
                (attachment == nil || lhs.attachment == rhs.attachment)
        default: return false
        }
    }

    func startPhonePairing() {
        guard phoneTask == nil, !connected, !isBusy, !isChecking, preview == nil else { return }
        let attempt = UUID()
        phoneAttempt = attempt
        phoneTask = Task { @MainActor [weak self] in
            guard let self, self.phoneAttempt == attempt else { return }
            defer {
                if self.phoneAttempt == attempt {
                    self.phoneTask = nil
                    self.phoneAttempt = nil
                    self.phoneCodeURL = nil
                    self.isBusy = false
                    self.status = "Disconnected"
                }
            }
            guard await self.checkAvailability(), self.phoneAttempt == attempt, self.isAvailable,
                  self.preview == nil, let context = self.inviteContext() else { return }
            self.isBusy = true
            self.status = "Preparing phone pairing…"
            let started = self.previewTime()
            let expires = Date().addingTimeInterval(120)
            let authorised: @MainActor () -> Auth? = { [weak self] in
                guard let self, !Task.isCancelled, self.phoneAttempt == attempt, expires > Date(),
                      let now = self.inviteContext(), self.samePlayback(context, now),
                      context.localOwnerGeneration == now.localOwnerGeneration else { return nil }
                let age = self.previewTime() - started
                return age.isFinite && age >= 0 && age < 120 ? now.auth : nil
            }
            do {
                let mailbox = try await self.client.openHandoff(auth: context.auth, currentAuth: authorised)
                guard authorised() == context.auth,
                      let code = WatchPartyInviteLink.PhonePairing(box: mailbox.box) else {
                    throw WatchPartyClientSession.Failure.malformed
                }
                self.phoneCodeDeadline = expires
                self.phoneCodeURL = code.codeURL
                for _ in 0..<30 {
                    try await self.client.waitForHandoffPoll()
                    guard authorised() == context.auth else { throw WatchPartyClientSession.Failure.expired }
                    guard let answer = try await self.client.readHandoff(mailbox, auth: context.auth, currentAuth: authorised)
                    else { continue }
                    guard authorised() == context.auth,
                          let invite = code.open(nonce: answer.nonce, data: answer.data) else {
                        throw WatchPartyClientSession.Failure.malformed
                    }
                    self.phoneCodeURL = nil
                    self.isBusy = false
                    self.present(invite)
                    return
                }
                throw WatchPartyClientSession.Failure.expired
            } catch {
                if self.phoneAttempt == attempt && !Task.isCancelled {
                    self.show("Pairing ended. Try a new code or paste the invite on this TV.")
                }
            }
        }
    }

    func stopPhonePairing() {
        guard phoneAttempt != nil else { return }
        phoneAttempt = nil
        phoneTask?.cancel()
        phoneTask = nil
        phoneCodeURL = nil
        if isChecking { invalidateAvailability() }
        isBusy = false
        status = "Disconnected"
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
        client.phone?.dismiss()
        clearReview()
        guard let invite, let context = inviteContext() else {
            show("Paste the complete invite from your host, including everything after the # sign.")
            return
        }
        errorText = nil
        approval = (invite, context, WatchPartyPendingInvite.shared.revision, previewTime(), reviewDate())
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
        guard !isBusy, !isChecking, let preview, preview.id == reviewID, let approval else { return }
        clearReview()
        // Uptime can pause during sleep. Check both clocks around the availability request.
        func withinReviewWindow() -> Bool {
            let elapsed = previewTime() - approval.opened
            let age = reviewDate().timeIntervalSince(approval.openedAt)
            return elapsed >= 0 && elapsed < 120 && age >= 0 && age < 120
        }
        guard !Task.isCancelled, withinReviewWindow(),
              approval.revision == WatchPartyPendingInvite.shared.revision,
              let before = inviteContext(), samePlayback(approval.context, before),
              before.localOwnerGeneration == approval.context.localOwnerGeneration,
              preview.title == localTitle() else {
            show("The review is no longer current. Review the invite again."); return
        }
        guard await checkAvailability(), isAvailable else { return }
        guard !Task.isCancelled, withinReviewWindow(), self.preview == nil,
              approval.revision == WatchPartyPendingInvite.shared.revision,
              preview.title == localTitle() else {
            show("The invite changed or the review expired. Review it again."); return
        }
        ownerWillReconnect()
        guard let context = inviteContext(), samePlayback(before, context) else {
            show("Playback changed. Reopen Watch Party and retry."); return
        }
        if connected {
            retireHostControls()
            sessionAuth = nil
            isHost = false
            connected = false
            invitation = nil
            memberCount = nil
        }
        let id = begin("Joining party…")
        let auth = context.auth
        let invite = approval.invite
        // The transport rechecks this closure before HTTP, after waits and before opening a socket.
        let authorised = authorization(id, for: context)
        do {
            let receipt = try await client.join(roomId: invite.roomID, inviteCode: invite.inviteCode,
                                                roomKey: invite.roomKey, auth: auth, currentAuth: authorised)
            guard authorised() == auth else { throw WatchPartyClientSession.Failure.ownerChanged }
            sessionAuth = auth
            memberCount = receipt.snapshot.memberCount.flatMap { $0 > 0 ? $0 : nil }
            try await client.connect(snapshot: receipt.snapshot, localOwnerGeneration: context.localOwnerGeneration,
                                     auth: auth, currentAuth: authorised)
            guard authorised() == auth else { throw WatchPartyClientSession.Failure.ownerChanged }
            invitation = nil; isBusy = false; status = "Connected · guest"; errorText = nil
            availableFor = context
            connected = true
            isHost = false
            client.chat?.update()
        } catch { failIfCurrent(id) }
    }

    func send(_ action: String, positionMs: Int64) {
        guard connected, isHost, let context = inviteContext(), let auth = currentAuth(),
              auth == sessionAuth, let player = context.playback,
              let mediaID = WatchPartyWire.canonicalTitleToken(player.titleToken) else { return }
        let control = WatchPartyWire.Control(action: action, mediaId: mediaID, positionMs: positionMs)
        queuedLocalControl = (control, auth, context)
        drainLocalControls()
    }

    /// One latest local intent wins while awaiting either an echo or budget. User actions
    /// precede pending snapshots, and the snapshot samples the player only when it can send.
    private func drainLocalControls() {
        guard connected, isHost, !outboundControlInFlight, localControlTask == nil else { return }
        guard let queued = queuedLocalControl else { drainInitialStateReplay(); return }
        let button = queued.control.action != "seek"
        if let delay = client.reservationDelay(transportButton: button) {
            waitForBudget(delay, button: button, owner: queued.context)
            return
        }
        budgetTask?.cancel(); budgetTask = nil
        let id = operationID
        localControlTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.isCurrent(id) else { return }
            defer {
                if self.isCurrent(id) {
                    self.localControlTask = nil
                    self.drainLocalControls()
                }
            }
            guard let pending = self.queuedLocalControl else { return }
            self.queuedLocalControl = nil
            guard self.connected, self.isHost, let now = self.inviteContext(),
                  self.samePlayback(pending.context, now),
                  pending.context.localOwnerGeneration == now.localOwnerGeneration else { return }
            do {
                try await self.sendOutbound(pending.control, auth: pending.auth, context: pending.context,
                                            transportButton: pending.control.action != "seek")
            } catch WatchPartyClientSession.Failure.budgetExhausted {
                if self.isCurrent(id), self.queuedLocalControl == nil { self.queuedLocalControl = pending }
            } catch WatchPartyClientSession.Failure.reservationRetired {
                if self.isCurrent(id) { self.scheduleInitialStateReplay() }
            } catch {
                if self.isCurrent(id), self.connected { self.errorText = "Playback control could not be shared." }
            }
        }
    }

    private func waitForBudget(_ delay: UInt64, button: Bool, owner: Context) {
        guard budgetTask == nil || (button && !budgetForButton) else { return }
        budgetTask?.cancel()
        budgetForButton = button
        let id = operationID
        budgetTask = Task { @MainActor [weak self, client] in
            do { try await client.waitForReservationBudget(delay) } catch { return }
            guard let self, !Task.isCancelled, self.isCurrent(id), self.connected, self.isHost else { return }
            self.budgetTask = nil
            guard let now = self.inviteContext(), owner.auth == now.auth,
                  owner.localOwnerGeneration == now.localOwnerGeneration else {
                self.cancelAndDisconnect()
                return
            }
            self.drainLocalControls()
        }
    }

    private func retireHostControls() {
        activeHost = nil
        invitationRequest = nil
        budgetTask?.cancel(); budgetTask = nil
        localControlTask?.cancel(); localControlTask = nil
        hostSnapshotTask?.cancel(); hostSnapshotTask = nil
        initialReplayTask?.cancel(); initialReplayTask = nil; initialReplayObligation.cancel()
        queuedLocalControl = nil
        selectedNotice = .browse
        following = nil
        roomState = nil
        onRoomState?(nil)
        outboundControlInFlight = false
    }

    /// Only the confirmed destructive action may ask the relay to close the entire party.
    func endPartyForEveryone() { disconnect(endRoom: connected) }
    func cancelAndDisconnect() { disconnect(endRoom: false) }

    private func disconnect(endRoom: Bool) {
        guard !leaving else { return }
        leaving = true
        stopPhonePairing()
        invalidateAvailability()
        clearReview()
        operationID = UUID() // invalidate UI continuations before closing the session
        let endingHost = endRoom ? activeHost : nil
        retireHostControls()
        ownerWillReconnect()
        connected = false; isHost = false
        let id = operationID
        // An unclaimed or retired membership has no authority to send a leave.
        let auth = endRoom ? sessionAuth : nil
        sessionAuth = nil
        invitation = nil; memberCount = nil; status = "Disconnected"; errorText = nil
        guard let auth else { client.cancel(); leaving = false; isBusy = false; return }
        // Close synchronously. Repeated Leave taps must not retire the single pending cleanup.
        isBusy = true
        status = "Ending party…"
        client.leave(auth: auth, currentAuth: currentAuth) { [weak self, reservations] closed in
            // The sheet may already be gone. A positive acknowledgement still clears the
            // matching reservation without touching a newer room started in another window.
            if closed, let endingHost { reservations.clear(ifMatching: endingHost) }
            guard let self, self.operationID == id else { return }
            self.leaving = false
            self.isBusy = false
            self.status = "Disconnected"
            self.endedForEveryone = closed
            if !closed { self.show("You disconnected. We couldn’t confirm the party ended for everyone.") }
        }
    }

    private func begin(_ text: String) -> UUID { operationID = UUID(); endedForEveryone = false; isBusy = true; status = text; errorText = nil; return operationID }
    private func isCurrent(_ id: UUID) -> Bool { operationID == id }
    private func show(_ text: String) { errorText = text }
    private func failIfCurrent(_ id: UUID, message: String? = nil) {
        guard isCurrent(id) else { return }
        isBusy = false; status = "Disconnected"; invitation = nil; memberCount = nil
        connected = false
        sessionAuth = nil
        isHost = false
        retireHostControls()
        errorText = message ?? "Couldn’t connect to this party. Make sure everyone has the latest beta. Invitations last up to 30 minutes."
        client.cancel()
        ownerWillReconnect()
    }

    private enum OutboundFailure: Error { case busy }

    private func sendOutbound(_ control: WatchPartyWire.Control, auth: Auth, context: Context,
                              transportButton: Bool = false) async throws {
        guard !outboundControlInFlight else { throw OutboundFailure.busy }
        let id = operationID
        outboundControlInFlight = true
        defer {
            if isCurrent(id) {
                outboundControlInFlight = false
                drainLocalControls()
            }
        }
        let message = decorated(control)
        display(message)
        try await client.sendControl(message, currentOwner: playback, auth: auth,
            currentAuth: authorization(id, for: context), transportButton: transportButton,
            liveNotice: { [weak self] in
                guard let self, self.playback() == nil else { return .browse }
                return self.selectedNotice
            })
    }

    /// The periodic correction and new-member replay share the same one-slot writer.
    /// A lease refresh holds the obligation until the authenticated proof arrives.
    private func startHostSnapshots(_ id: UUID) {
        hostSnapshotTask?.cancel()
        hostSnapshotTask = Task { @MainActor [weak self, client] in
            while !Task.isCancelled {
                do { try await client.waitForHostSnapshot() } catch { return }
                guard let self, !Task.isCancelled, self.isCurrent(id), self.connected, self.isHost,
                      self.inviteContext()?.auth == self.sessionAuth else { return }
                self.scheduleInitialStateReplay()
            }
        }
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
        guard initialReplayTask == nil, isHost, connected, client.canReplaySnapshot,
              initialReplayObligation.needsDrain, !outboundControlInFlight, queuedLocalControl == nil else { return }
        if let delay = client.reservationDelay(transportButton: false), let owner = inviteContext() {
            waitForBudget(delay, button: false, owner: owner)
            return
        }
        guard initialReplayObligation.begin(outboundBusy: false) else { return }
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
            guard self.client.canReplaySnapshot, !self.outboundControlInFlight, self.queuedLocalControl == nil else {
                self.initialReplayObligation.retryAfterRetirement()
                return
            }
            guard let auth = self.currentAuth(), let context = self.inviteContext(), auth == self.sessionAuth,
                  context.auth == auth, context.localOwnerGeneration == self.ownerGeneration() else {
                self.initialReplayObligation.cancel()
                return
            }
            let control: WatchPartyWire.Control
            if let player = context.playback {
                guard let snapshot = self.currentPlaybackSnapshot(),
                      snapshot.action == "play" || snapshot.action == "pause",
                      snapshot.mediaId == player.titleToken, (0...86_400_000).contains(snapshot.positionMs) else {
                    self.initialReplayObligation.cancel()
                    return
                }
                control = snapshot
            } else {
                control = self.selectedNotice
            }
            do {
                try await self.sendOutbound(control, auth: auth, context: context)
                guard !Task.isCancelled, self.isCurrent(id) else { return }
                self.initialReplayObligation.complete()
            } catch OutboundFailure.busy {
                guard self.isCurrent(id) else { return }
                self.initialReplayObligation.retryAfterRetirement()
            } catch WatchPartyClientSession.Failure.reservationRetired, WatchPartyClientSession.Failure.budgetExhausted {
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

/// Local output compensation only. No playhead or command survives the admitted frame.
struct WatchPartyLocalTiming: Equatable {
    enum Edit { case behind, ahead, room }
    let id = UUID()
    private(set) var offsetMs = 0
    private(set) var pending = false

    func edit(_ edit: Edit) -> Self {
        var next = self
        switch edit {
        case .behind: next.offsetMs = max(-2_000, offsetMs - 250)
        case .ahead: next.offsetMs = min(2_000, offsetMs + 250)
        case .room: next.offsetMs = 0
        }
        next.pending = true
        return next
    }

    func applied() -> Self {
        var next = self
        next.pending = false
        return next
    }
}

/// A party can use different cuts or sources. Validate against this player's actual duration.
enum WatchPartyPlaybackAdjustment: Equatable {
    case aligned
    case seek(Double)

    init?(_ control: WatchPartyWire.Control, currentTime: Double, duration: Double,
          timing: WatchPartyLocalTiming? = nil) {
        guard currentTime.isFinite, duration.isFinite, duration > 0,
              (0...86_400_000).contains(control.positionMs),
              ["play", "pause", "seek"].contains(control.action) else { return nil }
        let room = Double(control.positionMs) / 1_000
        guard room < duration else { return nil }
        let adjusted = max(0, room + Double(timing?.offsetMs ?? 0) / 1_000)
        let requested = adjusted < duration ? adjusted : room
        // Keep the local scrub margin without rewinding an aligned player in the final seconds.
        let target = min(requested, duration > 30 ? duration - 5 : duration)
        let drift = control.action == "pause" ? 0.25 : 1.5
        func needsSeek(to point: Double) -> Bool {
            guard timing?.pending == true else { return abs(currentTime - point) > drift }
            // Compare whole milliseconds so an exact 50 ms tie stays aligned on both clients.
            return abs((currentTime * 1_000).rounded() - (point * 1_000).rounded()) > 50
        }
        if control.action != "seek", duration > 30, requested > duration - 5,
           room >= duration - 5, currentTime >= duration - 5, abs(currentTime - room) <= drift {
            self = .aligned
            return
        }
        if control.action == "seek" || (needsSeek(to: requested) && needsSeek(to: target)) {
            self = .seek(target)
        } else {
            self = .aligned
        }
    }
}

struct WatchPartyRoomPanel: View {
    @ObservedObject var model: WatchPartyPanelModel
    let onClose: () -> Void
    var onRevealInvite: (() -> Void)?
    var onOpenTitle: (() -> Void)?
    var onChooseSource: (() -> Void)?
    var onBack: (() -> Void)?
    @ObservedObject private var pending = WatchPartyPendingInvite.shared
    @State private var inviteText = ""
    @State private var enteringInvite = false
    @State private var panelVisible = false
    @State private var confirmEnd = false
    private enum Focus: Hashable { case start, resume, entry, decline, phone, invite, back, retry }
    @FocusState private var focus: Focus?

    var body: some View {
        VStack(alignment: .leading, spacing: PartyPanelStyle.spacing) {
            #if os(tvOS)
            HStack(spacing: 14) {
                Image(systemName: "person.2.fill").foregroundStyle(Theme.Palette.accent)
                    .accessibilityHidden(true)
                Text("Watch Party").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if model.connected, model.preview == nil {
                    HStack(spacing: 10) {
                        Text(model.isHost ? "Hosting" : (model.isFollowing ? "Following the host" : "Guest"))
                        if let count = model.memberCount {
                            Text(count == 1 ? "·  1 person" : "·  \(count) people")
                        }
                    }
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityElement(children: .combine)
                }
            }
            .font(Theme.Typography.sectionTitle)
            Divider()
            #else
            HStack(spacing: 10) {
                Image(systemName: "person.2.fill").foregroundStyle(Theme.Palette.accent)
                    .accessibilityHidden(true)
                Text("Watch Party").accessibilityAddTraits(.isHeader)
            }
            .font(.title2.weight(.bold))
            #endif
            if let error = model.errorText {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange).font(PartyPanelStyle.detail)
            }
            if let phone = model.chatPhone, phone.state != .linked {
                WatchPartyPhoneSetup(model: model, phone: phone)
                    .id(phone.ticket).privacySensitive()
            } else if model.isBusy {
                ProgressView(model.status)
            } else if model.isChecking {
                ProgressView("Checking Watch Party…")
            } else if !model.panelReady {
                if model.canUseRoom { party }
                if model.errorText == nil {
                    Text("Watch Party needs to check your connection again.")
                        .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                }
                Button("Try again") { Task { await preparePanel() } }
                    .focused($focus, equals: .retry)
            } else if let preview = model.preview {
                review(preview)
            } else if model.connected {
                party
            } else if enteringInvite {
                enterInvite
            } else {
                choices
            }
            if !model.isPairingChatPhone, model.connected, let chat = model.visibleChat, model.isAvailable || chat.mode != .off {
                Divider()
                WatchPartyChatSection(model: model, chat: chat)
                    .padding(chat.mode == .on ? 12 : 0)
                    .vortxPartyChatPanel(active: chat.mode == .on)
                    .id(chat.ticket)
                    .privacySensitive()
            }
            Divider()
            #if os(tvOS)
            HStack(spacing: 20) {
                footer
            }
            .focusSection()
            if !model.isPairingChatPhone, model.connected, model.preview == nil {
                Text(model.isHost
                     ? "Closing keeps the party open. After a break, resume on this device within 24 hours of starting and send a new invite."
                     : "Closing keeps you in the party, even when you change titles or sources.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(PartyPanelStyle.secondary)
            }
            #else
            footer
            #endif
        }
        #if os(tvOS)
        .font(Theme.Typography.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .buttonStyle(TVPartyButtonStyle())
        .frame(maxWidth: model.connected && model.preview == nil && !model.isPairingChatPhone ? 1220 : 820,
               alignment: .leading)
        .padding(36)
        .vortxGlassPanel(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        #else
        .buttonStyle(ChipButtonStyle(profileTinted: true, font: .subheadline.weight(.semibold)))
        .foregroundStyle(Theme.Palette.textPrimary)
        .interactiveDismissDisabled(model.isBusy || model.isChecking || model.isPairingChatPhone)
        .frame(maxWidth: 520, alignment: .leading)
        .padding(20)
        #endif
        .task {
            model.reviewPending()
            await preparePanel()
        }
        .onValueChange(of: model.endedForEveryone) { ended in if ended { onClose() } }
        .onAppear { panelVisible = true }
        .onValueChange(of: pending.revision) { _ in
            guard panelVisible else { return }
            inviteText = ""
            model.reviewPending()
        }
        .onValueChange(of: model.preview?.id) { id in
            if id != nil {
                inviteText = ""
                enteringInvite = false
                focus = .decline
            }
        }
        .onDisappear {
            panelVisible = false
            if model.isPairingChatPhone { model.cancelChatPhone() }
            inviteText = ""
            if let preview = model.preview { model.decline(preview.id) }
        }
        #if os(tvOS)
        .onExitCommand {
            if model.isPairingChatPhone { model.cancelChatPhone() }
            else if let preview = model.preview { model.decline(preview.id) }
            else if enteringInvite && !model.isBusy { cancelEntry() }
            else { (onBack ?? onClose)() }
        }
        #endif
    }

    @MainActor private func preparePanel() async {
        if !model.panelReady { await model.checkAvailability(forPanel: true) }
        guard !Task.isCancelled else { return }
        if !model.panelReady { focus = .retry }
        else if model.preview != nil { focus = .decline }
        else if model.connected {
            #if os(tvOS)
            focus = model.isHost ? .invite : .back
            #else
            focus = .back
            #endif
        } else if !enteringInvite { focus = model.canResumeParty ? .resume : .start }
    }

    private var footer: some View {
        Group {
            if let onBack, !model.isPairingChatPhone, model.preview == nil, !enteringInvite {
                Button("Back", action: onBack)
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            Button(model.connected && model.hasPlayer ? "Back to player" : "Close", action: onClose)
                .focused($focus, equals: .back)
            if !model.isPairingChatPhone && model.connected && model.preview == nil {
                #if os(tvOS)
                if model.isHost { takeABreak }
                #endif
                if !model.isHost {
                    Button("Leave party") {
                        model.cancelAndDisconnect()
                        onClose()
                    }
                    .accessibilityHint("Leave on this device. Everyone else can keep watching.")
                }
                Button("End party for everyone", role: .destructive) { confirmEnd = true }
                    .confirmationDialog("End the party for everyone?", isPresented: $confirmEnd, titleVisibility: .visible) {
                        Button("End party for everyone", role: .destructive) {
                            model.endPartyForEveryone()
                        }
                        Button("Keep watching", role: .cancel) {}
                    }
            }
        }
    }

    private var choices: some View {
        Group {
            Text("Start here, then choose a film or episode. Everyone uses their own sources. Watch at 1× speed to stay in sync.")
            if model.canResumeParty {
                Button { Task { if model.isAvailable { await model.resumeParty() } } } label: {
                    Label("Resume party", systemImage: "play.circle.fill")
                }
                .focused($focus, equals: .resume)
                Text("Resume as host on this device. Share a new invitation so everyone can rejoin.")
                    .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
            }
            Button { Task { if model.isAvailable { await model.create() } } } label: {
                Label("Start a party", systemImage: "plus.circle.fill")
            }
            .focused($focus, equals: .start)
            #if !os(tvOS)
            .buttonStyle(PrimaryActionStyle(font: .subheadline.weight(.bold)))
            #endif
            Button {
                enteringInvite = true
                #if os(tvOS)
                focus = .phone
                #else
                focus = .entry
                #endif
            } label: {
                Label("Join a party", systemImage: "person.badge.plus")
            }
            Text("Parties last up to 24 hours. Invitations last up to 30 minutes.")
                .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
        }
    }

    private var enterInvite: some View {
        Group {
            Text("Join a party").font(PartyPanelStyle.heading)
            #if os(tvOS)
            Button { model.startPhonePairing() } label: {
                Label("Pair by phone", systemImage: "qrcode")
            }
            .focused($focus, equals: .phone)
            Text("Scan a code with your phone and paste the host’s invite there, or enter it below.")
            #else
            Text("Paste the private link from your host. You’ll review it before joining.")
            PasteButton(payloadType: String.self) { strings in
                inviteText = ""
                model.review(strings.count == 1 ? strings[0] : "")
            }
            .accessibilityLabel("Paste and review invite")
            #endif
            SecureField("Full invite link", text: $inviteText)
                .focused($focus, equals: .entry)
                .privacySensitive()
                .autocorrectionDisabled()
                #if !os(macOS)
                .textInputAutocapitalization(.never)
                #endif
                #if !os(tvOS)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .vortxGlassControl(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                #endif
            Button("Review invite") {
                let text = inviteText
                inviteText = ""
                model.review(text)
            }
            .disabled(inviteText.isEmpty)
            Button("Cancel", action: cancelEntry)
        }
    }

    private func cancelEntry() {
        inviteText = ""
        enteringInvite = false
        focus = .start
    }

    private func review(_ preview: WatchPartyPanelModel.Preview) -> some View {
        Group {
            Text("Review invitation").font(PartyPanelStyle.heading)
            if let title = preview.title {
                Text("Playing on this device").font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                Text(verbatim: title).font(PartyPanelStyle.heading).lineLimit(3)
            }
            Text("Only join someone you trust. This link can’t verify the host.")
            Text("Your app will look for matching sources in your enabled add-ons. When you play the same film or episode, the host controls playback.")
            if model.connected { Text("Joining will replace your current party on this device.") }
            Button("Cancel") { model.decline(preview.id) }
                .focused($focus, equals: .decline)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
            Button("Join") { Task { await model.confirm(preview.id) } }
                #if !os(tvOS)
                .buttonStyle(PrimaryActionStyle(font: .subheadline.weight(.bold)))
                #endif
        }
    }

    @ViewBuilder private var party: some View {
        #if os(tvOS)
        HStack(alignment: .top, spacing: 36) {
            selection
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            if model.isHost {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Invite friends").font(Theme.Typography.body.weight(.semibold))
                    if model.panelReady { invitation }
                }
                .frame(width: 432, alignment: .leading)
                .focusSection()
            }
        }
        #else
        Group {
            HStack(spacing: 8) {
                Text(model.isHost ? "Hosting" : (model.isFollowing ? "Following the host" : "Guest"))
                    .font(PartyPanelStyle.heading)
                if let count = model.memberCount {
                    Text(count == 1 ? "·  1 person" : "·  \(count) people")
                        .foregroundStyle(PartyPanelStyle.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            selection
            if model.isHost {
                Divider()
                if model.panelReady { invitation }
                takeABreak
                Text("Resume on this device within 24 hours of starting. Guests will need a new invitation.")
                    .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
            }
            Text("You’ll stay in the party when you close this panel or switch titles.")
                .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
        }
        #endif
        if let timing = model.localTiming {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("This device").font(PartyPanelStyle.heading)
                    if timing.offsetMs > 0 { Text("\(timing.offsetMs) ms ahead") }
                    else if timing.offsetMs < 0 { Text("\(-timing.offsetMs) ms behind") }
                    else { Text("Room time") }
                }
                .monospacedDigit()
                .accessibilityElement(children: .combine)
                Text(timing.pending ? "Waiting for the next host update…" : "Adjust playback for this video by up to 2 seconds. Only this device changes.")
                    .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                #if os(tvOS)
                HStack(spacing: 20) { timingButtons(timing) }.focusSection()
                #else
                ViewThatFits(in: .horizontal) {
                    HStack { timingButtons(timing) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { timingButtons(timing) }
                }
                #endif
            }
        }
    }

    @ViewBuilder private func timingButtons(_ timing: WatchPartyLocalTiming) -> some View {
        Button("−250 ms") { model.adjustTiming(.behind, id: timing.id) }
            .accessibilityLabel("Move this device back 250 milliseconds")
            .disabled(timing.offsetMs <= -2_000)
        Button("+250 ms") { model.adjustTiming(.ahead, id: timing.id) }
            .accessibilityLabel("Move this device ahead 250 milliseconds")
            .disabled(timing.offsetMs >= 2_000)
        Button("Match room") { model.adjustTiming(.room, id: timing.id) }
            .accessibilityHint("Reset the offset and match the next host update.")
    }

    private var selection: some View {
        WatchPartySelectionCard(model: model, onClose: onClose, onOpenTitle: onOpenTitle, onChooseSource: onChooseSource)
    }

    private var invitation: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let invite = model.inviteURL {
                let seconds = model.inviteSecondsRemaining
                VStack(alignment: .leading, spacing: 12) {
                    #if os(tvOS)
                    Button { onRevealInvite?() } label: {
                        Label("Show private invite QR", systemImage: "qrcode")
                    }
                    .focused($focus, equals: .invite)
                    #else
                    ShareLink(item: invite.absoluteString, preview: SharePreview("Private Watch Party invite")) {
                        Label("Share private invite", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(PrimaryActionStyle(font: .subheadline.weight(.bold)))
                    .privacySensitive()
                    #endif
                    Text("Invite expires in \(seconds / 60):\(String(format: "%02d", seconds % 60)).")
                        .monospacedDigit()
                    Text("Anyone with this link can join. Share it privately.")
                        .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Invite expired. Your party is still open.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button { Task { await model.newInvitation() } } label: {
                        Label("New invitation", systemImage: "link")
                    }
                    .disabled(model.requestingInvitation)
                    .focused($focus, equals: .invite)
                }
            }
        }
    }

    private var takeABreak: some View {
        Button("Take a break") {
            model.cancelAndDisconnect()
            onClose()
        }
    }
}

@MainActor
enum PartyPanelStyle {
    #if os(tvOS)
    static let spacing: CGFloat = 20
    static var heading: Font { Theme.Typography.body.weight(.semibold) }
    static var detail: Font { Theme.Typography.label }
    static var secondary: Color { Theme.Palette.textPrimary.opacity(0.80) }
    #else
    static let spacing: CGFloat = 14
    static var heading: Font { .headline }
    static var detail: Font { .subheadline }
    static var secondary: Color { Theme.Palette.textPrimary.opacity(0.88) }
    #endif
}

#if os(tvOS)
/// These are primary room actions. Their size and focus treatment stay consistent
/// across invitation review, the active room, chat and phone approval.
private struct TVPartyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Action(configuration: configuration)
    }

    private struct Action: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = Capsule(style: .continuous)
            let destructive = configuration.role == .destructive
            let tint = destructive ? Theme.Palette.danger : Theme.Palette.accent
            configuration.label
                .font(Theme.Typography.cardTitle)
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 60)
                .vortxGlassControl(in: shape)
                .overlay(shape.strokeBorder(focused ? tint : .clear, lineWidth: 3).padding(-4))
                .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.75 : 1)
                .contentShape(shape)
                .focusEffectDisabled()
        }
    }
}
#endif

private struct WatchPartyPhoneSetup: View {
    let model: WatchPartyPanelModel
    let phone: WatchPartyPhone.View
    @State private var image: CGImage?
    @FocusState private var focusChat: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch phone.state {
            case .opening:
                ProgressView("Getting a private code…")
            case .code:
                Text("Scan with your phone and tap Connect. Keep this code private. It expires in two minutes.")
                if let image {
                    Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                        .padding(18).background(.white)
                        #if os(tvOS)
                        .frame(maxWidth: 420)
                        #else
                        .frame(maxWidth: 280)
                        #endif
                        .accessibilityHidden(true)
                }
            case .confirming:
                Text("Only allow access if this code matches the one on your phone.")
                if let code = phone.code {
                    Text(verbatim: code).font(.largeTitle.monospacedDigit())
                        .accessibilityLabel(Text(verbatim: code.map(String.init).joined(separator: " ")))
                }
                if phone.host && model.canControlFromPhone {
                    #if os(tvOS)
                    Text("This phone can see playback time, play, pause, skip and change TV audio and subtitles during this party, including future episodes. Controls wait while you browse.")
                        .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                    #else
                    Text("Allow this phone to play, pause and skip during this party, including future episodes. Controls wait while you browse.")
                        .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                    #endif
                }
                Button(phone.host ? "Chat only" : "Allow chat") {
                    model.approveChatPhone(ticket: phone.ticket, remote: false)
                }.focused($focusChat)
                if phone.host && model.canControlFromPhone {
                    Button("Chat & controls") { model.approveChatPhone(ticket: phone.ticket, remote: true) }
                }
            case .approving:
                ProgressView("Connecting your phone…")
            case .linked:
                EmptyView()
            }
            Button(phone.state == .confirming ? "Deny" : "Cancel") { model.cancelChatPhone() }
        }
        .task {
            guard model.chatPhone === phone else { return }
            if let url = phone.url {
                // Only the displayed QR carries this colour. It stays in the local fragment.
                let colour = SourceBadgeColours.resolved(Theme.Palette.accent).dropFirst()
                guard let result = QRCodeImage.make(url.absoluteString + "&accent=" + colour) else {
                    model.cancelChatPhone()
                    return
                }
                image = result
            }
            focusChat = phone.state == .confirming
        }
        .onDisappear { image = nil }
    }
}

/// This view alone observes message updates. The parent player only tracks the chat grant.
struct WatchPartyPlayerChat: View {
    @ObservedObject var model: WatchPartyPanelModel
    let ticket: UUID
    var interaction: () -> Void = {}
    let hide: () -> Void

    var body: some View {
        if model.canUseRoom, model.preview == nil, !model.isPairingChatPhone,
           let chat = model.visibleChat, chat.mode == .on, chat.ticket == ticket {
            WatchPartyChatSection(model: model, chat: chat, hideChat: hide, interaction: interaction)
                .id(ticket)
                .privacySensitive()
                .foregroundStyle(Theme.Palette.textPrimary)
                .tint(Theme.Palette.accent)
                #if os(tvOS)
                .padding(24)
                .allowsHitTesting(false)
                #else
                .buttonStyle(ChipButtonStyle(profileTinted: true, font: .subheadline.weight(.semibold)))
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                #endif
                .vortxPartyChatPanel()
                .accessibilityIdentifier("watch-party.chat.sidebar")
        }
    }
}

private struct WatchPartyChatSection: View {
    let model: WatchPartyPanelModel
    let chat: WatchPartyChat.View
    var hideChat: (() -> Void)? = nil
    var interaction: () -> Void = {}
    #if os(tvOS)
    @State private var showMessages = false
    @FocusState private var focusedMessage: UUID?
    #else
    @State private var draft = ""
    @State private var rejected = false
    @State private var nickname: String?
    @State private var proposedName = ""
    @State private var editingName = false
    @State private var nameError: String?
    @State private var followsLatest = true
    @State private var transcriptSize: TranscriptSize?

    private struct TranscriptSize: Equatable, Sendable {
        let viewport: CGSize
        let content: CGSize
        let lastID: UUID?
    }

    private struct TranscriptPosition: Equatable, Sendable {
        let size: TranscriptSize
        let bottom: CGFloat
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(tvOS)
            if hideChat != nil {
                chatTitle
                if chat.lines.isEmpty {
                    Text("Messages will appear here.").foregroundStyle(PartyPanelStyle.secondary)
                } else {
                    messages
                }
            } else {
                tvChat
            }
            #else
            if let hideChat {
                HStack(spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        chatTitle.fixedSize()
                        Text("Party chat").font(PartyPanelStyle.heading).fixedSize()
                        Text("Chat").font(PartyPanelStyle.heading).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if chat.canWrite && !editingName {
                        Button(action: editNickname) {
                            Image(systemName: "pencil").frame(width: 44, height: 44)
                                .contentShape(Circle()).vortxGlassControl(in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit chat nickname")
                        .accessibilityValue(Text(verbatim: nickname ?? ""))
                    }
                    Button(action: hideChat) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                            .contentShape(Circle()).vortxGlassControl(in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide party chat")
                }
                if editingName {
                    ScrollView { nicknameEditor.frame(maxWidth: .infinity, alignment: .leading) }
                } else {
                    transcript
                    composer.layoutPriority(1)
                }
            } else {
                panelChat
            }
            #endif
        }
        #if !os(tvOS)
        .onValueChange(of: draft) { _ in interaction() }
        .onValueChange(of: proposedName) { _ in interaction() }
        .task(id: chat.ticket) {
            guard chat.mode == .on, chat.canWrite, let key = model.nicknameKey(ticket: chat.ticket),
                  case .value(let saved) = Keychain.confirmedString(key) else { return }
            nickname = model.acceptedNickname(saved, ticket: chat.ticket)
        }
        .onDisappear {
            draft = ""; rejected = false
            nickname = nil; proposedName = ""; editingName = false; nameError = nil
        }
        #endif
    }

    #if !os(tvOS)
    // Resizing for the keyboard should keep the conversation at the latest
    // message only if the viewer has not scrolled back to read earlier lines.
    private var transcript: some View {
        let space = chat.ticket
        let lastID = chat.lines.last?.id
        return GeometryReader { viewport in
            let size = viewport.size
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if chat.lines.isEmpty {
                            Text("Messages will appear here.")
                                .foregroundStyle(PartyPanelStyle.secondary)
                        }
                        messages
                        if rejected { messageHint }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(space)
                    .onGeometryChange(for: TranscriptPosition.self) { proxy in
                        let frame = proxy.frame(in: .named(space))
                        return TranscriptPosition(
                            size: TranscriptSize(viewport: size, content: frame.size, lastID: lastID),
                            bottom: frame.maxY)
                    } action: { position in
                        guard position.size.viewport.height > 0 else { return }
                        if transcriptSize != position.size {
                            transcriptSize = position.size
                            if followsLatest { reader.scrollTo(space, anchor: .bottom) }
                        } else {
                            let atBottom = position.bottom <= position.size.viewport.height + 24
                            if atBottom != followsLatest { followsLatest = atBottom }
                        }
                    }
                }
                .coordinateSpace(name: space)
                .onDisappear { transcriptSize = nil; followsLatest = true }
            }
        }
    }

    private var messageHint: some View {
        Text("Keep messages short, leave out links and personal details, and wait two seconds between messages.")
            .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
    }

    @ViewBuilder private var panelChat: some View {
        chatTitle
        if chat.mode == .off {
            Text("Only people in this party can read encrypted messages. Chat stays on while watching. Leaving the app or using Picture in Picture mutes and clears it.")
                .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
        }
        chatToggle
        if chat.mode == .enabling {
            ProgressView("Turning on chat…")
        } else if chat.mode == .on {
            phoneAction
            Text("The last eight messages stay here for up to one minute.")
                .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
            messages
            composer
        }
    }

    @ViewBuilder private var requests: some View {
        ForEach([WatchPartyPanelModel.Request.ready, .pause, .resume], id: \.self) { request in
            Button(request.message) {
                rejected = !model.sendRequest(request, ticket: chat.ticket, nickname: nickname)
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if chat.canWrite {
                if hideChat == nil {
                    nicknameEditor
                    if !model.isHost && !editingName {
                        Text("Send to party chat. The host decides when to pause or resume.")
                            .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                        ViewThatFits(in: .horizontal) {
                            HStack { requests }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading) { requests }
                        }
                    }
                }
                HStack {
                    TextField("Message", text: $draft)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .vortxGlassControl(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .autocorrectionDisabled()
                        .onSubmit { send() }
                    if hideChat != nil {
                        Button(action: send) {
                            Image(systemName: "arrow.up").font(.body.bold())
                                .frame(width: 44, height: 44).contentShape(Circle())
                                .vortxGlassControl(in: Circle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Send").disabled(draft.isEmpty)
                    } else {
                        Button("Send") { send() }.disabled(draft.isEmpty)
                    }
                }
                if rejected && hideChat == nil { messageHint }
            }
        }
    }
    #endif

    #if os(tvOS)
    private var tvChat: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    chatTitle
                    if chat.mode == .off {
                        Text("Only this party can read the encrypted chat. Leaving the app or using Picture in Picture mutes and clears it.")
                            .font(Theme.Typography.label).foregroundStyle(PartyPanelStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if chat.mode == .enabling {
                        ProgressView("Turning on chat…")
                    } else if chat.mode == .on {
                        if model.chatPhone?.state == .linked {
                            Text(model.chatPhone?.remote == true ? "Phone connected · chat and playback controls" : "Phone connected · chat only")
                                .font(Theme.Typography.label)
                        }
                        if !showMessages, let latest = chat.lines.last {
                            let parts = WatchPartyChatWire.parts(latest.text)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                sender(latest, nickname: parts.nickname)
                                Text(verbatim: parts.body).lineLimit(2)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .font(Theme.Typography.label)
                        } else {
                            Text(model.isHost ? "Send from your phone. Up to eight messages stay here for one minute."
                                 : "Use your phone to tell the host you’re ready or ask to pause or resume.")
                                .font(Theme.Typography.label).foregroundStyle(PartyPanelStyle.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                chatToggle.frame(width: 432)
            }
            if chat.mode == .on {
                HStack(spacing: 20) {
                    if !chat.lines.isEmpty {
                        Button { showMessages.toggle() } label: {
                            Label(showMessages ? "Hide messages" : "Read messages",
                                  systemImage: showMessages ? "chevron.up" : "bubble.left.and.bubble.right")
                        }
                    }
                    phoneAction
                }
                if showMessages { messages }
            }
        }
        .focusSection()
        .onChange(of: chat.mode) { _, mode in if mode != .on { showMessages = false } }
        .onChange(of: chat.lines.isEmpty) { _, empty in if empty { showMessages = false } }
    }
    #endif

    @ViewBuilder private var phoneAction: some View {
        if let phone = model.chatPhone, phone.state == .linked {
            #if !os(tvOS)
            Text(phone.remote ? "Phone connected · chat and playback controls" : "Phone connected · chat only")
            #endif
            if model.isHost && !phone.remote && model.canPairChatPhone {
                Button("Pair again with controls") {
                    model.cancelChatPhone()
                    model.startChatPhone(ticket: chat.ticket)
                }
            }
            Button("Disconnect phone") { model.cancelChatPhone() }
        } else if model.canPairChatPhone {
            Button { model.startChatPhone(ticket: chat.ticket) } label: {
                Label("Chat on phone", systemImage: "qrcode")
                    .accessibilityHint(model.isHost ? "You can also approve playback controls." : "Connect for chat.")
            }
            #if !os(tvOS)
            Text("A paired phone stays connected while you watch. Mute chat to disconnect it.")
                .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
            #endif
        }
    }

    private func sender(_ line: WatchPartyChat.Line, nickname: String?) -> some View {
        HStack(spacing: 6) {
            Text(line.mine ? "You" : "Party member")
                .foregroundStyle(PartyPanelStyle.secondary)
            if let nickname {
                Text("·")
                Text(verbatim: nickname).fontWeight(.semibold)
            }
        }
        .lineLimit(hideChat == nil ? nil : 1)
        .font(PartyPanelStyle.detail)
    }

    private var messages: some View {
        ForEach(chat.lines.suffix(hideChat != nil && !chat.canWrite ? 3 : chat.lines.count)) { line in
            let parts = WatchPartyChatWire.parts(line.text)
            VStack(alignment: .leading, spacing: 3) {
                sender(line, nickname: parts.nickname)
                Text(verbatim: parts.body)
                    .lineLimit(hideChat != nil && !chat.canWrite ? 2 : nil)
            }
            .id(line.id)
            .accessibilityElement(children: .combine)
            .vortxGlassInk()
            #if os(tvOS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(PartyPanelStyle.detail)
            .fixedSize(horizontal: false, vertical: true)
            .padding(hideChat == nil ? 14 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                if focusedMessage == line.id {
                    RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.Palette.accent, lineWidth: 3)
                }
            }
            .focusable(hideChat == nil)
            .focused($focusedMessage, equals: line.id)
            .focusEffectDisabled()
            #endif
        }
    }

    private var chatTitle: some View {
        Label("Party chat", systemImage: "bubble.left.and.bubble.right")
            .font(PartyPanelStyle.heading).vortxGlassInk().accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var chatToggle: some View {
        if chat.mode == .off {
            Button("Turn on chat") { model.setChat(ticket: chat.ticket, enabled: true) }
        } else if chat.mode == .muting {
            ProgressView("Muting chat…")
        } else {
            Button("Mute and clear chat") { model.setChat(ticket: chat.ticket, enabled: false) }
        }
    }

    #if !os(tvOS)
    @ViewBuilder private var nicknameEditor: some View {
        if editingName {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Chat nickname", text: $proposedName)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .vortxGlassControl(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .autocorrectionDisabled()
                    .onSubmit { saveNickname(clear: false) }
                Text("Your nickname appears on new messages. It’s saved for this profile on this device. Names aren’t verified.")
                    .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
                if let nameError { Text(nameError).font(PartyPanelStyle.detail) }
                ViewThatFits(in: .horizontal) {
                    HStack { nicknameActions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { nicknameActions }
                }
            }
        } else {
            Button(action: editNickname) {
                HStack(spacing: 6) {
                    Image(systemName: "pencil")
                    if let nickname {
                        Text("Nickname")
                        Text(verbatim: nickname).lineLimit(1)
                    } else {
                        Text("Choose a nickname")
                    }
                }
            }
        }
    }

    @ViewBuilder private var nicknameActions: some View {
        Button("Save") { saveNickname(clear: false) }
        if nickname != nil { Button("Clear") { saveNickname(clear: true) } }
        Button("Cancel") { editingName = false; proposedName = ""; nameError = nil }
    }

    private func editNickname() {
        proposedName = nickname ?? ""
        nameError = nil
        editingName = true
    }

    private func saveNickname(clear: Bool) {
        guard let key = model.nicknameKey(ticket: chat.ticket) else { return }
        let value = clear ? nil : model.acceptedNickname(proposedName, ticket: chat.ticket)
        guard clear || value != nil else {
            nameError = "Use a short, distinct name of up to 20 characters. Start with a letter or number. Spaces, hyphens and underscores are OK."
            return
        }
        guard Keychain.set(value, for: key) == .success else {
            nameError = "Couldn’t save the change on this device. Try again."
            return
        }
        nickname = value
        proposedName = ""; nameError = nil; editingName = false
    }

    private func send() {
        if hideChat != nil {
            followsLatest = true
            transcriptSize = nil
        }
        rejected = !model.sendChat(ticket: chat.ticket, text: draft, nickname: nickname)
        if !rejected { draft = "" }
    }
    #endif
}

extension WatchPartyPanelModel {
    private static let isBetaBuild = WatchPartyClientSession.supportsBeta(
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        enabled: true)

    static var betaEnabled: Bool {
        isBetaBuild && WatchPartyPreference.enabled && RemoteConfig.snapshot.isFeatureOn("watchPartyBeta2", default: true)
    }

    static var eligibleViewer: Bool {
        let profiles = ProfileStore.shared
        guard betaEnabled, !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil, let profile = profiles.active,
              profiles.activeID == profile.id, !profile.isKids, !ProfileStore.activeIsKids() else { return false }
        return true
    }

    /// A changed PIN, child setting, pending picker or withdrawn feature vetoes either role.
    static func inviteAdmission() -> @MainActor () -> Bool {
        @MainActor func current() -> PreparedEpisodePickPolicy.ProfileLock? {
            guard eligibleViewer, let profile = ProfileStore.shared.active else { return nil }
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

#if os(macOS)
/// Both presenters use the sheet itself as the only backdrop, including below short room content.
struct MacWatchPartySheet: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(minWidth: 520, minHeight: 560).vortxDialogSurface()
    }
}
#endif
