import Foundation
import Combine
import CryptoKit

/// The install + enablement state for community JS providers, and the master gate.
///
/// GATED OFF BY DEFAULT, TWO WAYS (this feature ships dark in M1): the RemoteConfig fleet flag
/// `communityJSPlugins` (baked default FALSE, so an unreachable config keeps it off) AND a
/// viewer opt-in on this device (default FALSE). Both must be ON for any provider to run, mirroring how other new
/// features gate (see `RemoteConfig.isFeatureOn` + the TorBox-search pattern). With the gate off, `providers`
/// is treated as empty by every consumer and no provider code ever executes.
///
/// PASTE-YOUR-OWN model: the user supplies a manifest URL; VortX fetches the manifest and each pre-built
/// provider `.js`, caches the code on disk (so a relaunch is offline-capable and needs no re-download), and
/// persists the manifest URL. VortX bundles NO provider list.
@MainActor
final class JSProviderStore: ObservableObject {

    static let shared = JSProviderStore()

    // MARK: Persisted keys

    private enum Keys {
        static let userEnabled = "jsProviders.enabled"       // viewer opt-in on this device (default OFF)
        static let manifestURL = "jsProviders.manifestURL"   // the pasted manifest URL
        static let repoName = "jsProviders.repoName"
    }

    /// The RemoteConfig feature key (tri-state; baked default lives in `RemoteConfigDefaults`).
    static let remoteFlagKey = "communityJSPlugins"

    // MARK: Published state

    // Persist each approval under the confirmed account and adult profile. A record predating owner
    // binding has no proven approver and cannot be inherited by the next viewer of the device.
    @Published private(set) var epoch = 0 {
        willSet {
            if let issuedGrant { JSProviderPlaybackAuthority.shared.revoke(issuedGrant.id) }
            issuedGrant = nil
        }
    }
    private var issuedGrant: (owner: Owner, id: UUID)?
    @Published private(set) var isInstalling = false
    private var installID: UUID?
    private var ownerSubscription: AnyCancellable?
    private var pickerSubscription: AnyCancellable?
    private var rosterSubscription: AnyCancellable?
    private var rolloutSubscription: AnyCancellable?
    private var previousRollout = false
    private var cached: (namespace: String, manifest: String, providers: [JSInstalledProvider])?

    var providers: [JSInstalledProvider] {
        let manifest = manifestURLString
        guard let owner = currentOwner(), !manifest.isEmpty else { return [] }
        if let cached, cached.namespace == owner.namespace, cached.manifest == manifest { return cached.providers }
        let providers = loadCachedProviders(for: owner, manifest: manifest)
        cached = (owner.namespace, manifest, providers)
        return providers
    }

    var userEnabled: Bool {
        get { currentOwner().map { defaults.bool(forKey: $0.key(Keys.userEnabled)) } ?? false }
        set {
            guard let owner = currentOwner() else { return }
            defaults.set(newValue, forKey: owner.key(Keys.userEnabled))
            revokePendingWork()
        }
    }

    var manifestURLString: String {
        currentOwner().flatMap { defaults.string(forKey: $0.key(Keys.manifestURL)) } ?? ""
    }
    var hasSavedManifest: Bool {
        guard let owner = currentOwner() else { return false }
        if defaults.object(forKey: owner.key(Keys.manifestURL)) != nil { return true }
        guard let directory = cacheDirectory(for: owner, create: false) else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.json").path)
    }

    func replacesSavedManifest(_ raw: String) -> Bool {
        guard hasSavedManifest else { return false }
        guard let saved = JSProviderManifestLoader.manifestURL(from: manifestURLString) else { return true }
        return saved != JSProviderManifestLoader.manifestURL(from: raw)
    }

    var repoName: String? {
        currentOwner().flatMap { defaults.string(forKey: $0.key(Keys.repoName)) }
    }

    struct Owner: Equatable, Sendable {
        let namespace: String
        let session: UUID
        let generation: UInt64
        func key(_ name: String) -> String { "\(name).\(namespace)" }
    }

    typealias Loader = @MainActor (String, @escaping @MainActor @Sendable () -> Bool,
                                    @escaping JSProviderManifestLoader.Validated) async ->
        Result<(manifestName: String?, providers: [JSInstalledProvider]), JSProviderManifestLoader.LoadError>
    private let defaults: UserDefaults
    private let currentOwner: @MainActor () -> Owner?
    private let load: Loader
    private let cacheRoot: URL?

    init(defaults: UserDefaults = .standard,
         cacheRoot: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
         currentOwner: @escaping @MainActor () -> Owner? = {
             guard let session = LegacyWatchOwnership.captureApplicationEpoch(),
                   let profile = ProfileStore.shared.active, !profile.isKids, !ProfileStore.shared.needsPicker else { return nil }
             let account = CredentialScopeRegistry.shared.capture()
             let key = "\(account.namespace).\(profile.id.uuidString)"
             let namespace = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
             return Owner(namespace: namespace, session: session, generation: account.generation)
         },
         load: @escaping Loader = { raw, current, validated in
             await JSProviderManifestLoader.install(from: raw, current: current, validated: validated)
         }) {
        self.defaults = defaults
        self.currentOwner = currentOwner
        self.cacheRoot = cacheRoot
        self.load = load
        previousRollout = rolloutEnabled
        // RemoteConfig installs on the main actor. A later re-enable never resurrects an earlier run.
        rolloutSubscription = NotificationCenter.default.publisher(for: RemoteConfig.didInstall)
            .sink { [weak self] _ in
                guard let self, self.rolloutEnabled != self.previousRollout else { return }
                self.previousRollout = self.rolloutEnabled
                self.revokePendingWork()
            }
        // Unlocking the same profile or changing its Kids setting need not rotate the account
        // epoch. Retire live player grants during publication, even with no source-list on screen.
        pickerSubscription = ProfileStore.shared.$pickedThisLaunch.dropFirst().sink { [weak self] picked in
            if !picked { self?.revokePendingWork() }
        }
        rosterSubscription = ProfileStore.shared.$profiles.dropFirst().sink { [weak self] roster in
            let profiles = ProfileStore.shared
            guard let id = profiles.active?.id,
                  roster.first(where: { $0.id == id })?.isKids == false,
                  profiles.pickedThisLaunch || roster.count == 1 else {
                self?.revokePendingWork()
                return
            }
        }
        ownerSubscription = NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in self?.revokePendingWork() }
            }
    }

    private func revokePendingWork() {
        installID = nil
        isInstalling = false
        epoch &+= 1
    }

    var admissionOwner: Owner? { currentOwner() }

    func playbackGrant(for owner: Owner) -> UUID? {
        guard currentOwner() == owner, isFeatureEnabled else { return nil }
        if let issuedGrant, issuedGrant.owner == owner { return issuedGrant.id }
        let key = Self.remoteFlagKey
        let id = JSProviderPlaybackAuthority.shared.issue { [session = owner.session, generation = owner.generation] in
            LegacyWatchOwnership.captureApplicationEpoch() == session &&
                CredentialScopeRegistry.shared.capture().generation == generation &&
                RemoteConfig.snapshot.isFeatureOn(key, default: RemoteConfigDefaults.featureCommunityJSPlugins)
        }
        issuedGrant = (owner, id)
        return id
    }

    // MARK: Gate

    /// The master gate: the RemoteConfig fleet flag AND the per-device toggle. Both default OFF, so an
    /// untouched install (and an unreachable RemoteConfig) never runs a provider.
    var isFeatureEnabled: Bool {
        userEnabled && rolloutEnabled
    }

    private var rolloutEnabled: Bool {
        RemoteConfig.snapshot.isFeatureOn(
            Self.remoteFlagKey, default: RemoteConfigDefaults.featureCommunityJSPlugins
        )
    }

    /// The providers a consumer may actually run: empty whenever the gate is off, so no path can execute
    /// provider code without the feature being explicitly enabled.
    var enabledProviders: [JSInstalledProvider] {
        isFeatureEnabled ? providers : []
    }

    /// The providers that apply to a given media type, gate-respecting.
    func providers(forMediaType mediaType: String) -> [JSInstalledProvider] {
        enabledProviders.filter { $0.supports(mediaType: mediaType) }
    }

    struct SettingsTarget: Equatable {
        let owner: Owner
        let revision: Int
    }

    var settingsTarget: SettingsTarget? {
        currentOwner().map { SettingsTarget(owner: $0, revision: epoch) }
    }

    func editIfCurrent(_ target: SettingsTarget?, _ change: () -> Void) {
        guard let target, target == settingsTarget else { return }
        change()
    }

    var managementStatus: String {
        if admissionOwner == nil { return "Select an adult profile to manage providers." }
        if hasSavedManifest && manifestURLString.isEmpty { return "Remove or replace the unreadable saved manifest." }
        if !manifestURLString.isEmpty && providers.isEmpty {
            return "No scripts are available. Refresh the manifest or remove it."
        }
        // No approved Apple publisher can currently supply a mounted source. A local preference
        // and the fleet gate alone do not establish that providers are running.
        if userEnabled { return "Your choice is saved. Provider execution is unavailable in this build." }
        return "Off for this profile. Installing a manifest only downloads files."
    }

    // MARK: Install / remove

    struct InstallSummary { let repoName: String?; let installed: Int; let failed: Bool; let message: String }

    /// Fetch the manifest at `raw` and install every enabled provider, caching code to disk. Returns a summary
    /// for the settings UI. Replacing a saved manifest requires a fresh profile opt-in.
    func install(from raw: String) async -> InstallSummary {
        let superseded = InstallSummary(repoName: nil, installed: 0, failed: true,
                                        message: "This provider update is no longer active.")
        guard let owner = currentOwner(), !Task.isCancelled else { return superseded }
        let id = UUID()
        let rollout = rolloutEnabled
        installID = id
        isInstalling = true
        defer {
            if installID == id {
                installID = nil
                isInstalling = false
            }
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && self.installID == id && self.currentOwner() == owner && self.rolloutEnabled == rollout
        }
        let result = await load(raw, current) { [weak self] manifest in
            guard let self, current(), let approvedURL = JSProviderManifestLoader.manifestURL(from: self.manifestURLString),
                  approvedURL == JSProviderManifestLoader.manifestURL(from: raw) else { return }
            self.reconcile(manifest, owner: owner)
        }
        guard current() else { return superseded }
        switch result {
        case let .success((name, installed)):
            guard !installed.isEmpty else {
                // The loader reserves a successful empty response for a manifest disabling every script.
                if !manifestURLString.isEmpty,
                   JSProviderManifestLoader.manifestURL(from: manifestURLString) == JSProviderManifestLoader.manifestURL(from: raw) {
                    removeAll()
                }
                return InstallSummary(repoName: name, installed: 0, failed: true,
                                      message: "No enabled providers found in that manifest.")
            }
            let replacing = replacesSavedManifest(raw)
            let manifest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let oldSettings = savedSettingsKeys(for: owner)
            guard persist(installed, for: owner, manifest: manifest) else {
                return InstallSummary(repoName: name, installed: 0, failed: true,
                                      message: "Could not save the installed providers.")
            }
            if replacing {
                defaults.removeObject(forKey: owner.key(Keys.userEnabled))
            }
            defaults.set(manifest, forKey: owner.key(Keys.manifestURL))
            defaults.set(name, forKey: owner.key(Keys.repoName))
            cached = (owner.namespace, manifest, installed)
            let keptSettings = installed.filter(\.hasSettings).map { settingsKey($0, owner: owner) }
            for key in oldSettings.subtracting(keptSettings) { defaults.removeObject(forKey: key) }
            epoch &+= 1
            return InstallSummary(repoName: name, installed: installed.count, failed: false,
                                  message: "Installed \(installed.count) community provider\(installed.count == 1 ? "" : "s").")
        case let .failure(error):
            return InstallSummary(repoName: nil, installed: 0, failed: true, message: Self.describe(error))
        }
    }

    // A validated registry can withdraw a script, narrow its scope, or replace its digest independently
    // of download availability. Retire previous grants before requesting any replacement scripts.
    private func reconcile(_ manifest: JSProviderManifest, owner: Owner) {
        let previous = providers
        let retained = previous.filter { old in
            guard let entry = manifest.scrapers.first(where: { $0.id == old.id }), entry.isEnabled,
                  entry.sha256.caseInsensitiveCompare(old.codeDigest) == .orderedSame,
                  entry.supportsSettings == old.hasSettings else { return false }
            return old.supportedTypes.allSatisfy { entry.supports(mediaType: $0) }
        }
        guard retained.count < previous.count else { return }
        guard persist(retained, for: owner, manifest: manifestURLString) else { removeAll(); return }
        for old in previous where !retained.contains(where: { $0.id == old.id }) {
            defaults.removeObject(forKey: settingsKey(old, owner: owner))
        }
        cached = (owner.namespace, manifestURLString, retained)
        epoch &+= 1
    }

    /// Re-fetch from the stored manifest URL (backend-first: providers auto-update with no app release). No-op
    /// when nothing is installed.
    func refreshFromStoredManifest() async -> InstallSummary? {
        guard !manifestURLString.isEmpty else { return nil }
        return await install(from: manifestURLString)
    }

    /// Removing the registry also withdraws this profile's permission for a future installation.
    func removeAll() {
        guard let owner = currentOwner() else { return }
        for key in savedSettingsKeys(for: owner) { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: owner.key(Keys.userEnabled))
        defaults.removeObject(forKey: owner.key(Keys.manifestURL))
        defaults.removeObject(forKey: owner.key(Keys.repoName))
        cached = nil
        clearCache(for: owner)
        revokePendingWork()
    }

    // MARK: Disk cache (Caches/jsproviders)

    private func cacheDirectory(for owner: Owner, create: Bool = true) -> URL? {
        guard let base = cacheRoot else { return nil }
        let dir = base.appendingPathComponent("jsproviders", isDirectory: true)
            .appendingPathComponent(owner.namespace, isDirectory: true)
        if create { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    private struct CachedIndexEntry: Codable {
        let manifestDigest: String
        let id: String; let name: String; let version: String?
        let supportedTypes: [String]; let hasSettings: Bool; let file: String; let codeDigest: String
    }

    // The cache and preferences have separate commit points. Bind the index to the chosen manifest
    // without duplicating a configured URL or its query string on disk.
    private func manifestDigest(_ manifest: String) -> String {
        SHA256.hash(data: Data(manifest.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func persist(_ providers: [JSInstalledProvider], for owner: Owner, manifest: String) -> Bool {
        guard let dir = cacheDirectory(for: owner) else { return false }
        let digest = manifestDigest(manifest)
        var index: [CachedIndexEntry] = []
        for p in providers {
            // A new immutable filename keeps a failed refresh from overwriting the provider code referenced by
            // the prior index. The index swap below is the single commit point for a complete install.
            let file = "\(p.id)-\(UUID().uuidString).js"
            let url = dir.appendingPathComponent(file)
            guard let data = p.code.data(using: .utf8),
                  (try? data.write(to: url, options: .atomic)) != nil else { return false }
            index.append(CachedIndexEntry(manifestDigest: digest, id: p.id, name: p.name, version: p.version,
                                          supportedTypes: p.supportedTypes, hasSettings: p.hasSettings, file: file, codeDigest: p.codeDigest))
        }
        guard let data = try? JSONEncoder().encode(index),
              (try? data.write(to: dir.appendingPathComponent("index.json"), options: .atomic)) != nil else { return false }
        let referenced = Set(index.map(\.file) + ["index.json"])
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for file in contents where !referenced.contains(file) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(file))
            }
        }
        return true
    }

    private func loadCachedProviders(for owner: Owner, manifest: String) -> [JSInstalledProvider] {
        let digest = manifestDigest(manifest)
        guard let dir = cacheDirectory(for: owner),
              let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
              (try? VortxNativeBootstrapArchive.requireUnambiguousJSON(data)) != nil,
              let index = try? JSONDecoder().decode([CachedIndexEntry].self, from: data),
              index.count <= JSProviderManifest.maximumEntries,
              index.allSatisfy({ $0.manifestDigest == digest }),
              Set(index.map(\.id)).count == index.count else { return [] }
        return index.compactMap { entry in
            let fileURL = dir.appendingPathComponent(entry.file).standardizedFileURL
            guard !entry.supportedTypes.isEmpty,
                  entry.supportedTypes.allSatisfy({ ["movie", "tv"].contains($0.lowercased()) }),
                  entry.id.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", options: .regularExpression) != nil,
                  entry.file.range(of: "^[A-Za-z0-9._-]+\\.js$", options: .regularExpression) != nil,
                  fileURL.deletingLastPathComponent() == dir.standardizedFileURL,
                  let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 2 * 1024 * 1024,
                  let code = try? String(contentsOf: fileURL, encoding: .utf8), code.utf8.count <= 2 * 1024 * 1024,
                  !code.isEmpty,
                  SHA256.hash(data: Data(code.utf8)).map({ String(format: "%02x", $0) }).joined().caseInsensitiveCompare(entry.codeDigest) == .orderedSame else { return nil }
            return JSInstalledProvider(id: entry.id, name: entry.name, version: entry.version,
                                       supportedTypes: entry.supportedTypes, hasSettings: entry.hasSettings, code: code, codeDigest: entry.codeDigest)
        }
    }

    private func clearCache(for owner: Owner) {
        guard let dir = cacheDirectory(for: owner) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Per-provider settings (onSettings blueprints), persisted as JSON

    // A different manifest or a replacement script must not inherit settings from an unrelated provider
    // using the same short id. Never put the configured URL into a preference key.
    private func savedSettingsKeys(for owner: Owner) -> Set<String> {
        // A cache eviction must not make the previous manifest's saved choices impossible to remove.
        let suffix = owner.key("")
        return Set(defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix("jsProviders.settings.") && $0.hasSuffix(suffix)
        })
    }

    private func settingsKey(_ provider: JSInstalledProvider, owner: Owner) -> String {
        let manifest = manifestDigest(manifestURLString)
        return owner.key("jsProviders.settings.\(manifest).\(provider.id).\(provider.codeDigest)")
    }

    func settingsJSON(for providerID: String) -> String {
        guard let owner = currentOwner(), let provider = providers.first(where: { $0.id == providerID && $0.hasSettings }) else { return "{}" }
        return defaults.string(forKey: settingsKey(provider, owner: owner)) ?? "{}"
    }

    func setSettingsJSON(_ json: String, for providerID: String) {
        guard let owner = currentOwner(), let provider = providers.first(where: { $0.id == providerID && $0.hasSettings }) else { return }
        defaults.set(json, forKey: settingsKey(provider, owner: owner))
        epoch &+= 1
    }

    private static func describe(_ error: JSProviderManifestLoader.LoadError) -> String {
        switch error {
        case .invalidManifestURL: return "That does not look like a valid manifest URL."
        case let .manifestFetchFailed(code): return "Could not fetch the manifest (\(code == 0 ? "no response" : "HTTP \(code)"))."
        case .manifestDecodeFailed: return "The manifest could not be read."
        case .manifestTooLarge: return "That manifest is too large."
        case .invalidEntries: return "That manifest contains unsupported provider entries."
        case let .providerFetchFailed(id, status): return "Failed to fetch provider \(id) (HTTP \(status))."
        case let .providerTooLarge(id): return "Provider \(id) is too large."
        case let .providerDigestMismatch(id): return "Provider \(id) did not match its manifest digest."
        }
    }
}
