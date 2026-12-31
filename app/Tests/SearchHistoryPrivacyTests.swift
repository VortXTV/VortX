import Foundation

// Standalone fixture for SearchHistoryStore with an isolated defaults suite and synthetic owners.
enum CredentialScope: Equatable {
    case signedOutDevice
    case account(UUID)
}
@MainActor final class CredentialScopeRegistry {
    struct Capture: Equatable {
        let scope: CredentialScope
        let generation: UInt64
        var namespace: String {
            switch scope {
            case .account(let id): return "account." + id.uuidString
            case .signedOutDevice: return "signed-out-device"
            }
        }
    }
    static let shared = CredentialScopeRegistry()
    var value = Capture(scope: .signedOutDevice, generation: 0)
    func capture() -> Capture { value }
}
@MainActor enum LegacyWatchOwnership {
    static var epoch = UUID()
    static var settled = true
    static func session() -> UUID { epoch }
    static func applicationEpochIsCurrent(_ captured: UUID) -> Bool { settled && epoch == captured }
}
@MainActor final class ProfileStore {
    struct Profile { let id: UUID; var isKids = false }
    static let shared = ProfileStore()
    var needsPicker = false
    var active: Profile?
    var activeID: UUID? { active?.id }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}
@MainActor final class CoreBridge {
    struct Binding { let credential: CredentialScopeRegistry.Capture; let profileID: UUID; let sessionGeneration: UUID }
    enum Target { case native(Binding?) }
    static let shared = CoreBridge()
    var binding: Binding?
    func captureNativePlaybackTarget() -> Target { .native(binding) }
    // A sync of the same viewer keeps this answer; the fixtures here have no sync running.
    func captureNativeViewerTarget() -> Target { captureNativePlaybackTarget() }
}

@main struct SearchHistoryPrivacyTests {
    @MainActor static func main() {
        let suite = "tv.vortx.fixture.search." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = UUID(), accountA = UUID(), accountB = UUID()
        let legacy = "stremiox.searchHistory." + owner.uuidString
        defaults.set(["Unattributed"], forKey: legacy)
        defaults.set(["Unattributed"], forKey: "stremiox.searchHistory.default")
        var screen = SearchHistoryStore(defaults: defaults)
        let profiles = ProfileStore.shared
        func select(_ scope: CredentialScope, profile: UUID?) {
            let registry = CredentialScopeRegistry.shared
            registry.value = .init(scope: scope, generation: registry.value.generation + 1)
            profiles.active = profile.map { .init(id: $0) }
            CoreBridge.shared.binding = profile.map {
                .init(credential: registry.value, profileID: $0, sessionGeneration: UUID())
            }
        }
        precondition(!screen.refresh() && screen.terms.isEmpty)
        screen.add("Guest", for: screen.viewer)
        select(.account(accountA), profile: owner)
        precondition(screen.terms.isEmpty && screen.refresh() && screen.terms.isEmpty)
        let first = screen.viewer
        let pending = SearchHistoryStore.Submission(query: "Delayed", viewer: first!)
        precondition(SearchHistoryStore.currentQuery(pending) == "Delayed")
        for term in ["one", "two", "three", "four", "five", "six", "  THREE  "] { screen.add(term, for: first) }
        let expected = ["THREE", "six", "five", "four", "two"]
        precondition(screen.terms == expected)
        select(.account(accountB), profile: owner)
        precondition(!screen.isCurrent(first) && screen.terms.isEmpty && screen.refresh() && screen.terms.isEmpty)
        precondition(SearchHistoryStore.currentQuery(pending) == nil)
        screen.add("Other", for: screen.viewer)
        screen.clear(for: first)
        screen.add("Delayed", for: first)
        precondition(screen.terms == ["Other"])
        select(.account(accountA), profile: UUID())
        precondition(screen.refresh() && screen.terms.isEmpty)
        select(.account(accountA), profile: owner)
        precondition(screen.refresh() && screen.terms == expected && !screen.isCurrent(first))
        precondition(SearchHistoryStore.currentQuery(pending) == nil)
        let second = screen.viewer
        LegacyWatchOwnership.epoch = UUID()
        precondition(screen.terms.isEmpty && screen.refresh() && screen.terms == expected && !screen.isCurrent(second))
        profiles.needsPicker = true
        precondition(screen.terms.isEmpty && screen.refresh() && screen.viewer == nil)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(screen.refresh() && screen.viewer == nil)
        select(.account(accountA), profile: UUID())
        profiles.active?.isKids = true
        precondition(screen.refresh() && screen.viewer == nil && screen.terms.isEmpty,
                     "two Kids viewers have distinct fields and no recents")
        profiles.active?.isKids = false
        LegacyWatchOwnership.settled = false
        precondition(screen.refresh() && screen.viewer == nil)
        LegacyWatchOwnership.settled = true
        CoreBridge.shared.binding = nil
        precondition(!screen.refresh() && screen.viewer == nil)
        select(.account(accountB), profile: nil)
        precondition(!screen.refresh() && screen.viewer == nil)
        select(.signedOutDevice, profile: nil)
        precondition(screen.refresh() && screen.terms == ["Guest"])
        screen.clear(for: screen.viewer)
        precondition(screen.terms.isEmpty)
        select(.account(accountA), profile: owner)
        precondition(screen.refresh() && screen.terms == expected)
        let keys = defaults.persistentDomain(forName: suite)!.keys.filter { $0.hasPrefix("vortx.local.searchRecents.v1.") }
        precondition(keys.count == 2 && keys.allSatisfy { $0.split(separator: ".").last?.count == 64 &&
            !$0.contains(accountA.uuidString) && !$0.contains(accountB.uuidString) && !$0.contains(owner.uuidString) })
        precondition(defaults.stringArray(forKey: legacy) == ["Unattributed"] &&
                     defaults.stringArray(forKey: "stremiox.searchHistory.default") == ["Unattributed"])
        print("PASS local recents, account and profile isolation, guest, mounted screen, stale gestures, lock and Kids")
    }
}
