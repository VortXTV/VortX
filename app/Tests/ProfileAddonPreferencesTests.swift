import Foundation

// The harness compiles the shipping UserProfile and extracts the actual ProfileStore methods.
// These minimal dependencies keep the test away from the app, Keychain and media lifecycle.
enum SourceType: String { case debrid, torrent }
final class SourcePreferences {
    static let shared = SourcePreferences()
    static let defaultTypeOrder: [SourceType] = [.debrid, .torrent]
    static let defaultUseAddonOrder = false
    static let orderKey = "test.profileAddons.types.\(UUID())"
    static let addonOrderKey = "test.profileAddons.useOrder.\(UUID())"
    func reload() {}
}
final class VortXSyncManager {
    static let shared = VortXSyncManager()
    static var appliedAddonOrder: [String] = []
    var accountWrites = 0
    func applyInAppAddonOrder(_ urls: [String]) { accountWrites += 1; Self.appliedAddonOrder = urls }
    static func orderedByApplied<T>(_ items: [T], url: (T) -> String) -> [T] {
        ProfileAddonPreferencesPolicy.sorted(items,
            order: ProfileStore.activeAddonOrder(accountOrder: appliedAddonOrder), key: url)
    }
}
struct TestAddon { var transportUrl: String }
final class CoreBridge {
    static let shared = CoreBridge()
    var addons: [TestAddon] = []
    var nativeOrders: [([String], UUID)] = []
    func reorderAddonsForActiveProfile(_ urls: [String], profileID: UUID, expectedGeneration: UUID? = nil) {
        nativeOrders.append((urls, profileID))
    }
    var target = PlaybackMutationTarget()
    func captureNativePlaybackTarget() -> PlaybackMutationTarget { target }
    // A sync of the same viewer keeps this answer; the fixtures here have no sync running.
    func captureNativeViewerTarget() -> PlaybackMutationTarget { captureNativePlaybackTarget() }
}
// The shipping capture and order paths now use native ownership with or without the compiler flag.
enum NativePreferenceGroup: Hashable { case playback, discovery, theme }
struct PlaybackMutationTarget: Equatable {
    let generation = UUID()
    func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.target == self }
}
final class ProfileStore {
    var profiles: [UserProfile] = []
    var activeID: UUID?
    var active: UserProfile? { profiles.first { $0.id == activeID } }
    static let activeDisabledAddonsKey = "test.profileAddons.disabled.\(UUID())"
    static let activeAddonOrderOverrideKey = "test.profileAddons.order.\(UUID())"
    var writes = 0
    func update(_ profile: UserProfile) {
        profiles[profiles.firstIndex(where: { $0.id == profile.id })!] = profile
        writes += 1
        if let active { publish(active) }
    }
    var nativeProjectionTarget: PlaybackMutationTarget?
    var nativePublishedPlayback: UserProfile.PlaybackPrefs?
    var nativePublishedPlaybackSource: NativePlaybackProjectionSource?
    var editedGroups: [Set<NativePreferenceGroup>] = []
    func publish(_ profile: UserProfile) {
        applyAddonPreferences(profile)
        nativeProjectionTarget = CoreBridge.shared.captureNativePlaybackTarget()
        nativePublishedPlayback = currentPlaybackPrefs()
        nativePublishedPlaybackSource = .init(playback: profile.playback, addonPreferences: profile.addonPreferences)
    }
    func nativePreferenceIsLocalRevert(_ profile: UserProfile, group: NativePreferenceGroup) -> Bool { false }
    func update(_ profile: UserProfile, editedPreferenceGroups: Set<NativePreferenceGroup>) {
        editedGroups.append(editedPreferenceGroups)
        update(profile)
    }
    func currentPlaybackPrefs() -> UserProfile.PlaybackPrefs {
        var prefs = active?.playback ?? Self.playback()
        prefs.sourceTypeOrder = UserDefaults.standard.string(forKey: SourcePreferences.orderKey)?.components(separatedBy: ",")
        prefs.useAddonOrder = UserDefaults.standard.bool(forKey: SourcePreferences.addonOrderKey)
        return prefs
    }
    func selectForTest(_ profile: UserProfile) {
        if active != nil { capturePlayback() }
        CoreBridge.shared.target = PlaybackMutationTarget()
        activeID = profile.id
        publish(active!)
    }
    static func playback(types: [String] = ["debrid", "torrent"], useOrder: Bool = false) -> UserProfile.PlaybackPrefs {
        UserProfile.PlaybackPrefs(audioLang: "en", subtitleLang: "en", forcedPolicy: "forced", subFont: "system",
            subSize: "medium", subColor: "white", subBackground: "none", sourceTypeOrder: types, useAddonOrder: useOrder)
    }
}

@main enum ProfileAddonPreferencesTests {
    @MainActor static func main() throws {
        let a = "https://addons.example/Config/A/manifest.json"
        let b = "https://addons.example/Config/a/manifest.json"
        let c = "https://addons.example/other/manifest.json"
        let policy = ProfileAddonPreferencesPolicy.self
        precondition(policy.identity(" HTTPS://ADDONS.EXAMPLE/Config/A/manifest.json ") == a)
        precondition(policy.identity(a) != policy.identity(b), "configured path case is identity")
        var reads = 0
        func transport(_ value: String) -> String { reads += 1; return value }
        precondition(policy.sorted([a, b, c], order: [], key: transport) == [a, b, c] && reads == 0)
        precondition(policy.sorted([a, b, c], order: [b, a], key: transport) == [b, a, c] && reads == 3)
        let many = (0..<3237).map { "https://fixture.invalid/\($0)" }
        reads = 0
        let ordered = policy.sorted(many, order: [many[3000], many[2], many[3000]], key: transport)
        precondition(reads == many.count && Array(ordered.prefix(4)) == [many[3000], many[2], many[0], many[1]])
        precondition(policy.disabled(override: nil, inherited: [a]) == [a])
        precondition(policy.disabled(override: [], inherited: [a]).isEmpty, "empty override differs from inheritance")

        var owner = UserProfile(id: UserProfile.ownerID, name: "Main", avatar: "🍿", isOwner: true,
            playback: ProfileStore.playback(), disabledAddons: [a],
            addonPreferences: ProfileAddonPreferences(disabledAddonURLsOverride: [a]))
        let child = UserProfile(name: "Child", avatar: "🌙", playback: ProfileStore.playback())
        let store = ProfileStore()
        store.profiles = [owner, child]
        VortXSyncManager.appliedAddonOrder = [a, b, c]
        CoreBridge.shared.addons = [a, b, c].map { TestAddon(transportUrl: $0) }
        defer {
            for key in [SourcePreferences.orderKey, SourcePreferences.addonOrderKey,
                        ProfileStore.activeDisabledAddonsKey, ProfileStore.activeAddonOrderOverrideKey] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        store.selectForTest(child)
        precondition(store.activeInheritsAddonVisibility && store.activeInheritsAddonRanking)
        precondition(store.isAddonDisabledForActive(base: a) && !store.isAddonDisabledForActive(base: b))
        let beforeSwitch = store.active!.addonPreferences
        store.selectForTest(owner)
        store.selectForTest(child)
        precondition(store.active!.addonPreferences == beforeSwitch, "switching must not create overrides")

        // Main changes flow to an already selected child; account order remains a live read.
        owner.disabledAddons = [b]
        owner.addonPreferences?.disabledAddonURLsOverride = [b]
        owner.playback = ProfileStore.playback(types: ["torrent", "debrid"], useOrder: true)
        store.update(owner)
        VortXSyncManager.appliedAddonOrder = [c, b, a]
        let inheritedOrder: [String] = [] // the input descriptors already carry native kernel order
        precondition(VortXSyncManager.orderedByApplied([a, b, c], url: { $0 }) == [a, b, c],
                     "a stale account mirror cannot reorder live descriptors")
        precondition(VortXSyncManager.orderedByApplied([c, b, a], url: { $0 }) == [c, b, a],
                     "the inherited list follows an updated native order")
        precondition(store.isAddonDisabledForActive(base: b) && !store.isAddonDisabledForActive(base: a))
        precondition(store.effectiveAddonRanking(for: store.active!).sourceTypeOrder == ["torrent", "debrid"])
        precondition(ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder) == inheritedOrder)
        store.capturePlayback()
        precondition(store.active!.addonPreferences?.rankingOverride == nil, "capture inherited values without custom mode")

        let installedOrder = VortXSyncManager.appliedAddonOrder
        store.toggleAddon(base: a)
        precondition(!store.activeInheritsAddonVisibility && store.activeInheritsAddonRanking)
        precondition(Set(store.active!.addonPreferences!.disabledAddonURLsOverride!) == [a, b])
        precondition(store.profiles[0] == owner, "visibility override cannot mutate Main")
        store.setAddonOrder([b, a, c], for: child.id)
        precondition(!store.activeInheritsAddonRanking)
        precondition(VortXSyncManager.appliedAddonOrder == installedOrder && VortXSyncManager.shared.accountWrites == 0,
                     "shared-profile reorder never writes owner order or installed roster")
        precondition(ProfileStore.activeAddonOrder(accountOrder: installedOrder) == [b, a, c])
        precondition(VortXSyncManager.orderedByApplied([c, b, a], url: { $0 }) == [b, a, c])
        let customWire = try JSONEncoder().encode(store.active!)
        let restored = try JSONDecoder().decode(UserProfile.self, from: customWire)
        precondition(restored == store.active!, "sync and backup round trip")
        store.resetAddonVisibilityToMain()
        precondition(store.activeInheritsAddonVisibility && !store.activeInheritsAddonRanking)
        precondition(store.isAddonDisabledForActive(base: b) && !store.isAddonDisabledForActive(base: a))
        store.resetAddonRankingToMain()
        precondition(store.activeInheritsAddonRanking)
        precondition(ProfileStore.activeAddonOrder(accountOrder: installedOrder) == inheritedOrder)
        precondition(VortXSyncManager.orderedByApplied([c, b, a], url: { $0 }) == [c, b, a])
        let resetWire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.active!)) as! [String: Any]
        let resetPrefs = resetWire["addonPreferences"] as! [String: Any]
        precondition(resetPrefs["rankingOverride"] == nil && resetPrefs["disabledAddonURLsOverride"] == nil,
                     "reset removes both optional overrides from the sync/backup wire")

        // A real edit to the existing Source Order controls creates a ranking-only override.
        let writesBeforeCapture = store.writes
        store.capturePlayback()
        precondition(store.writes == writesBeforeCapture, "unchanged playback keeps inherited fields nil")
        UserDefaults.standard.set("debrid,torrent", forKey: SourcePreferences.orderKey)
        let target = CoreBridge.shared.target
        CoreBridge.shared.target = PlaybackMutationTarget()
        store.capturePlayback()
        precondition(store.writes == writesBeforeCapture && store.activeInheritsAddonRanking,
                     "capture must still represent the active projection")
        CoreBridge.shared.target = target
        store.capturePlayback()
        precondition(!store.activeInheritsAddonRanking && store.activeInheritsAddonVisibility)
        precondition(store.active!.addonPreferences?.rankingOverride?.sourceTypeOrder == ["debrid", "torrent"])
        precondition(store.writes == writesBeforeCapture + 1 && store.editedGroups.last == [.playback],
                     "a native capture is attributed to the playback group")
        store.selectForTest(owner)
        let writesBeforeStale = store.writes
        store.setAddonOrder([b, a], for: child.id)
        precondition(store.writes == writesBeforeStale && VortXSyncManager.shared.accountWrites == 0,
                     "late reorder from outgoing profile is rejected")
        store.setAddonOrder([a, c, b], for: owner.id)
        precondition(CoreBridge.shared.nativeOrders.count == 1 && VortXSyncManager.shared.accountWrites == 0,
                     "native Main reorder uses the explicit native boundary only")
        precondition(CoreBridge.shared.nativeOrders[0].0 == [a, c, b] && CoreBridge.shared.nativeOrders[0].1 == owner.id,
                     "Main keeps the exact requested account order and owner")

        let own = UserProfile(name: "Separate", avatar: "🌻", usesOwnAccount: true,
            playback: ProfileStore.playback(types: ["debrid", "torrent"], useOrder: false))
        store.profiles.append(own)
        store.selectForTest(own)
        precondition(!store.activeSharesMainAddons && !store.isAddonDisabledForActive(base: b))
        precondition(store.effectiveAddonRanking(for: own).sourceTypeOrder == ["debrid", "torrent"],
                     "own-account profile does not inherit Main's ranking or visibility")

        let inherited = ProfileAddonRanking(sourceTypeOrder: ["debrid", "torrent"], useAddonOrder: false)
        let migrated = policy.migrated(legacyDisabled: [a], legacyTypes: ["torrent", "debrid"],
            legacyUseOrder: true, inheritedRanking: inherited)
        precondition(migrated.disabledAddonURLsOverride == [a] && migrated.rankingOverride?.useAddonOrder == true)
        precondition(migrated.rankingOverride?.addonOrder == nil, "legacy source customization preserves account order")
        precondition(policy.migrated(legacyDisabled: nil, legacyTypes: inherited.sourceTypeOrder,
            legacyUseOrder: false, inheritedRanking: inherited) == ProfileAddonPreferences())
        let legacy = try JSONDecoder().decode(UserProfile.self,
            from: Data("{\"name\":\"Legacy\",\"disabledAddons\":[\"\(a)\"]}".utf8))
        precondition(legacy.addonPreferences == nil && legacy.disabledAddons == [a])
        print("PASS actual profile add-on methods: inheritance, customization, independent resets, switching, URL identity, migration, wire round trip, stale-action fence and account isolation")
    }
}
