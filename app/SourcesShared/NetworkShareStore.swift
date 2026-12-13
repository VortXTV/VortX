import Foundation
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

/// The network shares saved on this device (WebDAV, web folders and SMB). The non-secret list (name, kind, address, username) lives in
/// UserDefaults under `vortx.networkShares.list`; each password lives only in the Keychain under
/// `vortx.networkshare.<uuid>.password`. Device-local by design: a share is an address on this network,
/// so it is neither synced to the account nor carried into a settings backup.
@MainActor
final class NetworkShareStore: ObservableObject {
    static let shared = NetworkShareStore()
    static let listKey = "vortx.networkShares.list"

    @Published private(set) var shares: [NetworkShare] = []
    private var captionGrants: [UUID: OSAllocatedUnfairLock<Bool>] = [:]

    private init() {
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
            _ = try await NetworkShareSMBClient.list(smb, root: smb, login: login)   // saved only once it lists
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
        captionGrants.removeValue(forKey: share.id)?.withLock { $0 = false }
        Keychain.set(nil, for: Self.passwordAccount(share.id))
        shares.removeAll { $0.id == share.id }
        save()
    }

    /// The visible contents of `folder` (the share root when nil).
    func list(_ share: NetworkShare, folder: URL? = nil) async throws -> [NetworkShareEntry] {
        guard shares.contains(share), let root = share.rootURL,
              NetworkSharePolicy.isInside(folder ?? root, root: root) else { throw NetworkShareError.invalidAddress }
        let login = try login(for: share)
        if share.kind == .smb { return try await NetworkShareSMBClient.list(folder ?? root, root: root, login: login) }
        return try await NetworkShareClient.list(folder ?? root, kind: share.kind, root: root, login: login)
    }

    func playbackTarget(_ share: NetworkShare, for entry: NetworkShareEntry, viewer: NetworkShareViewer)
        async throws -> (url: URL, headers: [String: String]?, captions: NetworkShareCaptions?) {
        guard !Task.isCancelled, shares.contains(share), viewer == .current(), entry.isVideo,
              let root = share.rootURL else { throw NetworkShareError.invalidAddress }
        let login = try login(for: share)
        let final: URL
        var headers: [String: String]?
        if share.kind == .smb {
            // FFmpeg's SMB protocol takes the login only from the video address.
            guard let smb = NetworkSharePolicy.smbPlaybackURL(entry.url, root: root, username: login.username,
                                                              password: login.password) else {
                throw NetworkShareError.redirectedAway
            }
            final = smb
        } else {
            final = try await NetworkShareClient.resolveForPlayback(entry.url, root: root, login: login)
            let fields = NetworkSharePolicy.headers(for: final, root: root, username: login.username, password: login.password)
            if !fields.isEmpty { headers = fields }
        }
        guard !Task.isCancelled, shares.contains(share), viewer == .current() else { throw NetworkShareError.unauthorized }
        // A video moved elsewhere in the share can still play, but does not
        // inherit the old directory's captions.
        guard viewer.permitsCaptions, !entry.subtitles.isEmpty,
              share.kind == .smb || final.absoluteString == entry.url.absoluteString else { return (final, headers, nil) }
        let choices = entry.subtitles.filter { NetworkSharePolicy.permitsSubtitle($0.url, beside: entry.url, root: root) }
        guard !choices.isEmpty else { return (final, headers, nil) }
        let grant = captionGrants[share.id] ?? OSAllocatedUnfairLock(initialState: true)
        captionGrants[share.id] = grant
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
