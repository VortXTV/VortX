import Foundation
import SwiftUI
import Combine
import os

/// A directory listing cannot donate captions to a different viewer. Keep
/// the existing device-local video route available even without native sign-in.
struct NetworkShareViewer: Equatable, Sendable {
    let target: PlaybackMutationTarget
    let profile: PreparedEpisodePickPolicy.ProfileLock?
    let picker: Bool

    @MainActor static func current() -> Self {
        let profiles = ProfileStore.shared
        let lock = profiles.active.map {
            PreparedEpisodePickPolicy.ProfileLock(profileID: $0.id, pin: $0.pin, isKids: $0.isKids)
        }
        return Self(target: .capture(core: .shared), profile: lock, picker: profiles.needsPicker)
    }

    @MainActor var permitsCaptions: Bool {
        !picker && profile?.isKids == false && profile?.profileID == ProfileStore.shared.activeID
            && self == Self.current() && target.stillOwnsCurrentContext(core: .shared)
    }
}

/// Launch-local sibling choices only. The share login is obtained from its
/// original Keychain slot at the tap, never stored in a subtitle or its URL.
struct NetworkShareCaptions: Sendable {
    fileprivate let shareID: UUID
    fileprivate let viewer: NetworkShareViewer
    fileprivate let video: URL
    fileprivate let active: OSAllocatedUnfairLock<Bool>
    let choices: [NetworkShareSubtitle]

    var isActive: Bool { active.withLock { $0 } }

    @MainActor func permits(_ current: URL, target: PlaybackMutationTarget) -> Bool {
        guard isActive, viewer.target == target, viewer.permitsCaptions,
              var parts = URLComponents(url: current, resolvingAgainstBaseURL: false) else { return false }
        if parts.scheme == "smb" {
            parts.user = nil
            parts.password = nil
        }
        return parts.url?.absoluteString == video.absoluteString
    }
}

struct NetworkShareListing {
    let directory: NetworkShareDirectory
    let scan: NetworkShareScan?
    let viewer: NetworkShareViewer
    var rows: [NetworkShareEntry]
}

/// The network shares saved on this device (WebDAV, web folders and SMB). The non-secret list (name, kind, address, username) lives in
/// UserDefaults under `vortx.networkShares.list`; each password lives only in the Keychain under
/// `vortx.networkshare.<uuid>.password`. Device-local by design: a share is an address on this network,
/// so it is neither synced to the account nor carried into a settings backup.
@MainActor
final class NetworkShareStore: ObservableObject {
    static let shared = NetworkShareStore()
    static let listKey = "vortx.networkShares.list"

    @Published private(set) var shares: [NetworkShare] = []
    private var captionGrants: [NetworkShareScan: OSAllocatedUnfairLock<Bool>] = [:]
    @Published private var matching = NetworkShareMatching<NetworkShareViewer>()
    private var subscriptions = Set<AnyCancellable>()

    private init() {
        ProfileStore.shared.$activeID.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.retireMatching() }.store(in: &subscriptions)
        ProfileStore.shared.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            if let self, !self.matching.belongs(to: .current()) { self.retireMatching() }
        }.store(in: &subscriptions)
        VortXSyncManager.shared.$isSignedIn.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.retireMatching() }.store(in: &subscriptions)
        for note in [CoreBridge.xperienceContextChangedNote, VortXSyncManager.credentialScopeDidChangeNote] {
            NotificationCenter.default.publisher(for: note).sink { @Sendable [weak self] _ in
                let check: @MainActor @Sendable () -> Void = { [weak self] in
                    if let self, !self.matching.belongs(to: .current()) { self.retireMatching() }
                }
                if Thread.isMainThread { MainActor.assumeIsolated { check() } }
                else { DispatchQueue.main.sync { check() } }
            }.store(in: &subscriptions)
        }
        guard let data = UserDefaults.standard.data(forKey: Self.listKey),
              let saved = try? JSONDecoder().decode([NetworkShare].self, from: data) else { return }
        shares = saved
    }

    static func passwordAccount(_ id: UUID) -> String { "vortx.networkshare.\(id.uuidString.lowercased()).password" }

    /// Checks the address, works out whether it is WebDAV or a web folder, and saves the share once its root
    /// actually lists. Nothing is stored for an address that fails.
    func add(name: String, address: String, username: String, password: String) async throws -> NetworkShare {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = NetworkShareClient.Login(username: user, password: user.isEmpty ? "" : password)
        let root: URL
        let kind: NetworkShareKind
        if let smb = NetworkSharePolicy.smbRootURL(address) {
            _ = try await NetworkShareSMBClient.directory(smb, root: smb, login: login)   // saved only once it lists
            (root, kind) = (smb, .smb)
        } else {
            guard let http = NetworkSharePolicy.rootURL(address) else { throw NetworkShareError.invalidAddress }
            (root, kind) = (http, try await NetworkShareClient.detect(root: http, login: login))
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let share = NetworkShare(id: UUID(), name: trimmedName.isEmpty ? (root.host ?? root.absoluteString) : trimmedName,
                                 kind: kind, url: root.absoluteString, username: user, addedAt: Date())
        if !user.isEmpty {
            guard Keychain.set(password, for: Self.passwordAccount(share.id)) == .success else {
                throw NetworkShareError.credentialStorage
            }
        }
        shares.insert(share, at: 0)
        save()
        return share
    }

    func remove(_ share: NetworkShare) {
        matching.remove(share: share.id)
        retireDeniedGrants()
        Keychain.set(nil, for: Self.passwordAccount(share.id))
        shares.removeAll { $0.id == share.id }
        save()
    }

    private func retireMatching() {
        for grant in captionGrants.values { grant.withLock { $0 = false } }
        captionGrants.removeAll()
        matching = .init()
    }

    private func retireDeniedGrants() {
        let viewer = NetworkShareViewer.current()
        captionGrants = captionGrants.filter { scan, active in
            if mode(scan, viewer: viewer) == .enabled { return true }
            active.withLock { $0 = false }
            return false
        }
    }

    /// Capture the raw listing once. Opting in only inspects this response.
    func list(_ share: NetworkShare, folder: URL?, viewer: NetworkShareViewer) async throws -> NetworkShareListing {
        guard shares.contains(share), let root = share.rootURL, viewer == .current() else {
            throw NetworkShareError.invalidAddress
        }
        if !matching.belongs(to: viewer) { retireMatching() }
        let path = folder ?? root
        let scan = matching.begin(share: share.id, root: root, directory: path, viewer: viewer)
        retireDeniedGrants()
        guard NetworkSharePolicy.isInside(path, root: root) else { throw NetworkShareError.invalidAddress }
        let login = try login(for: share)
        let directory: NetworkShareDirectory
        if share.kind == .smb {
            directory = try await NetworkShareSMBClient.directory(path, root: root, login: login)
        } else {
            directory = try await NetworkShareClient.directory(path, kind: share.kind, root: root, login: login)
        }
        guard !Task.isCancelled, shares.contains(share), viewer == .current() else { throw CancellationError() }
        if let scan { matching.finish(scan, viewer: viewer, allowed: directory.allowsMatching) }
        let active = scan.flatMap { mode($0, viewer: viewer) == .enabled ? $0 : nil }
        return NetworkShareListing(directory: directory, scan: scan, viewer: viewer, rows: directory.rows(matching: active))
    }

    typealias Mode = NetworkShareMatching<NetworkShareViewer>.Mode

    func mode(_ scan: NetworkShareScan, viewer: NetworkShareViewer) -> Mode {
        viewer.permitsCaptions ? matching.mode(scan, viewer: viewer) : .blocked
    }

    func set(_ value: Mode, listing: NetworkShareListing) -> [NetworkShareEntry]? {
        guard let scan = listing.scan, mode(scan, viewer: listing.viewer) != .blocked else { return nil }
        matching.set(value, for: scan, viewer: listing.viewer)
        retireDeniedGrants()
        return listing.directory.rows(matching: mode(scan, viewer: listing.viewer) == .enabled ? scan : nil)
    }

    func seriesName(_ entry: NetworkShareEntry, viewer: NetworkShareViewer) -> String? {
        guard let episode = entry.episode, let scan = entry.matching, mode(scan, viewer: viewer) == .enabled else { return nil }
        return matching.name(episode, in: scan, viewer: viewer)
    }

    func change(_ episode: NetworkShareEpisode, in scan: NetworkShareScan, viewer: NetworkShareViewer, title: String?) {
        guard mode(scan, viewer: viewer) == .enabled else { return }
        if let title { matching.rename(episode, to: title, in: scan, viewer: viewer) }
        else { matching.undo(episode, in: scan, viewer: viewer) }
    }

    func playbackTarget(_ share: NetworkShare, for entry: NetworkShareEntry, viewer: NetworkShareViewer)
        async throws -> (url: URL, headers: [String: String]?, captions: NetworkShareCaptions?) {
        guard !Task.isCancelled, shares.contains(share), viewer == .current(), entry.isVideo,
              let root = share.rootURL else { throw NetworkShareError.invalidAddress }
        let login = try login(for: share)
        let final: URL
        let direct: Bool
        var headers: [String: String]?
        if share.kind == .smb {
            // FFmpeg's SMB protocol takes the login only from the video address.
            guard let smb = NetworkSharePolicy.smbPlaybackURL(entry.url, root: root, username: login.username,
                                                              password: login.password) else {
                throw NetworkShareError.redirectedAway
            }
            final = smb
            direct = true
        } else {
            let route = try await NetworkShareClient.playbackRoute(entry.url, root: root, login: login)
            final = route.url
            direct = route.direct
            let fields = NetworkSharePolicy.headers(for: final, root: root, username: login.username, password: login.password)
            if !fields.isEmpty { headers = fields }
        }
        guard !Task.isCancelled, shares.contains(share), viewer == .current() else { throw NetworkShareError.unauthorized }
        // A video moved elsewhere in the share can still play, but does not
        // inherit the old directory's captions.
        guard let scan = entry.matching, scan.shareID == share.id, mode(scan, viewer: viewer) == .enabled,
              direct, !entry.subtitles.isEmpty else { return (final, headers, nil) }
        let choices = entry.subtitles.filter { NetworkSharePolicy.permitsSubtitle($0.url, beside: entry.url, root: root) }
        guard !choices.isEmpty else { return (final, headers, nil) }
        let grant = captionGrants[scan] ?? OSAllocatedUnfairLock(initialState: true)
        captionGrants[scan] = grant
        return (final, headers, .init(shareID: share.id, viewer: viewer, video: entry.url, active: grant, choices: choices))
    }

    func readSubtitle(_ choice: NetworkShareSubtitle, captions: NetworkShareCaptions,
                      permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        guard !Task.isCancelled, captions.isActive, permitted(), captions.viewer.permitsCaptions,
              captions.choices.contains(choice), let share = shares.first(where: { $0.id == captions.shareID }),
              let root = share.rootURL, NetworkSharePolicy.permitsSubtitle(choice.url, beside: captions.video, root: root)
        else { throw NetworkShareError.unauthorized }
        let login = try login(for: share)
        let current: @Sendable () -> Bool = { captions.isActive && permitted() }
        let data: Data
        if share.kind == .smb {
            data = try await NetworkShareSMBClient.readSubtitle(choice.url, beside: captions.video, root: root,
                                                               login: login, permitted: current)
        } else {
            data = try await NetworkShareClient.readSubtitle(choice.url, beside: captions.video, root: root,
                                                            login: login, permitted: current)
        }
        guard !Task.isCancelled, current(), captions.viewer.permitsCaptions, shares.contains(share) else {
            throw NetworkShareError.unauthorized
        }
        return data
    }

    private func login(for share: NetworkShare) throws -> NetworkShareClient.Login {
        guard !share.username.isEmpty else { return .init(username: "", password: "") }
        guard case .value(let password) = Keychain.confirmedString(Self.passwordAccount(share.id)) else {
            throw NetworkShareError.unauthorized
        }
        return .init(username: share.username, password: password)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(shares) else { return }
        UserDefaults.standard.set(data, forKey: Self.listKey)
    }
}

/// Shared by the touch, desktop and television folder browsers. These controls
/// never initiate a listing, metadata lookup or write to the share.
struct NetworkShareMatchingControls: View {
    @Binding var listing: NetworkShareListing?
    let onChange: () -> Void
    @ObservedObject private var store = NetworkShareStore.shared

    var body: some View {
        if let listing, let scan = listing.scan, listing.viewer.permitsCaptions {
            let mode = store.mode(scan, viewer: listing.viewer)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                switch mode {
                case .blocked:
                    Text("Matching is off. This folder or a parent is private or could not be verified.")
                case .excluded:
                    Text("This folder and its subfolders are excluded for this session.")
                    Button("Remove exclusion") { update(.off, scan) }
                case .off, .enabled:
                    Text("Match series and subtitle files in this folder on this device. Names, exclusions and corrections last until you change viewer or restart the app. Files stay unchanged.")
                    Button(mode == .enabled ? "Stop matching and clear corrections" : "Match this folder") {
                        update(mode == .enabled ? .off : .enabled, scan)
                    }
                    Button("Exclude this folder and subfolders") { update(.excluded, scan) }
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }

    private func update(_ value: NetworkShareStore.Mode, _ scan: NetworkShareScan) {
        guard let original = listing, original.scan == scan,
              let rows = store.set(value, listing: original) else { return }
        onChange()
        listing?.rows = rows
    }
}

struct NetworkShareSeriesEditor: View {
    let entry: NetworkShareEntry
    let viewer: NetworkShareViewer
    @ObservedObject private var store = NetworkShareStore.shared
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        if let episode = entry.episode, let scan = entry.matching, store.mode(scan, viewer: viewer) == .enabled {
            let correction = store.seriesName(entry, viewer: viewer)
            let name = correction ?? episode.title
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                if editing {
                    Text("Correct series name")
                    TextField("Series name", text: $draft)
                        .autocorrectionDisabled()
                        .padding(Theme.Space.sm)
                        .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    if episode.count == 1 {
                        Text("This changes one episode in this folder.")
                    } else {
                        Text("This changes \(episode.count) episodes in this folder.")
                    }
                    HStack {
                        Button("Apply") {
                            store.change(episode, in: scan, viewer: viewer, title: draft)
                            editing = false
                            draft = ""
                        }
                        .disabled(NetworkSharePolicy.seriesTitle(draft).map { $0 == name } ?? true)
                        Button("Cancel") { editing = false; draft = "" }
                    }
                } else {
                    Button { draft = name; editing = true } label: {
                        Label("Correct series", systemImage: "pencil")
                    }
                    .accessibilityHint(Text("Change the series name for \(name) in this folder."))
                    if correction != nil {
                        Button("Undo correction") { store.change(episode, in: scan, viewer: viewer, title: nil) }
                    }
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}
