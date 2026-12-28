import CryptoKit
import Foundation

/// The owner profile UUID is reused across accounts. Keep recent searches on this device
/// and require an acknowledged viewer for both presentation and delayed gestures.
@MainActor
struct SearchHistoryStore {
    struct Viewer: Equatable {
        let credential: CredentialScopeRegistry.Capture
        let profile: UUID?
        let session: UUID?
        let epoch: UUID
        let kids: Bool

        fileprivate var key: String {
            let identity = credential.namespace + "\0" + (profile?.uuidString ?? "default")
            return "vortx.local.searchRecents.v1." + SHA256.hash(data: Data(identity.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Submission {
        let query: String
        let viewer: Viewer
    }

    static func currentQuery(_ pending: Submission?) -> String? {
        guard let pending, pending.viewer == currentViewer(includingKids: true) else { return nil }
        return pending.query
    }

    static func currentViewer(includingKids: Bool = false) -> Viewer? {
        let profiles = ProfileStore.shared
        let credential = CredentialScopeRegistry.shared.capture()
        let epoch = LegacyWatchOwnership.session()
        guard !profiles.needsPicker, includingKids || !ProfileStore.activeIsKids(),
              LegacyWatchOwnership.applicationEpochIsCurrent(epoch)
        else { return nil }
        if let id = profiles.activeID {
            guard let profile = profiles.active, profile.id == id, includingKids || !profile.isKids,
                  case .native(let binding?) = CoreBridge.shared.captureNativePlaybackTarget(),
                  binding.credential == credential, binding.profileID == id else { return nil }
            return Viewer(credential: credential, profile: id, session: binding.sessionGeneration, epoch: epoch,
                          kids: profile.isKids || ProfileStore.activeIsKids())
        }
        guard credential.scope == .signedOutDevice, profiles.active == nil else { return nil }
        return Viewer(credential: credential, profile: nil, session: nil, epoch: epoch, kids: ProfileStore.activeIsKids())
    }

    private let defaults: UserDefaults
    private var initialized = false
    private var stored: [String] = []
    private var presentation: Viewer?
    var viewer: Viewer? { presentation?.kids == true ? nil : presentation }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func isCurrent(_ original: Viewer?) -> Bool {
        guard let original, original == viewer else { return false }
        return original == Self.currentViewer()
    }

    var terms: [String] { isCurrent(viewer) ? stored : [] }

    /// A mounted search screen must clear its text too, including on same-profile account switches.
    mutating func refresh() -> Bool {
        let next = Self.currentViewer(includingKids: true)
        let changed = initialized && presentation != next
        initialized = true
        presentation = next
        stored = viewer.flatMap { defaults.stringArray(forKey: $0.key) } ?? []
        return changed
    }

    mutating func add(_ query: String, for original: Viewer?) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2, let original, isCurrent(original) else { return }
        var recent = defaults.stringArray(forKey: original.key) ?? []
        recent.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        stored = [term] + recent.prefix(4)
        defaults.set(stored, forKey: original.key)
    }

    mutating func clear(for original: Viewer?) {
        guard let original, isCurrent(original) else { return }
        defaults.removeObject(forKey: original.key)
        stored = []
    }
}
