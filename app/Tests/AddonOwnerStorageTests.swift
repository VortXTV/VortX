import Foundation

// Compile the production tombstone sources without the unrelated Keychain/session stack.
// Migration/storage below runs real production functions against an isolated defaults suite.
final class CredentialScopeRegistry: @unchecked Sendable {
    static let shared = CredentialScopeRegistry()
    struct Capture { let namespace: String }
    private let lock = NSLock()
    private var namespace = "signed-out-device"
    func setNamespace(_ value: String) { lock.lock(); defer { lock.unlock() }; namespace = value }
    func capture() -> Capture { lock.lock(); defer { lock.unlock() }; return Capture(namespace: namespace) }
    func isCurrent(_ capture: Capture) -> Bool { true }
}
enum DiagnosticsLog { static func log(_ category: String, _ message: String) {} }

@main enum AddonOwnerStorageTests {
    static func main() {
        let suite = "AddonOwnerStorageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = "account.11111111-1111-1111-1111-111111111111"
        let b = "account.22222222-2222-2222-2222-222222222222"
        let url = "https://example.invalid/addon/manifest.json"
        let removed = "stremiox.addons.removedAt", added = "stremiox.addons.addedAt"
        defaults.set([url: 100.0], forKey: removed)
        defaults.set([url: 200.0], forKey: AddonOwnerStorage.key(added, namespace: a))
        defaults.set([url], forKey: "stremiox.addons.deleted")
        defaults.set([url], forKey: "vortx.sync.appliedAddonOrder")
        defaults.set(true, forKey: "vortx.sync.addonBaselineStampedV2")
        precondition(!AddonOwnerStorage.migrateLegacy(namespace: "signed-out-device", authenticated: true, defaults: defaults))
        precondition(!AddonOwnerStorage.migrateLegacy(namespace: a, authenticated: false, defaults: defaults))
        precondition(AddonOwnerStorage.migrateLegacy(namespace: a, authenticated: true, defaults: defaults))
        precondition((defaults.dictionary(forKey: AddonOwnerStorage.key(added, namespace: a))?[url] as? NSNumber)?.doubleValue == 200)
        precondition(defaults.stringArray(forKey: AddonOwnerStorage.key("vortx.sync.appliedAddonOrder", namespace: a)) == [url])
        precondition(!AddonOwnerStorage.migrateLegacy(namespace: b, authenticated: true, defaults: defaults))
        precondition(defaults.object(forKey: AddonOwnerStorage.key(removed, namespace: b)) == nil)
        precondition(defaults.object(forKey: AddonOwnerStorage.key(removed, namespace: "signed-out-device")) == nil)
        precondition(defaults.dictionary(forKey: removed) != nil, "legacy source stays quarantined, recoverable")
        CredentialScopeRegistry.shared.setNamespace(a)
        precondition(AddonTombstones.all(defaults: defaults).isEmpty, "newer existing install out-races migrated removal")
        AddonTombstones.tombstone("https://example.invalid/a", defaults: defaults)
        CredentialScopeRegistry.shared.setNamespace(b)
        precondition(AddonTombstones.all(defaults: defaults).isEmpty)
        AddonTombstones.tombstone("https://example.invalid/b", defaults: defaults)
        CredentialScopeRegistry.shared.setNamespace("signed-out-device")
        precondition(AddonTombstones.all(defaults: defaults).isEmpty)
        AddonTombstones.tombstone("https://example.invalid/guest", defaults: defaults)
        CredentialScopeRegistry.shared.setNamespace(a)
        precondition(AddonTombstones.all(defaults: defaults) == ["https://example.invalid/a"])
        CredentialScopeRegistry.shared.setNamespace(b)
        precondition(AddonTombstones.all(defaults: defaults) == ["https://example.invalid/b"])
        CredentialScopeRegistry.shared.setNamespace("signed-out-device")
        precondition(AddonTombstones.all(defaults: defaults) == ["https://example.invalid/guest"])
        defaults.set([url: 300.0], forKey: AddonOwnerStorage.key(removed, namespace: b))
        precondition((defaults.dictionary(forKey: AddonOwnerStorage.key(removed, namespace: a))?[url] as? NSNumber)?.doubleValue == 100)
        precondition(AddonOwnerStorage.migrateLegacy(namespace: a, authenticated: true, defaults: defaults), "same owner may retry after interrupted migration")
        defaults.set("bad-marker", forKey: "vortx.sync.addons.legacyClaim.v2")
        precondition(!AddonOwnerStorage.migrateLegacy(namespace: a, authenticated: true, defaults: defaults))
        // An overflowing owner has no full receipt left for z, even when it appeared first.
        // The old document can no longer reinstall it, or promote a flat list into a new removal.
        let c = "account.33333333-3333-3333-3333-333333333333"
        CredentialScopeRegistry.shared.setNamespace(c)
        let z = "https://z.invalid/manifest.json"
        let tied = "https://zz.invalid/manifest.json"
        var receipts: [String: Any] = [z: ["removedAt": 100.0], tied: ["removedAt": 200.0]]
        for n in 0..<10_000 { receipts["https://a.invalid/\(n)"] = ["addedAt": 200.0] }
        AddonTombstones.merge(legacyIDs: [], stampsRaw: receipts, defaults: defaults)
        let retained = AddonTombstones.timestampsForSync(defaults: defaults)
        precondition(retained.count == 10_000 && retained[z] == nil && retained[tied] == nil)
        let deferred = AddonTombstones.defersImport(defaults: defaults)
        precondition(deferred(" \(z.uppercased()) ") && deferred(tied) && !deferred(url))
        precondition(!AddonTombstones.all(defaults: defaults).contains(z), "a deferred import may not uninstall a local record")
        CredentialScopeRegistry.shared.setNamespace(b)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z))
        CredentialScopeRegistry.shared.setNamespace(c)
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [z: ["addedAt": 90.0]], defaults: defaults)
        precondition(AddonTombstones.defersImport(defaults: defaults)(z))
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [z: ["addedAt": 100.0]], defaults: defaults)
        precondition(AddonTombstones.timestampsForSync(defaults: defaults)[z] == nil)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z), "explicit equal install wins after re-eviction")
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [z: ["removedAt": 100.0]], defaults: defaults)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z), "the same removal cannot win on replay")
        // Even this newer explicit install fits only the compact history, below 10,000 other clocks.
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [z: ["addedAt": 110.0]], defaults: defaults)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z))
        AddonTombstones.merge(legacyIDs: [z], stampsRaw: [:], webIDs: [z], defaults: defaults)
        precondition(!AddonTombstones.all(defaults: defaults).contains(z))
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z))
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [z: ["removedAt": 120.0]], defaults: defaults)
        precondition(AddonTombstones.defersImport(defaults: defaults)(z))
        AddonTombstones.forget(z, defaults: defaults)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(z))
        CredentialScopeRegistry.shared.setNamespace("account.44444444-4444-4444-4444-444444444444")
        let oldInstall = "https://only-added.invalid/manifest.json"
        let oldRemoval = "https://overflow-removed.invalid/manifest.json"
        var saturated: [String: Any] = [oldInstall: ["addedAt": 100.0], oldRemoval: ["removedAt": 100.0]]
        let local = "https://mixed.invalid/manifest.json"
        saturated[local] = ["addedAt": 250.0]
        // Seed another, distinct synthetic fingerprint in the same 12-bit owner bucket as local.
        let boundaryKey = AddonOwnerStorage.currentKey("addonImportBoundary.v1")
        defaults.set(["kO" + String(repeating: "A", count: 41) + "=": 100.0], forKey: boundaryKey)
        for n in 0..<14_096 { saturated["https://bulk.invalid/\(n)"] = ["addedAt": 300.0] }
        AddonTombstones.merge(legacyIDs: [], stampsRaw: saturated, defaults: defaults)
        let importGate = AddonTombstones.defersImport(defaults: defaults)
        precondition(!importGate(oldInstall), "install-only overflow cannot invent a removal")
        precondition(importGate(oldRemoval))
        precondition(!AddonTombstones.defersImport(defaults: defaults, includeAmbiguous: false)(oldRemoval),
                     "a prefix alone cannot erase the prior document descriptor")
        AddonTombstones.merge(legacyIDs: [oldInstall, oldRemoval], stampsRaw: [:],
                              webIDs: [oldInstall, oldRemoval], defaults: defaults)
        precondition(AddonTombstones.all(defaults: defaults).isEmpty, "prefixes cannot uninstall local records")
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [oldRemoval: ["addedAt": 110.0]], defaults: defaults)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(oldRemoval),
                     "keep explicit reinstalls newer than a prefix but older than the primary map")
        precondition((defaults.dictionary(forKey: boundaryKey)?["kO"] as? NSNumber)?.doubleValue == 250.0,
                     "mixed bucket must retain removal ambiguity and the newest install clock")
        // A partial restore can leave room in the full map for a stale receipt.
        defaults.removeObject(forKey: AddonOwnerStorage.currentKey(added))
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [local: ["removedAt": 150.0]], defaults: defaults)
        precondition(!AddonTombstones.all(defaults: defaults).contains(local))
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [local: ["addedAt": 250.0]], defaults: defaults)
        precondition(AddonTombstones.defersImport(defaults: defaults)(local), "prefix equality is ambiguous")
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [local: ["addedAt": 251.0]], defaults: defaults)
        precondition(!AddonTombstones.defersImport(defaults: defaults)(local))
        // Retry a legacy migration after this owner already compacted the newer receipts.
        let retrySuite = "AddonOwnerStorageTests.retry.\(UUID().uuidString)"
        let retry = UserDefaults(suiteName: retrySuite)!
        defer { retry.removePersistentDomain(forName: retrySuite) }
        CredentialScopeRegistry.shared.setNamespace(c)
        let previousInstall = "https://newer-install.invalid/manifest.json"
        let unrelated = "https://never-seen.invalid/manifest.json"
        receipts[previousInstall] = ["addedAt": 100.0]
        AddonTombstones.merge(legacyIDs: [], stampsRaw: receipts, defaults: retry)
        retry.set([z: 90.0, unrelated: 80.0], forKey: added)
        retry.set([previousInstall: 90.0], forKey: removed)
        retry.set([previousInstall], forKey: "stremiox.addons.deleted")
        precondition(AddonOwnerStorage.migrateLegacy(namespace: c, authenticated: true, defaults: retry))
        precondition(AddonTombstones.defersImport(defaults: retry)(z))
        precondition(!AddonTombstones.all(defaults: retry).contains(previousInstall))
        let migrated = AddonTombstones.timestampsForSync(defaults: retry)
        precondition(migrated.count == 10_000 && migrated[unrelated] == nil)
        AddonTombstones.merge(legacyIDs: [], stampsRaw: [unrelated: ["removedAt": 70.0]], defaults: retry)
        precondition(!AddonTombstones.defersImport(defaults: retry)(unrelated), "an older migrated install must survive in compact history")
        retry.set([z: 110.0, tied: 200.0], forKey: added)
        precondition(AddonOwnerStorage.migrateLegacy(namespace: c, authenticated: true, defaults: retry))
        precondition(!AddonTombstones.defersImport(defaults: retry)(z))
        precondition(!AddonTombstones.defersImport(defaults: retry)(tied), "an explicit legacy install also wins an exact tie")
        precondition(AddonTombstones.timestampsForSync(defaults: retry).count == 10_000)
        print("PASS production add-on owner key isolation, authenticated legacy claim, max receipts, order/baseline, retry and malformed marker")
    }
}
