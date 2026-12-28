import Foundation
import CryptoKit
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

    @MainActor func scope(for share: NetworkShare) -> NetworkShareMatchScope? {
        guard permitsCaptions, case .native(let binding?) = target,
              binding.accountGeneration != nil, binding.profileID == profile?.profileID else { return nil }
        return NetworkShareMatchScope(share: share, account: binding.credential.namespace, profile: binding.profileID)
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

/// One local key per mount. Never sync series names, exclusions, paths or their key.
private enum NetworkShareMatchFiles {
    private static func keyAccount(_ id: UUID) -> String { "vortx.networkshare.\(id.uuidString.lowercased()).series-key" }

    private static func directory(_ id: UUID, create: Bool) throws -> URL {
        #if os(tvOS)
        let base = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let base = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        var url = try FileManager.default.url(for: base, in: .userDomainMask, appropriateFor: nil, create: create)
            .appendingPathComponent("VortXShareMatches", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            #if !os(tvOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            #endif
        }
        return url
    }

    static func key(_ id: UUID, create: Bool) throws -> SymmetricKey {
        let slot = keyAccount(id)
        switch Keychain.confirmedString(slot) {
        case .value(let text):
            guard let data = Data(base64Encoded: text), data.count == 32 else { throw NetworkShareError.credentialStorage }
            return SymmetricKey(data: data)
        case .missing where create:
            let key = SymmetricKey(size: .bits256)
            let text = key.withUnsafeBytes { Data($0).base64EncodedString() }
            guard Keychain.set(text, for: slot) == .success else { throw NetworkShareError.credentialStorage }
            return key
        default:
            throw NetworkShareError.credentialStorage
        }
    }

    static func read(_ scope: NetworkShareMatchScope) throws -> Data? {
        do {
            let url = try directory(scope.share, create: false).appendingPathComponent(scope.filename)
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let bytes = try file.read(upToCount: NetworkShareMatchScope.maximumSize + 1),
                  bytes.count <= NetworkShareMatchScope.maximumSize else { throw CocoaError(.fileReadCorruptFile) }
            return bytes
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    static func write(_ bytes: Data, to scope: NetworkShareMatchScope) throws {
        let url = try directory(scope.share, create: true).appendingPathComponent(scope.filename)
        try bytes.write(to: url, options: .atomic)
    }

    static func remove(_ id: UUID) {
        Keychain.set(nil, for: keyAccount(id))
        if let folder = try? directory(id, create: false) { try? FileManager.default.removeItem(at: folder) }
    }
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
    private var loaded: [UUID: NetworkShareMatchScope] = [:]
    private var saved = Set<UUID>()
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
        loaded[share.id] = nil
        saved.remove(share.id)
        NetworkShareMatchFiles.remove(share.id)
        retireDeniedGrants()
        Keychain.set(nil, for: Self.passwordAccount(share.id))
        shares.removeAll { $0.id == share.id }
        save()
    }

    private func retireMatching() {
        for grant in captionGrants.values { grant.withLock { $0 = false } }
        captionGrants.removeAll()
        loaded.removeAll()
        saved.removeAll()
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
        if let scan {
            guard matching.isCurrent(scan, viewer: viewer) else { throw CancellationError() }
            if let scope = viewer.scope(for: share), scan.isRoot, loaded[share.id] == nil {
                do {
                    if let bytes = try NetworkShareMatchFiles.read(scope) {
                        let key = try NetworkShareMatchFiles.key(share.id, create: false)
                        try matching.restore(bytes, scope: scope, scan: scan, viewer: viewer, key: key)
                        saved.insert(share.id)
                    }
                    loaded[share.id] = scope
                } catch {
                    // Never overwrite inaccessible choices. Browsing the videos remains available.
                    matching.finish(scan, viewer: viewer, allowed: false)
                    return NetworkShareListing(directory: directory, scan: scan, viewer: viewer,
                                               rows: directory.rows(matching: nil))
                }
            }
            matching.finish(scan, viewer: viewer, allowed: directory.allowsMatching)
            if !directory.allowsMatching, saved.contains(share.id),
               !persist(matching, scan: scan, viewer: viewer) {
                loaded[share.id] = nil
                matching.remove(share: share.id)
                retireDeniedGrants()
            }
        }
        let active = scan.flatMap { mode($0, viewer: viewer) == .enabled ? $0 : nil }
        return NetworkShareListing(directory: directory, scan: scan, viewer: viewer, rows: directory.rows(matching: active))
    }

    typealias Mode = NetworkShareMatching<NetworkShareViewer>.Mode

    func mode(_ scan: NetworkShareScan, viewer: NetworkShareViewer) -> Mode {
        viewer.permitsCaptions && loaded[scan.shareID] != nil ? matching.mode(scan, viewer: viewer) : .blocked
    }

    // Writes are synchronous on the same actor as the viewer checks. A failed save
    // leaves the previously committed preferences and the editor's draft intact.
    private func persist(_ staged: NetworkShareMatching<NetworkShareViewer>, scan: NetworkShareScan,
                         viewer: NetworkShareViewer) -> Bool {
        guard let share = shares.first(where: { $0.id == scan.shareID }),
              let scope = viewer.scope(for: share), loaded[share.id] == scope,
              matching.isCurrent(scan, viewer: viewer) else { return false }
        do {
            let key = try NetworkShareMatchFiles.key(share.id, create: !saved.contains(share.id))
            let bytes = try staged.archive(scope: scope, viewer: viewer, key: key)
            guard viewer.permitsCaptions, matching.isCurrent(scan, viewer: viewer) else { return false }
            try NetworkShareMatchFiles.write(bytes, to: scope)
            saved.insert(share.id)
            return true
        } catch { return false }
    }

    func set(_ value: Mode, listing: NetworkShareListing) -> [NetworkShareEntry]? {
        guard let scan = listing.scan, mode(scan, viewer: listing.viewer) != .blocked else { return nil }
        var staged = matching
        staged.set(value, for: scan, viewer: listing.viewer)
        guard staged.mode(scan, viewer: listing.viewer) == value,
              persist(staged, scan: scan, viewer: listing.viewer) else { return nil }
        matching = staged
        retireDeniedGrants()
        return listing.directory.rows(matching: mode(scan, viewer: listing.viewer) == .enabled ? scan : nil)
    }

    func seriesName(_ entry: NetworkShareEntry, viewer: NetworkShareViewer) -> String? {
        guard let episode = entry.episode, let scan = entry.matching, mode(scan, viewer: viewer) == .enabled else { return nil }
        return matching.name(episode, in: scan, viewer: viewer)
    }

    func change(_ episode: NetworkShareEpisode, in scan: NetworkShareScan, viewer: NetworkShareViewer, title: String?) -> Bool {
        guard mode(scan, viewer: viewer) == .enabled else { return false }
        var staged = matching
        if let title { staged.rename(episode, to: title, in: scan, viewer: viewer) }
        else { staged.undo(episode, in: scan, viewer: viewer) }
        guard staged.name(episode, in: scan, viewer: viewer) != matching.name(episode, in: scan, viewer: viewer),
              persist(staged, scan: scan, viewer: viewer) else { return false }
        matching = staged
        return true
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

    #if os(tvOS)
    func permitsMusic(_ share: NetworkShare, scan: NetworkShareScan, viewer: NetworkShareViewer) -> Bool {
        guard scan.shareID == share.id, shares.contains(share) else { return false }
        switch mode(scan, viewer: viewer) {
        case .off, .enabled: return true
        case .blocked, .excluded: return false
        }
    }

    func readMusic(_ entry: NetworkMusicFile, scan: NetworkShareScan, viewer: NetworkShareViewer, maxBytes: Int,
                   permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        guard permitsMusic(entry.share, scan: scan, viewer: viewer), permitted(), !Task.isCancelled
        else { throw CancellationError() }
        let data = try await NetworkShareClient.readMusic(entry, login: login(for: entry.share),
                                                          maxBytes: maxBytes, permitted: permitted)
        guard permitsMusic(entry.share, scan: scan, viewer: viewer), permitted(), !Task.isCancelled
        else { throw CancellationError() }
        return data
    }
    #endif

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
    @State private var saveFailed = false
    @ObservedObject private var store = NetworkShareStore.shared

    var body: some View {
        if let listing, let scan = listing.scan, listing.viewer.permitsCaptions {
            let mode = store.mode(scan, viewer: listing.viewer)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                switch mode {
                case .blocked:
                    Text("Matching is off. This folder or a parent is private or could not be verified.")
                case .excluded:
                    Text("This folder and its subfolders are excluded for this profile on this device.")
                    Button("Remove exclusion") { update(.off, scan) }
                case .off, .enabled:
                    Text("Match series and subtitles in this folder. Corrections and exclusions are saved for this profile on this device. Your files stay unchanged.")
                    if mode == .enabled && scan.isSeasonFolder {
                        Text("Stopping also clears series corrections shared with other seasons.")
                    }
                    Button(mode == .enabled ? "Stop matching and clear corrections" : "Match this folder") {
                        update(mode == .enabled ? .off : .enabled, scan)
                    }
                    Button("Exclude this folder and subfolders") { update(.excluded, scan) }
                }
                if saveFailed { Text("Couldn’t save this choice. Try again.") }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }

    private func update(_ value: NetworkShareStore.Mode, _ scan: NetworkShareScan) {
        guard let original = listing, original.scan == scan,
              let rows = store.set(value, listing: original) else { saveFailed = true; return }
        saveFailed = false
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
    @State private var saveFailed = false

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
                    if episode.includesSeasonFolders {
                        Text("Other matched seasons in this series folder will use the same name.")
                    }
                    HStack {
                        Button("Apply") {
                            guard store.change(episode, in: scan, viewer: viewer, title: draft) else {
                                saveFailed = true
                                return
                            }
                            saveFailed = false
                            editing = false
                            draft = ""
                        }
                        .disabled(NetworkSharePolicy.seriesTitle(draft).map { $0 == name } ?? true)
                        Button("Cancel") { editing = false; saveFailed = false; draft = "" }
                    }
                } else {
                    Button { draft = name; editing = true; saveFailed = false } label: {
                        Label("Correct series", systemImage: "pencil")
                    }
                    .accessibilityHint(Text("Change the series name for \(name) on this device."))
                    if correction != nil {
                        Button("Undo correction") {
                            saveFailed = !store.change(episode, in: scan, viewer: viewer, title: nil)
                        }
                    }
                }
                if saveFailed { Text("Couldn’t save this correction. Try again.") }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}
