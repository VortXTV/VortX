import Foundation
import CryptoKit
import os

/// One viewer of the app: local view settings (name, avatar, theme, parental PIN) plus an optional
/// binding to its own Stremio account. Profiles without their own account share the primary one,
/// so a "Kids" profile can be the same account with a different look and a PIN on the way out.
struct UserProfile: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var avatar: String                 // an emoji
    var accentID: String = "ember"
    var oled: Bool = false
    /// App UI text scale (0.80 to 1.40). Per-profile appearance, mirrored into ThemeManager on
    /// switch alongside accent/oled, so a Kids profile can run big text without changing an adult's.
    var textScale: Double = 1.0
    var pin: String? = nil             // 4-digit parental gate, nil = open
    var usesOwnAccount: Bool = false   // true = its own Stremio session in its own Keychain slot
    var email: String? = nil           // bound account email, display only
    /// The account's main profile (the one created by migration). It uses the account's own watch
    /// history, exactly like before profiles existed. Every other shared profile keeps its own.
    var isOwner: Bool = false
    /// Family head (the account owner) may edit this profile from the vortx.tv dashboard WITHOUT its
    /// PIN. Per-secondary, set from the dashboard. Default false. Governs WEB edit permission only,
    /// not the on-device profile-switch PIN gate (see vortx-dashboard-profile-mgmt-design).
    var familyEdit: Bool = false
    /// Per-profile playback preferences (audio/subtitle language plus subtitle style), mirrored
    /// into the flat UserDefaults keys the player reads when this profile becomes active.
    /// nil = never customized (pre-feature roster); seeded from the flat values on first load.
    var playback: PlaybackPrefs? = nil

    /// Per-profile discovery preferences. The active viewer's snapshot is flattened into the
    /// legacy UserDefaults keys that Home and Discover already read. nil is intentional for old
    /// rosters and new profiles: a real switch resolves it to clean discovery defaults instead of
    /// inheriting the previous viewer's catalog or provider choices.
    var discovery: ProfileDiscoveryPreferences? = nil

    /// Add-on transport URLs this profile has turned OFF. A per-profile, local overlay: the add-on
    /// stays installed on the account, it is just hidden from THIS profile's Home rows, Discover,
    /// and stream sources. nil/empty = every installed add-on is on, so older rosters and freshly
    /// installed add-ons default to visible. A Kids profile can drop the adult/torrent add-ons
    /// without touching anyone else. Follows the profile across devices like the rest of the roster.
    var disabledAddons: [String]? = nil

    /// nil is a legacy record; the resolver preserves its customized fields. New records carry an
    /// empty value whose two nil overrides mean live inheritance from Main. Keep the legacy fields
    /// alongside this full roster carrier for older clients and backups.
    var addonPreferences: ProfileAddonPreferences? = ProfileAddonPreferences()

    /// Kids profile: a parental-controls flag. When this profile is active the source list hides adult
    /// content and CAM/fake junk regardless of the global source filters (see
    /// `StreamRanking.passesUserFilters`). Pair it with a PIN on the adult profiles (so a child can't
    /// switch into them) and per-profile add-on hiding. Default false; follows the profile across devices.
    var isKids: Bool = false

    /// What follows a viewer between profiles: track languages and the subtitle look. Synced
    /// with the roster, so a profile keeps its preferences across devices. Raw-string fields
    /// mirror the UserDefaults representations one-to-one.
    struct PlaybackPrefs: Codable, Equatable, Sendable {
        var audioLang: String
        var subtitleLang: String
        var forcedPolicy: String
        var subFont: String
        var subSize: String
        var subColor: String
        var subBackground: String
        var subSizeScale: Double? = nil   // optional so older rosters decode
        var subBrightness: String? = nil   // optional so older rosters decode (#155); nil = 100% default
        /// Stream source-ranking taste (Debrid-first vs Torrent-first, trust add-on order vs app
        /// order). Optional so older rosters decode; nil means "leave the flat keys as they are".
        var sourceTypeOrder: [String]? = nil   // raw SourceType values, top priority first
        var useAddonOrder: Bool? = nil
        // Per-profile stream filters. Optional so older rosters decode; nil means "leave the flat
        // SourcePreferences keys as they are". Mirrored to stremiox.streaming.* in applyPlayback and
        // re-read by SourcePreferences.reload() on every profile switch.
        var safetyMode: String? = nil          // off / balanced / strict
        var instantOnly: Bool? = nil
        var hideDeadTorrents: Bool? = nil
        var hdrOnly: Bool? = nil
        var excludeAV1: Bool? = nil
        var excludeKeywords: String? = nil
        var includeKeywords: String? = nil
        var keywordsAreRegex: Bool? = nil
        var maxResolution: Int? = nil          // 0 = no cap, else 720 / 1080 / 4000 (4K; legacy web docs may carry 2160, healed in fold via gatedMaxResolution)
        var maxFileSizeGB: Double? = nil       // 0 = no cap
        var titleMatchThreshold: Int? = nil    // 0 = off, else 50 / 70 / 90 percent (#172)
        var minResolution: Int? = nil          // 0 = no floor, else 720 / 1080 / 2160 (#117)
        var hideUnknownResolution: Bool? = nil // drop sources with no recognizable resolution (#117)
        var preferredAudioOnly: Bool? = nil    // drop clearly-foreign-audio releases, best effort (#117)
        // Smart Source Selection (Lane A). Optional so older rosters decode; nil means "leave the flat
        // vortx.streaming.* keys as they are". Mirrored to those keys in applyPlayback and re-read by
        // SourcePreferences.reload() on every profile switch, exactly like the filters above, so a Kids
        // profile keeps its own parent-set Avoid words + Avoid behavior instead of inheriting an adult's.
        var preferKeywords: String? = nil      // Prefer (boost) words
        var avoidBehavior: String? = nil       // "hide" (drop) or "rank" (demote-but-visible)
        var autoPickBest: Bool? = nil          // play the top-ranked source straight away
    }

    var hasPin: Bool { !(pin ?? "").isEmpty }

    /// Salted hash for a PIN, stored instead of the raw digits so a PIN can be
    /// changed but never read back. The salt is the profile id, which is stable
    /// across devices, so hashed PINs survive roster sync.
    ///
    /// NOTE: this is a parental gate, NOT a security boundary. The salt (the profile id) travels in
    /// the synced roster payload, so it is not secret; the hash only stops trivial plaintext
    /// readback, not an attacker who can read the roster. Do not rely on it to protect anything
    /// sensitive. The legacy plaintext path in pinMatches is migration-only.
    static func pinHash(_ raw: String, profileID: UUID) -> String {
        let digest = SHA256.hash(data: Data("\(profileID.uuidString):\(raw)".utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the input unlocks this profile. Accepts hashed entries and the
    /// legacy plaintext ones from rosters saved before hashing existed.
    func pinMatches(_ input: String) -> Bool {
        guard let stored = pin, !stored.isEmpty else { return true }
        if stored.hasPrefix("sha256:") { return stored == Self.pinHash(input, profileID: id) }
        return stored == input
    }

    /// The one and only owner-profile id. The account owner is a singleton, so it carries a FIXED id on
    /// every device and install. Minting it with a fresh random `UUID()` per install was the root of the
    /// duplicate-"Main" bug: the owner ids never matched across installs, so the cross-device UNION merge
    /// kept all of them (one real owner plus a leftover "Main" clone per install). A fixed id makes the
    /// owner dedupe by id, so no duplicate can form. (A roster only ever belongs to one account, so a
    /// fixed shared id is safe here; per-account uniqueness is not required.)
    static let ownerID = UUID(uuidString: "00000000-0000-0000-0000-00000000A11C")!
    /// Canonical form of a profile id that arrived as a STRING from a sync doc (#145 M6). Mirrors Android
    /// `UserProfile.normalizeId`, which is the case this must agree with byte-for-byte on the wire.
    ///
    /// Every id this app MINTS is a `UUID`, and Foundation's `uuidString` is always UPPERCASE, so the whole
    /// tombstone system is uppercase-keyed: `tombstone(_:)` stores `id.uuidString` and `pruneTombstonedProfiles`
    /// matches on `id.uuidString`. Ids read back OUT of a doc are plain strings and carry whatever case their
    /// author used. An unnormalized lowercase id is therefore inert rather than harmless: it never equals the
    /// owner id (so the defensive owner filter misses it), and it never matches a live profile's uuidString
    /// (so the tombstone never prunes and the profile stays resurrected). Normalizing on the way in is what
    /// keeps a foreign-cased id from forking into a second, non-matching tombstone.
    static func normalizeID(_ raw: String) -> String { raw.uppercased() }
    /// Whether this profile's history is the account library itself (the owner, and any profile on
    /// its own account) or a private synced overlay (every other shared profile).
    var usesEngineHistory: Bool { isOwner || usesOwnAccount }

    /// Tolerant decoding so rosters saved by older builds (without the newer keys) still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Profile"
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? "🍿"
        accentID = try c.decodeIfPresent(String.self, forKey: .accentID) ?? "ember"
        oled = try c.decodeIfPresent(Bool.self, forKey: .oled) ?? false
        textScale = try c.decodeIfPresent(Double.self, forKey: .textScale) ?? 1.0
        pin = try c.decodeIfPresent(String.self, forKey: .pin)
        usesOwnAccount = try c.decodeIfPresent(Bool.self, forKey: .usesOwnAccount) ?? false
        email = try c.decodeIfPresent(String.self, forKey: .email)
        isOwner = try c.decodeIfPresent(Bool.self, forKey: .isOwner) ?? false
        familyEdit = try c.decodeIfPresent(Bool.self, forKey: .familyEdit) ?? false
        playback = try c.decodeIfPresent(PlaybackPrefs.self, forKey: .playback)
        discovery = try c.decodeIfPresent(ProfileDiscoveryPreferences.self, forKey: .discovery)
        disabledAddons = try c.decodeIfPresent([String].self, forKey: .disabledAddons)
        addonPreferences = try c.decodeIfPresent(ProfileAddonPreferences.self, forKey: .addonPreferences)
        isKids = try c.decodeIfPresent(Bool.self, forKey: .isKids) ?? false
    }

    init(id: UUID = UUID(), name: String, avatar: String, accentID: String = "ember",
         oled: Bool = false, textScale: Double = 1.0, pin: String? = nil, usesOwnAccount: Bool = false,
         email: String? = nil, isOwner: Bool = false, familyEdit: Bool = false, playback: PlaybackPrefs? = nil,
         discovery: ProfileDiscoveryPreferences? = nil, disabledAddons: [String]? = nil, isKids: Bool = false,
         addonPreferences: ProfileAddonPreferences? = ProfileAddonPreferences()) {
        self.id = id; self.name = name; self.avatar = avatar; self.accentID = accentID
        self.oled = oled; self.textScale = textScale; self.pin = pin; self.usesOwnAccount = usesOwnAccount
        self.email = email; self.isOwner = isOwner; self.familyEdit = familyEdit; self.playback = playback
        self.discovery = discovery
        self.disabledAddons = disabledAddons
        self.addonPreferences = addonPreferences
        self.isKids = isKids
    }
}

/// Process-local selection facts for synchronous worker reads. This is not a playback, credential or
/// navigation authority. A nil read means startup or a synchronous Published mutation is in progress.
enum ProfileSelectionRead {
    struct Snapshot: Equatable, Sendable {
        struct Profile: Equatable, Sendable {
            let id: UUID
            let isOwner: Bool
            let usesOwnAccount: Bool
            // The stored profile projection, never the unacknowledged flat Picker choice.
            let continueWatchingSource: String?
            let continueWatchingWindow: String?
            var usesEngineHistory: Bool { isOwner || usesOwnAccount }
        }
        let activeID: UUID?
        let activeProfile: Profile?
        var activeUsesEngineHistory: Bool { activeProfile?.usesEngineHistory ?? true }
    }

    private struct State: Sendable {
        var initialized = false
        var mutationDepth = 0
        var value: Snapshot?
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func snapshot() -> Snapshot? {
        state.withLock { value in
            guard value.initialized, value.mutationDepth == 0 else { return nil }
            return value.value
        }
    }

    // Only the synchronous ProfileStore owner writes this mirror. No external callbacks, defaults,
    // Keychain, bridge access or actor crossing occurs under this lock. Only the main-actor owner
    // may publish; worker readers receive the checked immutable scalar snapshot above.
    @MainActor
    fileprivate static func beginMutation() { state.withLock { $0.mutationDepth += 1 } }
    @MainActor
    fileprivate static func endMutation(_ snapshot: Snapshot) {
        state.withLock { value in
            precondition(value.mutationDepth > 0)
            value.value = snapshot
            value.mutationDepth -= 1
        }
    }
    @MainActor
    fileprivate static func publishInitial(_ snapshot: Snapshot) {
        state.withLock { value in
            precondition(!value.initialized && value.mutationDepth == 0)
            value.value = snapshot
            value.initialized = true
        }
    }
}

/// The profile roster and the active selection. The roster persists as JSON in UserDefaults; each
/// own-account profile keeps its Stremio authKey in its own Keychain slot, and the pre-profiles
/// primary slot keeps serving every shared profile. The mutable roster, presentation and synchronous
/// saved-default projections share one main-actor owner; worker helpers below expose values only.
@MainActor
final class ProfileStore: ObservableObject {
    /// Dashboard owner-library adds can arrive while another profile/account is visible. Keep their
    /// intent bound to the receiving profile plus the exact credential fingerprint; replay only after
    /// that same engine account is resident, never through the currently selected overlay.
    private struct PendingAccountLibraryAdd: Codable, Equatable {
        let profileID: UUID
        let keychainAccount: String
        /// nil means the dashboard intent arrived while this profile was signed out. It remains
        /// bound to the profile/account slot and gains a fingerprint only after that exact slot
        /// has a proven engine binding; it must never borrow the active profile's token.
        let credentialFingerprint: String?
        let metaID: String
        let type: String
    }
    private static let pendingAccountLibraryAddsKey = "stremiox.profiles.pendingAccountLibraryAdds"
    private var applyingProfileEdits = false
    private var pendingAccountLibraryReplayIDs: Set<String> = []
    static let shared = ProfileStore()

    // BEGIN legacy-watch lifecycle projection (also extracted by the focused regression).
    // Every assignment blocks transient capture, including a nonmaterial outer setter whose
    // synchronous Published subscriber changes the selection. Only identity/eligibility retires.
    // Keep each setter's entry comparison across nested publication; do not recompute in didSet.
    private var legacyRosterMutationRetirements: [Bool] = []
    private var legacySelectionMutationRetirements: [Bool] = []
    @Published private(set) var profiles: [UserProfile] = [] {
        willSet {
            beginManualPickerPublication(profiles: newValue, activeID: activeID)
            ProfileSelectionRead.beginMutation()
            let retiresSession = Self.legacyWatchBinding(in: profiles, activeID: activeID)
                != Self.legacyWatchBinding(in: newValue, activeID: activeID)
            legacyRosterMutationRetirements.append(retiresSession)
            LegacyWatchOwnership.beginProfileMutation(retire: retiresSession)
        }
        didSet {
            endManualPickerPublication()
            let retiresSession = legacyRosterMutationRetirements.removeLast()
            if retiresSession { retireLegacyHistoryNotices() }
            ProfileSelectionRead.endMutation(selectionReadSnapshot())
            LegacyWatchOwnership.endProfileMutation()
        }
    }
    @Published private(set) var activeID: UUID? {
        willSet {
            beginManualPickerPublication(profiles: profiles, activeID: newValue)
            ProfileSelectionRead.beginMutation()
            let retiresSession = activeID != newValue
            legacySelectionMutationRetirements.append(retiresSession)
            LegacyWatchOwnership.beginProfileMutation(retire: retiresSession)
        }
        didSet {
            endManualPickerPublication()
            let retiresSession = legacySelectionMutationRetirements.removeLast()
            if retiresSession { retireLegacyHistoryNotices() }
            ProfileSelectionRead.endMutation(selectionReadSnapshot())
            LegacyWatchOwnership.endProfileMutation()
        }
    }
    private func selectionReadSnapshot() -> ProfileSelectionRead.Snapshot {
        // Read actual stored fields after assignment, not willSet's proposed value: a synchronous
        // Published subscriber may have nested a roster or selection mutation during publication.
        .init(activeID: activeID, activeProfile: profiles.first(where: { $0.id == activeID }).map {
            .init(id: $0.id, isOwner: $0.isOwner, usesOwnAccount: $0.usesOwnAccount,
                  continueWatchingSource: $0.discovery?.continueWatchingSource,
                  continueWatchingWindow: $0.discovery?.continueWatchingWindow)
        })
    }
    private static func legacyWatchBinding(in roster: [UserProfile], activeID: UUID?) -> LegacyWatchOwnership.ProfileBinding? {
        roster.first(where: { $0.id == activeID }).map {
            .init(id: $0.id, isOwner: $0.isOwner, usesOwnAccount: $0.usesOwnAccount)
        }
    }
    // END legacy-watch lifecycle projection.
    @Published private(set) var nativeProfileError: String?
    private typealias LegacyNoticeOwner = LegacyWatchOwnership.NoticeOwner<CredentialScopeRegistry.Capture>
    @Published private var legacyHistoryNoticeState = LegacyProfileRecoveryPolicy.Notices<LegacyNoticeOwner>()
    var legacyHistoryRecoveryNotice: String? {
        // Rendering uses process-local authority only; certification stays at capture and
        // asynchronous publication/transport boundaries, never in a computed view getter.
        legacyHistoryNoticeState.visible(matching: { expected in
            guard let binding = Self.legacyWatchBinding(in: profiles, activeID: activeID) else { return false }
            return expected.matchesPresentation(owner: CredentialScopeRegistry.shared.capture(),
                session: LegacyWatchOwnership.session(), profile: binding)
        })
    }
    func retireLegacyHistoryNotices() {
        legacyHistoryNoticeState = .init()
    }
    private func currentLegacyNoticeOwner() -> LegacyNoticeOwner? {
        guard let profile = active,
              let binding = Self.legacyWatchBinding(in: profiles, activeID: profile.id) else { return nil }
        let slot = keychainAccount(for: profile)
        guard case .value(let token) = Keychain.confirmedString(slot), !token.isEmpty else { return nil }
        return .init(owner: CredentialScopeRegistry.shared.capture(), session: LegacyWatchOwnership.session(),
                     profile: binding, slot: slot, token: token)
    }
    private var nativeProjectionTarget: PlaybackMutationTarget?
    private var nativePublishedPlayback: UserProfile.PlaybackPrefs?
    private var nativePublishedDiscovery: ProfileDiscoveryPreferences?
    private struct NativeSwitchPreferenceCapture {
        let id: UUID
        let target: PlaybackMutationTarget
        var playback: UserProfile.PlaybackPrefs
        var discovery: ProfileDiscoveryPreferences
    }
    private var nativeSwitchPreferenceCapture: NativeSwitchPreferenceCapture?
    private struct NativePlaybackProjectionSource: Equatable {
        let playback: UserProfile.PlaybackPrefs?
        let addonPreferences: ProfileAddonPreferences?
    }
    private struct NativeDiscoveryProjectionSource: Equatable {
        let discovery: ProfileDiscoveryPreferences?
    }
    private var nativePublishedPlaybackSource: NativePlaybackProjectionSource?
    private var nativePublishedDiscoverySource: NativeDiscoveryProjectionSource?
    private struct NativeThemeProjection: Equatable {
        let accentID: String
        let oled: Bool
        let textScale: Double
    }
    private var nativePublishedTheme: NativeThemeProjection?
    private func currentNativeThemeProjection() -> NativeThemeProjection {
        let theme = ThemeManager.shared
        return .init(accentID: theme.accentID, oled: theme.oled, textScale: theme.textScale)
    }
    private let continueWatchingLegacyAccount = CredentialScopeRegistry.shared.capture()
    private struct ContinueWatchingMigrationWitness {
        let id = UUID() // Reinstalling equal profile/target/session values is a new witness.
        let profileID: UUID
        let target: PlaybackMutationTarget
        let session: TraktSessionID
    }
    private var continueWatchingMigration: ContinueWatchingMigrationWitness?
    // A retired task may finish after a successor starts; cleanup owns only its attempt.
    private var continueWatchingMigrationAttempt: UUID?
    nonisolated static var nativePlaybackProjectionKeys: Set<String> {
        [TrackPreferences.Key.audio, TrackPreferences.Key.subtitle, TrackPreferences.Key.forced,
         SubtitleStyle.Key.font, SubtitleStyle.Key.size, SubtitleStyle.Key.color, SubtitleStyle.Key.background,
         SubtitleStyle.Key.sizeScale, SubtitleStyle.Key.brightness, SourcePreferences.orderKey,
         SourcePreferences.addonOrderKey, SourcePreferences.excludeKey, SourcePreferences.includeKey,
         SourcePreferences.safetyKey, SourcePreferences.hideDeadKey, SourcePreferences.instantOnlyKey,
         SourcePreferences.maxResolutionKey, SourcePreferences.minResolutionKey, SourcePreferences.hideUnknownResKey,
         SourcePreferences.preferredAudioKey, SourcePreferences.maxFileSizeKey, SourcePreferences.titleMatchThresholdKey,
         SourcePreferences.hdrOnlyKey,
         SourcePreferences.excludeAV1Key, SourcePreferences.regexKey, SourcePreferences.preferKey,
         SourcePreferences.avoidBehaviorKey, SourcePreferences.autoPickBestKey]
    }
    nonisolated static let nativeThemeProjectionKeys: Set<String> = ["stremiox.theme.accent", "stremiox.theme.oled", "stremiox.theme.textScale"]
    func nativePreferenceProjectionMatches(_ target: PlaybackMutationTarget) -> Bool {
        nativeProjectionTarget == target && target.stillOwnsCurrentContext(core: .shared)
    }
    private func nativePlaybackProjectionRepresents(_ profile: UserProfile) -> Bool {
        nativePublishedPlaybackSource == .init(playback: profile.playback, addonPreferences: profile.addonPreferences)
    }
    private func nativeDiscoveryProjectionRepresents(_ profile: UserProfile) -> Bool {
        nativePublishedDiscoverySource == .init(discovery: profile.discovery)
    }
    /// A projection dirty stamp may acknowledge only a value already represented by the durable
    /// native profile. Unknown/queued/failed writes remain dirty instead of becoming global fields.
    func nativePreferenceIsAcknowledged(_ key: String) -> Bool {
        guard let active, let target = nativeProjectionTarget,
              target.stillOwnsCurrentContext(core: .shared) else { return false }
        // Stored optional/inherited fields are not byte-identical to the effective flat values.
        // A baseline exists only after that exact native binding published its projection.
        if Self.nativePlaybackProjectionKeys.contains(key) {
            return nativePlaybackProjectionRepresents(active) && nativePublishedPlayback == currentPlaybackPrefs()
        }
        if ProfileDiscoveryPreferencesStore.activeProjectionKeys.contains(key) {
            return Self.nativeDiscoveryProjectionIsRepresented(key, by: active.discovery)
                && nativeDiscoveryProjectionRepresents(active) && nativePublishedDiscovery == currentDiscoveryPrefs()
        }
        if Self.nativeThemeProjectionKeys.contains(key) {
            return nativePublishedTheme == .init(accentID: active.accentID, oled: active.oled, textScale: active.textScale)
                && nativePublishedTheme == currentNativeThemeProjection()
        }
        return false
    }
    private static func nativeDiscoveryProjectionIsRepresented(_ key: String, by p: ProfileDiscoveryPreferences?) -> Bool {
        typealias Key = ProfileDiscoveryPreferencesStore.Key
        switch key {
        case Key.hiddenCatalogs: return p?.hiddenCatalogs != nil
        case Key.catalogOrder: return p?.catalogOrder != nil
        case Key.hiddenHubCategories: return p?.hiddenHubCategories != nil
        case Key.regionOverride: return p?.regionOverrideCaptured == true || p?.regionOverride != nil
        case Key.filters: return p?.filtersCaptured == true || p?.filtersData != nil
        case Key.selectedProviders: return p?.selectedProviders != nil
        case Key.providerOrder: return p?.providerOrder != nil
        case Key.hideLiveTab: return p?.tabVisibilityCaptured == true || p?.hideLiveTab != nil
        case Key.hideDiscoverTab: return p?.tabVisibilityCaptured == true || p?.hideDiscoverTab != nil
        case Key.hideLibraryTab: return p?.tabVisibilityCaptured == true || p?.hideLibraryTab != nil
        case Key.hideSearchTab: return p?.tabVisibilityCaptured == true || p?.hideSearchTab != nil
        case Key.showCollectionsHome: return p?.showCollectionsHome != nil
        case Key.showCollectionsDiscover: return p?.showCollectionsDiscover != nil
        case Key.continueWatchingSource: return p?.continueWatchingSource != nil
        case Key.continueWatchingWindow: return p?.continueWatchingWindow != nil
        default: return false
        }
    }
    /// Retry only a local change against an already-published, still-current projection. Never
    /// attribute pre-mount defaults or another account/profile's flat preferences to this owner.
    @MainActor
    @discardableResult
    func retryNativePreferenceProjection(keys: Set<String>) async -> Bool {
        guard let original = active, let target = nativeProjectionTarget,
              CoreBridge.shared.nativePlaybackTargetIsCurrent(target) else { return false }
        let playback = currentPlaybackPrefs(), discovery = currentDiscoveryPrefs(), theme = currentNativeThemeProjection()
        let retryPlayback = !keys.isDisjoint(with: Self.nativePlaybackProjectionKeys)
            && nativePublishedPlayback != nil && nativePublishedPlayback != playback
        let retryDiscovery = !keys.isDisjoint(with: ProfileDiscoveryPreferencesStore.activeProjectionKeys)
            && nativePublishedDiscovery != nil && nativePublishedDiscovery != discovery
        let retryTheme = !keys.isDisjoint(with: Self.nativeThemeProjectionKeys)
            && nativePublishedTheme != nil && nativePublishedTheme != theme
        guard retryPlayback || retryDiscovery || retryTheme else { return true }
        var candidate = retryPlayback ? profileCapturingPlayback(original) : original
        if retryDiscovery {
            candidate.discovery = discovery
            if let witness = continueWatchingMigration, witness.profileID == original.id,
               witness.target == target, TraktAuth.storedSessionID == witness.session {
                candidate.discovery?.continueWatchingSource = "trakt"
            }
        }
        if retryTheme { candidate.accentID = theme.accentID; candidate.oled = theme.oled; candidate.textScale = theme.textScale }
        if candidate != original, !(await saveNative(candidate, creating: false, target: target)) { return false }
        guard nativeProjectionTarget == target, target.stillOwnsCurrentContext(core: .shared),
              let accepted = active, accepted.id == original.id else { return false }
        // The normal publication may preserve inherited fields while this captured write is in
        // flight. Advance only the exact group durably accepted; a newer edit keeps its old base.
        if retryPlayback, accepted.playback == candidate.playback, accepted.addonPreferences == candidate.addonPreferences,
           currentPlaybackPrefs() == playback {
            nativePublishedPlayback = playback
            nativePublishedPlaybackSource = .init(playback: accepted.playback, addonPreferences: accepted.addonPreferences)
        }
        if retryDiscovery, accepted.discovery == candidate.discovery, currentDiscoveryPrefs() == discovery {
            nativePublishedDiscovery = discovery
            nativePublishedDiscoverySource = .init(discovery: accepted.discovery)
        }
        if retryTheme, accepted.accentID == candidate.accentID, accepted.oled == candidate.oled,
           accepted.textScale == candidate.textScale, currentNativeThemeProjection() == theme { nativePublishedTheme = theme }
        return true
    }
    /// Called only after the native transaction's checkpoint acknowledgement. The old global
    /// roster is replaced as a presentation mirror, never unioned into native account authority.
    func applyNativeProfiles(_ incoming: [UserProfile], activeID selected: UUID, projectionTarget: PlaybackMutationTarget? = nil) {
        guard incoming.contains(where: { $0.id == selected }) else { return }
        let target = projectionTarget ?? CoreBridge.shared.captureNativePlaybackTarget()
        let sameInstallation = nativeProjectionTarget == target && activeID == selected
        let quarantineFailed = !sameInstallation && !VortXSyncManager.nativePreferenceProjectionWillMount()
        if !sameInstallation { ContinueWatchingPreferences.retireSelection() }
        // A same-session sync publication may run before a queued UI preference save. Preserve
        // its captured flat values until that transaction acknowledges; real switches still reset.
        let incomingActive = incoming.first { $0.id == selected }
        // Capture BEFORE resetting the active projection. An outgoing viewer's global toggle is
        // never evidence for the incoming profile. The native target is the acknowledged account
        // installation, not an inferred owner/default credential slot.
        if let witness = continueWatchingMigration,
           witness.profileID != selected || witness.target != target || TraktAuth.storedSessionID != witness.session {
            continueWatchingMigration = nil; continueWatchingMigrationAttempt = nil
        }
        if continueWatchingMigration == nil,
           CredentialScopeRegistry.shared.isMigrationEligible(continueWatchingLegacyAccount),
           CredentialScopeRegistry.shared.isCurrent(continueWatchingLegacyAccount),
           nativeProjectionTarget == nil || nativeProjectionTarget == target,
           activeID == selected, let previous = active, previous.usesEngineHistory,
           incomingActive?.usesEngineHistory == true,
           previous.discovery?.continueWatchingSource == nil,
           incomingActive?.discovery?.continueWatchingSource == nil,
           UserDefaults.standard.object(forKey: ContinueWatchingPreferences.sourceKey) == nil,
           UserDefaults.standard.bool(forKey: ExternalSyncToggle.traktContinueWatching),
           target.stillOwnsCurrentContext(core: .shared),
           let session = TraktAuth.storedSessionID {
            continueWatchingMigration = .init(profileID: selected, target: target, session: session)
        }
        if let witness = continueWatchingMigration,
           witness.profileID == selected, witness.target == target,
           witness.target.stillOwnsCurrentContext(core: .shared), TraktAuth.storedSessionID == witness.session,
           incomingActive?.discovery?.continueWatchingSource == "trakt" {
            // This incoming projection is checkpoint-acknowledged. Admit just the qualified
            // migration fields before dirty-value comparison; never replace another queued edit.
            ProfileDiscoveryPreferencesStore.applyContinueWatching(incomingActive?.discovery, resetUnset: true)
        }
        // Every sync merge republishes the acknowledged roster, mostly unchanged. Re-projecting an identical roster to
        // the same installation rewrote the 95 KB roster and every profile preference default and republished this
        // store, so every screen redrew once or twice per sync (Apple TV log, 2026-10-16). A pending migration
        // witness still takes the full path so its retry runs.
        if sameInstallation, nativeProfileError == nil, continueWatchingMigration == nil, incoming == profiles { return }
        let flatPlayback = currentPlaybackPrefs(), flatDiscovery = currentDiscoveryPrefs(), flatTheme = currentNativeThemeProjection()
        // A settings edit made while a switch's outgoing save awaits ACK cannot capture a new
        // native target yet. Preserve even a revert to the old published value until that save
        // resumes and admits the newer edit; never extend this fence across installations.
        let switchCapture = sameInstallation && nativeSwitchPreferenceCapture?.target == target ? nativeSwitchPreferenceCapture : nil
        let pendingPlayback = quarantineFailed || (sameInstallation && nativePublishedPlayback != flatPlayback && incomingActive?.playback != flatPlayback)
            || (switchCapture.map { $0.playback != flatPlayback } ?? false)
        let pendingDiscovery = quarantineFailed || (sameInstallation && nativePublishedDiscovery != flatDiscovery && incomingActive?.discovery != flatDiscovery)
            || (switchCapture.map { $0.discovery != flatDiscovery } ?? false)
        let pendingTheme = quarantineFailed || (sameInstallation && nativePublishedTheme != flatTheme
            && (incomingActive?.accentID != flatTheme.accentID || incomingActive?.oled != flatTheme.oled || incomingActive?.textScale != flatTheme.textScale)
        )
        profiles = incoming; activeID = selected; nativeProfileError = nil
        nativeProjectionTarget = quarantineFailed ? nil : target
        persist(touch: false)
        if let active {
            VortXSyncManager.suppressHousekeeping {
                if !pendingTheme { self.applyTheme(active) }
                if !pendingPlayback { self.applyPlayback(active, resetUnset: true) }
                if !pendingDiscovery { self.applyDiscovery(active, resetUnset: true) }
                SourcePreferences.shared.reload(); SourcePinStore.shared.reload()
                if !pendingPlayback {
                    self.nativePublishedPlayback = self.currentPlaybackPrefs()
                    self.nativePublishedPlaybackSource = .init(playback: active.playback, addonPreferences: active.addonPreferences)
                    // A peer publication is authoritative, not a newly authored flat edit.
                    if self.nativeSwitchPreferenceCapture?.id == switchCapture?.id {
                        self.nativeSwitchPreferenceCapture?.playback = self.currentPlaybackPrefs()
                    }
                }
                if !pendingDiscovery {
                    self.nativePublishedDiscovery = self.currentDiscoveryPrefs()
                    self.nativePublishedDiscoverySource = .init(discovery: active.discovery)
                    if self.nativeSwitchPreferenceCapture?.id == switchCapture?.id {
                        self.nativeSwitchPreferenceCapture?.discovery = self.currentDiscoveryPrefs()
                    }
                }
                if !pendingTheme { self.nativePublishedTheme = self.currentNativeThemeProjection() }
            }
            if !quarantineFailed { migrateContinueWatchingIfQualified(active) }
        }
    }
    private func migrateContinueWatchingIfQualified(_ profile: UserProfile) {
        guard let witness = continueWatchingMigration else { return }
        guard profile.discovery?.continueWatchingSource == nil else {
            continueWatchingMigration = nil; return
        }
        guard continueWatchingMigrationAttempt == nil, profile.id == witness.profileID,
              profile.usesEngineHistory, CoreBridge.shared.nativePlaybackTargetIsCurrent(witness.target),
              TraktAuth.storedSessionID == witness.session else { return }
        let attempt = UUID()
        continueWatchingMigrationAttempt = attempt
        var migrated = profile
        var discovery = profile.discovery ?? ProfileDiscoveryPreferences()
        discovery.continueWatchingSource = ContinueWatchingService.trakt.rawValue
        discovery.continueWatchingWindow = discovery.continueWatchingWindow ?? ContinueWatchingWindow.twenty.rawValue
        migrated.discovery = discovery
        Task { @MainActor in
            defer {
                if self.continueWatchingMigrationAttempt == attempt {
                    self.continueWatchingMigrationAttempt = nil
                }
            }
            guard self.continueWatchingMigrationAttempt == attempt,
                  let currentWitness = self.continueWatchingMigration,
                  currentWitness.id == witness.id,
                  currentWitness.profileID == witness.profileID,
                  currentWitness.target == witness.target,
                  currentWitness.session == witness.session,
                  self.activeID == witness.profileID,
                  CoreBridge.shared.nativePlaybackTargetIsCurrent(witness.target),
                  TraktAuth.storedSessionID == witness.session else { return }
            // Publication comes only from saveNative's existing checkpoint-acknowledged projection.
            // On failure retain this exact witness for a later same-installation retry.
            _ = await self.saveNative(migrated, creating: false, target: witness.target)
        }
    }
    @MainActor
    private func prepareNativeAction(_ admission: CoreBridge.NativeProfileActionAdmission,
                                     operation: String,
                                     perform: @MainActor (PlaybackMutationTarget) async -> Bool) async -> Bool {
        guard let target = await CoreBridge.shared.prepareNativeProfileActionTarget(admission) else {
            CoreBridge.shared.reportNativeProfileFailure(operation)
            nativeProfileError = CoreBridge.shared.nativeProfileRecoveryMessage
            return false
        }
        return await perform(target)
    }
    @MainActor
    func saveNative(_ profile: UserProfile, creating: Bool, admission: CoreBridge.NativeProfileActionAdmission,
                    preferenceBaseline: UserProfile? = nil) async -> Bool {
        await prepareNativeAction(admission, operation: "save") {
            await self.saveNative(profile, creating: creating, target: $0, preferenceBaseline: preferenceBaseline)
        }
    }
    @MainActor
    func removeNative(_ profile: UserProfile, admission: CoreBridge.NativeProfileActionAdmission) async -> Bool {
        await prepareNativeAction(admission, operation: "remove") { await self.removeNative(profile, target: $0) }
    }
    /// Only the picker can confirm an already mounted viewer. Editors and real switches still
    /// take the full outgoing preference journal and authenticated native switch path.
    @MainActor
    func canConfirmActiveProfile(_ profile: UserProfile, target: PlaybackMutationTarget) -> Bool {
        guard activeID == profile.id, active == profile, nativeProfileError == nil,
              nativeSwitchPreferenceCapture == nil, continueWatchingMigration == nil,
              continueWatchingMigrationAttempt == nil,
              nativePlaybackProjectionRepresents(profile), nativeDiscoveryProjectionRepresents(profile),
              nativePublishedPlayback == currentPlaybackPrefs(),
              nativePublishedDiscovery == currentDiscoveryPrefs(),
              nativePublishedTheme == currentNativeThemeProjection() else { return false }
        return nativePreferenceProjectionMatches(target)
    }

    @MainActor
    func selectNative(_ profile: UserProfile, admission: CoreBridge.NativeProfileActionAdmission, finishPicker: Bool = true) async -> Bool {
        await prepareNativeAction(admission, operation: "open") { await self.selectNative(profile, target: $0, finishPicker: finishPicker) }
    }
    @MainActor
    func saveNative(_ profile: UserProfile, creating: Bool, target: PlaybackMutationTarget? = nil,
                    preferenceIntents suppliedIntents: [NativePreferenceIntentStore.Intent]? = nil,
                    preferenceBaseline: UserProfile? = nil) async -> Bool {
        let captured = target ?? CoreBridge.shared.captureNativePlaybackTarget()
        do {
            let intents = try suppliedIntents ?? (creating ? [] : VortXSyncManager.shared.prepareNativePreferenceIntents(profile, target: captured, baseline: preferenceBaseline))
            let submitted = try creating ? profile : VortXSyncManager.shared.normalizedNativePreferenceSubmission(profile, intents: intents, target: captured)
            try await CoreBridge.shared.saveNativeProfile(submitted, creating: creating, target: captured,
                preferenceAdmission: creating ? nil : try VortXSyncManager.shared.nativePreferenceAdmission(intents, profile: submitted, target: captured))
            try VortXSyncManager.shared.finishNativePreferenceIntents(intents, target: captured)
            nativeProfileError = nil; return true
        }
        catch {
            CoreBridge.shared.reportNativeProfileFailure("save", error: error)
            nativeProfileError = "Couldn't save this profile. Your changes are still here. Tap Try again."
            return false
        }
    }
    @MainActor
    func removeNative(_ profile: UserProfile, target: PlaybackMutationTarget? = nil) async -> Bool {
        VortxNativeOwnAccountProducer.invalidate(slot: keychainAccount(for: profile))
        let captured = target ?? CoreBridge.shared.captureNativePlaybackTarget()
        let badgeKey = Self.sourceBadgeOwnerPrefix + profile.id.uuidString
        do {
            try await CoreBridge.shared.deleteNativeProfile(profile.id, target: captured)
            // The deletion is acknowledged: the playback memory this device kept for the profile goes with it.
            DevicePlaybackMemory.purge(profileID: profile.id)
            if case .native(let binding?) = captured {
                HomeCatalogueStore.shared.purge(account: binding.credential.namespace, profileID: profile.id)
                DownloadSubtitleFile.removeProfile(profile.id, namespace: binding.credential.namespace,
                                                   in: DownloadSubtitleFile.applicationSupport)
            }
            SourceBadgeChoice.store(nil, profile: badgeKey)
            UserDefaults.standard.removeObject(forKey: SourceFocus.keyPrefix + badgeKey)
            UserDefaults.standard.removeObject(forKey: SubtitleStyle.Local.prefix + badgeKey)
            LocalThemeFile.remove(viewerKey: badgeKey)
            SimpleViewVisit.remove(viewerKey: badgeKey)
            PlayerShortcutVisit.remove(viewerKey: badgeKey)
            SeriesMixBook.purge(viewer: badgeKey)
            nativeProfileError = nil; return true
        }
        catch { CoreBridge.shared.reportNativeProfileFailure("remove", error: error); nativeProfileError = "Couldn't remove this profile. Tap again to retry."; return false }
    }
    @MainActor
    func selectNative(_ profile: UserProfile, target: PlaybackMutationTarget? = nil, finishPicker: Bool = true) async -> Bool {
        let captured = target ?? CoreBridge.shared.captureNativePlaybackTarget()
        guard nativeSwitchPreferenceCapture == nil else {
            nativeProfileError = "Couldn't open this profile. Tap again to try once more."
            return false
        }
        guard CoreBridge.shared.nativePlaybackTargetIsCurrent(captured) else {
            CoreBridge.shared.reportNativeProfileFailure("open")
            nativeProfileError = CoreBridge.shared.nativeProfileRecoveryMessage
            return false
        }
        do {
            // Flat values belong to this viewer only after its exact native projection mounted.
            // A recoverable quarantine failure still permits opening profiles, but cannot turn
            // the preserved, unattributed defaults into an authenticated outgoing preference edit.
            var completedSaves = 0
            var previousCapture: NativeSwitchPreferenceCapture?
            while nativePreferenceProjectionMatches(captured), let original = active {
                var outgoing = original
                let playback = currentPlaybackPrefs(), discovery = currentDiscoveryPrefs()
                if nativePublishedPlayback != nil,
                   nativePublishedPlayback != playback || (!nativePlaybackProjectionRepresents(original)
                    && (previousCapture.map { $0.playback != playback } ?? false)) {
                    outgoing = profileCapturingPlayback(original)
                }
                if nativePublishedDiscovery != nil,
                   nativePublishedDiscovery != discovery || (!nativeDiscoveryProjectionRepresents(original)
                    && (previousCapture.map { $0.discovery != discovery } ?? false)) {
                    outgoing.discovery = discovery
                    if let witness = continueWatchingMigration, witness.profileID == original.id,
                       witness.target == captured, TraktAuth.storedSessionID == witness.session {
                        outgoing.discovery?.continueWatchingSource = "trakt"
                    }
                }
                // Unchanged effective projections retain their nil/inherited representation.
                // A locally reverted pending edit is still intent and must supersede its journal.
                var groups = Set<NativePreferenceIntentStore.Group>()
                if outgoing.playback != original.playback || outgoing.addonPreferences != original.addonPreferences
                    || VortXSyncManager.shared.nativePreferenceIsLocalRevert(outgoing, group: .playback, target: captured) { groups.insert(.playback) }
                if outgoing.discovery != original.discovery
                    || VortXSyncManager.shared.nativePreferenceIsLocalRevert(outgoing, group: .discovery, target: captured) {
                    groups.insert(.discovery)
                }
                guard !groups.isEmpty else { break }
                let intents = try VortXSyncManager.shared.prepareNativePreferenceIntents(outgoing, target: captured, editedGroups: groups)
                // Bound re-evaluation under continuous editing. The latest edit is journaled
                // before returning a retryable failure, with the outgoing profile still active.
                guard completedSaves < 3 else { throw VortxNativeError.superseded }
                let attempt = NativeSwitchPreferenceCapture(id: UUID(), target: captured, playback: playback, discovery: discovery)
                nativeSwitchPreferenceCapture = attempt
                defer {
                    if nativeSwitchPreferenceCapture?.id == attempt.id { nativeSwitchPreferenceCapture = nil }
                }
                // Finish under the original owner before switching retires that target. This
                // uses the same durable journal, normalization and FIFO group-CAS as Settings.
                guard await saveNative(outgoing, creating: false, target: captured, preferenceIntents: intents) else { return false }
                completedSaves += 1
                if currentPlaybackPrefs() == playback, currentDiscoveryPrefs() == discovery { break }
                previousCapture = nativeSwitchPreferenceCapture?.id == attempt.id ? nativeSwitchPreferenceCapture : attempt
            }
            try await CoreBridge.shared.switchNativeProfile(profile.id, target: captured)
            // An authenticated switch made to edit a profile must not dismiss the picker and
            // its child editor. Ordinary playback/profile selection still completes the picker.
            if finishPicker { pickedThisLaunch = true }
            nativeProfileError = nil; return true
        } catch { CoreBridge.shared.reportNativeProfileFailure("open", error: error); nativeProfileError = "Couldn't open this profile. Tap again to try once more."; return false }
    }
    /// Cold launch only asks when there is a choice. An explicit manual request can also
    /// reopen an empty roster or the current adult; a protected adult must pass its own PIN.
    @Published var pickedThisLaunch = false {
        didSet { if pickedThisLaunch { manualPickerRequest = nil } }
    }
    @MainActor struct PickerPresentation {
        let permitsPresentation: @MainActor @Sendable () -> Bool
        let permitsTools: @MainActor @Sendable () -> Bool
        let pinChallenge: UserProfile?
        let unlockPIN: (@MainActor @Sendable () -> Bool)?
        let dismiss: (@MainActor @Sendable () -> Void)?
    }
    @MainActor private final class ManualPickerRequest {
        let profileID: UUID?
        let pinChallenge: UserProfile?
        let credential: CredentialScopeRegistry.Capture?
        var pinUnlocked: Bool
        var revoked = false
        init(profile: UserProfile?) {
            profileID = profile?.id
            pinChallenge = profile.flatMap { $0.hasPin ? $0 : nil }
            credential = pinChallenge == nil ? nil : CredentialScopeRegistry.shared.capture()
            pinUnlocked = pinChallenge == nil
        }
    }
    private var manualPickerRequest: ManualPickerRequest?
    private var manualPickerPublicationDepth = 0

    /// Revoke before Published subscribers can use the outgoing values, and reject creation
    /// from an intermediate roster. A final stored-value check also covers nested publication.
    private func beginManualPickerPublication(profiles: [UserProfile], activeID: UUID?) {
        manualPickerPublicationDepth += 1
        retireManualPickerForPublication(profiles: profiles, activeID: activeID)
    }

    private func endManualPickerPublication() {
        precondition(manualPickerPublicationDepth > 0)
        retireManualPickerForPublication(profiles: profiles, activeID: activeID)
        manualPickerPublicationDepth -= 1
    }

    private func retireManualPickerForPublication(profiles: [UserProfile], activeID: UUID?) {
        guard let request = manualPickerRequest, !request.revoked else { return }
        if !manualPickerRequestMatches(request, profiles: profiles, activeID: activeID) {
            request.revoked = true
        }
    }

    var canRequestPicker: Bool {
        if profiles.isEmpty { return activeID == nil }
        if profiles.count > 1 { return true }
        guard let profile = profiles.first, profile.id == activeID else { return false }
        return !profile.isKids
    }

    func requestPicker() {
        guard manualPickerPublicationDepth == 0, canRequestPicker else { return }
        // The established multi-profile switcher keeps its existing admission policy.
        manualPickerRequest = profiles.count > 1 ? nil : .init(profile: profiles.first)
        pickedThisLaunch = false
    }

    private func manualPickerRequestMatches(_ request: ManualPickerRequest,
                                            profiles: [UserProfile], activeID: UUID?) -> Bool {
        let permitted: Bool
        if let profileID = request.profileID {
            if profiles.count == 1, activeID == profileID, let profile = profiles.first,
               profile.id == profileID, !profile.isKids {
                if let challenge = request.pinChallenge, let credential = request.credential {
                    permitted = profile.hasPin && profile.pin == challenge.pin
                        && CredentialScopeRegistry.shared.isCurrent(credential)
                } else {
                    permitted = !profile.hasPin
                }
            } else { permitted = false }
        } else {
            permitted = profiles.isEmpty && activeID == nil
        }
        return permitted
    }

    private func manualPickerRequestPermits(_ request: ManualPickerRequest) -> Bool {
        guard !pickedThisLaunch, manualPickerRequest === request, !request.revoked else { return false }
        let permitted = manualPickerRequestMatches(request, profiles: profiles, activeID: activeID)
        // Publication catches profile ABA even without a UI read. Keep the live check for
        // credential retirement and for a root that auto-dismisses without its binding setter.
        if !permitted { request.revoked = true }
        return permitted
    }

    func manualPickerPresentationAdmission() -> @MainActor @Sendable () -> Bool {
        guard !pickedThisLaunch else { return { false } }
        guard let request = manualPickerRequest else {
            return { [weak self] in
                guard let self else { return false }
                return !self.pickedThisLaunch && self.manualPickerRequest == nil
            }
        }
        return { [weak self] in self?.manualPickerRequestPermits(request) == true }
    }

    /// Pending PIN presentation is not Tools authority. Existing grant boundaries always
    /// check this original request and its successful local PIN admission independently.
    func manualPickerToolsAdmission() -> @MainActor @Sendable () -> Bool {
        guard let request = manualPickerRequest else { return manualPickerPresentationAdmission() }
        return { [weak self] in
            self?.manualPickerRequestPermits(request) == true && request.pinUnlocked
        }
    }

    /// The original manual route alone may finish itself. A late Back/Cancel cannot consume
    /// a replacement request; ordinary cold/profile-switch presentation has no new Back.
    func manualPickerDismissal() -> (@MainActor @Sendable () -> Void)? {
        guard !pickedThisLaunch, let request = manualPickerRequest else { return nil }
        return { [weak self] in
            guard let self, self.manualPickerRequest === request else { return }
            self.pickedThisLaunch = true
        }
    }

    /// Capture once at root construction, before delayed appearance. The protected success
    /// callback is handed only to the existing PIN gate; it performs no account/profile mutation.
    func pickerPresentation() -> PickerPresentation {
        let request = manualPickerRequest
        let unlock: (@MainActor @Sendable () -> Bool)?
        if let request, request.pinChallenge != nil {
            unlock = { [weak self] in
                guard let self, self.manualPickerRequestPermits(request), !request.pinUnlocked else { return false }
                request.pinUnlocked = true
                return true
            }
        } else { unlock = nil }
        return .init(permitsPresentation: manualPickerPresentationAdmission(),
                     permitsTools: manualPickerToolsAdmission(),
                     pinChallenge: request?.pinChallenge, unlockPIN: unlock,
                     dismiss: manualPickerDismissal())
    }
    /// The ACTIVE overlay profile's private watch state, keyed by meta id. Drives its Continue
    /// Watching rail, resume, and watched markers. Empty for the owner profile (it uses the
    /// account library directly).
    @Published private(set) var watch: [String: WatchEntry] = [:]

    private static let listKey = "stremiox.profiles"
    private static let activeKey = "stremiox.profiles.active"
    private static let modifiedKey = "stremiox.profiles.modified"
    /// Durable cross-device delete tombstones: profile ids the user has DELETED. The app owns this set
    /// (it lives in doc.vortx.deletedProfiles, the app's namespace) so a deleted profile can never be
    /// resurrected by a peer device's union-merge or a stale pre-delete cloud blob. The owner id is
    /// never tombstoned. See [[vortx-2026-06-25-rootcause-investigation]] section 2.
    private static let deletedKey = "stremiox.profiles.deleted"
    private static func watchCacheKey(_ id: UUID) -> String { "stremiox.profiles.watch." + id.uuidString }
    private static func watchRemovalKey(_ id: UUID) -> String { "stremiox.profiles.watchRemoved." + id.uuidString }
    /// The pre-profiles single-account Keychain slot; shared profiles keep using it.
    nonisolated static let primaryTokenAccount = "stremiox.authKey"

    /// Per-account "already imported the legacy Stremio roster + overlay watch into VortX" flag. Keyed by a
    /// SHA-256 prefix of the Stremio authKey (the same shape as ProfileSync's repair flag) so the raw token
    /// never lands in UserDefaults. Once set, the default path stops reading the Stremio datastore for the
    /// roster + overlay watch: VortX (doc.vortx.*) is authoritative. The import itself is a UNION / last
    /// writer wins fold, so it is idempotent; a re-run (for example after a reinstall clears this flag) can
    /// never lose a profile or a watch record, it only re-confirms what the account already holds.
    private static func stremioImportKey(_ authKey: String) -> String {
        let digest = SHA256.hash(data: Data(authKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "vortx.profiles.stremioImportComplete.\(digest)"
    }
    private static func stremioImportDone(authKey: String) -> Bool {
        UserDefaults.standard.bool(forKey: stremioImportKey(authKey))
    }
    private static func markStremioImportDone(authKey: String) {
        UserDefaults.standard.set(true, forKey: stremioImportKey(authKey))
    }

    /// Flat mirror of the ACTIVE profile's disabled add-on set, rewritten on every profile apply so
    /// the off-main board build (`buildBoardRows`) and the main-actor `streamGroups` can both read it
    /// cheaply without decoding the whole roster. Same pattern as `applyPlayback` flattening playback
    /// prefs and `CatalogPrefsStore` exposing static UserDefaults reads.
    nonisolated static let activeDisabledAddonsKey = "stremiox.profile.disabledAddons"
    /// Add-on transport URLs hidden for the active profile (thread-safe, off-main read). Callers hoist
    /// this once per pass and test `.contains` inside their loop, cheaper than a per-item lookup that
    /// would re-read UserDefaults and rebuild the set on the off-main board path.
    nonisolated static func activeDisabledAddons() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: activeDisabledAddonsKey) ?? [])
    }

    /// Only a custom ranking order is mirrored. Missing means read the current account order, so a
    /// remote Main reorder becomes visible without materializing a child-profile snapshot.
    nonisolated static let activeAddonOrderOverrideKey = "stremiox.profile.addonOrderOverride"
    nonisolated static func activeAddonOrder(accountOrder: [String]) -> [String] {
        // Native descriptors already arrive in the kernel's account order. Never apply the older
        // account mirror (which also folded case-sensitive URL paths) over that authoritative input.
        return UserDefaults.standard.stringArray(forKey: activeAddonOrderOverrideKey) ?? []
    }

    /// Flat mirror of the active profile's Kids flag, same off-main pattern as `activeDisabledAddonsKey`,
    /// so the stream filter (which may run off the main actor) can force the parental content guard on
    /// without decoding the roster.
    nonisolated static let activeKidsKey = "stremiox.profile.isKids"
    nonisolated static func activeIsKids() -> Bool { UserDefaults.standard.bool(forKey: activeKidsKey) }

    private var pushRosterTask: Task<Void, Never>?
    private var pushWatchTask: Task<Void, Never>?
    /// Progress ticks update memory immediately but coalesce the full watch-cache serialization. Continuous
    /// playback writes at most once per minute; a separate trailing task flushes once playback ticks stop.
    private var watchCacheSaveTask: Task<Void, Never>?
    private var watchCacheStopSaveTask: Task<Void, Never>?

    /// Durable delete tombstones (profile id strings). Persisted in UserDefaults, emitted into
    /// doc.vortx.deletedProfiles by VortXSyncManager, and subtracted from every roster union so a
    /// deleted profile cannot reappear. The owner id is never added (the owner always exists).
    private(set) var deletedProfileIDs: Set<String> = []

    private init() {
        defer { ProfileSelectionRead.publishInitial(selectionReadSnapshot()) }
        loadDeletedTombstones()
        load()
        if profiles.isEmpty { migrateFromSingleAccount() }
        hashLegacyPins()
        // Rosters saved before history separation existed have no owner; the migrated first
        // profile is the account's main one.
        if !profiles.contains(where: { $0.isOwner }), !profiles.isEmpty {
            profiles[0].isOwner = true
            persist(touch: false)
        }
        let rosterBeforeNormalize = profiles
        normalizeOwner()
        if activeID == nil || !profiles.contains(where: { $0.id == activeID }) {
            activeID = profiles.first?.id
        }
        // Persist the owner-singleton heal (the duplicate-"Main" drop + stable-id re-key) so it survives
        // relaunch and the next account sync carries a clean roster to the cloud and the dashboard. touch:
        // false so launch never schedules a push (no sync ping-pong); it fires at most once, since after
        // the heal the roster matches on every later launch.
        if profiles != rosterBeforeNormalize { persist(touch: false) }
        // The active profile owns the theme; resync in case the stored values drifted. Seed the
        // add-on-visibility flat key too, so the first board build at launch honors the active
        // profile's set (no CoreBridge call here: the board is built later from the engine event).
        if let active {
            applyTheme(active)
            UserDefaults.standard.set(active.isKids, forKey: Self.activeKidsKey)
        }
        // One-time seed: pre-feature rosters share one flat set of playback preferences, so
        // copying it into every profile preserves today's behavior exactly; from then on each
        // profile diverges as its viewer customizes.
        if profiles.contains(where: { $0.playback == nil }) {
            let seed = currentPlaybackPrefs()
            for index in profiles.indices where profiles[index].playback == nil {
                profiles[index].playback = seed
            }
            persist(touch: false)
        }
        // Seed old playback snapshots before flattening inheritance; otherwise an unseeded Main
        // would overwrite the pre-upgrade flat source-ranking choices with defaults on first launch.
        if let active {
            applyAddonPreferences(active)
            SourcePreferences.shared.reload()
        }
        // Unlike playback's original migration, discovery settings must NOT be copied to every old
        // profile: that would make a new or previously inactive viewer inherit the currently active
        // viewer's curated Home/Discover layout. Preserve the only flat state we can prove belongs to
        // somebody, the active profile, and let every other nil snapshot resolve to clean defaults on
        // its first real switch.
        if let activeIndex = profiles.firstIndex(where: { $0.id == activeID }),
           profiles[activeIndex].discovery == nil {
            profiles[activeIndex].discovery = currentDiscoveryPrefs()
            persist(touch: false)
        }
        loadWatchCache()
    }

    var activeUsesEngineHistory: Bool { active?.usesEngineHistory ?? true }

    var active: UserProfile? { profiles.first { $0.id == activeID } }
    var needsPicker: Bool {
        guard !pickedThisLaunch else { return false }
        if manualPickerRequest != nil { return manualPickerPresentationAdmission()() }
        return profiles.count > 1
    }

    /// The Keychain slot the rest of the app reads the session from right now. StremioAccount and
    /// CoreBridge resolve their token through this, so a profile switch re-points both at once.
    var activeKeychainAccount: String {
        return active.map(keychainAccount(for:)) ?? "vortx.native.streaming.unavailable.no-profile"
    }

    func keychainAccount(for profile: UserProfile) -> String {
        return CoreBridge.shared.nativeCredentialSlot(profileID: profile.id)
            ?? "vortx.native.streaming.unavailable." + profile.id.uuidString
    }
    nonisolated static func legacyKeychainAccount(for profile: UserProfile) -> String {
        // The owner IS the primary account: it always reads the primary slot, no matter what the
        // usesOwnAccount flag says. (A synced roster once arrived with the flag flipped on the
        // owner, which pointed sign-in at an empty per-profile slot and "signed out" every device.)
        if profile.isOwner { return primaryTokenAccount }
        return profile.usesOwnAccount ? primaryTokenAccount + "." + profile.id.uuidString : primaryTokenAccount
    }

    private static func accountFingerprint(_ account: String) -> String? {
        guard let token = Keychain.string(account), !token.isEmpty else { return nil }
        return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func pendingAccountLibraryAdds() -> [PendingAccountLibraryAdd] {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingAccountLibraryAddsKey),
              let values = try? JSONDecoder().decode([PendingAccountLibraryAdd].self, from: data) else { return [] }
        return values
    }

    private func savePendingAccountLibraryAdds(_ values: [PendingAccountLibraryAdd]) {
        if values.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingAccountLibraryAddsKey)
        } else if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: Self.pendingAccountLibraryAddsKey)
        }
    }

    /// Preserve a dashboard add for its intended engine-backed profile. The current profile is
    /// intentionally irrelevant here: a shared/overlay profile must never be used as a fallback.
    private func enqueueAccountLibraryAdd(profile: UserProfile, metaID: String, type: String) {
        guard profile.usesEngineHistory,
              LibraryWatchedMutationPolicy.isCanonicalCatalogID(metaID),
              let safeType = LibraryWatchedMutationPolicy.normalizedCatalogType(type) else { return }
        let entry = PendingAccountLibraryAdd(profileID: profile.id,
                                             keychainAccount: keychainAccount(for: profile),
                                             credentialFingerprint: Self.accountFingerprint(keychainAccount(for: profile)),
                                             metaID: metaID,
                                             type: safeType)
        var entries = pendingAccountLibraryAdds()
        guard !entries.contains(entry) else { return }
        entries.append(entry)
        savePendingAccountLibraryAdds(entries)
    }

    /// Called only after a ctx event has made an engine account resident. Every queue record is
    /// matched against profile, keychain slot, credential fingerprint, and current uid before its
    /// async account mutation begins; failed attempts remain queued for the next valid ctx event.
    func replayPendingAccountLibraryAdds(core: CoreBridge) {
        guard let binding = core.settledActiveAccountBinding() else { return }
        var entries = pendingAccountLibraryAdds()
        var entriesChanged = false
        for index in entries.indices.reversed() {
            let entry = entries[index]
            guard entry.profileID == binding.profileID,
                  entry.keychainAccount == binding.keychainAccount else { continue }
            if entry.credentialFingerprint == nil {
                // A signed-out owner intent is retained and becomes attributable only once this
                // exact profile/account/token/uid relation has been proven.
                entries[index] = PendingAccountLibraryAdd(profileID: entry.profileID,
                                                          keychainAccount: entry.keychainAccount,
                                                          credentialFingerprint: binding.credentialFingerprint,
                                                          metaID: entry.metaID, type: entry.type)
                entriesChanged = true
            } else if entry.credentialFingerprint != binding.credentialFingerprint {
                // Credential rotation is an account boundary. Once a new binding is proven, do
                // not replay an old-token intent into it. Retire it rather than silently migrate.
                NSLog("[profiles] retiring stale owner-library intent after credential rotation")
                entries.remove(at: index)
                entriesChanged = true
            }
        }
        if entriesChanged { savePendingAccountLibraryAdds(entries) }
        for entry in entries where PlaybackMutationOwnershipPolicy.allowsQueuedAccountReplay(
            profileID: entry.profileID, account: entry.keychainAccount,
            credentialFingerprint: entry.credentialFingerprint ?? "", binding: binding) {
            let target = PlaybackMutationTarget.engine(profileID: binding.profileID,
                                                        keychainAccount: binding.keychainAccount,
                                                        uid: binding.uid, historyCapture: nil)
            let replayID = "\(entry.profileID.uuidString):\(entry.credentialFingerprint ?? "unbound"):\(entry.metaID):\(entry.type)"
            guard !pendingAccountLibraryReplayIDs.contains(replayID) else { continue }
            pendingAccountLibraryReplayIDs.insert(replayID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let applied = await core.addCatalogItemToAccount(
                    id: entry.metaID, type: entry.type, target: target)
                self.pendingAccountLibraryReplayIDs.remove(replayID)
                guard applied else { return }
                self.savePendingAccountLibraryAdds(
                    self.pendingAccountLibraryAdds().filter { $0 != entry })
            }
        }
    }

    /// What the account layer must do after a switch. `.switchAccount` carries the new profile's
    /// stored token; `.needsSignIn` means the profile wants its own account but has no session yet.
    enum SwitchOutcome { case sameAccount, switchAccount(token: String), needsSignIn }

    /// Schedule selection against the captured native owner; its acknowledged receipt publishes the profile.
    @discardableResult
    func select(_ profile: UserProfile) -> SwitchOutcome {
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        Task { @MainActor in _ = await selectNative(profile, target: target) }
        return .sameAccount
    }

    func add(_ profile: UserProfile) {
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        Task { @MainActor in _ = await saveNative(profile, creating: true, target: target) }
    }

    func update(_ profile: UserProfile, editedPreferenceGroups: Set<NativePreferenceIntentStore.Group>? = nil) {
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        // Capture synchronously: a process exit before the queued Task runs must not lose the
        // edit or force the next launch to guess an owner from account-only flat dirty flags.
        let admission = try? VortXSyncManager.shared.prepareNativePreferenceIntents(
            profile, target: target, editedGroups: editedPreferenceGroups)
        guard let admission else {
            nativeProfileError = "Couldn't save this profile. Your changes are still here. Tap Try again."
            return
        }
        Task { @MainActor in _ = await saveNative(profile, creating: false, target: target, preferenceIntents: admission) }
    }

    /// Flip an add-on on/off for the ACTIVE profile. A local per-profile overlay, NOT an account
    /// change: the add-on stays installed and stays on for every other profile. update() persists the
    /// roster, schedules the cross-device push, and re-applies prefs, where applyPlayback flattens the
    /// new set into the read key and rebuilds Home so the change shows at once.
    func toggleAddon(base: String) {
        guard var profile = active else { return }
        var set = Set(effectiveDisabledAddons(for: profile))
        let key = ProfileAddonPreferencesPolicy.identity(base)
        if set.contains(key) { set.remove(key) } else { set.insert(key) }
        var preferences = addonPreferences(for: profile)
        preferences.disabledAddonURLsOverride = set.sorted()
        profile.addonPreferences = preferences
        profile.disabledAddons = set.sorted() // keep explicit [] distinct from inheriting
        update(profile)
    }

    /// A visibility button is an explicit profile action. A cached roster can precede native
    /// restoration, so prepare under the original account/profile admission and acknowledge the save.
    /// Do not optimistically publish an eye state that the native checkpoint did not accept.
    func setAddonDisabledForActive(base: String, disabled: Bool,
                                   admission: CoreBridge.NativeProfileActionAdmission) async -> Bool {
        await prepareNativeAction(admission, operation: "addon_visibility") { target in
            guard var profile = self.active, profile.id == admission.profileID else {
                self.nativeProfileError = "The profile changed. Try changing add-on visibility again."
                return false
            }
            let baseline = profile
            var set = Set(self.effectiveDisabledAddons(for: profile))
            let key = ProfileAddonPreferencesPolicy.identity(base)
            if disabled { set.insert(key) } else { set.remove(key) }
            var preferences = self.addonPreferences(for: profile)
            preferences.disabledAddonURLsOverride = set.sorted()
            profile.addonPreferences = preferences
            profile.disabledAddons = set.sorted()
            return await self.saveNative(profile, creating: false, target: target,
                                         preferenceBaseline: baseline)
        }
    }

    /// Whether an add-on (by transport URL) is currently turned off for the active profile.
    func isAddonDisabledForActive(base: String) -> Bool {
        guard let active else { return false }
        return Set(effectiveDisabledAddons(for: active)).contains(ProfileAddonPreferencesPolicy.identity(base))
    }

    var activeSharesMainAddons: Bool { active.map { !$0.isOwner && !$0.usesOwnAccount } ?? false }
    var activeInheritsAddonVisibility: Bool {
        activeSharesMainAddons && active.map { addonPreferences(for: $0).disabledAddonURLsOverride == nil } == true
    }
    var activeInheritsAddonRanking: Bool {
        activeSharesMainAddons && active.map { addonPreferences(for: $0).rankingOverride == nil } == true
    }

    private var ownerAddonRanking: ProfileAddonRanking {
        let owner = profiles.first(where: \.isOwner)
        return ProfileAddonRanking(
            sourceTypeOrder: owner?.playback?.sourceTypeOrder ?? SourcePreferences.defaultTypeOrder.map(\.rawValue),
            useAddonOrder: owner?.playback?.useAddonOrder ?? SourcePreferences.defaultUseAddonOrder)
    }

    private func addonPreferences(for profile: UserProfile) -> ProfileAddonPreferences {
        profile.addonPreferences ?? ProfileAddonPreferencesPolicy.migrated(
            legacyDisabled: profile.disabledAddons, legacyTypes: profile.playback?.sourceTypeOrder,
            legacyUseOrder: profile.playback?.useAddonOrder, inheritedRanking: ownerAddonRanking)
    }

    func effectiveDisabledAddons(for profile: UserProfile) -> [String] {
        let inherited: [String]
        if !profile.isOwner, !profile.usesOwnAccount, let owner = profiles.first(where: \.isOwner) {
            inherited = addonPreferences(for: owner).disabledAddonURLsOverride ?? owner.disabledAddons ?? []
        } else {
            inherited = profile.disabledAddons ?? []
        }
        return ProfileAddonPreferencesPolicy.disabled(
            override: addonPreferences(for: profile).disabledAddonURLsOverride, inherited: inherited)
    }

    private func effectiveAddonRanking(for profile: UserProfile) -> ProfileAddonRanking {
        if let custom = addonPreferences(for: profile).rankingOverride { return custom }
        if !profile.isOwner, !profile.usesOwnAccount { return ownerAddonRanking }
        return ProfileAddonRanking(
            sourceTypeOrder: profile.playback?.sourceTypeOrder ?? SourcePreferences.defaultTypeOrder.map(\.rawValue),
            useAddonOrder: profile.playback?.useAddonOrder ?? SourcePreferences.defaultUseAddonOrder)
    }

    private func applyAddonPreferences(_ profile: UserProfile) {
        let defaults = UserDefaults.standard
        defaults.set(effectiveDisabledAddons(for: profile), forKey: Self.activeDisabledAddonsKey)
        let ranking = effectiveAddonRanking(for: profile)
        if let order = ranking.addonOrder {
            defaults.set(ProfileAddonPreferencesPolicy.unique(order), forKey: Self.activeAddonOrderOverrideKey)
        } else {
            defaults.removeObject(forKey: Self.activeAddonOrderOverrideKey)
        }
        defaults.set(ranking.sourceTypeOrder.joined(separator: ","), forKey: SourcePreferences.orderKey)
        defaults.set(ranking.useAddonOrder, forKey: SourcePreferences.addonOrderKey)
    }

    private func notifyAddonPreferencesDidChange(profileID: UUID) {
        Task { @MainActor in
            guard ProfileStore.shared.activeID == profileID else { return }
            CoreBridge.shared.addonOrderDidChange()
            NotificationCenter.default.post(name: VortXSyncManager.addonOrderChangedNote, object: nil)
        }
    }

    func customizeAddonVisibility() {
        guard var profile = active, activeInheritsAddonVisibility else { return }
        var preferences = addonPreferences(for: profile)
        preferences.disabledAddonURLsOverride = effectiveDisabledAddons(for: profile)
        profile.addonPreferences = preferences
        profile.disabledAddons = preferences.disabledAddonURLsOverride
        update(profile)
    }

    func resetAddonVisibilityToMain() {
        guard var profile = active, activeSharesMainAddons else { return }
        var preferences = addonPreferences(for: profile)
        preferences.disabledAddonURLsOverride = nil
        profile.addonPreferences = preferences
        profile.disabledAddons = nil
        update(profile)
    }

    func customizeAddonRanking() {
        guard var profile = active, activeInheritsAddonRanking else { return }
        var preferences = addonPreferences(for: profile)
        var ranking = effectiveAddonRanking(for: profile)
        ranking.addonOrder = ProfileAddonPreferencesPolicy.sorted(CoreBridge.shared.addons,
            order: Self.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder), key: { $0.transportUrl })
            .map { ProfileAddonPreferencesPolicy.identity($0.transportUrl) }
        preferences.rankingOverride = ranking
        profile.addonPreferences = preferences
        update(profile)
    }

    func resetAddonRankingToMain() {
        guard var profile = active, activeSharesMainAddons else { return }
        var preferences = addonPreferences(for: profile)
        preferences.rankingOverride = nil
        profile.addonPreferences = preferences
        // These legacy fields remain mirrors only; nil avoids resurrecting a reset on older exports.
        profile.playback?.sourceTypeOrder = nil
        profile.playback?.useAddonOrder = nil
        update(profile)
        SourcePreferences.shared.reload()
    }

    /// The editor captures its profile ID when its rows load. A queued drag/remote action after a
    /// profile switch is rejected before either the profile or account can be changed.
    @MainActor func setAddonOrder(_ urls: [String], for profileID: UUID, expectedGeneration: UUID? = nil) {
        guard var profile = active, profile.id == profileID else { return }
        if !activeSharesMainAddons {
            CoreBridge.shared.reorderAddonsForActiveProfile(urls, profileID: profileID, expectedGeneration: expectedGeneration)
            return
        }
        var preferences = addonPreferences(for: profile)
        var ranking = effectiveAddonRanking(for: profile)
        ranking.addonOrder = ProfileAddonPreferencesPolicy.unique(urls)
        preferences.rankingOverride = ranking
        profile.addonPreferences = preferences
        update(profile)
    }

    /// Schedule removal against the captured native owner. The native transaction validates the stored profile.
    @discardableResult
    func remove(_ profile: UserProfile) -> SwitchOutcome? {
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        Task { @MainActor in _ = await removeNative(profile, target: target) }
        return nil
    }

    /// Apply web-authored profile edits (the vortx.tv dashboard writes doc.profileEdits; the app reads it
    /// on sync-down): update name / familyEdit / pin on existing profiles, CREATE a web-authored new
    /// profile (an id not seen locally), DELETE a tombstoned one (HARD-GATED: never the owner, and
    /// remove() itself refuses the last profile), and feed per-profile library adds into the overlay.
    /// Union-safe: a profile absent from the edits is left untouched. See [[vortx-dashboard-profile-mgmt-design]].
    func applyProfileEdits(_ edits: [String: Any], mirrorUpdatedAt: Any? = nil) {
        let wasApplying = applyingProfileEdits
        applyingProfileEdits = true
        defer { applyingProfileEdits = wasApplying }
        let editedSeconds = ProfileRosterSyncPolicy.validClock(edits["editedAt"]).map { $0 / 1000 }
        let fieldFloor = max(rosterModified.timeIntervalSince1970,
                             (ProfileRosterSyncPolicy.validClock(mirrorUpdatedAt) ?? 0) / 1000)
        let acceptFields = editedSeconds.map { $0 > fieldFloor } ?? false
        if let roster = edits["roster"] as? [[String: Any]] {
            for e in roster {
                guard let idStr = e["id"] as? String, let uuid = UUID(uuidString: idStr) else { continue }
                let existing = profiles.first(where: { $0.id == uuid })
                if e["deleted"] as? Bool == true {
                    // DELETE, hard-gated: only a non-owner profile; remove() refuses the last one and
                    // clears that profile's watch cache + per-profile keychain slot, and now records a
                    // durable tombstone so a peer device can never resurrect it via the union-merge.
                    if let target = existing, !target.isOwner {
                        remove(target)
                    } else if existing == nil, uuid != UserProfile.ownerID {
                        // The profile is already gone locally but a peer may still hold it: tombstone the
                        // id anyway so the next roster union from that peer drops it instead of bringing
                        // it back. Never tombstone the owner.
                        tombstone(uuid)
                    }
                    continue
                }
                // A stale web overlay must not revert newer native fields. Missing ids still union
                // in (unless explicitly deleted), while tombstones above remain independent of clocks.
                guard acceptFields || existing == nil else { continue }
                guard !deletedProfileIDs.contains(uuid.uuidString) else { continue }
                if var p = existing {
                    var changed = false
                    if let name = (e["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !name.isEmpty, name != p.name { p.name = name; changed = true }
                    if let fe = e["familyEdit"] as? Bool, fe != p.familyEdit { p.familyEdit = fe; changed = true }
                    if e.keys.contains("pin") {
                        let newPin = (e["pin"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        if newPin != p.pin { p.pin = newPin; changed = true }
                    }
                    // Per-profile app settings managed from the dashboard (appearance + playback). update()
                    // re-applies theme + playback to the live app when this is the active profile.
                    if let st = e["settings"] as? [String: Any] {
                        if let a = st["avatar"] as? String, !a.isEmpty, a != p.avatar { p.avatar = a; changed = true }
                        if let ac = st["accent"] as? String, !ac.isEmpty, ac != p.accentID { p.accentID = ac; changed = true }
                        if let o = st["oled"] as? Bool, o != p.oled { p.oled = o; changed = true }
                        if let ts = st["textScale"] as? Double, ts != p.textScale { p.textScale = ts; changed = true }
                        if let kids = st["isKids"] as? Bool, kids != p.isKids { p.isKids = kids; changed = true }
                        if let pbDict = st["playback"] as? [String: Any] {
                            let next = Self.playbackPrefs(from: pbDict, base: p.playback)
                            if !p.isOwner, !p.usesOwnAccount,
                               pbDict["sourceTypeOrder"] != nil || pbDict["useAddonOrder"] != nil {
                                var preferences = addonPreferences(for: p)
                                var ranking = effectiveAddonRanking(for: p)
                                ranking.sourceTypeOrder = next.sourceTypeOrder ?? ranking.sourceTypeOrder
                                ranking.useAddonOrder = next.useAddonOrder ?? ranking.useAddonOrder
                                preferences.rankingOverride = ranking
                                if preferences != p.addonPreferences { p.addonPreferences = preferences; changed = true }
                            }
                            if next != p.playback { p.playback = next; changed = true }
                        }
                    }
                    // Per-profile disabled add-ons (top-level edit field, like name/familyEdit). The app owns
                    // the add-on list (doc.vortx.addons), so the dashboard only toggles which ones are off
                    // for this profile; that set rides the profileEdits channel, never doc.vortx.
                    if let da = e["disabledAddons"] as? [String] {
                        let next = ProfileAddonPreferencesPolicy.unique(da).sorted()
                        var preferences = addonPreferences(for: p)
                        preferences.disabledAddonURLsOverride = next
                        if preferences != p.addonPreferences { p.addonPreferences = preferences; changed = true }
                        if next != p.disabledAddons { p.disabledAddons = next; changed = true }
                    }
                    if changed { update(p) }
                } else {
                    // CREATE: a new secondary the dashboard added (never an owner). Defaults match a
                    // normal new profile; playback is seeded on the next load like any pre-feature roster.
                    guard let name = (e["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty else { continue }
                    var created = UserProfile(id: uuid, name: name, avatar: "🍿",
                                    pin: (e["pin"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                    isOwner: false, familyEdit: (e["familyEdit"] as? Bool) ?? false)
                    if let st = e["settings"] as? [String: Any] {
                        if let avatar = st["avatar"] as? String, !avatar.isEmpty { created.avatar = avatar }
                        if let accent = st["accent"] as? String, !accent.isEmpty { created.accentID = accent }
                        if let oled = st["oled"] as? Bool { created.oled = oled }
                        if let scale = st["textScale"] as? Double { created.textScale = scale }
                        if let kids = st["isKids"] as? Bool { created.isKids = kids }
                        if let playback = st["playback"] as? [String: Any] {
                            created.playback = Self.playbackPrefs(from: playback, base: nil)
                            if playback["sourceTypeOrder"] != nil || playback["useAddonOrder"] != nil {
                                created.addonPreferences?.rankingOverride = ProfileAddonRanking(
                                    sourceTypeOrder: created.playback?.sourceTypeOrder ?? ownerAddonRanking.sourceTypeOrder,
                                    useAddonOrder: created.playback?.useAddonOrder ?? ownerAddonRanking.useAddonOrder)
                            }
                        }
                    }
                    if let disabled = e["disabledAddons"] as? [String] {
                        created.disabledAddons = ProfileAddonPreferencesPolicy.unique(disabled).sorted()
                        created.addonPreferences?.disabledAddonURLsOverride = created.disabledAddons
                    }
                    add(created)
                }
            }
            if let editedSeconds, editedSeconds > rosterModified.timeIntervalSince1970 {
                VortXSyncManager.suppressHousekeeping {
                    UserDefaults.standard.set(editedSeconds, forKey: Self.modifiedKey)
                }
            }
        }
        if let adds = edits["libraryAdds"] as? [String: Any] {
            for (idStr, raw) in adds {
                guard let uuid = UUID(uuidString: idStr), let items = raw as? [[String: Any]] else { continue }
                if let target = profiles.first(where: { $0.id == uuid }), target.usesEngineHistory {
                    // Owner / own-account profile: its library IS the account (engine) library, not an
                    // overlay. A dashboard edit may arrive while a different local account is active,
                    // so queue the real catalog add for the target's exact credential and replay only
                    // when that account's ctx is resident. Never redirect it through an overlay.
                    for it in items {
                        guard let metaId = it["id"] as? String, !metaId.isEmpty else { continue }
                        let type = (it["type"] as? String) ?? "movie"
                        enqueueAccountLibraryAdd(profile: target, metaID: metaId, type: type)
                    }
                    replayPendingAccountLibraryAdds(core: CoreBridge.shared)
                    continue
                }
                var entries: [String: WatchEntry] = [:]
                for it in items {
                    guard let metaId = it["id"] as? String, !metaId.isEmpty else { continue }
                    entries[metaId] = WatchEntry(videoId: nil, timeOffsetMs: 0, durationMs: 0,
                        lastWatched: Self.isoNow(), name: it["name"] as? String ?? "",
                        type: it["type"] as? String ?? "movie",
                        poster: (it["poster"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                }
                applyRemoteOverlay(profileID: uuid, entries: entries)
            }
        }
    }

    /// Build a PlaybackPrefs from a dashboard `settings.playback` dict, falling back to the profile's
    /// current prefs (then sane empties) for any field the dashboard did not send.
    private static func playbackPrefs(from d: [String: Any], base: UserProfile.PlaybackPrefs?) -> UserProfile.PlaybackPrefs {
        UserProfile.PlaybackPrefs(
            audioLang: d["audioLang"] as? String ?? base?.audioLang ?? "",
            subtitleLang: d["subtitleLang"] as? String ?? base?.subtitleLang ?? "",
            forcedPolicy: gatedForcedPolicy(d["forced"] as? String) ?? base?.forcedPolicy ?? "",
            subFont: gatedSubFont(d["subFont"] as? String) ?? base?.subFont ?? "",
            subSize: d["subSize"] as? String ?? base?.subSize ?? "",
            subColor: gatedSubColor(d["subColor"] as? String) ?? base?.subColor ?? "",
            subBackground: gatedSubBackground(d["subBackground"] as? String) ?? base?.subBackground ?? "",
            subSizeScale: gatedSubSizeScale(d["subSizeScale"] as? Double) ?? base?.subSizeScale,
            subBrightness: gatedSubBrightness(d["subBrightness"] as? String) ?? base?.subBrightness,
            sourceTypeOrder: d["sourceTypeOrder"] as? [String] ?? base?.sourceTypeOrder,
            useAddonOrder: d["useAddonOrder"] as? Bool ?? base?.useAddonOrder,
            safetyMode: gatedSafetyMode(d["safetyMode"] as? String) ?? base?.safetyMode,
            instantOnly: d["instantOnly"] as? Bool ?? base?.instantOnly,
            hideDeadTorrents: d["hideDeadTorrents"] as? Bool ?? base?.hideDeadTorrents,
            hdrOnly: d["hdrOnly"] as? Bool ?? base?.hdrOnly,
            excludeAV1: d["excludeAV1"] as? Bool ?? base?.excludeAV1,
            excludeKeywords: d["excludeKeywords"] as? String ?? base?.excludeKeywords,
            includeKeywords: d["includeKeywords"] as? String ?? base?.includeKeywords,
            keywordsAreRegex: d["keywordsAreRegex"] as? Bool ?? base?.keywordsAreRegex,
            maxResolution: gatedMaxResolution(d["maxResolution"] as? Int) ?? base?.maxResolution,
            maxFileSizeGB: (d["maxFileSizeGB"] as? Double) ?? (d["maxFileSizeGB"] as? Int).map(Double.init) ?? base?.maxFileSizeGB,
            titleMatchThreshold: SourceTitleMatch.admittedThreshold(d["titleMatchThreshold"]) ?? base?.titleMatchThreshold,
            minResolution: gatedMinResolution(d["minResolution"] as? Int) ?? base?.minResolution,
            hideUnknownResolution: d["hideUnknownResolution"] as? Bool ?? base?.hideUnknownResolution,
            preferredAudioOnly: d["preferredAudioOnly"] as? Bool ?? base?.preferredAudioOnly,
            preferKeywords: d["preferKeywords"] as? String ?? base?.preferKeywords,
            avoidBehavior: d["avoidBehavior"] as? String ?? base?.avoidBehavior,
            autoPickBest: d["autoPickBest"] as? Bool ?? base?.autoPickBest)
    }

    /// Legacy web/dashboard docs encode a 4K resolution CAP as 2160, but the device ladder uses 4000
    /// for 4K (StreamRanking.resolution() returns 4000 for a 2160p source), so a raw 2160 cap made
    /// `resolution(text) > 2160` true for every 4K stream and silently hid ALL 4K on device. Map 2160
    /// to 4000 and accept only the canonical device cap values; any other value is ignored so the
    /// per-field base fallback keeps the current setting rather than applying an illegal cap.
    private static func gatedMaxResolution(_ raw: Int?) -> Int? {
        guard let raw else { return nil }
        let mapped = raw == 2160 ? 4000 : raw
        return [0, 720, 1080, 4000].contains(mapped) ? mapped : nil
    }

    /// The floor counterpart: the device floor uses 2160 as the 4K sentinel (a 2160p source's
    /// knownResolution of 4000 clears a 2160 floor), so the canonical floor set stays {0,720,1080,2160}.
    /// Accept only those; ignore anything else (including a stray 4000) so the base fallback holds.
    private static func gatedMinResolution(_ raw: Int?) -> Int? {
        guard let raw else { return nil }
        return [0, 720, 1080, 2160].contains(raw) ? raw : nil
    }

    // MARK: Enum vocabulary gates
    //
    // The enum-valued playback fields arrive as FREE-FORM STRINGS from a synced doc that any client may have
    // written, and they land (via applyPlayback) in the live UserDefaults the player and the Settings Pickers
    // read. An unrecognized id is therefore not a cosmetic problem: `safetyMode != "off"` reads a junk value as
    // safety-ON while the Picker has no tag to render it (so the row shows blank and the viewer cannot fix it),
    // and the player asks libass for a colour/background that does not exist. The webapp shipped its own
    // spellings ("moderate", "on", "shadow", "none", "cyan", "mint", "mono") and corrupted real accounts this
    // way. Gate every one of them on the way IN, mapping the known foreign ids to the app's vocabulary and
    // returning nil for anything else so the per-field `?? base?` fallback keeps the viewer's current setting
    // rather than applying a value nothing can render. Same contract as gatedMaxResolution above.
    //
    // The allowed sets are read from the app's OWN source-of-truth arrays rather than restated here, so adding
    // a subtitle colour or a safety mode cannot silently bypass the gate.

    /// Canonical id, migrated legacy id, or nil when unrecognized.
    private static func gatedId(_ raw: String?, allowed: [String], legacy: [String: String]) -> String? {
        guard let raw else { return nil }
        if allowed.contains(raw) { return raw }
        return legacy[raw]
    }

    /// TrackPreferences.ForcedPolicy is the authority (off / forced / always). The webapp's "on" meant
    /// "always show subtitles in my language", which is `always`.
    private static func gatedForcedPolicy(_ raw: String?) -> String? {
        gatedId(raw, allowed: TrackPreferences.ForcedPolicy.allCases.map(\.rawValue), legacy: ["on": "always"])
    }

    /// SourcePreferences.safetyModes is the authority (off / balanced / strict). The webapp said "moderate".
    private static func gatedSafetyMode(_ raw: String?) -> String? {
        gatedId(raw, allowed: SourcePreferences.safetyModes, legacy: ["moderate": "balanced"])
    }

    /// SubtitleStyle.fonts is the authority (modern / classic). The webapp offered a web-only "mono".
    /// (`map { $0.id }`, not `map(\.id)`: these are arrays of TUPLES, and a Swift key path cannot name a
    /// tuple element. Same below.)
    private static func gatedSubFont(_ raw: String?) -> String? {
        gatedId(raw, allowed: SubtitleStyle.fonts.map { $0.id }, legacy: ["mono": SubtitleStyle.defaultFont])
    }

    /// SubtitleStyle.colors is the authority (white / yellow / soft). The webapp offered web-only "cyan" and
    /// "mint", which have no app equivalent, so they degrade to the default rather than guessing a hue.
    private static func gatedSubColor(_ raw: String?) -> String? {
        gatedId(raw, allowed: SubtitleStyle.colors.map { $0.id },
                legacy: ["cyan": SubtitleStyle.defaultColor, "mint": SubtitleStyle.defaultColor])
    }

    /// SubtitleStyle.backgrounds is the authority (outline / shaded / box). The webapp's "shadow" is closest to
    /// `shaded`; its "none" (no backing, no outline) has no app equivalent and degrades to the default.
    private static func gatedSubBackground(_ raw: String?) -> String? {
        gatedId(raw, allowed: SubtitleStyle.backgrounds.map { $0.id },
                legacy: ["shadow": "shaded", "none": SubtitleStyle.defaultBackground])
    }

    /// SubtitleStyle.brightnessLevels is the authority (100 / 80 / 60 / 40). An unknown id degrades to the
    /// default (100%, no dimming) rather than guessing a level (#155).
    private static func gatedSubBrightness(_ raw: String?) -> String? {
        gatedId(raw, allowed: SubtitleStyle.brightnessLevels.map { $0.id }, legacy: [:])
    }

    /// The fine subtitle multiplier, clamped into SubtitleStyle.sizeScaleRange (0.60...1.80). A doc value
    /// outside the range would otherwise be stored and then re-clamped on every read; clamping on the way in
    /// keeps the stored value and the applied value the same number. The webapp's floor was 0.7.
    private static func gatedSubSizeScale(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        return min(max(raw, SubtitleStyle.sizeScaleRange.lowerBound), SubtitleStyle.sizeScaleRange.upperBound)
    }

    /// Push a profile's appearance (accent, OLED chrome, UI text scale) into the live ThemeManager.
    /// The single place every switch/update/sync site goes through, so adding a per-profile
    /// appearance field only touches here and captureTheme().
    private func applyTheme(_ profile: UserProfile) {
        let tm = ThemeManager.shared
        tm.accentID = profile.accentID
        tm.oled = profile.oled
        tm.textScale = min(max(profile.textScale, ThemeManager.textScaleRange.lowerBound),
                           ThemeManager.textScaleRange.upperBound)
    }

    /// The Settings appearance controls write to ThemeManager; mirror the result into the active
    /// profile so it survives a switch and a relaunch.
    func captureTheme() {
        guard var profile = active else { return }
        let tm = ThemeManager.shared
        let representedTheme = NativeThemeProjection(accentID: profile.accentID, oled: profile.oled, textScale: profile.textScale)
        let changed = profile.accentID != tm.accentID || profile.oled != tm.oled || profile.textScale != tm.textScale
        profile.accentID = tm.accentID
        profile.oled = tm.oled
        profile.textScale = tm.textScale
        let reverting = nativePreferenceIsLocalRevert(profile, group: .theme)
        let unchangedProjection = nativePublishedTheme == representedTheme
            && nativePublishedTheme == currentNativeThemeProjection()
        guard nativePreferenceProjectionMatches(CoreBridge.shared.captureNativePlaybackTarget()),
              (changed && !unchangedProjection) || reverting else { return }
        update(profile, editedPreferenceGroups: [.theme])
    }

    private func nativePreferenceIsLocalRevert(_ profile: UserProfile, group: NativePreferenceIntentStore.Group) -> Bool {
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        return VortXSyncManager.shared.nativePreferenceIsLocalRevert(profile, group: group, target: target)
    }

    // MARK: Per-profile playback preferences (languages + subtitle style)

    /// The flat-key values as a PlaybackPrefs snapshot, using the same fallbacks the readers use.
    private func currentPlaybackPrefs() -> UserProfile.PlaybackPrefs {
        let d = UserDefaults.standard
        let lang = TrackPreferences.deviceLanguages.first ?? "en"
        return UserProfile.PlaybackPrefs(
            audioLang: d.string(forKey: TrackPreferences.Key.audio) ?? lang,
            subtitleLang: d.string(forKey: TrackPreferences.Key.subtitle) ?? lang,
            forcedPolicy: d.string(forKey: TrackPreferences.Key.forced) ?? TrackPreferences.ForcedPolicy.forced.rawValue,
            subFont: d.string(forKey: SubtitleStyle.Key.font) ?? SubtitleStyle.defaultFont,
            subSize: d.string(forKey: SubtitleStyle.Key.size) ?? SubtitleStyle.defaultSize,
            subColor: d.string(forKey: SubtitleStyle.Key.color) ?? SubtitleStyle.defaultColor,
            subBackground: d.string(forKey: SubtitleStyle.Key.background) ?? SubtitleStyle.defaultBackground,
            subSizeScale: d.object(forKey: SubtitleStyle.Key.sizeScale) as? Double ?? 1.0,
            subBrightness: d.string(forKey: SubtitleStyle.Key.brightness) ?? SubtitleStyle.defaultBrightness,
            sourceTypeOrder: SourcePreferences.shared.typeOrder.map(\.rawValue),
            useAddonOrder: SourcePreferences.shared.useAddonOrder,
            safetyMode: SourcePreferences.shared.safetyMode,
            instantOnly: SourcePreferences.shared.instantOnly,
            hideDeadTorrents: SourcePreferences.shared.hideDeadTorrents,
            hdrOnly: SourcePreferences.shared.hdrOnly,
            excludeAV1: SourcePreferences.shared.excludeAV1,
            excludeKeywords: SourcePreferences.shared.excludeKeywords,
            includeKeywords: SourcePreferences.shared.includeKeywords,
            keywordsAreRegex: SourcePreferences.shared.keywordsAreRegex,
            maxResolution: SourcePreferences.shared.maxResolution,
            maxFileSizeGB: SourcePreferences.shared.maxFileSizeGB,
            titleMatchThreshold: SourcePreferences.shared.titleMatchThreshold,
            minResolution: SourcePreferences.shared.minResolution,
            hideUnknownResolution: SourcePreferences.shared.hideUnknownResolution,
            preferredAudioOnly: SourcePreferences.shared.preferredAudioOnly,
            preferKeywords: SourcePreferences.shared.preferKeywords,
            avoidBehavior: SourcePreferences.shared.avoidBehavior,
            autoPickBest: SourcePreferences.shared.autoPickBest)
    }

    /// Write `profile`'s playback preferences into the flat UserDefaults keys that
    /// TrackPreferences, SubtitleStyle, and the @AppStorage bindings all read. The player and
    /// Settings need no changes: the flat keys simply always reflect the active profile.
    ///
    /// `resetUnset` distinguishes a real profile SWITCH from a background sync fold. On a switch
    /// (`select`, the only true caller), a field the target profile never recorded is written back to
    /// its documented default, so the new profile no longer INHERITS the previously active profile's
    /// value: switching to a fresh profile now clears the last profile's filters instead of silently
    /// carrying them over (the b176 / #117 data-correctness gap). On a sync fold (`adoptRemoteRoster`,
    /// `reloadFromDefaults`, `mergeInRoster`, tombstone prune: default `false`) an unset field is left
    /// untouched, so a peer's nil can never wipe the active device's LIVE keys at pull time; only a
    /// later real switch applies.
    ///
    /// One sync-reachable switch DOES exist and is intended: syncDown -> applyProfileEdits ->
    /// remove(the ACTIVE profile) -> select(first), when the dashboard deletes the profile this
    /// device is on. That is a genuine forced switch to a SURVIVING profile, not a fold: select's
    /// leading capturePlayback no-ops (the deleted profile is already out of the roster, so `active`
    /// is nil and nothing of it leaks into the survivor), the survivor's OWN stored prefs are
    /// applied, and defaults land only on fields the survivor itself never recorded. No surviving
    /// profile's data is touched; the only state discarded is the deleted profile's, by design.
    private func applyPlayback(_ profile: UserProfile, resetUnset: Bool = false) {
        let d = UserDefaults.standard
        // Per-profile add-on visibility: flatten this profile's disabled set into the key the off-main
        // board build and streamGroups read, so Home, Discover, and stream sources all honor it the
        // moment this profile becomes active. (Empty array = nothing hidden, the default.)
        applyAddonPreferences(profile)
        d.set(profile.isKids, forKey: Self.activeKidsKey)   // Kids content guard for the stream filter
        let p = profile.playback
        // Track languages + subtitle style. These PlaybackPrefs fields are non-optional, so they are
        // present whenever the profile carries any playback record and are always written. When the
        // profile has NO record at all, a SWITCH clears the keys so every reader falls back to its own
        // documented default (device language, SubtitleStyle.default*), which IS applying the default;
        // a sync fold leaves them as-is.
        if let p {
            d.set(p.audioLang, forKey: TrackPreferences.Key.audio)
            d.set(p.subtitleLang, forKey: TrackPreferences.Key.subtitle)
            d.set(p.forcedPolicy, forKey: TrackPreferences.Key.forced)
            d.set(p.subFont, forKey: SubtitleStyle.Key.font)
            d.set(p.subSize, forKey: SubtitleStyle.Key.size)
            d.set(p.subColor, forKey: SubtitleStyle.Key.color)
            d.set(p.subBackground, forKey: SubtitleStyle.Key.background)
            d.set(p.subSizeScale ?? 1.0, forKey: SubtitleStyle.Key.sizeScale)
            d.set(p.subBrightness ?? SubtitleStyle.defaultBrightness, forKey: SubtitleStyle.Key.brightness)
        } else if resetUnset {
            for key in [TrackPreferences.Key.audio, TrackPreferences.Key.subtitle,
                        TrackPreferences.Key.forced, SubtitleStyle.Key.font, SubtitleStyle.Key.size,
                        SubtitleStyle.Key.color, SubtitleStyle.Key.background, SubtitleStyle.Key.sizeScale,
                        SubtitleStyle.Key.brightness] {
                d.removeObject(forKey: key)
            }
        }
        // Source-type taste (Debrid-first vs Torrent-first, trust add-on order) + the per-profile stream
        // filters. Every field below is OPTIONAL in PlaybackPrefs: nil means "this profile never recorded
        // it". On a SWITCH the nil is resolved to SourcePreferences' documented default (single source of
        // truth, no magic numbers here); on a sync fold the nil is left alone.
        // Source ranking was resolved above from the explicit override or Main's live preferences.
        if let v = p?.safetyMode { d.set(v, forKey: SourcePreferences.safetyKey) }
        else if resetUnset { d.set(SourcePreferences.defaultSafetyMode, forKey: SourcePreferences.safetyKey) }
        if let v = p?.instantOnly { d.set(v, forKey: SourcePreferences.instantOnlyKey) }
        else if resetUnset { d.set(SourcePreferences.defaultInstantOnly, forKey: SourcePreferences.instantOnlyKey) }
        if let v = p?.hideDeadTorrents { d.set(v, forKey: SourcePreferences.hideDeadKey) }
        else if resetUnset { d.set(SourcePreferences.defaultHideDeadTorrents, forKey: SourcePreferences.hideDeadKey) }
        if let v = p?.hdrOnly { d.set(v, forKey: SourcePreferences.hdrOnlyKey) }
        else if resetUnset { d.set(SourcePreferences.defaultHDROnly, forKey: SourcePreferences.hdrOnlyKey) }
        if let v = p?.excludeAV1 { d.set(v, forKey: SourcePreferences.excludeAV1Key) }
        else if resetUnset { d.set(SourcePreferences.defaultExcludeAV1, forKey: SourcePreferences.excludeAV1Key) }
        if let v = p?.excludeKeywords { d.set(v, forKey: SourcePreferences.excludeKey) }
        else if resetUnset { d.set(SourcePreferences.defaultExcludeKeywords, forKey: SourcePreferences.excludeKey) }
        if let v = p?.includeKeywords { d.set(v, forKey: SourcePreferences.includeKey) }
        else if resetUnset { d.set(SourcePreferences.defaultIncludeKeywords, forKey: SourcePreferences.includeKey) }
        if let v = p?.keywordsAreRegex { d.set(v, forKey: SourcePreferences.regexKey) }
        else if resetUnset { d.set(SourcePreferences.defaultKeywordsAreRegex, forKey: SourcePreferences.regexKey) }
        if let v = p?.maxResolution { d.set(v, forKey: SourcePreferences.maxResolutionKey) }
        else if resetUnset { d.set(SourcePreferences.defaultMaxResolution, forKey: SourcePreferences.maxResolutionKey) }
        if let v = p?.maxFileSizeGB { d.set(v, forKey: SourcePreferences.maxFileSizeKey) }
        else if resetUnset { d.set(SourcePreferences.defaultMaxFileSizeGB, forKey: SourcePreferences.maxFileSizeKey) }
        if let v = p?.titleMatchThreshold { d.set(v, forKey: SourcePreferences.titleMatchThresholdKey) }
        else if resetUnset { d.set(SourcePreferences.defaultTitleMatchThreshold, forKey: SourcePreferences.titleMatchThresholdKey) }
        if let v = p?.minResolution { d.set(v, forKey: SourcePreferences.minResolutionKey) }
        else if resetUnset { d.set(SourcePreferences.defaultMinResolution, forKey: SourcePreferences.minResolutionKey) }
        if let v = p?.hideUnknownResolution { d.set(v, forKey: SourcePreferences.hideUnknownResKey) }
        else if resetUnset { d.set(SourcePreferences.defaultHideUnknownResolution, forKey: SourcePreferences.hideUnknownResKey) }
        if let v = p?.preferredAudioOnly { d.set(v, forKey: SourcePreferences.preferredAudioKey) }
        else if resetUnset { d.set(SourcePreferences.defaultPreferredAudioOnly, forKey: SourcePreferences.preferredAudioKey) }
        // Smart Source Selection (Lane A): Prefer words, Avoid behavior, Auto-pick. Per-profile like every
        // filter above, so a SWITCH captures-before-switch (via capturePlayback) and resolves an unset field
        // to SourcePreferences' documented default instead of inheriting the previous profile's value. This
        // is what makes a global avoidBehavior="rank" no longer silently flip a Kids profile's parent-set
        // Avoid words from hard hides to visible demoted rows (the Lane A blocker).
        if let v = p?.preferKeywords { d.set(v, forKey: SourcePreferences.preferKey) }
        else if resetUnset { d.set(SourcePreferences.defaultPreferKeywords, forKey: SourcePreferences.preferKey) }
        if let v = p?.avoidBehavior { d.set(v, forKey: SourcePreferences.avoidBehaviorKey) }
        else if resetUnset { d.set(SourcePreferences.defaultAvoidBehavior, forKey: SourcePreferences.avoidBehaviorKey) }
        if let v = p?.autoPickBest { d.set(v, forKey: SourcePreferences.autoPickBestKey) }
        else if resetUnset { d.set(SourcePreferences.defaultAutoPickBest, forKey: SourcePreferences.autoPickBestKey) }
        // Stream scores embed the preferred audio language (the language demotion) and source-type
        // tier weights, so any flat-key change here must drop the memoized scores. NOTE: the
        // SourcePreferences singleton is re-synced (reload()) only on an actual profile SWITCH
        // (select / adoptRemoteRoster), NOT here. applyPlayback also runs from the capture path
        // (capturePlayback -> update -> applyPlayback), where SourcePreferences is already the
        // source of truth; reloading there would re-fire its @Published didSet and the Settings
        // screens' .onChange(rankingSignature) capture observer, echoing back into capturePlayback.
        StreamRanking.invalidateCaches()
        // Home is per-profile now (it hides this profile's disabled add-ons), so drop the memoized
        // board on every apply. Cheap: rebuildBoardRows recomputes the same rows and re-publishes,
        // so an unchanged set diffs to a no-op in SwiftUI.
        CoreBridge.shared.rebuildBoardRows()
        notifyAddonPreferencesDidChange(profileID: profile.id)
    }

    /// Mirror of captureTheme for playback preferences: Settings and the in-player options write
    /// the flat keys; this folds the result back into the active profile so it survives a switch
    /// and follows the profile across devices. The equality guard stops select()'s own flat-key
    /// writes from echoing back as roster edits.
    func capturePlayback() {
        guard let profile = active else { return }
        var captured = profileCapturingPlayback(profile)
        if nativePlaybackProjectionRepresents(profile), nativePublishedPlayback == currentPlaybackPrefs() {
            // Returning to the unchanged effective projection restores its original nil/inherited
            // native representation; it does not manufacture explicit platform defaults.
            captured.playback = profile.playback; captured.addonPreferences = profile.addonPreferences
        }
        let changed = captured.playback != profile.playback || captured.addonPreferences != profile.addonPreferences
        let reverting = nativePreferenceIsLocalRevert(captured, group: .playback)
        guard nativePreferenceProjectionMatches(CoreBridge.shared.captureNativePlaybackTarget()),
              changed || reverting else { return }
        update(captured, editedPreferenceGroups: [.playback])
    }
    private func profileCapturingPlayback(_ original: UserProfile) -> UserProfile {
        var profile = original
        var now = currentPlaybackPrefs()
        let effective = effectiveAddonRanking(for: profile)
        var preferences = addonPreferences(for: profile)
        if now.sourceTypeOrder != effective.sourceTypeOrder || now.useAddonOrder != effective.useAddonOrder {
            if activeSharesMainAddons {
                var custom = effective
                custom.sourceTypeOrder = now.sourceTypeOrder ?? effective.sourceTypeOrder
                custom.useAddonOrder = now.useAddonOrder ?? effective.useAddonOrder
                preferences.rankingOverride = custom
            }
        }
        // Capturing an outgoing inherited profile must not turn the effective Main values into
        // personal settings. Preserve its stored legacy fields until the viewer makes a real edit.
        if activeSharesMainAddons, preferences.rankingOverride == nil {
            now.sourceTypeOrder = profile.playback?.sourceTypeOrder
            now.useAddonOrder = profile.playback?.useAddonOrder
        } else if !activeSharesMainAddons {
            preferences.rankingOverride = nil // owners keep their established account-ranking fields
        }
        profile.playback = now
        profile.addonPreferences = preferences
        return profile
    }

    // MARK: Per-profile catalog and Discover preferences

    /// The active flat catalog / Discover values as a profile-owned snapshot. Appearance options
    /// deliberately do not appear here: those continue to be device-wide preferences.
    private func currentDiscoveryPrefs() -> ProfileDiscoveryPreferences {
        ProfileDiscoveryPreferencesStore.capture()
    }

    /// Flatten the target profile's discovery state into the existing keys every catalog, TMDB,
    /// and provider caller already reads. A true profile switch clears every missing field so a
    /// new profile starts clean, while sync folds leave unknown old-roster fields untouched.
    private func applyDiscovery(_ profile: UserProfile, resetUnset: Bool = false) {
        let p = profile.discovery
        ProfileDiscoveryPreferencesStore.apply(p, resetUnset: resetUnset)
        // The singleton views cache their @Published copies, and the hub holds region/provider
        // tasks, so merely changing UserDefaults leaves the old viewer visible. ProfileStore also
        // services off-main sync folds, so hop only this observable/UI refresh to the main actor.
        // The flat keys above are already complete before the task is scheduled.
        let appliedProfileID = profile.id
        Task { @MainActor in
            // A late A refresh after A -> B must not cancel/reload B's hub. If the viewer has
            // switched back to A meanwhile, reading the now-current flat keys is correct.
            guard ProfileStore.shared.activeID == appliedProfileID else { return }
            CatalogPreferences.shared.reloadFromDefaults()
            CollectionsHubModel.shared.reloadFromProfilePreferences()
            CoreBridge.shared.rebuildBoardRows()
            NotificationCenter.default.post(name: ContinueWatchingPreferences.changedNote, object: nil)
        }
    }

    /// Fold an active viewer's already-applied discovery choices into its synced roster record.
    /// This intentionally persists without applying again: the flat keys are the source of truth
    /// for the live viewer at capture time, so a second reload would needlessly cancel hub work.
    func captureDiscovery(continueWatchingEdited: Bool = false) {
        guard let activeID,
              let index = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        var now = currentDiscoveryPrefs()
        if continueWatchingEdited { continueWatchingMigration = nil }
        else if let witness = continueWatchingMigration,
                witness.profileID == activeID, witness.target.stillOwnsCurrentContext(core: .shared),
                TraktAuth.storedSessionID == witness.session {
            // Keep the qualified old choice in this same durable edit, not the temporary Local
            // projection used while migration waits. Its acknowledged projection admits it later.
            now.continueWatchingSource = "trakt"
        }
        var profile = profiles[index]
        profile.discovery = now
        if !continueWatchingEdited, nativeDiscoveryProjectionRepresents(profiles[index]), nativePublishedDiscovery == now {
            profile.discovery = profiles[index].discovery
        }
        let reverting = nativePreferenceIsLocalRevert(profile, group: .discovery)
        guard nativePreferenceProjectionMatches(CoreBridge.shared.captureNativePlaybackTarget()),
              continueWatchingEdited || profiles[index].discovery != profile.discovery || reverting else { return }
        update(profile, editedPreferenceGroups: [.discovery])
    }

    // MARK: Persistence

    /// First run after the upgrade: wrap the existing single account in a profile so nothing about
    /// the current setup changes until the user adds a second one.
    private func migrateFromSingleAccount() {
        let email = UserDefaults.standard.string(forKey: "stremiox.email")
        let name = email.flatMap { $0.split(separator: "@").first.map(String.init) }?.capitalized ?? "Main"
        let first = UserProfile(id: UserProfile.ownerID, name: name, avatar: "🍿",
                                accentID: ThemeManager.shared.accentID,
                                oled: ThemeManager.shared.oled,
                                textScale: ThemeManager.shared.textScale,
                                usesOwnAccount: false, email: email, isOwner: true)
        profiles = [first]
        activeID = first.id
        persist(touch: false)   // migration isn't an edit; don't race a remote roster pull
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let list = try? JSONDecoder().decode([UserProfile].self, from: data) {
            profiles = list
        }
        if let raw = UserDefaults.standard.string(forKey: Self.activeKey) {
            activeID = UUID(uuidString: raw)
        }
    }

    /// `touch` marks a real roster edit (add/update/remove): it bumps the local modification time
    /// and schedules a push, so the roster follows the account to other devices.
    /// One-time migration: rosters from before PIN hashing carry raw digits;
    /// replace them with salted hashes on first load.
    private func hashLegacyPins() {
        var changed = false
        for i in profiles.indices {
            if let raw = profiles[i].pin, !raw.isEmpty, !raw.hasPrefix("sha256:") {
                profiles[i].pin = UserProfile.pinHash(raw, profileID: profiles[i].id)
                changed = true
            }
        }
        if changed { persist(touch: false) }
    }

    private func persist(touch: Bool = true) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        let writeRosterAndActive: @MainActor @Sendable () -> Void = {
            UserDefaults.standard.set(data, forKey: Self.listKey)
            UserDefaults.standard.set(self.activeID?.uuidString, forKey: Self.activeKey)
        }
        if touch && !applyingProfileEdits {
            // A genuine local edit: write normally so the global UserDefaults observer arms an auto-push and
            // this change syncs to the account + other devices.
            writeRosterAndActive()
            UserDefaults.standard.set(ProfileRosterSyncPolicy.nextLocalClock(
                now: Date().timeIntervalSince1970, prior: rosterModified.timeIntervalSince1970), forKey: Self.modifiedKey)
            // Selection can immediately perform suppressed housekeeping before defaults notifications
            // drain. Protect this real edit synchronously rather than losing its dirty mark on rebaseline.
            VortXSyncManager.localRosterDidPersist()
            schedulePushRoster()
        } else {
            // Routine housekeeping (normalizeOwner re-key, legacy migrations, per-device selection, tombstone
            // prune, roster merge): explicitly "no push". The writes still hit UserDefaults and would fire the
            // global didChangeNotification observer in VortXSyncManager, arming hasPendingPush even though this
            // is not a user edit. Beta 8 added a normalizeOwner re-key on every launch (persist(touch:false)),
            // which kept hasPendingPush ~always true and starved the receiving device's syncDown guard so peer
            // settings never applied. Route these writes through the suppression window so they do NOT arm a
            // push. Genuine edits (touch:true) above are never suppressed, so real toggles still sync.
            VortXSyncManager.suppressHousekeeping(writeRosterAndActive)
        }
    }

    // MARK: Delete tombstones (durable cross-device delete propagation)

    private func loadDeletedTombstones() {
        deletedProfileIDs = Set(UserDefaults.standard.stringArray(forKey: Self.deletedKey) ?? [])
    }

    private func saveDeletedTombstones() {
        UserDefaults.standard.set(Array(deletedProfileIDs), forKey: Self.deletedKey)
    }

    /// Record a profile deletion so it sticks across devices. NEVER tombstones the owner (it always
    /// exists, so a stray tombstone there would erase the account owner). Idempotent.
    private func tombstone(_ id: UUID) {
        guard id != UserProfile.ownerID else { return }
        let key = id.uuidString
        guard !deletedProfileIDs.contains(key) else { return }
        deletedProfileIDs.insert(key)
        saveDeletedTombstones()
        removeDeletedSourceBadgeChoices()
    }

    /// Fold incoming tombstones (from another device's doc.vortx.deletedProfiles) into the local set,
    /// dropping the owner id defensively. Returns true when the set changed (so callers can prune the
    /// live roster of any now-tombstoned profile). The union means a tombstone propagates everywhere.
    ///
    /// This is the single INGEST chokepoint for ids that arrive as strings from a doc, so it normalizes here
    /// rather than at each call site (#145 M6). Mirrors Android `mergeDeletedTombstones`, which normalizes the
    /// same way. Without it, a foreign-cased id passes the owner filter, is stored in a set that
    /// `pruneTombstonedProfiles` matches against uppercase `uuidString`, and so never prunes: the tombstone
    /// lands but the deleted profile stays on screen. See `UserProfile.normalizeID`.
    @discardableResult
    func mergeDeletedTombstones(_ incoming: [String]) -> Bool {
        let add = incoming.map { UserProfile.normalizeID($0) }
            .filter { $0 != UserProfile.ownerID.uuidString && !deletedProfileIDs.contains($0) }
        guard !add.isEmpty else { return false }
        deletedProfileIDs.formUnion(add)
        saveDeletedTombstones()
        pruneTombstonedProfiles()
        return true
    }

    static var sourceBadgeOwnerPrefix: String {
        SourceBadgeChoice.ownerPrefix(CredentialScopeRegistry.shared.currentNamespace())
    }

    var sourceBadgeViewer: SourceBadgeViewer? {
        guard let active else { return nil }
        let owner = CredentialScopeRegistry.shared.ownerMark()
        let sync = VortXSyncManager.shared
        guard sync.accountRestoreState != .restoring, sync.accountRestoreState != .failed else { return nil }
        switch owner.scope {
        case .signedOutDevice:
            guard !sync.isSignedIn, sync.account == nil else { return nil }
        case .account(let id):
            guard sync.isSignedIn, sync.account?.id == id.uuidString.lowercased() else { return nil }
        }
        return SourceBadgeViewer(profile: active.id.uuidString, prefix: SourceBadgeChoice.ownerPrefix(owner.scope.storageNamespace),
                                 epoch: owner.epoch)
    }

    /// Older files can predate a confirmed deletion. An absent profile alone
    /// is never a reason to discard its badge choices.
    func removeDeletedSourceBadgeChoices() {
        let restored = UserDefaults.standard.stringArray(forKey: Self.deletedKey) ?? []
        let deleted = deletedProfileIDs.union(restored).filter { UUID(uuidString: $0) != UserProfile.ownerID }
        let prefix = Self.sourceBadgeOwnerPrefix
        SourceBadgeChoice.removeDeleted(deleted, prefix: prefix)
        ContentAdvisoryMemory.removeDeleted(deleted)
        RecommendationFeedback.shared.removeDeleted(deleted)
        SceneCareAccess.forget(deleted)
        for id in deleted {
            if let profile = UUID(uuidString: id) {
                UserDefaults.standard.removeObject(forKey: "vortx.streams.shortlist.v1." + profile.uuidString + "." + prefix)
                CaptionLookStorage.removeFonts(profileID: profile)
            }
            UserDefaults.standard.removeObject(forKey: SourceFocus.keyPrefix + prefix + id)
            UserDefaults.standard.removeObject(forKey: SubtitleStyle.Local.prefix + prefix + id)
            LocalThemeFile.remove(viewerKey: prefix + id)
            SimpleViewVisit.remove(viewerKey: prefix + id)
            PlayerShortcutVisit.remove(viewerKey: prefix + id)
            SeriesMixBook.purge(viewer: prefix + id)
        }
    }

    /// Remove any live profile whose id is tombstoned (the owner is never tombstoned, so it is safe).
    /// touch: false so a prune driven by a sync-down never schedules a redundant push.
    private func pruneTombstonedProfiles() {
        removeDeletedSourceBadgeChoices()
        let before = profiles
        profiles.removeAll { deletedProfileIDs.contains($0.id.uuidString) && !$0.isOwner }
        guard profiles != before else { return }
        if activeID == nil || !profiles.contains(where: { $0.id == activeID }) {
            activeID = profiles.first?.id
        }
        if let active {
            applyTheme(active)
            applyPlayback(active)
            applyDiscovery(active)
        }
        persist(touch: false)
        loadWatchCache()
    }

    /// Apply the LOCAL delete tombstones to the live roster. Called by VortXSyncManager after EVERY sync pull,
    /// so a profile this device just deleted is removed again even when the pulled doc PREDATES the tombstone
    /// reaching the cloud (the resurrect-after-delete window: a pull lands the account's old roster back
    /// between the delete and its debounced push). The local tombstone set is the durable authority, so
    /// applying it on every pull closes that window. Idempotent; never touches the owner.
    func applyLocalTombstones() { pruneTombstonedProfiles() }

    // MARK: Roster sync (the profile list follows the primary account across devices)

    /// Launch reconciliation for the roster + overlay watch. VortX (doc.vortx.*) is authoritative, so this
    /// no longer reads the Stremio datastore as the source of truth on the normal path. It does three things:
    ///   1. Inspects historical libraryItem records FIRST, without rewriting them. Preserved history with
    ///      only a UUID is not automatically adopted into the current account's local cache; unresolved
    ///      records produce an owner-scoped safe-recovery notice instead.
    ///   2. Imports the legacy Stremio roster + overlay watch into the VortX account ONCE per account, then
    ///      never reads Stremio for them again on the default path (VortX is authoritative thereafter).
    ///   3. Keeps the legacy two-way Stremio sync alive ONLY while the opt-in "also sync to Stremio" mirror
    ///      is on. By default the roster + overlays stay fresh through the VortX realtime syncDown / poll.
    func bootstrapSync() {
        return // Native imports use authenticated account-qualified source receipts, never this legacy repair.
    }

    /// ONE-TIME migration of the legacy Stremio-datastore roster + per-profile overlay watch history into the
    /// VortX account, so doc.vortx.* becomes the source of truth. Reuses the existing Stremio transport for the
    /// READ only. Folds both classes NON-DESTRUCTIVELY: the roster is UNIONed (never shrinks, never drops a
    /// local-only or Stremio-only profile) and each overlay is merged last-writer-wins per title (unioning
    /// watched episodes), so a re-run can never lose a profile or a watch record. Then pushes the merged state
    /// to VortX and, only once the VortX copy is confirmed (or there is no VortX account to import into yet),
    /// stamps the per-account flag so it runs exactly once. The order is the data-safety rule: never mark the
    /// import done while the data still lives only in Stremio.
    private func importProfilesFromStremio(authKey: String) async {
        // ORDER AFTER A VORTX PULL FIRST. On a reinstall the local delete-tombstone set is empty until a pull
        // folds it, so pushing before folding could emit a doc that OMITS deletedProfiles and let a peer that
        // still holds a deleted profile re-seed it into the cloud roster (the sync-wound resurrection). Pull
        // first so the account's roster and its profile tombstones are folded into the local store before we
        // merge Stremio in and push. Plain (not forced) so a genuine local edit made in the first seconds
        // after launch, which arms a pending push, still defers this pull instead of being clobbered.
        await VortXSyncManager.shared.syncDown()
        // Read the legacy Stremio roster (do not merge yet: the overlays are folded first, below).
        let remoteRoster = await ProfileSync.fetchRoster(authKey: authKey)
        // Per-profile overlay watch, folded BEFORE the roster merge (last writer wins per title). Two reasons
        // for the ordering: (1) collapseEmptyDuplicateSecondaries runs inside mergeInRoster and decides
        // "empty" by reading the watch cache, so folding overlays first means a just-imported same-name
        // secondary that HAS history is seen as history-bearing and is never dropped as an empty duplicate;
        // (2) engine-backed (owner / own-account) profiles are skipped, since their history is the account
        // library and applyRemoteOverlay refuses them anyway (the per-profile invariant). Reading the remote
        // roster's own flags avoids depending on whether the profile is merged locally yet.
        let overlayIDs = (remoteRoster?.profiles ?? []).filter { !$0.usesEngineHistory }.map(\.id)
        for id in overlayIDs {
            guard let remote = await ProfileSync.fetchWatch(profileID: id, authKey: authKey),
                  !remote.isEmpty else { continue }
            await MainActor.run { self.applyRemoteOverlay(profileID: id, entries: remote) }
        }
        // Roster: ADDITIVE union (incomingModified: nil). VortX is authoritative, so a shared profile keeps
        // its VortX-owned fields (name, PIN, avatar, playback, isKids, disabledAddons) and Stremio only
        // APPENDS profiles it alone has. Passing Stremio's real mtime here would let a stale frozen-Stremio
        // record win a shared id wholesale and roll back a field the user changed on the new build, then
        // propagate that revert on push. This matches every other mergeInRoster caller (all pass nil).
        if let remoteRoster {
            await MainActor.run { self.mergeInRoster(remoteRoster.profiles, incomingModified: nil) }
        }
        // Fold complete: push the merged roster + overlays into the VortX account so doc.vortx.* owns them.
        // pushThisDevice() is syncUp(): it read-merges onto a freshly pulled account base (never clobbers
        // another surface's keys, and vortxSummary unions the account's profile tombstones so the push can
        // never shrink them) and reports whether the write landed.
        let pushed = await VortXSyncManager.shared.pushThisDevice()
        // STAMP THE FLAG ONLY once the VortX copy is confirmed, so the import is never marked done while the
        // data lives only in Stremio. If there is no VortX account yet, there is nothing to confirm and
        // nothing to strand (the data is already folded into the LOCAL store, and a later VortX sign-in pushes
        // it up), so stamping is safe. A failed push while signed in leaves the flag unset, so the import
        // retries next launch (idempotent), never leaving the Stremio data un-migrated.
        let signedIntoVortx = await MainActor.run { VortXSyncManager.shared.isSignedIn }
        if pushed || !signedIntoVortx {
            Self.markStremioImportDone(authKey: authKey)
        }
    }

    /// OPT-IN legacy Stremio roster sync (two-way), reached only when the user turns on "also sync to
    /// Stremio". Mirrors the pre-independence behavior: adopt the account's roster when it is newer, else push
    /// this device's roster to the Stremio datastore so the two stay in step for a user who keeps the mirror on.
    private func syncRosterWithStremio(authKey: String) async {
        if let remote = await ProfileSync.fetchRoster(authKey: authKey) {
            let localModified = Date(timeIntervalSince1970:
                UserDefaults.standard.double(forKey: Self.modifiedKey))
            if remote.mtime > localModified {
                await MainActor.run { self.adoptRemoteRoster(remote.profiles) }
            } else if localModified > remote.mtime {
                await ProfileSync.pushRoster(self.profiles, authKey: authKey)
            }
        } else if !profiles.isEmpty {
            await ProfileSync.pushRoster(profiles, authKey: authKey)   // first device seeds the roster
        }
    }

    /// One-time rescue of overlay history written through the old (poisonous) transport: merge it
    /// into each profile's local cache, then push it through the new transport on the next change.
    private func migrateSalvagedWatch(_ salvaged: [String: String]) {
        for profile in profiles {
            guard let payload = salvaged[ProfileSync.salvagedWatchKey(for: profile.id)],
                  let entries = ProfileSync.decodeWatchPayload(payload), !entries.isEmpty else { continue }
            var cached: [String: WatchEntry] = [:]
            if let data = UserDefaults.standard.data(forKey: Self.watchCacheKey(profile.id)),
               let existing = try? JSONDecoder().decode([String: WatchEntry].self, from: data) {
                cached = existing
            }
            for (metaId, entry) in entries where (cached[metaId]?.lastWatched ?? "") < entry.lastWatched {
                cached[metaId] = entry
            }
            if let data = try? JSONEncoder().encode(cached) {
                UserDefaults.standard.set(data, forKey: Self.watchCacheKey(profile.id))
            }
            if profile.id == activeID, !profile.usesEngineHistory { watch = cached }
        }
    }

    private func adoptRemoteRoster(_ remote: [UserProfile]) {
        profiles = remote
        normalizeOwner()
        if !profiles.contains(where: { $0.id == activeID }) { activeID = profiles.first?.id }
        if let active {
            applyTheme(active)
            applyPlayback(active)
            applyDiscovery(active)
            SourcePreferences.shared.reload()   // re-sync the singleton's @Published order on adopt
            SourcePinStore.shared.reload()
        }
        persist(touch: false)
        loadWatchCache()
    }

    /// Apply a roster that a VortX account sync just restored into UserDefaults (SettingsBackup.restore)
    /// to the LIVE store, so another device's profile changes appear WITHOUT a relaunch. This is the fix
    /// for "use account data did nothing" and the cross-device ping-pong: previously the synced defaults
    /// were written but the in-memory roster never re-read, so the device kept (and re-pushed) its own.
    /// Mirrors adoptRemoteRoster, but reads the restored defaults and KEEPS this device's active selection
    /// (selection is per-device, not synced). Never schedules a push (touch: false), so it cannot loop.
    func reloadFromDefaults() {
        guard let data = UserDefaults.standard.data(forKey: Self.listKey),
              let list = try? JSONDecoder().decode([UserProfile].self, from: data) else { return }
        let keepActive = activeID
        profiles = list
        normalizeOwner()
        if let keepActive, profiles.contains(where: { $0.id == keepActive }) {
            activeID = keepActive
        } else if !profiles.contains(where: { $0.id == activeID }) {
            activeID = profiles.first?.id
        }
        if let active {
            applyTheme(active)
            applyPlayback(active)
            applyDiscovery(active)
            SourcePreferences.shared.reload()
            SourcePinStore.shared.reload()
        }
        persist(touch: false)
        loadWatchCache()
    }

    /// The owner profile can never be an own-account profile; scrub the flag wherever a roster
    /// comes from (old build, remote sync) so no device ends up reading an empty token slot.
    private func normalizeOwner() {
        for index in profiles.indices where profiles[index].isOwner {
            profiles[index].usesOwnAccount = false
        }
        // The owner is a singleton: one account, one owner profile, with a STABLE id (UserProfile.ownerID).
        // A restore/merge can leave more than one (the account owner adopted alongside a leftover local
        // placeholder minted with a random id: the duplicate-"Main" bug). Collapse to ONE,
        // direction-independently. Keep the genuine account owner, identified by its account email (the
        // placeholder default is created with a nil email and the name "Main"; the account owner carries
        // the email). The duplicate owners are DROPPED, not demoted: an owner reads the account/engine
        // history and carries no private watch overlay, so a clone has nothing unique to lose, and dropping
        // it is what finally removes the leftover "Main" the owner kept seeing. Secondaries are never owners
        // and are never touched here, so the union's "never silently drop a profile with its own history"
        // guarantee is preserved.
        let owners = profiles.indices.filter { profiles[$0].isOwner }
        guard let firstOwner = owners.first else { return }
        let signedInEmail = UserDefaults.standard.string(forKey: "stremiox.email")
        let keep = owners.first(where: { signedInEmail != nil && !signedInEmail!.isEmpty && profiles[$0].email == signedInEmail })
            ?? owners.first(where: { !(profiles[$0].email ?? "").isEmpty })
            ?? owners.first(where: { profiles[$0].id == activeID })
            ?? firstOwner
        let keepID = profiles[keep].id
        if owners.count > 1 {
            let dropIDs = Set(owners.filter { profiles[$0].id != keepID }.map { profiles[$0].id })
            profiles.removeAll { $0.isOwner && dropIDs.contains($0.id) }
            if let a = activeID, dropIDs.contains(a) { activeID = keepID }
        }
        // Re-key the surviving owner onto the stable owner id so every device converges and future merges
        // dedupe by id. Skip if the owner carries a parental PIN (its hash is salted with the current id,
        // so re-keying would silently break the PIN) or if some other profile already holds the stable id
        // (avoid an id collision). The drop above already removes the duplicate even without re-keying.
        if let idx = profiles.firstIndex(where: { $0.isOwner }),
           profiles[idx].id != UserProfile.ownerID,
           !(profiles[idx].hasPin),
           !profiles.contains(where: { $0.id == UserProfile.ownerID && !$0.isOwner }) {
            let old = profiles[idx].id
            profiles[idx].id = UserProfile.ownerID
            if activeID == old { activeID = UserProfile.ownerID }
        }
        collapseEmptyDuplicateSecondaries()
        // Freeze only evidence of legacy customization once, before a later Main edit can make an
        // old equal snapshot look like a personal override. An empty object is a durable migration marker.
        let inherited = ownerAddonRanking
        for index in profiles.indices where profiles[index].addonPreferences == nil {
            let profile = profiles[index]
            profiles[index].addonPreferences = ProfileAddonPreferencesPolicy.migrated(
                legacyDisabled: profile.disabledAddons, legacyTypes: profile.playback?.sourceTypeOrder,
                legacyUseOrder: profile.playback?.useAddonOrder, inheritedRanking: inherited)
        }
    }

    /// Collapse ACCIDENTAL duplicate secondaries: when two or more non-owner profiles share the same name
    /// (trimmed, case-insensitive), an EMPTY one (no watch overlay) is almost always a cross-device sync
    /// artifact, the same person's profile re-created with a fresh UUID on another device, so the union keeps
    /// both and the user sees a second "Alex" that a delete cannot clear (its twin keeps coming back). Drop
    /// AND tombstone the empty duplicate when a same-name profile is already kept, so it never returns. A
    /// profile that carries its OWN watch history is NEVER auto-removed, so a genuine same-name conflict is
    /// left for the user to resolve and no history is ever lost.
    private func collapseEmptyDuplicateSecondaries() {
        let secondaries = profiles.filter { !$0.isOwner }
        guard secondaries.count > 1 else { return }
        func nameKey(_ p: UserProfile) -> String { p.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        func hasHistory(_ id: UUID) -> Bool {
            guard let d = UserDefaults.standard.data(forKey: Self.watchCacheKey(id)),
                  let m = try? JSONDecoder().decode([String: WatchEntry].self, from: d) else { return false }
            return !m.isEmpty
        }
        // History-bearing profiles sort first so they are always the kept one for their name; the rest sort
        // deterministically. Then, per name, keep the first and drop only the EMPTY duplicates.
        let ordered = secondaries.sorted {
            hasHistory($0.id) != hasHistory($1.id) ? hasHistory($0.id) : $0.id.uuidString < $1.id.uuidString
        }
        var keptNames = Set<String>()
        var dropIDs = Set<UUID>()
        for p in ordered {
            let k = nameKey(p)
            if k.isEmpty { continue }
            if keptNames.contains(k) {
                if !hasHistory(p.id) { dropIDs.insert(p.id) }   // empty same-name dup: safe to remove
            } else {
                keptNames.insert(k)
            }
        }
        guard !dropIDs.isEmpty else { return }
        for id in dropIDs { tombstone(id) }                      // durable: never resurrects via the union-merge
        profiles.removeAll { dropIDs.contains($0.id) }
        if let a = activeID, dropIDs.contains(a) { activeID = profiles.first?.id }
    }

    // MARK: Roster merge (UNION by id, so cross-device sync never silently drops a profile)

    /// The roster-level modification time this device last recorded (a `persist(touch:true)` stamp).
    /// Used as the tiebreaker when the SAME profile id exists on both sides of a merge.
    var rosterModified: Date {
        Date(timeIntervalSince1970: ProfileRosterSyncPolicy.validClock(
            UserDefaults.standard.object(forKey: Self.modifiedKey)) ?? 0)
    }

    /// Whether `incoming` is a genuinely different roster from the live one, compared by the SET of
    /// profile ids (the symmetric difference). Drives the explicit "Sync now" conflict prompt: if the
    /// id sets match, there is nothing to ask about and the sync can proceed silently.
    func rosterDiffers(from incoming: [UserProfile]) -> Bool {
        Set(profiles.map(\.id)) != Set(incoming.map(\.id))
    }

    /// UNION the live roster with `incoming` by profile `id`. The core safety guarantee for
    /// cross-device sync: a profile present on only ONE side is ALWAYS kept, so a cloud blob carrying
    /// fewer profiles can never delete a richer local roster (the data-loss bug), and a fewer-profile
    /// local roster can never shrink the cloud (see VortXSyncManager.syncUp).
    ///
    /// For an id present on BOTH sides we keep one deterministically: prefer the side whose roster
    /// `modifiedKey` is newer (`incomingModified` vs this device's `rosterModified`); when that cannot
    /// decide (older rosters carry no stamp, so both read 0), prefer the LOCAL copy. Either way the id
    /// is retained; only its fields are chosen.
    ///
    /// Per-profile watch overlays are NOT touched here: a unioned-back profile keeps its own
    /// `watchCacheKey(id)` cache (SettingsBackup.restore only ever SETS keys, it never deletes one),
    /// so re-adding a profile preserves its Continue Watching / library overlay.
    ///
    /// Explicit deletion tombstones are subtracted after the union; absence alone never means delete.
    func mergeInRoster(_ incoming: [UserProfile], incomingModified: Date? = nil) {
        guard !incoming.isEmpty else { return }
        let clock = ProfileRosterSyncPolicy.clockDecision(local: rosterModified.timeIntervalSince1970,
            incoming: incomingModified?.timeIntervalSince1970)
        let preferIncoming = clock.preferIncoming

        // Owner-singleton is enforced by normalizeOwner() AFTER the union below, direction-independently.
        // We intentionally do NOT drop an owner here. The earlier direction-sensitive drop assumed
        // `incoming` was always the account roster, but on the "use online account data" path `incoming`
        // is the LOCAL placeholder and `profiles` is the account roster, so the drop deleted the REAL
        // account owner (data loss). The union keeps BOTH owners; normalizeOwner then keeps the account
        // owner (the one carrying the account email) and demotes the leftover to a deletable shared profile.
        let localRoster = profiles

        // Start from the live order, then append any ids that exist only in the incoming roster, so
        // the union keeps every profile from both sides and preserves a stable, local-first ordering.
        var merged = ProfileRosterSyncPolicy.union(local: localRoster, incoming: incoming,
                                                   preferIncoming: preferIncoming) { local, remote in
            // Fresh-install owner-clobber guard (tightly scoped). A just-reinstalled device restores its
            // session from the Keychain but its roster is still the un-hydrated placeholder owner that
            // migrateFromSingleAccount mints on a fresh install: the FIXED owner id, name exactly "Main",
            // and a nil email. If this device's local owner still carries that EXACT placeholder signature
            // while the incoming (cloud) owner has been hydrated (a real, non-"Main" name OR a real email),
            // adopt the incoming owner even when the local roster looks "newer", so the reinstalled device
            // shows the real profile immediately instead of serializing its default "Main" back up.
            // Scoped to the owner id AND the exact default signature (name == "Main" AND email == nil), so it
            // can NEVER override a real rename: a "Main" the user kept still carries a bound account email and
            // fails the empty-email check, and any profile the user actually renamed fails name == "Main". In
            // both of those cases preferIncoming still governs the record, unchanged. The empty-email check
            // covers both a wiped (nil) and a blanked ("") email so a reinstalled placeholder is caught either way.
            local.id == UserProfile.ownerID && local.name == "Main" && (local.email ?? "").isEmpty
                && (remote.name != "Main" || !(remote.email ?? "").isEmpty)
        }

        // SUBTRACT delete tombstones from the union: a profile the user deleted must NOT come back, even
        // if a peer device (or the pre-delete cloud blob) still carries it. The owner is never tombstoned,
        // so this can never remove the account owner.
        merged.removeAll { deletedProfileIDs.contains($0.id.uuidString) && !$0.isOwner }

        // Equal payloads still adopt the peer watermark. Otherwise a later local edit/push can
        // publish an older clock and undo an already-received profile update. This is not a user edit.
        if clock.watermark > rosterModified.timeIntervalSince1970 {
            VortXSyncManager.suppressHousekeeping {
                UserDefaults.standard.set(clock.watermark, forKey: Self.modifiedKey)
            }
        }
        // No change once the ids and chosen fields already match: skip the write so this never loops
        // (reloadFromDefaults / syncDown call into here on the foreground/auto path).
        guard merged != profiles else { return }
        profiles = merged
        normalizeOwner()
        if activeID == nil || !profiles.contains(where: { $0.id == activeID }) {
            activeID = profiles.first?.id
        }
        if let active {
            applyTheme(active)
            applyPlayback(active)
            applyDiscovery(active)
            SourcePreferences.shared.reload()
            SourcePinStore.shared.reload()
        }
        persist(touch: false)   // a merge is not a local edit; never schedule a push from here
        loadWatchCache()
    }

    private func schedulePushRoster() {
        return // The native account carrier owns roster changes; never mirror via the global legacy token.
    }

    // MARK: Watch overlay (a non-owner profile's own history, synced through the account)

    /// Continue Watching for the active overlay profile, newest first. Mirrors the account rail's
    /// rules: anything actually watched stays; a finished MOVIE leaves (a series continues with
    /// the next episode).
    var cwItems: [CoreCWItem] {
        var dated: [(lastWatched: String, item: CoreCWItem)] = []
        for (metaId, entry) in watch {
            // A finished MOVIE leaves Continue Watching. Two finish signals: the movie's OWN id marked
            // watched (markWatched/setWatched append it; finishedWatching then zeroes the offset, so without
            // this a watched movie stays pinned forever by the watchedVideoIds keep-rule below), OR a near-end
            // offset. A series is unaffected: its keep-signal is EPISODE ids, never the series metaId, so it
            // rolls forward to the next episode as before. (libraryItems keeps finished movies; this is cwItems.)
            let usesSeriesLifecycle = EpisodePlaybackIdentity.usesSeriesLifecycle(type: entry.type)
            if !usesSeriesLifecycle,
               entry.watchedVideoIds.contains(metaId)
                || (entry.durationMs > 0 && Double(entry.timeOffsetMs) >= Double(entry.durationMs) * 0.95) { continue }
            guard entry.timeOffsetMs > 0 || !entry.watchedVideoIds.isEmpty else { continue }
            let item = CoreCWItem(id: metaId, type: entry.type, name: entry.name, poster: entry.poster,
                                  state: CoreLibState(timeOffset: Double(entry.timeOffsetMs),
                                                      duration: Double(entry.durationMs),
                                                      videoId: entry.videoId,
                                                      lastWatched: entry.lastWatched))
            dated.append((entry.lastWatched, item))
        }
        let ordered = dated.sorted {
            if $0.lastWatched != $1.lastWatched { return $0.lastWatched > $1.lastWatched }
            let lhs = $0.item.id.lowercased()
            let rhs = $1.item.id.lowercased()
            if lhs != rhs { return lhs < rhs }
            return $0.item.id < $1.item.id
        }
        let unique = ContinueWatchingDedupe.fold(ordered) {
            .init(
                id: $0.item.id,
                type: $0.item.type,
                aliases: [$0.item.state.videoId].compactMap { $0 },
                hasValidProgress: $0.item.state.timeOffset.isFinite && $0.item.state.timeOffset > 0
                    && $0.item.state.duration.isFinite && $0.item.state.duration > 0
            )
        }
        return unique.map(\.item) // the selected range is applied once by HomeContinueWatchingSelection
    }

    /// The active overlay profile's full Library: EVERY title it has watched, newest first. Unlike
    /// cwItems it keeps finished movies and titles with no progress yet, so it reads as a "saved
    /// titles" library rather than a Continue Watching rail. Built exactly like cwItems otherwise.
    var libraryItems: [CoreCWItem] {
        var dated: [(lastWatched: String, item: CoreCWItem)] = []
        for (metaId, entry) in watch {
            let item = CoreCWItem(id: metaId, type: entry.type, name: entry.name, poster: entry.poster,
                                  state: CoreLibState(timeOffset: Double(entry.timeOffsetMs),
                                                      duration: Double(entry.durationMs),
                                                      videoId: entry.videoId))
            dated.append((entry.lastWatched, item))
        }
        return dated.sorted { $0.lastWatched > $1.lastWatched }.map(\.item)
    }

    /// Player progress for an overlay profile (the StremioAccount/CoreBridge layers route here
    /// when the active profile keeps its own history).
    func recordProgress(meta: PlaybackMeta, positionSeconds: Double, durationSeconds: Double) {
        guard durationSeconds > 0 else { return }
        var entry = watch[meta.libraryId] ?? WatchEntry(
            videoId: meta.videoId, timeOffsetMs: 0, durationMs: 0, lastWatched: "",
            name: meta.name, type: meta.type, poster: meta.poster)
        entry.videoId = meta.videoId
        entry.timeOffsetMs = Int((positionSeconds * 1000).rounded())
        entry.durationMs = Int((durationSeconds * 1000).rounded())
        entry.lastWatched = Self.isoNow()
        entry.name = meta.name
        entry.poster = meta.poster ?? entry.poster
        watch[meta.libraryId] = entry
        reconcileWatchRemovals(profileID: activeID, entries: &watch)
        scheduleWatchCacheSave()
        schedulePushWatch()
    }

    /// Apply a player callback to the profile that started playback. The normal public methods below
    /// intentionally use the active in-memory overlay; player callbacks cannot, because a profile switch
    /// may happen while an AV/mpv callback or account request is still in flight.
    private func mutateOverlayWatch(
        profileID: UUID,
        clearingRemovalForExplicitAdd metaID: String? = nil,
        _ body: (inout [String: WatchEntry]) -> Void
    ) {
        guard let profile = profiles.first(where: { $0.id == profileID }), !profile.usesEngineHistory else { return }
        if activeID == profileID {
            let before = watch
            body(&watch)
            let tombstoneChanged = metaID.map {
                clearWatchRemovalForExplicitAdd(metaID: $0, profileID: profileID, entries: watch)
            } ?? false
            guard watch != before || tombstoneChanged else { return }
            reconcileWatchRemovals(profileID: profileID, entries: &watch)
            saveWatchCache()
            schedulePushWatch()
            return
        }
        let initialEntries = PlaybackMutationOwnershipPolicy.overlayEntries(
            from: UserDefaults.standard.data(forKey: Self.watchCacheKey(profileID)), as: WatchEntry.self)
        var entries = initialEntries
        body(&entries)
        let tombstoneChanged = metaID.map {
            clearWatchRemovalForExplicitAdd(metaID: $0, profileID: profileID, entries: entries)
        } ?? false
        guard entries != initialEntries || tombstoneChanged else { return }
        reconcileWatchRemovals(profileID: profileID, entries: &entries)
        guard let encoded = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(encoded, forKey: Self.watchCacheKey(profileID))
        // `VortXSyncManager` serializes the complete per-profile envelope, including inactive
        // cache keys. Scheduling it now is durable; waiting for this profile to be selected again
        // could strand a callback if the user never returns to it.
        Task { @MainActor in
            VortXSyncManager.shared.requestSyncSoon()
        }
    }

    func recordProgress(meta: PlaybackMeta, positionSeconds: Double, durationSeconds: Double, profileID: UUID) {
        guard durationSeconds > 0 else { return }
        mutateOverlayWatch(profileID: profileID) { entries in
            var entry = entries[meta.libraryId] ?? WatchEntry(
                videoId: meta.videoId, timeOffsetMs: 0, durationMs: 0, lastWatched: "",
                name: meta.name, type: meta.type, poster: meta.poster)
            entry.videoId = meta.videoId
            entry.timeOffsetMs = Int((positionSeconds * 1000).rounded())
            entry.durationMs = Int((durationSeconds * 1000).rounded())
            entry.lastWatched = Self.isoNow()
            entry.name = meta.name
            entry.poster = meta.poster ?? entry.poster
            entries[meta.libraryId] = entry
        }
    }

    /// Saved resume position in seconds (0 = start fresh); series only resume the same episode.
    func resumeOffset(for meta: PlaybackMeta) -> Double {
        // A missing native position must never borrow the old on-device overlay.
        guard !CoreBridge.shared.usesNativeProfileState, let entry = watch[meta.libraryId] else { return 0 }
        if EpisodePlaybackIdentity.savedResumeTargetsDifferentEpisode(
            usesSeriesLifecycle: meta.usesSeriesLifecycle,
            savedVideoID: entry.videoId,
            requestedVideoID: meta.videoId
        ) { return 0 }
        return entry.timeOffsetMs > 0 ? Double(entry.timeOffsetMs) / 1000 : 0
    }

    /// Episode ids the active overlay profile has watched for a title; drives the
    /// detail page's per-profile ticks.
    func watchedVideoIds(forMeta metaId: String) -> Set<String> {
        return Set((try? CoreBridge.shared.nativePlaybackSnapshot()?["watchedVideoIdsByTitle"]?[metaId]?.decode([String].self)) ?? [])
    }

    /// Bulk watched toggle for the detail page's episode, season, and whole-series
    /// menus on overlay profiles. Engine profiles never come through here.
    func setWatched(_ isWatched: Bool, metaId: String, videoIds: [String],
                    name: String, type: String, poster: String?) {
        guard !videoIds.isEmpty, let profileID = activeID else { return }
        mutateOverlayWatch(profileID: profileID) { entries in
            var entry = entries[metaId] ?? WatchEntry(
                videoId: nil, timeOffsetMs: 0, durationMs: 0, lastWatched: "",
                name: name, type: type, poster: poster)
            let previous = Set(entry.watchedVideoIds)
            if isWatched {
                for id in videoIds where !entry.watchedVideoIds.contains(id) { entry.watchedVideoIds.append(id) }
                var marked = entry.markedAt ?? [:]
                let unmarked = entry.unmarkedAt ?? [:]
                for id in videoIds {
                    marked[id] = Self.nextWatchMutationClock(markedAt: marked[id], unmarkedAt: unmarked[id])
                }
                entry.markedAt = marked
            }
            else {
                entry.watchedVideoIds.removeAll { videoIds.contains($0) }
                var unmarked = entry.unmarkedAt ?? [:]
                let marked = entry.markedAt ?? [:]
                for id in videoIds {
                    unmarked[id] = Self.nextWatchMutationClock(markedAt: marked[id], unmarkedAt: unmarked[id])
                }
                entry.unmarkedAt = unmarked
            }
            // A user explicitly unwatching an already-absent id still needs a false operation
            // clock, otherwise a delayed peer mark can resurrect it.
            guard Set(entry.watchedVideoIds) != previous || !isWatched else { return }
            entry.lastWatched = Self.isoNow()
            if !name.isEmpty { entry.name = name }
            if !type.isEmpty { entry.type = type }
            entry.poster = poster ?? entry.poster
            entries[metaId] = entry
        }
    }

    func markWatched(meta: PlaybackMeta) {
        guard let profileID = activeID else { return }
        markWatched(meta: meta, profileID: profileID)
    }

    func markWatched(meta: PlaybackMeta, profileID: UUID) {
        mutateOverlayWatch(profileID: profileID) { entries in
            var entry = entries[meta.libraryId] ?? WatchEntry(
                videoId: meta.videoId, timeOffsetMs: 0, durationMs: 0, lastWatched: "",
                name: meta.name, type: meta.type, poster: meta.poster)
            guard !entry.watchedVideoIds.contains(meta.videoId) else { return }
            entry.watchedVideoIds.append(meta.videoId)
            var marked = entry.markedAt ?? [:]
            marked[meta.videoId] = Self.nextWatchMutationClock(
                markedAt: marked[meta.videoId], unmarkedAt: (entry.unmarkedAt ?? [:])[meta.videoId])
            entry.markedAt = marked
            entry.lastWatched = Self.isoNow()
            entry.name = meta.name
            entry.type = meta.type
            entry.poster = meta.poster ?? entry.poster
            entries[meta.libraryId] = entry
        }
    }

    /// Save a title to the overlay profile's Library without marking it watched (the "Add to
    /// Library" button). Writes a zero-offset, zero-watched entry so libraryItems shows it while
    /// cwItems correctly skips it (no progress, no watched episodes) until it is actually played.
    /// A no-op when the title is already tracked, so an add never clobbers existing progress.
    func addLibraryEntry(metaId: String, name: String, type: String, poster: String?) {
        guard let profileID = activeID else { return }
        addLibraryEntry(metaId: metaId, name: name, type: type, poster: poster, profileID: profileID)
    }

    func addLibraryEntry(metaId: String, name: String, type: String, poster: String?, profileID: UUID) {
        mutateOverlayWatch(profileID: profileID, clearingRemovalForExplicitAdd: metaId) { entries in
            guard entries[metaId] == nil else { return }
            entries[metaId] = WatchEntry(videoId: nil, timeOffsetMs: 0, durationMs: 0,
                                         lastWatched: Self.isoNow(), name: name, type: type, poster: poster)
        }
    }

    /// A title finished (movie, or a series' last episode): zero the offset so it leaves the rail.
    func finishedWatching(metaId: String) {
        guard var entry = watch[metaId] else { return }
        entry.timeOffsetMs = 0
        watch[metaId] = entry
        saveWatchCache()
        schedulePushWatch()
    }

    func finishedWatching(metaId: String, profileID: UUID) {
        mutateOverlayWatch(profileID: profileID) { entries in
            guard var entry = entries[metaId] else { return }
            entry.timeOffsetMs = 0
            entries[metaId] = entry
        }
    }

    /// The Continue Watching "dismiss" for overlay profiles: drop the whole entry. Zeroing the
    /// offset is not enough, because the rail keeps anything with watched episode ids.
    func removeWatchEntry(metaId: String) {
        guard let removed = watch[metaId], let profileID = activeID else { return }
        let keys = OverlayWatchRemovalPolicy.componentKeys(
            seedID: metaId, seed: removed, entries: watch, identity: Self.watchIdentity
        )
        var tombstones = watchRemovals(for: profileID)
        tombstones.append(OverlayWatchRemoval(
            keys: keys.sorted(), removedAt: Date().timeIntervalSince1970 * 1000
        ))
        let resolved = OverlayWatchRemovalPolicy.resolve(
            entries: watch, removals: tombstones, identity: Self.watchIdentity
        )
        watch = resolved.entries
        saveWatchRemovals(resolved.removals, for: profileID)
        saveWatchCache()
        schedulePushWatch()
    }

    /// Background refresh of the active overlay from the legacy Stremio datastore. VortX authoritative: the
    /// overlay round-trips through doc.vortx.byProfile (syncDown -> applyRemoteOverlay), refreshed by the
    /// realtime poll / WebSocket, so this reads Stremio ONLY when the opt-in "also sync to Stremio" mirror is
    /// on. On the default path a profile switch reads the local cache, which the VortX sync keeps fresh.
    func refreshWatchFromServer() {
        guard ProfileSync.alsoSyncToStremio else { return }
        guard let profile = active, !profile.usesEngineHistory,
              let key = Keychain.string(keychainAccount(for: profile)), !key.isEmpty else { return }
        let id = profile.id
        Task { [weak self] in
            guard let remote = await ProfileSync.fetchWatch(profileID: id, authKey: key) else { return }
            await MainActor.run {
                guard let self, self.activeID == id else { return }
                self.applyRemoteOverlay(profileID: id, entries: remote)
            }
        }
    }

    private func scheduleWatchCacheSave() {
        if watchCacheSaveTask == nil {
            watchCacheSaveTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                guard let self else { return }
                self.watchCacheSaveTask = nil
                self.saveWatchCache()
            }
        }
        // A separate trailing save captures the final position after progress ticks stop. Its delay exceeds
        // the normal playback tick interval, so continuous playback still serializes no more than once/minute.
        watchCacheStopSaveTask?.cancel()
        watchCacheStopSaveTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(45)) }
            catch { return }
            self?.flushScheduledWatchCacheSave()
        }
    }

    private func flushScheduledWatchCacheSave() {
        guard watchCacheSaveTask != nil || watchCacheStopSaveTask != nil else { return }
        watchCacheSaveTask?.cancel()
        watchCacheSaveTask = nil
        watchCacheStopSaveTask?.cancel()
        watchCacheStopSaveTask = nil
        saveWatchCache()
    }

    private func schedulePushWatch() {
        pushWatchTask?.cancel()
        // DEBOUNCED (3s): progress writes fire on every ~20s tick AND on every pause / seek / menu / close,
        // so nudging the VortX E2E sync on EACH write (the old immediate requestSyncSoon) stormed the
        // whole-doc encrypt + push on overlay profiles - a burst of seeks = a burst of syncs. Coalesce BOTH
        // the E2E nudge and the legacy ProfileSync push into one trailing task, so a burst of writes = ONE
        // sync 3s after the last write. requestSyncSoon no-ops when not signed into a VortX account.
        let profile = active
        let snapshot = watch
        let mirrorNoticeOwner = currentLegacyNoticeOwner()
        // Capture every owner component with the snapshot, never acquire a replacement token
        // after the debounce. Account generation and session epoch also reject same-byte ABA.
        let owner = CredentialScopeRegistry.shared.capture()
        let session = LegacyWatchOwnership.session()
        let slot = profile.map(keychainAccount(for:))
        let capturedKey = slot.flatMap { slot -> String? in
            guard case .value(let token) = Keychain.confirmedString(slot), !token.isEmpty else { return nil }
            return token
        }
        let ownership = profile.flatMap { profile in
            slot.flatMap { slot in capturedKey.map {
                LegacyWatchOwnership.Capture(owner: owner, session: session, profileID: profile.id, slot: slot, token: $0)
            } }
        }
        pushWatchTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, !Task.isCancelled, CredentialScopeRegistry.shared.isCurrent(owner),
                  LegacyWatchOwnership.session() == session, self.activeID == profile?.id else { return }
            // VortX authoritative: the overlay rides doc.vortx.byProfile, so always nudge the VortX sync.
            VortXSyncManager.shared.requestSyncSoon()
            // The legacy Stremio overlay write is opt-in (default OFF); it stays dormant unless the mirror is on.
            if let profile, !profile.usesEngineHistory, let ownership, let capturedKey {
                let isCurrent: @MainActor () -> Bool = { [weak self] in
                    guard let self, !Task.isCancelled, ProfileSync.alsoSyncToStremio,
                          CredentialScopeRegistry.shared.isCurrent(owner), let current = self.active else { return false }
                    let currentSlot = self.keychainAccount(for: current)
                    guard case .value(let currentToken) = Keychain.confirmedString(currentSlot) else { return false }
                    return ownership.matches(owner: CredentialScopeRegistry.shared.capture(), session: LegacyWatchOwnership.session(),
                        profileID: current.id, usesEngineHistory: current.usesEngineHistory,
                        slot: currentSlot, token: currentToken)
                }
                guard isCurrent() else { return }
                let result = await ProfileSync.pushWatch(snapshot, profileID: profile.id, authKey: capturedKey, isCurrent: isCurrent)
                guard isCurrent() else { return }
                if let owner = mirrorNoticeOwner, self.currentLegacyNoticeOwner() == owner {
                    self.legacyHistoryNoticeState.mirrored(result, owner: owner)
                }
            }
        }
    }

    private func loadWatchCache() {
        guard let profile = active, !profile.usesEngineHistory else { watch = [:]; return }
        if let data = UserDefaults.standard.data(forKey: Self.watchCacheKey(profile.id)),
           let cached = try? JSONDecoder().decode([String: WatchEntry].self, from: data) {
            let resolved = OverlayWatchRemovalPolicy.resolve(
                entries: cached, removals: watchRemovals(for: profile.id), identity: Self.watchIdentity
            )
            watch = resolved.entries
            if resolved.entries != cached,
               let filtered = try? JSONEncoder().encode(resolved.entries) {
                UserDefaults.standard.set(filtered, forKey: Self.watchCacheKey(profile.id))
            }
            saveWatchRemovals(resolved.removals, for: profile.id)
        } else {
            watch = [:]
        }
    }

    private func saveWatchCache() {
        watchCacheSaveTask?.cancel()
        watchCacheSaveTask = nil
        watchCacheStopSaveTask?.cancel()
        watchCacheStopSaveTask = nil
        guard let profile = active else { return }
        if let data = try? JSONEncoder().encode(watch) {
            UserDefaults.standard.set(data, forKey: Self.watchCacheKey(profile.id))
        }
    }

    /// The stored watch overlay for ANY profile, read straight from its cache, so the VortX sync can
    /// emit each profile's Continue Watching / library to the dashboard. The engine-backed owner
    /// profile returns empty here (its history lives in the account library, not an overlay cache).
    func watchEntries(for profileID: UUID) -> [String: WatchEntry] {
        guard let data = UserDefaults.standard.data(forKey: Self.watchCacheKey(profileID)),
              let cache = try? JSONDecoder().decode([String: WatchEntry].self, from: data) else { return [:] }
        let resolved = OverlayWatchRemovalPolicy.resolve(
            entries: cache, removals: watchRemovals(for: profileID), identity: Self.watchIdentity
        )
        if resolved.entries != cache,
           let filtered = try? JSONEncoder().encode(resolved.entries) {
            UserDefaults.standard.set(filtered, forKey: Self.watchCacheKey(profileID))
        }
        saveWatchRemovals(resolved.removals, for: profileID)
        return resolved.entries
    }

    /// Snapshot used by account sync. The active overlay's in-memory dictionary is newer than its deliberately
    /// delayed UserDefaults serialization, so sync must read it directly or a 3-second push can miss up to a
    /// minute of progress. Inactive profiles have no live dictionary and continue to read their durable cache.
    func watchEntriesForSync(for profileID: UUID) -> [String: WatchEntry] {
        OverlayWatchSyncPolicy.snapshot(
            requestedID: profileID,
            activeID: activeID,
            live: watch,
            persisted: watchEntries(for: profileID)
        )
    }

    func watchRemovalsForSync(for profileID: UUID) -> [OverlayWatchRemoval] {
        watchRemovals(for: profileID)
    }

    /// Fold removals already present in the freshly pulled account document into the local snapshot before
    /// sync-up rewrites that profile bucket. This closes the concurrent read-merge-write window: a stale local
    /// row cannot erase a peer dismissal, while a strictly newer valid local rewatch clears the old tombstone.
    func watchOverlayForSync(
        for profileID: UUID,
        merging remoteRemovals: [OverlayWatchRemoval]
    ) -> (entries: [String: WatchEntry], removals: [OverlayWatchRemoval]) {
        let snapshot = watchEntriesForSync(for: profileID)
        let previousRemovals = watchRemovals(for: profileID)
        let resolved = OverlayWatchRemovalPolicy.resolve(
            entries: snapshot,
            removals: previousRemovals + remoteRemovals,
            identity: Self.watchIdentity
        )
        if resolved.entries != snapshot,
           let data = try? JSONEncoder().encode(resolved.entries) {
            UserDefaults.standard.set(data, forKey: Self.watchCacheKey(profileID))
            if active?.id == profileID { watch = resolved.entries }
        }
        saveWatchRemovals(resolved.removals, for: profileID)
        return resolved
    }

    /// Hydrate an OVERLAY profile's local watch overlay from a synced byProfile payload (cloud -> device,
    /// the missing sync-down leg, so a secondary profile's library + CW show in the app on every device,
    /// not just the dashboard). Merges per item last-writer-wins by the REAL lastWatched clock and merges
    /// watched episodes via per-video mark/unmark clocks (`OverlayWatchMergePolicy`), so an unmark
    /// converges in either delivery order and independent episode operations survive. Only ever writes
    /// overlay caches; an engine-backed (owner) profile is skipped so the account library is never
    /// touched (the invariant).
    func applyRemoteOverlay(
        profileID: UUID,
        entries: [String: WatchEntry],
        removals incomingRemovals: [OverlayWatchRemoval] = []
    ) {
        guard !entries.isEmpty || !incomingRemovals.isEmpty else { return }
        if let p = profiles.first(where: { $0.id == profileID }), p.usesEngineHistory { return }
        guard let inbound = OverlayWatchInboundPolicy.select(
            rows: entries.map { .init(id: $0.key, entry: $0.value) },
            removals: incomingRemovals,
            identity: Self.watchIdentity,
            maximumEntries: OverlayWatchMergePolicy.durableWatchedEntryLimit
        ) else { return }
        // Merge against the same authority the UI is currently mutating. Reading the delayed disk cache for the
        // active profile could replace fresh progress for title A when a remote update for title B landed.
        var current = watchEntriesForSync(for: profileID)
        var changed = false
        for (metaId, incoming) in inbound.entries {
            guard let existing = current[metaId] else { current[metaId] = incoming; changed = true; continue }
            // Per-video LWW clocks + scalar LWW by the real lastWatched clock. A NEWER inbound snapshot
            // with a SMALLER watched set SHRINKS it (an unmark converges in either delivery order); an
            // older inbound snapshot is never unioned back over a newer local one. Independent episode
            // operations survive via the additive per-video mark/unmark clocks.
            let merged = OverlayWatchMergePolicy.mergeEntry(existing: existing, incoming: incoming)
            if merged != existing { current[metaId] = merged; changed = true }
        }
        let previousRemovals = watchRemovals(for: profileID)
        let resolved = OverlayWatchRemovalPolicy.resolve(
            entries: current,
            removals: previousRemovals + inbound.removals,
            identity: Self.watchIdentity
        )
        if resolved.entries != current || resolved.removals != previousRemovals { changed = true }
        current = resolved.entries
        guard changed else { return }
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: Self.watchCacheKey(profileID))
        }
        if active?.id == profileID { watch = current }   // refresh the live overlay if this is the active profile
        saveWatchRemovals(resolved.removals, for: profileID)
    }

    private func watchRemovals(for profileID: UUID) -> [OverlayWatchRemoval] {
        guard let data = UserDefaults.standard.data(forKey: Self.watchRemovalKey(profileID)),
              let removals = try? JSONDecoder().decode([OverlayWatchRemoval].self, from: data) else { return [] }
        return Array(removals.filter { $0.removedAt.isFinite && !$0.keys.isEmpty }.prefix(120))
    }

    private func saveWatchRemovals(_ removals: [OverlayWatchRemoval], for profileID: UUID) {
        if removals.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.watchRemovalKey(profileID))
        } else if let data = try? JSONEncoder().encode(Array(removals.prefix(120))) {
            UserDefaults.standard.set(data, forKey: Self.watchRemovalKey(profileID))
        }
    }

    /// A local Add-to-Library action is explicit user intent to restore this title, even before it
    /// has playable progress. It therefore retracts only the matching dismissal tombstone before
    /// ordinary reconciliation runs. Incoming rows do not use this path and still need newer valid
    /// progress to beat a tombstone in `OverlayWatchRemovalPolicy.resolve`.
    @discardableResult
    private func clearWatchRemovalForExplicitAdd(
        metaID: String,
        profileID: UUID,
        entries: [String: WatchEntry]
    ) -> Bool {
        guard let entry = entries[metaID] else { return false }
        let keys = OverlayWatchRemovalPolicy.componentKeys(
            seedID: metaID, seed: entry, entries: entries, identity: Self.watchIdentity
        )
        let existing = watchRemovals(for: profileID)
        let retained = existing.filter { Set($0.keys).isDisjoint(with: keys) }
        guard retained.count != existing.count else { return false }
        saveWatchRemovals(retained, for: profileID)
        return true
    }

    private func reconcileWatchRemovals(profileID: UUID?, entries: inout [String: WatchEntry]) {
        guard let profileID else { return }
        let resolved = OverlayWatchRemovalPolicy.resolve(
            entries: entries, removals: watchRemovals(for: profileID), identity: Self.watchIdentity
        )
        entries = resolved.entries
        saveWatchRemovals(resolved.removals, for: profileID)
    }

    nonisolated private static func watchIdentity(metaId: String, entry: WatchEntry) -> ContinueWatchingDedupe.Identity {
        .init(
            id: metaId,
            type: entry.type,
            aliases: [entry.videoId].compactMap { $0 },
            freshness: watchFreshness(entry.lastWatched),
            hasValidProgress: entry.timeOffsetMs > 0 && entry.durationMs > 0
        )
    }

    nonisolated static func watchIdentityForSync(metaId: String, entry: WatchEntry) -> ContinueWatchingDedupe.Identity {
        watchIdentity(metaId: metaId, entry: entry)
    }

    nonisolated private static func watchFreshness(_ value: String) -> Double? {
        guard !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        return date.map { $0.timeIntervalSince1970 * 1000 }
    }

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// Wall-clock ms, the unit of the per-video mark/unmark clocks in `WatchEntry`.
    private static func nowMillis() -> Double { Date().timeIntervalSince1970 * 1000 }

    /// Local user operations need a strict per-video order even when two taps land in one millisecond.
    /// Remote observations never call this; they retain their supplied causal clocks.
    private static func nextWatchMutationClock(markedAt: Double?, unmarkedAt: Double?) -> Double {
        max(nowMillis(), max(markedAt ?? 0, unmarkedAt ?? 0) + 1)
    }
}

// MARK: - Library import / export (portable file, per-profile-invariant-safe)

extension ProfileStore {
    /// The active profile's saved library + watch history as portable items. Honours the per-profile
    /// invariant on the READ side too: the owner profile's library lives in the engine/account, so it
    /// reads `CoreBridge.library` (folding in Continue Watching progress by id); every other profile
    /// reads its own private `watch` overlay at full fidelity. Pure read - mutates nothing.
    func exportActiveLibraryItems() -> [LibraryPortability.Item] {
        if activeUsesEngineHistory {
            // Owner: the account library is the source of truth. Merge CW progress in by id so a
            // half-watched title exports with its offset, not just "saved".
            let progress = Dictionary(
                CoreBridge.shared.continueWatching.map { ($0.id, $0.state) },
                uniquingKeysWith: { first, _ in first })
            let now = Self.isoNow()
            return (CoreBridge.shared.library?.catalog ?? [])
                .filter { $0.removed != true && $0.temp != true }
                .map { item in
                    let state = progress[item.id] ?? item.state
                    return LibraryPortability.Item(
                        metaId: item.id, type: item.type, name: item.name, poster: item.poster,
                        videoId: state.videoId, timeOffsetMs: Int(state.timeOffset),
                        durationMs: Int(state.duration), lastWatched: now, watchedVideoIds: [])
                }
        }
        // Overlay: the private watch overlay already carries everything (progress + watched episodes).
        return watch.map { metaId, entry in
            LibraryPortability.Item(
                metaId: metaId, type: entry.type, name: entry.name, poster: entry.poster,
                videoId: entry.videoId, timeOffsetMs: entry.timeOffsetMs, durationMs: entry.durationMs,
                lastWatched: entry.lastWatched, watchedVideoIds: entry.watchedVideoIds)
        }
    }

    /// Merge imported items into the ACTIVE profile, honouring the per-profile invariant on the WRITE
    /// side: the owner adds each real catalog title to the account library through the engine (which
    /// re-resolves the canonical meta - never a synthetic shape that would poison official-client
    /// sync); every other profile merges into its private overlay, last-writer-wins by `lastWatched`
    /// so an import can never roll back newer local progress, and unioning watched episodes so neither
    /// side loses ticks. Returns the number of items applied.
    @discardableResult
    @MainActor
    func importLibraryItems(_ items: [LibraryPortability.Item]) async -> (applied: Int, skipped: Int) {
        guard !items.isEmpty else { return (0, 0) }

        if activeUsesEngineHistory {
            // Only real catalog ids are engine-safe; a synthetic / add-on-specific id (kitsu:, etc.)
            // would be rejected or poison official-client sync, so it is skipped and reported, never
            // silently dropped.
            let accepted = items.filter {
                LibraryWatchedMutationPolicy.isCanonicalCatalogID($0.metaId)
                    && LibraryWatchedMutationPolicy.normalizedCatalogType($0.type) != nil
            }
            var applied = 0
            for item in accepted {
                if await CoreBridge.shared.addCatalogItemToAccount(id: item.metaId, type: item.type) {
                    applied += 1
                }
            }
            if applied > 0 { CoreBridge.shared.loadLibrary() }
            return (applied, items.count - applied)
        }

        for item in items {
            let incoming = WatchEntry(
                videoId: item.videoId, timeOffsetMs: item.timeOffsetMs, durationMs: item.durationMs,
                lastWatched: item.lastWatched, name: item.name, type: item.type, poster: item.poster,
                watchedVideoIds: item.watchedVideoIds)
            watch[item.metaId] = watch[item.metaId].map { Self.mergedWatch(existing: $0, incoming: incoming) } ?? incoming
        }
        saveWatchCache()
        schedulePushWatch()
        return (items.count, 0)
    }

    /// Loss-free merge of two overlay entries for the same title. Unions watched episodes from both
    /// sides, and for the in-progress episode keeps whichever resume point is further along, so an
    /// import can never roll back local progress or drop a watched tick (and vice versa) regardless of
    /// the timestamps involved. Non-progress fields follow the more recently watched side.
    private static func mergedWatch(existing: WatchEntry, incoming: WatchEntry) -> WatchEntry {
        let incomingNewer = incoming.lastWatched >= existing.lastWatched
        var merged = incomingNewer ? incoming : existing
        let other = incomingNewer ? existing : incoming
        for vid in other.watchedVideoIds where !merged.watchedVideoIds.contains(vid) {
            merged.watchedVideoIds.append(vid)
        }
        // Same in-progress episode (or both movies, videoId == nil): never reduce the resume point.
        if existing.videoId == incoming.videoId {
            merged.timeOffsetMs = max(existing.timeOffsetMs, incoming.timeOffsetMs)
            merged.durationMs = max(existing.durationMs, incoming.durationMs)
        }
        return merged
    }
}
