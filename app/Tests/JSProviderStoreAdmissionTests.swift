// Include VortxNativeBootstrapArchive.swift for the shared JSON admission check.
// Standalone with the actual provider URL policy, manifest and store. Pass an empty scratch directory.
import Foundation
import CryptoKit
import Combine

private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func dictionaryRepresentation() -> [String: Any] { values }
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
    private static var pending: JSProviderManifest?

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let defaults = MemoryDefaults()
        let url = "https://fixtures.example/manifest.json"
        let source = "module.exports.getStreams = () => []"
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let provider = JSInstalledProvider(id: "sample", name: "Sample", version: "1", supportedTypes: ["movie"],
                                           hasSettings: true, code: source, codeDigest: digest)
        let store = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner }) { _, current, validated in
            if let pending {
                validated(pending)
                return .failure(.providerFetchFailed(id: "new", status: 503))
            }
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
        expect(store.managementStatus.contains("unavailable"), "a local choice is distinct from a mounted execution path")
        LegacyWatchOwnership.current = original.session
        guard let proof = store.playbackGrant(for: original) else { throw CocoaError(.fileReadUnknown) }
        expect(JSProviderPlaybackAuthority.shared.accepts(proof), "a current playback proof stays live without a source")
        store.userEnabled = false
        store.userEnabled = true
        expect(!JSProviderPlaybackAuthority.shared.accepts(proof), "a toggle revokes retained player routes without a source")
        guard let pickerProof = store.playbackGrant(for: original) else { throw CocoaError(.fileReadUnknown) }
        ProfileStore.shared.pickedThisLaunch = false
        expect(!JSProviderPlaybackAuthority.shared.accepts(pickerProof), "picker instantly retires retained playback")
        ProfileStore.shared.pickedThisLaunch = true
        expect(!JSProviderPlaybackAuthority.shared.accepts(pickerProof), "unlock cannot restore a pre-picker route")
        guard let adultProof = store.playbackGrant(for: original) else { throw CocoaError(.fileReadUnknown) }
        ProfileStore.shared.profiles[0].isKids = true
        expect(!JSProviderPlaybackAuthority.shared.accepts(adultProof), "same-profile child change retires the player grant")
        ProfileStore.shared.profiles[0].isKids = false
        expect(!JSProviderPlaybackAuthority.shared.accepts(adultProof), "restoring adult mode cannot revive a previous grant")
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
        expect(!store.userEnabled, "removing the manifest withdraws consent")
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
        _ = await store.install(from: url)
        expect(store.userEnabled && store.enabledProviders == [provider], "a same-manifest refresh preserves the local choice")
        let held = store.settingsTarget
        let oldChoice = { @MainActor in store.editIfCurrent(held) { store.userEnabled = true } }
        let oldConfirmation = { @MainActor in store.editIfCurrent(held) { store.removeAll() } }
        _ = await store.install(from: url + "?publisher=other")
        oldChoice()
        expect(!store.userEnabled, "a held choice cannot enable a replacement manifest")
        oldConfirmation()
        expect(store.manifestURLString == url + "?publisher=other", "an earlier confirmation cannot remove the replacement")
        expect(store.settingsJSON(for: "sample") == "{}", "a replacement manifest must not inherit same-id settings")
        expect(!store.userEnabled && store.enabledProviders.isEmpty, "a different manifest requires a new profile opt-in")
        store.editIfCurrent(store.settingsTarget) { store.userEnabled = true }
        expect(store.userEnabled, "the current settings choice works")
        store.editIfCurrent(store.settingsTarget) { store.removeAll() }
        expect(!store.hasSavedManifest, "a current confirmation removes the manifest")
        _ = await store.install(from: url)
        expect(store.settingsJSON(for: "sample") == "{}", "a removed manifest must not revive orphaned settings")
        expect(!store.userEnabled && store.enabledProviders.isEmpty, "a reinstall cannot inherit withdrawn consent")
        store.userEnabled = true
        let currentRevision = store.epoch
        RemoteConfig.enabled = false
        NotificationCenter.default.post(name: RemoteConfig.didInstall, object: nil)
        await Task.yield()
        expect(store.epoch != currentRevision && store.enabledProviders.isEmpty, "a rollout withdrawal clears live contributions")
        RemoteConfig.enabled = true
        NotificationCenter.default.post(name: RemoteConfig.didInstall, object: nil)
        await Task.yield()
        let active = JSProviderManifest.Entry(id: "sample", name: "Sample", version: nil, supportedTypes: ["movie"],
                                              filename: "sample.js", sha256: digest, enabled: true, hasSettings: true,
                                              contentLanguage: nil, logo: nil)
        let inactive = JSProviderManifest.Entry(id: "sample", name: "Sample", version: nil, supportedTypes: ["movie"],
                                                filename: "sample.js", sha256: digest, enabled: false, hasSettings: true,
                                                contentLanguage: nil, logo: nil)
        let peer = JSProviderManifest.Entry(id: "new", name: "New", version: nil, supportedTypes: nil, filename: "new.js",
                                            sha256: digest, enabled: true, hasSettings: nil, contentLanguage: nil, logo: nil)
        pending = .init(name: nil, version: nil, scrapers: [active, peer])
        _ = await store.install(from: url)
        expect(store.enabledProviders == [provider], "a transient failure keeps unchanged permissions")
        for entries in [[inactive, peer], [peer], []] {
            pending = .init(name: nil, version: nil, scrapers: entries)
            _ = await store.install(from: "https://other.example/manifest.json")
            expect(store.enabledProviders == [provider], "a failed different manifest cannot revoke this grant")
            _ = await store.install(from: url)
            let reopened = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner })
            expect(store.enabledProviders.isEmpty && reopened.enabledProviders.isEmpty, "verified withdrawal survives failed peers")
            pending = nil
            _ = await store.install(from: url)
        }
        // Caches may be evicted separately from a user's preferences. Explicit removal and
        // replacement must still forget that viewer's settings for the unavailable scripts.
        let unrelatedKey = "jsProviders.settings.example.second"
        defaults.set("untouched", forKey: unrelatedKey)
        for replace in [false, true] {
            store.setSettingsJSON("{\"name\":1}", for: "sample")
            try FileManager.default.removeItem(at: root.appendingPathComponent("jsproviders"))
            let emptied = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner }) { _, _, _ in
                .success(("other", [provider]))
            }
            expect(emptied.providers.isEmpty && !emptied.manifestURLString.isEmpty, "the manifest can outlive its cache")
            expect(emptied.managementStatus.contains("Refresh"), "an empty cache still leaves a way to refresh or remove")
            if replace {
                _ = await emptied.install(from: "https://other.example/manifest.json")
            } else {
                emptied.removeAll()
            }
            _ = await store.install(from: url)
            expect(store.settingsJSON(for: "sample") == "{}", "withdrawal forgets settings even after cache eviction")
            expect(defaults.string(forKey: unrelatedKey) == "untouched", "other profiles keep their settings")
            store.userEnabled = true
        }
        // The cache index and preferences are committed separately. A process exit between them
        // cannot let one registry's opt-in cover another registry's downloaded scripts.
        guard let launchOwner = owner else { throw CocoaError(.fileReadUnknown) }
        let manifestKey = launchOwner.key("jsProviders.manifestURL")
        for value: Any? in [Data([1]), nil] {
            defaults.set(value, forKey: manifestKey)
            expect(store.enabledProviders.isEmpty, "an unknown saved manifest cannot enable providers")
            expect(store.hasSavedManifest && store.managementStatus.contains("Remove"), "an unknown saved origin is still removable")
            let result = await store.install(from: "https://other.example/manifest.json")
            expect(!result.failed && !store.userEnabled, "replacement after losing the saved origin requires fresh permission")
            _ = await store.install(from: url)
            store.userEnabled = true
        }
        defaults.set("https://other.example/manifest.json", forKey: manifestKey)
        let mismatched = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner })
        expect(mismatched.enabledProviders.isEmpty && store.enabledProviders.isEmpty,
               "a different saved manifest cannot reuse a cached script")
        defaults.set(url, forKey: manifestKey)
        let matching = JSProviderStore(defaults: defaults, cacheRoot: root, currentOwner: { owner })
        expect(matching.enabledProviders == [provider], "the same manifest still works after relaunch")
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
    nonisolated(unsafe) static var current: UUID?
    static func captureApplicationEpoch() -> UUID? { current }
}
@MainActor
final class ProfileStore {
    struct Profile { let id: UUID; var isKids: Bool }
    static let shared = ProfileStore()
    @Published var profiles = [Profile(id: UUID(), isKids: false)]
    @Published var pickedThisLaunch = true
    var active: Profile? { profiles.first }
    var needsPicker: Bool { !pickedThisLaunch }
}
struct CredentialScopeRegistry {
    static let shared = Self()
    func capture() -> (namespace: String, generation: UInt64) { ("fixture", 1) }
}
struct RemoteConfig {
    static let snapshot = Self()
    static let didInstall = Notification.Name("fixtureConfigDidInstall")
    nonisolated(unsafe) static var enabled = true
    func isFeatureOn(_ key: String, default: Bool) -> Bool { Self.enabled }
}
enum RemoteConfigDefaults { static let featureCommunityJSPlugins = false }
