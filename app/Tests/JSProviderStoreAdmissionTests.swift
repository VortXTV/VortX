// Standalone with the actual provider URL policy, manifest and store. Pass an empty scratch directory.
import Foundation
import CryptoKit

private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

@main
@MainActor
private enum JSProviderStoreAdmissionTests {
    private static var failures = 0
    private static func expect(_ condition: Bool, _ label: String) {
        if !condition { failures += 1; print("FAIL \(label)") }
    }

    private static let original = JSProviderStore.Owner(namespace: "first", session: UUID(), generation: 1)
    private static var owner: JSProviderStore.Owner? = original
    private static var whileLoading: (@MainActor () async -> Void)?
    private static var name = "test"

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let defaults = MemoryDefaults()
        let url = "https://fixtures.example/manifest.json"
        let source = "module.exports.getStreams = () => []"
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let provider = JSInstalledProvider(id: "sample", name: "Sample", version: "1", supportedTypes: ["movie"],
                                           hasSettings: true, code: source, codeDigest: digest)
        let store = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner }) { _, current in
            let label = name
            let action = whileLoading
            whileLoading = nil
            await action?()
            if action != nil { expect(!current(), "a superseded task loses permission for additional requests") }
            return .success((label, [provider]))
        }
        expect(!store.userEnabled, "never opted in by default")
        let initial = await store.install(from: url)
        expect(!initial.failed && store.enabledProviders.isEmpty, "manual installation does not enable execution")
        store.userEnabled = true
        expect(store.enabledProviders == [provider], "admitted owner can opt in")
        store.setSettingsJSON("{\"custom\":true}", for: "sample")

        owner = nil
        expect(!store.isFeatureEnabled && store.manifestURLString.isEmpty && store.providers.isEmpty, "unknown viewer")
        expect(store.settingsJSON(for: "sample") == "{}", "unknown viewer cannot read settings")
        owner = .init(namespace: "second", session: UUID(), generation: 1)
        expect(!store.userEnabled && store.providers.isEmpty, "another viewer cannot inherit opt in or code")
        store.removeAll()
        owner = original
        expect(store.enabledProviders == [provider], "a different owner cannot remove the first owner's code")

        whileLoading = { store.removeAll() }
        let removed = await store.install(from: url)
        expect(removed.failed && store.providers.isEmpty && store.manifestURLString.isEmpty, "late install after remove")
        expect(store.settingsJSON(for: "sample") == "{}", "remove retires settings")
        whileLoading = { store.userEnabled = false; store.userEnabled = true }
        let revoked = await store.install(from: url)
        expect(revoked.failed && store.providers.isEmpty, "off then on cannot revive old work")
        whileLoading = { owner = .init(namespace: "first", session: UUID(), generation: 1) }
        let switched = await store.install(from: url)
        expect(switched.failed && store.providers.isEmpty, "leave and return ownership fence")
        whileLoading = { name = "newest"; _ = await store.install(from: url) }
        let stale = await store.install(from: url)
        expect(stale.failed && store.repoName == "newest" && !store.isInstalling, "newest same URL wins")
        store.setSettingsJSON("{\"custom\":true}", for: "sample")
        expect(store.settingsJSON(for: "sample") != "{}", "settings remain available to the approving viewer")
        _ = await store.install(from: "https://other.example/manifest.json")
        expect(store.settingsJSON(for: "sample") == "{}", "a replacement manifest must not inherit same-id settings")
        store.removeAll()
        _ = await store.install(from: url)
        expect(store.settingsJSON(for: "sample") == "{}", "a removed manifest must not revive orphaned settings")
        let cache = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        guard let index = (cache?.allObjects as? [URL])?.first(where: { $0.lastPathComponent == "index.json" }),
              let entries = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]],
              let first = entries.first else { throw CocoaError(.fileReadCorruptFile) }
        for value in [[first, first], [first.merging(["supportedTypes": ["movie", "unknown"]]) { _, new in new }]] {
            try JSONSerialization.data(withJSONObject: value).write(to: index, options: .atomic)
            let restarted = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner })
            expect(restarted.enabledProviders.isEmpty, "ambiguous or malformed cached authorization")
        }
        if failures != 0 { exit(1) }
        print("Community provider store admission passed")
    }
}

// Minimal host interfaces for this standalone fixture only.
enum LegacyWatchOwnership {
    static let sessionDidChange = Notification.Name("fixtureSessionDidChange")
    static func captureApplicationEpoch() -> UUID? { nil }
}
enum ProfileStore {
    struct Profile { let id: UUID; let isKids: Bool }
    static let shared = (active: Optional<Profile>.none, needsPicker: true)
}
struct CredentialScopeRegistry {
    static let shared = Self()
    func capture() -> (namespace: String, generation: UInt64) { ("fixture", 0) }
}
struct RemoteConfig {
    static let snapshot = Self()
    func isFeatureOn(_ key: String, default: Bool) -> Bool { true }
}
enum RemoteConfigDefaults { static let featureCommunityJSPlugins = false }
